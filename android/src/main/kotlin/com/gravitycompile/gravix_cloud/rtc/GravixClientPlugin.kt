/*
 * Copyright 2024 LiveKit, Inc.
 * Modifications Copyright 2024-2026 Gravity Compile
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package com.gravitycompile.gravix_cloud.rtc

import com.gravitycompile.gravix_cloud.music.MusicMicRelease
import com.gravitycompile.gravix_cloud.music.MusicMixerEngine
import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.AudioRecord
import android.os.Build
import android.os.Handler
import android.os.Looper
import com.gravitycompile.gravix_cloud.GxLog
import androidx.annotation.NonNull

import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.MethodCallHandler
import io.flutter.plugin.common.MethodChannel.Result

import com.cloudwebrtc.webrtc.FlutterWebRTCPlugin
import com.cloudwebrtc.webrtc.audio.AudioSwitchManager
import com.cloudwebrtc.webrtc.audio.LocalAudioTrack
import io.flutter.plugin.common.BinaryMessenger
import org.webrtc.AudioTrack
import org.webrtc.audio.AudioProcessingComponentOptions
import org.webrtc.audio.AudioProcessingComponentState
import org.webrtc.audio.AudioProcessingImplementation
import org.webrtc.audio.AudioProcessingMode
import org.webrtc.audio.AudioProcessingOptions
import org.webrtc.audio.AudioProcessingOptionsResult
import org.webrtc.audio.AudioProcessingState
import org.webrtc.audio.JavaAudioDeviceModule
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/** GravixClientPlugin */
class GravixClientPlugin : FlutterPlugin, MethodCallHandler {
  private var audioProcessors = mutableMapOf<String, AudioProcessors>()
  // Read on every use, and from OUR engine: flutter_webrtc sets the singleton in
  // its own constructor, so a headless engine started later (a foreground
  // task, an FCM handler) replaces it with an instance that has no local
  // tracks and no audio device module (field 2026-10-06, EnginePluginLookup).
  // Plugin registration order is not something this class relies on either.
  private val flutterWebRTCPlugin: FlutterWebRTCPlugin?
    get() = EnginePluginLookup.resolve(
      { flutterEngine?.plugins?.get(FlutterWebRTCPlugin::class.java) as? FlutterWebRTCPlugin },
      { FlutterWebRTCPlugin.sharedSingleton },
    )
  private var flutterEngine: FlutterEngine? = null
  private var binaryMessenger: BinaryMessenger? = null
  private var applicationContext: Context? = null
  private var audioSwitchManager: GxAudioSwitchManager? = null
  private var micMonitor: GxMicMonitor? = null
  private val keepAlive = GxKeepAlivePlayer(
    usage = { audioSwitchManager?.audioUsage() ?: android.media.AudioAttributes.USAGE_VOICE_COMMUNICATION },
    webRtcPlaying = ::webRtcPlayoutRunning,
  )
  private var otherAppMonitor: GxOtherAppAudioMonitor? = null

  // Other-app audio (owner report 2026-10-10): capture actions while another
  // app plays, and the engine mute shared by the user's mute and the
  // automatic one.
  private val captureSwitcher = GxCaptureSwitcher(
    { flutterWebRTCPlugin?.audioDeviceModule },
    { audioDeviceModuleExecutor },
  )
  private var audioDeviceModuleExecutor: ExecutorService? = null
  private val mainHandler = Handler(Looper.getMainLooper())

  // True once an Activity attached to this plugin's engine; kept until the
  // engine detaches (onDetachedFromActivity runs before onDetachedFromEngine).
  // Only that engine may start or stop the call service: a headless engine
  // (foreground task, FCM handler) detaching must not end the user's call.
  @Volatile
  private var isMainEngine = false

  private val callServiceListener = object : GravixCallService.Listener {
    override fun onLeaveRequested() {
      mainHandler.post { invokeOnChannel("callServiceLeaveRequested") }
    }

    override fun onStopped() {
      mainHandler.post { invokeOnChannel("callServiceStopped") }
    }
  }

  private fun invokeOnChannel(method: String, arguments: Any? = null) {
    try {
      if (::channel.isInitialized) channel.invokeMethod(method, arguments)
    } catch (t: Throwable) {
      GxLog.w(TAG, "$method delivery failed", t)
    }
  }

  /** From GravixCloudPlugin's ActivityAware forwarding. */
  fun onAttachedToActivity() {
    isMainEngine = true
  }

  /// The MethodChannel that will the communication between Flutter and native Android
  ///
  /// This local reference serves to register the plugin with the Flutter Engine and unregister it
  /// when the Flutter Engine is detached from the Activity
  private lateinit var channel: MethodChannel

  override fun onAttachedToEngine(@NonNull flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
    // Gravix owns the platform audio session, so disable flutter_webrtc's own
    // native audio management. Set at registration, before any audio op.
    AudioSwitchManager.setAudioSessionManagementEnabled(false)
    @Suppress("DEPRECATION")
    flutterEngine = flutterPluginBinding.flutterEngine
    channel = MethodChannel(flutterPluginBinding.binaryMessenger, "gravix_client")
    channel.setMethodCallHandler(this)
    binaryMessenger = flutterPluginBinding.binaryMessenger
    applicationContext = flutterPluginBinding.applicationContext
    audioSwitchManager = GxAudioSwitchManager(flutterPluginBinding.applicationContext).also { manager ->
      // 0.4.15: focus changes feed the mic monitor (7c), route changes go to
      // Dart (7d), and the chatroom model points WebRTC's recorder (7b).
      manager.onFocusChange = { change -> micMonitor?.onFocusChange(change) }
      manager.onRoutesChanged = { routes ->
        GxNoiseProcessor.onRoutes(routes)
        invokeOnChannel("onAudioRoutesChanged", routes)
      }
      manager.onChatroomRoute = { engaged ->
        pointRecorderAtBluetooth(engaged)
        GxNoiseProcessor.onChatroom(engaged)
      }
    }
    // Native events (voice effect watchdog/music bypass, noise suppression, mic failures) go to
    // every attached engine. The sinks are process-wide: set per engine, a second engine (a
    // foreground-task or FCM engine) took them over and the UI engine stopped getting events.
    attached.add(this)
    GxVoiceFx.eventSink = { m -> broadcast("onVoiceEffects", m) }
    GxNoiseProcessor.eventSink = { m -> broadcast("onNoiseSuppression", m) }
    GxRecordStartGuard.eventSink = { m -> broadcast("onMicrophoneFailure", m) }
    // the UI engine's WebRTC, not the last engine that attached (a headless one has no factory)
    GxNoiseProcessor.stateReader = {
      val e = attached.firstOrNull { it.isMainEngine } ?: attached.firstOrNull()
      e?.flutterWebRTCPlugin?.getPeerConnectionFactory()?.audioProcessingState?.let { audioProcessingStateToMap(it).toString() }
    }
    audioDeviceModuleExecutor?.shutdown()
    audioDeviceModuleExecutor = Executors.newSingleThreadExecutor()
  }

  @SuppressLint("SuspiciousIndentation")
  private fun handleStartVisualizer(@NonNull call: MethodCall, @NonNull result: Result) {
    val trackId = call.argument<String>("trackId")
    val visualizerId = call.argument<String>("visualizerId")
    if (trackId == null || visualizerId == null) {
      result.error("INVALID_ARGUMENT", "trackId and visualizerId is required", null)
      return
    }

    val barCount = call.argument<Int>("barCount") ?: 7
    val isCentered = call.argument<Boolean>("isCentered") ?: true
    var smoothTransition = call.argument<Boolean>("smoothTransition") ?: true

    val processors = getAudioProcessors(trackId)
    if (processors == null) {
      result.error("INVALID_ARGUMENT", "track not found", null)
      return
    }

    // Check if visualizer already exists
    if (processors.visualizers[visualizerId] != null) {
      result.success(null)
      return
    }

    val visualizer = Visualizer(
      barCount = barCount,
      isCentered = isCentered,
      smoothTransition = smoothTransition,
      audioTrack = processors.track,
      binaryMessenger = binaryMessenger!!,
      visualizerId = visualizerId
    )

    processors.visualizers[visualizerId] = visualizer
    result.success(null)
  }

  private fun handleStopVisualizer(@NonNull call: MethodCall, @NonNull result: Result) {
    val trackId = call.argument<String>("trackId")
    val visualizerId = call.argument<String>("visualizerId")
    if (trackId == null || visualizerId == null) {
      result.error("INVALID_ARGUMENT", "trackId and visualizerId is required", null)
      return
    }

    // Find and remove visualizer from all processors
    for (processors in audioProcessors.values) {
      processors.visualizers[visualizerId]?.let { visualizer ->
        visualizer.stop()
        processors.visualizers.remove(visualizerId)
      }
    }

    result.success(null)
  }

  /**
   * Get or create AudioProcessors for a given trackId
   */
  private fun getAudioProcessors(trackId: String): AudioProcessors? {
    // Return existing if found
    audioProcessors[trackId]?.let { return it }

    // Create new AudioProcessors for this track
    var audioTrack: GxAudioTrack? = null

    val localTrack = flutterWebRTCPlugin?.getLocalTrack(trackId)
    if (localTrack != null) {
      audioTrack = GxLocalAudioTrack(localTrack as LocalAudioTrack)
    } else {
      val remoteTrack = flutterWebRTCPlugin?.getRemoteTrack(trackId)
      if (remoteTrack != null) {
        audioTrack = GxRemoteAudioTrack(remoteTrack as AudioTrack)
      }
    }

    return audioTrack?.let { track ->
      val processors = AudioProcessors(track)
      audioProcessors[trackId] = processors
      processors
    }
  }

  /**
   * Handle startAudioRenderer method call
   */
  private fun handleStartAudioRenderer(@NonNull call: MethodCall, @NonNull result: Result) {
    val trackId = call.argument<String>("trackId")
    val rendererId = call.argument<String>("rendererId")
    val formatMap = call.argument<Map<String, Any?>>("format")

    if (trackId == null) {
      result.error("INVALID_ARGUMENT", "trackId is required", null)
      return
    }

    if (rendererId == null) {
      result.error("INVALID_ARGUMENT", "rendererId is required", null)
      return
    }

    if (formatMap == null) {
      result.error("INVALID_ARGUMENT", "format is required", null)
      return
    }

    val format = RendererAudioFormat.fromMap(formatMap)
    if (format == null) {
      result.error("INVALID_ARGUMENT", "Failed to parse format", null)
      return
    }

    val processors = getAudioProcessors(trackId)
    if (processors == null) {
      result.error("INVALID_ARGUMENT", "No such track", null)
      return
    }

    // Check if renderer already exists
    if (processors.renderers[rendererId] != null) {
      result.success(true)
      return
    }

    try {
      val renderer = AudioRenderer(
        processors.track,
        binaryMessenger!!,
        rendererId,
        format,
      )

      processors.renderers[rendererId] = renderer
      result.success(true)
    } catch (e: Exception) {
      result.error("RENDERER_ERROR", "Failed to create audio renderer: ${e.message}", null)
    }
  }

  /**
   * Handle stopAudioRenderer method call
   */
  private fun handleStopAudioRenderer(@NonNull call: MethodCall, @NonNull result: Result) {
    val rendererId = call.argument<String>("rendererId")

    if (rendererId == null) {
      result.error("INVALID_ARGUMENT", "rendererId is required", null)
      return
    }

    // Find and remove renderer from all processors
    for (processors in audioProcessors.values) {
      processors.renderers[rendererId]?.let { renderer ->
        renderer.detach()
        processors.renderers.remove(rendererId)
      }
    }

    result.success(true)
  }

  private fun handleSetAudioProcessingOptions(call: MethodCall, result: Result) {
    val trackId = call.argument<String>("trackId")
    if (trackId == null) {
      result.error("INVALID_ARGUMENT", "trackId is required", null)
      return
    }

    val mediaTrack = (flutterWebRTCPlugin?.getLocalTrack(trackId) as? LocalAudioTrack)?.track
    if (mediaTrack !is AudioTrack) {
      result.error("INVALID_ARGUMENT", "track is not a local audio track", null)
      return
    }

    val options = audioProcessingOptions(call)
    val processingResult = mediaTrack.setAudioProcessingOptions(options)
    result.success(
      mapOf(
        "result" to processingResult.isSuccess,
        "code" to audioProcessingResultCodeString(processingResult.code),
        "message" to processingResult.message,
      ),
    )
  }

  private fun handleStartLocalRecording(call: MethodCall, result: Result) {
    val audioDeviceModule = flutterWebRTCPlugin?.audioDeviceModule
    if (audioDeviceModule == null) {
      result.error("rejectedPlatformUnavailable", "audio device module is unavailable", null)
      return
    }

    // before the engine's first start: a refused start must not abort the next one
    GxRecordStartGuard.installOn(audioDeviceModule)
    // 0.12.2: a fresh capture never starts on a recorder flag left off (MusicMicRelease)
    MusicMicRelease.restoreNow(audioDeviceModule, "capture start", orphanOnly = true)
    // room music: the mixer hook goes in before the record thread starts
    com.gravitycompile.gravix_cloud.music.MusicMixerPlugin.installIfWanted(audioDeviceModule)
    // noise suppression: on the APM capture post-processing slot, before the
    // record thread starts (no-op unless nsConfigure created it)
    GxNoiseProcessor.installOn(flutterWebRTCPlugin, "startLocalRecording")
    val executor = audioDeviceModuleExecutorOrError(result, "rejectedPlatformUnavailable") ?: return
    val options = audioProcessingOptions(call)
    // GRAVIX (2026-10-13): false = prepare the recorder only, the engine starts
    // its record thread (GravixAndroidRecorder.startThreadAtCapture in Dart)
    val startThread = call.argument<Boolean>("gravixStartRecordThread") ?: true
    try {
      executor.execute {
        try {
          // prewarmRecording applies Android platform AP and prepares recording
          // without setting the client-start flag. WebRTC exposes this as void,
          // so only thrown failures can be surfaced here.
          if (startThread || !prepareRecordingWithoutThread(audioDeviceModule, options)) {
            audioDeviceModule.prewarmRecording(options)
          }
          mainHandler.post {
            result.success(null)
          }
        } catch (error: Throwable) {
          // Pre-warming is best effort. prewarmRecording() applies the platform
          // audio processing options before it prepares the recorder, so the
          // options are in effect even when preparing fails, and WebRTC opens
          // the recorder again on the real start path and reports its own
          // init/start errors there. Surfacing this as applyFailed instead
          // aborts startCapture() and fails the publish outright on devices
          // that cannot open an AudioRecord yet (microphone held by another
          // app, vendor capture restrictions) — an audio processing failure
          // the requested options never caused.
          GxLog.w(TAG, "Failed to prewarm local recording, continuing without it", error)
          mainHandler.post {
            result.success(null)
          }
        }
      }
    } catch (error: RejectedExecutionException) {
      result.error("rejectedPlatformUnavailable", "audio device module executor is unavailable", null)
    }
  }

  /**
   * GRAVIX (2026-10-13): [JavaAudioDeviceModule.prewarmRecording] without its
   * last step. prewarmRecording = apply the platform audio processing options
   * + initRecordingIfNeeded (the AudioRecord and its buffer) +
   * prewarmRecordingIfNeeded (starts the record thread). Field (an Android phone, 1 of
   * ~15 host joins): the engine's InitRecording adopting a RUNNING pre-warmed
   * recorder is racy - WebRtcAudioRecord.initRecording flags the native init
   * and caches the direct buffer before the native side has set its frames per
   * buffer, and the record thread delivered a buffer in that gap: SIGABRT
   * (libc++ span index out of range under nativeDataIsRecorded). Without the
   * thread, the engine's StartRecording starts it after its InitRecording
   * finished. WebRtcAudioRecord is package-private: reached by reflection, as
   * the mixer hook does (MusicMixerPlugin.installOn).
   *
   * A recorder prepared for a track that is never published is not recording
   * (no microphone indicator) and is taken over by the next capture's
   * InitRecording. Returns false when it could not be prepared this way: the
   * caller pre-warms as before.
   */
  private fun prepareRecordingWithoutThread(adm: JavaAudioDeviceModule, options: AudioProcessingOptions): Boolean =
    prepareRecorderWithoutThread(adm.audioInput, options)

  private fun prepareRecorderWithoutThread(input: Any?, options: AudioProcessingOptions): Boolean =
    try {
      if (input == null) throw IllegalStateException("no audio input")
      val cls = input.javaClass
      cls.getDeclaredMethod("applyPlatformAudioProcessingOptions", AudioProcessingOptions::class.java)
        .apply { isAccessible = true }
        .invoke(input, options)
      val prepared = cls.getDeclaredMethod("initRecordingIfNeeded")
        .apply { isAccessible = true }
        .invoke(input) as? Boolean
      // false (no AudioRecord now) is fine: the engine's InitRecording creates it
      if (prepared != true) GxLog.w(TAG, "recorder not prepared; the engine opens it")
      true
    } catch (error: Throwable) {
      GxLog.w(TAG, "recorder prepare without its thread failed; pre-warming as before", error)
      false
    }

  // Microphone mute inside the audio device module, recorder left running
  // (field 2026-09-30): disabling the mic track makes the engine stop the
  // AudioRecord and re-create it on unmute, and re-opening a VOICE_COMMUNICATION
  // input under a live call re-routes the voice path on OEM HALs, interrupting
  // the playout of the other participants. WebRtcAudioRecord zeroes the buffer
  // right after AudioRecord.read(), before the mixer callback and the native
  // delivery. Room music (0.4.10): the mixer still mixes onto the zeroed voice
  // (a voice-only mute) unless MusicMixerEngine.holdOnMute, which holds it.
  // Returns true only when the module exists; Dart falls back to disabling the
  // track otherwise.
  private fun handleSetMicrophoneMute(call: MethodCall, result: Result) {
    val audioDeviceModule = flutterWebRTCPlugin?.audioDeviceModule
    if (audioDeviceModule == null) {
      result.success(false)
      return
    }
    GxRecordStartGuard.installOn(audioDeviceModule)
    val mute = call.argument<Boolean>("mute") ?: false
    try {
      // flag first on mute, last on unmute: no window where a held mixer runs
      if (mute) MusicMixerEngine.captureMuted = true
      // the user's mute combined with an automatic other-app mute (both off =
      // exactly the previous setMicrophoneMute(mute))
      // safety net (0.12.2): a released recorder never outlives the module mute (Dart restores it
      // itself, in the right order, before it unmutes; this only covers a path that did not)
      if (!mute) MusicMicRelease.restoreNow(audioDeviceModule, "module unmute")
      captureSwitcher.setUserMute(mute)
      if (!mute) MusicMixerEngine.captureMuted = false
      result.success(true)
    } catch (error: Throwable) {
      GxLog.w(TAG, "setMicrophoneMute($mute) failed", error)
      result.error("setMicrophoneMute", error.message, null)
    }
  }

  // Room music under a mute with the hardware mic closed (0.12.2, MusicMicRelease):
  // {released: true} -> Bool (refused unless the module mute is on and the music mixer clocks
  // the recorder); {released: false, waitOpen, timeoutMs} -> Bool (reopened / thread stopped).
  // Off the main thread: the restore waits for the record thread.
  private val micReleaseExecutor = Executors.newSingleThreadExecutor { r ->
    Thread(r, "GxMicRelease").apply { isDaemon = true }
  }

  private fun handleSetRecorderReleased(call: MethodCall, result: Result) {
    val audioDeviceModule = flutterWebRTCPlugin?.audioDeviceModule
    val released = call.argument<Boolean>("released") ?: false
    val waitOpen = call.argument<Boolean>("waitOpen") ?: false
    val timeoutMs = (call.argument<Number>("timeoutMs") ?: 1500).toLong()
    try {
      micReleaseExecutor.execute {
        val ok = try {
          if (released) MusicMicRelease.release(audioDeviceModule)
          else MusicMicRelease.restore(audioDeviceModule, waitOpen, timeoutMs)
        } catch (t: Throwable) {
          GxLog.w(TAG, "setRecorderReleased($released) failed", t)
          false
        }
        mainHandler.post { result.success(ok) }
      }
    } catch (_: RejectedExecutionException) {
      result.success(false)
    }
  }

  private fun handleStopLocalRecording(result: Result) {
    val audioDeviceModule = flutterWebRTCPlugin?.audioDeviceModule
    if (audioDeviceModule == null) {
      result.error("stopLocalRecording", "audio device module is unavailable", null)
      return
    }

    val executor = audioDeviceModuleExecutorOrError(result, "stopLocalRecording") ?: return
    try {
      executor.execute {
        try {
          audioDeviceModule.requestStopRecording()
          mainHandler.post {
            result.success(null)
          }
        } catch (error: Throwable) {
          mainHandler.post {
            result.error("stopLocalRecording", error.message, null)
          }
        }
      }
    } catch (error: RejectedExecutionException) {
      result.error("stopLocalRecording", "audio device module executor is unavailable", null)
    }
  }

  private fun audioDeviceModuleExecutorOrError(result: Result, code: String): ExecutorService? {
    val executor = audioDeviceModuleExecutor
    if (executor == null || executor.isShutdown) {
      result.error(code, "audio device module executor is unavailable", null)
      return null
    }
    return executor
  }

  private fun audioProcessingOptions(call: MethodCall): AudioProcessingOptions =
    AudioProcessingOptions(
      AudioProcessingComponentOptions(
        call.argument<Boolean>("echoCancellation") ?: true,
        audioProcessingMode(call.argument<String>("echoCancellationMode")),
      ),
      AudioProcessingComponentOptions(
        call.argument<Boolean>("noiseSuppression") ?: true,
        audioProcessingMode(call.argument<String>("noiseSuppressionMode")),
      ),
      AudioProcessingComponentOptions(
        call.argument<Boolean>("autoGainControl") ?: true,
        audioProcessingMode(call.argument<String>("autoGainControlMode")),
      ),
      AudioProcessingComponentOptions(
        call.argument<Boolean>("highPassFilter") ?: false,
        audioProcessingMode(call.argument<String>("highPassFilterMode")),
      ),
    )

  private fun audioProcessingMode(value: String?): AudioProcessingMode = when (value) {
    "platform" -> AudioProcessingMode.PLATFORM
    "software" -> AudioProcessingMode.SOFTWARE
    else -> AudioProcessingMode.AUTOMATIC
  }

  private fun audioProcessingResultCodeString(code: AudioProcessingOptionsResult.Code): String = when (code) {
    AudioProcessingOptionsResult.Code.APPLIED -> "applied"
    AudioProcessingOptionsResult.Code.STORED -> "stored"
    AudioProcessingOptionsResult.Code.REJECTED_REMOTE_TRACK -> "unknown"
    AudioProcessingOptionsResult.Code.REJECTED_INVALID_COMBINATION -> "rejectedInvalidCombination"
    AudioProcessingOptionsResult.Code.REJECTED_PLATFORM_UNAVAILABLE -> "rejectedPlatformUnavailable"
    AudioProcessingOptionsResult.Code.APPLY_FAILED -> "applyFailed"
  }

  private fun handleGetAudioProcessingState(result: Result) {
    val factory = flutterWebRTCPlugin?.getPeerConnectionFactory()
    if (factory == null) {
      result.success(null)
      return
    }
    result.success(audioProcessingStateToMap(factory.audioProcessingState))
  }

  /**
   * 2026-10-10 ECHO (media-profile echo experiments, opt-in): see
   * GxMediaEchoTuning. Must run after WebRTC is initialized and before the
   * first room; the Dart side sends nothing for an "off" tuning.
   */
  private fun handleApplyMediaEchoTuning(call: MethodCall, result: Result) {
    val adm = flutterWebRTCPlugin?.audioDeviceModule
    if (adm == null) {
      result.error("noAudioDeviceModule", "WebRTC is not initialized yet", null)
      return
    }
    @Suppress("UNCHECKED_CAST")
    val args = call.arguments as? Map<String, Any?> ?: emptyMap()
    val report = GxMediaEchoTuning.apply(adm, args) { trials ->
      // Replaces libwebrtc's global field-trial string; the APM environment
      // reads it lazily when AEC3 is constructed (first capture).
      @Suppress("DEPRECATION")
      org.webrtc.PeerConnectionFactory.initializeFieldTrials(trials)
    }
    GxLog.i(TAG, "media echo tuning: $report")
    result.success(report)
  }

  /**
   * 0.14.0 recordable room audio (GxPlayoutProfile / GxPlayoutSwitch): the
   * listener (media) or seat (voice) profile, mid-call. The mode goes to
   * MODE_NORMAL only when the playout really plays as media, so a
   * voice-communication track never plays in MODE_NORMAL (the earpiece).
   * `configuration` only stores while no session is active (the connect's
   * start applies it). Replies after the steps ran, with the applied profile.
   */
  private fun handleSetAndroidPlayoutProfile(call: MethodCall, result: Result) {
    val media = call.argument<Boolean>("media") ?: false
    @Suppress("UNCHECKED_CAST")
    val configuration = call.argument<Map<String, Any?>>("configuration") ?: emptyMap()
    val manager = audioSwitchManager
    val replied = java.util.concurrent.atomic.AtomicBoolean(false)
    val later: (Long, () -> Unit) -> Unit = { delayMs, block ->
      // the session thread is gone after dispose: the old track is still released
      if (manager?.runOnSessionThreadDelayed(delayMs, block) != true) mainHandler.postDelayed(block, delayMs)
    }
    GxPlayoutSwitch.run(
      media = media,
      configuration = configuration,
      musicActive = com.gravitycompile.gravix_cloud.music.MusicMixerEngine.isActive(),
      session = manager?.let { m ->
        object : GxPlayoutSwitch.Session {
          override fun post(block: () -> Unit): Boolean = m.runOnSessionThread(block)
          override fun configure(configuration: Map<String, Any?>) = m.configure(configuration)
        }
      },
      swap = { wantMedia ->
        val adm = flutterWebRTCPlugin?.audioDeviceModule
        if (adm == null) {
          GxPlayoutProfile.Result(false, "noAudioDeviceModule")
        } else {
          GxPlayoutProfile.applyToModule(adm, wantMedia, later)
        }
      },
      reply = { report ->
        if (replied.compareAndSet(false, true)) {
          val am = applicationContext?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
          val out = LinkedHashMap(report)
          out["mode"] = am?.mode
          mainHandler.post { result.success(out) }
        }
      },
    )
  }

  private fun audioProcessingModeString(mode: AudioProcessingMode): String = when (mode) {
    AudioProcessingMode.PLATFORM -> "platform"
    AudioProcessingMode.SOFTWARE -> "software"
    AudioProcessingMode.AUTOMATIC -> "auto"
  }

  private fun audioProcessingImplementationString(implementation: AudioProcessingImplementation): String =
    when (implementation) {
      AudioProcessingImplementation.UNKNOWN -> "unknown"
      AudioProcessingImplementation.DISABLED -> "disabled"
      AudioProcessingImplementation.SOFTWARE -> "software"
      AudioProcessingImplementation.PLATFORM -> "platform"
      AudioProcessingImplementation.SOFTWARE_AND_PLATFORM -> "softwareAndPlatform"
    }

  private fun requestedToMap(requested: AudioProcessingComponentOptions?): Map<String, Any?>? =
    requested?.let {
      mapOf(
        "enabled" to it.isEnabled,
        "mode" to audioProcessingModeString(it.mode),
      )
    }

  private fun componentToMap(state: AudioProcessingComponentState): Map<String, Any?> = mapOf(
    "requested" to requestedToMap(state.requested),
    "isSoftwareResolved" to state.isSoftwareResolved,
    "isSoftwareActive" to state.isSoftwareActive,
    "isPlatformAvailable" to state.isPlatformAvailable,
    "isPlatformResolved" to state.isPlatformResolved,
    "isPlatformActive" to state.isPlatformActive,
    "effective" to audioProcessingImplementationString(state.effective),
  )

  private fun audioProcessingStateToMap(state: AudioProcessingState): Map<String, Any?> = mapOf(
    "hasAudioProcessingModule" to state.hasAudioProcessingModule,
    "echoCancellation" to componentToMap(state.echoCancellation),
    "noiseSuppression" to componentToMap(state.noiseSuppression),
    "autoGainControl" to componentToMap(state.autoGainControl),
    "highPassFilter" to componentToMap(state.highPassFilter),
  )

  // ── 0.4.15: microphone state, recorder routing (field report 2026-10-10) ──

  /**
   * WebRTC's recorder, reached by reflection: `audioInput` is a public field of
   * a package-private class (WebRtcAudioRecord) in the webrtc-sdk the app links,
   * so it is not visible at compile time. Null when unavailable.
   */
  private fun webRtcAudioRecord(): Any? = try {
    val adm = flutterWebRTCPlugin?.audioDeviceModule ?: return null
    adm.javaClass.getField("audioInput").get(adm)
  } catch (_: Throwable) {
    null
  }

  /** WebRTC's own AudioTrack is playing (reflection; false when unreadable). */
  private fun webRtcPlayoutRunning(): Boolean = try {
    val adm = flutterWebRTCPlugin?.audioDeviceModule
    val output = adm?.javaClass?.getField("audioOutput")?.get(adm)
    val field = output?.javaClass?.getDeclaredField("audioTrack")?.apply { isAccessible = true }
    (field?.get(output) as? android.media.AudioTrack)?.playState == android.media.AudioTrack.PLAYSTATE_PLAYING
  } catch (_: Throwable) {
    false
  }

  /**
   * Attributes of WebRTC's own playout track while it plays (the other-app
   * watcher must not count the room itself), or null. Called on the watcher
   * thread. Before API 30 AudioTrack does not expose its attributes: the
   * profile is inferred from the audio mode (media profile = MODE_NORMAL).
   */
  private fun ownPlayout(): OtherAppAudioPolicy.Player? = try {
    val adm = flutterWebRTCPlugin?.audioDeviceModule
    val output = adm?.javaClass?.getField("audioOutput")?.get(adm)
    val track = output?.javaClass?.getDeclaredField("audioTrack")?.apply { isAccessible = true }?.get(output)
      as? android.media.AudioTrack
    if (track == null || track.playState != android.media.AudioTrack.PLAYSTATE_PLAYING) {
      null
    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
      val a = track.audioAttributes
      OtherAppAudioPolicy.Player(a.usage, a.contentType, true)
    } else {
      val am = applicationContext?.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
      if (am?.mode == AudioManager.MODE_NORMAL) {
        OtherAppAudioPolicy.Player(android.media.AudioAttributes.USAGE_MEDIA, android.media.AudioAttributes.CONTENT_TYPE_UNKNOWN, true)
      } else {
        OtherAppAudioPolicy.Player(android.media.AudioAttributes.USAGE_VOICE_COMMUNICATION, android.media.AudioAttributes.CONTENT_TYPE_SPEECH, true)
      }
    }
  } catch (_: Throwable) {
    null
  }

  /**
   * Our own started players for the other-app watcher (watcher thread):
   * WebRTC's playout and the silent keep-alive. Merge 2026-10-11: the
   * keep-alive (USAGE_MEDIA in the media profile, started exactly when the
   * playout is not) read as another app and muteMicInBackground muted the user.
   */
  private fun ownPlayers(): List<OtherAppAudioPolicy.Player> = listOfNotNull(ownPlayout()) + keepAlive.ownPlayers()

  /**
   * 0.12.2: WebRTC's recorder state for the muted-publish close (reflection on
   * webrtc-sdk 150.7871.04's WebRtcAudioRecord). `nativeStart`: the engine asked for
   * recording (AudioState::AddSendingStream, it comes AFTER the publish returns);
   * `clientStart`: the app's start; `thread`: the record thread runs; `recording`: the
   * AudioRecord is RECORDING. Null when unreadable (another webrtc build).
   */
  private fun recorderNativeState(): Map<String, Boolean>? = try {
    val input = webRtcAudioRecord() ?: throw IllegalStateException("no recorder")
    fun f(name: String) = input.javaClass.getDeclaredField(name).apply { isAccessible = true }.get(input)
    mapOf(
      "nativeStart" to (f("nativeCalledStartRecording") as java.util.concurrent.atomic.AtomicBoolean).get(),
      "clientStart" to (f("clientCalledStartRecording") as java.util.concurrent.atomic.AtomicBoolean).get(),
      "thread" to (f("audioThread") != null),
      "recording" to ((f("audioRecord") as? AudioRecord)?.recordingState == AudioRecord.RECORDSTATE_RECORDING),
    )
  } catch (_: Throwable) {
    null
  }

  /** Audio session id of WebRTC's AudioRecord: > 0, 0 = none, -1 = unreadable. */
  private fun recorderSessionId(): Int = try {
    val input = webRtcAudioRecord() ?: return -1
    val field = input.javaClass.getDeclaredField("audioRecord").apply { isAccessible = true }
    (field.get(input) as? AudioRecord)?.audioSessionId ?: 0
  } catch (_: Throwable) {
    -1
  }

  /**
   * Chatroom model (7b): with SCO up, prefer the headset's SCO microphone on
   * WebRTC's recorder (applied to the running AudioRecord, no restart; this is
   * what moves a MIC-source capture, which setCommunicationDevice alone does
   * not); when it ends, clear the preference (null) so the platform picks
   * again. Main thread.
   */
  private fun pointRecorderAtBluetooth(engaged: Boolean) {
    val context = applicationContext ?: return
    try {
      val device: AudioDeviceInfo? = if (engaged) {
        val am = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
        am.getDevices(AudioManager.GET_DEVICES_INPUTS).firstOrNull { it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO }
          ?: return
      } else {
        null
      }
      val input = webRtcAudioRecord() ?: return
      val method = input.javaClass.getDeclaredMethod("setPreferredDevice", AudioDeviceInfo::class.java)
      method.isAccessible = true
      method.invoke(input, device)
      GxLog.i(TAG, "recorder preferred input: ${device?.productName ?: "platform default"}")
    } catch (t: Throwable) {
      GxLog.w(TAG, "could not point the recorder at the headset", t)
    }
  }

  override fun onMethodCall(@NonNull call: MethodCall, @NonNull result: Result) {
    when (call.method) {
      "h264EvenLayers" -> {
        // 0.15.0 round 4 (phones1 B2): every H.264 simulcast layer at an even size, in
        // flutter_webrtc's own encoder factory (GxH264EvenLayers). Called before each video
        // publish; idempotent. enabled=false (the rollback) leaves the wrappers passing through.
        val on = call.argument<Boolean>("enabled") ?: true
        GxH264EvenLayers.enabled = on
        val plugin = flutterWebRTCPlugin
        val handler = try {
          plugin?.let { p ->
            var c: Class<*>? = p.javaClass
            var found: Any? = null
            while (c != null && found == null) {
              found = try {
                c.getDeclaredField("methodCallHandler").apply { isAccessible = true }.get(p)
              } catch (_: NoSuchFieldException) {
                null
              }
              c = c.superclass
            }
            found
          }
        } catch (_: Throwable) {
          null
        }
        val status = if (on) GxH264EvenLayers.install(handler) else "off"
        GxH264EvenLayers.log(false, "H.264 even layers: $status")
        result.success(status)
      }

      "timeZoneId" -> {
        // 0.15.0: the IANA time-zone name for the SDK's region pick on a cold start
        // (Dart's DateTime only gives an offset and an abbreviation such as "+06").
        result.success(java.util.TimeZone.getDefault().id)
      }

      "startVisualizer" -> {
        handleStartVisualizer(call, result)
      }

      "stopVisualizer" -> {
        handleStopVisualizer(call, result)
      }

      "startAudioRenderer" -> {
        handleStartAudioRenderer(call, result)
      }

      "stopAudioRenderer" -> {
        handleStopAudioRenderer(call, result)
      }

      "setAudioProcessingOptions" -> {
        handleSetAudioProcessingOptions(call, result)
      }

      "startLocalRecording" -> {
        handleStartLocalRecording(call, result)
      }

      "stopLocalRecording" -> {
        handleStopLocalRecording(result)
      }

      "setMicrophoneMute" -> {
        handleSetMicrophoneMute(call, result)
      }

      "recorderNativeState" -> {
        result.success(recorderNativeState())
      }

      "setRecorderReleased" -> {
        handleSetRecorderReleased(call, result)
      }

      "recorderReleaseState" -> {
        result.success(MusicMicRelease.state(flutterWebRTCPlugin?.audioDeviceModule))
      }

      "fxConfigure" -> {
        @Suppress("UNCHECKED_CAST")
        val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
        result.success(GxVoiceFx.configure(flutterWebRTCPlugin, args))
      }

      "fxStats" -> {
        result.success(GxVoiceFx.stats())
      }

      "fxBenchmark" -> {
        @Suppress("UNCHECKED_CAST")
        val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
        GxVoiceFx.benchmark(args) { m -> mainHandler.post { result.success(m) } }
      }

      "nsDeviceFacts" -> {
        result.success(GxNoiseProcessor.deviceFacts(applicationContext))
      }

      "nsConfigure" -> {
        @Suppress("UNCHECKED_CAST")
        val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
        result.success(GxNoiseProcessor.configure(applicationContext, flutterWebRTCPlugin, args))
      }

      "nsBenchmark" -> {
        val budget = call.argument<Int>("budgetUs") ?: 3000
        GxNoiseProcessor.benchmark(applicationContext, budget) { m -> mainHandler.post { result.success(m) } }
      }

      "nsStats" -> {
        result.success(GxNoiseProcessor.stats())
      }

      // 0.11.4: GravixNoiseNative.getState() on Android = the flat nsStats map
      // (it returned null here before: the method was iOS-only)
      "nsGetState" -> {
        result.success(GxNoiseProcessor.stats())
      }

      "getAudioProcessingState" -> {
        handleGetAudioProcessingState(result)
      }

      "applyMediaEchoTuning" -> {
        handleApplyMediaEchoTuning(call, result)
      }

      "configureAndroidAudioSession" -> {
        @Suppress("UNCHECKED_CAST")
        val configuration = call.arguments as? Map<String, Any?> ?: emptyMap()
        audioSwitchManager?.configure(configuration)
        audioSwitchManager?.start()
        result.success(null)
      }

      "setAndroidPlayoutProfile" -> {
        handleSetAndroidPlayoutProfile(call, result)
      }

      "stopAndroidAudioSession" -> {
        audioSwitchManager?.stop()
        result.success(null)
      }

      "setAndroidSpeakerphoneOn" -> {
        val enable = call.argument<Boolean>("enable") ?: false
        val force = call.argument<Boolean>("force") ?: false
        audioSwitchManager?.setSpeakerphoneOn(enable, force)
        result.success(null)
      }

      // 0.4.15 mic state (7a/7c) and routes (7b/7d)
      "startMicMonitor" -> {
        val context = applicationContext
        if (context == null) {
          result.error("micMonitor", "plugin is not attached", null)
          return
        }
        val monitor = micMonitor ?: GxMicMonitor(context, ::recorderSessionId) { signals ->
          invokeOnChannel("onMicSignals", signals)
        }.also { micMonitor = it }
        // never blocks the main thread (see GxMicMonitor): the first signals
        // arrive as an onMicSignals event
        monitor.start()
        result.success(null)
      }

      "stopMicMonitor" -> {
        micMonitor?.stop()
        result.success(null)
      }

      // other-app audio (2026-10-10): only ever called when the app opted in
      "startOtherAppAudioMonitor" -> {
        val context = applicationContext
        if (context == null) {
          result.error("otherAppAudio", "plugin is not attached", null)
          return
        }
        val monitor = otherAppMonitor ?: GxOtherAppAudioMonitor(context, ::ownPlayers, { event ->
          invokeOnChannel("onOtherAppAudio", event)
        }).also { otherAppMonitor = it }
        monitor.start()
        result.success(null)
      }

      "stopOtherAppAudioMonitor" -> {
        otherAppMonitor?.stop()
        result.success(null)
      }

      // singer mode (2026-11-20): our NS/AGC/expander bypassed + the capture
      // source; voice processing, bitrate and DTX are Dart's (runtime, no
      // audio device module rebuild)
      "nsSetSingerMode" -> {
        val on = call.argument<Boolean>("on") ?: false
        val name = call.argument<String>("source")
        val unprocessed = Build.VERSION.SDK_INT >= 24 && try {
          (applicationContext?.getSystemService(android.content.Context.AUDIO_SERVICE) as? android.media.AudioManager)
            ?.getProperty(android.media.AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"
        } catch (_: Throwable) {
          false
        }
        val source = if (on) GxSingerSource.resolve(name, Build.VERSION.SDK_INT, unprocessed) else null
        @Suppress("UNCHECKED_CAST")
        GxNoiseProcessor.setSingerMode(on, source, GxSingerLevel.of((call.arguments as? Map<String, Any?>) ?: emptyMap()))
        captureSwitcher.setSingerSource(source)
        // the source is requested: the recorder restart runs on the module
        // thread and falls back to the original source if the phone refuses it
        result.success(mapOf("ok" to true, "sourceRequested" to source, "unprocessedSupported" to unprocessed))
      }

      "setOtherAppCaptureAction" -> {
        captureSwitcher.apply(OtherAppAudioPolicy.Action.parse(call.argument<String>("action")))
        result.success(null)
      }

      "reassertAudioSession" -> {
        audioSwitchManager?.reassert()
        result.success(null)
      }

      "getAudioRoutes" -> {
        val manager = audioSwitchManager
        if (manager == null) {
          result.success(mapOf("routes" to emptyList<String>(), "current" to "unknown"))
        } else {
          manager.routes { result.success(it) }
        }
      }

      "setAudioRoute" -> {
        val manager = audioSwitchManager
        if (manager == null) {
          result.success(mapOf("applied" to false, "reason" to "noSession"))
        } else {
          manager.selectRoute(call.argument<String>("route")) { result.success(it) }
        }
      }

      "setBackgroundKeepAlive" -> {
        keepAlive.setActive(call.argument<Boolean>("active") ?: false)
        result.success(null)
      }

      "setBluetoothChatroom" -> {
        audioSwitchManager?.setChatroom(
          call.argument<Boolean>("enabled") ?: false,
          call.argument<Boolean>("micActive") ?: false,
        )
        result.success(null)
      }

      "osVersionString" -> {
        result.success(Build.VERSION.RELEASE)
      }

      // MediaProjection foreground service (see ScreenCaptureService). Must be
      // started AFTER flutter_webrtc's requestCapturePermission() and BEFORE
      // getDisplayMedia(): Android 14 rejects getMediaProjection() without a
      // running mediaProjection-typed foreground service, and rejects that
      // service type before the user has consented.
      "startScreenCaptureService" -> {
        val context = applicationContext
        if (context == null) {
          result.error("screenCaptureServiceFailed", "plugin is not attached", null)
          return
        }
        ScreenCaptureService.start(
          context,
          title = call.argument<String>("notificationTitle"),
          text = call.argument<String>("notificationText"),
        ) { error ->
          mainHandler.post {
            if (error == null) {
              result.success(true)
            } else {
              result.error("screenCaptureServiceFailed", error, null)
            }
          }
        }
      }

      // Call foreground service (GravixCallService): disabled by default, the
      // Dart side calls these only when the app enabled it.
      "startCallService" -> {
        val context = applicationContext
        if (context == null || !isMainEngine) {
          result.error("callServiceFailed", if (context == null) "plugin is not attached" else "not the activity engine", null)
          return
        }
        GravixCallService.listener = callServiceListener
        val config = GravixCallService.Config(
          title = call.argument<String>("notificationTitle"),
          text = call.argument<String>("notificationText"),
          showLeaveAction = call.argument<Boolean>("showLeaveAction") ?: false,
          leaveLabel = call.argument<String>("leaveActionLabel"),
          micWanted = call.argument<Boolean>("microphone") ?: false,
          cameraWanted = call.argument<Boolean>("camera") ?: false,
        )
        GravixCallService.start(context, config) { outcome ->
          mainHandler.post {
            if (outcome.error == null) {
              result.success(callServiceReply(outcome))
            } else {
              result.error("callServiceFailed", outcome.error, null)
            }
          }
        }
      }

      "updateCallService" -> {
        if (!isMainEngine) {
          result.error("callServiceFailed", "not the activity engine", null)
          return
        }
        val outcome = GravixCallService.update(call.argument<Boolean>("microphone"), call.argument<Boolean>("camera"))
        result.success(callServiceReply(outcome))
      }

      "stopCallService" -> {
        if (isMainEngine) applicationContext?.let { GravixCallService.stop(it) }
        result.success(null)
      }

      "stopScreenCaptureService" -> {
        applicationContext?.let { ScreenCaptureService.stop(it) }
        result.success(null)
      }

      // Apple-only methods (configureNativeAudio, setAppleAudioSession*,
      // deactivateAppleAudioSession, setAppleAudioOutput, setMicrophoneMuteMode,
      // getMicrophoneMuteMode, setEngineAvailability, broadcastRequest*) have no
      // Android equivalent. The Dart side gates them by platform; answering
      // notImplemented here is the honest reply if something calls them anyway.
      else -> {
        result.notImplemented()
      }
    }
  }

  override fun onDetachedFromEngine(@NonNull binding: FlutterPlugin.FlutterPluginBinding) {
    channel.setMethodCallHandler(null)
    flutterEngine = null
    attached.remove(this)

    micMonitor?.dispose()
    micMonitor = null
    keepAlive.setActive(false)
    otherAppMonitor?.dispose()
    otherAppMonitor = null
    // queued before the executor shuts down: the capture goes back as built
    captureSwitcher.reset()
    if (isMainEngine) MusicMicRelease.restoreNow(flutterWebRTCPlugin?.audioDeviceModule, "engine detach")
    audioSwitchManager?.dispose()
    audioSwitchManager = null

    audioDeviceModuleExecutor?.shutdown()
    audioDeviceModuleExecutor = null

    applicationContext?.let { ScreenCaptureService.stop(it) }
    if (isMainEngine) {
      // the UI engine is going away: the call it started ends with it
      applicationContext?.let { GravixCallService.stop(it) }
      if (GravixCallService.listener === callServiceListener) GravixCallService.listener = null
    }
    isMainEngine = false
    applicationContext = null

    // Cleanup all processors
    audioProcessors.values.forEach { it.cleanup() }
    audioProcessors.clear()
  }

  private fun callServiceReply(outcome: GravixCallService.Outcome): Map<String, Any?> = mapOf(
    "types" to outcome.types,
    "typeNames" to CallServiceTypes.names(outcome.types),
    "error" to outcome.error,
  )

  companion object {
    private const val TAG = "GravixClientPlugin"

    /** Engines this plugin is attached to (UI engine plus any headless ones). */
    private val attached = java.util.concurrent.CopyOnWriteArraySet<GravixClientPlugin>()

    /**
     * One native event to every attached engine. Handed off to the main thread at once: WebRTC
     * calls some sinks with its recorder locks held. An engine whose Dart side does not listen
     * drops the event.
     */
    private fun broadcast(method: String, arguments: Map<String, Any?>) {
      val targets = attached.toList()
      if (targets.isEmpty()) return
      targets[0].mainHandler.post { targets.forEach { it.invokeOnChannel(method, arguments) } }
    }
  }
}

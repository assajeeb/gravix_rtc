// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

package com.gravitycompile.gravix_cloud.rtc

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Build
import com.gravitycompile.gravix_cloud.GxLog
import java.lang.reflect.Field
import java.util.WeakHashMap

/**
 * 0.14.0 recordable room audio (GravixRoomService(recordableAudio: true), opt-in).
 *
 * Android's AudioPlaybackCapture (the "internal audio" of a screen recorder)
 * never captures USAGE_VOICE_COMMUNICATION, and WebRTC's playout AudioTrack is
 * built with that usage (webrtc-sdk DEFAULT_USAGE) in MODE_IN_COMMUNICATION. A
 * listener (no live microphone) needs no echo cancellation, so it plays the
 * room as media (USAGE_MEDIA, ALLOW_CAPTURE_BY_ALL, MODE_NORMAL); a seat goes
 * back to the voice-communication profile, which the platform AEC needs.
 *
 * The switch, mid-call: webrtc-sdk 150.x `WebRtcAudioTrack.audioAttributes` is
 * a public field read when playout is initialised (the next playout start uses
 * it). While playout runs, the AudioTrack is replaced in place: a new track with
 * the same format, buffer and performance mode is built (WebRTC's own private
 * factory), started, and put into the private `audioTrack` field.
 * WebRtcAudioTrack.AudioTrackThread reads that field on every loop iteration
 * (bytecode of 150.7871.04: getfield audioTrack before each write), so its next
 * write goes to the new track; nothing in the native engine holds the Java
 * AudioTrack. flutter_webrtc swaps the same field for its output interceptor.
 * The old track is released only after [RETIRE_MS], when the playout thread
 * cannot be inside a write() on it any more; never paused before that (a
 * blocking write on a paused track would hang the playout thread).
 *
 * The result says which usage the playout REALLY has ([Result.mediaPlaying]):
 * the caller switches the audio mode to MODE_NORMAL only then, so a
 * voice-communication track never plays in MODE_NORMAL (the earpiece). Not
 * swapped (the attributes field is left as it was, so it keeps describing the
 * running track): a wrapped track (flutter_webrtc's AudioTrackInterceptor during
 * a local recording), a track that is not playing, any failure.
 *
 * WebRTC's stopPlayout runs on its own thread without a lock we could take. The
 * swap therefore re-checks the field right before writing it and, if playout
 * stopped in between, makes sure the field ends up null (a track left in it
 * makes every later initPlayout fail with "Conflict with existing AudioTrack").
 */
internal object GxPlayoutProfile {
  private const val TAG = "GxPlayoutProfile"

  /** Grace before the replaced AudioTrack is released (see the class doc). */
  const val RETIRE_MS = 600L

  /** How long a swap that raced stopPlayout waits for it to clear the field. */
  const val RACE_WAIT_MS = 200L

  /** What a profile asks of the playout track and the audio mode. Plain ints: JVM-testable. */
  data class Spec(
    val usage: Int,
    val contentType: Int,
    /** AudioAttributes.setAllowedCapturePolicy value (API 29+), null = leave the default. */
    val capturePolicy: Int?,
    val audioMode: Int,
  )

  /** The listener (media) or seat (voice-communication) profile. */
  fun spec(media: Boolean): Spec = if (media) {
    Spec(
      usage = AudioAttributes.USAGE_MEDIA,
      contentType = AudioAttributes.CONTENT_TYPE_MUSIC,
      capturePolicy = AudioAttributes.ALLOW_CAPTURE_BY_ALL,
      audioMode = AudioManager.MODE_NORMAL,
    )
  } else {
    Spec(
      usage = AudioAttributes.USAGE_VOICE_COMMUNICATION,
      contentType = AudioAttributes.CONTENT_TYPE_SPEECH,
      capturePolicy = null,
      audioMode = AudioManager.MODE_IN_COMMUNICATION,
    )
  }

  enum class Action {
    /** No AudioTrack: the attributes field is all; the next playout start uses it. */
    NEXT_PLAYOUT,

    /** Playing a plain AudioTrack of another usage: replace it in place. */
    HOT_SWAP,

    /** Already on the wanted usage. */
    UNCHANGED,

    /** A wrapped track (output interceptor) or one not playing: left as it is. */
    DEFERRED,
  }

  /** [currentUsage] null = unknown (treated as "another usage"). */
  fun action(
    trackPresent: Boolean,
    playing: Boolean,
    threadRunning: Boolean,
    plainAudioTrack: Boolean,
    currentUsage: Int?,
    wantedUsage: Int,
  ): Action = when {
    !trackPresent -> Action.NEXT_PLAYOUT
    currentUsage == wantedUsage -> Action.UNCHANGED
    !plainAudioTrack || !playing || !threadRunning -> Action.DEFERRED
    else -> Action.HOT_SWAP
  }

  /** Bytes for the replacement's buffer: the running track's capacity, at least the minimum. */
  fun bufferBytes(capacityFrames: Int?, channelCount: Int, minBufferBytes: Int): Int {
    val fromCapacity = if (capacityFrames != null && capacityFrames > 0) capacityFrames * channelCount * 2 else 0
    return maxOf(fromCapacity, minBufferBytes)
  }

  /**
   * WebRTC's playout as the switch sees it. [ReflectPort] is the real one;
   * tests use a fake (android.media classes are stubs on the JVM).
   */
  interface Port {
    fun track(): Any?
    fun setTrack(track: Any?)
    fun threadRunning(): Boolean
    fun playing(track: Any): Boolean
    fun plain(track: Any): Boolean

    /** The track's own usage where the platform exposes it (API 30+), else null. */
    fun platformUsage(track: Any): Int?

    /** Usage of the attributes field (what the next initPlayout builds), null = WebRTC's default. */
    fun fieldUsage(): Int?
    fun readField(): Any?
    fun restoreField(value: Any?)
    fun writeField(spec: Spec)

    /** A replacement for [old] with [spec]; throws when it cannot be built. Not started. */
    fun createReplacement(old: Any, spec: Spec): Any
    fun start(track: Any)
    fun stopAndRelease(track: Any)
    fun release(track: Any)
    fun sleep(ms: Long)
  }

  /**
   * [mediaPlaying]: the playout is (or, with no track, will start) on media
   * usage; only then may the mode go to MODE_NORMAL. [playout]: next | swapped |
   * unchanged | deferred | stopped | failed: ...
   */
  data class Result(val mediaPlaying: Boolean, val playout: String) {
    fun toMap(): Map<String, Any?> = mapOf("playout" to playout, "mediaPlaying" to mediaPlaying)
  }

  private val lock = Any()

  // Usage of tracks whose usage we know without the platform (API < 30): the
  // ones we built. Weak: WebRTC releases and drops its tracks on its own.
  private val knownUsage = WeakHashMap<Any, Int>()

  /** Tests only. */
  internal fun resetForTest() = synchronized(lock) { knownUsage.clear() }

  private fun usageOf(port: Port, track: Any): Int? =
    port.platformUsage(track) ?: synchronized(lock) { knownUsage[track] } ?: (port.fieldUsage() ?: AudioAttributes.USAGE_VOICE_COMMUNICATION)

  /**
   * Applies the [media] profile to [port]. Serialised (one switch at a time).
   * [later] runs the old track's release after [RETIRE_MS].
   */
  fun apply(port: Port, media: Boolean, later: (Long, () -> Unit) -> Unit): Result = synchronized(lock) {
    val spec = spec(media)
    val fieldBefore = port.readField()
    try {
      val old = port.track()
      if (old == null) {
        port.writeField(spec)
        return Result(media, "next")
      }
      val current = usageOf(port, old)
      val action = action(
        trackPresent = true,
        playing = port.playing(old),
        threadRunning = port.threadRunning(),
        plainAudioTrack = port.plain(old),
        currentUsage = current,
        wantedUsage = spec.usage,
      )
      when (action) {
        Action.NEXT_PLAYOUT -> Result(media, "next") // not reached: old != null
        Action.UNCHANGED -> {
          port.writeField(spec)
          Result(media, "unchanged")
        }
        Action.DEFERRED -> Result(current == AudioAttributes.USAGE_MEDIA, "deferred")
        Action.HOT_SWAP -> hotSwap(port, old, spec, fieldBefore, current, later)
      }
    } catch (t: Throwable) {
      port.restoreField(fieldBefore)
      val track = port.track()
      val mediaNow = track != null && usageOf(port, track) == AudioAttributes.USAGE_MEDIA
      Result(mediaNow, "failed: ${t.javaClass.simpleName} ${t.message}")
    }
  }

  private fun hotSwap(
    port: Port,
    old: Any,
    spec: Spec,
    fieldBefore: Any?,
    current: Int?,
    later: (Long, () -> Unit) -> Unit,
  ): Result {
    val media = spec.usage == AudioAttributes.USAGE_MEDIA
    val fresh = port.createReplacement(old, spec)
    try {
      port.start(fresh)
    } catch (t: Throwable) {
      port.stopAndRelease(fresh)
      throw t
    }
    // compare right before the write: the engine stopped or restarted playout meanwhile
    if (!port.threadRunning() || port.track() !== old) {
      port.stopAndRelease(fresh)
      return Result(current == AudioAttributes.USAGE_MEDIA, "deferred")
    }
    port.setTrack(fresh)
    port.writeField(spec)
    synchronized(lock) { knownUsage[fresh] = spec.usage }
    if (!port.threadRunning()) {
      // stopPlayout ran between the check and the write: it releases and clears
      // whatever the field holds. Wait for that; clear it ourselves if it read
      // the field before our write (otherwise every initPlayout fails).
      var waited = 0L
      while (port.track() === fresh && waited < RACE_WAIT_MS) {
        port.sleep(5)
        waited += 5
      }
      if (port.track() === fresh) {
        port.setTrack(null)
        port.stopAndRelease(fresh)
      }
      later(RETIRE_MS) { port.release(old) }
      return Result(media, "stopped")
    }
    later(RETIRE_MS) { port.release(old) }
    return Result(media, "swapped")
  }

  /** WebRTC's WebRtcAudioTrack of [adm] (an org.webrtc.audio.JavaAudioDeviceModule), by reflection. */
  class ReflectPort(adm: Any) : Port {
    private val output: Any = adm.javaClass.getField("audioOutput").get(adm)
      ?: throw IllegalStateException("no audioOutput")
    private val attrsField = field(output, "audioAttributes")
    private val trackField = field(output, "audioTrack")
    private val threadField: Field? = try {
      field(output, "audioThread")
    } catch (_: Throwable) {
      null
    }

    override fun track(): Any? = trackField.get(output)
    override fun setTrack(track: Any?) = trackField.set(output, track)
    override fun threadRunning(): Boolean = threadField?.get(output) != null
    override fun playing(track: Any): Boolean = (track as AudioTrack).playState == AudioTrack.PLAYSTATE_PLAYING
    override fun plain(track: Any): Boolean = track.javaClass == AudioTrack::class.java
    override fun platformUsage(track: Any): Int? =
      if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && plain(track)) (track as AudioTrack).audioAttributes.usage else null
    override fun fieldUsage(): Int? = (attrsField.get(output) as? AudioAttributes)?.usage
    override fun readField(): Any? = attrsField.get(output)
    override fun restoreField(value: Any?) = attrsField.set(output, value)

    override fun writeField(spec: Spec) {
      val previous = attrsField.get(output) as? AudioAttributes
      val b = AudioAttributes.Builder().setUsage(spec.usage).setContentType(spec.contentType)
      previous?.let { b.setFlags(it.flags) }
      if (spec.capturePolicy != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        b.setAllowedCapturePolicy(spec.capturePolicy)
      }
      attrsField.set(output, b.build())
    }

    override fun createReplacement(old: Any, spec: Spec): Any {
      val o = old as AudioTrack
      val sampleRate = o.sampleRate
      val channelConfig = o.channelConfiguration
      val capacity = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) o.bufferCapacityInFrames else null
      val bytes = bufferBytes(
        capacity,
        o.channelCount,
        AudioTrack.getMinBufferSize(sampleRate, channelConfig, AudioFormat.ENCODING_PCM_16BIT),
      )
      val lowLatency = try {
        field(output, "useLowLatency").getBoolean(output)
      } catch (_: Throwable) {
        false
      }
      val factory = if (lowLatency && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        "createAudioTrackOnOreoOrHigher"
      } else {
        "createAudioTrackBeforeOreo"
      }
      val b = AudioAttributes.Builder().setUsage(spec.usage).setContentType(spec.contentType)
      (attrsField.get(output) as? AudioAttributes)?.let { b.setFlags(it.flags) }
      if (spec.capturePolicy != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        b.setAllowedCapturePolicy(spec.capturePolicy)
      }
      val fresh = output.javaClass.getDeclaredMethod(
        factory,
        Int::class.javaPrimitiveType,
        Int::class.javaPrimitiveType,
        Int::class.javaPrimitiveType,
        AudioAttributes::class.java,
      ).apply { isAccessible = true }.invoke(null, sampleRate, channelConfig, bytes, b.build()) as AudioTrack
      if (fresh.state != AudioTrack.STATE_INITIALIZED) {
        fresh.release()
        throw IllegalStateException("replacement track not initialized")
      }
      return fresh
    }

    override fun start(track: Any) = (track as AudioTrack).play()

    override fun stopAndRelease(track: Any) {
      try {
        (track as AudioTrack).stop()
      } catch (_: Throwable) {
      }
      release(track)
    }

    override fun release(track: Any) {
      try {
        (track as AudioTrack).release()
      } catch (t: Throwable) {
        GxLog.w(TAG, "playout track release failed", t)
      }
    }

    override fun sleep(ms: Long) = Thread.sleep(ms)

    private companion object {
      fun field(target: Any, name: String): Field {
        var cls: Class<*>? = target.javaClass
        while (cls != null) {
          try {
            return cls.getDeclaredField(name).apply { isAccessible = true }
          } catch (_: NoSuchFieldException) {
            cls = cls.superclass
          }
        }
        throw NoSuchFieldException("${target.javaClass.name}.$name")
      }
    }
  }

  /** [apply] on WebRTC's module [adm]; a module that cannot be read reports failed (voice). */
  fun applyToModule(adm: Any, media: Boolean, later: (Long, () -> Unit) -> Unit): Result {
    val result = try {
      apply(ReflectPort(adm), media, later)
    } catch (t: Throwable) {
      Result(false, "failed: ${t.javaClass.simpleName} ${t.message}")
    }
    GxLog.i(TAG, "playout profile ${if (media) "media" else "voice"}: $result")
    return result
  }
}

/**
 * The listener/seat switch around [GxPlayoutProfile.apply], ordered on the
 * audio session thread. The audio mode goes to the media profile
 * (MODE_NORMAL) only when the playout really plays (or will start) as media;
 * otherwise the session stays on the voice profile (MODE_IN_COMMUNICATION),
 * and the reply says so (`applied` = "media" | "voice"). To voice: the mode
 * first, then the playout. A gone session thread (after dispose) still
 * replies (the switch then runs on the caller's thread).
 */
internal object GxPlayoutSwitch {
  interface Session {
    /** Posts to the session thread; false when it is gone. */
    fun post(block: () -> Unit): Boolean
    fun configure(configuration: Map<String, Any?>)
  }

  fun run(
    media: Boolean,
    configuration: Map<String, Any?>,
    musicActive: Boolean,
    session: Session?,
    swap: (Boolean) -> GxPlayoutProfile.Result,
    reply: (Map<String, Any?>) -> Unit,
  ) {
    fun answer(applied: Boolean, r: GxPlayoutProfile.Result?) {
      val m = LinkedHashMap<String, Any?>()
      m["media"] = media
      m["applied"] = if (applied) "media" else "voice"
      r?.let { m.putAll(it.toMap()) }
      reply(m)
    }
    if (media && musicActive) {
      // the room music's monitor picked its usage from the current mode
      // (MusicMixerEngine.monitorUsesMedia): stay on voice while it plays
      answer(false, GxPlayoutProfile.Result(false, "refused: music"))
      return
    }
    if (media) {
      val work = {
        val r = swap(true)
        if (r.mediaPlaying) session?.configure(configuration)
        if (session == null || !session.post { answer(r.mediaPlaying, r) }) answer(r.mediaPlaying, r)
      }
      if (session == null || !session.post(work)) work()
    } else {
      session?.configure(configuration)
      val work = { answer(false, swap(false)) }
      if (session == null || !session.post(work)) work()
    }
  }
}

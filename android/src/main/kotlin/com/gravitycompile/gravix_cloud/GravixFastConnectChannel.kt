package com.gravitycompile.gravix_cloud

import android.util.Log
import com.cloudwebrtc.webrtc.audio.AudioSwitchManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Channel: 'gravix.cloud/fast_connect'
 *
 * The small native side of the fast-connect work. It lives in its own class (the
 * package's registered plugin, MusicMixerPlugin, creates it) so that the music
 * mixer stays about music.
 *
 *   log {tag, line} -> null
 *       One logcat line under a FIXED tag. Dart's print() always lands under the
 *       tag `flutter`, mixed with everything else the engine says; the join
 *       timeline has to be greppable out of a production app's logcat by a
 *       script, in a RELEASE build,
 *       without parsing that. Log.i is not stripped from release builds.
 *       The caller decides what is in the line; nothing is added here.
 *       Deliberately NOT behind [GxLog]: the app opts into these lines
 *       (logJoinTimelines / gravixLogLine) to have them in a release build.
 *
 *   setLogLevel <int> -> Bool          (the app set GravixLog.level)
 *   setDefaultLogLevel <int> -> Bool   (an isolate's build default; false: ignored)
 *       Dart's GravixLog.level index (off 0, error 1, warn 2, info 3, debug 4)
 *       for [GxLog], the gate every other native log line of the plugin uses.
 *       A default is ignored once any isolate sent an explicit level.
 *
 *   applyWebrtcLogLevel -> String
 *       Re-applies GxWebrtcLogGate at the current level, then returns its
 *       result + libwebrtc state, e.g. "sinkNulled;julOff;loaded". The gate
 *       also follows GxLog (set at attach and on every level change; the sink
 *       applies from the next WebRTC initialize).
 *
 *   startCallAudio -> Bool     (candidate "earlyCallAudio")
 *   stopCallAudio  -> null
 *       flutter_webrtc activates Android call audio (audio focus,
 *       MODE_IN_COMMUNICATION, output route: Twilio AudioSwitch.activate()) the
 *       moment the FIRST remote audio track is added - and it does so with
 *       postAtFrontOfQueue on the MAIN looper, which is Flutter's platform
 *       thread. Measured on a 2201117TG: ~190 ms during which no platform-channel
 *       reply and no event reaches Dart, in the middle of the subscriber
 *       negotiation the first audio is waiting for. The only other thing that
 *       triggers the activation is opening the microphone, which a listener must
 *       not do. startCallAudio calls the SAME public entry point,
 *       AudioSwitchManager.instance.start(), with no capture, so the app can pay
 *       for it at connect() start, in parallel with WebSocket + ICE + DTLS. When
 *       the audio track then arrives, flutter_webrtc's own start() finds the
 *       switch active and does nothing.
 *       No reflection: `instance` and `start()`/`stop()` are public, and this
 *       module already compiles against flutter_webrtc (compileOnly) for the
 *       music mixer. Returns false when flutter_webrtc has not attached yet.
 *       flutter_webrtc itself calls stop() when the last peer connection is
 *       disposed; stopCallAudio is for a join that failed before one existed.
 */
class GravixFastConnectChannel(messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {

    private val channel = MethodChannel(messenger, "gravix.cloud/fast_connect").also {
        it.setMethodCallHandler(this)
        // libwebrtc's own logcat output: off with GxLog (off until Dart sends a
        // level), before flutter_webrtc's initialize can run.
        com.gravitycompile.gravix_cloud.rtc.GxWebrtcLogGate.register()
    }

    fun dispose() = channel.setMethodCallHandler(null)

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "log" -> {
                Log.i(call.argument<String>("tag") ?: "GRAVIX", call.argument<String>("line") ?: "")
                result.success(null)
            }
            "setLogLevel", "setDefaultLogLevel" -> {
                // GravixLog.level from Dart, as its index (off 0 .. debug 4):
                // set by the app, or an isolate's build default.
                // Replies whether it applied (a default is ignored once an
                // explicit level is in force); Dart forwards only applied levels
                // to the effects package.
                val applied = (call.arguments as? Number)?.let {
                    GxLog.setFromDart(it.toInt(), explicit = call.method == "setLogLevel")
                } ?: false
                result.success(applied)
            }
            "applyWebrtcLogLevel" -> {
                // Re-apply first: by now (after a peer connection) libwebrtc's
                // classes are loaded, so nothing can undo the level afterwards.
                com.gravitycompile.gravix_cloud.rtc.GxWebrtcLogGate.apply()
                result.success(com.gravitycompile.gravix_cloud.rtc.GxWebrtcLogGate.probe())
            }
            "startCallAudio" -> {
                val manager = AudioSwitchManager.instance
                if (manager == null) {
                    result.success(false)
                } else {
                    manager.start()
                    result.success(true)
                }
            }
            "stopCallAudio" -> {
                AudioSwitchManager.instance?.stop()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }
}

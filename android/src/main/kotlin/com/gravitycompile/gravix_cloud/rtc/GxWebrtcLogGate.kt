package com.gravitycompile.gravix_cloud.rtc

import com.cloudwebrtc.webrtc.MethodCallHandlerImpl
import com.gravitycompile.gravix_cloud.GxLog
import org.webrtc.GxWebrtcLogging
import java.util.logging.Level
import java.util.logging.Logger

/**
 * libwebrtc's own logcat output vs the SDK log level (2026-12-08).
 *
 * In webrtc-sdk 144/150 the RTC_LOG logcat gate (LoggingConfig.debug_severity)
 * is fixed at INFO and no API changes it, but the minimum severity starts at
 * NONE: nothing prints until something calls UpdateMinLogSeverity. That
 * trigger is flutter_webrtc's initialize, which injects its LogSink
 * (setInjectableLogger -> nativeInjectLoggable). So with the level off:
 *  - MethodCallHandlerImpl.logSink = null (saved, restored when the level is
 *    above off): flutter_webrtc then initializes without a Loggable;
 *  - the java.util.logging "org.webrtc.Logging" logger is OFF: with no Loggable,
 *    Java Logging.* falls back to it.
 * The sink change applies from the NEXT WebRTC (PeerConnectionFactory)
 * initialize: set the level before the first room. Set at plugin attach (GxLog
 * starts off), so a release app is covered before Dart sends anything.
 * Every step is guarded: another flutter_webrtc version must not crash.
 *
 * JUL order (0.14.0 fix, 2026-12-08): org.webrtc.Logging's static initializer
 * sets the "org.webrtc.Logging" JUL logger to Level.ALL. register() runs at
 * plugin attach, before PeerConnectionFactory loads that class, so the OFF set
 * there was undone at the first room: a release run showed "julOff" yet logged
 * NetworkMonitorAutoDetect lines (with the Wi-Fi IP) under tag
 * org.webrtc.Logging. apply() now initialises the class first (as the RN SDK
 * gate does), and the RTC core's applyWebrtcLogLevel re-applies after each peer
 * connection. Debug level still restores the saved level (ALL).
 */
object GxWebrtcLogGate {
  // org.webrtc.Logging.Severity ordinals.
  const val LS_VERBOSE = 0
  const val LS_INFO = 1
  const val LS_WARNING = 2
  const val LS_ERROR = 3
  const val LS_NONE = 4

  /** GxLog level -> libwebrtc severity: off none, error error, warn/info warning, debug info. */
  @JvmStatic
  fun severityFor(level: Int): Int = when {
    level <= GxLog.OFF -> LS_NONE
    level == GxLog.ERROR -> LS_ERROR
    level >= GxLog.DEBUG -> LS_INFO
    else -> LS_WARNING
  }

  // Strong reference: JUL keeps loggers weakly, a collected one loses its level.
  private val julLogger: Logger? = try { Logger.getLogger("org.webrtc.Logging") } catch (_: Throwable) { null }
  private var julSaved = false
  private var julSavedLevel: Level? = null

  // Class whose static init resets the JUL level (internal: tests swap in a fake).
  internal var webrtcLoggingClass = "org.webrtc.Logging"
  private var loggingClassLoaded = false

  private var sinkSaved = false
  private var savedSink: Any? = null // MethodCallHandlerImpl.LogSink; Any: no flutter_webrtc type in a field

  @Volatile
  var lastResult: String = "notApplied"
    private set

  @Volatile
  private var registered = false

  /** Follows GxLog from now on, starting with its current level (idempotent). */
  @JvmStatic
  @Synchronized
  fun register() {
    if (registered) return
    registered = true
    GxLog.addListener { apply(it) }
  }

  /** Applies [level]; returns e.g. "sinkNulled;julOff" or "sinkRestored;julRestored". Never throws. */
  @JvmStatic
  @Synchronized
  fun apply(level: Int = GxLog.level): String {
    val off = level <= GxLog.OFF
    val jul = try {
      val l = julLogger ?: throw IllegalStateException("no logger")
      loadWebrtcLogging()
      if (off) {
        if (!julSaved) {
          julSavedLevel = l.level
          julSaved = true
        }
        l.level = Level.OFF
        "julOff"
      } else if (julSaved) {
        l.level = julSavedLevel
        julSaved = false
        "julRestored"
      } else {
        "julKept"
      }
    } catch (t: Throwable) {
      "julError:${t.javaClass.simpleName}"
    }
    val sink = try {
      if (off) {
        if (!sinkSaved) {
          savedSink = MethodCallHandlerImpl.logSink
          sinkSaved = true
        }
        MethodCallHandlerImpl.logSink = null
        "sinkNulled"
      } else if (sinkSaved) {
        MethodCallHandlerImpl.logSink = savedSink as MethodCallHandlerImpl.LogSink?
        sinkSaved = false
        "sinkRestored"
      } else {
        "sinkKept"
      }
    } catch (t: Throwable) {
      "error:${t.javaClass.name}:${t.message}"
    }
    lastResult = "$sink;$jul"
    return lastResult
  }

  // Runs org.webrtc.Logging's static init now, so its Level.ALL lands before our
  // level, not after. Absent class (JVM tests, other flutter_webrtc): retried next apply.
  private fun loadWebrtcLogging() {
    if (loggingClassLoaded) return
    try {
      Class.forName(webrtcLoggingClass, true, GxWebrtcLogGate::class.java.classLoader)
      loggingClassLoaded = true
    } catch (_: Throwable) {
    }
  }

  /** Diagnostic for Dart's applyEngineLogGate: the last apply and whether libwebrtc is loaded. Never throws. */
  @JvmStatic
  fun probe(): String {
    val state = try { GxWebrtcLogging.state() } catch (t: Throwable) { "stateError:${t.javaClass.simpleName}" }
    return "$lastResult;$state"
  }

  /** Back to the start state (tests). */
  internal fun resetForTest() {
    try { if (julSaved) julLogger?.level = julSavedLevel } catch (_: Throwable) {}
    julSaved = false
    sinkSaved = false
    savedSink = null
    lastResult = "notApplied"
    webrtcLoggingClass = "org.webrtc.Logging"
    loggingClassLoaded = false
  }
}

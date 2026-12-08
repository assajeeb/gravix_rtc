package com.gravitycompile.gravix_cloud

import android.util.Log

/**
 * The plugin's native log gate (2026-12-08): every logcat line the plugin's own
 * Kotlin code writes goes through here, so the Dart-side `GravixLog.level`
 * decides what reaches logcat on Android too.
 *
 * Levels in the Dart order: off(0) < error(1) < warn(2) < info(3) < debug(4).
 * Default OFF: a release app prints nothing, even before Dart runs. Dart pushes
 * its level (`setLogLevel` on `gravix.cloud/fast_connect`) at its first log
 * decision and whenever the app changes it, so a debug app gets info.
 *
 * Not gated: the fast-connect channel's `log` method (the join-timeline lines,
 * `GravixRoomService.logJoinTimelines` / `gravixLogLine`), which an app opts into
 * to have them in a release build.
 */
object GxLog {
  const val OFF = 0
  const val ERROR = 1
  const val WARN = 2
  const val INFO = 3
  const val DEBUG = 4

  private val listeners = java.util.concurrent.CopyOnWriteArrayList<(Int) -> Unit>()

  @Volatile
  @JvmStatic
  var level: Int = OFF
    set(value) {
      val v = value.coerceIn(OFF, DEBUG)
      field = v
      for (l in listeners) runCatching { l(v) }
    }

  @Volatile
  private var explicitFromDart = false

  /**
   * A level from Dart. [explicit]: the app set it (`GravixLog.level = ...`), it
   * always applies. Otherwise it is an isolate's build default, which applies
   * only while no isolate has sent an explicit level: the gate is per process,
   * Dart's level per isolate (a second engine or a background isolate must not
   * undo the main isolate's choice). Returns whether it applied.
   */
  @JvmStatic
  @Synchronized
  fun setFromDart(value: Int, explicit: Boolean): Boolean {
    if (explicit) explicitFromDart = true else if (explicitFromDart) return false
    level = value
    return true
  }

  /** Back to the process start state (tests). */
  internal fun resetForTest() {
    explicitFromDart = false
    level = OFF
  }

  /**
   * [listener] gets the level now and on every change: for a native library
   * with its own log gate (libgxns_dfn).
   */
  @JvmStatic
  fun addListener(listener: (Int) -> Unit) {
    listeners.add(listener)
    runCatching { listener(level) }
  }

  /** Whether a line at [at] is printed now. */
  @JvmStatic
  fun allows(at: Int): Boolean = at != OFF && level >= at

  @JvmStatic
  @JvmOverloads
  fun e(tag: String, msg: String, tr: Throwable? = null): Int =
    if (!allows(ERROR)) 0 else if (tr == null) Log.e(tag, msg) else Log.e(tag, msg, tr)

  @JvmStatic
  @JvmOverloads
  fun w(tag: String, msg: String, tr: Throwable? = null): Int =
    if (!allows(WARN)) 0 else if (tr == null) Log.w(tag, msg) else Log.w(tag, msg, tr)

  @JvmStatic
  @JvmOverloads
  fun i(tag: String, msg: String, tr: Throwable? = null): Int =
    if (!allows(INFO)) 0 else if (tr == null) Log.i(tag, msg) else Log.i(tag, msg, tr)

  @JvmStatic
  @JvmOverloads
  fun d(tag: String, msg: String, tr: Throwable? = null): Int =
    if (!allows(DEBUG)) 0 else if (tr == null) Log.d(tag, msg) else Log.d(tag, msg, tr)

  /** Verbose maps to debug (the SDK has no finer level). */
  @JvmStatic
  @JvmOverloads
  fun v(tag: String, msg: String, tr: Throwable? = null): Int =
    if (!allows(DEBUG)) 0 else if (tr == null) Log.v(tag, msg) else Log.v(tag, msg, tr)

  // Lazy forms: the message is built only when the level lets it through
  // (string templates on hot or looping paths).
  inline fun e(tag: String, msg: () -> String) { if (allows(ERROR)) Log.e(tag, msg()) }
  inline fun w(tag: String, msg: () -> String) { if (allows(WARN)) Log.w(tag, msg()) }
  inline fun i(tag: String, msg: () -> String) { if (allows(INFO)) Log.i(tag, msg()) }
  inline fun d(tag: String, msg: () -> String) { if (allows(DEBUG)) Log.d(tag, msg()) }
}

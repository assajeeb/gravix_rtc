package org.webrtc;

/**
 * gravix_rtc (2026-12-08): read-only probe of libwebrtc's state for the
 * engine_log_gate diagnostic (NativeLibrary.isLoaded() is package-private).
 * Changes nothing: the engine log gate is GxWebrtcLogGate (flutter_webrtc's
 * LogSink + the JUL fallback logger). Logging.enableLogToDebugOutput must NOT
 * be called: it triggers UpdateMinLogSeverity, which is what turns the fixed
 * INFO logcat output on.
 */
public final class GxWebrtcLogging {
  private GxWebrtcLogging() {}

  /** "notLoaded", or "loaded" when libwebrtc is in the process. */
  public static String state() {
    return NativeLibrary.isLoaded() ? "loaded" : "notLoaded";
  }
}

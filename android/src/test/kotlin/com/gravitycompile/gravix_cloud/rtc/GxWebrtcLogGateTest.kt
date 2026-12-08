package com.gravitycompile.gravix_cloud.rtc

import com.gravitycompile.gravix_cloud.GxLog
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.logging.Level
import java.util.logging.Logger

class GxWebrtcLogGateTest {
  @After
  fun restore() = GxWebrtcLogGate.resetForTest()

  @Test
  fun levelToSeverity() {
    assertEquals(GxWebrtcLogGate.LS_NONE, GxWebrtcLogGate.severityFor(GxLog.OFF))
    assertEquals(GxWebrtcLogGate.LS_ERROR, GxWebrtcLogGate.severityFor(GxLog.ERROR))
    assertEquals(GxWebrtcLogGate.LS_WARNING, GxWebrtcLogGate.severityFor(GxLog.WARN))
    assertEquals(GxWebrtcLogGate.LS_WARNING, GxWebrtcLogGate.severityFor(GxLog.INFO))
    assertEquals(GxWebrtcLogGate.LS_INFO, GxWebrtcLogGate.severityFor(GxLog.DEBUG))
    assertEquals(GxWebrtcLogGate.LS_NONE, GxWebrtcLogGate.severityFor(-1))
  }

  @Test
  fun offTurnsTheJulFallbackOffAndRestoresIt() {
    // libwebrtc's Logging (on the test classpath via compileOnly) resets the level
    // in its static init: load it first, as in an app that sets its own level later.
    try { Class.forName("org.webrtc.Logging") } catch (_: Throwable) {}
    val jul = Logger.getLogger("org.webrtc.Logging")
    jul.level = Level.FINE
    val off = GxWebrtcLogGate.apply(GxLog.OFF)
    assertTrue(off, off.contains("julOff"))
    assertEquals(Level.OFF, jul.level)
    GxWebrtcLogGate.apply(GxLog.OFF) // twice: the saved level stays the app's
    val on = GxWebrtcLogGate.apply(GxLog.INFO)
    assertTrue(on, on.contains("julRestored"))
    assertEquals(Level.FINE, jul.level)
    jul.level = null
  }

  @Test
  fun offSurvivesWebrtcLoggingStaticInitLoadedLater() {
    // Release leak 2026-12-08: the gate set OFF at plugin attach, then
    // PeerConnectionFactory loaded org.webrtc.Logging, whose static init set the
    // logger back to ALL. The fake has the same static init and is loaded only
    // here: the gate must initialise it before setting OFF.
    val jul = Logger.getLogger("org.webrtc.Logging")
    GxWebrtcLogGate.webrtcLoggingClass = FakeWebrtcLoggingClinit::class.java.name
    val off = GxWebrtcLogGate.apply(GxLog.OFF)
    assertTrue(off, off.contains("julOff"))
    // First room: libwebrtc touches the class (already initialised -> no reset).
    Class.forName(FakeWebrtcLoggingClinit::class.java.name, true, javaClass.classLoader)
    assertEquals(Level.OFF, jul.level)
    assertTrue(FakeWebrtcLoggingClinit.initialised)
    // Debug toggle still restores the level libwebrtc set.
    val on = GxWebrtcLogGate.apply(GxLog.DEBUG)
    assertTrue(on, on.contains("julRestored"))
    assertEquals(Level.ALL, jul.level)
    jul.level = null
  }

  @Test
  fun sinkStepNeverThrowsWithoutFlutterWebrtc() {
    // JVM test: flutter_webrtc is compileOnly (absent at runtime here) -> an error
    // string, never an exception. With it present: sinkNulled / sinkRestored.
    val r = GxWebrtcLogGate.apply(GxLog.OFF)
    assertTrue(r, r.startsWith("sinkNulled") || r.startsWith("error:"))
    val p = GxWebrtcLogGate.probe()
    assertTrue(p, p.startsWith(r))
  }
}

/** Stand-in for org.webrtc.Logging's static init (createFallbackLogger: Level.ALL). */
class FakeWebrtcLoggingClinit {
  companion object {
    @JvmStatic
    var initialised = false

    init {
      Logger.getLogger("org.webrtc.Logging").level = Level.ALL
      initialised = true
    }
  }
}

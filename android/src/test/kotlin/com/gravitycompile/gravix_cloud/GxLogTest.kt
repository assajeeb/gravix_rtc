package com.gravitycompile.gravix_cloud

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class GxLogTest {
  @After
  fun restore() {
    GxLog.resetForTest()
  }

  @Test
  fun defaultIsOffAndPrintsNothing() {
    assertEquals(GxLog.OFF, GxLog.level)
    for (at in listOf(GxLog.ERROR, GxLog.WARN, GxLog.INFO, GxLog.DEBUG)) assertFalse(GxLog.allows(at))
    // Gated calls return before touching android.util.Log (not available on the JVM).
    assertEquals(0, GxLog.e("T", "x", RuntimeException()))
    assertEquals(0, GxLog.w("T", "x"))
    assertEquals(0, GxLog.i("T", "x"))
    assertEquals(0, GxLog.d("T", "x"))
    assertEquals(0, GxLog.v("T", "x"))
  }

  @Test
  fun levelOrderMatchesDart() {
    GxLog.level = GxLog.WARN
    assertTrue(GxLog.allows(GxLog.ERROR))
    assertTrue(GxLog.allows(GxLog.WARN))
    assertFalse(GxLog.allows(GxLog.INFO))
    assertFalse(GxLog.allows(GxLog.DEBUG))
    GxLog.level = GxLog.INFO
    assertTrue(GxLog.allows(GxLog.INFO))
    assertFalse(GxLog.allows(GxLog.DEBUG))
    GxLog.level = GxLog.DEBUG
    assertTrue(GxLog.allows(GxLog.DEBUG))
    assertFalse(GxLog.allows(GxLog.OFF))
    GxLog.level = GxLog.ERROR
    assertTrue(GxLog.allows(GxLog.ERROR))
    assertFalse(GxLog.allows(GxLog.WARN))
  }

  @Test
  fun outOfRangeIsClamped() {
    GxLog.level = 99
    assertEquals(GxLog.DEBUG, GxLog.level)
    GxLog.level = -3
    assertEquals(GxLog.OFF, GxLog.level)
  }

  @Test
  fun defaultFromAnIsolateNeverOverridesAnExplicitLevel() {
    GxLog.setFromDart(GxLog.INFO, explicit = false) // main isolate, debug build default
    assertEquals(GxLog.INFO, GxLog.level)
    GxLog.setFromDart(GxLog.DEBUG, explicit = true) // the app's choice
    GxLog.setFromDart(GxLog.OFF, explicit = false) // a second engine / background isolate
    assertEquals(GxLog.DEBUG, GxLog.level)
    GxLog.setFromDart(GxLog.WARN, explicit = true)
    assertEquals(GxLog.WARN, GxLog.level)
  }

  @Test
  fun listenersGetTheLevelNowAndOnChange() {
    val seen = mutableListOf<Int>()
    GxLog.addListener { seen.add(it) }
    GxLog.level = GxLog.WARN
    assertEquals(listOf(GxLog.OFF, GxLog.WARN), seen)
  }

  @Test
  fun lazyMessageIsNotBuiltWhenGated() {
    var built = false
    GxLog.i("T") { built = true; "x" }
    GxLog.w("T") { built = true; "x" }
    assertFalse(built)
  }
}

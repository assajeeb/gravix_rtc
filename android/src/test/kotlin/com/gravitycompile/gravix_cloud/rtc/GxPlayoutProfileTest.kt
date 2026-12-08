package com.gravitycompile.gravix_cloud.rtc

import android.media.AudioAttributes
import android.media.AudioManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * 0.14.0 recordable room audio: the listener plays the room as capturable
 * media, the seat stays on the voice-communication profile (platform AEC).
 */
class GxPlayoutProfileTest {
  @Test
  fun listenerProfileIsCapturableMediaInNormalMode() {
    val s = GxPlayoutProfile.spec(media = true)
    assertEquals(AudioAttributes.USAGE_MEDIA, s.usage)
    assertEquals(AudioAttributes.CONTENT_TYPE_MUSIC, s.contentType)
    assertEquals(AudioAttributes.ALLOW_CAPTURE_BY_ALL, s.capturePolicy)
    assertEquals(AudioManager.MODE_NORMAL, s.audioMode)
  }

  @Test
  fun seatProfileIsVoiceCommunicationInCommunicationMode() {
    val s = GxPlayoutProfile.spec(media = false)
    assertEquals(AudioAttributes.USAGE_VOICE_COMMUNICATION, s.usage)
    assertEquals(AudioAttributes.CONTENT_TYPE_SPEECH, s.contentType)
    assertNull(s.capturePolicy)
    assertEquals(AudioManager.MODE_IN_COMMUNICATION, s.audioMode)
  }

  private fun action(
    trackPresent: Boolean = true,
    playing: Boolean = true,
    threadRunning: Boolean = true,
    plain: Boolean = true,
    current: Int? = AudioAttributes.USAGE_VOICE_COMMUNICATION,
    wanted: Int = AudioAttributes.USAGE_MEDIA,
  ) = GxPlayoutProfile.action(trackPresent, playing, threadRunning, plain, current, wanted)

  @Test
  fun noTrackMeansTheNextPlayoutStartUsesTheField() {
    assertEquals(GxPlayoutProfile.Action.NEXT_PLAYOUT, action(trackPresent = false, playing = false, current = null))
  }

  @Test
  fun aPlayingPlainTrackOfAnotherUsageIsSwappedInPlace() {
    assertEquals(GxPlayoutProfile.Action.HOT_SWAP, action())
    assertEquals(
      GxPlayoutProfile.Action.HOT_SWAP,
      action(current = AudioAttributes.USAGE_MEDIA, wanted = AudioAttributes.USAGE_VOICE_COMMUNICATION),
    )
  }

  @Test
  fun theSameUsageIsLeftAlone() {
    assertEquals(GxPlayoutProfile.Action.UNCHANGED, action(current = AudioAttributes.USAGE_MEDIA))
  }

  @Test
  fun aWrappedOrStoppedTrackIsNotSwapped() {
    // flutter_webrtc's AudioTrackInterceptor (local recording of the room)
    assertEquals(GxPlayoutProfile.Action.DEFERRED, action(plain = false))
    assertEquals(GxPlayoutProfile.Action.DEFERRED, action(playing = false))
    assertEquals(GxPlayoutProfile.Action.DEFERRED, action(threadRunning = false))
  }

  @Test
  fun theReplacementBufferKeepsTheRunningCapacity() {
    // 960 frames stereo 16-bit = 3840 bytes, above a 1920-byte minimum
    assertEquals(3840, GxPlayoutProfile.bufferBytes(960, 2, 1920))
    // never below the platform minimum
    assertEquals(4096, GxPlayoutProfile.bufferBytes(960, 1, 4096))
    // capacity unknown (API < 24)
    assertEquals(1920, GxPlayoutProfile.bufferBytes(null, 2, 1920))
  }

  @Test
  fun theOldTrackOutlivesAnyWriteInFlight() {
    // a playout write blocks at most about one buffer (tens of ms)
    assertEquals(true, GxPlayoutProfile.RETIRE_MS >= 250)
  }

  // ── apply / hot swap on a fake WebRTC playout ──────────────────────────────

  private class T(val usage: Int, var playing: Boolean = true, val plain: Boolean = true) {
    var released = false
    var started = false
  }

  /** WebRtcAudioTrack as the switch sees it; [platformKnows] false = API < 30. */
  private class FakePort(
    var track: T?,
    var field: Int? = null,
    var thread: Boolean = true,
    val platformKnows: Boolean = true,
  ) : GxPlayoutProfile.Port {
    var failCreate = false
    var onSetTrack: (() -> Unit)? = null
    var onSleep: (() -> Unit)? = null
    val created = mutableListOf<T>()
    override fun track(): Any? = track
    override fun setTrack(track: Any?) {
      this.track = track as T?
      onSetTrack?.invoke()
    }
    override fun threadRunning() = thread
    override fun playing(track: Any) = (track as T).playing
    override fun plain(track: Any) = (track as T).plain
    override fun platformUsage(track: Any): Int? = if (platformKnows) (track as T).usage else null
    override fun fieldUsage(): Int? = field
    override fun readField(): Any? = field
    override fun restoreField(value: Any?) {
      field = value as Int?
    }
    override fun writeField(spec: GxPlayoutProfile.Spec) {
      field = spec.usage
    }
    override fun createReplacement(old: Any, spec: GxPlayoutProfile.Spec): Any {
      if (failCreate) throw IllegalStateException("no track")
      return T(spec.usage).also { created += it }
    }
    override fun start(track: Any) {
      (track as T).started = true
    }
    override fun stopAndRelease(track: Any) {
      (track as T).released = true
    }
    override fun release(track: Any) {
      (track as T).released = true
    }
    override fun sleep(ms: Long) {
      onSleep?.invoke()
    }
  }

  private val pending = mutableListOf<() -> Unit>()
  private val later: (Long, () -> Unit) -> Unit = { _, block -> pending += block }
  private val voice = AudioAttributes.USAGE_VOICE_COMMUNICATION
  private val media = AudioAttributes.USAGE_MEDIA

  @Before
  fun reset() {
    GxPlayoutProfile.resetForTest()
    pending.clear()
  }

  @Test
  fun noPlayoutWritesTheFieldAndCountsAsMedia() {
    val port = FakePort(track = null)
    val r = GxPlayoutProfile.apply(port, true, later)
    assertEquals("next", r.playout)
    assertTrue(r.mediaPlaying)
    assertEquals(media, port.field)
  }

  @Test
  fun aPlayingVoiceTrackIsSwappedAndTheOldOneReleasedLater() {
    val old = T(voice)
    val port = FakePort(track = old)
    val r = GxPlayoutProfile.apply(port, true, later)
    assertEquals("swapped", r.playout)
    assertTrue(r.mediaPlaying)
    val fresh = port.track as T
    assertEquals(media, fresh.usage)
    assertTrue(fresh.started)
    assertFalse("not while a write may be in flight", old.released)
    pending.forEach { it() }
    assertTrue(old.released)
    assertEquals(media, port.field)
  }

  @Test
  fun anInterceptorIsLeftAloneAndReportedAsVoice() {
    // flutter_webrtc's AudioTrackInterceptor: not a plain AudioTrack
    val wrapped = T(voice, plain = false)
    val port = FakePort(track = wrapped, platformKnows = false)
    val r = GxPlayoutProfile.apply(port, true, later)
    assertEquals("deferred", r.playout)
    assertFalse("the mode must stay IN_COMMUNICATION", r.mediaPlaying)
    assertSame(wrapped, port.track)
    assertNull("the field keeps describing the running track", port.field)
  }

  @Test
  fun aFailedReplacementRestoresTheFieldAndStaysVoice() {
    val port = FakePort(track = T(voice), field = voice).apply { failCreate = true }
    val r = GxPlayoutProfile.apply(port, true, later)
    assertTrue(r.playout, r.playout.startsWith("failed"))
    assertFalse(r.mediaPlaying)
    assertEquals(voice, port.field)
  }

  @Test
  fun playoutStoppedBeforeTheWriteIsNotOverwritten() {
    val old = T(voice)
    val port = FakePort(track = old)
    // WebRTC's stopPlayout cleared the field between our build and our write
    port.onSetTrack = null
    val swapStart = object : GxPlayoutProfile.Port by port {
      override fun start(track: Any) {
        port.start(track)
        port.thread = false
        port.track = null
      }
    }
    val r = GxPlayoutProfile.apply(swapStart, true, later)
    assertEquals("deferred", r.playout)
    assertNull("initPlayout must find no track", port.track)
    assertTrue(port.created.single().released)
  }

  @Test
  fun stopPlayoutRacingTheWriteLeavesNoTrackBehind() {
    val old = T(voice)
    val port = FakePort(track = old)
    // stopPlayout ends the playout thread right as we write, and had already
    // read the field: nobody else will clear our track
    port.onSetTrack = { port.thread = false; port.onSetTrack = null }
    val r = GxPlayoutProfile.apply(port, true, later)
    assertEquals("stopped", r.playout)
    assertNull(port.track)
    assertTrue(port.created.single().released)
    pending.forEach { it() }
    assertTrue(old.released)
  }

  @Test
  fun stopPlayoutThatTakesOurTrackIsNotDoubleCleared() {
    val old = T(voice)
    val port = FakePort(track = old)
    port.onSetTrack = { port.thread = false; port.onSetTrack = null }
    port.onSleep = { port.track = null } // stopPlayout releases and clears the field itself
    val r = GxPlayoutProfile.apply(port, true, later)
    assertEquals("stopped", r.playout)
    assertNull(port.track)
  }

  @Test
  fun belowApi30TheUsageOfOurOwnTrackIsKnown() {
    val port = FakePort(track = T(voice), platformKnows = false)
    assertEquals("swapped", GxPlayoutProfile.apply(port, true, later).playout)
    // a deferred voice request must not be mistaken for "already voice"
    val back = GxPlayoutProfile.apply(port, false, later)
    assertEquals("swapped", back.playout)
    assertEquals(voice, (port.track as T).usage)
  }

  @Test
  fun belowApi30ADeferredSwapDoesNotReadAsApplied() {
    val port = FakePort(track = T(voice, plain = false), platformKnows = false)
    assertEquals("deferred", GxPlayoutProfile.apply(port, true, later).playout)
    // the interceptor goes away (same voice track behind it): now it swaps
    port.track = T(voice)
    assertEquals("swapped", GxPlayoutProfile.apply(port, true, later).playout)
  }

  // ── the switch: mode only after a real media playout ───────────────────────

  private class FakeSession(var alive: Boolean = true) : GxPlayoutSwitch.Session {
    val log = mutableListOf<String>()
    val queue = ArrayDeque<() -> Unit>()
    override fun post(block: () -> Unit): Boolean {
      if (!alive) return false
      queue += block
      return true
    }
    override fun configure(configuration: Map<String, Any?>) {
      log += "configure ${configuration["androidAudioMode"]}"
    }
    fun drain() {
      while (queue.isNotEmpty()) queue.removeFirst()()
    }
  }

  private fun runSwitch(
    wantMedia: Boolean,
    session: FakeSession?,
    result: GxPlayoutProfile.Result,
    music: Boolean = false,
  ): Pair<Map<String, Any?>?, List<String>> {
    var reply: Map<String, Any?>? = null
    val log = session?.log ?: mutableListOf()
    GxPlayoutSwitch.run(
      media = wantMedia,
      configuration = mapOf("androidAudioMode" to if (wantMedia) "normal" else "inCommunication"),
      musicActive = music,
      session = session,
      swap = { m -> log += "swap $m"; result },
      reply = { reply = it },
    )
    session?.drain()
    return reply to log
  }

  @Test
  fun mediaSwapsFirstThenTheMode() {
    val (reply, log) = runSwitch(true, FakeSession(), GxPlayoutProfile.Result(true, "swapped"))
    assertEquals(listOf("swap true", "configure normal"), log)
    assertEquals("media", reply!!["applied"])
  }

  @Test
  fun aDeferredOrFailedSwapKeepsTheVoiceModeAndSaysSo() {
    for (r in listOf(
      GxPlayoutProfile.Result(false, "deferred"),
      GxPlayoutProfile.Result(false, "failed: x"),
      GxPlayoutProfile.Result(false, "noAudioDeviceModule"),
    )) {
      val (reply, log) = runSwitch(true, FakeSession(), r)
      assertEquals(listOf("swap true"), log)
      assertEquals("voice", reply!!["applied"])
      assertEquals(r.playout, reply["playout"])
    }
  }

  @Test
  fun voiceSetsTheModeFirst() {
    val (reply, log) = runSwitch(false, FakeSession(), GxPlayoutProfile.Result(false, "swapped"))
    assertEquals(listOf("configure inCommunication", "swap false"), log)
    assertEquals("voice", reply!!["applied"])
  }

  @Test
  fun roomMusicKeepsTheVoiceProfile() {
    val (reply, log) = runSwitch(true, FakeSession(), GxPlayoutProfile.Result(true, "swapped"), music = true)
    assertTrue(log.isEmpty())
    assertEquals("voice", reply!!["applied"])
    assertEquals("refused: music", reply["playout"])
  }

  @Test
  fun aGoneSessionThreadStillReplies() {
    val dead = FakeSession(alive = false)
    val (reply, _) = runSwitch(false, dead, GxPlayoutProfile.Result(false, "next"))
    assertEquals("voice", reply!!["applied"])
    val (reply2, _) = runSwitch(true, FakeSession(alive = false), GxPlayoutProfile.Result(true, "next"))
    assertEquals("media", reply2!!["applied"])
  }
}

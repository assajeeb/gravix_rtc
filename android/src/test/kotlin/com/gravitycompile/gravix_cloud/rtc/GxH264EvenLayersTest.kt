package com.gravitycompile.gravix_cloud.rtc

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.webrtc.SimulcastVideoEncoderFactory
import org.webrtc.VideoCodecInfo
import org.webrtc.VideoCodecStatus
import org.webrtc.VideoEncoder
import org.webrtc.VideoEncoderFactory
import org.webrtc.VideoFrame

// 0.15.0 round 4 (phones1 B2, the RN 0.8.0 fix ported): an 800x600 capture gives 540x405 /
// 180x135 H.264 layers; the hardware encoder refuses odd sizes and the layer falls off H.264.
class GxH264EvenLayersTest {
  private val lines = mutableListOf<String>()

  private class FakeBuffer(private val w: Int, private val h: Int) : VideoFrame.Buffer {
    var released = 0
    override fun getWidth() = w
    override fun getHeight() = h
    override fun toI420(): VideoFrame.I420Buffer? = null
    override fun retain() {}
    override fun release() { released++ }
    override fun cropAndScale(cropX: Int, cropY: Int, cropW: Int, cropH: Int, scaleW: Int, scaleH: Int): VideoFrame.Buffer =
      FakeBuffer(scaleW, scaleH)
  }

  private class FakeEncoder : VideoEncoder {
    var init: VideoEncoder.Settings? = null
    val frames = mutableListOf<Pair<Int, Int>>()
    override fun initEncode(settings: VideoEncoder.Settings, callback: VideoEncoder.Callback?): VideoCodecStatus {
      init = settings
      return VideoCodecStatus.OK
    }
    override fun release() = VideoCodecStatus.OK
    override fun encode(frame: VideoFrame, info: VideoEncoder.EncodeInfo?): VideoCodecStatus {
      frames.add(Pair(frame.buffer.width, frame.buffer.height))
      return VideoCodecStatus.OK
    }
    override fun setRateAllocation(allocation: VideoEncoder.BitrateAllocation?, frameRate: Int) = VideoCodecStatus.OK
    override fun getScalingSettings() = VideoEncoder.ScalingSettings.OFF
    override fun getImplementationName() = "fake"
  }

  private class FakeFactory : VideoEncoderFactory {
    val made = mutableListOf<FakeEncoder>()
    override fun createEncoder(info: VideoCodecInfo?): VideoEncoder = FakeEncoder().also { made.add(it) }
    override fun getSupportedCodecs(): Array<VideoCodecInfo> = arrayOf()
  }

  private fun settings(w: Int, h: Int) =
    VideoEncoder.Settings(2, w, h, 300, 30, 1, false, VideoEncoder.Capabilities(false))

  private val h264 = VideoCodecInfo("H264", hashMapOf<String, String>(), listOf<String>())
  private val vp8 = VideoCodecInfo("VP8", hashMapOf<String, String>(), listOf<String>())

  @Before
  fun setUp() {
    GxH264EvenLayers.enabled = true
    GxH264EvenLayers.sink = { lines.add(it) }
  }

  @After
  fun tearDown() {
    GxH264EvenLayers.enabled = true
    GxH264EvenLayers.sink = null
  }

  @Test
  fun roundsDownToEven() {
    assertEquals(Pair(540, 404), GxH264EvenLayers.even(540, 405))
    assertEquals(Pair(180, 134), GxH264EvenLayers.even(180, 135))
    assertEquals(Pair(2, 2), GxH264EvenLayers.even(1, 1))
    assertEquals(Pair(720, 540), GxH264EvenLayers.even(720, 540))
  }

  @Test
  fun anOddH264LayerIsInitialisedEvenAndFedScaledFrames() {
    val inner = FakeFactory()
    val enc = GxH264EvenLayers.EvenLayerFactory(inner).createEncoder(h264)!!
    assertEquals(VideoCodecStatus.OK, enc.initEncode(settings(540, 405), null))
    val fake = inner.made.single()
    assertEquals(540, fake.init!!.width)
    assertEquals(404, fake.init!!.height)
    assertTrue(lines.single().contains("H.264 layer 540x405 is odd: encoding 540x404"))
    val src = FakeBuffer(540, 405)
    enc.encode(VideoFrame(src, 0, 1L), null)
    assertEquals(listOf(Pair(540, 404)), fake.frames)
  }

  @Test
  fun anEvenLayerIsUntouched() {
    val inner = FakeFactory()
    val enc = GxH264EvenLayers.EvenLayerFactory(inner).createEncoder(h264)!!
    val s = settings(720, 540)
    enc.initEncode(s, null)
    assertSame(s, inner.made.single().init)
    enc.encode(VideoFrame(FakeBuffer(720, 540), 0, 1L), null)
    assertEquals(listOf(Pair(720, 540)), inner.made.single().frames)
    assertTrue(lines.isEmpty())
  }

  @Test
  fun offOrNotH264PassesThrough() {
    val inner = FakeFactory()
    val notH264 = GxH264EvenLayers.EvenLayerFactory(inner).createEncoder(vp8)
    assertSame(inner.made.single(), notH264)
    GxH264EvenLayers.enabled = false
    val enc = GxH264EvenLayers.EvenLayerFactory(inner).createEncoder(h264)!!
    val s = settings(540, 405)
    enc.initEncode(s, null)
    assertSame(s, inner.made.last().init)
  }

  @Test
  fun installWrapsTheSimulcastFactoryOnce() {
    val primary = FakeFactory()
    val fallback = FakeFactory()
    val simulcast = SimulcastVideoEncoderFactory(primary, fallback)
    assertEquals("wrapped=2", GxH264EvenLayers.installOn(simulcast))
    assertEquals("already", GxH264EvenLayers.installOn(simulcast))
    val f = SimulcastVideoEncoderFactory::class.java.getDeclaredField("primary").apply { isAccessible = true }
    val wrapped = f.get(simulcast) as VideoEncoderFactory
    assertTrue(wrapped is GxH264EvenLayers.EvenLayerFactory)
    wrapped.createEncoder(h264)!!.initEncode(settings(180, 135), null)
    assertEquals(134, primary.made.single().init!!.height)
  }

  @Test
  fun installWithoutFlutterWebrtcStateSaysWhy() {
    assertEquals("no encoder factory yet", GxH264EvenLayers.install(Any()))
    assertEquals("no encoder factory yet", GxH264EvenLayers.install(null))
  }
}

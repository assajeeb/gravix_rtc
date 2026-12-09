// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.
package com.gravitycompile.gravix_cloud.rtc

import com.gravitycompile.gravix_cloud.GxLog
import org.webrtc.VideoCodecInfo
import org.webrtc.VideoCodecStatus
import org.webrtc.VideoEncoder
import org.webrtc.VideoEncoderFactory
import org.webrtc.VideoFrame
import org.webrtc.WrappedNativeVideoEncoder

/**
 * 0.15.0 round 4 (2026-12-09 phones1 B2, the RN 0.8.0 fix ported): every H.264 simulcast layer
 * encoder gets an even size.
 *
 * libwebrtc aligns the top layer only, so a lower layer can get an odd size (an 800x600 capture
 * gives 540x405 / 180x135 layers). Android's hardware H.264 encoder refuses odd sizes
 * ("MediaCodec requires 2x2 alignment"); the layer then falls off H.264 (libvpx), which H.264
 * viewers cannot decode.
 *
 * flutter_webrtc owns the encoder factory (MethodCallHandlerImpl.videoEncoderFactory ->
 * CustomVideoEncoderFactory -> SimulcastVideoEncoderFactoryWrapper -> libwebrtc's
 * SimulcastVideoEncoderFactory). That last object reads its `primary` / `fallback` factories
 * each time it creates an encoder, so [install] wraps those two (reflection, no flutter_webrtc
 * change). An H.264 layer encoder whose size is odd is initialised at the size rounded down to
 * even (at most 1 px off; the picture is scaled, not cropped) and fed frames scaled to it.
 *
 * Rollback: [enabled] = false (Dart `GravixVideoEncoding.h264EvenLayers = false`, and
 * `GravixAutoRegion.rollbackTo0140()`): the wrappers pass everything through untouched. Read at
 * each layer (re)init.
 */
object GxH264EvenLayers {
  private const val TAG = "GravixVideo"

  @Volatile
  @JvmStatic
  var enabled: Boolean = true

  /** Tests: where the lines go instead of logcat. */
  @Volatile
  internal var sink: ((String) -> Unit)? = null

  internal fun log(warn: Boolean, line: String) {
    val s = sink
    if (s != null) {
      s(line)
      return
    }
    try {
      if (warn) GxLog.w(TAG, line) else GxLog.i(TAG, line)
    } catch (_: Throwable) {
      // never
    }
  }

  /** [w] x [h] rounded down to even (min 2). */
  @JvmStatic
  fun even(w: Int, h: Int): Pair<Int, Int> = Pair((w and 1.inv()).coerceAtLeast(2), (h and 1.inv()).coerceAtLeast(2))

  /** [s] with an even size; [s] itself when already even. */
  internal fun evenSettings(s: VideoEncoder.Settings): VideoEncoder.Settings {
    if (s.width % 2 == 0 && s.height % 2 == 0) return s
    val (w, h) = even(s.width, s.height)
    return VideoEncoder.Settings(
      s.numberOfCores,
      w,
      h,
      s.startBitrate,
      s.maxFramerate,
      s.numberOfSimulcastStreams,
      s.automaticResizeOn,
      s.capabilities,
    )
  }

  private fun field(cls: Class<*>, name: String): java.lang.reflect.Field? {
    var c: Class<*>? = cls
    while (c != null) {
      try {
        return c.getDeclaredField(name).apply { isAccessible = true }
      } catch (_: NoSuchFieldException) {
        c = c.superclass
      }
    }
    return null
  }

  private fun get(target: Any?, name: String): Any? {
    if (target == null) return null
    return field(target.javaClass, name)?.get(target)
  }

  /**
   * Wraps `primary` / `fallback` of [simulcast] (libwebrtc's SimulcastVideoEncoderFactory).
   * Idempotent. Returns what it did, for the log.
   */
  internal fun installOn(simulcast: Any): String {
    var wrapped = 0
    for (name in arrayOf("primary", "fallback")) {
      val f = field(simulcast.javaClass, name) ?: return "no field $name"
      val inner = f.get(simulcast) as? VideoEncoderFactory ?: return "$name not a factory"
      if (inner is EvenLayerFactory) continue
      f.set(simulcast, EvenLayerFactory(inner))
      wrapped++
    }
    return if (wrapped == 0) "already" else "wrapped=$wrapped"
  }

  /**
   * From flutter_webrtc's method call handler: its encoder factory's simulcast factory.
   * Null when flutter_webrtc has not initialised yet (no factory) or its layout changed.
   */
  @JvmStatic
  fun install(methodCallHandler: Any?): String {
    return try {
      val custom = get(methodCallHandler, "videoEncoderFactory") ?: return "no encoder factory yet"
      val wrapper = get(custom, "simulcastVideoEncoderFactoryWrapper") ?: return "no simulcast wrapper"
      val native = get(wrapper, "native") ?: return "no simulcast factory"
      installOn(native)
    } catch (t: Throwable) {
      "failed (${t.javaClass.simpleName})"
    }
  }

  internal class EvenLayerFactory(private val inner: VideoEncoderFactory) : VideoEncoderFactory {
    override fun createEncoder(info: VideoCodecInfo?): VideoEncoder? {
      val encoder = inner.createEncoder(info) ?: return null
      if (encoder is WrappedNativeVideoEncoder) return encoder
      if (info?.name?.equals("H264", ignoreCase = true) != true) return encoder
      return EvenLayerEncoder(encoder)
    }

    override fun getSupportedCodecs(): Array<VideoCodecInfo> = inner.supportedCodecs
  }

  internal class EvenLayerEncoder(private val encoder: VideoEncoder) : VideoEncoder {
    @Volatile private var size: Pair<Int, Int>? = null

    override fun initEncode(settings: VideoEncoder.Settings, callback: VideoEncoder.Callback?): VideoCodecStatus {
      val s = if (enabled) evenSettings(settings) else settings
      if (s !== settings) {
        log(true, "H.264 layer ${settings.width}x${settings.height} is odd: encoding ${s.width}x${s.height}")
        size = Pair(s.width, s.height)
      } else {
        size = null
      }
      return encoder.initEncode(s, callback)
    }

    override fun encode(frame: VideoFrame, info: VideoEncoder.EncodeInfo?): VideoCodecStatus {
      val target = size
      val buffer = frame.buffer
      if (target == null || (buffer.width == target.first && buffer.height == target.second)) {
        return encoder.encode(frame, info)
      }
      val scaled = buffer.cropAndScale(0, 0, buffer.width, buffer.height, target.first, target.second)
      try {
        return encoder.encode(VideoFrame(scaled, frame.rotation, frame.timestampNs), info)
      } finally {
        scaled.release()
      }
    }

    override fun release(): VideoCodecStatus = encoder.release()
    override fun setRateAllocation(allocation: VideoEncoder.BitrateAllocation?, frameRate: Int): VideoCodecStatus =
      encoder.setRateAllocation(allocation, frameRate)
    override fun setRates(rc: VideoEncoder.RateControlParameters?): VideoCodecStatus = encoder.setRates(rc)
    override fun getScalingSettings(): VideoEncoder.ScalingSettings = encoder.scalingSettings
    override fun getImplementationName(): String = encoder.implementationName
    override fun createNative(webrtcEnvRef: Long): Long = encoder.createNative(webrtcEnvRef)
    override fun isHardwareEncoder(): Boolean = encoder.isHardwareEncoder
    override fun getResolutionBitrateLimits(): Array<VideoEncoder.ResolutionBitrateLimits> =
      encoder.resolutionBitrateLimits
    override fun getEncoderInfo(): VideoEncoder.EncoderInfo = encoder.encoderInfo
  }
}

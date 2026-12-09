// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.
//
// 0.15.0 round 4 (2026-12-09 phones1 B2; the RN 0.8.0 fix ported): Android's hardware H.264
// encoder refuses odd frame sizes ("MediaCodec requires 2x2 alignment"). libwebrtc aligns only
// the top simulcast layer, so a camera that offers 800x600 gives 540x405 / 180x135 layers, the
// encoder init fails and the layer falls off H.264 (libvpx), which H.264 viewers cannot decode.
// The encoder factory is flutter_webrtc's; the plugin wraps its simulcast factory so each H.264
// layer encoder gets an even size (android/.../rtc/GxH264EvenLayers.kt). Log line:
// `[GravixVideo] H.264 layer 540x405 is odd: encoding 540x404`.
import 'package:flutter/services.dart';
import 'package:meta/meta.dart';

import '../logger.dart';
import '../support/platform.dart';

/// Switches of the video encoder (Android).
abstract final class GravixVideoEncoding {
  /// Every H.264 simulcast layer encoder gets an even size (rounded down, the picture scaled,
  /// not cropped). False: libwebrtc's sizes as given (0.14.0). Applied at each video publish.
  /// Also off with `GravixAutoRegion.rollbackTo0140()`.
  static bool h264EvenLayers = true;

  static void restoreDefaults() {
    h264EvenLayers = true;
  }
}

/// Tests: stands in for "this is Android" (null = the real platform).
@visibleForTesting
bool? gravixH264EvenLayersAndroidOverride;

/// Tells the Android plugin (before a video publish): install / switch the even-layer wrappers.
/// Never throws; nothing on other platforms.
Future<void> gravixApplyH264EvenLayers({bool? android}) async {
  try {
    if (!(android ?? gravixH264EvenLayersAndroidOverride ?? lkPlatformIs(PlatformType.android))) return;
    final status = await const MethodChannel(
      'gravix_client',
    ).invokeMethod<String>('h264EvenLayers', <String, dynamic>{'enabled': GravixVideoEncoding.h264EvenLayers});
    logger.fine('[GravixVideo] H.264 even layers: $status');
  } catch (_) {
    // an old plugin, a test without the channel: libwebrtc's sizes
  }
}

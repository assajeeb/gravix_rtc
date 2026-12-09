// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.

// 0.15.0 round 4 (phones1 B2, the RN 0.8.0 fix ported): before each video publish the Room asks
// the Android plugin to keep every H.264 simulcast layer at an even size (GxH264EvenLayers.kt);
// GravixVideoEncoding.h264EvenLayers = false or GravixAutoRegion.rollbackTo0140() sends
// enabled=false (the wrappers pass through: 0.14.0).
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_video_encoding.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(const MethodChannel('gravix_client'), (call) async {
      calls.add(call);
      return call.method == 'h264EvenLayers' ? 'wrapped=2' : null;
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(const MethodChannel('gravix_client'), null);
    GravixVideoEncoding.restoreDefaults();
    GravixAutoRegion.restoreDefaults();
    GravixStuckVideoRefresh.restoreDefaults();
  });

  List<Object?> evenCalls() => [
    for (final c in calls)
      if (c.method == 'h264EvenLayers') (c.arguments as Map)['enabled'],
  ];

  test('Android: a video publish asks for even H.264 layers first', () async {
    gravixH264EvenLayersAndroidOverride = true;
    addTearDown(() => gravixH264EvenLayersAndroidOverride = null);
    final room = Room();
    addTearDown(room.dispose);
    await room.gravixBeforeVideoPublish(TrackSource.camera);
    expect(evenCalls(), [true]);
  });

  test('off (switch or rollbackTo0140): enabled=false is sent', () async {
    gravixH264EvenLayersAndroidOverride = true;
    addTearDown(() => gravixH264EvenLayersAndroidOverride = null);
    GravixVideoEncoding.h264EvenLayers = false;
    await gravixApplyH264EvenLayers();
    GravixVideoEncoding.restoreDefaults();
    GravixAutoRegion.rollbackTo0140();
    expect(GravixVideoEncoding.h264EvenLayers, isFalse);
    await gravixApplyH264EvenLayers();
    expect(evenCalls(), [false, false]);
  });

  test('not Android: nothing is sent; a plugin without the method never throws', () async {
    await gravixApplyH264EvenLayers(android: false);
    expect(calls, isEmpty);
    messenger.setMockMethodCallHandler(
      const MethodChannel('gravix_client'),
      (call) async => throw MissingPluginException(),
    );
    await gravixApplyH264EvenLayers(android: true);
  });
}

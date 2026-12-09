// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.

// 0.15.0 round 4 (REVIEW2.md items 3, 6, 7; SPEC section 8 R11, R12):
//  - R12: one documented all-off call, GravixAutoRegion.rollbackTo0140(): every 0.15.0 switch
//    off (auto region, failover ladder, time-zone pick, retry hint, drain move, restart ladder,
//    and GravixStuckVideoRefresh), so the SDK behaves as 0.14.0. Round 3 needed two flags.
//  - R11: Room.connectToken(token): the token-only raw join (round 3 had only connect('', token)).
//  - item 3: GravixFleetRestartLadder.endWalk() ends a walk but keeps the drain exclusion.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_fleet_restart.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
import 'package:gravix_rtc/src/join/gravix_join_url.dart' show gravixClearRecentJoinUrlChoices;
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_video_encoding.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/region_url_provider.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart';

import '../support/fake_rtc.dart';

GravixRegionUrl snap(String region) => kGravixRegionSnapshot.firstWhere((e) => e.region == region);

String regionOfUrl(String url) {
  final m = RegExp(r'^wss://(?:scratch-)?([a-z]{3}[0-9])\.gravixcloud\.com/?$').firstMatch(url);
  return m?.group(1) ?? url;
}

/// A core engine that records each dial; [fail] may fail it.
class _DialEngine extends Engine {
  _DialEngine(this.fail)
    : super(
        connectOptions: const ConnectOptions(),
        roomOptions: const RoomOptions(),
        signalClient: SignalClient((uri, {options, headers, networkOptions, preconnected}) async {
          throw Exception('no network in tests');
        }),
      );
  final Object? Function(String region) fail;
  final dialled = <String>[];

  @override
  Future<void> connect(
    String url,
    String token, {
    ConnectOptions? connectOptions,
    RoomOptions? roomOptions,
    FastConnectOptions? fastConnectOptions,
    RegionUrlProvider? regionUrlProvider,
  }) async {
    dialled.add(url);
    final f = fail(regionOfUrl(url));
    if (f != null) throw f;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    gravixClearRegionMeasurement();
    GravixAutoRegion.restoreDefaults();
    GravixStuckVideoRefresh.restoreDefaults();
    gravixForgetRefusedRegions();
    gravixClearRecentJoinUrlChoices();
    gravixAutoRegionMeasurement = false;
    gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6));
    installRecoveryChannelMocks();
    messenger.setMockMethodCallHandler(Native.channel, (call) async => null);
  });
  tearDown(() {
    gravixTimeZoneOverride = () => null;
    GravixAutoRegion.restoreDefaults();
    GravixStuckVideoRefresh.restoreDefaults();
    GravixVideoEncoding.restoreDefaults();
    gravixForgetRefusedRegions();
    messenger.setMockMethodCallHandler(Native.channel, null);
  });

  List<String> marked() => [
    for (final e in kGravixRegionSnapshot)
      if (gravixRegionRecentlyRefused(e.url, region: e.region)) e.region,
  ]..sort();

  Future<({List<String> dialled, Object? error})> raw(
    Object? Function(String region) fail,
    Future<void> Function(Room room) join,
  ) async {
    final engine = _DialEngine(fail);
    final room = Room(engine: engine);
    room.gravixJoinMedia = GravixRoomMedia.audio;
    Object? error;
    try {
      await join(room);
    } catch (e) {
      error = e;
    }
    await room.dispose();
    return (dialled: [for (final u in engine.dialled) regionOfUrl(u)], error: error);
  }

  group('R12: GravixAutoRegion.rollbackTo0140()', () {
    test('turns every 0.15.0 switch off, the video watcher included', () {
      GravixAutoRegion.rollbackTo0140();
      expect(GravixAutoRegion.enabled, isFalse);
      expect(GravixAutoRegion.autoFailover, isFalse);
      expect(GravixAutoRegion.timeZonePick, isFalse);
      expect(GravixAutoRegion.retryHint, isFalse);
      expect(GravixAutoRegion.drainMove, isFalse);
      expect(GravixAutoRegion.restartLadder, isFalse);
      expect(GravixAutoRegion.failoverOn, isFalse);
      expect(GravixAutoRegion.timeZoneOn, isFalse);
      expect(GravixStuckVideoRefresh.enabled, isFalse);
      expect(GravixVideoEncoding.h264EvenLayers, isFalse); // (round 4, phones1 B2)
    });

    test('0.14.0 classes and memory: every status >= 400 refuses, nothing is remembered', () {
      GravixAutoRegion.rollbackTo0140();
      expect(gravixReasonForHttpStatus(400), ConnectionErrorReason.NotAllowed);
      expect(gravixReasonForHttpStatus(503), ConnectionErrorReason.NotAllowed);
      gravixNoteRegionRefused(snap('dac1').url, region: 'dac1', cause: 'x');
      expect(marked(), isEmpty);
    });

    test('a fleet join dials its url only (no ladder)', () async {
      GravixAutoRegion.rollbackTo0140();
      final r = await raw(
        (region) => region == 'dac1' ? WebSocketException('closed') : null,
        (room) => room.connect(snap('dac1').url, 'opaque'),
      );
      expect(r.dialled.first, 'dac1');
      expect(r.dialled, isNot(contains('blr1')));
    });

    test('the restart ladder and the drain walk do not walk', () {
      GravixAutoRegion.rollbackTo0140();
      final ladder = GravixFleetRestartLadder(names: () => kGravixRegionSnapshot);
      expect(ladder.next(snap('dac1').url, WebSocketException('closed')), isA<GravixRestartStop>());
    });

    test('the video watcher takes no step', () {
      GravixAutoRegion.rollbackTo0140();
      var looked = 0;
      final w = GravixReceiveWatcher(() {
        looked++;
        return const [];
      });
      w.tick(DateTime(2026));
      expect(looked, 0);
    });

    test('restoreDefaults() turns them on again', () {
      GravixAutoRegion.rollbackTo0140();
      GravixAutoRegion.restoreDefaults();
      GravixStuckVideoRefresh.restoreDefaults();
      expect(GravixAutoRegion.enabled && GravixAutoRegion.drainMove && GravixStuckVideoRefresh.enabled, isTrue);
    });
  });

  group('R11: Room.connectToken', () {
    test('a token-only raw join: the SDK picks (Dhaka -> dac1) and fails over', () async {
      final r = await raw(
        (region) => region == 'dac1'
            ? ConnectException('drained', reason: gravixReasonForHttpStatus(503), statusCode: 503)
            : null,
        (room) => room.connectToken('opaque'),
      );
      expect(r.error, isNull);
      expect(r.dialled.take(2), ['dac1', 'blr1']);
    });

    test('same dials as connect(\'\', token)', () async {
      Object? fail(String region) => region == 'dac1' ? WebSocketException('closed') : null;
      final a = await raw(fail, (room) => room.connectToken('opaque'));
      gravixForgetRefusedRegions();
      gravixClearRecentJoinUrlChoices();
      final b = await raw(fail, (room) => room.connect('', 'opaque'));
      expect(a.dialled, b.dialled);
    });

    test('after rollbackTo0140() a token-only join still dials a region (0.14.0 needed a url)', () async {
      GravixAutoRegion.rollbackTo0140();
      final r = await raw((region) => null, (room) => room.connectToken('opaque'));
      expect(r.error, isNull);
      expect(r.dialled, hasLength(1));
      expect(kGravixRegionSnapshot.map((e) => e.region), contains(r.dialled.single));
    });
  });

  test('item 3: endWalk() (a mid-session "staying on it") keeps the drain exclusion', () {
    final ladder = GravixFleetRestartLadder(names: () => kGravixRegionSnapshot, media: () => GravixRoomMedia.video);
    final first = ladder.startDrain(snap('dac1').url, [(region: 'blr1', url: snap('blr1').url)]);
    var at = first!;
    while (true) {
      final s = ladder.next(at, WebSocketException('closed'));
      if (s is GravixRestartNext) {
        at = s.url;
      } else {
        break;
      }
    }
    ladder.next(snap('blr1').url, WebSocketException('closed'));
    ladder.endWalk();
    gravixForgetRefusedRegions();
    final dialled = <String>[];
    at = snap('blr1').url;
    while (true) {
      final s = ladder.next(at, WebSocketException('closed'));
      if (s is! GravixRestartNext) break;
      dialled.add(regionOfUrl(s.url));
      at = s.url;
    }
    expect(dialled, isNotEmpty);
    expect(dialled, isNot(contains('dac1')));
  });
}

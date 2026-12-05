// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.12.5 (GravixFirstJoin.earlySignalConnect): while a join waits for the region
// measurement, home's first warm sample opens the signalling connection to home -- TCP +
// TLS only (a host standby), never a join. The pick lands on home: the join's upgrade
// takes it (`usedHost`). Elsewhere: closed at once. One at a time, fleet hosts only.
//
// Field 2026-12-05 (Redmi, LTE, fresh install): signalling connect to dac1 ~450 ms,
// started only after the pick.
//
// Nothing here dials: the standby pool's warm-up request is replaced.
import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/backend/gravix_token_provider.dart';
import 'package:gravix_rtc/src/connect/gravix_early_signal.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_cache.dart';
import 'package:gravix_rtc/src/connect/gravix_region_join_wait.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_prober.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_shortlist.dart';
import 'package:gravix_rtc/src/join/gravix_join_url.dart';
import 'package:gravix_rtc/src/room/gravix_room_service.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket/standby.dart';

// fleet hosts (never dialled: samples and the standby warm-up are seams)
const dac = GravixRegionUrl(region: 'dac1', url: 'wss://dac1.gravixcloud.com');
const sgp = GravixRegionUrl(region: 'sgp1', url: 'wss://scratch-sgp1.gravixcloud.com');
const blr = GravixRegionUrl(region: 'blr1', url: 'wss://blr1.gravixcloud.com');

Future<String?> _cell() async => 'cellular';

GravixJoinCredentials creds(String url, {String? home}) =>
    GravixJoinCredentials(token: 'jwt', url: url, homeRegion: home, fetchedAt: DateTime(2026));

GravixRegionDirectory directory(List<GravixRegionUrl> regions) => GravixRegionDirectory.fromJson({
  'regions': [
    for (final r in regions)
      {'region': r.region, 'url': r.url, 'est_rtt_ms': r.region == regions.first.region ? 20 : 70},
  ],
  'shortlist': [for (final r in regions) r.region],
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final lines = <String>[];
  final warmed = <String>[];
  GravixRegionMeasurementHandle? handle;

  setUp(() async {
    gravixClearRegionMeasurement();
    GravixRegionHomeGuard.restoreDefaults();
    GravixFirstJoin.restoreDefaults();
    GravixEarlySignal.reset();
    lines.clear();
    warmed.clear();
    GravixRegionLog.sink = lines.add;
    for (final ch in const ['dev.fluttercommunity.plus/device_info', 'dev.fluttercommunity.plus/package_info']) {
      messenger.setMockMethodCallHandler(MethodChannel(ch), (call) async => <String, dynamic>{});
    }
    for (final name in const [
      'com.ryanheise.audio_session',
      'com.ryanheise.android_audio_manager',
      'com.ryanheise.av_audio_session',
    ]) {
      messenger.setMockMethodCallHandler(
        MethodChannel(name),
        (call) async => switch (call.method) {
          'getDevices' => <dynamic>[],
          'getMode' => 0,
          'isBluetoothScoOn' => false,
          _ => null,
        },
      );
    }
    messenger.setMockMethodCallHandler(
      const MethodChannel('FlutterWebRTC.Method'),
      (call) async => call.method == 'getSources' ? <String, dynamic>{'sources': <dynamic>[]} : null,
    );
    // the pool's warm-up (TCP + TLS + HEAD) answers without a network
    GravixSignalStandby.warm = (io.HttpClient client, Uri uri) async {
      warmed.add(uri.host);
      return true;
    };
    await GravixSignalStandby.closeAll();
  });
  tearDown(() async {
    handle?.stop();
    handle = null;
    GravixRegionLog.sink = null;
    GravixEarlySignal.reset();
    GravixFirstJoin.restoreDefaults();
    GravixRegionHomeGuard.restoreDefaults();
    await GravixSignalStandby.closeAll();
  });
  String log() => lines.join('\n');
  List<String> early() => [
    for (final l in lines)
      if (l.startsWith('[GravixRegion] earlySignal')) l,
  ];

  /// A run from Dhaka: dac1 (home) answers at once, the others after [slow] a sample (or
  /// only after [gate]).
  GravixRegionMeasurementHandle start({
    Completer<void>? gate,
    Duration slow = const Duration(milliseconds: 60),
    List<GravixRegionUrl> regions = const [dac, sgp, blr],
    Map<String, int> ms = const {'dac1': 42, 'sgp1': 45, 'blr1': 113},
    GravixRegionListStore? store,
  }) => handle = gravixStartRegionMeasurement(
    regionsUrl: 'https://console.example.test/v1/regions',
    fetchDirectory: (_) async => directory(regions),
    sampler: (r) async {
      if (r.region != regions.first.region) {
        if (gate != null) await gate.future;
        await Future<void>.delayed(slow);
      }
      return Duration(milliseconds: ms[r.region]!);
    },
    store: store ?? GravixMemoryRegionListStore(),
    watchNetwork: false,
    refresh: Duration.zero,
    budget: const Duration(seconds: 5),
    networkType: _cell,
    networkKey: _cell,
  );

  group('the standby pool: closing one connection', () {
    test('only that (url, token); one still opening is closed when it lands', () async {
      expect(await GravixSignalStandby.open(dac.url, ''), isTrue);
      expect(await GravixSignalStandby.open(sgp.url, ''), isTrue);
      await GravixSignalStandby.close(dac.url, '');
      expect(GravixSignalStandby.state(dac.url, '').state, 'none');
      expect(GravixSignalStandby.state(sgp.url, '').isOpen, isTrue);

      final gate = Completer<void>();
      GravixSignalStandby.warm = (client, uri) async {
        await gate.future;
        return true;
      };
      final opening = GravixSignalStandby.open(blr.url, '');
      await Future<void>.delayed(Duration.zero);
      expect(GravixSignalStandby.state(blr.url, '').state, 'opening');
      await GravixSignalStandby.close(blr.url, '');
      gate.complete();
      await opening;
      await Future<void>.delayed(Duration.zero);
      expect(GravixSignalStandby.state(blr.url, '').isOpen, isFalse);
      expect(GravixSignalStandby.poolFull, isFalse);
    });
  });

  group('the rules', () {
    final opened = <String>[];
    final closed = <String>[];
    setUp(() {
      opened.clear();
      closed.clear();
      GravixEarlySignal.opener = (url, rtt) async {
        opened.add(url);
        return true;
      };
      GravixEarlySignal.closer = (url) async => closed.add(url);
      GravixEarlySignal.stateOf = (url) => const GravixStandbyState('none');
      GravixEarlySignal.poolFull = () => false;
    });

    test('one at a time; the pick on home keeps it, another pick closes it at once', () {
      expect(GravixEarlySignal.homeWarm(dac, 57), isTrue);
      expect(GravixEarlySignal.pendingUrl, dac.url);
      expect(GravixEarlySignal.homeWarm(sgp, 80), isFalse, reason: 'capped to one');
      expect(opened, [dac.url]);
      GravixEarlySignal.settle('${dac.url}/');
      expect(closed, isEmpty);
      expect(GravixEarlySignal.pendingUrl, isNull);
      expect(log(), contains('earlySignal open home=dac1 rtt=57 cause=home-first-warm'));
      expect(log(), contains('earlySignal keep home=dac1 cause=pick-home'));

      expect(GravixEarlySignal.homeWarm(dac, 57), isTrue);
      GravixEarlySignal.settle(sgp.url);
      expect(closed, [dac.url]);
      expect(log(), contains('earlySignal close home=dac1 cause=pick-elsewhere(scratch-sgp1.gravixcloud.com)'));
      GravixEarlySignal.settle(sgp.url); // nothing pending: nothing happens
      expect(closed, hasLength(1));
    });

    test('fleet hosts only, never a retired one', () {
      expect(
        GravixEarlySignal.homeWarm(const GravixRegionUrl(region: 'x', url: 'wss://rtc.my-app.example'), 10),
        isFalse,
      );
      expect(
        GravixEarlySignal.homeWarm(
          GravixRegionUrl(region: 'r', url: 'wss://${RetiredServerException.retiredHosts.first}'),
          10,
        ),
        isFalse,
      );
      expect(opened, isEmpty);
      expect(log(), contains('skip home=x cause=not-a-fleet-host'));
    });

    test('a host standby that exists already is not ours: nothing opened, nothing closed later', () {
      GravixEarlySignal.stateOf = (url) => const GravixStandbyState('open');
      expect(GravixEarlySignal.homeWarm(dac, 57), isFalse);
      GravixEarlySignal.settle(sgp.url);
      expect(opened, isEmpty);
      expect(closed, isEmpty);
      expect(log(), contains('cause=standby-exists(open)'));
    });

    test('a full standby pool: nothing opened (ours must not evict an app standby)', () {
      GravixEarlySignal.poolFull = () => true;
      expect(GravixEarlySignal.homeWarm(dac, 57), isFalse);
      expect(log(), contains('cause=standby-pool-full'));
    });

    test('no pick comes (the join ended): closed after the guard', () async {
      GravixEarlySignal.guard = const Duration(milliseconds: 40);
      expect(GravixEarlySignal.homeWarm(dac, 57), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(closed, [dac.url]);
      expect(log(), contains('cause=no-pick(40ms)'));
    });

    test('rollback: nothing is opened', () {
      GravixFirstJoin.earlySignalConnect = false;
      expect(GravixEarlySignal.homeWarm(dac, 57), isFalse);
      expect(opened, isEmpty);
      expect(early(), isEmpty);
    });
  });

  group('a join that waits for the measurement', () {
    test('home answers warm during the wait: opened before the pick; the pick is home; the join takes it', () async {
      final gate = Completer<void>();
      start(gate: gate); // sgp1 / blr1 never answer: the wait runs out
      final choice = await gravixJoinUrlAsync(creds(blr.url), wait: const Duration(milliseconds: 150));
      expect(choice.url, dac.url, reason: log());
      expect(warmed, ['dac1.gravixcloud.com'], reason: 'one connection, to home');
      final lines = early();
      expect(lines.first, contains('open home=dac1'), reason: log());
      expect(lines.last, contains('keep home=dac1 cause=pick-home'), reason: log());
      final openAt = log().indexOf('earlySignal open');
      final pickAt = log().indexOf('pick join ->');
      expect(openAt, lessThan(pickAt), reason: 'opened during the wait, before the pick');
      // no join was sent: a host standby has no token; the join's upgrade takes it
      expect(GravixSignalStandby.state(dac.url, '').isOpen, isTrue);
      final taken = await GravixSignalStandby.take(dac.url, 'jwt');
      expect(taken.outcome, 'usedHost');
      expect(taken.usable, isTrue);
      GravixSignalStandby.release(taken.client);
      gate.complete();
    });

    test('the pick lands elsewhere (this network\'s stored anchor): closed at once', () async {
      final at = DateTime.now().subtract(const Duration(minutes: 20)).millisecondsSinceEpoch;
      final r = {'region': 'sgp1', 'url': sgp.url, 'rttMs': 45};
      final store = GravixMemoryRegionListStore()
        ..write(
          'gravix.regionState:https://console.example.test/v1/regions:cellular',
          json.encode({
            'known': ['sgp1'],
            'cursor': 0,
            'measuredAtMs': at,
            'ttlMs': 600000,
            'best': r,
            'regions': [r],
            'anchor': {...r, 'atMs': at},
          }),
        );
      final gate = Completer<void>();
      start(gate: gate, store: store);
      final choice = await gravixJoinUrlAsync(creds(blr.url), wait: const Duration(milliseconds: 150));
      expect(choice.source, GravixJoinUrlSource.anchor, reason: log());
      expect(choice.url, sgp.url);
      expect(early().first, contains('open home=dac1'), reason: log());
      expect(
        early().last,
        contains('close home=dac1 cause=pick-elsewhere(scratch-sgp1.gravixcloud.com)'),
        reason: log(),
      );
      await Future<void>.delayed(Duration.zero);
      expect(GravixSignalStandby.state(dac.url, '').isOpen, isFalse);
      expect((await GravixSignalStandby.take(dac.url, 'jwt')).outcome, isNot('usedHost'));
      gate.complete();
    });

    test('a token region list without home: nothing opened', () async {
      start();
      await gravixJoinUrlAsync(
        GravixJoinCredentials(token: 'jwt', url: sgp.url, regionEntries: const [sgp, blr], fetchedAt: DateTime(2026)),
        wait: const Duration(seconds: 2),
      );
      expect(early(), isEmpty, reason: log());
      expect(warmed, isEmpty);
    });

    test('a join that cannot land on home opens nothing: a room home elsewhere, a home without its media', () async {
      start();
      final viewer = await gravixJoinUrlAsync(creds(sgp.url, home: 'sgp1'), wait: const Duration(seconds: 2));
      expect(viewer.source, GravixJoinUrlSource.home, reason: log());
      expect(early(), isEmpty, reason: log());
      expect(warmed, isEmpty);
    });

    test('GravixRoomService.connect: opened, kept for the pick; a dial that did not take it closes it', () async {
      final gate = Completer<void>();
      start(gate: gate);
      final connected = <String>[];
      final svc = GravixRoomService(
        regionProber: GravixRegionProber(probe: (url) async {}),
        regionDecisionCache: GravixRegionDecisionCache(),
        // (this seam dials nothing, so the kept connection is not taken)
        connectRoom: (room, url, token) async => connected.add(url),
        regionWait: const Duration(milliseconds: 150),
      );
      expect(await svc.connect(url: blr.url, token: 'opaque'), isTrue);
      expect(connected, [dac.url], reason: log());
      expect(early().first, contains('open home=dac1'), reason: log());
      expect(early().any((l) => l.contains('keep home=dac1 cause=pick-home')), isTrue, reason: log());
      expect(early().last, contains('close kept host=dac1.gravixcloud.com cause=join-ended (not used)'));
      expect(GravixEarlySignal.pendingUrl, isNull);
      await Future<void>.delayed(Duration.zero);
      expect(GravixSignalStandby.state(dac.url, '').isOpen, isFalse, reason: 'no socket left in the pool');
      gate.complete();
    });

    test('a warm-up never opens one; nor a join with a fresh measurement; nor the rollback', () async {
      final gate = Completer<void>();
      start(gate: gate);
      await gravixJoinUrlAsync(creds(blr.url), wait: const Duration(milliseconds: 120), earlySignal: false);
      expect(early(), isEmpty, reason: 'a warm-up');
      GravixFirstJoin.earlySignalConnect = false;
      await gravixJoinUrlAsync(creds(blr.url), wait: const Duration(milliseconds: 120));
      expect(early(), isEmpty, reason: 'rollback');
      expect(warmed, isEmpty);
      GravixFirstJoin.earlySignalConnect = true;
      gate.complete();
      await handle!.ready;
      lines.clear();
      final c = await gravixJoinUrlAsync(creds(blr.url), wait: const Duration(seconds: 2));
      expect(c.cause, 'cause=fresh');
      expect(early(), isEmpty, reason: 'no wait, nothing to overlap');
    });

    test('a url on another host: no wait, nothing opened', () async {
      final gate = Completer<void>();
      start(gate: gate);
      await gravixAwaitRegionForJoin(bound: const Duration(milliseconds: 120)); // the directory is in
      await gravixJoinUrlAsync(creds('wss://rtc.my-app.example'), wait: const Duration(milliseconds: 120));
      expect(early(), isEmpty);
      gate.complete();
    });

    test('a home on another host than the fleet (an app directory): nothing opened', () async {
      const a = GravixRegionUrl(region: 'dac1', url: 'wss://dac1.example.test');
      const b = GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1.example.test');
      final gate = Completer<void>();
      start(gate: gate, regions: const [a, b]);
      await gravixAwaitRegionForJoin(bound: const Duration(milliseconds: 60));
      await gravixJoinUrlAsync(creds(b.url), wait: const Duration(milliseconds: 150));
      expect(warmed, isEmpty);
      expect(early().where((l) => l.contains(' open ')), isEmpty, reason: log());
      gate.complete();
    });
  });
}

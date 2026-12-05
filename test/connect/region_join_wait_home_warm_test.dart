// 0.12.5: a join without a room home whose 800 ms wait ran out dials home at once when home
// already answered warm in the run still out (GravixRegionHomeGuard.homeWarmJoin). No extra wait.
//
// Field 2026-12-05, Redmi on Dhaka LTE, first start after an install (nothing cached):
// directory fetch ~300-400 ms + samples ~500-600 ms, so the run ended 75-190 ms after the
// join's wait in 3 of 4 starts and the join took the token's region (blr1, 113 ms)
// instead of dac1 (42 ms): `pick join -> blr1 source=token cause=no-measurement waited=800ms`.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/backend/gravix_token_provider.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_shortlist.dart';
import 'package:gravix_rtc/src/connect/gravix_region_cache.dart';
import 'package:gravix_rtc/src/connect/gravix_region_prober.dart';
import 'package:gravix_rtc/src/join/gravix_join_url.dart';
import 'package:gravix_rtc/src/room/gravix_room_service.dart';

const dac = GravixRegionUrl(region: 'dac1', url: 'wss://dac1.example.test');
const sgp = GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1.example.test');
const blr = GravixRegionUrl(region: 'blr1', url: 'wss://blr1.example.test');

Future<String?> _cell() async => 'cellular';

/// The verify app's listener: a token on blr1, no home region.
GravixJoinCredentials listener({String? url, String? home, List<GravixRegionUrl> regions = const []}) =>
    GravixJoinCredentials(
      token: 't',
      url: url ?? blr.url,
      homeRegion: home,
      regionEntries: regions,
      fetchedAt: DateTime(2026),
    );

/// The console's answer from Dhaka: dac1 nearest.
GravixRegionDirectory dhakaDirectory({bool dacAudioOnly = false}) => GravixRegionDirectory.fromJson({
  'regions': [
    {
      'region': 'dac1',
      'url': dac.url,
      'est_rtt_ms': 20,
      if (dacAudioOnly) 'media': ['audio'],
    },
    {'region': 'sgp1', 'url': sgp.url, 'est_rtt_ms': 70},
    {'region': 'blr1', 'url': blr.url, 'est_rtt_ms': 60},
  ],
  'shortlist': ['dac1', 'sgp1', 'blr1'],
  'shortlist_ttl_s': 600,
});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final lines = <String>[];
  GravixRegionMeasurementHandle? handle;

  setUp(() {
    gravixClearRegionMeasurement();
    GravixRegionHomeGuard.restoreDefaults();
    lines.clear();
    GravixRegionLog.sink = lines.add;
  });
  tearDown(() {
    handle?.stop();
    handle = null;
    GravixRegionLog.sink = null;
    GravixRegionHomeGuard.restoreDefaults();
  });

  String log() => lines.join('\n');
  String? pickLine() => lines.where((l) => l.startsWith('[GravixRegion] pick join')).lastOrNull;

  /// A run whose [fast] regions answer at once and whose other regions wait for [gate].
  GravixRegionMeasurementHandle start(
    Completer<void> gate, {
    Set<String> fast = const {'dac1'},
    Map<String, int> ms = const {'dac1': 42, 'sgp1': 108, 'blr1': 113},
    bool dacAudioOnly = false,
  }) => handle = gravixStartRegionMeasurement(
    regionsUrl: 'https://console.example.test/v1/regions',
    fetchDirectory: (_) async => dhakaDirectory(dacAudioOnly: dacAudioOnly),
    sampler: (r) async {
      if (!fast.contains(r.region)) await gate.future;
      return Duration(milliseconds: ms[r.region]!);
    },
    store: GravixMemoryRegionListStore(),
    watchNetwork: false,
    refresh: Duration.zero,
    budget: const Duration(seconds: 5),
    networkType: _cell,
    networkKey: _cell,
  );

  const bound = Duration(milliseconds: 150);

  Future<GravixJoinUrlChoice> joinPastBound(GravixJoinCredentials c, {GravixRoomMedia? media}) async {
    final watch = Stopwatch()..start();
    final choice = await gravixJoinUrlAsync(c, wait: bound, media: media);
    expect(watch.elapsedMilliseconds, lessThan(bound.inMilliseconds + 120), reason: 'no extra wait');
    return choice;
  }

  test('default: on; rollbackTo0123 turns it off', () {
    expect(GravixRegionHomeGuard.homeWarmJoin, isTrue);
    GravixRegionHomeGuard.rollbackTo0123();
    expect(GravixRegionHomeGuard.homeWarmJoin, isFalse);
  });

  test('the wait ran out, home answered warm, rivals still out: dac1, with no extra wait', () async {
    final gate = Completer<void>();
    start(gate);
    final c = await joinPastBound(listener());
    expect(c.region, 'dac1', reason: log());
    expect(c.url, dac.url);
    expect(c.source, GravixJoinUrlSource.homeWarm);
    expect(c.rttMs, 42);
    expect(pickLine(), contains('source=homeWarm'), reason: log());
    expect(pickLine(), contains('waited='), reason: log());
    expect(pickLine(), contains('home-warm(run in flight)'), reason: log());
    gate.complete();
  });

  test('a standby open at the token url does not take the join back', () async {
    final gate = Completer<void>();
    start(gate);
    final c = await joinPastBound(listener());
    expect(c.withStandby(standbyUrl: blr.url, pickedOpen: false, standbyOpen: true).url, dac.url);
    gate.complete();
  });

  // 0.12.5 (owner 2026-12-06, fleetUrlIsFallback): no warm home is not a reason to dial the
  // token's fleet url: the gateway's nearest region (source est). Rollback: the token url.
  test('home has not answered: no home-warm pick, whatever the rivals did', () async {
    final gate = Completer<void>();
    start(gate, fast: const {'sgp1', 'blr1'});
    expect(gravixRegionRunHomeWarm(), isNull);
    final c = await joinPastBound(listener());
    expect(c.source, GravixJoinUrlSource.est, reason: log());
    expect(c.url, dac.url);
    expect(pickLine(), isNot(contains('home-warm')), reason: log());
    GravixRegionHomeGuard.fleetUrlIsFallback = false;
    final before = await joinPastBound(listener());
    expect(before.source, GravixJoinUrlSource.token, reason: log());
    expect(before.url, blr.url);
    gate.complete();
  });

  test('a sampled rival ahead of home by the keep margin: no home-warm pick (the run decides)', () async {
    final gate = Completer<void>();
    // sgp1 never finishes its samples (the run stays out); blr1 answered 10 ms vs dac1 42 ms
    start(gate, fast: const {'dac1', 'blr1'}, ms: const {'dac1': 42, 'sgp1': 108, 'blr1': 10});
    final c = await joinPastBound(listener(url: sgp.url));
    expect(c.source, GravixJoinUrlSource.est, reason: log());
    expect(c.url, dac.url);
    GravixRegionHomeGuard.fleetUrlIsFallback = false;
    final before = await joinPastBound(listener(url: sgp.url));
    expect(before.source, GravixJoinUrlSource.token, reason: log());
    expect(before.url, sgp.url);
    gate.complete();
  });

  test('a sampled rival inside the margin does not stop it', () async {
    final gate = Completer<void>();
    start(gate, fast: const {'dac1', 'blr1'}, ms: const {'dac1': 42, 'sgp1': 108, 'blr1': 30});
    final c = await joinPastBound(listener(url: sgp.url));
    expect(c.region, 'dac1', reason: log());
    expect(c.source, GravixJoinUrlSource.homeWarm);
    gate.complete();
  });

  test('rollback: the 0.12.4 choice, the token url', () async {
    GravixRegionHomeGuard.rollbackTo0123();
    final gate = Completer<void>();
    start(gate);
    final c = await joinPastBound(listener());
    expect(c.source, GravixJoinUrlSource.token, reason: log());
    expect(c.url, blr.url);
    expect(pickLine(), isNot(contains('home-warm')), reason: log());
    gate.complete();
  });

  test('guard off: no home-warm pick; with the 0.12.5 url rule off too, the token url', () async {
    GravixRegionHomeGuard.enabled = false;
    final gate = Completer<void>();
    start(gate);
    final c = await joinPastBound(listener());
    expect(c.source, GravixJoinUrlSource.est, reason: log());
    expect(pickLine(), isNot(contains('home-warm')), reason: log());
    GravixRegionHomeGuard.fleetUrlIsFallback = false;
    final before = await joinPastBound(listener());
    expect(before.source, GravixJoinUrlSource.token, reason: log());
    gate.complete();
  });

  test('a token with a room home region stays with the est fallback', () async {
    final gate = Completer<void>();
    start(gate);
    final c = await joinPastBound(listener(home: 'blr1'));
    expect(c.source, GravixJoinUrlSource.est, reason: log());
    expect(pickLine(), contains('est-fallback'), reason: log());
    gate.complete();
  });

  test('a token url outside the fleet is never redirected', () async {
    final gate = Completer<void>();
    start(gate);
    final c = await joinPastBound(listener(url: 'wss://own.example.test'));
    expect(c.source, GravixJoinUrlSource.token, reason: log());
    expect(c.url, 'wss://own.example.test');
    gate.complete();
  });

  test('a token region list without home: the token url', () async {
    final gate = Completer<void>();
    start(gate);
    final c = await joinPastBound(listener(regions: const [blr, sgp]));
    expect(c.source, GravixJoinUrlSource.token, reason: log());
    expect(c.url, blr.url);
    gate.complete();
  });

  test('home does not take the join media (audio-only home, video join): not dialled', () async {
    final gate = Completer<void>();
    start(gate, dacAudioOnly: true);
    final c = await joinPastBound(listener(), media: GravixRoomMedia.video);
    expect(c.region, isNot('dac1'), reason: log());
    expect(c.source, isNot(GravixJoinUrlSource.homeWarm));
    gate.complete();
  });

  test('the run ended: the signal is dropped, and a measured answer is used as before', () async {
    final gate = Completer<void>()..complete();
    await start(gate).ready;
    expect(gravixRegionRunHomeWarm(), isNull);
    final c = await gravixJoinUrlAsync(listener(), wait: bound);
    expect(c.source, GravixJoinUrlSource.measured);
    expect(c.region, 'dac1');
  });

  group('GravixRoomService.connect (the path the phone took)', () {
    setUp(() {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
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
    });

    GravixRoomService service(List<String> connected) => GravixRoomService(
      regionProber: GravixRegionProber(probe: (url) async {}),
      regionDecisionCache: GravixRegionDecisionCache(),
      connectRoom: (room, url, token) async => connected.add(url),
      regionWait: bound,
    );

    test('home warm, the run still out: dac1, and the log says home-warm', () async {
      final gate = Completer<void>();
      start(gate);
      final connected = <String>[];
      expect(await service(connected).connect(url: blr.url, token: 'opaque'), isTrue);
      expect(connected, [dac.url], reason: log());
      expect(pickLine(), contains('join -> dac1 source=home-warm'), reason: log());
      gate.complete();
    });

    test('rollback: blr1 source=token, as on the phone', () async {
      GravixRegionHomeGuard.rollbackTo0123();
      final gate = Completer<void>();
      start(gate);
      final connected = <String>[];
      expect(await service(connected).connect(url: blr.url, token: 'opaque'), isTrue);
      expect(connected, [blr.url], reason: log());
      expect(pickLine(), contains('join -> blr1 source=token'), reason: log());
      gate.complete();
    });
  });
}

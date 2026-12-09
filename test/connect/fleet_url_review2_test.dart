// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.13.0, the second review of the "SDK chooses the region" change (2026-12-06,
// REVIEW-flutter-2) and the Redmi LTE first-join runs:
//  H1  no given-url fallback dial after a leave;
//  L1  the fallback is armed again for each join attempt;
//  M1  the 2-minute no-re-pick rule is keyed by url AND media; never doh1 for video;
//  L2  a raw connect to the audio-only url with unknown media stays an audio join;
//  M2  an app's own servers are never fleet, and nothing self-starts for them;
//  M3  the snapshot's early samples use probe_url;
//  L3  the speculative connection belongs to one join and is closed on leave / dispose;
//  the rollback switches, and the early home pick (cause=home-fast).
// The SDK's own measurement start is ON (the shipping default) behind its seam.
//
// Nothing here dials: lookups, the service's connect seam and a scripted engine.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/backend/gravix_token_provider.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_cache.dart';
import 'package:gravix_rtc/src/connect/gravix_early_signal.dart';
import 'package:gravix_rtc/src/connect/gravix_region_join_wait.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_prober.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_shortlist.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
import 'package:gravix_rtc/src/join/gravix_join_url.dart';
import 'package:gravix_rtc/src/join/gravix_prejoin.dart';
import 'package:gravix_rtc/src/room/gravix_room_service.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/region_url_provider.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart' show WebSocketException;
import 'package:gravix_rtc/src/rtc_core/src/support/websocket/standby_types.dart';

// doh1: the caller's nearest region (home), audio-only
const doh = GravixRegionUrl(region: 'doh1', url: 'wss://doh1.example.test');
const dac = GravixRegionUrl(region: 'dac1', url: 'wss://dac1.example.test');
const sgp = GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1.example.test');

/// A production fleet url (the compiled-in production list has it).
const fleetUrl = 'wss://fra1.gravixcloud.com';

Future<String?> _cell() async => 'cellular';

GravixRegionDirectory gulfDirectory() => GravixRegionDirectory.fromJson({
  'regions': [
    {
      'region': 'doh1',
      'url': doh.url,
      'est_rtt_ms': 15,
      'media': ['audio'],
    },
    {'region': 'dac1', 'url': dac.url, 'est_rtt_ms': 60},
    {'region': 'sgp1', 'url': sgp.url, 'est_rtt_ms': 90},
  ],
  'shortlist': ['doh1', 'dac1', 'sgp1'],
  'shortlist_ttl_s': 600,
});

GravixJoinCredentials creds(String url, {String? home}) =>
    GravixJoinCredentials(token: 't', url: url, homeRegion: home, fetchedAt: DateTime(2026));

ConnectException unauthorized() =>
    ConnectException('invalid token', reason: ConnectionErrorReason.NotAllowed, statusCode: 401);

class _DialEngine extends Engine {
  _DialEngine([this.script = const []])
    : super(
        connectOptions: const ConnectOptions(),
        roomOptions: const RoomOptions(),
        signalClient: SignalClient((uri, {options, headers, networkOptions, preconnected}) async {
          throw Exception('no network in tests');
        }),
      );
  final List<Object?> script;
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
    final i = dialled.length;
    dialled.add(url);
    final step = i < script.length ? script[i] : null;
    if (step is Future<void> Function()) return step();
    if (step != null) throw step;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final lines = <String>[];
  final autoStarts = <String>[];
  GravixRegionMeasurementHandle? handle;

  /// What the SDK's own start does, without a network: the directory at once; [fast]
  /// regions answer at once, the others after [gate].
  GravixRegionMeasurementHandle run(
    String regionsUrl, {
    Completer<void>? gate,
    Set<String> fast = const {},
    Map<String, int> ms = const {'doh1': 12, 'dac1': 48, 'sgp1': 95},
  }) => handle = gravixStartRegionMeasurement(
    regionsUrl: regionsUrl,
    fetchDirectory: (_) async => gulfDirectory(),
    sampler: (r) async {
      if (gate != null && !fast.contains(r.region)) await gate.future;
      return Duration(milliseconds: ms[r.region]!);
    },
    store: GravixMemoryRegionListStore(),
    watchNetwork: false,
    refresh: Duration.zero,
    budget: const Duration(seconds: 5),
    networkType: _cell,
    networkKey: _cell,
  );

  setUp(() {
    gravixClearRegionMeasurement();
    gravixClearRecentJoinUrlChoices();
    GravixRegionHomeGuard.restoreDefaults();
    GravixEarlySignal.reset();
    gravixRegionSnapshotOverride = null;
    lines.clear();
    GravixRegionLog.sink = lines.add;
    autoStarts.clear();
    // the shipping default; each test says what the SDK's start finds
    gravixAutoRegionMeasurement = true;
    gravixAutoRegionMeasurementStart = (u) {
      autoStarts.add(u);
      return run(u);
    };
    for (final ch in const ['dev.fluttercommunity.plus/device_info', 'dev.fluttercommunity.plus/package_info']) {
      messenger.setMockMethodCallHandler(MethodChannel(ch), (call) async => <String, dynamic>{});
    }
    messenger.setMockMethodCallHandler(Native.channel, (call) async => null);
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
  tearDown(() async {
    handle?.stop();
    handle = null;
    gravixActiveRegionMeasurement()?.stop();
    gravixAutoRegionMeasurementStart = null;
    gravixAutoRegionMeasurement = false; // as test/flutter_test_config.dart leaves it
    GravixRegionLog.sink = null;
    GravixRegionHomeGuard.restoreDefaults();
    GravixEarlySignal.reset();
    gravixRegionSnapshotOverride = null;
    messenger.setMockMethodCallHandler(Native.channel, null);
    await GravixPrejoin.debugEndAll();
  });

  String log() => lines.join('\n');

  const bound = Duration(milliseconds: 150);
  GravixRoomService service(List<String> connected, {Map<String, Object> fail = const {}}) => GravixRoomService(
    regionProber: GravixRegionProber(probe: (url) async {}),
    regionDecisionCache: GravixRegionDecisionCache(),
    connectRoom: (room, url, token) async {
      connected.add(url);
      final e = fail[url];
      if (e != null) throw e;
    },
    regionWait: bound,
  );

  Future<List<String>> raw(String url, {GravixRoomMedia? media, List<Object?> script = const []}) async {
    final engine = _DialEngine(script);
    final room = Room(engine: engine)..gravixJoinMedia = media;
    try {
      await room.connect(url, 'opaque', connectOptions: const ConnectOptions(joinRetries: 0));
    } finally {
      await room.dispose();
    }
    return engine.dialled;
  }

  group('H1: no fallback dial after a leave', () {
    test('disconnect() while the pick is dialled: the given url is not dialled', () async {
      late Room room;
      final engine = _DialEngine([
        () async {
          await room.disconnect();
          throw WebSocketException('connect superseded by a newer connect or a close');
        },
      ]);
      room = Room(engine: engine);
      await expectLater(
        room.connect(fleetUrl, 'opaque', connectOptions: const ConnectOptions(joinRetries: 0)),
        throwsA(isA<WebSocketException>()),
      );
      expect(engine.dialled, [dac.url], reason: log());
      expect(log(), contains('rawConnect no fallback dial cause=left-during-the-pick-dial'));
      await room.dispose();
    });

    test('no leave: the same failure still falls back (the check is the leave, not the error)', () async {
      // 0.15.0: the directory's next region (the app's fleet url is the last rung)
      expect(await raw(fleetUrl, script: [WebSocketException('refused')]), [dac.url, sgp.url], reason: log());
      // rollback: the given url, as 0.14.0
      gravixForgetRefusedRegions();
      GravixAutoRegion.enabled = false;
      final before = await raw(fleetUrl, script: [WebSocketException('refused')]);
      GravixAutoRegion.restoreDefaults();
      expect(before, [dac.url, fleetUrl], reason: log());
    });
  });

  group('L1: the fallback is armed again for each join attempt', () {
    test('pick fails, given url fails retryably, the retry: pick, then the given url again', () async {
      final engine = _DialEngine([
        WebSocketException('refused'),
        MediaConnectException(), // retryable: the join tries again
        WebSocketException('refused'),
      ]);
      final room = Room(engine: engine);
      await room.connect(fleetUrl, 'opaque', connectOptions: const ConnectOptions(joinRetries: 2));
      // 0.15.0: the fallback is the auto-region ladder's next region (sgp1), armed again too
      expect(engine.dialled, [dac.url, sgp.url, dac.url, sgp.url], reason: log());
      await room.dispose();
    });
  });

  group('M1: the no-re-pick rule is per url and media', () {
    test('an audio lookup picked doh1: a video connect to that url is picked again', () async {
      final c = await gravixJoinUrlAsync(
        creds(fleetUrl),
        media: GravixRoomMedia.audio,
        wait: const Duration(seconds: 2),
      );
      expect(c.url, doh.url, reason: log());
      expect(gravixIsRecentJoinUrlChoice(doh.url, media: GravixRoomMedia.audio), isTrue);
      expect(gravixIsRecentJoinUrlChoice(doh.url, media: GravixRoomMedia.video), isFalse);
      expect(gravixIsRecentJoinUrlChoice(doh.url), isFalse);
      expect(await raw(doh.url, media: GravixRoomMedia.video), [dac.url], reason: log());
      expect(await raw(doh.url, media: GravixRoomMedia.audio), [doh.url], reason: 'the same media: as it is');
    });

    test('a lookup without media answered doh1: a connect with unknown media never takes it', () async {
      await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.audio, wait: const Duration(seconds: 2));
      gravixClearRecentJoinUrlChoices();
      final c = gravixJoinUrl(creds(fleetUrl)); // media: null
      expect(c.url, doh.url, reason: 'the documented auto-detect answer: the fastest region');
      expect(gravixIsRecentJoinUrlChoice(doh.url), isFalse, reason: 'audio-only: not for a join that may carry video');
      expect(await raw(c.url), [dac.url], reason: log());
      // a region that takes video is dialled as it is
      gravixClearRecentJoinUrlChoices();
      final v = gravixJoinUrl(creds(fleetUrl), media: GravixRoomMedia.video);
      expect(v.url, dac.url);
      expect(await raw(v.url, media: GravixRoomMedia.video), [dac.url]);
    });
  });

  group('M1: a video lookup, then a raw connect that sets no media', () {
    test('a viewer: gravixJoinUrlAsync(home, video) then Room.connect(choice.url): dialled as it is', () async {
      gravixAutoRegionMeasurementStart = (u) => run(u, ms: const {'doh1': 40, 'dac1': 44, 'sgp1': 50});
      final choice = await gravixJoinUrlAsync(
        creds(fleetUrl, home: 'sgp1'),
        media: GravixRoomMedia.video,
        wait: const Duration(seconds: 2),
      );
      expect(choice.source, GravixJoinUrlSource.home, reason: log());
      expect(choice.url, sgp.url);
      expect(await raw(choice.url), [sgp.url], reason: 'media not set counts as video: the same pick');
      gravixClearRecentJoinUrlChoices();
      expect(await raw(choice.url), [dac.url], reason: 'without the note: picked again, no room home');
    });
  });

  group('L2: the app points a raw connect at the audio-only region itself', () {
    test('media unknown: an audio join, it stays on doh1; a video join never does', () async {
      await raw(fleetUrl, media: GravixRoomMedia.video); // the directory is in: doh1 is known as audio-only
      expect(await raw(doh.url), [doh.url], reason: log());
      expect(log(), contains('is audio-only, media unknown -> an audio join cause=audio-only-url'));
      expect(await raw(doh.url, media: GravixRoomMedia.audio), [doh.url]);
      expect(await raw(doh.url, media: GravixRoomMedia.video), [dac.url], reason: log());
      // any other fleet url with unknown media: video, never doh1
      expect(await raw(sgp.url), [dac.url], reason: log());
    });
  });

  group("M2: an app's own servers are never fleet", () {
    const own1 = GravixRegionUrl(region: 'a', url: 'wss://a.my-app.example');
    const own2 = GravixRegionUrl(region: 'b', url: 'wss://b.my-app.example');

    test('listed by its own measurement: not fleet, nothing started, dialled as given', () async {
      await gravixMeasureRegions(
        regionUrls: const [own1, own2],
        sampler: (r) async => Duration(milliseconds: r.region == 'a' ? 20 : 90),
        networkType: () async => 'wifi',
      );
      expect(gravixIsFleetUrl(own2.url), isFalse);
      expect(gravixIsFleetJoinUrl(own2.url), isFalse);
      final w = await gravixAwaitRegionForJoin(url: own2.url, bound: bound);
      expect(w.before, 'no-handle');
      expect(await raw(own2.url), [own2.url], reason: log());
      final connected = <String>[];
      expect(await service(connected).connect(url: own2.url, token: 'opaque'), isTrue);
      // (the service goes by the app's OWN measurement of its own servers, as before 0.12.5)
      expect(connected, [own1.url]);
      expect(autoStarts, isEmpty, reason: 'never the console for an app on its own servers');
    });

    test('listed by its own directory, the handle stopped: the same', () async {
      final h = gravixStartRegionMeasurement(
        regionsUrl: 'https://dir.my-app.example/regions',
        fetchDirectory: (_) async => GravixRegionDirectory.fromJson({
          'regions': [
            {'region': 'a', 'url': own1.url},
            {'region': 'b', 'url': own2.url},
          ],
        }),
        sampler: (r) async => Duration(milliseconds: r.region == 'a' ? 20 : 90),
        store: GravixMemoryRegionListStore(),
        watchNetwork: false,
        refresh: Duration.zero,
        networkType: _cell,
        networkKey: _cell,
      );
      await h.ready;
      h.stop();
      expect(gravixLastRegionDirectory(), isNotEmpty);
      expect(gravixLastRegionDirectoryIsConsole(), isFalse);
      expect(gravixIsFleetUrl(own2.url), isFalse);
      expect(await raw(own2.url), [own2.url], reason: log());
      expect(autoStarts, isEmpty);
    });

    test('its own directory, the run still out: the join waits for the app\'s run, as since 0.9.0', () async {
      final gate = Completer<void>();
      handle = gravixStartRegionMeasurement(
        regionsUrl: 'https://dir.my-app.example/regions',
        fetchDirectory: (_) async => GravixRegionDirectory.fromJson({
          'regions': [
            {'region': 'a', 'url': own1.url},
            {'region': 'b', 'url': own2.url},
          ],
        }),
        sampler: (r) async {
          await gate.future;
          return Duration(milliseconds: r.region == 'a' ? 20 : 90);
        },
        store: GravixMemoryRegionListStore(),
        watchNetwork: false,
        refresh: Duration.zero,
        budget: const Duration(seconds: 5),
        networkType: _cell,
        networkKey: _cell,
      );
      await gravixAwaitRegionForJoin(bound: const Duration(milliseconds: 30)); // the directory is in
      Timer(const Duration(milliseconds: 60), gate.complete);
      final w = await gravixAwaitRegionForJoin(url: own2.url, bound: const Duration(seconds: 2));
      expect(w.skipped, isNull, reason: 'listed by the app\'s own directory: waited for');
      expect(w.waited, greaterThan(const Duration(milliseconds: 30)));
      // a server nothing lists: no wait
      final other = await gravixAwaitRegionForJoin(url: 'wss://z.my-app.example', bound: const Duration(seconds: 2));
      expect(other.skipped, 'non-fleet-url');
      expect(autoStarts, isEmpty);
    });

    test('the console flag is set by a run that fetches the console, not by another', () async {
      gravixRegionSnapshotOverride = (_) => null;
      await gravixMeasureRegions(
        regionsUrl: kGravixDefaultRegionsUrl,
        fetchDirectory: (_) async => gulfDirectory(),
        sampler: (r) async => const Duration(milliseconds: 30),
        store: GravixMemoryRegionListStore(),
        networkType: _cell,
      );
      expect(gravixLastRegionDirectoryIsConsole(), isTrue);
      await gravixMeasureRegions(
        regionsUrl: 'https://dir.my-app.example/regions',
        fetchDirectory: (_) async => gulfDirectory(),
        sampler: (r) async => const Duration(milliseconds: 30),
        store: GravixMemoryRegionListStore(),
        networkType: _cell,
      );
      expect(gravixLastRegionDirectoryIsConsole(), isFalse);
    });

    test('only the console directory and the production list make a fleet url', () {
      const listed = GravixRegionUrl(region: 'x1', url: 'wss://x1.gravixcloud.run');
      gravixNoteRegionDirectory(const [listed]);
      expect(gravixIsFleetUrl(listed.url), isFalse, reason: 'not the console\'s directory');
      gravixNoteRegionDirectory(const [listed], console: true);
      expect(gravixIsFleetUrl(listed.url), isTrue);
      expect(gravixIsFleetUrl(fleetUrl), isTrue, reason: 'the production list');
      expect(gravixIsConsoleRegionsUrl(kGravixDefaultRegionsUrl), isTrue);
      expect(gravixIsConsoleRegionsUrl('https://dir.my-app.example/regions'), isFalse);
      expect(gravixIsConsoleRegionsUrl('https://$kGravixDomain.evil.example/v1/regions'), isFalse);
    });
  });

  group('M3: the snapshot samples use probe_url', () {
    const probeDac = 'https://dac1.example.test/v1/region-probe';
    const probeSgp = 'https://sgp1.example.test/v1/region-probe';
    GravixRegionDirectory live({String sgpProbe = probeSgp}) => GravixRegionDirectory.fromJson({
      'regions': [
        {'region': 'dac1', 'url': dac.url, 'probe_url': probeDac, 'est_rtt_ms': 20},
        {'region': 'sgp1', 'url': sgp.url, 'probe_url': sgpProbe, 'est_rtt_ms': 70},
      ],
      'shortlist': ['dac1', 'sgp1'],
    });
    Future<Map<String, Set<String?>>> measure(GravixRegionDirectory directory) async {
      gravixRegionSnapshotOverride = (_) => const [
        GravixRegionUrl(region: 'dac1', url: 'wss://dac1.example.test', probeUrl: probeDac),
        GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1.example.test', probeUrl: probeSgp),
      ];
      final seen = <String, Set<String?>>{};
      await gravixMeasureRegions(
        regionsUrl: 'https://console.example.test/v1/regions',
        fetchDirectory: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          return directory;
        },
        sampler: (r) async {
          seen.putIfAbsent(r.region, () => {}).add(r.probeUrl);
          return const Duration(milliseconds: 30);
        },
        store: GravixMemoryRegionListStore(),
        networkType: _cell,
      );
      return seen;
    }

    test('every early sample is timed on the probe endpoint', () async {
      final seen = await measure(live());
      expect(log(), contains('snapshot sampling dac1,sgp1 before the directory'));
      expect(seen, {
        'dac1': {probeDac},
        'sgp1': {probeSgp},
      }, reason: log());
    });

    test('the live probe_url differs from the snapshot: that region is sampled again on the live one', () async {
      const moved = 'https://probe-sgp1.example.test/v1/region-probe';
      final seen = await measure(live(sgpProbe: moved));
      expect(seen['sgp1'], contains(moved), reason: log());
      expect(log(), contains('not-in-snapshot=sgp1'));
      final m = gravixRegionMeasurement()!;
      expect(m.regions.firstWhere((r) => r.region == 'sgp1').ok, isTrue);
    });

    test('the compiled-in snapshot has a probe_url on the same host for every region', () {
      for (final r in kGravixRegionSnapshot) {
        expect(r.probeUrl, 'https://${Uri.parse(r.url).host}/v1/region-probe');
      }
    });
  });

  group('L3: the speculative connection belongs to one join', () {
    final opened = <String>[];
    final closed = <String>[];
    var state = 'none';
    const home = GravixRegionUrl(region: 'dac1', url: 'wss://dac1.gravixcloud.com');
    setUp(() {
      opened.clear();
      closed.clear();
      state = 'none';
      GravixEarlySignal.opener = (url, rtt) async {
        opened.add(url);
        state = 'open';
        return true;
      };
      GravixEarlySignal.closer = (url) async {
        closed.add(url);
        state = 'none';
      };
      GravixEarlySignal.stateOf = (url) => GravixStandbyState(state);
      GravixEarlySignal.poolFull = () => false;
    });

    test("another join's pick does not decide about it", () {
      final a = Object(), b = Object();
      expect(GravixEarlySignal.homeWarm(home, 30, owner: a), isTrue);
      GravixEarlySignal.settle('wss://scratch-sgp1.gravixcloud.com', owner: b);
      expect(closed, isEmpty, reason: "b's pick elsewhere does not close a's connection");
      expect(GravixEarlySignal.pendingUrl, home.url);
      GravixEarlySignal.release(b);
      expect(closed, isEmpty);
      GravixEarlySignal.settle(home.url, owner: a);
      expect(closed, isEmpty);
      expect(log(), contains('keep home=dac1 cause=pick-home'));
    });

    test('kept, then the join leaves without dialling: closed; after a dial that took it: nothing to close', () async {
      final a = Object();
      GravixEarlySignal.homeWarm(home, 30, owner: a);
      await Future<void>.delayed(Duration.zero);
      GravixEarlySignal.settle(home.url, owner: a);
      GravixEarlySignal.release(a, why: 'leave');
      expect(closed, [home.url]);
      expect(log(), contains('close kept host=dac1.gravixcloud.com cause=leave (not used)'));

      closed.clear();
      GravixEarlySignal.homeWarm(home, 30, owner: a);
      await Future<void>.delayed(Duration.zero);
      GravixEarlySignal.settle(home.url, owner: a);
      state = 'none'; // the join's dial took it out of the pool
      GravixEarlySignal.release(a);
      expect(closed, isEmpty);
    });

    test('still pending when the join leaves: closed', () {
      final a = Object();
      GravixEarlySignal.homeWarm(home, 30, owner: a);
      GravixEarlySignal.release(a, why: 'dispose');
      expect(closed, [home.url]);
      expect(log(), contains('close home=dac1 cause=dispose'));
    });

    test('kept and never dialled, nobody says so: closed after the guard', () async {
      GravixEarlySignal.guard = const Duration(milliseconds: 40);
      final a = Object();
      GravixEarlySignal.homeWarm(home, 30, owner: a);
      await Future<void>.delayed(Duration.zero);
      GravixEarlySignal.settle(home.url, owner: a);
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(closed, [home.url]);
      expect(log(), contains('cause=no-dial(40ms) (not used)'));
    });

    test('Room: a raw connect left during the lookup, and disconnect(), release what the room holds', () async {
      // gulf: doh1 is home and audio-only; an audio join waits, home answers warm
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => run(u, gate: gate, fast: const {'doh1'});
      // (the fake fleet is on example hosts: let the early signal take them)
      final engine = _DialEngine();
      final room = Room(engine: engine)..gravixJoinMedia = GravixRoomMedia.audio;
      GravixEarlySignal.homeWarm(home, 30, owner: room);
      await Future<void>.delayed(Duration.zero);
      GravixEarlySignal.settle(home.url, owner: room);
      await room.disconnect();
      expect(closed, [home.url], reason: log());
      expect(log(), contains('close kept host=dac1.gravixcloud.com cause=leave (not used)'));
      await room.dispose();
      gate.complete();
    });

    test('the service: disconnect() and dispose() release its connection', () async {
      final svc = service([]);
      GravixEarlySignal.homeWarm(home, 30, owner: svc);
      await Future<void>.delayed(Duration.zero);
      GravixEarlySignal.settle(home.url, owner: svc);
      await svc.disconnect();
      expect(closed, [home.url]);
      closed.clear();
      GravixEarlySignal.homeWarm(home, 30, owner: svc);
      await svc.dispose();
      expect(closed, [home.url]);
    });
  });

  group('the rollback switches', () {
    test('rollbackTo0123 also turns the first-join additions off; restoreDefaults turns them on', () {
      expect(GravixFirstJoin.directorySnapshot, isTrue);
      expect(GravixFirstJoin.earlySignalConnect, isTrue);
      expect(GravixFirstJoin.homeFastPick, isTrue);
      GravixRegionHomeGuard.rollbackTo0123();
      expect(GravixRegionHomeGuard.fleetUrlIsFallback, isFalse);
      expect(GravixRegionHomeGuard.homeWarmJoin, isFalse);
      expect(GravixFirstJoin.directorySnapshot, isFalse);
      expect(GravixFirstJoin.earlySignalConnect, isFalse);
      expect(GravixFirstJoin.homeFastPick, isFalse);
      GravixRegionHomeGuard.restoreDefaults();
      expect(GravixFirstJoin.directorySnapshot, isTrue);
      expect(GravixFirstJoin.earlySignalConnect, isTrue);
      expect(GravixFirstJoin.homeFastPick, isTrue);
    });

    test('fleetUrlIsFallback = false alone leaves homeWarmJoin and the snapshot on (documented)', () {
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      expect(GravixRegionHomeGuard.homeWarmJoin, isTrue);
      expect(GravixFirstJoin.directorySnapshot, isTrue);
    });
  });

  group('the early home pick (cause=home-fast)', () {
    // dac1 is home here and takes every media
    GravixRegionDirectory dhaka() => GravixRegionDirectory.fromJson({
      'regions': [
        {'region': 'dac1', 'url': dac.url, 'est_rtt_ms': 20},
        {'region': 'sgp1', 'url': sgp.url, 'est_rtt_ms': 70},
        {'region': 'doh1', 'url': doh.url, 'est_rtt_ms': 90},
      ],
      'shortlist': ['dac1', 'sgp1', 'doh1'],
    });

    /// Home answers each sample after [homeStep] with [homeMs]; sgp1 answers [sgpMs] at
    /// once when given, else it and doh1 wait for [gate].
    void arm(
      Completer<void> gate, {
      int homeMs = 34,
      Duration homeStep = const Duration(milliseconds: 20),
      int? sgpMs,
      List<int>? homeSeq,
      GravixRegionListStore? store,
      GravixRegionDirectory? directory,
      String homeRegion = 'dac1',
    }) {
      var homeCalls = 0;
      gravixAutoRegionMeasurementStart = (u) => handle = gravixStartRegionMeasurement(
        regionsUrl: u,
        fetchDirectory: (_) async => directory ?? dhaka(),
        sampler: (r) async {
          if (r.region == homeRegion) {
            await Future<void>.delayed(homeStep);
            final n = homeCalls++;
            return Duration(
              milliseconds: homeSeq == null ? homeMs : homeSeq[n < homeSeq.length ? n : homeSeq.length - 1],
            );
          }
          if (r.region == 'sgp1' && sgpMs != null) return Duration(milliseconds: sgpMs);
          await gate.future;
          return const Duration(milliseconds: 150);
        },
        store: store ?? GravixMemoryRegionListStore(),
        watchNetwork: false,
        refresh: Duration.zero,
        budget: const Duration(seconds: 5),
        networkType: _cell,
        networkKey: _cell,
      );
    }

    const wait = Duration(milliseconds: 1200);
    Future<({GravixJoinUrlChoice c, int ms})> join({String? home}) async {
      final watch = Stopwatch()..start();
      final c = await gravixJoinUrlAsync(
        creds(fleetUrl, home: home),
        media: GravixRoomMedia.video,
        wait: wait,
      );
      return (c: c, ms: watch.elapsedMilliseconds);
    }

    // JS final review: home-fast ends the wait only when THIS join can take home.
    test("home is not in the join's candidate list: the full wait; in the list: home-fast", () async {
      final gate = Completer<void>();
      arm(gate);
      Future<({GravixJoinUrlChoice c, int ms})> withList(List<GravixRegionUrl> regions) async {
        final watch = Stopwatch()..start();
        final c = await gravixJoinUrlAsync(
          GravixJoinCredentials(token: 't', url: fleetUrl, regionEntries: regions, fetchedAt: DateTime(2026)),
          media: GravixRoomMedia.video,
          wait: wait,
        );
        return (c: c, ms: watch.elapsedMilliseconds);
      }

      final without = await withList(const [sgp, doh]);
      expect(without.ms, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
      expect(without.c.cause, isNot(contains('home-fast')));
      expect(without.c.url, isNot(dac.url));
      final withHome = await withList(const [sgp, dac]);
      expect(withHome.c.url, dac.url, reason: log());
      expect(withHome.c.cause, contains('cause=home-fast'));
      expect(withHome.ms, lessThan(700), reason: '${withHome.ms}');
      gate.complete();
    });

    test(
      "home does not take the join's media (audio-only doh1): a video join waits; an audio join: home-fast",
      () async {
        final gate = Completer<void>();
        arm(gate, directory: gulfDirectory(), homeRegion: 'doh1');
        final watch = Stopwatch()..start();
        final video = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: wait);
        expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
        expect(video.url, isNot(doh.url));
        expect(video.cause, isNot(contains('home-fast')));
        watch.reset();
        final unknown = await gravixJoinUrlAsync(creds(fleetUrl), wait: wait); // unknown = video
        expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
        expect(unknown.url, isNot(doh.url));
        watch.reset();
        final audio = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.audio, wait: wait);
        expect(audio.url, doh.url, reason: log());
        expect(audio.cause, contains('cause=home-fast'));
        expect(watch.elapsedMilliseconds, lessThan(700));
        gate.complete();
      },
    );

    String anchored(String region, String url) {
      final at = DateTime.now().subtract(const Duration(minutes: 20)).millisecondsSinceEpoch;
      final r = {'region': region, 'url': url, 'rttMs': 60};
      return json.encode({
        'known': [region],
        'cursor': 0,
        'measuredAtMs': at, // past its ttl: the join waits
        'ttlMs': 600000,
        'best': r,
        'regions': [r],
        'anchor': {...r, 'atMs': at}, // inside the 1 h away life
      });
    }

    const stateKey = 'gravix.regionState:$kGravixDefaultRegionsUrl:cellular';

    test('a stored anchor of this network on another region: the anchor wins, the full wait', () async {
      final gate = Completer<void>();
      arm(gate, store: GravixMemoryRegionListStore()..write(stateKey, anchored('sgp1', sgp.url)));
      final away = await join();
      expect(away.ms, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
      expect(away.c.cause, isNot(contains('home-fast')));
      gate.complete();
    });

    test('a stored anchor on home itself does not stand in the way', () async {
      final gate = Completer<void>();
      arm(gate, store: GravixMemoryRegionListStore()..write(stateKey, anchored('dac1', dac.url)));
      final onHome = await join();
      expect(onHome.c.url, dac.url, reason: log());
      expect(onHome.c.cause, contains('cause=home-fast'), reason: log());
      expect(onHome.ms, lessThan(700));
      gate.complete();
    });

    test('home has 2 warm samples at 34 ms, the run is still out: picked at 300 ms, not at the bound', () async {
      final gate = Completer<void>();
      arm(gate);
      final r = await join();
      expect(r.c.url, dac.url, reason: log());
      expect(r.c.source, GravixJoinUrlSource.homeWarm);
      expect(r.c.rttMs, 34);
      expect(r.ms, greaterThanOrEqualTo(290), reason: 'not before 300 ms');
      expect(r.ms, lessThan(700), reason: 'well before the ${wait.inMilliseconds} ms bound: ${r.ms}');
      expect(r.c.cause, contains('cause=home-fast'));
      expect(log(), contains('cause=home-fast was=no-measurement home-fast(dac1 34ms)'));
      gate.complete();
    });

    test('home answers only after 300 ms: picked as soon as its second warm sample is in', () async {
      final gate = Completer<void>();
      arm(gate, homeStep: const Duration(milliseconds: 150)); // cold 150, warm 300, warm 450
      final r = await join();
      expect(r.c.source, GravixJoinUrlSource.homeWarm, reason: log());
      expect(r.ms, greaterThanOrEqualTo(440));
      expect(r.ms, lessThan(900), reason: '${r.ms}');
      gate.complete();
    });

    test('home is slower than 80 ms: the full wait', () async {
      final gate = Completer<void>();
      arm(gate, homeMs: 95);
      final r = await join();
      expect(r.ms, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
      expect(r.c.cause, isNot(contains('home-fast')));
      gate.complete();
    });

    test('a sampled rival ahead of home by the keep margin: the full wait (the run decides)', () async {
      final gate = Completer<void>();
      arm(gate, homeMs: 70, sgpMs: 8);
      final r = await join();
      expect(r.ms, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
      expect(r.c.cause, isNot(contains('home-fast')));
      gate.complete();
    });

    test('a viewer with a room home region, a warm-up, and the rollback: the full wait', () async {
      final gate = Completer<void>();
      arm(gate);
      final viewer = await join(home: 'sgp1');
      expect(viewer.ms, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
      final watch = Stopwatch()..start();
      await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: wait, earlySignal: false);
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: 'a warm-up');
      GravixFirstJoin.homeFastPick = false;
      final off = await join();
      expect(off.ms, greaterThanOrEqualTo(wait.inMilliseconds - 20));
      expect(off.c.source, GravixJoinUrlSource.homeWarm, reason: 'after the wait: the 0.12.5 warm-home pick');
      gate.complete();
    });

    test('GravixRoomService.connect and a raw Room.connect take it too', () async {
      final gate = Completer<void>();
      arm(gate);
      final connected = <String>[];
      final svc = GravixRoomService(
        regionProber: GravixRegionProber(probe: (url) async {}),
        regionDecisionCache: GravixRegionDecisionCache(),
        connectRoom: (room, url, token) async => connected.add(url),
        regionWait: wait,
      );
      final watch = Stopwatch()..start();
      expect(await svc.connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.video), isTrue);
      expect(connected, [dac.url], reason: log());
      expect(watch.elapsedMilliseconds, lessThan(900), reason: '${watch.elapsedMilliseconds}');
      expect(log(), contains('source=home-warm'));
      expect(log(), contains('cause=home-fast'));
      // the run is still out: the raw connect (800 ms wait) takes home at once now
      watch.reset();
      expect(await raw(fleetUrl, media: GravixRoomMedia.video), [dac.url], reason: log());
      expect(watch.elapsedMilliseconds, lessThan(650), reason: '${watch.elapsedMilliseconds}');
      gate.complete();
    });

    // REVIEW-flutter-3
    test('L1: the latest warm sample must be fast too (34 ms then 400 ms): the full wait', () async {
      final gate = Completer<void>();
      // cold 34 (and its retry slot), warm 34, warm 400: the best is fast, the latest is not
      arm(gate, homeSeq: const [34, 34, 34, 400]);
      final r = await join();
      expect(r.ms, greaterThanOrEqualTo(wait.inMilliseconds - 20), reason: log());
      expect(r.c.cause, isNot(contains('home-fast')));
      gate.complete();
    });

    test('M1: a regionProbe service with a token region list: home-fast takes home, the race gets no say', () async {
      final gate = Completer<void>();
      arm(gate);
      final probed = <String>[];
      final connected = <String>[];
      final svc = GravixRoomService(
        // dac1 would lose the race
        regionProber: GravixRegionProber(
          probe: (url) async {
            probed.add(url);
            if (url.contains('dac1')) await Future<void>.delayed(const Duration(milliseconds: 60));
          },
        ),
        regionDecisionCache: GravixRegionDecisionCache(),
        connectRoom: (room, url, token) async => connected.add(url),
        regionWait: wait,
      );
      expect(
        await svc.connect(
          url: fleetUrl,
          token: 'opaque',
          media: GravixRoomMedia.video,
          regionProbe: true,
          regionEntries: const [sgp, dac],
        ),
        isTrue,
      );
      expect(connected, [dac.url], reason: log());
      expect(log(), contains('join -> dac1 source=home-warm'));
      expect(log(), contains('cause=home-fast'));
      expect(log(), isNot(contains('source=race')));
      expect(svc.regionReport.value?.reason, GravixRegionChoiceReason.homeFast);
      expect(svc.regionReport.value?.chosenRegion, 'dac1');
      gate.complete();
    });

    group('M3: after the full wait, this network\'s stored anchor beats the warm home and the nearest pick', () {
      GravixRegionDirectory dhakaAudioDoh() => GravixRegionDirectory.fromJson({
        'regions': [
          {'region': 'dac1', 'url': dac.url, 'est_rtt_ms': 20},
          {'region': 'sgp1', 'url': sgp.url, 'est_rtt_ms': 70},
          {
            'region': 'doh1',
            'url': doh.url,
            'est_rtt_ms': 90,
            'media': ['audio'],
          },
        ],
        'shortlist': ['dac1', 'sgp1', 'doh1'],
      });
      const short = Duration(milliseconds: 150);

      test('home warm at 34 ms, the anchor on sgp1 (20 min old): sgp1, source anchor', () async {
        final gate = Completer<void>();
        arm(gate, store: GravixMemoryRegionListStore()..write(stateKey, anchored('sgp1', sgp.url)));
        final c = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
        expect(c.source, GravixJoinUrlSource.anchor, reason: log());
        expect(c.url, sgp.url);
        expect(log(), contains('source=anchor'));
        expect(log(), contains('anchor(stored sgp1, run in flight)'));
        // the service too, with the given url as the last rung, and its report
        final connected = <String>[];
        final svc = service(connected, fail: {sgp.url: StateError('refused')});
        expect(await svc.connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.video), isTrue);
        // 0.15.0: the next region of the directory, not the app's fleet url (the hint is
        // the last rung; GravixAutoRegion.enabled = false: the url, as below)
        expect(connected, [sgp.url, dac.url], reason: log());
        // (sgp1 just refused: the refused-region memory would start the next connect past it)
        gravixForgetRefusedRegions();
        expect(log(), contains('join -> sgp1 source=anchor'));
        expect(svc.regionReport.value?.reason, GravixRegionChoiceReason.connectLadder);
        final ok = <String>[];
        final svc2 = service(ok);
        expect(await svc2.connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.video), isTrue);
        expect(ok, [sgp.url]);
        expect(svc2.regionReport.value?.reason, GravixRegionChoiceReason.anchor);
        gate.complete();
      });

      test('nothing sampled yet (the nearest pick would decide): the anchor', () async {
        final gate = Completer<void>();
        arm(
          gate,
          homeStep: const Duration(seconds: 3),
          store: GravixMemoryRegionListStore()..write(stateKey, anchored('sgp1', sgp.url)),
        );
        final c = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
        expect(c.source, GravixJoinUrlSource.anchor, reason: log());
        expect(c.url, sgp.url);
        gate.complete();
      });

      test('the anchor does not take the join\'s media: not dialled; an audio join takes it', () async {
        final gate = Completer<void>();
        arm(
          gate,
          directory: dhakaAudioDoh(),
          store: GravixMemoryRegionListStore()..write(stateKey, anchored('doh1', doh.url)),
        );
        final video = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
        expect(video.url, dac.url, reason: log());
        expect(video.source, GravixJoinUrlSource.homeWarm);
        final unknown = await gravixJoinUrlAsync(creds(fleetUrl), wait: short);
        expect(unknown.url, dac.url, reason: 'unknown = video');
        final audio = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.audio, wait: short);
        expect(audio.source, GravixJoinUrlSource.anchor, reason: log());
        expect(audio.url, doh.url);
        gate.complete();
      });

      test('the anchor is not in the join\'s candidate list, or the join has a room home: not dialled', () async {
        final gate = Completer<void>();
        arm(gate, store: GravixMemoryRegionListStore()..write(stateKey, anchored('sgp1', sgp.url)));
        final listed = await gravixJoinUrlAsync(
          GravixJoinCredentials(token: 't', url: fleetUrl, regionEntries: const [dac, doh], fetchedAt: DateTime(2026)),
          media: GravixRoomMedia.video,
          wait: short,
        );
        expect(listed.url, dac.url, reason: log());
        expect(listed.source, GravixJoinUrlSource.homeWarm);
        final viewer = await gravixJoinUrlAsync(
          creds(fleetUrl, home: 'doh1'),
          media: GravixRoomMedia.video,
          wait: short,
        );
        expect(viewer.source, isNot(GravixJoinUrlSource.anchor), reason: log());
        gate.complete();
      });

      test('an anchor past its 1 h away life: the warm home, as before', () async {
        String old() {
          final at = DateTime.now().subtract(const Duration(minutes: 70)).millisecondsSinceEpoch;
          final r = {'region': 'sgp1', 'url': sgp.url, 'rttMs': 60};
          return json.encode({
            'known': ['sgp1'],
            'cursor': 0,
            'measuredAtMs': at,
            'ttlMs': 600000,
            'best': r,
            'regions': [r],
            'anchor': {...r, 'atMs': at},
          });
        }

        final gate = Completer<void>();
        arm(gate, store: GravixMemoryRegionListStore()..write(stateKey, old()));
        final c = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
        expect(c.source, GravixJoinUrlSource.homeWarm, reason: log());
        expect(c.url, dac.url);
        gate.complete();
      });

      test('rollback: fleetUrlIsFallback = false, and rollbackTo0123: the given url, report token', () async {
        for (final roll in <void Function()>[
          () => GravixRegionHomeGuard.fleetUrlIsFallback = false,
          GravixRegionHomeGuard.rollbackTo0123,
        ]) {
          gravixActiveRegionMeasurement()?.stop();
          gravixClearRegionMeasurement();
          GravixRegionHomeGuard.restoreDefaults();
          final gate = Completer<void>();
          arm(gate, store: GravixMemoryRegionListStore()..write(stateKey, anchored('sgp1', sgp.url)));
          // (the rollback turns the SDK's own start off: the app's start, as in 0.12.4)
          gravixAutoRegionMeasurementStart!(kGravixDefaultRegionsUrl);
          roll();
          final c = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
          expect(c.source, GravixJoinUrlSource.token, reason: log());
          expect(c.url, fleetUrl);
          final connected = <String>[];
          final svc = service(connected);
          expect(await svc.connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.video), isTrue);
          expect(connected, [fleetUrl], reason: log());
          expect(svc.regionReport.value?.reason, GravixRegionChoiceReason.token);
          gate.complete();
        }
      });

      String twoAnchors({
        required String main,
        required Duration mainAge,
        required String video,
        required Duration videoAge,
      }) {
        final now = DateTime.now();
        final measuredAt = now.subtract(const Duration(minutes: 20)).millisecondsSinceEpoch;
        Map<String, Object> rtt(String region) => {'region': region, 'url': 'wss://$region.example.test', 'rttMs': 60};
        return json.encode({
          'known': [main, video],
          'cursor': 0,
          'measuredAtMs': measuredAt,
          'ttlMs': 600000,
          'best': rtt(main),
          'regions': [rtt(main), rtt(video)],
          'anchor': {...rtt(main), 'atMs': now.subtract(mainAge).millisecondsSinceEpoch},
          'mediaAnchors': {
            'video': {...rtt(video), 'atMs': now.subtract(videoAge).millisecondsSinceEpoch},
          },
        });
      }

      test(
        'everyPath = false (a medium anchor lives 12 h there): a 70 min video anchor is still not dialled',
        () async {
          GravixRegionHomeGuard.everyPath = false;
          final gate = Completer<void>();
          arm(
            gate,
            store: GravixMemoryRegionListStore()
              ..write(
                stateKey,
                twoAnchors(
                  main: 'dac1',
                  mainAge: const Duration(minutes: 70),
                  video: 'sgp1',
                  videoAge: const Duration(minutes: 70),
                ),
              ),
          );
          final c = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
          expect(c.source, isNot(GravixJoinUrlSource.anchor), reason: log());
          expect(c.url, isNot(sgp.url));
          gate.complete();
        },
      );

      test('a newer video anchor on home beats an older main anchor elsewhere: no away anchor', () async {
        final gate = Completer<void>();
        arm(
          gate,
          store: GravixMemoryRegionListStore()
            ..write(
              stateKey,
              twoAnchors(
                main: 'sgp1',
                mainAge: const Duration(minutes: 20),
                video: 'dac1',
                videoAge: const Duration(minutes: 5),
              ),
            ),
        );
        final c = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
        expect(c.source, GravixJoinUrlSource.homeWarm, reason: log());
        expect(c.url, dac.url);
        gate.complete();
      });

      test('a newer video anchor elsewhere beats an older main anchor on home: the video anchor', () async {
        final gate = Completer<void>();
        arm(
          gate,
          store: GravixMemoryRegionListStore()
            ..write(
              stateKey,
              twoAnchors(
                main: 'dac1',
                mainAge: const Duration(minutes: 20),
                video: 'sgp1',
                videoAge: const Duration(minutes: 5),
              ),
            ),
        );
        final c = await gravixJoinUrlAsync(creds(fleetUrl), media: GravixRoomMedia.video, wait: short);
        expect(c.source, GravixJoinUrlSource.anchor, reason: log());
        expect(c.url, sgp.url);
        gate.complete();
      });

      test('a regionProbe service: the race decides, and its log line does not name the anchor', () async {
        final gate = Completer<void>();
        arm(gate, store: GravixMemoryRegionListStore()..write(stateKey, anchored('sgp1', sgp.url)));
        final connected = <String>[];
        final svc = GravixRoomService(
          regionProber: GravixRegionProber(
            probe: (url) async {
              if (url.contains('sgp1')) await Future<void>.delayed(const Duration(milliseconds: 60));
            },
          ),
          regionDecisionCache: GravixRegionDecisionCache(),
          connectRoom: (room, url, token) async => connected.add(url),
          regionWait: short,
        );
        expect(
          await svc.connect(
            url: fleetUrl,
            token: 'opaque',
            media: GravixRoomMedia.video,
            regionProbe: true,
            regionEntries: const [sgp, dac],
          ),
          isTrue,
        );
        expect(connected, [dac.url], reason: log());
        final line = lines.lastWhere((l) => l.startsWith('[GravixRegion] pick join'));
        expect(line, contains('source=race'));
        expect(line, isNot(contains('anchor(stored')));
        gate.complete();
      });

      test('GravixJoin: a standby open at another url does not override an anchor pick', () {
        const c = GravixJoinUrlChoice(
          url: 'wss://sgp1.example.test',
          source: GravixJoinUrlSource.anchor,
          region: 'sgp1',
        );
        final kept = c.withStandby(standbyUrl: dac.url, pickedOpen: false, standbyOpen: true);
        expect(kept.url, sgp.url);
        expect(kept.source, GravixJoinUrlSource.anchor);
        // a measured pick still gives way, as before
        const m = GravixJoinUrlChoice(
          url: 'wss://sgp1.example.test',
          source: GravixJoinUrlSource.measured,
          region: 'sgp1',
        );
        expect(
          m.withStandby(standbyUrl: dac.url, pickedOpen: false, standbyOpen: true).source,
          GravixJoinUrlSource.standby,
        );
      });
    });
  });

  test('L5: a regions url on gravixcloud.run is the console too; a look-alike is not', () {
    expect(gravixIsConsoleRegionsUrl('https://console.gravixcloud.run/v1/regions'), isTrue);
    expect(gravixIsConsoleRegionsUrl('https://gravixcloud.run/v1/regions'), isTrue);
    expect(gravixIsConsoleRegionsUrl('https://gravixcloud.run.example/v1/regions'), isFalse);
    expect(gravixIsConsoleRegionsUrl('https://notgravixcloud.run/v1/regions'), isFalse);
  });

  group('a GravixRegionReport for every pick source (JS parity)', () {
    test('the reason strings', () {
      expect(
        {for (final r in GravixRegionChoiceReason.values) r.name: r.wireName},
        {
          // before 0.13.0, unchanged
          'probeWinner': 'probe-winner',
          'pinnedTiebreak': 'pinned-tiebreak',
          'noResponder': 'no-responder',
          'singleRegion': 'single-region',
          'cached': 'cached',
          // 0.13.0
          'homeWarm': 'home-warm',
          'homeFast': 'home-fast',
          'anchor': 'anchor',
          'nearest': 'nearest',
          'est': 'est',
          'standby': 'standby',
          'token': 'token',
          'connectLadder': 'connect-ladder',
        },
      );
    });

    Future<GravixRegionReport?> reportOf(
      String url, {
      GravixRoomMedia media = GravixRoomMedia.video,
      String? home,
      Map<String, Object> fail = const {},
      List<String>? connected,
    }) async {
      final reports = <GravixRegionReport>[];
      final svc = service(connected ?? [], fail: fail)..onRegionReport = reports.add;
      expect(
        await svc.connect(url: url, token: 'opaque', media: media, homeRegion: home),
        isTrue,
        reason: log(),
      );
      expect(reports, hasLength(1), reason: 'exactly one report per connect');
      expect(svc.regionReport.value, same(reports.single));
      return reports.single;
    }

    test('token: an app\'s own server, dialled as given', () async {
      final r = await reportOf('wss://rtc.my-app.example');
      expect(r!.reason.wireName, 'token');
      expect(r.chosenUrl, 'wss://rtc.my-app.example');
      expect(r.probes, isEmpty);
      expect(r.fallbackUsed, isFalse);
      expect(r.toJson()['reason'], 'token');
    });

    test('nearest, then connect-ladder when the pick refuses', () async {
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => run(u, gate: gate);
      final r = await reportOf(fleetUrl);
      expect(r!.reason.wireName, 'nearest', reason: log());
      expect(r.chosenRegion, 'dac1');
      final connected = <String>[];
      final l = await reportOf(fleetUrl, fail: {dac.url: StateError('refused')}, connected: connected);
      // 0.15.0: the directory's next region, not the app's fleet url (the last rung)
      expect(connected, [dac.url, sgp.url]);
      expect(l!.reason.wireName, 'connect-ladder');
      expect(l.chosenUrl, sgp.url);
      // rollback (GravixAutoRegion.enabled = false): the app's url, as 0.14.0
      gravixForgetRefusedRegions();
      GravixAutoRegion.enabled = false;
      final before = <String>[];
      final o = await reportOf(fleetUrl, fail: {dac.url: StateError('refused')}, connected: before);
      GravixAutoRegion.restoreDefaults();
      expect(before, [dac.url, fleetUrl]);
      expect(o!.chosenUrl, fleetUrl);
      gate.complete();
    });

    test('home-warm (after the wait)', () async {
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => run(u, gate: gate, fast: const {'doh1'});
      final r = await reportOf(fleetUrl, media: GravixRoomMedia.audio);
      expect(r!.reason.wireName, 'home-warm', reason: log());
      expect(r.chosenRegion, 'doh1');
      gate.complete();
    });

    test('est (a room home region, nothing measured)', () async {
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => run(u, gate: gate);
      final r = await reportOf(fleetUrl, home: 'sgp1');
      expect(r!.reason.wireName, 'est', reason: log());
      gate.complete();
    });

    test('a measured pick still reports as before', () async {
      final r = await reportOf(fleetUrl); // the run ends inside the wait
      expect(
        r!.reason.wireName,
        isIn(['probe-winner', 'pinned-tiebreak', 'single-region']),
        reason: 'the pre-0.13.0 values are untouched',
      );
    });
  });
}

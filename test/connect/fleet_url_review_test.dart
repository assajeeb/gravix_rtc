// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.13.0, the Fable review of the "SDK chooses the region" change (2026-12-06):
//  1. a raw Room.connect does not know the join's media: unknown counts as video, so an
//     audio-only region (doh1) is never its measured, warm-home or nearest pick;
//  2. the SDK's pick answering 401 (the token is for another fleet's keys) or failing to
//     connect: the url the app gave, once -- raw connect and the service ladder;
//  5. the second-start no-op is behind the rollback;
//  6. a saved directory older than the anchor life (travel) does not beat a fresh token url;
//  and a url gravixJoinUrl returned lately is dialled as it is by a raw connect.
// The whole file runs with the SDK's own measurement start ON, the shipping default
// (test/flutter_test_config.dart turns it off for the older suites); the start is a seam.
//
// Nothing here dials: lookups, the service's connect seam and a scripted engine.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/backend/gravix_token_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_cache.dart';
import 'package:gravix_rtc/src/connect/gravix_region_join_wait.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_prober.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_shortlist.dart';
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

  group('auto-start on: a raw Room.connect with a fleet url and nothing started', () {
    test('the SDK starts the run, the connect waits for it, the measured region is dialled', () async {
      expect(gravixActiveRegionMeasurement(), isNull);
      final dialled = await raw(fleetUrl, media: GravixRoomMedia.audio);
      expect(autoStarts, [kGravixDefaultRegionsUrl]);
      expect(dialled, [doh.url], reason: log());
      expect(log(), contains('measure started by the SDK'));
      expect(log(), contains('waited='), reason: 'the raw connect waits like any join');
    });

    test('a url on another host: nothing started, nothing waited for', () async {
      expect(await raw('wss://rtc.my-app.example'), ['wss://rtc.my-app.example']);
      expect(autoStarts, isEmpty);
    });
  });

  group('a separate fleet host on the first join of an install (nothing known)', () {
    const lab = 'wss://lab-1.gravixcloud.run';

    test('the directory comes in inside the wait and does not list it: dialled as given, everywhere', () async {
      // by its host it may be a production region: the SDK starts its run and the join
      // waits for the directory once (at most the join wait)
      expect(gravixIsFleetJoinUrl(lab), isTrue);
      final c = await gravixJoinUrlAsync(creds(lab), wait: const Duration(seconds: 2));
      expect(autoStarts, [kGravixDefaultRegionsUrl]);
      expect(c.source, GravixJoinUrlSource.token, reason: log());
      expect(c.url, lab);
      // from here on the directory is known: no wait, nothing replaced
      expect(gravixIsFleetJoinUrl(lab), isFalse);
      final connected = <String>[];
      expect(await service(connected).connect(url: lab, token: 'opaque'), isTrue);
      expect(connected, [lab], reason: log());
      expect(await raw(lab), [lab], reason: log());
    });

    test('the service and the raw connect as the very first join: the same', () async {
      final connected = <String>[];
      expect(await service(connected).connect(url: lab, token: 'opaque'), isTrue);
      expect(connected, [lab], reason: log());
      gravixActiveRegionMeasurement()?.stop();
      gravixClearRegionMeasurement();
      expect(await raw(lab), [lab], reason: log());
    });
  });

  group('unknown media counts as video: never an audio-only region', () {
    test('raw connect, the measured pick: doh1 is fastest and audio-only -> dac1; an audio join -> doh1', () async {
      expect(await raw(fleetUrl), [dac.url], reason: log());
      expect(await raw(fleetUrl, media: GravixRoomMedia.video), [dac.url], reason: log());
      expect(await raw(fleetUrl, media: GravixRoomMedia.audio), [doh.url], reason: log());
    });

    test('raw connect, home answered warm and the run still out: not the audio-only home', () async {
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => run(u, gate: gate, fast: const {'doh1'});
      final dialled = await raw(fleetUrl); // waits kGravixJoinMeasureWait, then looks
      expect(dialled, [dac.url], reason: log());
      expect(log(), isNot(contains('source=homeWarm')), reason: log());
      // the same state, an audio join: the warm home
      expect(await raw(fleetUrl, media: GravixRoomMedia.audio), [doh.url], reason: log());
      expect(log(), contains('source=homeWarm'));
      gate.complete();
    });

    test('raw connect, nothing measured (the nearest region): not the audio-only shortlist head', () async {
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => run(u, gate: gate);
      expect(await raw(fleetUrl), [dac.url], reason: log());
      expect(log(), contains('nearest('), reason: log());
      gate.complete();
    });

    test('the lookups themselves: media null is video', () async {
      final gate = Completer<void>();
      run('https://console.example.test/v1/regions', gate: gate, fast: const {'doh1'});
      await gravixAwaitRegionForJoin(bound: bound);
      expect(gravixHomeWarmJoinRegion(fleetUrl, const [], homeRegion: null), isNull);
      expect(gravixHomeWarmJoinRegion(fleetUrl, const [], homeRegion: null, media: GravixRoomMedia.video), isNull);
      expect(
        gravixHomeWarmJoinRegion(fleetUrl, const [], homeRegion: null, media: GravixRoomMedia.audio)?.entry.url,
        doh.url,
      );
      expect(gravixNearestJoinRegion(fleetUrl, const [], homeRegion: null)?.entry.url, dac.url);
      expect(
        gravixNearestJoinRegion(fleetUrl, const [], homeRegion: null, media: GravixRoomMedia.audio)?.entry.url,
        doh.url,
      );
      gate.complete();
    });

    test('the service, home answered warm: a video join does not take the audio-only home', () async {
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => run(u, gate: gate, fast: const {'doh1'});
      final video = <String>[];
      expect(await service(video).connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.video), isTrue);
      expect(video, [dac.url], reason: log());
      expect(log(), isNot(contains('source=home-warm')));
      final audio = <String>[];
      expect(await service(audio).connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.audio), isTrue);
      expect(audio, [doh.url], reason: log());
      expect(log(), contains('join -> doh1 source=home-warm'));
      gate.complete();
    });
  });

  group('the SDK pick is refused with 401: the url the app gave, once', () {
    test('raw connect', () async {
      final dialled = await raw(fleetUrl, script: [unauthorized()]);
      expect(dialled, [dac.url, fleetUrl], reason: log());
      expect(log(), contains('rawConnect pick=dac1.example.test failed cause=unauthorized(401) -> given url'));
    });

    test('raw connect: the given url refuses too -> the error, no third dial', () async {
      final engine = _DialEngine([unauthorized(), unauthorized()]);
      final room = Room(engine: engine);
      await expectLater(room.connect(fleetUrl, 'opaque'), throwsA(isA<ConnectException>()));
      expect(engine.dialled, [dac.url, fleetUrl]);
      await room.dispose();
    });

    test('raw connect: the pick fails to connect -> the given url, with the cause', () async {
      final dialled = await raw(
        fleetUrl,
        script: [ConnectException('down', reason: ConnectionErrorReason.InternalError)],
      );
      // 0.15.0: a failed dial (not a 401) walks the auto-region ladder: the directory's next
      // region, the app's url last
      expect(dialled.first, dac.url, reason: log());
      expect(dialled[1], isNot(fleetUrl), reason: log());
      expect(log(), contains('failover from=dac1 cause=connect -> '));
      // rollback: the given url once, as 0.14.0
      gravixForgetRefusedRegions();
      GravixAutoRegion.enabled = false;
      final before = await raw(
        fleetUrl,
        script: [ConnectException('down', reason: ConnectionErrorReason.InternalError)],
      );
      GravixAutoRegion.restoreDefaults();
      expect(before, [dac.url, fleetUrl], reason: log());
      expect(log(), contains('cause=connect(ConnectException) -> given url fra1.gravixcloud.com once'));
    });

    test('the service ladder', () async {
      final tried = <String>[];
      final svc = service(tried, fail: {dac.url: unauthorized()});
      expect(await svc.connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.video), isTrue);
      expect(tried, [dac.url, fleetUrl], reason: log());
      expect(log(), contains('pick=dac1.example.test refused cause=not-allowed(401) -> the app url'));
    });

    test('the service ladder: the app url refuses too -> the join fails after exactly that one more dial', () async {
      final tried = <String>[];
      final svc = service(tried, fail: {dac.url: unauthorized(), fleetUrl: unauthorized()});
      expect(await svc.connect(url: fleetUrl, token: 'opaque', media: GravixRoomMedia.video), isFalse);
      expect(tried, [dac.url, fleetUrl]);
    });

    test('the ladder itself: a refusal, only on another rung than the app url, once', () async {
      final tried = <String>[];
      Future<void> attempt(String u) async {
        tried.add(u);
        if (u != 'app') throw unauthorized();
      }

      expect(await gravixConnectWithLadder(urls: const ['a', 'b', 'app'], attempt: attempt, appUrl: 'app'), 'app');
      expect(tried, ['a', 'app'], reason: 'straight to the app url, not down the ladder');
      // no app url (an app's own region list): a 401 ends the ladder, as before
      tried.clear();
      await expectLater(
        gravixConnectWithLadder(urls: const ['a', 'b'], attempt: attempt),
        throwsA(isA<ConnectException>()),
      );
      expect(tried, ['a']);
      // 0.15.0 round 2 (the JS core): a 403 on the SDK's pick also goes to the app url once
      tried.clear();
      await expectLater(
        gravixConnectWithLadder(
          urls: const ['a', 'app'],
          attempt: (u) async {
            tried.add(u);
            throw ConnectException('no', reason: ConnectionErrorReason.NotAllowed, statusCode: 403);
          },
          appUrl: 'app',
        ),
        throwsA(isA<ConnectException>()),
      );
      expect(tried, ['a', 'app']);
    });
  });

  group('the rollback is exact', () {
    test('a second plain gravixStartRegionMeasurement: a no-op by default, a new handle after the rollback', () async {
      SharedPreferences.setMockInitialValues({});
      const u = 'https://console.example.test/v1/regions'; // a reserved name: nothing answers
      final first = gravixStartRegionMeasurement(regionsUrl: u);
      expect(gravixStartRegionMeasurement(regionsUrl: u), same(first));
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      final again = gravixStartRegionMeasurement(regionsUrl: u);
      expect(again, isNot(same(first)), reason: 'as before 0.13.0: each call starts its own');
      expect(gravixActiveRegionMeasurement(), same(again));
      again.stop();
      first.stop();
      await first.ready.then((_) {}, onError: (Object _) {});
      await again.ready.then((_) {}, onError: (Object _) {});
    });

    test('regionsUrl of a handle is read-only and says what it fetches', () {
      final h = run('https://console.example.test/v1/regions');
      expect(h.regionsUrl, 'https://console.example.test/v1/regions');
    });
  });

  group('a directory from before a trip', () {
    void note(Duration age) {
      final d = gulfDirectory();
      gravixNoteRegionDirectory(d.regions, shortlist: d.shortlist, at: DateTime.now().subtract(age));
    }

    test('older than the anchor life: no nearest pick, the fresh token url stands; the log says why', () async {
      gravixAutoRegionMeasurementStart = (u) => null; // the fetch is not back
      note(GravixRegionHomeGuard.awayAnchorLife + const Duration(minutes: 1));
      expect(gravixLastRegionDirectoryAt(), isNotNull);
      expect(gravixNearestJoinRegion(dac.url, const [], homeRegion: null), isNull);
      expect(log(), contains('nearest skipped cause=stale-directory'));
      final c = await gravixJoinUrlAsync(creds(sgp.url), wait: Duration.zero);
      expect(c.source, GravixJoinUrlSource.token, reason: log());
      expect(c.url, sgp.url);
      final connected = <String>[];
      expect(await service(connected).connect(url: sgp.url, token: 'opaque'), isTrue);
      expect(connected, [sgp.url], reason: log());
    });

    test('inside the anchor life: the nearest region', () async {
      gravixAutoRegionMeasurementStart = (u) => null;
      note(GravixRegionHomeGuard.awayAnchorLife - const Duration(minutes: 5));
      final c = await gravixJoinUrlAsync(creds(sgp.url), wait: Duration.zero);
      expect(c.source, GravixJoinUrlSource.est, reason: log());
      expect(c.url, dac.url);
    });

    test('a saved copy carries its time; one saved by an older SDK is as old as can be', () async {
      const regionsUrl = 'https://console.example.test/v1/regions';
      final store = GravixMemoryRegionListStore();
      // a live answer is saved with its time
      await gravixMeasureRegions(
        regionsUrl: regionsUrl,
        fetchDirectory: (_) async => gulfDirectory(),
        sampler: (r) async => const Duration(milliseconds: 40),
        store: store,
        networkType: _cell,
      );
      final at = int.parse(store.read('gravix.regions:$regionsUrl:at')!);
      expect(DateTime.now().millisecondsSinceEpoch - at, lessThan(5000));
      expect(DateTime.now().difference(gravixLastRegionDirectoryAt()!), lessThan(const Duration(seconds: 5)));

      // the next start, far away, offline: the saved copy, with the time it was saved
      gravixClearRegionMeasurement();
      store.write(
        'gravix.regions:$regionsUrl:at',
        '${DateTime.now().subtract(const Duration(hours: 9)).millisecondsSinceEpoch}',
      );
      await gravixMeasureRegions(
        regionsUrl: regionsUrl,
        fetchDirectory: (_) async => throw StateError('offline'),
        sampler: (r) async => throw StateError('offline'),
        store: store,
        networkType: _cell,
      );
      final age = DateTime.now().difference(gravixLastRegionDirectoryAt()!);
      expect(age.inHours, 9, reason: log());
      expect(gravixNearestJoinRegion(dac.url, const [], homeRegion: null), isNull);

      // no time saved (an older SDK wrote it): never fresh
      gravixClearRegionMeasurement();
      final old = GravixMemoryRegionListStore()
        ..write('gravix.regions:$regionsUrl', store.read('gravix.regions:$regionsUrl')!);
      await gravixMeasureRegions(
        regionsUrl: regionsUrl,
        fetchDirectory: (_) async => throw StateError('offline'),
        sampler: (r) async => throw StateError('offline'),
        store: old,
        networkType: _cell,
      );
      expect(gravixLastRegionDirectoryAt(), DateTime.fromMillisecondsSinceEpoch(0));
      expect(gravixNearestJoinRegion(dac.url, const [], homeRegion: null), isNull);
    });
  });

  group('a url the lookup returned is not picked again by a raw connect', () {
    test('gravixJoinUrlAsync (the room-home rule) then Room.connect(choice.url): dialled as it is', () async {
      gravixAutoRegionMeasurementStart = (u) => run(u, ms: const {'doh1': 40, 'dac1': 44, 'sgp1': 95});
      final choice = await gravixJoinUrlAsync(
        creds(fleetUrl, home: 'dac1'),
        media: GravixRoomMedia.audio,
        wait: const Duration(seconds: 2),
      );
      expect(choice.source, GravixJoinUrlSource.home, reason: log());
      expect(choice.url, dac.url);
      expect(gravixIsRecentJoinUrlChoice('${dac.url}/', media: GravixRoomMedia.audio), isTrue);
      expect(gravixIsRecentJoinUrlChoice(dac.url), isFalse, reason: 'noted for an audio lookup only');
      // a second lookup would not know the room home: an audio join would go to doh1
      expect(await raw(choice.url, media: GravixRoomMedia.audio), [dac.url], reason: log());
      gravixClearRecentJoinUrlChoices();
      expect(await raw(choice.url, media: GravixRoomMedia.audio), [doh.url], reason: 'without the note: picked again');
    });

    test('a token url the lookup kept is not noted', () async {
      gravixAutoRegionMeasurementStart = (u) => null;
      final c = await gravixJoinUrlAsync(creds(fleetUrl), wait: Duration.zero);
      expect(c.source, GravixJoinUrlSource.token);
      expect(gravixIsRecentJoinUrlChoice(fleetUrl), isFalse);
    });
  });
}

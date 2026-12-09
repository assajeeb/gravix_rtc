// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.12.5 (owner 2026-12-06): the SDK chooses the region. A fleet url from the app or its
// token server (a production region: of the directory, the measurement or the built-in list)
// is only the last fallback (GravixRegionHomeGuard.fleetUrlIsFallback):
//  - an unmeasured fleet url does not keep a join that has a measurement;
//  - the url's 30 ms / 20 % keep rule and the race's 15 ms tie-break are gone;
//  - nothing measured: the gateway's nearest region, the url as the last rung;
//  - a standby opened at the token url while nothing was known does not win later;
//  - a raw Room.connect(url, token) runs the same lookup and falls back to the url.
// Kept: a url on any other host is dialled as given; a token with a room home region
// follows the home rule. Rollback: fleetUrlIsFallback = false (each test shows it).
//
// Nothing here dials: lookups, the service's connect seam and a scripted engine.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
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
import 'package:gravix_rtc/src/join/gravix_join.dart';
import 'package:gravix_rtc/src/join/gravix_join_url.dart';
import 'package:gravix_rtc/src/join/gravix_prejoin.dart';
import 'package:gravix_rtc/src/join/gravix_standby_pool.dart';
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

const dac = GravixRegionUrl(region: 'dac1', url: 'wss://dac1.example.test');
const sgp = GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1.example.test');
const blr = GravixRegionUrl(region: 'blr1', url: 'wss://blr1.example.test');

/// A production fleet url (the compiled-in production list has it): no test directory
/// lists it, no run measured it.
const fleetHost = 'wss://fra1.gravixcloud.com';

/// A gravixcloud host no directory lists: a separate / test fleet with its own keys.
const otherFleetHost = 'wss://lab-1.gravixcloud.run';

/// An app's own server.
const ownServer = 'wss://rtc.my-app.example';

Future<String?> _cell() async => 'cellular';

GravixJoinCredentials creds(String url, {String? home, List<GravixRegionUrl> regions = const []}) =>
    GravixJoinCredentials(token: 't', url: url, homeRegion: home, regionEntries: regions, fetchedAt: DateTime(2026));

GravixRegionDirectory dhakaDirectory() => GravixRegionDirectory.fromJson({
  'regions': [
    {'region': 'dac1', 'url': dac.url, 'est_rtt_ms': 20},
    {'region': 'sgp1', 'url': sgp.url, 'est_rtt_ms': 70},
    {'region': 'blr1', 'url': blr.url, 'est_rtt_ms': 60},
  ],
  'shortlist': ['dac1', 'sgp1', 'blr1'],
  'shortlist_ttl_s': 600,
});

/// Records the url of every dial; [script]: null = it connects, else thrown.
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

String _jwt(String room) {
  String part(Map<String, dynamic> m) => base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
  final exp = DateTime.now().add(const Duration(minutes: 15)).millisecondsSinceEpoch ~/ 1000;
  return [
    part({'alg': 'HS256'}),
    part({
      'sub': 'u1',
      'exp': exp,
      'video': {'room': room, 'roomJoin': true},
    }),
    'c2ln',
  ].join('.');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final lines = <String>[];
  final autoStarts = <String>[];
  GravixRegionMeasurementHandle? handle;

  setUp(() {
    gravixClearRegionMeasurement();
    GravixRegionHomeGuard.restoreDefaults();
    lines.clear();
    GravixRegionLog.sink = lines.add;
    // the SDK's own measurement start never reaches the network here
    autoStarts.clear();
    gravixAutoRegionMeasurement = true;
    gravixAutoRegionMeasurementStart = (u) {
      autoStarts.add(u);
      return null;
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

  /// dac1 fastest, held by the measurement (no directory).
  Future<void> measured({Map<String, int> ms = const {'dac1': 42, 'sgp1': 108, 'blr1': 113}}) async {
    final seen = <String>{};
    await gravixMeasureRegions(
      regionUrls: const [dac, sgp, blr],
      sampler: (r) async => Duration(milliseconds: ms[r.region]! + (seen.add(r.region) ? 300 : 0)),
      networkType: () async => 'wifi',
    );
  }

  /// The directory is known and a run is in flight with nothing sampled until [gate].
  GravixRegionMeasurementHandle directoryOnly(Completer<void> gate) => handle = gravixStartRegionMeasurement(
    regionsUrl: 'https://console.example.test/v1/regions',
    fetchDirectory: (_) async => dhakaDirectory(),
    sampler: (r) async {
      await gate.future;
      return const Duration(milliseconds: 50);
    },
    store: GravixMemoryRegionListStore(),
    watchNetwork: false,
    refresh: Duration.zero,
    budget: const Duration(seconds: 5),
    networkType: _cell,
    networkKey: _cell,
  );

  const bound = Duration(milliseconds: 150);

  GravixRoomService service(List<String> connected, {Set<String> refuse = const {}}) => GravixRoomService(
    regionProber: GravixRegionProber(probe: (url) async {}),
    regionDecisionCache: GravixRegionDecisionCache(),
    connectRoom: (room, url, token) async {
      connected.add(url);
      if (refuse.contains(url)) throw StateError('ws refused: $url');
    },
    regionWait: bound,
  );

  test('the option: on by default; rollbackTo0123 turns it off; restoreDefaults turns it on', () {
    expect(GravixRegionHomeGuard.fleetUrlIsFallback, isTrue);
    GravixRegionHomeGuard.rollbackTo0123();
    expect(GravixRegionHomeGuard.fleetUrlIsFallback, isFalse);
    GravixRegionHomeGuard.restoreDefaults();
    expect(GravixRegionHomeGuard.fleetUrlIsFallback, isTrue);
  });

  group('gravixIsFleetUrl', () {
    test('only a region of the production list or the directory is fleet', () {
      expect(gravixIsFleetUrl(fleetHost), isTrue);
      // the same server: a slash, the default port, a path, https
      expect(gravixIsFleetUrl('$fleetHost/'), isTrue);
      expect(gravixIsFleetUrl('$fleetHost:443/rtc'), isTrue);
      expect(gravixIsFleetUrl('https://fra1.gravixcloud.com'), isTrue);
      expect(gravixIsFleetUrl('WSS://FRA1.GRAVIXCLOUD.COM:443'), isTrue);
      expect(gravixIsFleetUrl('$fleetHost:7880'), isFalse, reason: 'another port is another server');
      // any other gravixcloud host (a separate / test fleet with its own keys) is not
      expect(gravixIsFleetUrl(otherFleetHost), isFalse);
      expect(gravixIsFleetUrl('wss://edge-9.$kGravixDomain'), isFalse);
      expect(gravixIsFleetUrl('https://console.$kGravixDomain/x'), isFalse);
      expect(gravixIsFleetUrl('wss://$kGravixDomain.evil.example'), isFalse);
      expect(gravixIsFleetUrl(ownServer), isFalse);
      expect(gravixIsFleetUrl('not a url'), isFalse);
      expect(gravixIsFleetUrl(dac.url), isFalse, reason: 'nothing known about it yet');
      // the host rule only says which joins wait for the directory
      expect(gravixIsFleetHost(otherFleetHost), isTrue);
      expect(gravixIsFleetHost('wss://a.b.gravixcloud.run:443/rtc'), isTrue);
      expect(gravixIsFleetHost('wss://gravixcloud.run.example'), isFalse);
      expect(gravixIsFleetHost('wss://not$kGravixDomain'), isFalse);
      expect(gravixIsFleetJoinUrl(otherFleetHost), isTrue, reason: 'no directory yet: it may list it');
      expect(gravixIsFleetJoinUrl('wss://${RetiredServerException.retiredHosts.first}'), isFalse, reason: 'retired');
    });

    test('a separate fleet host is dialled as given: lookup, service and raw connect', () async {
      await measured();
      gravixNoteRegionDirectory(dhakaDirectory().regions, shortlist: const ['dac1', 'sgp1', 'blr1']);
      expect(gravixIsFleetJoinUrl(otherFleetHost), isFalse, reason: 'the directory is known and does not list it');
      final c = await gravixJoinUrlAsync(creds(otherFleetHost), wait: bound);
      expect(c.url, otherFleetHost, reason: log());
      final connected = <String>[];
      expect(await service(connected).connect(url: otherFleetHost, token: 'opaque'), isTrue);
      expect(connected, [otherFleetHost], reason: log());
      final engine = _DialEngine();
      final room = Room(engine: engine);
      await room.connect(otherFleetHost, 'opaque');
      expect(engine.dialled, [otherFleetHost]);
      await room.dispose();
    });

    test('a measured region and a directory region are fleet whatever their host', () async {
      await measured();
      expect(gravixIsFleetUrl(dac.url), isTrue);
      expect(gravixIsFleetUrl('${blr.url}/'), isTrue);
      expect(gravixIsFleetUrl(ownServer), isFalse);
      gravixClearRegionMeasurement();
      final gate = Completer<void>();
      directoryOnly(gate);
      await gravixAwaitRegionForJoin(bound: bound);
      expect(gravixIsFleetUrl(sgp.url), isTrue, reason: 'the directory lists it');
      gate.complete();
    });
  });

  group('a measurement is held', () {
    test('an unmeasured fleet url does not keep a host: the measured region', () async {
      await measured();
      final c = await gravixJoinUrlAsync(creds(fleetHost), wait: Duration.zero);
      expect(c.source, GravixJoinUrlSource.measured, reason: log());
      expect(c.url, dac.url);
      final connected = <String>[];
      expect(await service(connected).connect(url: fleetHost, token: 'opaque'), isTrue);
      expect(connected, [dac.url], reason: log());
    });

    test('rollback: the unmeasured fleet url keeps the join', () async {
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      await measured();
      final c = await gravixJoinUrlAsync(creds(fleetHost), wait: Duration.zero);
      expect(c.source, GravixJoinUrlSource.token);
      expect(c.url, fleetHost);
      final connected = <String>[];
      expect(await service(connected).connect(url: fleetHost, token: 'opaque'), isTrue);
      expect(connected, [fleetHost]);
    });

    test('the service: a measured token url 8 ms behind the pick does not hold it (no keep rule)', () async {
      await measured(ms: const {'dac1': 42, 'sgp1': 108, 'blr1': 50});
      expect(gravixPickRegion(blr.url, const [dac, blr])?.reason, GravixRegionPickReason.measured);
      final connected = <String>[];
      expect(await service(connected).connect(url: blr.url, token: 'opaque', regionUrls: [dac.url, blr.url]), isTrue);
      expect(connected, [dac.url], reason: log());

      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      expect(gravixPickRegion(blr.url, const [dac, blr])?.reason, GravixRegionPickReason.pinned);
      final before = <String>[];
      expect(await service(before).connect(url: blr.url, token: 'opaque', regionUrls: [dac.url, blr.url]), isTrue);
      expect(before, [blr.url], reason: 'rollback: the 30 ms / 20 % keep rule');
    });

    test('a url on another host is dialled as given', () async {
      await measured();
      final c = await gravixJoinUrlAsync(creds(ownServer), wait: Duration.zero);
      expect(c.source, GravixJoinUrlSource.token);
      expect(c.url, ownServer);
      final connected = <String>[];
      expect(await service(connected).connect(url: ownServer, token: 'opaque'), isTrue);
      expect(connected, [ownServer]);
    });

    test('the room-host rule stays: a viewer joins the room home within the margin', () async {
      await measured(ms: const {'dac1': 42, 'sgp1': 108, 'blr1': 50});
      final c = await gravixJoinUrlAsync(creds(fleetHost, home: 'blr1'), wait: Duration.zero);
      expect(c.source, GravixJoinUrlSource.home, reason: log());
      expect(c.url, blr.url);
      final connected = <String>[];
      expect(await service(connected).connect(url: blr.url, token: 'opaque', homeRegion: 'blr1'), isTrue);
      expect(connected, [blr.url]);
    });
  });

  group('nothing measured, the directory known', () {
    test('a host: the nearest region, not the fleet url; the log says so', () async {
      final gate = Completer<void>();
      directoryOnly(gate);
      final c = await gravixJoinUrlAsync(creds(blr.url), wait: bound);
      expect(c.source, GravixJoinUrlSource.est, reason: log());
      expect(c.region, 'dac1');
      expect(c.url, dac.url);
      expect(lines.last, contains('nearest(shortlist) token-url=fallback'), reason: log());
      // a standby at the token url does not take it back
      expect(c.withStandby(standbyUrl: blr.url, pickedOpen: false, standbyOpen: true).url, dac.url);
      // a production fleet url the test directory does not list
      expect((await gravixJoinUrlAsync(creds(fleetHost), wait: bound)).url, dac.url);
      gate.complete();
    });

    test('the service: the nearest region first, the url as the last rung', () async {
      final gate = Completer<void>();
      directoryOnly(gate);
      final connected = <String>[];
      expect(await service(connected).connect(url: blr.url, token: 'opaque'), isTrue);
      expect(connected, [dac.url], reason: log());
      expect(log(), contains('join -> dac1 source=nearest'));
      final ladder = <String>[];
      expect(await service(ladder, refuse: {dac.url}).connect(url: blr.url, token: 'opaque'), isTrue);
      // 0.15.0: the directory's next region (server ranking: dac1, sgp1, blr1); the given url
      // is the last rung
      expect(ladder, [dac.url, sgp.url], reason: log());
      // (the refused-region memory would start the next connect past dac1: a fresh start)
      gravixForgetRefusedRegions();
      final all = <String>[];
      expect(await service(all, refuse: {dac.url, sgp.url}).connect(url: blr.url, token: 'opaque'), isTrue);
      expect(all, [dac.url, sgp.url, blr.url], reason: 'the given url is the last fallback');
      // rollback: the given url right after the pick, as 0.14.0
      gravixForgetRefusedRegions();
      GravixAutoRegion.enabled = false;
      final before = <String>[];
      expect(await service(before, refuse: {dac.url}).connect(url: blr.url, token: 'opaque'), isTrue);
      GravixAutoRegion.restoreDefaults();
      expect(before, [dac.url, blr.url], reason: 'the given url is the fallback');
      gate.complete();
    });

    test('rollback: the fleet url', () async {
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      final gate = Completer<void>();
      directoryOnly(gate);
      final c = await gravixJoinUrlAsync(creds(blr.url), wait: bound);
      expect(c.source, GravixJoinUrlSource.token);
      expect(c.url, blr.url);
      final connected = <String>[];
      expect(await service(connected).connect(url: blr.url, token: 'opaque'), isTrue);
      expect(connected, [blr.url]);
      gate.complete();
    });

    test('a url on another host is dialled as given', () async {
      final gate = Completer<void>();
      directoryOnly(gate);
      final c = await gravixJoinUrlAsync(creds(ownServer), wait: bound);
      expect(c.source, GravixJoinUrlSource.token);
      expect(c.url, ownServer);
      expect(gravixNearestJoinRegion(ownServer, const [], homeRegion: null), isNull);
      gate.complete();
    });

    test('a token region list without the nearest region: the url stands', () async {
      final gate = Completer<void>();
      directoryOnly(gate);
      await gravixAwaitRegionForJoin(bound: bound);
      expect(gravixNearestJoinRegion(blr.url, const [sgp, blr], homeRegion: null), isNull);
      expect(gravixNearestJoinRegion(blr.url, const [dac, blr], homeRegion: null)?.entry.url, dac.url);
      expect(
        gravixNearestJoinRegion(blr.url, const [], homeRegion: 'blr1'),
        isNull,
        reason: 'the est fallback decides',
      );
      gate.complete();
    });
  });

  test('nothing known at all: the fleet url is the last fallback, and is dialled', () async {
    final c = await gravixJoinUrlAsync(creds(fleetHost), wait: Duration.zero);
    expect(c.source, GravixJoinUrlSource.token);
    expect(c.url, fleetHost);
    final connected = <String>[];
    expect(await service(connected).connect(url: fleetHost, token: 'opaque'), isTrue);
    expect(connected, [fleetHost]);
  });

  test('the race tie-break: none for a fleet url, kept for another host and by the rollback', () async {
    expect(gravixRacePinnedUrl(fleetHost), isNull);
    expect(gravixRacePinnedUrl(ownServer), ownServer);
    await measured();
    expect(gravixRacePinnedUrl(blr.url), isNull);
    GravixRegionHomeGuard.fleetUrlIsFallback = false;
    expect(gravixRacePinnedUrl(fleetHost), fleetHost);
    expect(gravixRacePinnedUrl(blr.url), blr.url);
  });

  group('GravixJoin: a standby opened at the token url while nothing was known', () {
    ({GravixJoin join, List<String> targets}) rig(String tokenUrl) {
      final targets = <String>[];
      final token = _jwt('a');
      final pool = GravixStandbyPool(opener: (u, t, rtt) async => true, inForeground: () => true, autoTick: false);
      final join = GravixJoin(
        tokenProvider: GravixTokenProvider.callback(
          (r) async => {'token': token, 'url': tokenUrl},
          reuse: GravixTokenReuse.fastJoin,
        ),
        standbyPool: pool,
        bindStandbyLifecycle: false,
        regionWait: Duration.zero,
        createRoom: Room.new,
        connect: (room, t) async => targets.add(t.url),
        leave: (room) async {},
        standbyState: (url, t) => GravixStandbyState(url == tokenUrl ? 'open' : 'none'),
      );
      return (join: join, targets: targets);
    }

    const req = GravixTokenRequest(room: 'a', identity: 'u1');

    testWidgets('does not beat the measured pick of the join', (tester) async {
      await tester.runAsync(() async {
        final r = rig(blr.url);
        expect(await r.join.warm(req), isNotNull);
        await measured();
        final h = r.join.switchTo(req);
        await h.connected;
        expect(r.targets, [dac.url], reason: log());
        expect(log(), contains('standbySkip'));
        expect(log(), contains('cause=token-url-warm'));
      });
    });

    testWidgets('rollback: the standby at the token url wins, as before', (tester) async {
      await tester.runAsync(() async {
        GravixRegionHomeGuard.fleetUrlIsFallback = false;
        final r = rig(blr.url);
        expect(await r.join.warm(req), isNotNull);
        await measured();
        final h = r.join.switchTo(req);
        await h.connected;
        expect(r.targets, [blr.url]);
      });
    });

    testWidgets('a standby opened by a measured pick still wins a later re-pick', (tester) async {
      await tester.runAsync(() async {
        await measured(ms: const {'dac1': 60, 'sgp1': 108, 'blr1': 42});
        final r = rig(blr.url);
        expect(await r.join.warm(req), isNotNull); // measured: blr1, the token url itself
        gravixClearRegionMeasurement();
        await measured();
        final h = r.join.switchTo(req);
        await h.connected;
        expect(r.targets, [blr.url], reason: 'the warm chose blr1: the open standby is kept');
      });
    });
  });

  group('raw Room.connect(url, token)', () {
    test('a fleet url: the measured region is dialled, not the url', () async {
      await measured();
      final engine = _DialEngine();
      final room = Room(engine: engine);
      await room.connect(fleetHost, 'opaque');
      expect(engine.dialled, [dac.url], reason: log());
      expect(log(), contains('rawConnect given=fra1.gravixcloud.com -> dac1'));
      await room.dispose();
    });

    test('the pick refuses: the given url is the fallback', () async {
      await measured();
      final engine = _DialEngine([WebSocketException('refused')]);
      final room = Room(engine: engine);
      await room.connect(fleetHost, 'opaque', connectOptions: const ConnectOptions(joinRetries: 0));
      // 0.15.0: the next measured region, the app's url last (GravixAutoRegion)
      expect(engine.dialled, [dac.url, sgp.url], reason: log());
      await room.dispose();
      gravixForgetRefusedRegions();
      GravixAutoRegion.enabled = false;
      final old = _DialEngine([WebSocketException('refused')]);
      final r0 = Room(engine: old);
      await r0.connect(fleetHost, 'opaque', connectOptions: const ConnectOptions(joinRetries: 0));
      GravixAutoRegion.restoreDefaults();
      expect(old.dialled, [dac.url, fleetHost], reason: 'rollback: the given url');
      await r0.dispose();
    });

    test('a room home region: the home rule', () async {
      await measured(ms: const {'dac1': 42, 'sgp1': 108, 'blr1': 50});
      final engine = _DialEngine();
      final room = Room(engine: engine)..gravixHomeRegion = 'blr1';
      await room.connect(fleetHost, 'opaque');
      expect(engine.dialled, [blr.url], reason: log());
      await room.dispose();
    });

    test('a url the SDK chose (gravixUrlChosen), another host, nothing known: as given', () async {
      await measured();
      final chosen = _DialEngine();
      final a = Room(engine: chosen)..gravixUrlChosen = true;
      await a.connect(blr.url, 'opaque');
      expect(chosen.dialled, [blr.url]);
      await a.dispose();

      final own = _DialEngine();
      final b = Room(engine: own);
      await b.connect(ownServer, 'opaque');
      expect(own.dialled, [ownServer]);
      await b.dispose();

      gravixClearRegionMeasurement();
      final unknown = _DialEngine();
      final c = Room(engine: unknown);
      await c.connect(fleetHost, 'opaque');
      expect(unknown.dialled, [fleetHost], reason: 'a fleet url, no measurement, no directory: the url');
      expect(autoStarts, [kGravixDefaultRegionsUrl], reason: 'the lookup ran: the SDK tried to start the run');
      await c.dispose();
    });

    test('rollback: the url as given', () async {
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      await measured();
      final engine = _DialEngine();
      final room = Room(engine: engine);
      await room.connect(blr.url, 'opaque');
      expect(engine.dialled, [blr.url]);
      await room.dispose();
    });
  });

  group('the SDK starts the measurement itself (the app never did)', () {
    /// What the SDK's start would do, without a network: the directory at once, the samples
    /// after [gate].
    GravixRegionMeasurementHandle fake(String regionsUrl, Completer<void> gate) => gravixStartRegionMeasurement(
      regionsUrl: regionsUrl,
      fetchDirectory: (_) async => dhakaDirectory(),
      sampler: (r) async {
        await gate.future;
        return Duration(milliseconds: const {'dac1': 42, 'sgp1': 108, 'blr1': 113}[r.region]!);
      },
      store: GravixMemoryRegionListStore(),
      watchNetwork: false,
      refresh: Duration.zero,
      budget: const Duration(seconds: 5),
      networkType: _cell,
      networkKey: _cell,
    );

    test('the default regions url is the console', () {
      expect(kGravixDefaultRegionsUrl, 'https://console.gravixcloud.com/v1/regions');
      expect(gravixAutoRegionMeasurement, isTrue);
    });

    test('a join with a fleet url and no handle: started, waited for, the measured region', () async {
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) {
        autoStarts.add(u);
        return fake(u, gate);
      };
      expect(gravixActiveRegionMeasurement(), isNull);
      Timer(const Duration(milliseconds: 60), gate.complete);
      final c = await gravixJoinUrlAsync(creds(fleetHost), wait: const Duration(seconds: 2));
      expect(autoStarts, [kGravixDefaultRegionsUrl]);
      expect(gravixActiveRegionMeasurement()?.startedBySdk, isTrue);
      expect(c.source, GravixJoinUrlSource.measured, reason: log());
      expect(c.url, dac.url);
      expect(c.cause, contains('waited='));
      expect(log(), contains('measure started by the SDK'));
      // the next join starts nothing
      await gravixJoinUrlAsync(creds(fleetHost), wait: Duration.zero);
      expect(autoStarts, hasLength(1));
    });

    test('the service and a raw Room.connect start it too', () async {
      final gate = Completer<void>()..complete();
      gravixAutoRegionMeasurementStart = (u) {
        autoStarts.add(u);
        return fake(u, gate);
      };
      final connected = <String>[];
      expect(await service(connected).connect(url: fleetHost, token: 'opaque'), isTrue);
      expect(autoStarts, hasLength(1));
      expect(connected, [dac.url], reason: log());

      gravixActiveRegionMeasurement()?.stop();
      gravixClearRegionMeasurement();
      final engine = _DialEngine();
      final room = Room(engine: engine);
      await room.connect(fleetHost, 'opaque');
      expect(autoStarts, hasLength(2));
      expect(engine.dialled, [dac.url], reason: log());
      await room.dispose();
    });

    test('a url on another host: nothing started, dialled at once with no wait', () async {
      final c = await gravixJoinUrlAsync(creds(ownServer), wait: const Duration(seconds: 2));
      expect(autoStarts, isEmpty);
      expect(c.url, ownServer);
      expect(c.cause, 'cause=no-handle');

      // the SDK's run is out (started by an earlier fleet join): still no wait
      final gate = Completer<void>();
      gravixAutoRegionMeasurementStart = (u) => fake(u, gate);
      expect(gravixEnsureRegionMeasurement()?.startedBySdk, isTrue);
      final watch = Stopwatch()..start();
      final again = await gravixJoinUrlAsync(creds(ownServer), wait: const Duration(seconds: 2));
      expect(watch.elapsedMilliseconds, lessThan(300), reason: 'no wait');
      expect(again.url, ownServer);
      expect(again.source, GravixJoinUrlSource.token);
      expect(again.cause, contains('non-fleet-url'));
      final connected = <String>[];
      final w2 = Stopwatch()..start();
      final svc = GravixRoomService(
        regionProber: GravixRegionProber(probe: (url) async {}),
        regionDecisionCache: GravixRegionDecisionCache(),
        connectRoom: (room, url, token) async => connected.add(url),
        regionWait: const Duration(seconds: 2),
      );
      expect(await svc.connect(url: ownServer, token: 'opaque'), isTrue);
      expect(w2.elapsedMilliseconds, lessThan(1000), reason: 'no 2 s wait');
      expect(connected, [ownServer]);
      gate.complete();
    });

    test('off: gravixAutoRegionMeasurement = false, or the rollback', () async {
      gravixAutoRegionMeasurement = false;
      await gravixJoinUrlAsync(creds(fleetHost), wait: Duration.zero);
      expect(gravixEnsureRegionMeasurement(), isNull);
      gravixAutoRegionMeasurement = true;
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      await gravixJoinUrlAsync(creds(fleetHost), wait: Duration.zero);
      expect(gravixEnsureRegionMeasurement(), isNull);
      expect(autoStarts, isEmpty);
    });

    test('the app start after the SDK start: the app url replaces it', () async {
      final gate = Completer<void>()..complete();
      gravixAutoRegionMeasurementStart = (u) => fake(u, gate);
      final sdk = gravixEnsureRegionMeasurement()!;
      expect(sdk.startedBySdk, isTrue);
      expect(sdk.regionsUrl, kGravixDefaultRegionsUrl);
      expect(gravixEnsureRegionMeasurement(), same(sdk), reason: 'one handle');
      final app = handle = fake('https://console.example.test/v1/regions', gate);
      expect(gravixActiveRegionMeasurement(), same(app));
      expect(app.startedBySdk, isFalse);
      expect(app.regionsUrl, 'https://console.example.test/v1/regions');
      expect(log(), contains("app start replaces the SDK's"));
      // and with an app handle the SDK starts nothing
      expect(gravixEnsureRegionMeasurement(), same(app));
    });

    test('gravixStartRegionMeasurement twice with the same url: the second call is a no-op', () async {
      SharedPreferences.setMockInitialValues({});
      const url = 'https://console.example.test/v1/regions';
      final first = handle = gravixStartRegionMeasurement(regionsUrl: url);
      final second = gravixStartRegionMeasurement(regionsUrl: url);
      expect(second, same(first));
      expect(gravixActiveRegionMeasurement(), same(first));
      final other = gravixStartRegionMeasurement(regionsUrl: 'https://other.example.test/v1/regions');
      expect(other, isNot(same(first)), reason: 'another url is another measurement, as before');
      other.stop();
      first.stop();
      await first.ready.then((_) {}, onError: (Object _) {});
    });
  });

  group('retired hosts still fail with their typed error', () {
    for (final host in RetiredServerException.retiredHosts) {
      test(host, () async {
        await measured();
        final url = 'wss://$host';
        expect(gravixIsFleetUrl(url), isFalse, reason: 'never redirected');
        expect(gravixRacePinnedUrl(url), url);
        final connected = <String>[];
        await expectLater(
          service(connected).connect(url: url, token: 'opaque'),
          throwsA(isA<RetiredServerException>().having((e) => e.host, 'host', host)),
        );
        expect(connected, isEmpty);
        final engine = _DialEngine();
        final room = Room(engine: engine);
        await expectLater(room.connect(url, 'opaque'), throwsA(isA<RetiredServerException>()));
        expect(engine.dialled, isEmpty);
        expect(autoStarts, isEmpty);
        await room.dispose();
      });
    }
  });
}

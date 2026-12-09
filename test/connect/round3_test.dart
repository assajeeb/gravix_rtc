// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 round 3 (SPEC 2026-12-09 section 8, REVIEW.md): the rules that override round 2.
//  - H2: GravixPrejoin (the fast-join path GravixJoin apps use) set Room.gravixUrlChosen, which
//    round 2 read as "the caller walks its own ladder". Prejoin has none: a drained node's
//    500 / 503 on a fast join ended the join with no second region. Now only a caller that
//    really owns a ladder (GravixRoomService, the connection checks) says so, with its own flag.
//  - R1 / R2 (H3, M2): only a Leave{RECONNECT, MIGRATION, regions} moves a call; a failed move
//    target goes on to the leave's other regions in server order, then the SDK ladder, never
//    back to the draining region.
//  - R3 / R4 (M3, M4): a 4xx other than 401 / 403 / 404-room-missing allows one more rung and is
//    never remembered; only a server answer (5xx) marks a region at once.
//  - R5 (M1): rung 1 keeps the 2026-10-11 slow-network bounds (hedged dial, 30 s cap, 45 s
//    ceiling: v0.14.0 gravix_recovery_options.dart:38-41, constants.dart:50 10 s per dial);
//    round 2 cut it to 7.5 s with the hedge off. After a rung timed out, later rungs get 5 s.
//  - R12: GravixAutoRegion.enabled = false still restores 0.14.0 for every rule above.
import 'dart:io' show SocketException;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_fleet_restart.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_cache.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_prober.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
import 'package:gravix_rtc/src/join/gravix_join_url.dart' show gravixClearRecentJoinUrlChoices;
import 'package:gravix_rtc/src/join/gravix_prejoin.dart';
import 'package:gravix_rtc/src/room/gravix_room_service.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_models.pb.dart' as lk_models;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/region_url_provider.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart';
import 'package:http/http.dart' as http;

import '../support/fake_rtc.dart';

GravixRegionUrl snap(String region) => kGravixRegionSnapshot.firstWhere((e) => e.region == region);

/// The region of a fleet url, whatever its spelling (`scratch-sgp1` or `sgp1`).
String regionOfUrl(String url) {
  final m = RegExp(r'^wss://(?:scratch-)?([a-z]{3}[0-9])\.gravixcloud\.com/?$').firstMatch(url);
  return m?.group(1) ?? url;
}

String regionOfHost(String host) {
  final m = RegExp(r'^(?:scratch-)?([a-z]{3}[0-9])\.gravixcloud\.com$').firstMatch(host);
  return m?.group(1) ?? host;
}

ConnectException status(int code, [String body = '']) =>
    ConnectException(body, reason: gravixReasonForHttpStatus(code, body), statusCode: code);

ConnectException signalTimeout() =>
    ConnectException('Timed out waiting for SignalJoinResponseEvent', reason: ConnectionErrorReason.Timeout);

/// A core engine that records each dial and the bound the ladder gave it; [onDial] may fail it.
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
  final bounds = <Duration?>[];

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
    bounds.add(gravixTakeJoinDialTimeout());
    final f = fail(regionOfUrl(url));
    if (f != null) throw f;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final lines = <String>[];
  var spent = Duration.zero;

  setUp(() {
    gravixClearRegionMeasurement();
    GravixRegionHomeGuard.restoreDefaults();
    GravixAutoRegion.restoreDefaults();
    gravixForgetRefusedRegions();
    gravixClearRecentJoinUrlChoices();
    lines.clear();
    GravixRegionLog.sink = lines.add;
    gravixAutoRegionMeasurement = false;
    gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6));
    spent = Duration.zero;
    gravixLadderElapsedOverride = (real) => real + spent;
    installRecoveryChannelMocks();
    for (final ch in const ['dev.fluttercommunity.plus/device_info', 'dev.fluttercommunity.plus/package_info']) {
      messenger.setMockMethodCallHandler(MethodChannel(ch), (call) async => <String, dynamic>{});
    }
    messenger.setMockMethodCallHandler(Native.channel, (call) async => null);
    messenger.setMockMethodCallHandler(
      const MethodChannel('FlutterWebRTC.Method'),
      (call) async => call.method == 'getSources' ? <String, dynamic>{'sources': <dynamic>[]} : null,
    );
  });
  tearDown(() async {
    gravixTimeZoneOverride = () => null;
    gravixLadderElapsedOverride = null;
    GravixRegionLog.sink = null;
    GravixAutoRegion.restoreDefaults();
    GravixRegionHomeGuard.restoreDefaults();
    gravixClearRegionMeasurement();
    messenger.setMockMethodCallHandler(Native.channel, null);
    await GravixPrejoin.debugEndAll();
  });

  String log() => lines.join('\n');

  void directory(List<String> slugs) =>
      gravixNoteRegionDirectory([for (final r in slugs) snap(r)], shortlist: slugs, at: DateTime.now(), console: true);

  List<String> marked() => [
    for (final e in kGravixRegionSnapshot)
      if (gravixRegionRecentlyRefused(e.url, region: e.region)) e.region,
  ]..sort();

  /// One raw Room.connect over a dialling engine ('' = URL-free).
  Future<({List<String> dialled, List<Duration?> bounds, Object? error})> raw(
    Object? Function(String region) fail, {
    String url = '',
    void Function(Room room)? before,
  }) async {
    final engine = _DialEngine(fail);
    final room = Room(engine: engine);
    room.gravixJoinMedia = GravixRoomMedia.audio;
    before?.call(room);
    Object? error;
    try {
      await room.connect(url, 'opaque');
    } catch (e) {
      error = e;
    }
    await room.dispose();
    return (dialled: [for (final u in engine.dialled) regionOfUrl(u)], bounds: engine.bounds, error: error);
  }

  /// One service connect with the connect seam; [fail] may move the ladder clock.
  Future<({List<String> dialled, List<Duration?> bounds, bool ok, Object? error})> viaService(
    Object? Function(String region) fail,
  ) async {
    final dialled = <String>[];
    final bounds = <Duration?>[];
    final svc = GravixRoomService(
      regionProber: GravixRegionProber(probe: (url) async {}),
      regionDecisionCache: GravixRegionDecisionCache(),
      regionWait: const Duration(milliseconds: 100),
      connectRoom: (room, u, token) async {
        dialled.add(u);
        bounds.add(room.engine.gravixTakeJoinDialTimeout());
        final f = fail(regionOfUrl(u));
        if (f != null) throw f;
      },
    );
    final ok = await svc.connect(token: 'opaque');
    final error = svc.lastConnectError;
    await svc.dispose();
    return (dialled: [for (final u in dialled) regionOfUrl(u)], bounds: bounds, ok: ok, error: error);
  }

  // ── H2 ──────────────────────────────────────────────────────────────────────────────────

  group('H2: a prejoin / GravixJoin fast join keeps the Room\'s failover ladder', () {
    for (final variant in ['http 500', 'ws closed, no status']) {
      test('the fast join\'s fleet target is drained ($variant): the next region joins', () async {
        final engine = _DialEngine(
          (r) => r == 'dac1'
              ? (variant == 'http 500' ? status(500, 'no nodes available') : WebSocketException('closed'))
              : null,
        );
        final room = Room(engine: engine);
        final h = GravixPrejoin.start(
          key: 'h2-$variant',
          target: () => const GravixJoinTarget(url: 'wss://dac1.gravixcloud.com', token: 'opaque'),
          createRoom: () => room,
          abandonInBackground: false,
          attachTimeout: null,
        );
        final ok = await h.connected.timeout(const Duration(seconds: 5));
        expect([for (final u in engine.dialled) regionOfUrl(u)], ['dac1', 'blr1'], reason: log());
        expect(ok, isTrue, reason: '${h.error}\n${log()}');
        await h.leave();
      });
    }

    test('R11: a token-only target (no url) through the prejoin: the SDK picks, and fails over', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final engine = _DialEngine((r) => r == 'dac1' ? status(503, 'draining') : null);
      final room = Room(engine: engine);
      final h = GravixPrejoin.start(
        key: 'h2-token-only',
        target: () => const GravixJoinTarget(token: 'opaque'),
        createRoom: () => room,
        abandonInBackground: false,
        attachTimeout: null,
      );
      final ok = await h.connected.timeout(const Duration(seconds: 5));
      expect([for (final u in engine.dialled) regionOfUrl(u)], ['dac1', 'blr1'], reason: log());
      expect(ok, isTrue, reason: '${h.error}\n${log()}');
      await h.leave();
    });

    test('a caller that owns the ladder (service, connection check): Room dials its url once', () async {
      final r = await raw(
        (region) => region == 'dac1' ? status(500) : null,
        url: 'wss://dac1.gravixcloud.com',
        before: (room) => room
          ..gravixUrlChosen = true
          ..gravixLadderOwnedByCaller = true,
      );
      expect(r.dialled, ['dac1'], reason: log());
    });

    test('the service over real Rooms still dials one ladder (V8 shape: exactly three dials)', () async {
      directory(['dac1', 'blr1', 'sgp1', 'fra1']);
      final engines = <_DialEngine>[];
      final svc = GravixRoomService(
        regionProber: GravixRegionProber(probe: (url) async {}),
        regionDecisionCache: GravixRegionDecisionCache(),
        regionWait: const Duration(milliseconds: 100),
        createRoom: (options) {
          final e = _DialEngine(
            (r) => switch (r) {
              'dac1' => WebSocketException('closed'),
              'blr1' => WebSocketException('closed'),
              'sgp1' => status(503, 'no nodes'),
              _ => WebSocketException('closed'),
            },
          );
          engines.add(e);
          return Room(roomOptions: options, engine: e);
        },
      );
      expect(await svc.connect(token: 'opaque'), isFalse);
      await svc.dispose();
      expect([for (final e in engines) ...e.dialled.map(regionOfUrl)], ['dac1', 'blr1', 'sgp1'], reason: log());
    });
  });

  // ── R3 / R4 ─────────────────────────────────────────────────────────────────────────────

  group('R3 / R4: status classes and what marks a region', () {
    test('the classes: refusal, server, client, timeout, no answer', () {
      expect(gravixFailClass(status(401)), GravixFailClass.refusal);
      expect(gravixFailClass(status(403)), GravixFailClass.refusal);
      expect(gravixFailClass(status(404, 'requested room does not exist')), GravixFailClass.refusal);
      expect(gravixFailClass(status(500)), GravixFailClass.server);
      // a 503 with no body (an SFU restarting behind the proxy) is a 5xx too
      expect(gravixFailClass(status(503)), GravixFailClass.server);
      for (final s in [400, 404, 409, 429]) {
        expect(gravixFailClass(status(s, 'x')), GravixFailClass.client, reason: '$s');
      }
      expect(gravixFailClass(signalTimeout()), GravixFailClass.timeout);
      expect(gravixFailClass(GravixDialTimeoutException('dial', const Duration(seconds: 30))), GravixFailClass.timeout);
      expect(gravixFailClass(WebSocketException('closed')), GravixFailClass.noAnswer);
      expect(gravixFailClass(const SocketException('lookup failed')), GravixFailClass.noAnswer);
      // the SDK's own "no internet connection" 503 (no request made) is no server answer
      expect(
        gravixFailClass(
          ConnectException('no internet connection', reason: ConnectionErrorReason.InternalError, statusCode: 503),
        ),
        GravixFailClass.noAnswer,
      );
    });

    test('only a server answer is region evidence (a 4xx never is)', () {
      expect(gravixIsRegionEvidence(status(500)), isTrue);
      expect(gravixIsRegionEvidence(status(503)), isTrue);
      for (final s in [400, 404, 409, 429]) {
        expect(gravixIsRegionEvidence(status(s, 'x')), isFalse, reason: '$s');
      }
    });

    test('V16 through the raw Room: 400, 400 -> two dials, the 400 surfaces, nothing marked', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await raw((region) => region == 'sgp1' ? null : status(400, 'bad request'));
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
      expect(r.error, isA<ConnectException>().having((e) => e.statusCode, 'statusCode', 400));
      expect(marked(), isEmpty);
    });

    test('a 429 then a 503: one more rung after the 4xx, no third', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaService(
        (region) => switch (region) {
          'dac1' => status(429, 'slow down'),
          'blr1' => status(503, 'no nodes'),
          _ => null,
        },
      );
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
      expect(r.ok, isFalse);
      // the 503 marks blr1; the 429 never marks dac1
      expect(marked(), ['blr1']);
    });

    test('V17 through the raw Room: a 404 "room does not exist" stops, nothing marked', () async {
      directory(['dac1', 'blr1']);
      final r = await raw((region) => region == 'dac1' ? status(404, 'requested room does not exist') : null);
      expect(r.dialled, ['dac1'], reason: log());
      expect(marked(), isEmpty);
    });

    test('the restart ladder: one more rung after a 400, then stop; nothing marked', () {
      final ladder = GravixFleetRestartLadder(names: () => kGravixRegionSnapshot);
      final first = ladder.next(snap('dac1').url, status(400, 'bad'));
      expect(first, isA<GravixRestartNext>());
      final second = ladder.next((first as GravixRestartNext).url, status(400, 'bad'));
      expect(second, isA<GravixRestartStop>(), reason: log());
      expect(marked(), isEmpty);
    });
  });

  // ── R5 ──────────────────────────────────────────────────────────────────────────────────

  group('R5: rung bounds keep the slow-network fix', () {
    test('V19 through the raw Room: rung 1 the platform bounds, a timeout past 15 s, then one 5 s rung', () async {
      directory(['dac1', 'blr1']);
      final r = await raw((region) {
        if (region != 'dac1') return null;
        spent += const Duration(seconds: 45); // rung 1 ran its whole slow bound
        return signalTimeout();
      });
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
      expect(r.bounds, [null, const Duration(seconds: 5)], reason: log());
      expect(r.error, isNull);
      expect(marked(), ['dac1']);
    });

    test('a fast failure past 15 s starts no new rung', () async {
      directory(['dac1', 'blr1']);
      final r = await raw((region) {
        if (region != 'dac1') return null;
        spent += const Duration(seconds: 16);
        return WebSocketException('closed');
      });
      expect(r.dialled, ['dac1'], reason: log());
      expect(log(), contains('none(budget'));
    });

    test('the exception is one rung: two timeouts past 15 s, no third', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaService((region) {
        if (region == 'sgp1') return null;
        spent += const Duration(seconds: 45);
        return signalTimeout();
      });
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
      expect(r.bounds, [null, const Duration(seconds: 5)]);
      expect(r.ok, isFalse);
    });

    test('fast failures inside 15 s keep the platform bounds; after a timeout, 5 s', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaService(
        (region) => switch (region) {
          'dac1' => WebSocketException('closed'),
          'blr1' => signalTimeout(),
          _ => null,
        },
      );
      expect(r.dialled, ['dac1', 'blr1', 'sgp1'], reason: log());
      expect(r.bounds, [null, null, const Duration(seconds: 5)]);
      expect(r.ok, isTrue);
    });

    test(
      'through the real SignalClient: rung 1 with rungs behind it keeps the hedged dial (10 s / 30 s / 45 s)',
      () async {
        directory(['dac1', 'blr1', 'sgp1']);
        final calls = <({String host, Duration? cap, Duration? hedge, Duration? ceiling})>[];
        Future<GravixRtcWebSocket> connector(
          Uri uri, {
          WebSocketEventHandlers? options,
          Map<String, String>? headers,
          NetworkOptions? networkOptions,
          Object? preconnected,
          Duration? connectTimeout,
          Duration? hedgeAfter,
          Duration? connectWithin,
          Duration? upgradeWindow,
          Duration? dialCeiling,
        }) async {
          calls.add((host: uri.host, cap: connectTimeout, hedge: hedgeAfter, ceiling: dialCeiling));
          // dac1: a dial that ran its bound with no connection (a timeout); then a fast refusal
          if (calls.length == 1) throw GravixDialTimeoutException('no connection', connectTimeout, noConnection: true);
          throw WebSocketException('refused');
        }

        final sc = SignalClient(connector)..gravixValidateGet = (uri) async => http.Response('no nodes', 503);
        final room = Room(
          engine: Engine(connectOptions: const ConnectOptions(), roomOptions: const RoomOptions(), signalClient: sc),
        );
        room.gravixJoinMedia = GravixRoomMedia.audio;
        try {
          await room.connect('', 'opaque', connectOptions: const ConnectOptions(joinRetries: 0));
        } catch (_) {
          // every rung fails; the bounds are what this checks
        }
        await room.dispose();
        expect(calls.length, greaterThanOrEqualTo(2), reason: log());
        // v0.14.0: Timeouts.connection 10 s (constants.dart:50) per hedge, signalDialCap 30 s,
        // signalDialCeiling 45 s (gravix_recovery_options.dart:38-41)
        expect(regionOfHost(calls[0].host), 'dac1');
        expect(calls[0].hedge, const Duration(seconds: 10));
        expect(calls[0].cap, const Duration(seconds: 30));
        expect(calls[0].ceiling, const Duration(seconds: 45));
        // after the timeout: a plain 5 s dial, no hedge
        expect(calls[1].cap, const Duration(seconds: 5));
        expect(calls[1].hedge, isNull);
      },
    );
  });

  // ── R1 / R2 (V13 - V15) ────────────────────────────────────────────────────────────────

  group('R1 / R2: the drain move (V13 - V15)', () {
    Room? room;
    tearDown(() async {
      await room?.dispose();
      room = null;
    });

    /// A session on dac1 (video unless [audio]); fresh dials to [failing] regions fail with no
    /// answer (a closed socket; the validate request finds no route either).
    Future<FakeSignalServer> session({Set<String> failing = const {}, bool audio = false}) async {
      final server = FakeSignalServer()..joinResponse = ((_) => fakeJoinResponse());
      var armed = false;
      server.onDial = (uri) async {
        final resume = uri.queryParameters['reconnect'] == '1';
        if (armed && !resume && failing.contains(regionOfHost(uri.host))) throw WebSocketException('closed');
      };
      final pcs = FakePcFactory();
      autoConnectPcs(pcs);
      final opts = RoomOptions(reconnectPolicy: FastPolicy());
      final sc = SignalClient(server.connect)
        ..gravixValidateGet = (uri) async => throw const SocketException('no route to host');
      final r = room = Room(
        engine: Engine(
          connectOptions: ConnectOptions(timeouts: fastTimeouts()),
          roomOptions: opts,
          signalClient: sc,
          peerConnectionCreate: pcs.create,
        ),
        roomOptions: opts,
      );
      r.gravixJoinMedia = audio ? GravixRoomMedia.audio : GravixRoomMedia.video;
      await r.connect(
        'wss://x.example',
        'tok',
        connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0),
      );
      r.engine.url = 'wss://dac1.gravixcloud.com';
      r.engine.gravixSessionMedia = r.gravixJoinMedia;
      armed = true;
      return server;
    }

    void leave(FakeSignalServer s, lk_models.DisconnectReason reason, List<String> slugs) => s.last.deliver(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          action: lk_rtc.LeaveRequest_Action.RECONNECT,
          reason: reason,
          regions: lk_rtc.RegionSettings(
            regions: [for (final r in slugs) lk_rtc.RegionInfo(region: r, url: 'wss://$r.gravixcloud.com')],
          ),
        ),
      ),
    );

    List<String> freshDials(FakeSignalServer s, int from) => [
      for (final u in s.dials.skip(from))
        if (u.queryParameters['reconnect'] != '1') regionOfHost(u.host),
    ];

    test('V13: RECONNECT naming regions without MIGRATION rejoins the same region, marks nothing', () async {
      final server = await session();
      final before = server.dials.length;
      leave(server, lk_models.DisconnectReason.UNKNOWN_REASON, ['blr1']);
      expect(await eventually(() => freshDials(server, before).isNotEmpty), isTrue, reason: log());
      expect(freshDials(server, before).first, 'dac1', reason: log());
      expect(marked(), isEmpty);
    });

    test('V14: the move target fails -> the leave\'s next region in server order, never dac1', () async {
      final server = await session(failing: {'blr1'});
      final before = server.dials.length;
      leave(server, lk_models.DisconnectReason.MIGRATION, ['blr1', 'sgp1']);
      expect(await eventually(() => freshDials(server, before).contains('sgp1')), isTrue, reason: log());
      expect(freshDials(server, before).take(2), ['blr1', 'sgp1'], reason: log());
      expect(freshDials(server, before), isNot(contains('dac1')));
      expect(await eventually(() => room!.engine.url == 'wss://sgp1.gravixcloud.com'), isTrue, reason: log());
      // dac1 on the leave; blr1 failed with no answer, marked because sgp1 then joined (R3)
      expect(await eventually(() => marked().contains('blr1')), isTrue, reason: log());
      expect(marked(), ['blr1', 'dac1'], reason: log());
    });

    test('V15: no usable named region (doh1 is audio-only) -> the SDK ladder minus dac1', () async {
      final server = await session();
      final before = server.dials.length;
      leave(server, lk_models.DisconnectReason.MIGRATION, ['doh1']);
      expect(await eventually(() => freshDials(server, before).isNotEmpty), isTrue, reason: log());
      expect(freshDials(server, before).first, 'blr1', reason: log());
      expect(marked(), ['dac1'], reason: log());
    });

    // round 4 (SPEC R1-2): a MIGRATION leave with an EMPTY regions list still moves: the draining
    // region is marked bad for 60 s and the SDK ladder (without it) is walked. Round 3 rejoined dac1.
    test('R1-2: MIGRATION with an empty regions list -> the SDK ladder minus dac1, dac1 marked', () async {
      final server = await session();
      final before = server.dials.length;
      leave(server, lk_models.DisconnectReason.MIGRATION, const []);
      expect(await eventually(() => freshDials(server, before).isNotEmpty), isTrue, reason: log());
      expect(freshDials(server, before).first, 'blr1', reason: log());
      expect(marked(), ['dac1'], reason: log());
    });

    test('R1-2: MIGRATION with no regions field at all moves the same way', () async {
      final server = await session();
      final before = server.dials.length;
      server.last.deliver(
        lk_rtc.SignalResponse(
          leave: lk_rtc.LeaveRequest(
            action: lk_rtc.LeaveRequest_Action.RECONNECT,
            reason: lk_models.DisconnectReason.MIGRATION,
          ),
        ),
      );
      expect(await eventually(() => freshDials(server, before).isNotEmpty), isTrue, reason: log());
      expect(freshDials(server, before).first, 'blr1', reason: log());
      expect(marked(), ['dac1'], reason: log());
    });

    test('R1-2 rollback (drainMove = false): an empty MIGRATION leave rejoins dac1, marks nothing', () async {
      GravixAutoRegion.drainMove = false;
      final server = await session();
      final before = server.dials.length;
      leave(server, lk_models.DisconnectReason.MIGRATION, const []);
      expect(await eventually(() => freshDials(server, before).isNotEmpty), isTrue, reason: log());
      expect(freshDials(server, before).first, 'dac1', reason: log());
      expect(marked(), isEmpty);
    });

    test('a drain whose every target fails: at most 3 rungs, and the next attempt is not dac1', () async {
      final server = await session(failing: {'blr1', 'sgp1', 'fra1', 'nyc1', 'doh1'});
      final before = server.dials.length;
      leave(server, lk_models.DisconnectReason.MIGRATION, ['blr1', 'sgp1', 'fra1']);
      expect(await eventually(() => freshDials(server, before).length >= 4), isTrue, reason: log());
      final d = freshDials(server, before);
      expect(d.take(3), ['blr1', 'sgp1', 'fra1'], reason: log());
      expect(d.take(4), isNot(contains('dac1')), reason: log());
      expect(log(), contains('none(max=3)'));
    });
  });

  // ── R12 ─────────────────────────────────────────────────────────────────────────────────

  // round 4 (REVIEW2 item 7): the same checks under the one-call rollback
  for (final (name, off) in [
    ('GravixAutoRegion.enabled = false', () => GravixAutoRegion.enabled = false),
    ('GravixAutoRegion.rollbackTo0140()', GravixAutoRegion.rollbackTo0140),
  ]) {
    group('R12: $name is still 0.14.0', () {
      setUp(off);

      test('every status >= 400 refuses (no class, no marks)', () {
        expect(gravixReasonForHttpStatus(400), ConnectionErrorReason.NotAllowed);
        expect(gravixReasonForHttpStatus(503), ConnectionErrorReason.NotAllowed);
        gravixNoteRegionRefused(snap('dac1').url, region: 'dac1', cause: 'x');
        expect(marked(), isEmpty);
      });

      test('a fleet fast join dials its url only (no ladder, no bound)', () async {
        final r = await raw((region) => region == 'dac1' ? WebSocketException('closed') : null, url: snap('dac1').url);
        expect(r.dialled.first, 'dac1');
        expect(r.dialled, isNot(contains('blr1')));
        expect(r.bounds.first, isNull);
      });

      test('a MIGRATION leave rejoins the session url', () async {
        final server = FakeSignalServer()..joinResponse = ((_) => fakeJoinResponse());
        final pcs = FakePcFactory();
        autoConnectPcs(pcs);
        final opts = RoomOptions(reconnectPolicy: FastPolicy());
        final r = Room(
          engine: Engine(
            connectOptions: ConnectOptions(timeouts: fastTimeouts()),
            roomOptions: opts,
            signalClient: SignalClient(server.connect),
            peerConnectionCreate: pcs.create,
          ),
          roomOptions: opts,
        );
        addTearDown(r.dispose);
        await r.connect(
          'wss://x.example',
          'tok',
          connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0),
        );
        r.engine.url = 'wss://dac1.gravixcloud.com';
        final before = server.dials.length;
        server.last.deliver(
          lk_rtc.SignalResponse(
            leave: lk_rtc.LeaveRequest(
              action: lk_rtc.LeaveRequest_Action.RECONNECT,
              reason: lk_models.DisconnectReason.MIGRATION,
              regions: lk_rtc.RegionSettings(
                regions: [lk_rtc.RegionInfo(region: 'blr1', url: 'wss://blr1.gravixcloud.com')],
              ),
            ),
          ),
        );
        expect(await eventually(() => server.dials.length > before), isTrue);
        expect(regionOfHost(server.dials[before].host), 'dac1');
      });
    });
  }
}

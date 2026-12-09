// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 round 2 (2026-12-09): parity with the JS core (core-RESULTS.md "Round 2") for the
// join ladder. Each group failed before its fix (flutter-round2-red-run.txt):
//  - a draining node's 503 names a region (`retry_region` / `retry_url`): it is tried next;
//  - the service's ladder and the core Room's ladder ran NESTED (a service rung was a
//    Room.connect, which walked its own ladder underneath: up to 9 dials, two budgets);
//  - which 4xx refuse the token: 401 / 403 (and a 404 "requested room does not exist"), as
//    the core; any other status is the server's trouble and fails over;
//  - (round 2 bounded each rung's dial by its share of the 15 s budget; round 3, R5, undid that
//    for every rung before a timeout: see the "rung bounds" group);
//  - the 60 s memory: a region is remembered only on evidence (the server answered), or when
//    a later rung of the same connect joined (a phone offline is not a region's fault);
//  - the raw Room's "app url once" after a refused pick: any NotAllowed (core), not 401 only.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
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
import 'package:gravix_rtc/src/rtc_core/src/constants.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/region_url_provider.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart';

GravixRegionUrl snap(String region) => kGravixRegionSnapshot.firstWhere((e) => e.region == region);

/// The region of a fleet url, whatever its spelling (the snapshot's `scratch-sgp1` host or
/// the public `sgp1` one a server names).
String regionOfUrl(String url) {
  final m = RegExp(r'^wss://(?:scratch-)?([a-z]{3}[0-9])\.gravixcloud\.com$').firstMatch(url);
  return m?.group(1) ?? url;
}

const drainBody =
    '{"reason":"no_serving_node","region":"dac1","draining":true,'
    '"retry_region":"sgp1","retry_url":"wss://sgp1.gravixcloud.com"}';

ConnectException drained({String? hintRegion = 'sgp1', String? hintUrl = 'wss://sgp1.gravixcloud.com'}) =>
    ConnectException(
      drainBody,
      reason: gravixReasonForHttpStatus(503),
      statusCode: 503,
      gravixRetryHint: hintRegion == null && hintUrl == null
          ? null
          : GravixRetryHint(region: hintRegion, url: hintUrl, refusal: 'no_serving_node'),
    );

/// A core engine that records each dial (and the dial bound the ladder gave it) and fails the
/// regions [fail] names with the error it returns.
class _DialEngine extends Engine {
  _DialEngine(this.fail, {this.delay})
    : super(
        connectOptions: const ConnectOptions(),
        roomOptions: const RoomOptions(),
        signalClient: SignalClient((uri, {options, headers, networkOptions, preconnected}) async {
          throw Exception('no network in tests');
        }),
      );
  final Map<String, Object Function()> fail;
  final Duration? delay;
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
    if (delay != null) await Future<void>.delayed(delay!);
    final f = fail[regionOfUrl(url)];
    if (f != null) throw f();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final lines = <String>[];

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
    gravixTimeZoneOverride = () => null;
    gravixAutoRegionClock = null;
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

  /// One service connect through the connect seam (no Room underneath).
  Future<({List<String> dialled, bool ok, Object? error})> viaService(
    Map<String, Object Function()> fail, {
    String? url,
    Duration? delay,
  }) async {
    final dialled = <String>[];
    final svc = GravixRoomService(
      regionProber: GravixRegionProber(probe: (url) async {}),
      regionDecisionCache: GravixRegionDecisionCache(),
      regionWait: const Duration(milliseconds: 100),
      connectRoom: (room, u, token) async {
        dialled.add(u);
        if (delay != null) await Future<void>.delayed(delay);
        final f = fail[regionOfUrl(u)];
        if (f != null) throw f();
      },
    );
    final ok = await svc.connect(url: url, token: 'opaque');
    final error = svc.lastConnectError;
    await svc.dispose();
    return (dialled: [for (final u in dialled) regionOfUrl(u)], ok: ok, error: error);
  }

  /// One service connect with real Rooms over a dialling engine (the path an app runs).
  Future<({List<String> dialled, List<Duration?> bounds, bool ok})> viaServiceRooms(
    Map<String, Object Function()> fail, {
    String? url,
    Duration? delay,
  }) async {
    final engines = <_DialEngine>[];
    final svc = GravixRoomService(
      regionProber: GravixRegionProber(probe: (url) async {}),
      regionDecisionCache: GravixRegionDecisionCache(),
      regionWait: const Duration(milliseconds: 100),
      createRoom: (options) {
        final e = _DialEngine(fail, delay: delay);
        engines.add(e);
        return Room(roomOptions: options, engine: e);
      },
    );
    final ok = await svc.connect(url: url, token: 'opaque');
    await svc.dispose();
    return (
      dialled: [for (final e in engines) ...e.dialled.map(regionOfUrl)],
      bounds: [for (final e in engines) ...e.bounds],
      ok: ok,
    );
  }

  /// One raw Room.connect over a dialling engine.
  Future<({List<String> dialled, List<Duration?> bounds})> raw(
    Map<String, Object Function()> fail, {
    required String url,
    GravixRoomMedia media = GravixRoomMedia.audio,
  }) async {
    final engine = _DialEngine(fail);
    final room = Room(engine: engine);
    room.gravixJoinMedia = media;
    try {
      await room.connect(url, 'opaque');
    } catch (_) {
      // the dials are what this checks
    }
    await room.dispose();
    return (dialled: [for (final u in engine.dialled) regionOfUrl(u)], bounds: engine.bounds);
  }

  group('which statuses refuse the token (core SignalClient.handleConnectionError)', () {
    test('401 / 403 / 404 "requested room does not exist": NotAllowed, no failover', () {
      expect(gravixReasonForHttpStatus(401), ConnectionErrorReason.NotAllowed);
      expect(gravixReasonForHttpStatus(403), ConnectionErrorReason.NotAllowed);
      expect(gravixReasonForHttpStatus(404, 'requested room does not exist'), ConnectionErrorReason.NotAllowed);
    });

    test('any other 4xx (400, 404, 408, 429) is not a refusal of the token: the ladder moves on', () {
      for (final s in [400, 404, 408, 429]) {
        expect(gravixReasonForHttpStatus(s, 'whatever'), ConnectionErrorReason.InternalError, reason: '$s');
        final e = ConnectException('', reason: gravixReasonForHttpStatus(s), statusCode: s);
        expect(gravixIsAuthRefusal(e), isFalse, reason: '$s');
      }
    });

    test('a 429 on the pick: the service ladder takes the next region', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaService({
        'dac1': () => ConnectException('slow down', reason: gravixReasonForHttpStatus(429), statusCode: 429),
      });
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
      expect(r.ok, isTrue);
    });

    test('rollback (enabled = false): every 4xx is NotAllowed again', () {
      GravixAutoRegion.enabled = false;
      expect(gravixReasonForHttpStatus(429), ConnectionErrorReason.NotAllowed);
    });
  });

  group('the 503 retry hint', () {
    test('parse: retry_region / retry_url from the JSON body; a text body has none', () {
      final h = gravixParseRetryHint(drainBody, refusal: 'no_serving_node')!;
      expect(h.region, 'sgp1');
      expect(h.url, 'wss://sgp1.gravixcloud.com');
      expect(h.refusal, 'no_serving_node');
      expect(gravixParseRetryHint('{"reason":"no_serving_node","region":"dac1"}'), isNull);
      expect(gravixParseRetryHint('could not find any available nodes'), isNull);
      expect(gravixParseRetryHint('{not json'), isNull);
      expect(gravixParseRetryHint('{"retry_region":7,"retry_url":""}'), isNull);
      expect(gravixParseRetryHint('{"retry_region":"blr1"}')!.region, 'blr1');
    });

    group('through the real signal client (loopback)', () {
      late HttpServer server;
      setUp(() async {
        HttpOverrides.global = null;
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          req.response.statusCode = 503;
          req.response.headers.set('X-Gravix-Refusal', 'no_serving_node');
          req.response.headers.contentType = ContentType.json;
          req.response.write(drainBody);
          await req.response.close();
        });
      });
      tearDown(() async => server.close(force: true));

      test('a drained node\'s 503: InternalError, status 503, the hint on the error, region evidence', () async {
        final sc = SignalClient(GravixRtcWebSocket.connect);
        addTearDown(sc.dispose);
        Object? err;
        try {
          await sc.connect(
            'ws://127.0.0.1:${server.port}',
            'tok',
            connectOptions: const ConnectOptions(
              timeouts: Timeouts(
                connection: Duration(seconds: 3),
                debounce: Duration(milliseconds: 100),
                publish: Duration(seconds: 3),
                subscribe: Duration(seconds: 3),
                peerConnection: Duration(seconds: 3),
                iceRestart: Duration(seconds: 3),
              ),
            ),
            roomOptions: const RoomOptions(),
          );
        } catch (e) {
          err = e;
        }
        expect(err, isA<ConnectException>().having((e) => e.statusCode, 'statusCode', 503));
        final e = err as ConnectException;
        expect(e.reason, ConnectionErrorReason.InternalError);
        expect(e.gravixRetryHint?.region, 'sgp1');
        expect(e.gravixRetryHint?.url, 'wss://sgp1.gravixcloud.com');
        expect(e.gravixRetryHint?.refusal, 'no_serving_node');
        expect(gravixIsRegionEvidence(e), isTrue);
      });
    });

    test('apply: the hinted fleet region goes first; not when tried, refused lately, not fleet, or media says no', () {
      final known = [...kGravixRegionSnapshot];
      final q = [snap('blr1').url, snap('sgp1').url];
      final dac1 = 'wss://dac1.gravixcloud.com';
      var r = gravixApplyRetryHint(
        q,
        const GravixRetryHint(region: 'sgp1'),
        known: known,
        tried: [dac1],
      );
      expect(r.queue.map(regionOfUrl), ['sgp1', 'blr1']);
      expect(r.used, 'sgp1');
      // a region the ladder does not hold is added in front (the cap still bounds the connect)
      r = gravixApplyRetryHint(
        ['wss://blr1.gravixcloud.com'],
        const GravixRetryHint(url: 'wss://fra1.gravixcloud.com'),
        known: known,
        tried: [dac1],
      );
      expect(r.queue.map(regionOfUrl), ['fra1', 'blr1']);
      // tried by this connect
      r = gravixApplyRetryHint(
        q,
        const GravixRetryHint(region: 'dac1'),
        known: known,
        tried: [dac1],
      );
      expect(r.used, isNull);
      expect(r.queue, q);
      // refused in the last minute
      gravixNoteRegionRefused('wss://sgp1.gravixcloud.com', region: 'sgp1', cause: 'test', evidence: true);
      r = gravixApplyRetryHint(
        q,
        const GravixRetryHint(region: 'sgp1'),
        known: known,
        tried: [dac1],
      );
      expect(r.used, isNull);
      gravixForgetRefusedRegions();
      // not a fleet url: never sends a join to a host the SDK does not know
      r = gravixApplyRetryHint(
        q,
        const GravixRetryHint(url: 'wss://evil.example.org'),
        known: known,
        tried: [dac1],
      );
      expect(r.used, isNull);
      // the SDK's own entry carries the media rule: doh1 is audio-only (the server spells it
      // without the scratch- host)
      r = gravixApplyRetryHint(
        q,
        const GravixRetryHint(region: 'doh1', url: 'wss://scratch-doh1.gravixcloud.com'),
        known: known,
        tried: [dac1],
        media: GravixRoomMedia.video,
      );
      expect(r.used, isNull);
      // rollback
      GravixAutoRegion.retryHint = false;
      r = gravixApplyRetryHint(
        q,
        const GravixRetryHint(region: 'sgp1'),
        known: known,
        tried: [dac1],
      );
      expect(r.queue, q);
    });

    test('service ladder: dac1 drained with retry sgp1 -> sgp1 next (not blr1)', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaService({'dac1': drained});
      expect(r.dialled, ['dac1', 'sgp1'], reason: log());
      expect(log(), contains('retryHint from=dac1 -> sgp1'));
    });

    test('raw Room ladder: the same', () async {
      final r = await raw({'dac1': drained}, url: 'wss://dac1.gravixcloud.com');
      expect(r.dialled, ['dac1', 'sgp1'], reason: log());
    });

    test('rollback (retryHint = false): the SDK\'s own order', () async {
      GravixAutoRegion.retryHint = false;
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaService({'dac1': drained});
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
    });
  });

  group('one ladder per connect (service over real Rooms)', () {
    test('V4 shape: dac1 drained -> blr1 lands; nothing dialled under the service\'s rungs', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaServiceRooms({
        'dac1': () => ConnectException('no nodes', reason: gravixReasonForHttpStatus(500), statusCode: 500),
      });
      expect(r.ok, isTrue);
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
    });

    test('V8 shape: three regions fail -> exactly three dials', () async {
      directory(['dac1', 'blr1', 'sgp1', 'fra1']);
      final r = await viaServiceRooms({
        'dac1': () => WebSocketException('closed'),
        'blr1': () => ConnectException('timeout', reason: ConnectionErrorReason.Timeout),
        // (with a reason text: an empty 503 is a restarting SFU, which the last rung retries)
        'sgp1': () => ConnectException('no nodes', reason: gravixReasonForHttpStatus(503), statusCode: 503),
        'fra1': () => WebSocketException('closed'),
      });
      expect(r.ok, isFalse);
      expect(r.dialled, ['dac1', 'blr1', 'sgp1'], reason: log());
    });
  });

  // round 3 (SPEC section 8 R5, REVIEW M1): round 2 gave rung 1 half the budget (7.5 s) with the
  // hedged dial off whenever more rungs followed, undoing the 2026-10-11 slow-network fix (TCP + TLS
  // took 14-24 s on a "Very Bad Network" path that works). Now every rung keeps the platform's own
  // bounds until a rung has timed out; the budget only decides whether a NEXT rung starts.
  group('rung bounds (R5: the platform\'s slow-network bounds until a timeout)', () {
    test('service over real Rooms: fast failures, every rung keeps the platform bounds', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      final r = await viaServiceRooms({
        'dac1': () => WebSocketException('closed'),
        'blr1': () => WebSocketException('closed'),
      });
      expect(r.dialled, ['dac1', 'blr1', 'sgp1'], reason: log());
      expect(r.bounds, [null, null, null]);
    });

    test('no new rung once the budget is spent (a fast failure)', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      GravixAutoRegion.connectBudget = const Duration(milliseconds: 500);
      final r = await viaService({
        'dac1': () => WebSocketException('closed'),
        'blr1': () => WebSocketException('closed'),
      }, delay: const Duration(milliseconds: 300));
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
      expect(log(), contains('budget'));
    });

    test('raw Room: the same bounds', () async {
      final r = await raw({'dac1': () => WebSocketException('closed')}, url: 'wss://dac1.gravixcloud.com');
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
      expect(r.bounds, [null, null]);
    });

    test('a lone rung (an app\'s own server) keeps the app\'s own dial bounds', () async {
      final r = await raw({}, url: 'wss://rtc.example.org');
      expect(r.bounds, [null]);
    });
  });

  group('the 60 s memory: evidence only (core isRegionEvidence)', () {
    test('a server answer (503) is remembered at once', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      await viaService({'dac1': () => drained(hintRegion: null, hintUrl: null)});
      expect(gravixRegionRecentlyRefused(snap('dac1').url, region: 'dac1'), isTrue);
    });

    test('no status (a closed socket) then nothing joins: not remembered (the phone may be offline)', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      await viaService({
        'dac1': () => WebSocketException('closed'),
        'blr1': () => WebSocketException('closed'),
        'sgp1': () => WebSocketException('closed'),
      });
      for (final r in ['dac1', 'blr1', 'sgp1']) {
        expect(gravixRegionRecentlyRefused(snap(r).url, region: r), isFalse, reason: r);
      }
    });

    test('no status, then a later rung joins: now it was the region\'s', () async {
      directory(['dac1', 'blr1', 'sgp1']);
      await viaService({'dac1': () => WebSocketException('closed')});
      expect(gravixRegionRecentlyRefused(snap('dac1').url, region: 'dac1'), isTrue);
      expect(gravixRegionRecentlyRefused(snap('blr1').url, region: 'blr1'), isFalse);
    });

    test('the SDK\'s own "no internet connection" 503 is no server answer', () {
      expect(
        gravixIsRegionEvidence(
          ConnectException('no internet connection', reason: ConnectionErrorReason.InternalError, statusCode: 503),
        ),
        isFalse,
      );
      expect(gravixIsRegionEvidence(WebSocketException('closed')), isFalse);
      expect(gravixIsRegionEvidence(drained()), isTrue);
    });
  });

  group('the app\'s url once after a refused pick (core Room.ts given-url retry)', () {
    test('raw Room: a 403 on the SDK\'s pick dials the given fleet url once', () async {
      final r = await raw({
        'dac1': () => ConnectException('forbidden', reason: gravixReasonForHttpStatus(403), statusCode: 403),
      }, url: 'wss://blr1.gravixcloud.com');
      expect(r.dialled, ['dac1', 'blr1'], reason: log());
    });

    test('URL-free: one dial, no fallback (V6)', () async {
      final r = await raw({
        'dac1': () => ConnectException('bad token', reason: gravixReasonForHttpStatus(401), statusCode: 401),
      }, url: '');
      expect(r.dialled, ['dac1'], reason: log());
    });
  });
}

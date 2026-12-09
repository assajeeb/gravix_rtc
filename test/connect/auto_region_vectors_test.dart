// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 (SPEC 2026-12-09, "Auto region -- one behaviour for every Gravix SDK"): the
// shared vectors (test/fixtures/auto_region_vectors.json, a copy of the spec folder's
// VECTORS.json), each run through GravixRoomService.connect with the connect seam. Nothing
// dials: the seam records the url of every attempt and fails the ones the vector says.
//
// What failed before 0.15.0 (run with GravixAutoRegion.enabled = false, the rollback, at
// the bottom of this file): a cold start dialled the app's url (V2, V11), a drained node's
// 500 ended the join (V4, V5: the validate answer counted as a refused token, and a pick
// with no region list had no rung behind it), a connect could dial more than 3 regions
// (V8), and a region that refused 20 s ago was the next connect's first pick (V9).
import 'dart:convert';
import 'dart:io' show File;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/backend/gravix_token_provider.dart';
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
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/region_url_provider.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart' show WebSocketException;

/// The built-in (snapshot) entry of [region]: the vectors name regions, the SDK's own
/// list gives the hosts.
GravixRegionUrl snap(String region) => kGravixRegionSnapshot.firstWhere((e) => e.region == region);

String regionOfUrl(String url) {
  for (final e in kGravixRegionSnapshot) {
    if (e.url == url) return e.region;
  }
  return url;
}

/// UTC offsets of the vectors' zones (the IANA name is passed too; a second group of
/// tests checks the offset-only path).
const offsets = {
  'Asia/Dhaka': Duration(hours: 6),
  'Asia/Riyadh': Duration(hours: 3),
  'Asia/Kolkata': Duration(hours: 5, minutes: 30),
};

/// The exact error the SDK's signal client raises for each vector cause.
List<Object> errorsFor(String cause) => switch (cause) {
  // a drained node answers a new room's /rtc/validate with 500; on a platform where the
  // WebSocket carries no status the same dial is a closed socket: both must fail over
  'http-500-or-ws-closed-no-status' => [
    ConnectException('', reason: gravixReasonForHttpStatus(500), statusCode: 500),
    WebSocketException('Connection closed before full header was received'),
  ],
  'ws-closed-no-status' => [WebSocketException('Connection closed before full header was received')],
  'signal-timeout' => [
    ConnectException('timed out waiting for the join response', reason: ConnectionErrorReason.Timeout),
  ],
  'http-503' => [ConnectException('', reason: gravixReasonForHttpStatus(503), statusCode: 503)],
  '401' => [ConnectException('invalid token', reason: gravixReasonForHttpStatus(401), statusCode: 401)],
  '403' => [ConnectException('forbidden', reason: gravixReasonForHttpStatus(403), statusCode: 403)],
  // round 3 (SPEC section 8 R4): a client-side 4xx (bad join request, a rate limit) is not the
  // region's fault: one more rung at most, never remembered
  'http-400' => [ConnectException('bad join request', reason: gravixReasonForHttpStatus(400), statusCode: 400)],
  // the server's text for a room the token may not create (rtcservice.go): stops the join
  'http-404-room-not-found' => [
    ConnectException(
      'requested room does not exist',
      reason: gravixReasonForHttpStatus(404, 'requested room does not exist'),
      statusCode: 404,
    ),
  ],
  // R5: the first rung ran its whole slow-network bound (hedged dial 30 s / ceiling 45 s) and
  // timed out; the harness moves the ladder clock past it (see [run])
  'signal-timeout-at-platform-slow-bound' => [
    ConnectException('timed out waiting for the join response', reason: ConnectionErrorReason.Timeout),
  ],
  'cancelled' => [StateError('cancelled')],
  _ => throw ArgumentError('unknown cause $cause'),
};

/// A core engine that records the url of every dial and fails the regions [fail] names
/// (the raw `Room.connect(url, token)` path: GravixJoin, apps that drive the core Room).
class _DialEngine extends Engine {
  _DialEngine(this.fail)
    : super(
        connectOptions: const ConnectOptions(),
        roomOptions: const RoomOptions(),
        signalClient: SignalClient((uri, {options, headers, networkOptions, preconnected}) async {
          throw Exception('no network in tests');
        }),
      );
  final Map<String, String> fail;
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
    final cause = fail[regionOfUrl(url)];
    if (cause != null) throw errorsFor(cause).first;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final cases =
      (jsonDecode(File('test/fixtures/auto_region_vectors.json').readAsStringSync()) as Map<String, dynamic>)['cases']
          as List<dynamic>;
  final lines = <String>[];
  var now = DateTime(2026, 12, 9, 12);

  setUp(() {
    gravixClearRegionMeasurement();
    GravixRegionHomeGuard.restoreDefaults();
    GravixAutoRegion.restoreDefaults();
    gravixForgetRefusedRegions();
    // (a raw connect with a url a lookup just handed out dials it as it is)
    gravixClearRecentJoinUrlChoices();
    now = DateTime(2026, 12, 9, 12);
    gravixAutoRegionClock = () => now;
    lines.clear();
    GravixRegionLog.sink = lines.add;
    gravixAutoRegionMeasurement = false;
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
    gravixLadderElapsedOverride = null;
    gravixTimeZoneOverride = () => null; // as test/flutter_test_config.dart leaves it
    gravixAutoRegionClock = null;
    GravixRegionLog.sink = null;
    GravixAutoRegion.restoreDefaults();
    GravixRegionHomeGuard.restoreDefaults();
    gravixClearRegionMeasurement();
    messenger.setMockMethodCallHandler(Native.channel, null);
    await GravixPrejoin.debugEndAll();
  });

  String log() => lines.join('\n');

  /// Sets the world of [v] up (time zone, directory, measurement, prior refusals) and
  /// returns what one connect dialled and how it ended.
  Future<({List<String> dialled, bool ok, Object? error, List<Duration?> bounds})> run(
    Map<String, dynamic> v, {
    int errorVariant = 0,
  }) async {
    final tz = v['tz'] as String;
    gravixTimeZoneOverride = () => (name: tz, offset: offsets[tz]!);
    final dir = v['directory'] as String?;
    if (dir != null) {
      final slugs = dir.split(':').last.split(',');
      // fetched just now (the nearest pick reads the wall clock for the directory's age)
      gravixNoteRegionDirectory([for (final r in slugs) snap(r)], shortlist: slugs, at: DateTime.now(), console: true);
    }
    final measured = (v['measurement'] as Map<String, dynamic>?)?.cast<String, int>();
    if (measured != null) {
      final seen = <String>{};
      await gravixMeasureRegions(
        regionUrls: [for (final r in measured.keys) snap(r)],
        // the first sample of each region is the cold one (dropped by the selection)
        sampler: (r) async => Duration(milliseconds: measured[r.region]! + (seen.add(r.region) ? 300 : 0)),
        networkType: () async => 'wifi',
      );
    }
    final prior = (v['prior'] as Map<String, dynamic>?)?.cast<String, String>() ?? const {};
    for (final e in prior.entries) {
      final ago = int.parse(RegExp(r'(\d+) s ago').firstMatch(e.value)!.group(1)!);
      gravixNoteRegionRefused(
        snap(e.key).url,
        region: e.key,
        cause: 'prior',
        now: now.subtract(Duration(seconds: ago)),
      );
    }
    final fail = (v['fail'] as Map<String, dynamic>).cast<String, String>();
    final dialled = <String>[];
    // round 3 (R5): the dial bound each rung was given (null = the platform's own slow-network
    // bounds: the hedged dial, signalDialCap 30 s, signalDialCeiling 45 s)
    final bounds = <Duration?>[];
    // the ladder's clock: a rung that "ran its slow bound" moves it 45 s on
    var spent = Duration.zero;
    gravixLadderElapsedOverride = (real) => real + spent;
    late GravixRoomService svc;
    svc = GravixRoomService(
      regionProber: GravixRegionProber(probe: (url) async {}),
      regionDecisionCache: GravixRegionDecisionCache(),
      regionWait: const Duration(milliseconds: 100),
      connectRoom: (room, url, token) async {
        dialled.add(url);
        bounds.add(room.engine.gravixTakeJoinDialTimeout());
        final cause = fail[regionOfUrl(url)];
        if (cause == null) return;
        if (cause == 'signal-timeout-at-platform-slow-bound') spent += const Duration(seconds: 45);
        final errs = errorsFor(cause);
        if (cause == 'cancelled') {
          // the app leaves while this dial is out
          await svc.disconnect();
        }
        throw errs[errorVariant < errs.length ? errorVariant : 0];
      },
    );
    final url = v['url'] as String?;
    final ok = await svc.connect(url: url, token: 'opaque');
    final error = svc.lastConnectError;
    await svc.dispose();
    gravixLadderElapsedOverride = null;
    return (dialled: dialled, ok: ok, error: error, bounds: bounds);
  }

  void check(Map<String, dynamic> v, ({List<String> dialled, bool ok, Object? error, List<Duration?> bounds}) r) {
    final dial = (v['dial'] as List<dynamic>).cast<String>();
    expect([for (final u in r.dialled) regionOfUrl(u)], dial, reason: '${v['id']}\n${log()}');
    final result = v['result'] as String;
    switch (result) {
      case 'error:not-allowed':
        expect(r.ok, isFalse);
        expect(r.error, isA<ConnectException>().having((e) => e.reason, 'reason', ConnectionErrorReason.NotAllowed));
      case 'error:cancelled':
        expect(r.ok, isFalse);
        expect(r.error, isA<StateError>());
      case 'error:last-cause':
        expect(r.ok, isFalse);
        // V8: the third region's 503 is the error the app sees
        expect(r.error, isA<ConnectException>().having((e) => e.statusCode, 'statusCode', 503));
      case 'error:http-400':
        expect(r.ok, isFalse);
        expect(r.error, isA<ConnectException>().having((e) => e.statusCode, 'statusCode', 400));
      case 'error:room-not-found':
        expect(r.ok, isFalse);
        expect(
          r.error,
          isA<ConnectException>()
              .having((e) => e.statusCode, 'statusCode', 404)
              .having((e) => e.reason, 'reason', ConnectionErrorReason.NotAllowed),
        );
      default:
        expect(r.ok, isTrue, reason: '${v['id']} ${r.error}\n${log()}');
        expect(regionOfUrl(r.dialled.last), result);
    }
    // round 3 (R3/R4): which regions the connect left remembered as bad for 60 s
    final marked = (v['marked'] as List<dynamic>?)?.cast<String>();
    if (marked != null) {
      expect(
        [
          for (final e in kGravixRegionSnapshot)
            if (gravixRegionRecentlyRefused(e.url, region: e.region, now: now)) e.region,
        ]..sort(),
        [...marked]..sort(),
        reason: '${v['id']} marked\n${log()}',
      );
    }
    // round 3 (R5): the dial bound of each rung ("platform-slow" = the app's own bounds)
    final want = (v['bounds'] as List<dynamic>?)?.cast<String>();
    if (want != null) {
      expect(
        [for (final b in r.bounds) b == null ? 'platform-slow' : '${b.inSeconds}s'],
        want,
        reason: '${v['id']} bounds\n${log()}',
      );
    }
  }

  group('shared vectors (VECTORS.json)', () {
    for (final c in cases) {
      final v = c as Map<String, dynamic>;
      // V13-V15 are in-call leaves (test/connect/round3_test.dart drives them through the engine)
      if (v.containsKey('leave')) continue;
      final variants = (v['fail'] as Map<String, dynamic>).values.any((x) => x == 'http-500-or-ws-closed-no-status')
          ? 2
          : 1;
      for (var i = 0; i < variants; i++) {
        final label = variants == 1 ? '' : (i == 0 ? ' [http 500]' : ' [ws closed, no status]');
        test('${v['id']}$label', () async {
          check(v, await run(v, errorVariant: i));
        });
      }
    }

    // round 5 (REVIEW3 item 6, SPEC R4a-2): the app-url dial-once is for the SDK's OWN pick
    // failing. When the failing region IS the token's own region (the app's url names it), the
    // app url must not be dialled again, whatever the 4xx.
    for (final cause in const ['401', '403', 'http-404-room-not-found']) {
      test('R4a-2 negative ($cause): the token\'s own region refusing does not dial the app url again', () async {
        final r = await run({
          'id': 'R4a-2-negative-$cause',
          'tz': 'Asia/Dhaka',
          'url': snap('blr1').url,
          'directory': 'server-ranked:blr1,dac1',
          'fail': {'blr1': cause},
        });
        final regions = [for (final u in r.dialled) regionOfUrl(u)];
        expect(regions.where((x) => x == 'blr1').length, lessThanOrEqualTo(1), reason: '$regions\n${log()}');
        expect(r.ok, isFalse, reason: '$regions\n${log()}');
      });
    }
  });

  group('raw Room.connect(url, token): the same picks and ladder', () {
    Future<List<String>> raw(String id) async {
      final v = cases.cast<Map<String, dynamic>>().firstWhere((c) => c['id'] == id);
      final tz = v['tz'] as String;
      gravixTimeZoneOverride = () => (name: tz, offset: offsets[tz]!);
      final engine = _DialEngine((v['fail'] as Map<String, dynamic>).cast<String, String>());
      final room = Room(engine: engine);
      // an audio join, as the service's vectors (an unknown medium counts as video here)
      room.gravixJoinMedia = GravixRoomMedia.audio;
      try {
        await room.connect(v['url'] as String, 'opaque');
      } catch (_) {
        // the dials are what this checks
      }
      await room.dispose();
      return [for (final u in engine.dialled) regionOfUrl(u)];
    }

    test('V2: a cold Dhaka start with a blr1 url dials dac1', () async {
      expect(await raw('V2-cold-bd-blr1-hint'), ['dac1'], reason: log());
    });
    test('V5: the drained url (dac1) is followed by the next region by time zone', () async {
      expect(await raw('V5-drained-hint-url-is-the-drained-one'), ['dac1', 'blr1'], reason: log());
      expect(log(), contains('failover from=dac1 cause=http-500 -> blr1'));
    });
    test('V11: a cold Riyadh start with a dac1 url dials doh1 (audio)', () async {
      expect(await raw('V11-saudi-cold'), ['doh1'], reason: log());
    });
    test('V10: an app\'s own server is dialled as given', () async {
      expect(await raw('V10-non-fleet-as-given'), ['wss://rtc.example.com']);
    });
  });

  group('URL-free entry points', () {
    setUp(() => gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6)));

    test('a token response with no url parses (url empty); with no token it is still malformed', () {
      final c = GravixJoinCredentials.fromResponse({'token': 'opaque'});
      expect(c.url, isEmpty);
      expect(
        () => GravixJoinCredentials.fromResponse({'url': 'wss://dac1.gravixcloud.com'}),
        throwsA(isA<GravixTokenException>()),
      );
    });

    test('connectWithTokenProvider with a token server that sends only the token', () async {
      final dialled = <String>[];
      final svc = GravixRoomService(
        regionProber: GravixRegionProber(probe: (url) async {}),
        regionDecisionCache: GravixRegionDecisionCache(),
        regionWait: const Duration(milliseconds: 100),
        connectRoom: (room, url, token) async => dialled.add(url),
      );
      final ok = await svc.connectWithTokenProvider(
        tokenProvider: GravixTokenProvider.callback((r) async => {'token': 'opaque'}),
        request: const GravixTokenRequest(room: 'r', identity: 'u'),
      );
      await svc.dispose();
      expect(ok, isTrue, reason: log());
      expect(dialled.map(regionOfUrl), ['dac1']);
    });

    test('Room.connect(\'\', token): the core Room picks the region too', () async {
      final engine = _DialEngine(const {});
      final room = Room(engine: engine);
      room.gravixJoinMedia = GravixRoomMedia.audio;
      await room.connect('', 'opaque');
      await room.dispose();
      expect(engine.dialled.map(regionOfUrl), ['dac1'], reason: log());
    });
  });

  group('the log', () {
    test('one failover line per rung: from, cause, to', () async {
      final v = cases.cast<Map<String, dynamic>>().firstWhere((c) => c['id'] == 'V8-max-three-rungs');
      await run(v);
      final f = lines.where((l) => l.contains('failover ')).toList();
      expect(f, [
        contains('failover from=dac1 cause=ws-closed -> blr1'),
        contains('failover from=blr1 cause=signal-timeout -> sgp1'),
        // round 2 (core parity): the last rung says why nothing follows
        contains('failover from=sgp1 cause=http-503 -> none(max=3)'),
      ], reason: log());
    });
  });

  group('rollback: GravixAutoRegion.enabled = false is 0.14.0', () {
    // These show the gap the vectors close: each would fail with the flag off.
    Future<List<String>> dialledOff(String id, {int variant = 0}) async {
      GravixAutoRegion.enabled = false;
      final v = cases.cast<Map<String, dynamic>>().firstWhere((c) => c['id'] == id);
      return [for (final u in (await run(v, errorVariant: variant)).dialled) regionOfUrl(u)];
    }

    test('V2: a cold start dials the app\'s blr1', () async {
      expect(await dialledOff('V2-cold-bd-blr1-hint'), ['blr1']);
    });
    test('V5: the drained hint is the only rung', () async {
      expect(await dialledOff('V5-drained-hint-url-is-the-drained-one'), ['dac1']);
    });
    test('V4: a 500 counts as a refused token', () async {
      GravixAutoRegion.enabled = false;
      expect(gravixReasonForHttpStatus(500), ConnectionErrorReason.NotAllowed);
      expect(
        gravixIsRegionRetryable(ConnectException('', reason: ConnectionErrorReason.NotAllowed, statusCode: 500)),
        isFalse,
      );
    });
    test('V9: a region that refused 20 s ago is dialled first again', () async {
      expect(await dialledOff('V9-recently-failed-not-first'), ['dac1']);
    });
    test('V11: a Riyadh cold start dials the app\'s dac1', () async {
      expect(await dialledOff('V11-saudi-cold'), ['dac1']);
    });

    // round 3 (SPEC section 8 R12): the new rules are off with the same flag: no rung bound (the
    // hedged dial as v0.14.0), no 60 s memory, a 4xx refuses as it did
    // round 4: and under the one-call rollback (GravixAutoRegion.rollbackTo0140)
    for (final (how, off) in [
      ('enabled=false', () => GravixAutoRegion.enabled = false),
      ('rollbackTo0140', GravixAutoRegion.rollbackTo0140),
    ]) {
      for (final id in const [
        'V16-http-400-one-more-rung-no-mark',
        'V17-404-room-stops',
        'V18-no-status-marks-only-if-later-joins',
        'V19-slow-first-rung',
      ]) {
        test(
          '$id ($how): no bound, nothing remembered${id.startsWith('V16') ? ', the 400 ends the join' : ''}',
          () async {
            off();
            final v = cases.cast<Map<String, dynamic>>().firstWhere((c) => c['id'] == id);
            final r = await run(v);
            expect(r.bounds.every((b) => b == null), isTrue, reason: '${r.bounds}');
            for (final e in kGravixRegionSnapshot) {
              expect(
                gravixRegionRecentlyRefused(e.url, region: e.region, now: now),
                isFalse,
                reason: e.region,
              );
            }
            if (id.startsWith('V16')) expect([for (final u in r.dialled) regionOfUrl(u)], ['dac1']);
          },
        );
      }
    }
  });
}

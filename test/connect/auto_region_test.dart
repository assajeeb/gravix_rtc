// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 auto region, the pieces under the vectors (auto_region_vectors_test.dart):
//  - the drained node, end to end through the real SignalClient on a loopback server: its
//    WebSocket is not upgraded and /rtc/validate answers 500 (selector
//    ErrNoAvailableNodes, pkg/service/rtcservice.go ~513-525). Up to 0.14.0 that came out
//    as ConnectionErrorReason.NotAllowed (a refused token) and no failover ran;
//  - the time-zone table (one table for every SDK), by IANA name and by UTC offset;
//  - the ladder planner: order, de-duplication, media, refused regions, the hint, the cap;
//  - the refused-region memory's 60 s.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_join_wait.dart' show gravixNearestJoinRegion;
import 'package:gravix_rtc/src/connect/gravix_region_prober.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
import 'package:gravix_rtc/src/rtc_core/src/constants.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart';

GravixRegionUrl snap(String region) => kGravixRegionSnapshot.firstWhere((e) => e.region == region);
String regionOf(String url) => kGravixRegionSnapshot.firstWhere((e) => e.url == url, orElse: () => snap('dac1')).region;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GravixAutoRegion.restoreDefaults();
    gravixClearRegionMeasurement();
    gravixForgetRefusedRegions();
  });
  tearDown(() {
    GravixAutoRegion.restoreDefaults();
    gravixTimeZoneOverride = () => null;
    gravixAutoRegionClock = null;
    gravixClearRegionMeasurement();
  });

  group('a drained node through the real signal client (loopback)', () {
    late HttpServer server;
    final seen = <String>[];

    setUp(() async {
      HttpOverrides.global = null;
      seen.clear();
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        seen.add(req.uri.path);
        // no WebSocket upgrade for a new room, and validate says why: the drained node
        req.response.statusCode = req.uri.path.endsWith('/validate') ? 500 : 500;
        req.response.write('no available nodes');
        await req.response.close();
      });
    });
    tearDown(() async => server.close(force: true));

    Future<Object> dial() async {
      final sc = SignalClient(GravixRtcWebSocket.connect);
      addTearDown(sc.dispose);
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
        return e;
      }
      fail('the drained node joined');
    }

    test('500 from /rtc/validate is the server\'s trouble, not a refused token: the ladder moves on', () async {
      final e = await dial();
      expect(seen.any((p) => p.endsWith('/validate')), isTrue, reason: '$seen');
      expect(e, isA<ConnectException>().having((x) => x.statusCode, 'statusCode', 500));
      expect((e as ConnectException).reason, ConnectionErrorReason.InternalError);
      expect(gravixIsAuthRefusal(e), isFalse);
      expect(gravixIsRegionRetryable(e), isTrue);
    });

    test('rollback (GravixAutoRegion.enabled = false): 0.14.0 called it NotAllowed and stopped', () async {
      GravixAutoRegion.enabled = false;
      final e = await dial();
      expect((e as ConnectException).reason, ConnectionErrorReason.NotAllowed);
      expect(gravixIsRegionRetryable(e), isFalse);
    });
  });

  group('refusals', () {
    // round 2: the JS core's statuses (SignalClient.handleConnectionError); round 1 took every
    // 4xx, so a 429 from a busy node ended the join (test/connect/auto_region_parity_test.dart)
    test('401 / 403 (and a 404 "requested room does not exist") refuse the token; nothing else does', () {
      for (final s in [401, 403]) {
        expect(gravixReasonForHttpStatus(s), ConnectionErrorReason.NotAllowed, reason: '$s');
        expect(gravixIsAuthRefusal(ConnectException('', reason: gravixReasonForHttpStatus(s), statusCode: s)), isTrue);
      }
      expect(gravixReasonForHttpStatus(404, 'requested room does not exist'), ConnectionErrorReason.NotAllowed);
      for (final s in [400, 404, 429, 500, 502, 503, 504]) {
        expect(gravixReasonForHttpStatus(s), ConnectionErrorReason.InternalError, reason: '$s');
      }
      expect(gravixIsAuthRefusal(WebSocketException('closed')), isFalse);
      expect(gravixIsAuthRefusal(ConnectException('t', reason: ConnectionErrorReason.Timeout)), isFalse);
    });
  });

  group('the time-zone table', () {
    List<String> order(String? name, Duration offset) => gravixTimeZoneRegionOrder((name: name, offset: offset));

    test('by IANA name: the spec heads', () {
      expect(order('Asia/Dhaka', Duration.zero).first, 'dac1');
      expect(order('Asia/Kolkata', Duration.zero).first, 'blr1');
      expect(order('Asia/Calcutta', Duration.zero).first, 'blr1');
      expect(order('Asia/Karachi', Duration.zero).take(2), ['doh1', 'blr1']);
      for (final z in ['Asia/Riyadh', 'Asia/Dubai', 'Asia/Qatar']) {
        expect(order(z, Duration.zero).first, 'doh1', reason: z);
      }
      for (final z in ['Europe/London', 'Europe/Berlin', 'Africa/Lagos', 'Africa/Cairo']) {
        expect(order(z, Duration.zero).first, 'fra1', reason: z);
      }
      for (final z in ['America/New_York', 'America/Sao_Paulo', 'America/Los_Angeles']) {
        expect(order(z, Duration.zero).first, 'nyc1', reason: z);
      }
      for (final z in ['Asia/Singapore', 'Asia/Jakarta', 'Asia/Bangkok', 'Asia/Manila']) {
        expect(order(z, Duration.zero).first, 'sgp1', reason: z);
      }
    });

    test('the shared table\'s other rows (JS core-RESULTS.md 2026-12-09)', () {
      expect(order('Asia/Riyadh', Duration.zero), ['doh1', 'fra1', 'blr1', 'dac1', 'sgp1', 'nyc1']);
      expect(order('Europe/Paris', Duration.zero), ['fra1', 'nyc1', 'doh1', 'blr1', 'dac1', 'sgp1']);
      expect(order('Africa/Nairobi', Duration.zero), ['fra1', 'doh1', 'nyc1', 'blr1', 'dac1', 'sgp1']);
      expect(order('America/Chicago', Duration.zero), ['nyc1', 'fra1', 'doh1', 'blr1', 'dac1', 'sgp1']);
      expect(order('Asia/Colombo', Duration.zero).first, 'blr1');
      expect(order('Asia/Thimphu', Duration.zero).first, 'dac1');
      for (final z in [
        'UTC',
        'Etc/UTC',
        'GMT',
        'Etc/GMT',
        'Etc/Universal',
        'Etc/UCT',
        'UCT',
        'Universal',
        'Etc/Zulu',
        'Zulu',
      ]) {
        expect(order(z, const Duration(hours: 6)), ['dac1', 'blr1', 'sgp1', 'fra1', 'nyc1', 'doh1'], reason: z);
      }
      expect(order('Etc/GMT-6', const Duration(hours: 6)).first, 'dac1', reason: 'Etc/GMT+-N: the offset');
      expect(order(null, const Duration(minutes: -60)).first, 'fra1');
      expect(order(null, const Duration(minutes: -61)).first, 'nyc1');
      expect(order(null, const Duration(hours: 6, minutes: 30)).first, 'dac1');
    });

    test('every place ranks every built-in region once', () {
      final all = kGravixRegionSnapshot.map((e) => e.region).toSet();
      for (final e in kGravixTimeZoneRegionOrder.entries) {
        expect(e.value.toSet(), all, reason: e.key);
        expect(e.value.length, all.length, reason: e.key);
      }
    });

    test('by UTC offset when the name is not known (Dart gives only an abbreviation)', () {
      expect(order(null, const Duration(hours: 6)).first, 'dac1');
      expect(order(null, const Duration(hours: 5, minutes: 30)).first, 'blr1');
      expect(order(null, const Duration(hours: 5, minutes: 45)).first, 'blr1');
      expect(order(null, const Duration(hours: 5)).first, 'blr1', reason: 'the shared table: +05:00 is the blr1 row');
      expect(order(null, const Duration(hours: 3)).first, 'doh1');
      expect(order(null, const Duration(hours: 4)).first, 'doh1');
      expect(order(null, const Duration(hours: 8)).first, 'sgp1');
      expect(order(null, const Duration(hours: 7)).first, 'sgp1');
      expect(order(null, const Duration(hours: 9)).first, 'sgp1');
      expect(order(null, Duration.zero).first, 'fra1');
      expect(order(null, const Duration(hours: 1)).first, 'fra1');
      expect(order(null, const Duration(hours: -5)).first, 'nyc1');
      expect(order(null, const Duration(hours: -8)).first, 'nyc1');
    });

    test('a name the table does not list falls back to the offset', () {
      expect(order('Asia/Tokyo', const Duration(hours: 9)).first, 'sgp1');
      expect(order('Asia/Thimphu', const Duration(hours: 6)).first, 'dac1');
    });

    test('off (timeZonePick / enabled) or unknown: no order', () {
      expect(gravixTimeZoneRegionOrder(), isEmpty, reason: 'test default: unknown');
      GravixAutoRegion.timeZonePick = false;
      expect(order('Asia/Dhaka', Duration.zero), isEmpty);
      GravixAutoRegion.restoreDefaults();
      GravixAutoRegion.enabled = false;
      expect(order('Asia/Dhaka', Duration.zero), isEmpty);
    });

    test(
      'the pick skips a region that does not take the media: Riyadh video -> fra1 (the next in the shared table)',
      () {
        gravixTimeZoneOverride = () => (name: 'Asia/Riyadh', offset: const Duration(hours: 3));
        expect(gravixTimeZoneJoinRegion(const [], media: GravixRoomMedia.audio)?.region, 'doh1');
        expect(gravixTimeZoneJoinRegion(const [], media: GravixRoomMedia.video)?.region, 'fra1');
        expect(gravixTimeZoneJoinRegion(const [])?.region, 'fra1', reason: 'unknown media counts as video');
      },
    );

    test('a token region list is ranked by the same table', () {
      gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6));
      const own = [
        GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1.example.test'),
        GravixRegionUrl(region: 'dac1', url: 'wss://dac1.example.test'),
      ];
      expect(gravixTimeZoneJoinRegion(own)?.url, 'wss://dac1.example.test');
    });
  });

  group('the ladder', () {
    setUp(() => gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6)));

    test('pick, then the directory (server order), then the time zone; the hint last; 3 at most', () {
      gravixNoteRegionDirectory([snap('sgp1'), snap('fra1')], shortlist: const ['sgp1', 'fra1'], console: true);
      final l = gravixAutoRegionLadder(first: snap('dac1').url, hintUrl: 'wss://nyc1.gravixcloud.com');
      expect(l.map(regionOf), ['dac1', 'sgp1', 'fra1']);
      GravixAutoRegion.maxRungs = 10;
      final all = gravixAutoRegionLadder(
        first: snap('dac1').url,
        hintUrl: 'wss://nyc1.gravixcloud.com',
        media: GravixRoomMedia.audio,
      );
      expect(all.map(regionOf), ['dac1', 'sgp1', 'fra1', 'blr1', 'doh1', 'nyc1'], reason: 'then the time zone');
      // a hint whose region the lists do not name: after everything
      const other = 'wss://xyz9.gravixcloud.com';
      expect(gravixAutoRegionLadder(first: snap('dac1').url, hintUrl: other).last, other);
    });

    test('a region once, whatever its url (token list and directory)', () {
      final l = gravixAutoRegionLadder(
        first: snap('dac1').url,
        tokenEntries: const [GravixRegionUrl(region: 'dac1', url: 'wss://rtc-dac1.gravixcloud.com')],
      );
      expect(l.map(regionOf), ['dac1', 'blr1', 'sgp1']);
    });

    test('a video join: the audio-only region after the others', () {
      GravixAutoRegion.maxRungs = 6;
      final l = gravixAutoRegionLadder(first: snap('blr1').url, media: GravixRoomMedia.video);
      expect(l.map(regionOf).last, 'doh1');
    });

    test('a region that refused within 60 s goes last, then comes back', () {
      var now = DateTime(2026, 12, 9, 12);
      gravixAutoRegionClock = () => now;
      gravixNoteRegionRefused(snap('dac1').url, region: 'dac1', cause: 'http-500');
      GravixAutoRegion.maxRungs = 6;
      expect(gravixAutoRegionLadder(first: snap('dac1').url).map(regionOf).first, 'blr1');
      expect(gravixAutoRegionLadder(first: snap('dac1').url).map(regionOf).last, 'dac1', reason: 'never dropped');
      now = now.add(const Duration(seconds: 59));
      expect(gravixRegionRecentlyRefused(snap('dac1').url, region: 'dac1'), isTrue);
      now = now.add(const Duration(seconds: 1));
      expect(gravixRegionRecentlyRefused(snap('dac1').url, region: 'dac1'), isFalse);
      expect(gravixAutoRegionLadder(first: snap('dac1').url).first, snap('dac1').url);
    });

    test('off: the pick source\'s own ladder, as 0.14.0', () {
      GravixAutoRegion.autoFailover = false;
      expect(gravixAutoRegionLadder(first: 'a', sourceLadder: const ['b']), ['a', 'b']);
    });

    test('which urls are hints: production fleet and legacy region hosts, nothing else', () {
      expect(gravixIsAutoRegionHint('wss://blr1.gravixcloud.com'), isTrue);
      expect(gravixIsAutoRegionHint('wss://xyz9.gravixcloud.com'), isTrue, reason: 'a region-style host');
      expect(gravixIsAutoRegionHint('wss://rtc-blr1.gravixcloud.com'), isFalse, reason: 'retired: still refused typed');
      expect(gravixIsAutoRegionHint('wss://scratch-sgp1.gravixcloud.com'), isTrue);
      expect(gravixIsAutoRegionHint('wss://dac1.gravixcloud.com/'), isTrue);
      expect(gravixIsAutoRegionHint('wss://rtc.example.com'), isFalse);
      expect(gravixIsAutoRegionHint('wss://lab-1.gravixcloud.run'), isFalse, reason: 'a test fleet');
      expect(gravixIsAutoRegionHint('ws://localhost:7880'), isFalse);
      expect(gravixIsAutoRegionHint('wss://console.gravixcloud.com'), isFalse);
    });

    test('the URL-free start: token list by time zone, else the directory head, else the time zone', () {
      expect(regionOf(gravixAutoRegionStartUrl(const [])), 'dac1');
      gravixTimeZoneOverride = () => (name: 'Europe/Paris', offset: const Duration(hours: 1));
      expect(regionOf(gravixAutoRegionStartUrl(const [])), 'fra1');
      expect(
        gravixAutoRegionStartUrl(const [GravixRegionUrl(region: kGravixUnknownRegion, url: 'wss://own.example')]),
        'wss://own.example',
        reason: 'bare urls of the app\'s own: the first',
      );
      gravixTimeZoneOverride = () => null;
      gravixNoteRegionDirectory([snap('sgp1'), snap('dac1')], shortlist: const ['sgp1', 'dac1'], console: true);
      expect(regionOf(gravixAutoRegionStartUrl(const [])), 'sgp1');
    });
  });

  group('the saved directory: same place, 48 h', () {
    void saved(Duration age, String zone) => gravixNoteRegionDirectory(
      [snap('sgp1'), snap('dac1')],
      shortlist: const ['sgp1', 'dac1'],
      at: DateTime.now().subtract(age),
      console: true,
      timeZone: zone,
    );
    String? nearest() => gravixNearestJoinRegion(snap('blr1').url, const [], homeRegion: null)?.entry.region;

    setUp(() => gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6)));

    test('10 h old, saved in this zone: the server\'s ranking still decides', () {
      saved(const Duration(hours: 10), 'Asia/Dhaka');
      expect(nearest(), 'sgp1');
    });
    test('10 h old, saved in another zone (travel): not used', () {
      saved(const Duration(hours: 10), 'Europe/Paris');
      expect(nearest(), isNull);
    });
    test('49 h old in this zone: not used', () {
      saved(const Duration(hours: 49), 'Asia/Dhaka');
      expect(nearest(), isNull);
    });
    test('rollback: the 1 h rule of 0.14.0', () {
      GravixAutoRegion.enabled = false;
      saved(const Duration(hours: 10), 'Asia/Dhaka');
      expect(nearest(), isNull);
    });
  });
}

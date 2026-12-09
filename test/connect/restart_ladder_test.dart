// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 round 2 (core region/fleetRestart.ts): a FULL reconnect of a fleet session whose
// join fails walks the region ladder -- same cap (3 regions), budget (15 s) and 60 s memory as
// the join, the 503 retry hint first.
//
// Before (flutter-round2-red-run.txt): a draining node answers every NEW session with 503,
// yet it answers. The restart retried the same url once, then asked the failed node for its
// `/settings/regions`, then needed "evidence" (the node unreachable, another reachable) to
// leave it -- a draining node is reachable, so the session stayed on it, reconnecting, until
// the policy gave up, while other regions served.

import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart' show WebSocketException;
import 'package:http/http.dart' as http;

import '../support/fake_rtc.dart';

/// The host the SDK's own list dials for [region] (sgp1 is `scratch-sgp1` there).
String hostOf(String region) => Uri.parse(kGravixRegionSnapshot.firstWhere((e) => e.region == region).url).host;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Room? room;
  final lines = <String>[];

  setUp(() {
    installRecoveryChannelMocks();
    GravixAutoRegion.restoreDefaults();
    gravixForgetRefusedRegions();
    gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6));
    lines.clear();
    GravixRegionLog.sink = lines.add;
  });
  tearDown(() async {
    await room?.dispose();
    room = null;
    GravixAutoRegion.restoreDefaults();
    gravixTimeZoneOverride = () => null;
    GravixRegionLog.sink = null;
  });

  String log() => lines.join('\n');

  /// A session on dac1; fresh joins to the hosts [failing] names are refused with what
  /// [answer] says (the /rtc/validate answer the signal client reads after the refused socket).
  Future<(Room, FakeSignalServer)> make({required Set<String> failing, http.Response Function(Uri uri)? answer}) async {
    final server = FakeSignalServer()..joinResponse = ((_) => fakeJoinResponse());
    var armed = false;
    server.onDial = (uri) async {
      final resume = uri.queryParameters['reconnect'] == '1';
      if (armed && !resume && failing.contains(uri.host)) throw WebSocketException('upgrade refused');
    };
    final pcs = FakePcFactory();
    autoConnectPcs(pcs);
    final opts = RoomOptions(reconnectPolicy: FastPolicy());
    final sc = SignalClient(server.connect)
      ..gravixValidateGet = (uri) async =>
          answer?.call(uri) ??
          http.Response(
            '{"reason":"no_serving_node","region":"dac1","draining":true}',
            503,
            headers: {'x-gravix-refusal': 'no_serving_node'},
          );
    final r = room = Room(
      engine: Engine(
        connectOptions: ConnectOptions(timeouts: fastTimeouts()),
        roomOptions: opts,
        signalClient: sc,
        peerConnectionCreate: pcs.create,
      ),
      roomOptions: opts,
    );
    r.gravixJoinMedia = GravixRoomMedia.audio;
    await r.connect('wss://x.example', 'tok', connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0));
    // (the session as a fleet join leaves it: on dac1)
    r.engine.url = 'wss://dac1.gravixcloud.com';
    armed = true;
    return (r, server);
  }

  /// The server asks for a full reconnect without naming regions (not a drain move).
  void fullReconnect(FakeSignalServer s) =>
      s.last.deliver(lk_rtc.SignalResponse(leave: lk_rtc.LeaveRequest(action: lk_rtc.LeaveRequest_Action.RECONNECT)));

  List<String> freshDialsFrom(FakeSignalServer s, int before) => [
    for (final u in s.dials.skip(before))
      if (u.queryParameters['reconnect'] != '1') u.host,
  ];

  test('a restart refused with 503 at dac1 moves to the next region (no same-url retry, no probe)', () async {
    final (r, server) = await make(failing: {hostOf('dac1')});
    final before = server.dials.length;
    fullReconnect(server);
    expect(await eventually(() => freshDialsFrom(server, before).contains(hostOf('blr1'))), isTrue, reason: log());
    expect(freshDialsFrom(server, before).take(2), [hostOf('dac1'), hostOf('blr1')], reason: log());
    expect(gravixRegionRecentlyRefused('wss://dac1.gravixcloud.com', region: 'dac1'), isTrue);
    expect(log(), contains('restartFailover from=dac1'));
    expect(await eventually(() => r.engine.url == 'wss://blr1.gravixcloud.com'), isTrue);
  });

  test('the 503 retry hint goes first', () async {
    final (_, server) = await make(
      failing: {hostOf('dac1')},
      answer: (uri) => http.Response(
        '{"reason":"no_serving_node","region":"dac1","retry_region":"sgp1","retry_url":"wss://sgp1.gravixcloud.com"}',
        503,
      ),
    );
    final before = server.dials.length;
    fullReconnect(server);
    expect(await eventually(() => freshDialsFrom(server, before).length >= 2), isTrue, reason: log());
    // (the server's own spelling of the region's url)
    expect(freshDialsFrom(server, before).take(2), [hostOf('dac1'), 'sgp1.gravixcloud.com'], reason: log());
  });

  test('a refused token (401) never walks', () async {
    final (_, server) = await make(failing: {hostOf('dac1')}, answer: (uri) => http.Response('invalid token', 401));
    final before = server.dials.length;
    fullReconnect(server);
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(freshDialsFrom(server, before).where((h) => h != hostOf('dac1')), isEmpty, reason: log());
  });

  test('at most 3 regions per restart attempt; then the policy\'s next attempt starts at home', () async {
    final (r, server) = await make(failing: {hostOf('dac1'), hostOf('blr1'), hostOf('sgp1'), hostOf('fra1')});
    final before = server.dials.length;
    fullReconnect(server);
    expect(await eventually(() => freshDialsFrom(server, before).length >= 4), isTrue, reason: log());
    final d = freshDialsFrom(server, before);
    expect(d.take(4), [hostOf('dac1'), hostOf('blr1'), hostOf('sgp1'), hostOf('dac1')], reason: log());
    expect(log(), contains('none(max=3)'));
  });

  test('rollback (restartLadder = false): the 0.14.0 restart (the same url again first)', () async {
    GravixAutoRegion.restartLadder = false;
    final (_, server) = await make(failing: {hostOf('dac1')});
    final before = server.dials.length;
    fullReconnect(server);
    expect(await eventually(() => freshDialsFrom(server, before).length >= 2), isTrue, reason: log());
    expect(freshDialsFrom(server, before).take(2), [hostOf('dac1'), hostOf('dac1')], reason: log());
  });
}

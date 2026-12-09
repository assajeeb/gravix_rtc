// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 (SPEC 2026-12-09 section 5, server-RESULTS.md task 2): a draining node sends
// LeaveRequest{RECONNECT, regions}. Up to 0.14.0 the full reconnect dialled the session's url
// again -- the draining node. Now it dials the first usable region the leave names.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart' show GravixRoomMedia;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_models.pb.dart' as lk_models;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;

import '../support/fake_rtc.dart';

lk_rtc.RegionSettings regions(List<String> slugs) => lk_rtc.RegionSettings(
  regions: [for (final r in slugs) lk_rtc.RegionInfo(region: r, url: 'wss://$r.gravixcloud.com')],
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Room? room;

  setUp(installRecoveryChannelMocks);
  tearDown(() async {
    await room?.dispose();
    room = null;
    GravixAutoRegion.restoreDefaults();
  });

  Future<(Room, FakeSignalServer)> make() async {
    final server = FakeSignalServer()..joinResponse = ((_) => fakeJoinResponse());
    final pcs = FakePcFactory();
    autoConnectPcs(pcs);
    final opts = RoomOptions(reconnectPolicy: FastPolicy());
    final r = room = Room(
      engine: Engine(
        connectOptions: ConnectOptions(timeouts: fastTimeouts()),
        roomOptions: opts,
        signalClient: SignalClient(server.connect),
        peerConnectionCreate: pcs.create,
      ),
      roomOptions: opts,
    );
    await r.connect('wss://x.example', 'tok', connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0));
    // (the session as a fleet join leaves it: on dac1)
    r.engine.url = 'wss://dac1.gravixcloud.com';
    return (r, server);
  }

  // round 3 (SPEC section 8 R1, REVIEW H3): the server's drain leave is RECONNECT + MIGRATION +
  // regions (participant_regionmove.go). Round 2 built it without a reason and moved on ANY
  // RECONNECT naming regions; a RECONNECT without MIGRATION is in round3_test.dart (V13).
  void leave(FakeSignalServer s, List<String> slugs) => s.last.deliver(
    lk_rtc.SignalResponse(
      leave: lk_rtc.LeaveRequest(
        action: lk_rtc.LeaveRequest_Action.RECONNECT,
        reason: lk_models.DisconnectReason.MIGRATION,
        regions: regions(slugs),
      ),
    ),
  );

  test('Leave{RECONNECT, MIGRATION, regions}: the full reconnect dials the first other region', () async {
    final (r, server) = await make();
    final before = server.dials.length;
    leave(server, ['dac1', 'blr1', 'sgp1']);
    expect(await eventually(() => server.dials.length > before), isTrue);
    expect(server.dials[before].host, 'blr1.gravixcloud.com');
    expect(gravixRegionRecentlyRefused('wss://dac1.gravixcloud.com', region: 'dac1'), isTrue);
  });

  test('the choice: not this region, not a refused one, not a non-fleet url', () async {
    final (r, _) = await make();
    gravixNoteRegionRefused('wss://blr1.gravixcloud.com', region: 'blr1', cause: 'test');
    final mixed = lk_rtc.RegionSettings(
      regions: [
        lk_rtc.RegionInfo(region: 'own', url: 'wss://rtc.example.com'),
        ...regions(['dac1', 'blr1', 'sgp1']).regions,
      ],
    );
    expect(r.engine.gravixDrainMoveTarget(mixed), 'wss://sgp1.gravixcloud.com');
    expect(r.engine.gravixDrainMoveTarget(regions(['dac1'])), isNull);
  });

  test('an own-server session never moves; rollback: never moves', () async {
    final (r, _) = await make();
    r.engine.url = 'wss://rtc.example.com';
    expect(r.engine.gravixDrainMoveTarget(regions(['blr1'])), isNull);
    r.engine.url = 'wss://dac1.gravixcloud.com';
    GravixAutoRegion.enabled = false;
    expect(r.engine.gravixDrainMoveTarget(regions(['blr1'])), isNull);
  });

  test('Leave{RECONNECT} without regions: the session url again (as before)', () async {
    final (r, server) = await make();
    final before = server.dials.length;
    server.last.deliver(
      lk_rtc.SignalResponse(leave: lk_rtc.LeaveRequest(action: lk_rtc.LeaveRequest_Action.RECONNECT)),
    );
    expect(await eventually(() => server.dials.length > before), isTrue);
    expect(server.dials[before].host, 'dac1.gravixcloud.com');
  });

  // round 2 (core Room.gravixPickLeaveRegion; server contract: RECONNECT + MIGRATION + regions)
  test('the sending region is marked bad (by region) even when no named region is usable', () async {
    final (_, server) = await make();
    leave(server, ['dac1']);
    expect(await eventually(() => gravixRegionRecentlyRefused('wss://dac1.gravixcloud.com/', region: 'dac1')), isTrue);
    // (by region: the same region under another spelling of its url)
    expect(gravixRegionRecentlyRefused('wss://other-host.example', region: 'dac1'), isTrue);
  });

  test('the media rule comes from the SDK\'s own entry: a video session skips audio-only doh1', () async {
    final (r, _) = await make();
    r.engine.gravixSessionMedia = GravixRoomMedia.video;
    // the leave names doh1 by its public host; the snapshot knows it (scratch-doh1) as audio-only
    final s = lk_rtc.RegionSettings(
      regions: [
        lk_rtc.RegionInfo(region: 'doh1', url: 'wss://doh1.gravixcloud.com'),
        lk_rtc.RegionInfo(region: 'fra1', url: 'wss://fra1.gravixcloud.com'),
      ],
    );
    expect(r.engine.gravixDrainMoveTarget(s), 'wss://fra1.gravixcloud.com');
    r.engine.gravixSessionMedia = GravixRoomMedia.audio;
    expect(r.engine.gravixDrainMoveTarget(s), 'wss://doh1.gravixcloud.com');
  });

  test('a MIGRATION leave (reason 8) with regions moves; rollback drainMove = false keeps the url', () async {
    final (r1, server) = await make();
    var before = server.dials.length;
    server.last.deliver(
      lk_rtc.SignalResponse(
        leave: lk_rtc.LeaveRequest(
          action: lk_rtc.LeaveRequest_Action.RECONNECT,
          reason: lk_models.DisconnectReason.MIGRATION,
          regions: regions(['blr1']),
        ),
      ),
    );
    expect(await eventually(() => server.dials.length > before), isTrue);
    expect(server.dials[before].host, 'blr1.gravixcloud.com');

    await r1.dispose();
    room = null;
    GravixAutoRegion.drainMove = false;
    final (_, server2) = await make();
    before = server2.dials.length;
    leave(server2, ['dac1', 'sgp1']);
    expect(await eventually(() => server2.dials.length > before), isTrue);
    expect(server2.dials[before].host, 'dac1.gravixcloud.com');
  });
}

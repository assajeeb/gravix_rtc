// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 (SPEC 2026-12-09 section 6): a stuck remote video recovers without a rejoin. The
// watcher's decisions are tested in test/track/receive_watch_test.dart; this is the
// publication's side (what goes on the wire for a keyframe request and for a resubscribe,
// nothing for a video that is not wanted now) and the Room's wiring.
//
// Also the JS bug's Flutter twin, checked: a server StreamState ACTIVE for a track with no
// renderer does not send `disabled` here (Flutter's adaptive stream never reads the stream
// state; only its renderers' visibility does), so there is nothing to patch on that path.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/internal/events.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_models.pb.dart' as lk_models;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart' show VideoQuality;

import '../support/fake_camera.dart';
import '../support/fake_rtc.dart';

lk_models.ParticipantInfo host() => lk_models.ParticipantInfo(
  sid: 'PA_host',
  identity: 'host',
  state: lk_models.ParticipantInfo_State.ACTIVE,
  tracks: [
    lk_models.TrackInfo(sid: 'TR_host_cam', type: lk_models.TrackType.VIDEO, source: lk_models.TrackSource.CAMERA),
  ],
);

List<lk_rtc.UpdateTrackSettings> settingsOn(FakeWs ws) => [
  for (final q in ws.sent.where((q) => q.hasTrackSetting())) q.trackSetting,
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Room? room;

  setUp(() {
    installRecoveryChannelMocks();
    installCameraCaptureMocks();
  });
  tearDown(() async {
    await room?.dispose();
    room = null;
  });

  Future<(Room, FakeSignalServer)> make({bool adaptive = false, bool addTrack = true}) async {
    final server = FakeSignalServer()
      ..joinResponse = ((_) => fakeJoinResponse(others: [host()]))
      ..answerOffers = true;
    final pcs = FakeCamPcFactory();
    autoConnectPcs(pcs);
    final opts = RoomOptions(reconnectPolicy: FastPolicy(), adaptiveStream: adaptive);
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
    if (!addTrack) return (r, server);
    final t = FakeMediaTrack('TR_host_cam', kind: 'video');
    r.engine.events.emit(
      EngineTrackAddedEvent(
        track: t,
        stream: FakeMediaStream([t], id: 'PA_host|TR_host_cam'),
        receiver: FakeReceiver(),
      ),
    );
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    expect(await eventually(() => cam.subscribed), isTrue);
    return (r, server);
  }

  List<lk_rtc.UpdateSubscription> subsOn(FakeWs ws) => [
    for (final q in ws.sent.where((q) => q.hasSubscription())) q.subscription,
  ];

  // round 3 (R6, REVIEW H1): round 2 sent [true, false] back to back. The SFU debounces the disable
  // for 100 ms (subscribedtrack.go:317-335), so the re-enable cancelled it and no PLI went out.
  test('a keyframe request sends the track disabled, then its current settings >= 300 ms later', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    final ws = server.sockets.last;
    final before = settingsOn(ws).length;
    cam.gravixRequestKeyframe(const Duration(milliseconds: 300));
    expect(settingsOn(ws).skip(before).map((s) => s.disabled), [true]);
    await settle(200);
    expect(settingsOn(ws).skip(before).map((s) => s.disabled), [true], reason: 'not inside the server debounce');
    await settle(250);
    final sent = settingsOn(ws).skip(before).toList();
    expect(sent.map((s) => s.disabled), [true, false]);
    expect(sent.every((s) => s.trackSids.single == 'TR_host_cam'), isTrue);
  });

  // round 4 (REVIEW2 item 5): an app send inside the 300 ms gap (setVideoQuality, enable, an
  // adaptive-stream size change) went out at once with the track enabled; inside the SFU's 100 ms
  // debounce that cancels the disable again, so no PLI (subscribedtrack.go:317-335, read, not run).
  // Now the send is held until the re-enable, which is built from the app's settings then.
  test('an app settings change inside the keyframe gap is held: the re-enable wins and carries it', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    final ws = server.sockets.last;
    final before = settingsOn(ws).length;
    cam.gravixRequestKeyframe(const Duration(milliseconds: 300));
    await settle(50);
    await cam.setVideoQuality(VideoQuality.LOW);
    await cam.setVideoFPS(15);
    expect(settingsOn(ws).skip(before).map((s) => s.disabled), [
      true,
    ], reason: 'nothing enabled inside the gap (it would cancel the disable)');
    await settle(400);
    final sent = settingsOn(ws).skip(before).toList();
    expect(sent.map((s) => s.disabled), [true, false]);
    expect(sent.last.quality, lk_models.VideoQuality.LOW);
    expect(sent.last.fps, 15);
  });

  test('an app disable inside the keyframe gap is the re-enable\'s answer (stays disabled)', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    final ws = server.sockets.last;
    final before = settingsOn(ws).length;
    cam.gravixRequestKeyframe(const Duration(milliseconds: 300));
    await settle(50);
    await cam.disable();
    await settle(400);
    expect(settingsOn(ws).skip(before).map((s) => s.disabled), [true, true]);
  });

  test('a held app change is still sent when the keyframe step is cancelled', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    final ws = server.sockets.last;
    final before = settingsOn(ws).length;
    final cancel = cam.gravixRequestKeyframe(const Duration(milliseconds: 300));
    await settle(50);
    await cam.setVideoQuality(VideoQuality.LOW);
    cancel!();
    await settle(400);
    final sent = settingsOn(ws).skip(before).toList();
    expect(sent.map((s) => s.disabled), [true, false]);
    expect(sent.last.quality, lk_models.VideoQuality.LOW);
  });

  test('a keyframe request cancelled (the session ended) sends no re-enable', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    final ws = server.sockets.last;
    final before = settingsOn(ws).length;
    final cancel = cam.gravixRequestKeyframe(const Duration(milliseconds: 100));
    expect(cancel, isNotNull);
    cancel!();
    await settle(250);
    expect(settingsOn(ws).skip(before).map((s) => s.disabled), [true]);
  });

  test('R9: Room starts the watcher on connect; disconnect stops it and every pending step', () async {
    GravixStuckVideoRefresh.interval = const Duration(milliseconds: 50);
    GravixStuckVideoRefresh.noTrack = const Duration(milliseconds: 200);
    GravixStuckVideoRefresh.resubscribeGap = const Duration(seconds: 2);
    addTearDown(GravixStuckVideoRefresh.restoreDefaults);
    final (r, server) = await make(addTrack: false);
    expect(r.gravixReceiveWatchRunning, isTrue);
    final ws = server.sockets.last;
    // the no-track rule unsubscribes; its re-subscribe waits 2 s
    expect(await eventually(() => subsOn(ws).any((s) => !s.subscribe)), isTrue);
    expect(r.gravixReceiveWatchPending, greaterThan(0));
    await r.disconnect();
    expect(r.gravixReceiveWatchRunning, isFalse);
    expect(r.gravixReceiveWatchPending, 0);
  });

  test('nothing for a video the app disabled', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    await cam.disable();
    final ws = server.sockets.last;
    final before = settingsOn(ws).length;
    cam.gravixRequestKeyframe(const Duration(milliseconds: 300));
    expect(settingsOn(ws).length, before);
  });

  test('a resubscribe: unsubscribe, then subscribe after the gap (the track still attached)', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    final ws = server.sockets.last;
    final before = subsOn(ws).length;
    cam.gravixResubscribe(const Duration(milliseconds: 50));
    expect(subsOn(ws).skip(before).map((s) => s.subscribe), [false]);
    await settle(150);
    expect(subsOn(ws).skip(before).map((s) => s.subscribe), [false, true]);
  });

  test('a resubscribe: the app\'s own unsubscribe in the gap wins', () async {
    final (r, server) = await make();
    final cam = r.remoteParticipants['host']!.trackPublications['TR_host_cam']!;
    final ws = server.sockets.last;
    cam.gravixResubscribe(const Duration(milliseconds: 50));
    await cam.unsubscribe();
    final before = subsOn(ws).length;
    await settle(150);
    expect(subsOn(ws).skip(before).where((s) => s.subscribe), isEmpty);
  });

  test('Room wiring: a desired video whose track never comes is resubscribed (no-track)', () async {
    GravixStuckVideoRefresh.interval = const Duration(milliseconds: 50);
    GravixStuckVideoRefresh.noTrack = const Duration(milliseconds: 300);
    addTearDown(GravixStuckVideoRefresh.restoreDefaults);
    final (_, server) = await make(addTrack: false);
    final ws = server.sockets.last;
    final before = subsOn(ws).length;
    expect(
      await eventually(() => subsOn(ws).skip(before).any((s) => !s.subscribe && s.trackSids.contains('TR_host_cam'))),
      isTrue,
    );
  });

  test('server StreamState ACTIVE with no renderer: no disabled sent because of it', () async {
    final (r, server) = await make();
    final ws = server.sockets.last;
    final before = settingsOn(ws).length;
    ws.deliver(
      lk_rtc.SignalResponse(
        streamStateUpdate: lk_rtc.StreamStateUpdate(
          streamStates: [
            lk_rtc.StreamStateInfo(
              participantSid: 'PA_host',
              trackSid: 'TR_host_cam',
              state: lk_rtc.StreamState.PAUSED,
            ),
            lk_rtc.StreamStateInfo(
              participantSid: 'PA_host',
              trackSid: 'TR_host_cam',
              state: lk_rtc.StreamState.ACTIVE,
            ),
          ],
        ),
      ),
    );
    await settle(100);
    expect(settingsOn(ws).skip(before).where((s) => s.disabled), isEmpty);
  });
}

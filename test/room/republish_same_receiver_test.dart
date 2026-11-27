// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.12.0, from the two-phone karaoke run (iPhone singer, Android listener):
// the singer's mic swap when music starts reached the listener as published
// A, unpublished A, published B, then A's onTrack. The server had moved B onto
// A's receiver (same m-line, so no new onTrack), and the listener waited for
// A's metadata, timed out (notTrackMetadataFound) and kept the singer silent
// for the whole song. The media track now goes to B.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/events.dart';
import 'package:gravix_rtc/src/rtc_core/src/internal/events.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_models.pb.dart' as lk_models;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import 'package:gravix_rtc/src/rtc_core/src/track/remote/audio.dart';

import 'package:gravix_rtc/src/rtc_core/src/participant/remote.dart';

import '../support/fake_camera.dart';
import '../support/fake_rtc.dart';

lk_models.ParticipantInfo singer(List<String> micSids, {int version = 1}) => lk_models.ParticipantInfo(
  sid: 'PA_singer',
  identity: 'singer',
  state: lk_models.ParticipantInfo_State.ACTIVE,
  version: version,
  tracks: [
    for (final sid in micSids)
      lk_models.TrackInfo(sid: sid, type: lk_models.TrackType.AUDIO, source: lk_models.TrackSource.MICROPHONE),
  ],
);

lk_rtc.SignalResponse update(lk_models.ParticipantInfo p) =>
    lk_rtc.SignalResponse(update: lk_rtc.ParticipantUpdate(participants: [p]));

void deliverTrack(Room r, String sid) {
  final t = FakeMediaTrack(sid, kind: 'audio');
  r.engine.events.emit(
    EngineTrackAddedEvent(
      track: t,
      stream: FakeMediaStream([t], id: 'PA_singer|$sid'),
      receiver: FakeReceiver(),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Room? room;

  setUp(() {
    RemoteParticipant.gravixAdoptAfter = const Duration(milliseconds: 200);
    installRecoveryChannelMocks();
    installCameraCaptureMocks();
  });
  tearDown(() async {
    await room?.dispose();
    room = null;
  });

  Future<(Room, FakeSignalServer)> make({List<lk_models.ParticipantInfo> others = const []}) async {
    final server = FakeSignalServer()
      ..joinResponse = ((_) => fakeJoinResponse(others: others))
      ..answerOffers = true;
    final pcs = FakeCamPcFactory();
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
    return (r, server);
  }

  test('published A, unpublished A, published B, then A\'s track: B gets it', () async {
    final (r, server) = await make();
    final failures = <TrackSubscriptionExceptionEvent>[];
    r.events.on<TrackSubscriptionExceptionEvent>(failures.add);
    final ws = server.sockets.last;
    ws.deliver(update(singer(['TR_A'])));
    await settle(30);
    ws.deliver(update(singer(['TR_B'], version: 2)));
    await settle(30);
    final p = r.remoteParticipants['singer']!;
    expect(p.trackPublications.keys, ['TR_B']);
    deliverTrack(r, 'TR_A');
    expect(await eventually(() => p.trackPublications['TR_B']?.track is RemoteAudioTrack), isTrue);
    expect(p.trackPublications['TR_B']!.subscribed, isTrue);
    expect(failures, isEmpty);
  });

  test('A\'s track waiting when A is unpublished and B published: B gets it at once', () async {
    final (r, server) = await make(
      others: [
        singer(['TR_A']),
      ],
    );
    final failures = <TrackSubscriptionExceptionEvent>[];
    r.events.on<TrackSubscriptionExceptionEvent>(failures.add);
    final ws = server.sockets.last;
    final p = r.remoteParticipants['singer']!;
    // A's metadata is gone before its track: the track waits
    ws.deliver(update(singer(['TR_B'], version: 2)));
    await settle(30);
    deliverTrack(r, 'TR_A');
    expect(await eventually(() => p.trackPublications['TR_B']?.track is RemoteAudioTrack), isTrue);
    expect(failures, isEmpty);
  });

  test('an unknown sid that was never unpublished still waits and fails as before', () async {
    final (r, server) = await make(
      others: [
        singer(['TR_B']),
      ],
    );
    final failures = <TrackSubscriptionExceptionEvent>[];
    r.events.on<TrackSubscriptionExceptionEvent>(failures.add);
    final p = r.remoteParticipants['singer']!;
    deliverTrack(r, 'TR_X');
    await settle(100);
    expect(p.trackPublications['TR_B']!.track, isNull, reason: 'no adoption without a replaced sid');
    expect(server.sockets, isNotEmpty);
  });

  test('two waiting publications of the kind: no guess', () async {
    final (r, server) = await make(
      others: [
        singer(['TR_A']),
      ],
    );
    final ws = server.sockets.last;
    final p = r.remoteParticipants['singer']!;
    ws.deliver(update(singer(['TR_B', 'TR_C'], version: 2)));
    await settle(30);
    expect(p.gravixReplacementFor('TR_A', 'audio'), isNull);
    expect(p.gravixReplacementFor('TR_Z', 'audio'), isNull);
  });

  group('A was already subscribed (iPhone listener, Redmi singer)', () {
    test('A unpublished, B published, no onTrack: B takes A\'s receiver', () async {
      final (r, server) = await make(
        others: [
          singer(['TR_A']),
        ],
      );
      final ws = server.sockets.last;
      final p = r.remoteParticipants['singer']!;
      deliverTrack(r, 'TR_A');
      expect(await eventually(() => p.trackPublications['TR_A']?.track != null), isTrue);
      final media = p.trackPublications['TR_A']!.track!.mediaStreamTrack;
      final subscribed = <String>[];
      r.events.on<TrackSubscribedEvent>((e) => subscribed.add(e.publication.sid));
      ws.deliver(update(singer([], version: 2)));
      await settle(5);
      ws.deliver(update(singer(['TR_B'], version: 3)));
      expect(await eventually(() => p.trackPublications['TR_B']?.track is RemoteAudioTrack), isTrue);
      expect(p.trackPublications['TR_B']!.track!.mediaStreamTrack, same(media));
      expect(media.enabled, isTrue, reason: 'the stopped wrapper disabled it; the new one plays it');
      expect(subscribed, ['TR_B']);
    });

    test('B gets its own onTrack in time: the released receiver is not used', () async {
      final (r, server) = await make(
        others: [
          singer(['TR_A']),
        ],
      );
      final ws = server.sockets.last;
      final p = r.remoteParticipants['singer']!;
      deliverTrack(r, 'TR_A');
      expect(await eventually(() => p.trackPublications['TR_A']?.track != null), isTrue);
      final old = p.trackPublications['TR_A']!.track!.mediaStreamTrack;
      ws.deliver(update(singer(['TR_B'], version: 2)));
      await settle(20);
      deliverTrack(r, 'TR_B');
      expect(await eventually(() => p.trackPublications['TR_B']?.track != null), isTrue);
      await settle(400);
      expect(p.trackPublications['TR_B']!.track!.mediaStreamTrack, isNot(same(old)));
      expect(p.trackPublications['TR_B']!.track!.mediaStreamTrack.id, 'TR_B');
    });
  });
}

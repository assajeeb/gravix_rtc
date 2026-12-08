// 0.8.4: the newest call decides, across waits, captures, reconnects and leaves (state review, 2026-11-05).
import 'dart:async';

import 'package:fixnum/fixnum.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:gravix_rtc/src/beauty/gravix_video_effect.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/room/gravix_room_service.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_models.pb.dart' as lk_models;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import 'package:gravix_rtc/src/rtc_core/src/connection_check/checks/checker.dart';
import 'package:gravix_rtc/src/rtc_core/src/connection_check/checks/connection_protocol.dart';
import 'package:gravix_rtc/src/rtc_core/src/connection_check/checks/publish_video.dart';
import 'package:gravix_rtc/src/rtc_core/src/events.dart';
import 'package:gravix_rtc/src/rtc_core/src/hardware/hardware.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/gravix_camera_guard.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/region_url_provider.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/audio.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/engine_mic_mute.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/local.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/mic_republish.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/music_voice_mute.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/video.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/internal.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/video_parameters.dart';

import '../support/fake_camera.dart';
import '../support/fake_rtc.dart';

const doh = 'wss://doh1.gravixcloud.run';
const sgp = 'wss://sgp1.gravixcloud.run';

RegionUrlProvider _list() => RegionUrlProvider(url: doh, token: 'tok')
  ..setServerReportedRegions(
    lk_rtc.RegionSettings(
      regions: [
        lk_rtc.RegionInfo(region: 'doh1', url: doh, distance: Int64(0)),
        lk_rtc.RegionInfo(region: 'sgp1', url: sgp, distance: Int64(1)),
      ],
    ),
  );

void fullReconnect(Room r) {
  r.engine.fullReconnectOnNext = true;
  unawaited(r.engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed));
}

List<lk_rtc.AddTrackRequest> adds(FakeWs ws, [lk_models.TrackType? type]) => [
  for (final q in ws.sent.where((q) => q.hasAddTrack() && (type == null || q.addTrack.type == type))) q.addTrack,
];

void answerAdd(FakeWs ws, lk_rtc.AddTrackRequest a) => ws.deliver(
  lk_rtc.SignalResponse(
    trackPublished: lk_rtc.TrackPublishedResponse(
      cid: a.cid,
      track: lk_models.TrackInfo(
        sid: 'TR_late_${a.cid.hashCode}',
        type: a.type,
        source: a.source,
        name: a.name,
        muted: a.muted,
      ),
    ),
  ),
);

/// Captures: opens wait for [gate] (if set); counts opens and closes by id.
class Cap {
  Completer<void>? gate;
  Future<void>? closeGate;
  int n = 0;
  final open = <String>{};

  /// Every stream mute toggle (`enabled` writes) on a native track: (track id, enabled, when).
  final enables = <(String, bool, DateTime)>[];

  /// When each microphone capture opened (a new, enabled track).
  final audioOpens = <DateTime>[];
  void install() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('FlutterWebRTC.Method'), (call) async {
      switch (call.method) {
        case 'getUserMedia':
          final c = (call.arguments as Map)['constraints'] as Map?;
          final isVideo = c?['video'] != null && c?['video'] != false;
          final id = '${isVideo ? 'v' : 'a'}-${++n}';
          open.add(id);
          if (!isVideo) audioOpens.add(DateTime.now());
          final g = gate;
          if (g != null) await g.future;
          return <String, dynamic>{
            'streamId': 'st-$id',
            'audioTracks': isVideo
                ? <dynamic>[]
                : <dynamic>[
                    <String, dynamic>{'id': id, 'label': 'mic', 'kind': 'audio', 'enabled': true},
                  ],
            'videoTracks': isVideo
                ? <dynamic>[
                    <String, dynamic>{'id': id, 'label': 'camera', 'kind': 'video', 'enabled': true},
                  ]
                : <dynamic>[],
          };
        case 'getDisplayMedia':
          final id = 'd-${++n}';
          open.add(id);
          return <String, dynamic>{
            'streamId': 'st-$id',
            'audioTracks': <dynamic>[],
            'videoTracks': <dynamic>[
              <String, dynamic>{'id': id, 'label': 'screen', 'kind': 'video', 'enabled': true},
            ],
          };
        case 'mediaStreamTrackSetEnable':
          final a = call.arguments as Map;
          enables.add((a['trackId'] as String, a['enabled'] as bool, DateTime.now()));
          return null;
        case 'trackDispose':
          final g2 = closeGate;
          if (g2 != null) await g2;
          open.remove((call.arguments as Map)['trackId']);
          return null;
        case 'getSources':
          return <String, dynamic>{'sources': <dynamic>[]};
        case 'getRtpReceiverCapabilities':
          return <String, dynamic>{
            'codecs': <dynamic>[],
            'headerExtensions': <dynamic>[],
            'fecMechanisms': <dynamic>[],
          };
      }
      return null;
    });
  }
}

/// A beauty-style camera effect: openCamera waits for [openGate]; detach waits for [detachGate].
class Effect extends GravixCameraEffect {
  int opened = 0;
  int detached = 0;
  Completer<void>? openGate;
  Completer<void>? detachGate;
  final tracks = <FakeMediaTrack>[];

  /// [GravixCameraGuard.effectCameraOpen] as each [openCamera] started.
  final guardAtOpen = <bool>[];
  bool attachOk = true;
  bool failOpen = false;
  int switches = 0;
  @override
  String get name => 'owner';
  @override
  int? get minFps => null;
  @override
  Future<bool> canOwnCamera() async => true;
  @override
  Future<LocalVideoTrack> openCamera(CameraCaptureOptions options) async {
    guardAtOpen.add(GravixCameraGuard.effectCameraOpen);
    if (failOpen) throw StateError('camera busy');
    opened++;
    final t = FakeMediaTrack('owned-$opened', kind: 'video');
    tracks.add(t);
    final g = openGate;
    if (g != null) await g.future;
    return LocalVideoTrack(TrackSource.camera, FakeMediaStream([t], id: 'owned-stream-$opened'), t, options);
  }

  @override
  Future<CameraPosition> switchCamera() async => (++switches).isOdd ? CameraPosition.back : CameraPosition.front;
  @override
  Future<bool> attach(GravixVideoEffectTarget target) async => attachOk;
  @override
  Future<void> detach() async {
    detached++;
    final g = detachGate;
    if (g != null) await g.future;
    for (final t in tracks) {
      t.stopped = true;
    }
  }

  @override
  Future<void> setEnabled(bool enabled) async {}
  @override
  Future<void> setParams(Map<String, Object?> params) async {}
}

/// An owner whose openCamera leaves a timer that opens a plain camera later.
class _TimerOwner extends Effect {
  Object? later;
  @override
  Future<LocalVideoTrack> openCamera(CameraCaptureOptions options) async {
    final t = await super.openCamera(options);
    Timer(const Duration(milliseconds: 30), () async {
      try {
        await LocalVideoTrack.createCameraTrack();
        later = 'opened';
      } catch (e) {
        later = e;
      }
    });
    return t;
  }
}

/// A custom camera owner that opens a plain SDK camera inside its openCamera.
class _CreateTrackOwner extends Effect {
  LocalVideoTrack? _t;
  @override
  Future<LocalVideoTrack> openCamera(CameraCaptureOptions options) async {
    opened++;
    return _t = await LocalVideoTrack.createCameraTrack(options);
  }

  @override
  Future<bool> attach(GravixVideoEffectTarget target) async => target.trackId == _t?.mediaStreamTrack.id;

  @override
  Future<void> detach() async {
    detached++;
    await _t?.stop();
  }
}

class GPc extends FakeCamPeerConnection {
  GPc(super.index);
  Future<void>? gateAdd;
  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async {
    final g = gateAdd;
    if (g != null) await g;
    return super.addTransceiver(track: track, kind: kind, init: init);
  }
}

class GFac extends FakeCamPcFactory {
  @override
  Future<rtc.RTCPeerConnection> create(Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async {
    final pc = GPc(all.length);
    all.add(pc);
    onCreate?.call(pc);
    return pc;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Cap cap;
  Room? room;

  setUp(() {
    GravixCameraGuard.resetForTesting();
    installRecoveryChannelMocks();
    cap = Cap()..install();
    gravixClearRegionMeasurement();
    gravixNoteRegionDirectory(const [
      GravixRegionUrl(region: 'doh1', url: doh, media: ['audio']),
      GravixRegionUrl(region: 'sgp1', url: sgp),
    ]);
    gravixMediaAutoDetect = true;
  });
  tearDown(() async {
    GravixEngineMicMute.debugReset();
    await room?.dispose();
    room = null;
  });

  Future<(Room, FakeSignalServer, FakeCamPcFactory)> make({
    String url = 'wss://x.example',
    bool audioOnly = false,
    RoomOptions? options,
  }) async {
    final server = FakeSignalServer()
      ..joinResponse = ((_) => fakeJoinResponse())
      ..answerOffers = true;
    final pcs = GFac();
    autoConnectPcs(pcs);
    final opts = options ?? RoomOptions(reconnectPolicy: FastPolicy());
    final r = room = Room(
      engine: Engine(
        connectOptions: ConnectOptions(timeouts: fastTimeouts()),
        roomOptions: opts,
        signalClient: SignalClient(server.connect),
        peerConnectionCreate: pcs.create,
      ),
      roomOptions: opts,
    );
    if (audioOnly) {
      r.gravixRegionHints = [
        GravixRegionUrl(region: 'doh1', url: url, media: const ['audio']),
      ];
      r.gravixJoinMedia = GravixRoomMedia.audio;
      r.engine.setRegionUrlProvider(_list());
    }
    await r.connect(url, 'tok', connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0));
    return (r, server, pcs);
  }

  Future<(GravixRoomService, FakeSignalServer)> service({
    GravixVideoEffect? effect,
    String url = 'wss://x.example',
    bool audioOnly = false,
    bool enableVideo = false,
    bool earlyMic = false,
    bool publishMic = false,
    bool answerMeta = true,
    bool muteReleasesMic = true,
    Future<void> Function(GravixRoomService s)? duringConnect,
  }) async {
    final server = FakeSignalServer()
      ..joinResponse = ((_) => fakeJoinResponse())
      ..answerOffers = true
      ..answerMetadata = answerMeta;
    final pcs = FakeCamPcFactory();
    autoConnectPcs(pcs);
    final s = GravixRoomService(
      reconnectPolicy: FastPolicy(),
      videoEffect: effect,
      muteReleasesMic: muteReleasesMic,
      createRoom: (options) {
        final r = Room(
          engine: Engine(
            connectOptions: ConnectOptions(timeouts: fastTimeouts()),
            roomOptions: options,
            signalClient: SignalClient(server.connect),
            peerConnectionCreate: pcs.create,
          ),
          roomOptions: options,
        );
        if (audioOnly) {
          r.gravixRegionHints = [
            GravixRegionUrl(region: 'doh1', url: url, media: const ['audio']),
          ];
          r.gravixJoinMedia = GravixRoomMedia.audio;
          r.engine.setRegionUrlProvider(_list());
        }
        return r;
      },
      connectRoom: (room, u, token) =>
          room.connect(u, token, connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0)),
    );
    addTearDown(() async {
      try {
        await s.disconnect().timeout(const Duration(seconds: 3));
      } catch (_) {}
      // camera guard: no open mark outlives the leave, in any scenario of this file
      expect(GravixCameraGuard.effectCameraOpen, isFalse, reason: 'effect camera mark left open after the leave');
    });
    final connecting = s.connect(
      url: url,
      token: 'tok',
      publishMic: publishMic,
      enableVideo: enableVideo,
      earlyMicTrack: earlyMic,
    );
    if (duringConnect != null) await duringConnect(s);
    expect(await connecting, isTrue);
    return (s, server);
  }

  group('beauty-effect camera', () {
    test('E1 on, off during the slow openCamera: stays off', () async {
      final fx = Effect()..openGate = Completer<void>();
      final (s, server) = await service(effect: fx);
      final on = s.setCameraEnabled(true);
      await settle(20);
      expect(fx.opened, 1);
      await s.setCameraEnabled(false);
      fx.openGate!.complete();
      await on.timeout(const Duration(seconds: 3));
      await settle(50);
      final lp = s.localParticipant!;
      expect(s.isCameraEnabled.value, isFalse, reason: 'last call was off');
      expect(lp.getTrackPublicationBySource(TrackSource.camera), isNull, reason: 'camera published after the off call');
      expect(adds(server.sockets.last, lk_models.TrackType.VIDEO), isEmpty);
      expect(fx.tracks.single.stopped, isTrue, reason: 'camera closed');
    });

    test('E2 on from an audio-only region, off during the move: stays off', () async {
      final fx = Effect();
      final (s, server) = await service(effect: fx, url: 'wss://doh1.example');
      s.room!.gravixRegionHints = [
        const GravixRegionUrl(region: 'doh1', url: 'wss://doh1.example', media: ['audio']),
      ];
      s.room!.gravixJoinMedia = GravixRoomMedia.audio;
      s.room!.engine.setRegionUrlProvider(_list());
      final on = s.setCameraEnabled(true);
      await eventually(
        () => server.sockets.length > 1 || s.room!.gravixMediaMoveUnderWay,
        timeout: const Duration(seconds: 2),
      );
      expect(s.room!.gravixMediaMoveUnderWay, isTrue, reason: 'precondition: a move runs');
      await s.setCameraEnabled(false);
      expect(s.isCameraEnabled.value, isFalse);
      await on.timeout(const Duration(seconds: 5));
      await settle(100);
      // ignore: avoid_print
      print(
        'E2 result: wanted=${s.localParticipant!.gravixCameraWanted} ui=${s.isCameraEnabled.value} pub=${s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)} adds=${server.sockets.map((w) => adds(w, lk_models.TrackType.VIDEO).length).toList()} opened=${fx.opened} detached=${fx.detached}',
      );
      expect(
        s.localParticipant!.getTrackPublicationBySource(TrackSource.camera),
        isNull,
        reason: 'camera published after the off call',
      );
      expect(s.isCameraEnabled.value, isFalse, reason: 'UI: last call was off');
    });

    test('E3 off while its AddTrack is out: ends off', () async {
      final fx = Effect();
      final (s, server) = await service(effect: fx);
      final ws = server.sockets.last;
      server.holdAddTrack = (_) => true;
      final on = s.setCameraEnabled(true);
      await eventually(() => adds(ws, lk_models.TrackType.VIDEO).length == 1);
      await s.setCameraEnabled(false);
      answerAdd(ws, adds(ws, lk_models.TrackType.VIDEO).first);
      await on.timeout(const Duration(seconds: 3));
      await settle(50);
      expect(s.isCameraEnabled.value, isFalse, reason: 'UI: last call was off');
      expect(
        s.localParticipant!.getTrackPublicationBySource(TrackSource.camera),
        isNull,
        reason: 'camera published after the off call',
      );
    });

    test('E4 leave during the slow openCamera: camera closed at once', () async {
      final fx = Effect()..openGate = Completer<void>();
      final (s, _) = await service(effect: fx);
      final on = s.setCameraEnabled(true);
      await settle(20);
      final lp = s.localParticipant!;
      await s.disconnect().timeout(const Duration(seconds: 5));
      fx.openGate!.complete();
      await settle(200);
      expect(fx.tracks.single.stopped, isTrue, reason: 'camera open 200 ms after the leave');
      await on.timeout(const Duration(seconds: 15));
      expect(lp.gravixCameraWanted, isFalse);
    });

    test('E5 data saver tick during the effect off: the camera does not reopen', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx, enableVideo: true);
      await settle(100);
      expect(s.isCameraEnabled.value, isTrue);
      fx.detachGate = Completer<void>();
      final off = s.setCameraEnabled(false);
      await settle(30);
      expect(s.localParticipant!.getTrackPublicationBySource(TrackSource.camera), isNull);
      final tick = s.debugDataSaver.tick();
      await settle(30);
      fx.detachGate!.complete();
      await off;
      await tick;
      await settle(50);
      expect(fx.opened, 1, reason: 'a second camera opened after the off call');
      expect(s.localParticipant!.getTrackPublicationBySource(TrackSource.camera), isNull);
      expect(s.isCameraEnabled.value, isFalse);
    });
  });

  group('camera guard (RN 0.6.2)', () {
    LocalVideoTrack cameraTrack(GravixRoomService s) =>
        s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)!.track! as LocalVideoTrack;

    test('G1 marked before openCamera, the effect track flagged, off unmarks', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
      expect(await s.setCameraEnabled(true), isTrue);
      expect(fx.guardAtOpen, [true], reason: 'marked BEFORE the open');
      expect(GravixCameraGuard.effectCameraOpen, isTrue);
      expect(cameraTrack(s).gravixEffectCamera, isTrue);
      await s.setCameraEnabled(false);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G2 off during the slow openCamera: marked until that open closed its camera, then not', () async {
      final fx = Effect()..openGate = Completer<void>();
      final (s, _) = await service(effect: fx);
      final on = s.setCameraEnabled(true);
      await eventually(() => fx.opened == 1);
      expect(GravixCameraGuard.effectCameraOpen, isTrue);
      await s.setCameraEnabled(false);
      expect(GravixCameraGuard.effectCameraOpen, isTrue, reason: 'the camera is still opening');
      fx.openGate!.complete();
      await on.timeout(const Duration(seconds: 3));
      await settle(50);
      expect(fx.tracks.single.stopped, isTrue);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G3 camera off while the join runs (open in flight): no open mark is left', () async {
      final fx = Effect()..openGate = Completer<void>();
      Future<bool>? off;
      final (s, _) = await service(
        effect: fx,
        enableVideo: true,
        duringConnect: (s) async {
          expect(await eventually(() => fx.opened == 1), isTrue, reason: 'the join opens the effect camera');
          expect(GravixCameraGuard.effectCameraOpen, isTrue, reason: 'marked while the join opens it');
          off = s.setCameraEnabled(false);
          await settle(20);
          fx.openGate!.complete();
        },
      );
      await off!.timeout(const Duration(seconds: 3));
      await settle(50);
      expect(fx.guardAtOpen, [true]);
      expect(s.isCameraEnabled.value, isFalse);
      expect(fx.tracks.every((t) => t.stopped), isTrue);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G4 leave during the slow openCamera: no open mark is left', () async {
      final fx = Effect()..openGate = Completer<void>();
      final (s, _) = await service(effect: fx);
      final on = s.setCameraEnabled(true);
      await eventually(() => fx.opened == 1);
      await s.disconnect().timeout(const Duration(seconds: 5));
      fx.openGate!.complete();
      await on.timeout(const Duration(seconds: 15));
      await settle(50);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G5 a second camera open through the SDK is refused; audio and screen pass; diagnostics', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      final n = cap.n;
      await expectLater(LocalVideoTrack.createCameraTrack(), throwsA(isA<GravixCameraGuardException>()));
      await expectLater(Hardware.instance.openCamera(), throwsA(isA<GravixCameraGuardException>()));
      expect(GravixCameraGuard.blocks({'audio': false, 'video': true}), isTrue);
      expect(GravixCameraGuard.blocks({'audio': true, 'video': false}), isFalse);
      expect(cap.n, n, reason: 'no getUserMedia went out');
      await LocalTrack.createStream(const AudioCaptureOptions());
      expect(cap.n, n + 1, reason: 'audio passes');
      await LocalTrack.createStream(const ScreenShareCaptureOptions());
      expect(cap.n, n + 2, reason: 'screen share passes');
      final snap = await s.diagnostics.sample();
      expect(snap!.errors.where((e) => e.message.contains('camera guard')).length, 2);
      expect(fx.tracks.single.stopped, isFalse, reason: 'the live camera kept');
      GravixCameraGuard.enabled = false;
      await LocalVideoTrack.createCameraTrack();
      expect(cap.n, n + 3, reason: 'guard off: the open goes out');
    });

    test('G6 the core restart / flip calls do nothing on the effect track; the service flip works', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      final t = cameraTrack(s);
      final n = cap.n;
      await t.restartTrack(); // silent: an unmute calls it
      await expectLater(t.setCameraPosition(CameraPosition.back), throwsA(isA<GravixCameraGuardException>()));
      await expectLater(t.switchCamera('other'), throwsA(isA<GravixCameraGuardException>()));
      final dev = s.room!.roomOptions.defaultCameraCaptureOptions.deviceId;
      await expectLater(
        s.room!.setVideoInputDevice(const MediaDevice('other', 'other', 'videoinput', null)),
        throwsA(isA<GravixCameraGuardException>()),
      );
      expect(s.room!.roomOptions.defaultCameraCaptureOptions.deviceId, dev, reason: 'no device change recorded');
      expect(cap.n, n, reason: 'no plain camera opened');
      expect(fx.tracks.single.stopped, isFalse, reason: 'the effect track was not stopped');
      expect(identical(cameraTrack(s), t), isTrue);
      final r = await s.switchCameraWithResult();
      expect(r.status, GravixCameraSwitchStatus.switched);
    });

    test('G8 an app-written owner that opens its camera with createCameraTrack is not refused', () async {
      final fx = _CreateTrackOwner();
      final (s, _) = await service(effect: fx);
      final n = cap.n;
      expect(await s.setCameraEnabled(true), isTrue);
      expect(cap.n, n + 1, reason: "the owner's own open went out");
      expect(GravixCameraGuard.effectCameraOpen, isTrue);
      await expectLater(LocalVideoTrack.createCameraTrack(), throwsA(isA<GravixCameraGuardException>()));
      await s.setCameraEnabled(false);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G9 a server remote mute and unmute on the effect track: not stopped, live again', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      final pub = s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)!;
      final n = cap.n;
      await pub.mute(stopOnMute: true); // what SignalRemoteMuteTrackEvent does
      expect(fx.tracks.single.stopped, isFalse, reason: 'a mute never stops the effect track');
      await pub.unmute(stopOnMute: true);
      expect(pub.track!.isActive, isTrue);
      expect(pub.track!.muted, isFalse);
      expect(fx.tracks.single.enabled, isTrue, reason: 'live again');
      expect(cap.n, n, reason: 'no plain camera opened');
      expect(GravixCameraGuard.effectCameraOpen, isTrue);
    });

    test('G10 flip and off before the effect attached: the effect flips, off unmarks', () async {
      final fx = Effect()..attachOk = false;
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      expect(s.videoEffectAttached.value, isFalse);
      final n = cap.n;
      final r = await s.switchCameraWithResult();
      expect(r.status, GravixCameraSwitchStatus.switched);
      expect(fx.switches, 1, reason: 'the effect flipped its lens');
      expect(s.cameraPosition, CameraPosition.back);
      expect(cap.n, n);
      await s.setCameraEnabled(false);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G11 openCamera throws: marked during it, not after', () async {
      final fx = Effect()..failOpen = true;
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      expect(fx.guardAtOpen, [true]);
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G12 the publish fails (room gone during the open): no open mark, camera closed', () async {
      final fx = Effect()..openGate = Completer<void>();
      final (s, _) = await service(effect: fx);
      final on = s.setCameraEnabled(true);
      await eventually(() => fx.opened == 1);
      await s.room!.disconnect();
      fx.openGate!.complete();
      await on.timeout(const Duration(seconds: 15));
      await settle(50);
      expect(fx.detached, greaterThan(0));
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G13 the effect publication lost (server unpublish / track ended): unmarked, camera closed', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      final pub = s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)!;
      await s.localParticipant!.gravixPublicationLost(pub.sid);
      expect(await eventually(() => !GravixCameraGuard.effectCameraOpen), isTrue);
      expect(fx.detached, greaterThan(0));
      expect(fx.tracks.single.stopped, isTrue);
    });

    test('G14 republish failed for the camera: unmarked', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      final lp = s.localParticipant!;
      final pub = lp.getTrackPublicationBySource(TrackSource.camera)!;
      s.room!.events.emit(LocalTrackRepublishFailedEvent(participant: lp, publication: pub, error: StateError('x')));
      expect(await eventually(() => !GravixCameraGuard.effectCameraOpen), isTrue);
      expect(s.isCameraEnabled.value, isFalse);
    });

    test('G15 dispose with the effect camera live: unmarked', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      expect(GravixCameraGuard.effectCameraOpen, isTrue);
      await s.dispose();
      expect(GravixCameraGuard.effectCameraOpen, isFalse);
    });

    test('G16 two rooms: a refusal goes to the calling room only; an unknown caller to the effect room', () async {
      final fx = Effect();
      final (a, _) = await service(effect: fx);
      final (b, _) = await service();
      await a.setCameraEnabled(true);
      final n = cap.n;
      expect(await b.setCameraEnabled(true), isFalse);
      expect(cap.n, n);
      int guardErrors(GravixRoomService s) =>
          s.diagnostics.value?.errors.where((e) => e.message.contains('camera guard')).length ?? 0;
      await a.diagnostics.sample();
      await b.diagnostics.sample();
      expect(guardErrors(b), 1, reason: 'the calling room');
      expect(guardErrors(a), 0, reason: 'not the effect room');
      await expectLater(LocalVideoTrack.createCameraTrack(), throwsA(isA<GravixCameraGuardException>()));
      await a.diagnostics.sample();
      expect(guardErrors(a), 1, reason: 'a call from outside any room: the effect room');
      await a.disconnect(); // before b's teardown checks that no mark is left
    });

    test('G17 a plain camera muted with its capture stopped: its unmute is refused, nothing opened', () async {
      final other = Object();
      addTearDown(() => GravixCameraGuard.mark(other, false));
      final (s, _) = await service(enableVideo: true);
      final pub = s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)!;
      await pub.mute(stopOnMute: true);
      GravixCameraGuard.mark(other, true);
      final n = cap.n;
      await expectLater(pub.unmute(stopOnMute: true), throwsA(isA<GravixCameraGuardException>()));
      expect(cap.n, n);
      GravixCameraGuard.mark(other, false);
    });

    test('G18 the effect owner pass ends with its openCamera: a timer it left is refused', () async {
      final fx = _TimerOwner();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      expect(GravixCameraGuard.effectCameraOpen, isTrue);
      expect(await eventually(() => fx.later != null), isTrue);
      expect(fx.later, isA<GravixCameraGuardException>());
    });

    test('G19 connection checks skip their camera test while an effect camera is live', () async {
      final fx = Effect();
      final (s, _) = await service(effect: fx);
      await s.setCameraEnabled(true);
      final n = cap.n;
      for (final c in [
        PublishVideoCheck('wss://x.example', 'tok', room: Room()),
        ConnectionProtocolCheck('wss://x.example', 'tok', room: Room()),
      ]) {
        final info = await c.run();
        expect(info.status, CheckStatus.skipped, reason: c.name);
      }
      expect(cap.n, n);
    });

    test('G7 another room\'s effect camera live: a normal camera is refused, a flip leaves it running', () async {
      final other = Object();
      addTearDown(() => GravixCameraGuard.mark(other, false));
      final (s, _) = await service(enableVideo: true);
      final t = cameraTrack(s);
      expect(t.gravixEffectCamera, isFalse);
      GravixCameraGuard.mark(other, true);
      final n = cap.n;
      await expectLater(t.setCameraPosition(CameraPosition.back), throwsA(isA<GravixCameraGuardException>()));
      expect(t.isActive, isTrue, reason: 'refused before the stop: not dark');
      final r = await s.switchCameraWithResult();
      expect(r.status, GravixCameraSwitchStatus.failed);
      expect(t.isActive, isTrue);
      expect(cap.n, n);
      GravixCameraGuard.mark(other, false);
    });
  });

  group('service', () {
    test('S1 the UI flag after leaving: camera shows off in the next voice room', () async {
      final (s, _) = await service();
      await s.setCameraEnabled(true);
      expect(s.isCameraEnabled.value, isTrue);
      await s.disconnect();
      expect(s.isCameraEnabled.value, isFalse, reason: 'isCameraEnabled after disconnect');
    });

    test('S2 data saver in the next video room with the camera off from a leave: stale flag does not reopen', () async {
      final (s, server) = await service(enableVideo: true);
      await settle(50);
      await s.disconnect();
      final before = cap.n;
      // the app joins again with no camera at first (its own policy): connect with enableVideo for the data saver
      expect(await s.connect(url: 'wss://x.example', token: 'tok', publishMic: false, enableVideo: false), isTrue);
      await settle(30);
      expect(s.isCameraEnabled.value, isFalse, reason: 'stale UI: camera shows on in a voice room');
      expect(cap.n, before);
      expect(server.sockets.isNotEmpty, isTrue);
    });

    test('S3 mic tapped off during the republish on a new track (RED/DTX swap): stays off', () async {
      final (s, server) = await service();
      await s.setMicEnabled(true);
      final lp = s.localParticipant!;
      final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalAudioTrack;
      final gate = Completer<void>();
      final swap = gravixRepublishMic(
        lp,
        track,
        wanted: const AudioPublishOptions(red: true),
        fallback: const AudioPublishOptions(),
        createTrack: (o) async {
          await gate.future;
          return LocalAudioTrack.create(o);
        },
      );
      await settle(10);
      await s.setMicEnabled(false); // the user mutes while the new track is being created
      expect((lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalTrack).muted, isTrue);
      gate.complete();
      await swap.timeout(const Duration(seconds: 3));
      await settle(50);
      final after = lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalTrack;
      // ignore: avoid_print
      print(
        'S3 result: ui=${s.isMicMuted.value} wanted=${lp.gravixMicWanted} newTrackMuted=${after.muted} active=${after.isActive} enabled=${after.mediaStreamTrack.enabled} lastAddMuted=${adds(server.sockets.last, lk_models.TrackType.AUDIO).last.muted}',
      );
      expect(s.isMicMuted.value, isTrue);
      expect(after.muted, isTrue, reason: 'UI muted, the new track is live');
      expect(adds(server.sockets.last, lk_models.TrackType.AUDIO).last.muted, isTrue);
    });

    test('S3b same, tapped between the create and the publish', () async {
      final (s, _) = await service();
      await s.setMicEnabled(true);
      final lp = s.localParticipant!;
      final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalAudioTrack;
      final unpub = Completer<void>();
      final swap = gravixRepublishMic(
        lp,
        track,
        wanted: const AudioPublishOptions(red: true),
        fallback: const AudioPublishOptions(),
        unpublish: (sid) async {
          await lp.removePublishedTrack(sid);
          await unpub.future;
        },
      );
      await settle(30);
      await s.setMicEnabled(false);
      unpub.complete();
      await swap.timeout(const Duration(seconds: 3));
      await settle(50);
      final after = lp.getTrackPublicationBySource(TrackSource.microphone);
      expect(after == null || (after.track as LocalTrack).muted, isTrue, reason: 'UI muted, the new track is live');
      expect(lp.gravixMicWanted, isFalse);
    });

    test('S4 early mic: tap off while the early capture is opening: nothing goes out live', () async {
      cap.gate = Completer<void>();
      final server = FakeSignalServer()
        ..joinResponse = ((_) => fakeJoinResponse())
        ..answerOffers = true
        ..answerMetadata = true;
      final pcs = FakeCamPcFactory();
      autoConnectPcs(pcs);
      final s = GravixRoomService(
        reconnectPolicy: FastPolicy(),
        createRoom: (options) => Room(
          engine: Engine(
            connectOptions: ConnectOptions(timeouts: fastTimeouts()),
            roomOptions: options,
            signalClient: SignalClient(server.connect),
            peerConnectionCreate: pcs.create,
          ),
          roomOptions: options,
        ),
        connectRoom: (room, u, token) =>
            room.connect(u, token, connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0)),
      );
      addTearDown(() async {
        try {
          await s.disconnect().timeout(const Duration(seconds: 3));
        } catch (_) {}
      });
      final join = s.connect(url: 'wss://x.example', token: 'tok', publishMic: true, earlyMicTrack: true);
      await eventually(
        () => server.sockets.isNotEmpty && s.localParticipant != null,
        timeout: const Duration(seconds: 2),
      );
      await settle(50);
      unawaited(s.setMicEnabled(false));
      await settle(5);
      cap.gate!.complete();
      await join.timeout(const Duration(seconds: 4));
      await settle(100);
      final ws = server.sockets.last;
      final mp = s.localParticipant!.getTrackPublicationBySource(TrackSource.microphone);
      // ignore: avoid_print
      print(
        'S4 result: ui=${s.isMicMuted.value} wanted=${s.localParticipant!.gravixMicWanted} trackMuted=${(mp?.track)?.muted} adds=${adds(ws, lk_models.TrackType.AUDIO).map((a) => a.muted).toList()} mutes=${ws.sent.where((q) => q.hasMute()).map((q) => q.mute.muted).toList()}',
      );
      expect(
        adds(ws, lk_models.TrackType.AUDIO).where((a) => !a.muted),
        isEmpty,
        reason: 'a live AddTrack after the tap',
      );
      expect(s.isMicMuted.value, isTrue);
    });
  });

  group('hang', () {
    test(
      'F1 on interrupted, the reconnect attempts run out: the call ends, nothing hangs, a later call works',
      () async {
        final (r, server, _) = await make();
        final lp = r.localParticipant!;
        final first = server.sockets.last;
        server.holdAddTrack = (ws) => identical(ws, first);
        final on = lp.setMicrophoneEnabled(true).then<Object?>((v) => v, onError: (Object e) => e);
        await eventually(() => adds(first).length == 1);
        server.onDial = (_) async => throw Exception('no network');
        fullReconnect(r);
        final v = await on.timeout(const Duration(seconds: 12), onTimeout: () => 'HUNG');
        // ignore: avoid_print
        print(
          'F1 result: on ended with $v, state=${r.connectionState}, open=${cap.open}, wanted=${lp.gravixMicWanted}',
        );
        expect(v, isNot('HUNG'));
        expect(cap.open, isEmpty);
      },
    );

    test('F1b on while held, the attempts run out', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      await lp.setMicrophoneEnabled(false);
      final first = server.sockets.last;
      var dial = 0;
      server.holdAddTrack = (ws) => !identical(ws, first);
      fullReconnect(r);
      await eventually(
        () => server.sockets.last != first && lp.gravixRepublishPending(TrackSource.microphone),
        timeout: const Duration(seconds: 3),
      );
      final on = lp.setMicrophoneEnabled(true).then<Object?>((v) => v, onError: (Object e) => e);
      await settle(10);
      server.onDial = (_) async {
        dial++;
        throw Exception('no network');
      };
      r.engine.fullReconnectOnNext = true;
      unawaited(r.engine.handleReconnect(ClientDisconnectReason.peerConnectionFailed));
      final v = await on.timeout(const Duration(seconds: 12), onTimeout: () => 'HUNG');
      // ignore: avoid_print
      print('F1b result: on ended with $v, dials=$dial state=${r.connectionState}, open=${cap.open}');
      expect(v, isNot('HUNG'));
    });

    test('F2 the socket drops during the republish, an on call waits: it ends, state true', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      await lp.setMicrophoneEnabled(false);
      final first = server.sockets.last;
      FakeWs? second;
      server.holdAddTrack = (ws) {
        if (identical(ws, first)) return false;
        second ??= ws;
        return identical(ws, second);
      };
      fullReconnect(r);
      await eventually(
        () => server.sockets.last != first && adds(server.sockets.last).length == 1,
        timeout: const Duration(seconds: 3),
      );
      final on = lp.setMicrophoneEnabled(true).then<Object?>((v) => v, onError: (Object e) => e);
      await settle(10);
      await second!.serverClose();
      final v = await on.timeout(const Duration(seconds: 14), onTimeout: () => 'HUNG');
      await settle(200);
      final p = lp.getTrackPublicationBySource(TrackSource.microphone);
      // ignore: avoid_print
      print(
        'F2 result: on ended with $v sockets=${server.sockets.length} pub=$p muted=${(p?.track)?.muted} active=${p?.track?.isActive} pending=${lp.gravixRepublishPending(TrackSource.microphone)} n=${lp.audioTrackPublications.length} state=${r.connectionState} open=${cap.open}',
      );
      expect(v, isNot('HUNG'));
      expect((p?.track)?.muted, isFalse, reason: 'last call on');
    });
  });

  group('leave', () {
    for (final engine in [false, true]) {
      for (final variant in ['mic in first AddTrack held', 'mic republish held', 'mic+cam republish held']) {
        test('L1 service leave, $variant, engine=$engine: no capture open', () async {
          GravixEngineMicMute.debugReset(supported: () => engine, setNative: (_) async => true);
          final (s, server) = await service();
          final first = server.sockets.last;
          final lp = s.localParticipant!;
          if (variant == 'mic in first AddTrack held') {
            server.holdAddTrack = (_) => true;
            unawaited(s.setMicEnabled(true));
            await eventually(() => adds(first).length == 1);
          } else {
            await s.setMicEnabled(true);
            if (variant.startsWith('mic+cam')) await s.setCameraEnabled(true);
            server.holdAddTrack = (ws) => !identical(ws, first);
          }
          fullReconnect(s.room!);
          await eventually(
            () => server.sockets.last != first && adds(server.sockets.last).isNotEmpty,
            timeout: const Duration(seconds: 3),
          );
          await settle(20);
          final w = Stopwatch()..start();
          await s.disconnect().timeout(const Duration(seconds: 12));
          // ignore: avoid_print
          print(
            'L1 result ($variant, engine=$engine): disconnect took ${w.elapsedMilliseconds} ms, right after open=${cap.open} pubs=${lp.trackPublications.length}',
          );
          await settle(200);
          final at200 = cap.open.toSet();
          await settle(5500);
          // ignore: avoid_print
          print(
            'L1 result ($variant, engine=$engine): +200 ms open=$at200, +5.7 s open=${cap.open} engaged=${GravixEngineMicMute.engaged}',
          );
          expect(cap.open, isEmpty);
        });
      }
    }
  });

  group('leave2', () {
    for (final answerAfter in [0, 1, 2, 5, 10, 20]) {
      test(
        'L2 service mic live + camera, republish held, leave, AddTracks answered ${answerAfter} ms into the leave',
        () async {
          final (s, server) = await service();
          await s.setMicEnabled(true);
          await s.setCameraEnabled(true);
          final first = server.sockets.last;
          final mic = s.localParticipant!.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalTrack;
          final lp = s.localParticipant!;
          server.holdAddTrack = (ws) => !identical(ws, first);
          fullReconnect(s.room!);
          await eventually(
            () => server.sockets.last != first && adds(server.sockets.last).isNotEmpty,
            timeout: const Duration(seconds: 3),
          );
          await settle(20);
          final second = server.sockets.last;
          final leave = s.disconnect();
          server.holdAddTrack = null;
          if (answerAfter > 0) await settle(answerAfter);
          try {
            for (final a in adds(second)) {
              answerAdd(second, a);
            }
          } catch (_) {}
          await leave.timeout(const Duration(seconds: 12));
          await settle(300);
          // ignore: avoid_print
          print(
            'L2 result +$answerAfter: open=${cap.open} micActive=${mic.isActive} micMuted=${mic.muted} disposed=${mic.isDisposed} pubs=${lp.trackPublications.length}',
          );
          final at = cap.open.toSet();
          await settle(5200);
          // ignore: avoid_print
          print('L2 result +$answerAfter: later open=${cap.open}');
          expect(at, isEmpty);
          expect(cap.open, isEmpty);
        },
      );
    }
  });

  group('leave3', () {
    test(
      'L3 leave during the republish, the old track engine-muted, rejoin and mute: the old track closing does not lift the new mute',
      () async {
        GravixEngineMicMute.debugReset(supported: () => true, setNative: (_) async => true);
        // the engine mute is the rollback path (0.12.1)
        final (s, server) = await service(muteReleasesMic: false);
        await s.setMicEnabled(true);
        await s.setCameraEnabled(true);
        final first = server.sockets.last;
        server.holdAddTrack = (ws) => !identical(ws, first);
        fullReconnect(s.room!);
        await eventually(
          () => server.sockets.last != first && adds(server.sockets.last).isNotEmpty,
          timeout: const Duration(seconds: 3),
        );
        await settle(20);
        await s.disconnect().timeout(const Duration(seconds: 12));
        server.holdAddTrack = null;
        expect(await s.connect(url: 'wss://x.example', token: 'tok', publishMic: false), isTrue);
        await s.setMicEnabled(true);
        await s.setMicEnabled(false);
        expect(GravixEngineMicMute.engaged, isTrue, reason: 'precondition: muted in the module');
        await settle(5500);
        // ignore: avoid_print
        print('L3 result: engaged=${GravixEngineMicMute.engaged} ui=${s.isMicMuted.value} open=${cap.open}');
        expect(
          GravixEngineMicMute.engaged,
          isTrue,
          reason: 'the old track closing lifted the new mute: PCM flows while the UI says muted',
        );
      },
    );
  });

  test(
    'L3b (0.12.1, the mic released on mute) leave during the republish, rejoin and mute: no capture stays open',
    () async {
      GravixEngineMicMute.debugReset(supported: () => true, setNative: (_) async => true);
      final (s, server) = await service();
      await s.setMicEnabled(true);
      await s.setCameraEnabled(true);
      final first = server.sockets.last;
      server.holdAddTrack = (ws) => !identical(ws, first);
      fullReconnect(s.room!);
      await eventually(
        () => server.sockets.last != first && adds(server.sockets.last).isNotEmpty,
        timeout: const Duration(seconds: 3),
      );
      await settle(20);
      await s.disconnect().timeout(const Duration(seconds: 12));
      server.holdAddTrack = null;
      expect(await s.connect(url: 'wss://x.example', token: 'tok', publishMic: false), isTrue);
      await s.setMicEnabled(true);
      await s.setMicEnabled(true);
      await s.setCameraEnabled(false);
      await s.setMicEnabled(false);
      await settle(5500);
      expect(GravixEngineMicMute.engaged, isFalse, reason: 'a released mute needs no module mute');
      expect(s.isMicMuted.value, isTrue);
      final mic = s.room!.localParticipant!.getTrackPublicationBySource(TrackSource.microphone)?.track;
      expect(mic?.isActive ?? false, isFalse, reason: 'a muted mic keeps no capture: nothing can reach the room');
    },
  );

  group('restart', () {
    for (final cam in [false, true]) {
      test(
        'R1 ${cam ? 'camera' : 'mic'} muted, on (its capture restarting), the app leaves: nothing stays open',
        () async {
          final (r, _, _) = await make();
          final lp = r.localParticipant!;
          Future<Object?> call(bool on) => cam ? lp.setCameraEnabled(on) : lp.setMicrophoneEnabled(on);
          await call(true);
          await call(false);
          expect(cap.open, isEmpty, reason: 'precondition: stopped by the mute');
          cap.gate = Completer<void>();
          final on = call(true).then<Object?>((v) => v, onError: (Object e) => e);
          await settle(10);
          await r.disconnect().timeout(const Duration(seconds: 5));
          cap.gate!.complete();
          cap.gate = null;
          await on.timeout(const Duration(seconds: 3));
          await settle(200);
          // ignore: avoid_print
          print('R1 result cam=$cam: open=${cap.open} pubs=${lp.trackPublications.length}');
          expect(cap.open, isEmpty, reason: 'capture open after the leave, owned by nothing');
        },
      );

      test('R2 ${cam ? 'camera' : 'mic'} on (restarting), unpublished: nothing stays open', () async {
        final (r, _, _) = await make();
        final lp = r.localParticipant!;
        Future<Object?> call(bool on) => cam ? lp.setCameraEnabled(on) : lp.setMicrophoneEnabled(on);
        final pub = await call(true);
        await call(false);
        cap.gate = Completer<void>();
        final on = call(true).then<Object?>((v) => v, onError: (Object e) => e);
        await settle(10);
        await lp.removePublishedTrack((pub! as dynamic).sid as String);
        cap.gate!.complete();
        cap.gate = null;
        await on.timeout(const Duration(seconds: 3));
        await settle(100);
        expect(cap.open, isEmpty, reason: 'capture open after the unpublish, owned by nothing');
      });
    }
  });

  group('order', () {
    for (final first in [true, false]) {
      test('O1 camera ${first ? 'on,off' : 'off,on'} in one burst behind a mic publish: the last call wins', () async {
        final (s, server) = await service();
        await s.setCameraEnabled(true);
        if (!first) await s.setCameraEnabled(false);
        server.holdAddTrack = (_) => true;
        final ws = server.sockets.last;
        final mic = s.setMicEnabled(true);
        await eventually(() => adds(ws, lk_models.TrackType.AUDIO).length == 1);
        final a = s.setCameraEnabled(first);
        final b = s.setCameraEnabled(!first);
        await settle(5);
        answerAdd(ws, adds(ws, lk_models.TrackType.AUDIO).first);
        await Future.wait([mic, a, b]).timeout(const Duration(seconds: 7));
        await settle(30);
        final t = s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)!.track as LocalTrack;
        // ignore: avoid_print
        print(
          'O1 result last=${!first}: muted=${t.muted} ui=${s.isCameraEnabled.value} wanted=${s.localParticipant!.gravixCameraWanted}',
        );
        expect(t.muted, first, reason: 'last call lost');
        expect(s.isCameraEnabled.value, !first);
      });

      test('O2 camera ${first ? 'on,off' : 'off,on'} in one burst with a mic toggle, no holds', () async {
        final (s, _) = await service();
        await s.setCameraEnabled(true);
        if (!first) await s.setCameraEnabled(false);
        final mic = s.setMicEnabled(true);
        final a = s.setCameraEnabled(first);
        final b = s.setCameraEnabled(!first);
        await Future.wait([mic, a, b]).timeout(const Duration(seconds: 7));
        await settle(30);
        final t = s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)!.track as LocalTrack;
        // ignore: avoid_print
        print('O2 result last=${!first}: muted=${t.muted} ui=${s.isCameraEnabled.value}');
        expect(t.muted, first, reason: 'last call lost');
      });

      test(
        'O3 camera ${first ? 'on,off' : 'off,on'} one burst, then the reconnect: mic republish in the queue',
        () async {
          final (s, server) = await service();
          await s.setMicEnabled(true);
          await s.setCameraEnabled(true);
          if (!first) await s.setCameraEnabled(false);
          final ws1 = server.sockets.last;
          server.holdAddTrack = (ws) => !identical(ws, ws1);
          fullReconnect(s.room!);
          await eventually(
            () => server.sockets.last != ws1 && adds(server.sockets.last).isNotEmpty,
            timeout: const Duration(seconds: 3),
          );
          final ws2 = server.sockets.last;
          final a = s.setCameraEnabled(first);
          final b = s.setCameraEnabled(!first);
          await settle(5);
          server.holdAddTrack = null;
          for (final q in adds(ws2)) {
            answerAdd(ws2, q);
          }
          await Future.wait([a, b]).timeout(const Duration(seconds: 7));
          await settle(50);
          final t = s.localParticipant!.getTrackPublicationBySource(TrackSource.camera)!.track as LocalTrack;
          // ignore: avoid_print
          print('O3 result last=${!first}: muted=${t.muted} ui=${s.isCameraEnabled.value}');
          expect(t.muted, first, reason: 'last call lost');
        },
      );
    }
  });

  group('two', () {
    test(
      'O4 service: camera off; reconnect; mic on (capture slow) then camera on queued behind it; the republish starts: one camera, and off turns it off',
      () async {
        final (s, server) = await service();
        await s.setCameraEnabled(true);
        await s.setCameraEnabled(false);
        final lp = s.localParticipant!;
        final ws1 = server.sockets.last;
        final hold = Completer<void>();
        server.onDial = (_) => hold.future; // the new session's dial takes a moment
        fullReconnect(s.room!);
        await settle(10);
        expect(lp.gravixRepublishPending(TrackSource.camera), isFalse);
        cap.gate = Completer<void>();
        final mic = s.setMicEnabled(true);
        await settle(5);
        final on = s.setCameraEnabled(true); // the queue is busy with the mic's capture
        await settle(5);
        hold.complete();
        await eventually(
          () => server.sockets.last != ws1 && lp.gravixRepublishPending(TrackSource.camera),
          timeout: const Duration(seconds: 3),
        );
        cap.gate!.complete();
        cap.gate = null;
        await Future.wait([mic, on]).timeout(const Duration(seconds: 7));
        await settle(100);
        final cams = lp.videoTrackPublications;
        // ignore: avoid_print
        print(
          'O4 result: cameras=${cams.length} muted=${cams.map((c) => c.track!.muted).toList()} ui=${s.isCameraEnabled.value} adds=${adds(server.sockets.last, lk_models.TrackType.VIDEO).map((a) => a.muted).toList()} open=${cap.open}',
        );
        await s.setCameraEnabled(false);
        await settle(50);
        // ignore: avoid_print
        print(
          'O4 result: after off muted=${lp.videoTrackPublications.map((c) => c.track!.muted).toList()} ui=${s.isCameraEnabled.value}',
        );
        expect(cams, hasLength(1), reason: 'two cameras');
        expect(
          lp.videoTrackPublications.every((c) => c.track!.muted),
          isTrue,
          reason: 'a camera stays live after the off',
        );
      },
    );
  });

  group('hang2', () {
    test('F2b service: live mic, the socket drops during its republish: heard, or the UI says off', () async {
      final (s, server) = await service();
      await s.setMicEnabled(true);
      final first = server.sockets.last;
      FakeWs? second;
      server.holdAddTrack = (ws) {
        if (identical(ws, first)) return false;
        second ??= ws;
        return identical(ws, second);
      };
      fullReconnect(s.room!);
      await eventually(
        () => server.sockets.last != first && adds(server.sockets.last).length == 1,
        timeout: const Duration(seconds: 3),
      );
      await second!.serverClose();
      final w = Stopwatch()..start();
      await eventually(
        () => s.localParticipant!.getTrackPublicationBySource(TrackSource.microphone) != null || s.isMicMuted.value,
        timeout: const Duration(seconds: 12),
      );
      final lp = s.localParticipant!;
      final p = lp.getTrackPublicationBySource(TrackSource.microphone);
      // ignore: avoid_print
      print(
        'F2b result: after ${w.elapsedMilliseconds} ms ui=${s.isMicMuted.value} pub=$p muted=${(p?.track)?.muted} open=${cap.open}',
      );
      await s.setMicEnabled(true).timeout(const Duration(seconds: 7));
      await settle(50);
      final q = lp.getTrackPublicationBySource(TrackSource.microphone);
      // ignore: avoid_print
      print(
        'F2b result: tap on: ui=${s.isMicMuted.value} pub=$q muted=${(q?.track)?.muted} active=${q?.track?.isActive}',
      );
      expect((q?.track)?.muted, isFalse);
    });
  });

  // 2026-11-30 (open item: the join-muted and rejoin republish paths were tested only for the
  // swap). WebRTC starts recording a new send stream ~300 ms AFTER its publish returned (Redmi
  // runs 12/13, 2026-11-28) and closes the recorder only on a stream mute CHANGE: a mute made
  // before that start leaves the OS recorder open. This fake engine starts recording 100 ms
  // after the AddTrack is answered and stops only on an enable(true) -> enable(false) toggle of
  // the mic's native track made after that start.
  group('muted publish: the recorder closes after the engine starts it', () {
    DateTime? startAt;
    late List<bool> engineMutes;
    setUp(() {
      startAt = null;
      engineMutes = [];
      GravixEngineMicMute.debugReset(
        supported: () => true,
        setNative: (m) async {
          engineMutes.add(m);
          return true;
        },
      );
      LocalAudioTrack.gravixRecorderState = () async {
        final at = startAt;
        if (at == null || DateTime.now().isBefore(at)) {
          return {'nativeStart': false, 'clientStart': false, 'thread': false, 'recording': false};
        }
        // a stream mute CHANGE after the start stops it: enabled at the start (or enabled again
        // after it: a toggle, or a new capture attached), then disabled. A send stream with no
        // track (a detached republish) starts it too, muted, and makes no change by itself.
        final events = [
          for (final e in cap.enables)
            if (e.$1.startsWith('a-')) (e.$3, e.$2),
          for (final t in cap.audioOpens) (t, true),
        ]..sort((a, b) => a.$1.compareTo(b.$1));
        var on = true;
        for (final e in events) {
          if (e.$1.isBefore(at)) on = e.$2;
        }
        var closed = false;
        for (final e in events) {
          if (e.$1.isBefore(at)) continue;
          if (on && !e.$2) closed = true;
          on = e.$2;
        }
        final rec = !closed;
        return {'nativeStart': rec, 'clientStart': false, 'thread': rec, 'recording': rec};
      };
    });
    tearDown(() => LocalAudioTrack.gravixRecorderState = Native.recorderNativeState);

    void landed(FakeWs ws) {
      answerAdd(ws, adds(ws, lk_models.TrackType.AUDIO).last);
      startAt = DateTime.now().add(const Duration(milliseconds: 100));
    }

    Future<bool> recorderOpen() async => (await LocalAudioTrack.gravixRecorderState())!['nativeStart']!;

    test('M1 mic turned off while its first publish is out (landed unmuted, muted on landing)', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      final ws = server.sockets.last;
      server.holdAddTrack = (_) => true;
      final on = lp.setMicrophoneEnabled(true).then<Object?>((v) => v, onError: (Object e) => e);
      expect(await eventually(() => adds(ws, lk_models.TrackType.AUDIO).isNotEmpty), isTrue);
      final off = lp.setMicrophoneEnabled(false).then<Object?>((v) => v, onError: (Object e) => e);
      await settle(20);
      landed(ws);
      await on.timeout(const Duration(seconds: 5));
      await off.timeout(const Duration(seconds: 5));
      await settle(400);
      final pub = lp.getTrackPublicationBySource(TrackSource.microphone)!;
      expect(pub.track!.muted, isTrue);
      expect(pub.track!.isActive, isFalse, reason: 'a muted mic keeps no capture');
      expect(await recorderOpen(), isFalse, reason: 'muted before the engine started: recorder left open');
      expect(engineMutes, [true, false], reason: 'the toggle runs with the PCM zeroed');
    });

    test('M1b the app mutes right after its publish returned (join, then mute): closed', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      final ws = server.sockets.last;
      server.holdAddTrack = (_) => true;
      final on = lp.setMicrophoneEnabled(true);
      expect(await eventually(() => adds(ws, lk_models.TrackType.AUDIO).isNotEmpty), isTrue);
      landed(ws);
      await on.timeout(const Duration(seconds: 5));
      await lp.setMicrophoneEnabled(false);
      await settle(300);
      expect(await recorderOpen(), isFalse);
      expect(lp.getTrackPublicationBySource(TrackSource.microphone)!.track!.isActive, isFalse);
    });

    test('M1c a mute long after the publish: the plain mute (no engine mute, no toggle)', () async {
      LocalAudioTrack.gravixRecentPublishWindow = const Duration(milliseconds: 50);
      addTearDown(() => LocalAudioTrack.gravixRecentPublishWindow = const Duration(seconds: 2));
      final (r, _, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      await settle(100);
      cap.enables.clear();
      await lp.setMicrophoneEnabled(false);
      expect(engineMutes, isEmpty);
      expect([for (final e in cap.enables) e.$2], [false]);
    });

    test('M1d rollback (gravixCloseAfterRecentPublish false): the plain mute right after a publish', () async {
      LocalAudioTrack.gravixCloseAfterRecentPublish = false;
      addTearDown(() => LocalAudioTrack.gravixCloseAfterRecentPublish = true);
      final (r, _, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      cap.enables.clear();
      await lp.setMicrophoneEnabled(false);
      expect(engineMutes, isEmpty);
      expect([for (final e in cap.enables) e.$2], [false]);
    });

    test('M1e a mute after the engine already started (inside the window): the plain mute, fast', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      final ws = server.sockets.last;
      server.holdAddTrack = (_) => true;
      final on = lp.setMicrophoneEnabled(true);
      expect(await eventually(() => adds(ws, lk_models.TrackType.AUDIO).isNotEmpty), isTrue);
      landed(ws);
      await on.timeout(const Duration(seconds: 5));
      await settle(300); // the engine started recording
      expect(await recorderOpen(), isTrue);
      cap.enables.clear();
      final w = Stopwatch()..start();
      await lp.setMicrophoneEnabled(false);
      expect(w.elapsedMilliseconds, lessThan(500), reason: 'no wait for a start that already came');
      expect(engineMutes, isEmpty);
      expect([for (final e in cap.enables) e.$2], [false], reason: 'no reopening toggle');
      expect(await recorderOpen(), isFalse);
    });

    test('M1f unmuted while the close waits for the engine: the mic stays live', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      final ws = server.sockets.last;
      server.holdAddTrack = (_) => true;
      final on = lp.setMicrophoneEnabled(true);
      expect(await eventually(() => adds(ws, lk_models.TrackType.AUDIO).isNotEmpty), isTrue);
      answerAdd(ws, adds(ws, lk_models.TrackType.AUDIO).last);
      startAt = DateTime.now().add(const Duration(seconds: 1)); // a slow engine start
      await on.timeout(const Duration(seconds: 5));
      final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track! as LocalAudioTrack;
      final muting = track.mute(stopOnMute: true);
      await settle(100);
      expect(track.muted, isTrue);
      await track.unmute(stopOnMute: true);
      await muting.timeout(const Duration(seconds: 5));
      await settle(50);
      expect(track.muted, isFalse);
      expect(track.isActive, isTrue, reason: 'the close stopped an unmuted mic');
      expect(track.mediaStreamTrack.enabled, isTrue, reason: 'the close disabled an unmuted mic');
    });

    test('M2 mic turned off during its rejoin republish (closes when it lands)', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      final first = server.sockets.last;
      server.holdAddTrack = (ws) => !identical(ws, first) && adds(ws).length == 1;
      fullReconnect(r);
      await eventually(
        () => server.sockets.last != first && adds(server.sockets.last).length == 1,
        timeout: const Duration(seconds: 3),
      );
      final second = server.sockets.last;
      await lp.setMicrophoneEnabled(false);
      startAt = null;
      landed(second);
      await settle(1200);
      final pub = lp.getTrackPublicationBySource(TrackSource.microphone)!;
      expect(pub.track!.muted, isTrue);
      expect(pub.track!.isActive, isFalse);
      expect(await recorderOpen(), isFalse, reason: 'republished, muted before the engine start: left open');
    });

    // device 2026-11-30 (Infinix, 3/3): a send stream with no track (the detached republish of a
    // mic muted with its capture released) starts WebRTC's recording too, and nothing changes its
    // mute afterwards: the OS recorder stayed open the whole muted phase. It is closed the 0.12.2
    // way once the republish landed (a capture opened under the module mute for the toggle).
    Future<void> detachedRejoin({required bool muteInFlight}) async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      if (!muteInFlight) await lp.setMicrophoneEnabled(false);
      final first = server.sockets.last;
      final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track! as LocalAudioTrack;
      final dial = Completer<void>();
      server.onDial = (_) => dial.future;
      fullReconnect(r);
      await settle(30);
      // the device sequence: the mute while the rejoin is still dialling
      if (muteInFlight) await lp.setMicrophoneEnabled(false);
      expect(track.isActive, isFalse, reason: 'precondition: the mute released the capture');
      server.holdAddTrack = (ws) => !identical(ws, first);
      server.onDial = null;
      dial.complete();
      expect(
        await eventually(
          () => server.sockets.last != first && adds(server.sockets.last, lk_models.TrackType.AUDIO).isNotEmpty,
          timeout: const Duration(seconds: 3),
        ),
        isTrue,
      );
      final second = server.sockets.last;
      expect(adds(second, lk_models.TrackType.AUDIO).last.muted, isTrue);
      startAt = null;
      landed(second);
      await settle(1500);
      final pub = lp.getTrackPublicationBySource(TrackSource.microphone)!;
      expect(pub.track!.muted, isTrue);
      expect(pub.track!.isActive, isFalse, reason: 'a muted mic keeps no capture');
      expect(await recorderOpen(), isFalse, reason: 'the detached republish left the recorder open');
      expect(engineMutes.where((m) => m), isNotEmpty, reason: 'the toggle runs with the PCM zeroed');
      expect(GravixEngineMicMute.engaged, isFalse);
    }

    test('M3 a mic muted before the rejoin (no capture): the recorder its republish starts is closed', () async {
      await detachedRejoin(muteInFlight: false);
    });

    test('M4 mic turned off while the rejoin is in flight (device sequence): closed after the republish', () async {
      await detachedRejoin(muteInFlight: true);
    });

    test('M4c unmuted while the detached close restarts the capture: one microphone, unmuted', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      await lp.setMicrophoneEnabled(false);
      final first = server.sockets.last;
      final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track! as LocalAudioTrack;
      server.holdAddTrack = (ws) => !identical(ws, first);
      fullReconnect(r);
      expect(
        await eventually(
          () => server.sockets.last != first && adds(server.sockets.last, lk_models.TrackType.AUDIO).isNotEmpty,
          timeout: const Duration(seconds: 3),
        ),
        isTrue,
      );
      final opened = cap.n;
      cap.gate = Completer<void>(); // the close's capture opens slowly
      startAt = null;
      landed(server.sockets.last);
      expect(await eventually(() => cap.n > opened, timeout: const Duration(seconds: 3)), isTrue);
      final on = lp.setMicrophoneEnabled(true);
      await settle(20);
      cap.gate!.complete();
      cap.gate = null;
      await on.timeout(const Duration(seconds: 8));
      await settle(300);
      expect(track.muted, isFalse);
      expect(track.isActive, isTrue);
      expect(cap.open.where((id) => id.startsWith('a-')).length, 1, reason: 'an orphaned microphone');
    });

    test('M4b rollback (gravixCloseDetachedRepublish false): no capture is opened for it', () async {
      LocalAudioTrack.gravixCloseDetachedRepublish = false;
      addTearDown(() => LocalAudioTrack.gravixCloseDetachedRepublish = true);
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      await lp.setMicrophoneEnabled(false);
      final first = server.sockets.last;
      final opened = cap.n;
      fullReconnect(r);
      expect(await eventually(() => server.sockets.last != first && adds(server.sockets.last).isNotEmpty), isTrue);
      await settle(400);
      expect(cap.n, opened);
    });
  });

  // device 2026-11-30: sendSimulateScenario(fullReconnect / signalReconnect) closed the socket with
  // its generation already bumped (no "disconnected" event, 0.4.10), so nothing ever reconnected
  // and the room stayed disconnected.
  group('simulate scenarios', () {
    for (final full in [true, false]) {
      test('${full ? 'fullReconnect' : 'signalReconnect'} reconnects', () async {
        final (r, server, _) = await make();
        final first = server.sockets.last;
        await r.sendSimulateScenario(fullReconnect: full ? true : null, signalReconnect: full ? null : true);
        expect(
          await eventually(() => server.sockets.last != first, timeout: const Duration(seconds: 5)),
          isTrue,
          reason: 'no new signal connection',
        );
        expect(
          await eventually(() => r.connectionState == ConnectionState.connected, timeout: const Duration(seconds: 5)),
          isTrue,
        );
      });
    }
  });

  group('direct', () {
    test('D1 on queued while the publication existed, then the republish moved it: one microphone', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      await lp.setMicrophoneEnabled(false); // stops the capture
      final first = server.sockets.last;
      server.holdAddTrack = (ws) => !identical(ws, first) && adds(ws).length == 1;
      cap.gate = Completer<void>();
      final a = lp.setMicrophoneEnabled(true); // restarts the capture, in the queue
      await settle(5);
      final c = lp.setMicrophoneEnabled(true); // a second on, queued behind it
      await settle(5);
      fullReconnect(r);
      await eventually(
        () => server.sockets.last != first && lp.gravixRepublishPending(TrackSource.microphone),
        timeout: const Duration(seconds: 3),
      );
      cap.gate!.complete();
      cap.gate = null;
      await settle(50);
      final second = server.sockets.last;
      for (final add in adds(second)) {
        answerAdd(second, add);
      }
      await Future.wait([a, c]).timeout(const Duration(seconds: 4));
      for (var i = 0; i < 5; i++) {
        await settle(30);
      }
      for (final add in adds(second)) {
        answerAdd(second, add);
      }
      await settle(100);
      expect(lp.audioTrackPublications, hasLength(1), reason: 'two microphones published');
    });

    test('D2 off, on, off, the reconnect during the on: ends off', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      final mic = (await lp.setMicrophoneEnabled(true))!.track!;
      final first = server.sockets.last;
      server.holdAddTrack = (ws) => !identical(ws, first);
      cap.gate = Completer<void>();
      final a = lp.setMicrophoneEnabled(false);
      final b = lp.setMicrophoneEnabled(true); // restart waits for the gate
      final c = lp.setMicrophoneEnabled(false); // queued behind it
      await a;
      await settle(5);
      fullReconnect(r);
      await eventually(
        () => server.sockets.last != first && lp.gravixRepublishPending(TrackSource.microphone),
        timeout: const Duration(seconds: 3),
      );
      cap.gate!.complete();
      cap.gate = null;
      await Future.wait([b, c]).timeout(const Duration(seconds: 3));
      await settle(50);
      final second = server.sockets.last;
      for (final add in adds(second)) {
        answerAdd(second, add);
      }
      await settle(150);
      expect(lp.gravixMicWanted, isFalse);
      final now = lp.getTrackPublicationBySource(TrackSource.microphone);
      expect(identical(now?.track, mic) || now == null, isTrue);
      expect(mic.muted, isTrue, reason: 'last call off, track live');
      expect(adds(second).last.muted, isTrue, reason: 'last call off, AddTrack live');
    });

    test('D3 off (default options) during its own republish, then on with stopOnMute false: heard', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      await lp.setMicrophoneEnabled(true);
      final first = server.sockets.last;
      server.holdAddTrack = (ws) => !identical(ws, first) && adds(ws).length == 1;
      fullReconnect(r);
      await eventually(
        () => server.sockets.last != first && adds(server.sockets.last).length == 1,
        timeout: const Duration(seconds: 3),
      );
      final second = server.sockets.last;
      await lp.setMicrophoneEnabled(false);
      answerAdd(second, adds(second).first);
      await settle(100);
      final pub = lp.getTrackPublicationBySource(TrackSource.microphone)!;
      expect(pub.track!.isActive, isFalse, reason: 'precondition: closed when it landed');
      await lp.setMicrophoneEnabled(
        true,
        audioCaptureOptions: const AudioCaptureOptions(stopAudioCaptureOnMute: false),
      );
      await settle(30);
      expect(pub.track!.muted, isFalse);
      expect(pub.track!.isActive, isTrue, reason: 'on, but no capture: silent');
    });

    test('D4 screen on from an audio-only region, off during the move: no share goes out', () async {
      final (r, server, _) = await make(url: 'wss://doh1.example', audioOnly: true);
      final lp = r.localParticipant!;
      final on = lp.setScreenShareEnabled(true);
      await eventually(() => r.gravixMediaMoveUnderWay, timeout: const Duration(seconds: 2));
      await lp.setScreenShareEnabled(false);
      await on.timeout(const Duration(seconds: 5));
      await settle(100);
      expect(
        lp.getTrackPublicationBySource(TrackSource.screenShareVideo),
        isNull,
        reason: 'screen published after the stop',
      );
      expect(server.sockets.last.sent.where((q) => q.hasAddTrack()), isEmpty);
      expect(cap.open, isEmpty);
    });

    test('D5 app\'s own camera on from an audio-only region, off during the move: not live', () async {
      final (r, server, _) = await make(url: 'wss://doh1.example', audioOnly: true);
      final lp = r.localParticipant!;
      final m = FakeMediaTrack('own-1', kind: 'video');
      final own = LocalVideoTrack(
        TrackSource.camera,
        FakeMediaStream([m], id: 'own-st'),
        m,
        const CameraCaptureOptions(params: VideoParametersPresets.h540_169),
      );
      final on = lp.publishVideoTrack(own);
      await eventually(() => r.gravixMediaMoveUnderWay, timeout: const Duration(seconds: 2));
      await lp.setCameraEnabled(false);
      await on.timeout(const Duration(seconds: 5)).then<void>((_) {}, onError: (Object _) {});
      await settle(100);
      final p = lp.getTrackPublicationBySource(TrackSource.camera);
      expect(
        p == null || (p.track as LocalTrack).muted,
        isTrue,
        reason: 'own camera LIVE after setCameraEnabled(false)',
      );
      expect(server.sockets.isNotEmpty, isTrue);
    });

    test('D6 leave while the mic AddTrack is out: capture closed promptly', () async {
      final (r, server, _) = await make();
      final lp = r.localParticipant!;
      server.holdAddTrack = (_) => true;
      final on = lp.setMicrophoneEnabled(true).then<void>((_) {}, onError: (Object _) {});
      await eventually(() => adds(server.sockets.last).length == 1);
      await r.disconnect().timeout(const Duration(seconds: 5));
      await settle(100);
      // ignore: avoid_print
      print('D6 result: 100 ms after the leave open=${cap.open}');
      final w = Stopwatch()..start();
      await on.timeout(const Duration(seconds: 12));
      // ignore: avoid_print
      print('D6 result: on ended ${w.elapsedMilliseconds} ms later, open=${cap.open}');
      expect(cap.open, isEmpty, reason: 'still open when the on call ended');
      expect(lp.trackPublications, isEmpty);
    });

    test('D7 leave while the transceiver is being added: nothing stands afterwards, next room clean', () async {
      final (r, server, pcs) = await make();
      final lp = r.localParticipant!;
      final gate = Completer<void>();
      final pc = pcs.camPublisher as GPc;
      pc.gateAdd = gate.future;
      final on = lp.setMicrophoneEnabled(true).then<void>((_) {}, onError: (Object _) {});
      await eventually(() => adds(server.sockets.last).length == 1);
      await settle(20);
      await r.disconnect().timeout(const Duration(seconds: 5));
      gate.complete();
      await on.timeout(const Duration(seconds: 12));
      await settle(100);
      // ignore: avoid_print
      print('D7 result: open=${cap.open} pubs=${lp.trackPublications.length}');
      expect(cap.open, isEmpty, reason: 'mic capture open after the leave');
      expect(lp.trackPublications, isEmpty, reason: 'a publication stands after the leave');
    });

    test('N4 a service leave does not wait for a publish holding the queue', () async {
      final (s, server) = await service();
      server.holdAddTrack = (_) => true;
      final ws = server.sockets.last;
      unawaited(s.setMicEnabled(true));
      await eventually(() => adds(ws).length == 1);
      final w = Stopwatch()..start();
      await s.disconnect().timeout(const Duration(seconds: 4));
      expect(w.elapsedMilliseconds, lessThan(1500), reason: 'behind the 5 s AddTrack deadline');
    });

    test('N14 a leave turns the camera flag off with the capture still opening', () async {
      final (s, _) = await service();
      await s.setCameraEnabled(true);
      await s.disconnect();
      expect(s.isCameraEnabled.value, isFalse);
    });

    test('D2 a resume\'s SyncState does not unsubscribe a track not delivered yet', () async {
      final others = [
        lk_models.ParticipantInfo(
          sid: 'PA_host',
          identity: 'host',
          state: lk_models.ParticipantInfo_State.ACTIVE,
          tracks: [
            lk_models.TrackInfo(
              sid: 'TR_undelivered',
              type: lk_models.TrackType.AUDIO,
              source: lk_models.TrackSource.MICROPHONE,
            ),
          ],
        ),
      ];
      final server = FakeSignalServer()
        ..joinResponse = ((_) => fakeJoinResponse(others: others))
        ..answerOffers = true;
      final pcs = GFac();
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
      await r.connect(
        'wss://x.example',
        'tok',
        connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0),
      );
      await r.engine.handleReconnect(ClientDisconnectReason.signal);
      expect(
        await eventually(
          () => server.sockets.last.sent.any((q) => q.hasSyncState()),
          timeout: const Duration(seconds: 4),
        ),
        isTrue,
      );
      final sync = server.sockets.last.sent.firstWhere((q) => q.hasSyncState()).syncState;
      expect(sync.subscription.trackSids, isEmpty);
    });

    test('D1 refused track: a newer subscribe() that took it is not silenced', () async {
      final others = [
        lk_models.ParticipantInfo(
          sid: 'PA_host',
          identity: 'host',
          state: lk_models.ParticipantInfo_State.ACTIVE,
          tracks: [
            lk_models.TrackInfo(sid: 'TR_m', type: lk_models.TrackType.AUDIO, source: lk_models.TrackSource.MICROPHONE),
          ],
        ),
      ];
      final server = FakeSignalServer()
        ..joinResponse = ((_) => fakeJoinResponse(others: others))
        ..answerOffers = true;
      final pcs = GFac();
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
      await r.connect(
        'wss://x.example',
        'tok',
        connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0),
      );
      final pub = r.remoteParticipants['host']!.trackPublications['TR_m']!;
      await pub.unsubscribe();
      final t = FakeMediaTrack('TR_m', kind: 'audio');
      final refused = pub.gravixRefusesTrack(t); // the gate is shut: the write waits
      expect(refused, isTrue);
      await pub.subscribe();
      await settle(20);
      expect(t.enabled, isTrue);
    });

    test('beauty on, off, on overlapping: one live camera, not closed by the stale calls', () async {
      final fx = Effect()..openGate = Completer<void>();
      final (s, server) = await service(effect: fx);
      final ws = server.sockets.last;
      final a = s.setCameraEnabled(true);
      await settle(20);
      expect(fx.opened, 1);
      final b = s.setCameraEnabled(false);
      final c = s.setCameraEnabled(true);
      await settle(10);
      final gate = fx.openGate!;
      fx.openGate = null;
      gate.complete();
      await Future.wait([a, b, c]).timeout(const Duration(seconds: 4));
      await settle(100);
      final lp = s.localParticipant!;
      expect(lp.videoTrackPublications, hasLength(1));
      expect(lp.videoTrackPublications.single.track!.muted, isFalse);
      expect(s.isCameraEnabled.value, isTrue);
      expect(lp.gravixCameraWanted, isTrue);
      expect(fx.tracks.last.stopped, isFalse, reason: 'a stale call closed the newer camera');
      expect(adds(ws, lk_models.TrackType.VIDEO).where((a) => !a.muted), hasLength(1));
    });

    test('still: beauty: an older on failing does not clear a newer on', () async {
      final fx = _FailsFirst();
      final (s, _) = await service(effect: fx);
      final gate = fx.gate;
      final a = s.setCameraEnabled(true);
      await settle(10);
      final c = s.setCameraEnabled(true);
      await settle(10);
      gate.complete();
      await Future.wait([a, c]).timeout(const Duration(seconds: 4));
      await settle(50);
      expect(s.localParticipant!.gravixCameraWanted, isTrue);
      expect(s.localParticipant!.videoTrackPublications, hasLength(1));
      expect(s.isCameraEnabled.value, isTrue);
    });

    test('early mic: off then on during the close of the early capture: on, and published', () async {
      cap.gate = Completer<void>();
      final closing = Completer<void>();
      final server = FakeSignalServer()
        ..joinResponse = ((_) => fakeJoinResponse())
        ..answerOffers = true
        ..answerMetadata = true;
      final pcs = FakeCamPcFactory();
      autoConnectPcs(pcs);
      final s = GravixRoomService(
        reconnectPolicy: FastPolicy(),
        createRoom: (options) => Room(
          engine: Engine(
            connectOptions: ConnectOptions(timeouts: fastTimeouts()),
            roomOptions: options,
            signalClient: SignalClient(server.connect),
            peerConnectionCreate: pcs.create,
          ),
          roomOptions: options,
        ),
        connectRoom: (room, u, token) =>
            room.connect(u, token, connectOptions: ConnectOptions(timeouts: fastTimeouts(), joinRetries: 0)),
      );
      addTearDown(() async {
        try {
          await s.disconnect().timeout(const Duration(seconds: 3));
        } catch (_) {}
      });
      final join = s.connect(url: 'wss://x.example', token: 'tok', publishMic: true, earlyMicTrack: true);
      await eventually(
        () => server.sockets.isNotEmpty && s.localParticipant != null,
        timeout: const Duration(seconds: 2),
      );
      await settle(50);
      unawaited(s.setMicEnabled(false));
      await settle(5);
      cap.closeGate = closing.future;
      cap.gate!.complete();
      await settle(30); // the worker closes the early capture: it waits here
      unawaited(s.setMicEnabled(true));
      await settle(5);
      cap.closeGate = null;
      closing.complete();
      await join.timeout(const Duration(seconds: 4));
      await eventually(() => s.localParticipant!.getTrackPublicationBySource(TrackSource.microphone) != null);
      await settle(50);
      expect(s.isMicMuted.value, isFalse);
      final p = s.localParticipant!.getTrackPublicationBySource(TrackSource.microphone);
      expect(p, isNotNull, reason: 'UI on with no publication');
      expect(p!.track!.muted, isFalse);
    });

    for (final raceOn in [true]) {
      test('mic swap: muted before it, on during its gap: one mic, unmuted ($raceOn)', () async {
        final (s, _) = await service();
        await s.setMicEnabled(true);
        await s.setMicEnabled(false);
        final lp = s.localParticipant!;
        final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalAudioTrack;
        final gap = Completer<void>();
        final swap = gravixRepublishMic(
          lp,
          track,
          wanted: const AudioPublishOptions(red: true),
          fallback: const AudioPublishOptions(),
          unpublish: (sid) async {
            await lp.gravixPublicationLost(sid);
            await gap.future;
          },
        );
        await settle(30);
        cap.gate = Completer<void>(); // the on's own capture, if it opens one, lands after the swap
        final on = s.setMicEnabled(true);
        await settle(10);
        gap.complete();
        await swap.timeout(const Duration(seconds: 3));
        cap.gate!.complete();
        cap.gate = null;
        await on.timeout(const Duration(seconds: 3));
        await settle(50);
        expect(lp.audioTrackPublications, hasLength(1), reason: 'two microphones');
        expect(lp.getTrackPublicationBySource(TrackSource.microphone)!.track!.muted, isFalse, reason: 'on, silent');
        expect(s.isMicMuted.value, isFalse);
      });
    }

    test('mic swap, plain mute with no engine (iOS shape): the new capture is off from its start', () async {
      final (s, _) = await service();
      await s.setMicEnabled(true);
      await s.setMicEnabled(false);
      final lp = s.localParticipant!;
      final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalAudioTrack;
      final m = FakeMediaTrack('swap-new');
      final (fresh, _) = await gravixRepublishMic(
        lp,
        track,
        wanted: const AudioPublishOptions(red: true),
        fallback: const AudioPublishOptions(),
        createTrack: (o) async => LocalAudioTrack(TrackSource.microphone, FakeMediaStream([m], id: 'swap-st'), m, o),
      ).timeout(const Duration(seconds: 3));
      expect(fresh, isNotNull);
      expect(fresh!.muted, isTrue);
      expect(m.enabled, isFalse, reason: 'muted on the wire, capture enabled');
    });

    Future<(LocalAudioTrack?, FakeMediaTrack)> swapMuted({bool muteReleasesMic = false, void Function()? muted}) async {
      final (s, _) = await service(muteReleasesMic: muteReleasesMic);
      await s.setMicEnabled(true);
      await s.setMicEnabled(false);
      muted?.call();
      final lp = s.localParticipant!;
      final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalAudioTrack;
      final m = FakeMediaTrack('swap-new');
      final (fresh, _) = await gravixRepublishMic(
        lp,
        track,
        wanted: const AudioPublishOptions(red: true),
        fallback: const AudioPublishOptions(),
        createTrack: (o) async => LocalAudioTrack(TrackSource.microphone, FakeMediaStream([m], id: 'swap-st'), m, o),
      ).timeout(const Duration(seconds: 3));
      return (fresh, m);
    }

    test(
      'mic swap with a voice-only mute (room music, mute held): the new capture stays enabled, so the music goes out',
      () async {
        GravixEngineMicMute.debugReset(supported: () => true, setNative: (_) async => true);
        addTearDown(GravixEngineMicMute.debugReset);
        GravixMusicVoiceMute.predicate = (_) => true;
        addTearDown(() => GravixMusicVoiceMute.predicate = null);
        final (fresh, m) = await swapMuted();
        expect(fresh!.voiceOnlyMuted, isTrue);
        expect(m.enabled, isTrue, reason: 'disabled: the music is zeroed with the voice');
      },
    );

    test(
      '0.12.1 mic swap of a mic released on mute (music start / stop): the new capture closes once published',
      () async {
        final native = <bool>[];
        GravixEngineMicMute.debugReset(
          supported: () => true,
          setNative: (mute) async {
            native.add(mute);
            return true;
          },
        );
        addTearDown(GravixEngineMicMute.debugReset);
        GravixMusicVoiceMute.predicate = (_) => true;
        addTearDown(() => GravixMusicVoiceMute.predicate = null);
        // (2026-11-30: the setup's own mute, right after its publish, closes the recorder the
        // same way; only the swap's toggles count here)
        final (fresh, m) = await swapMuted(muteReleasesMic: true, muted: native.clear);
        expect(fresh!.muted, isTrue);
        expect(fresh.voiceOnlyMuted, isFalse, reason: 'no capture is kept for the music');
        expect(GravixEngineMicMute.engaged, isFalse, reason: 'no module mute: there is no capture to zero');
        expect(fresh.isActive, isFalse, reason: 'the swap opened a capture for the publish; a muted mic keeps none');
        expect(m.enabled, isFalse);
        // 0.12.2 (Tuki QA 2026-11-28): WebRTC closes the Android recorder only on a stream mute
        // CHANGE; published muted, the stream is unmuted and muted again, under the module mute
        expect(m.enabledLog.length, greaterThanOrEqualTo(2));
        expect(m.enabledLog.sublist(m.enabledLog.length - 2), [
          true,
          false,
        ], reason: 'no mute change: recorder left open');
        expect(native, [true, false], reason: 'the toggle runs with the PCM zeroed, then the module mute is let go');
      },
    );

    test(
      '0.12.2 mic swap released on mute: the close waits for the engine start that comes after the publish',
      () async {
        GravixEngineMicMute.debugReset(supported: () => true, setNative: (_) async => true);
        addTearDown(GravixEngineMicMute.debugReset);
        GravixMusicVoiceMute.predicate = (_) => true;
        addTearDown(() => GravixMusicVoiceMute.predicate = null);
        // device 2026-11-28: WebRTC starts recording ~300 ms after the publish returned;
        // a toggle before that start leaves the recorder open
        FakeMediaTrack? m;
        int? logAtStart;
        final timer = Timer(const Duration(milliseconds: 150), () => logAtStart = m?.enabledLog.length ?? 0);
        addTearDown(timer.cancel);
        LocalAudioTrack.gravixRecorderState = () async {
          final at = logAtStart;
          final recording = at != null && (m?.enabledLog.length ?? 0) < at + 2;
          return {'nativeStart': recording, 'clientStart': false, 'thread': recording, 'recording': recording};
        };
        addTearDown(() => LocalAudioTrack.gravixRecorderState = Native.recorderNativeState);
        final (s, _) = await service(muteReleasesMic: true);
        await s.setMicEnabled(true);
        await s.setMicEnabled(false);
        final lp = s.localParticipant!;
        final track = lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalAudioTrack;
        m = FakeMediaTrack('swap-late');
        final (fresh, _) = await gravixRepublishMic(
          lp,
          track,
          wanted: const AudioPublishOptions(red: true),
          fallback: const AudioPublishOptions(),
          createTrack: (o) async {
            final t = m!;
            return LocalAudioTrack(TrackSource.microphone, FakeMediaStream([t], id: 'swap-late-st'), t, o);
          },
        ).timeout(const Duration(seconds: 5));
        expect(fresh!.muted, isTrue);
        expect(fresh.isActive, isFalse);
        expect(logAtStart, isNotNull);
        expect(m.enabledLog.length, greaterThanOrEqualTo(logAtStart! + 2), reason: 'toggled before the engine start');
        expect((await LocalAudioTrack.gravixRecorderState())!['nativeStart'], isFalse, reason: 'recorder left open');
      },
    );

    test('mic swap with an engine mute: the new capture stays enabled, and a later music start carries', () async {
      GravixEngineMicMute.debugReset(supported: () => true, setNative: (_) async => true);
      addTearDown(GravixEngineMicMute.debugReset);
      final (fresh, m) = await swapMuted();
      expect(fresh!.muted, isTrue);
      expect(GravixEngineMicMute.engaged, isTrue);
      expect(m.enabled, isTrue, reason: 'an engine mute lives on an enabled capture');
      expect(await fresh.enterMusicVoiceMute(), isTrue);
      expect(m.enabled, isTrue, reason: 'music started later would be silent');
    });

    test('a mic the app unpublished is not wanted any more, as a camera', () async {
      final (r, _, _) = await make();
      final lp = r.localParticipant!;
      final pub = await lp.setMicrophoneEnabled(true);
      await lp.removePublishedTrack(pub!.sid);
      expect(lp.gravixMicWanted, isFalse);
    });
  });
}

/// A camera effect whose first open fails once [gate] completes.
class _FailsFirst extends Effect {
  final gate = Completer<void>();
  var first = true;
  @override
  Future<LocalVideoTrack> openCamera(CameraCaptureOptions options) async {
    if (first) {
      first = false;
      opened++;
      await gate.future;
      throw StateError('camera busy');
    }
    return super.openCamera(options);
  }
}

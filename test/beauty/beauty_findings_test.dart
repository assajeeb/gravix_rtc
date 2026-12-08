// Copyright 2026 Gravity Compile, Inc.  Apache 2.0.
//
// The four beauty findings of the 2026-12-01 Infinix baseline (PROTOCOL.md §7):
// F1 disable saves nothing / videoEffectActive stays true, F2 switchCamera
// swallows E_NO_CAMERA, F3 params replaced (not merged) on the replay after a
// camera reopen, F4 GravixBeautyEffect(fps:) has no effect in a room.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:gravix_effects_webrtc/gravix_effects_webrtc.dart' show GravixCamera;
import 'package:gravix_rtc/src/beauty/gravix_beauty_effect.dart';
import 'package:gravix_rtc/src/beauty/gravix_video_effect.dart';
import 'package:gravix_rtc/src/room/gravix_room_service.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/gravix_camera_guard.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/local.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/video.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/video_parameters.dart';

import '../support/fake_camera.dart';
import '../support/fake_rtc.dart';

// ─── fakes ────────────────────────────────────────────────────────────────────

/// FlutterWebRTC.Method with real video captures (ids v-1, v-2 …); [failVideo]
/// makes the next video capture throw (a phone with no camera on that side).
class _Cap {
  int n = 0;
  bool failVideo = false;
  bool failBack = false; // the back camera fails to open (taken, no permission): 'environment' opens throw
  bool noBack = false; // no back camera: like flutter_webrtc, an 'environment' open succeeds on the front device
  Completer<void>? videoGate;
  final open = <String>{};
  void install() {
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    m.setMockMethodCallHandler(const MethodChannel('FlutterWebRTC.Method'), (call) async {
      switch (call.method) {
        case 'getUserMedia':
          final c = (call.arguments as Map)['constraints'] as Map?;
          final isVideo = c?['video'] != null && c?['video'] != false;
          if (isVideo && failVideo) throw PlatformException(code: 'E_NO_CAMERA', message: 'no camera on that side');
          if (isVideo && failBack && '$c'.contains('environment')) {
            throw PlatformException(code: 'E_NO_CAMERA', message: 'no back camera');
          }
          final g = videoGate;
          if (isVideo && g != null) await g.future;
          final id = '${isVideo ? 'v' : 'a'}-${++n}';
          if (isVideo) open.add(id);
          final back = '$c'.contains('environment') && !noBack;
          final settings = <String, dynamic>{'deviceId': back ? 'cam-back' : 'cam-front'};
          return <String, dynamic>{
            'streamId': 'st-$id',
            'audioTracks': isVideo
                ? <dynamic>[]
                : <dynamic>[
                    <String, dynamic>{'id': id, 'label': 'mic', 'kind': 'audio', 'enabled': true},
                  ],
            'videoTracks': isVideo
                ? <dynamic>[
                    <String, dynamic>{
                      'id': id,
                      'label': 'camera',
                      'kind': 'video',
                      'enabled': true,
                      'settings': settings,
                    },
                  ]
                : <dynamic>[],
          };
        case 'trackDispose':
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

/// A beauty-style camera owner; [switchError] makes the flip throw.
class _Owner extends GravixCameraEffect {
  int opened = 0;
  int detached = 0;
  bool canOwn = true;
  bool failOpen = false;
  Completer<void>? detachGate;
  Completer<void>? openGate;
  Object? switchError;
  final calls = <String>[];
  final tracks = <FakeMediaTrack>[];
  LocalVideoTrack? _track;

  @override
  String get name => 'owner';
  @override
  Future<bool> canOwnCamera() async => canOwn;
  @override
  Future<LocalVideoTrack> openCamera(CameraCaptureOptions options) async {
    if (failOpen) throw StateError('camera busy');
    opened++;
    calls.add('open:${options.maxFrameRate}');
    final t = FakeMediaTrack('owned-$opened', kind: 'video');
    tracks.add(t);
    final g = openGate;
    if (g != null) await g.future;
    return _track = LocalVideoTrack(TrackSource.camera, FakeMediaStream([t], id: 'owned-stream-$opened'), t, options);
  }

  @override
  Future<CameraPosition> switchCamera() async {
    calls.add('switch');
    final e = switchError;
    if (e != null) throw e;
    return CameraPosition.back;
  }

  @override
  Future<bool> attach(GravixVideoEffectTarget target) async =>
      _track != null && target.trackId == _track!.mediaStreamTrack.id;
  @override
  Future<void> detach() async {
    detached++;
    calls.add('detach');
    final g = detachGate;
    if (g != null) await g.future;
    _track = null;
    for (final t in tracks) {
      t.stopped = true;
    }
  }

  @override
  Future<void> setEnabled(bool enabled) async => calls.add('enabled:$enabled');
  @override
  Future<void> setParams(Map<String, Object?> params) async => calls.add('params:$params');
}

class _Proc implements GravixVideoEffect {
  final calls = <String>[];
  @override
  int? get minFps => null;
  @override
  String get name => 'proc';
  @override
  Future<bool> attach(GravixVideoEffectTarget target) async => true;
  @override
  Future<void> detach() async {}
  @override
  Future<void> setEnabled(bool enabled) async => calls.add('enabled:$enabled');
  @override
  Future<void> setParams(Map<String, Object?> params) async => calls.add('params:$params');
}

class _Mem extends _Proc implements GravixParamsMemory {
  final remembered = <Map<String, Object?>>[];
  @override
  void rememberParams(Map<String, Object?> params) => remembered.add(params);
}

/// The `gravix_effects` method channel (GravixCamera); records every call.
class _Fx {
  final calls = <String>[];
  Object? switchError;
  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('gravix_effects'),
      (call) async {
        final a = call.arguments;
        calls.add(a == null ? call.method : '${call.method}:$a');
        switch (call.method) {
          case 'setLicense':
            return 'MISSING';
          case 'requestCameraPermission':
            return true;
          case 'start':
            return <String, Object?>{'textureId': 1};
          case 'setAdjustments':
            return <Object?>[];
          case 'setLookBytes':
            return 'look';
          case 'switchCamera':
            final e = switchError;
            if (e != null) throw e;
            return <String, Object?>{'lens': 'back'};
        }
        return true;
      },
    );
  }

  /// The calls since the last `start`.
  List<String> sinceLastStart() => calls.sublist(calls.lastIndexWhere((c) => c.startsWith('start')) + 1);
}

const _target1 = GravixVideoEffectTarget(trackId: 'cam-1');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // ─── F1: the active flag follows setEnabled ──────────────────────────────────
  group('F1 videoEffectActive reflects the bypass', () {
    test('disabled: active false, attached true; enabled again: active true', () async {
      final fx = _Proc();
      final b = GravixVideoEffectBinding(fx);
      await b.onCameraTrack(_target1);
      expect(b.active.value, isTrue);
      await b.setEnabled(false);
      expect(b.active.value, isFalse, reason: 'the effect is bypassed: nothing processes the picture');
      expect(b.attached.value, isTrue, reason: 'still attached: a re-enable is instant');
      await b.setEnabled(true);
      expect(b.active.value, isTrue);
      expect(fx.calls, ['enabled:true', 'enabled:false', 'enabled:true']);
    });

    test('disabled before the camera: attach leaves active false', () async {
      final b = GravixVideoEffectBinding(_Proc());
      await b.setEnabled(false);
      expect(await b.onCameraTrack(_target1), isTrue, reason: 'attach result is unchanged');
      expect(b.attached.value, isTrue);
      expect(b.active.value, isFalse);
    });

    test('rollback activeFollowsEnabled: false = the 0.12.2 meaning (attached)', () async {
      final b = GravixVideoEffectBinding(_Proc(), activeFollowsEnabled: false);
      await b.onCameraTrack(_target1);
      await b.setEnabled(false);
      expect(b.active.value, isTrue);
    });

    test('the service default follows enabled', () async {
      final s = GravixRoomService(videoEffect: _Proc());
      expect(s.videoEffectAttached.value, isFalse);
      expect(s.videoEffectActive.value, isFalse);
    });
  });

  // ─── F3: params merged for the replay (beauty contract) ──────────────────────
  group('F3 GravixBeautyEffect replays the merged look after a camera reopen', () {
    late _Fx ch;
    setUp(() {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      ch = _Fx()..install();
      var n = 0;
      GravixBeautyEffect.debugAttachOutput = (GravixCamera cam, bool textureFrames) async {
        final t = FakeMediaTrack('gx-${++n}', kind: 'video');
        return (stream: FakeMediaStream([t], id: 'gx-stream-$n') as rtc.MediaStream, track: t as rtc.MediaStreamTrack);
      };
    });
    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      GravixBeautyEffect.debugAttachOutput = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('gravix_effects'),
        null,
      );
    });

    final opts = CameraCaptureOptions(params: VideoParametersPresets.h540_169, maxFrameRate: 24);

    test('look, then two slider calls; camera off/on: look + the union of sliders come back', () async {
      final fx = GravixBeautyEffect();
      final b = GravixVideoEffectBinding(fx);
      var track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      await b.setParams({'look': 'glow'});
      await b.setParams({
        'tone': {'smoothness': 0.5, 'redness': 0.2},
      });
      await b.setParams({
        'tone': {'whiten': 0.3, 'redness': null},
        'reshape': {'bigEyes': 0.4},
      });
      await b.onCameraStopped();
      track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      final replay = ch.sinceLastStart();
      final look = replay.indexOf('setBuiltinLook:{name: glow}');
      expect(look, isNot(-1), reason: 'the look set by an earlier call is lost: $replay');
      final adj = replay.indexWhere((c) => c.startsWith('setAdjustments'));
      expect(adj, greaterThan(look), reason: 'look first, then the adjustments: $replay');
      expect(replay[adj], 'setAdjustments:{tone: {smoothness: 0.5, whiten: 0.3}, reshape: {bigEyes: 0.4}}');
    });

    test('look and sliders set before the first camera open are replayed (merged)', () async {
      final fx = GravixBeautyEffect();
      final b = GravixVideoEffectBinding(fx);
      await b.setParams({'look': 'glow'});
      await b.setParams({
        'tone': {'smoothness': 0.5},
      });
      await b.setParams({
        'tone': {'whiten': 0.3},
      });
      final track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      final replay = ch.sinceLastStart();
      expect(replay.first, 'setBuiltinLook:{name: glow}', reason: '$replay');
      expect(replay[1], 'setAdjustments:{tone: {smoothness: 0.5, whiten: 0.3}}');
    });

    test('a non-number slider value is skipped in the replay copy, not thrown', () async {
      final fx = GravixBeautyEffect();
      final b = GravixVideoEffectBinding(fx);
      await b.setParams({
        'tone': {'whiten': 'x', 'smoothness': 0.4},
      });
      final track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      expect(ch.sinceLastStart(), contains('setAdjustments:{tone: {smoothness: 0.4}}'));
    });

    test('look and lookBytes are one slot: the last call wins', () async {
      final fx = GravixBeautyEffect();
      final b = GravixVideoEffectBinding(fx);
      var track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      await b.setParams({
        'lookBytes': Uint8List.fromList([1, 2]),
      });
      await b.setParams({'look': 'rosy'});
      await b.onCameraStopped();
      track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      final replay = ch.sinceLastStart();
      expect(replay.where((c) => c.startsWith('setLookBytes')), isEmpty, reason: '$replay');
      expect(replay, contains('setBuiltinLook:{name: rosy}'));
    });

    test('a live call still sends only its own map', () async {
      final fx = GravixBeautyEffect();
      final b = GravixVideoEffectBinding(fx);
      final track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      await b.setParams({'look': 'glow'});
      ch.calls.clear();
      await b.setParams({
        'tone': {'whiten': 0.3},
      });
      expect(ch.calls, ['setAdjustments:{tone: {whiten: 0.3}}']);
    });

    test('rollback mergeParams: false = 0.12.2 (only the last map comes back)', () async {
      final fx = GravixBeautyEffect(mergeParams: false);
      final b = GravixVideoEffectBinding(fx);
      var track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      await b.setParams({'look': 'glow'});
      await b.setParams({
        'tone': {'whiten': 0.3},
      });
      await b.onCameraStopped();
      track = await fx.openCamera(opts);
      await b.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      final replay = ch.sinceLastStart();
      expect(replay.where((c) => c.startsWith('setBuiltinLook')), isEmpty);
    });

    // F4: in a room the engine runs at the room's rate; fps: only without one.
    test('F4 fps: the room rate (24) wins; fps applies only when none is asked', () async {
      final fx = GravixBeautyEffect(fps: 30);
      await fx.openCamera(opts);
      expect(ch.calls.lastWhere((c) => c.startsWith('start')), contains('fps: 24'));
      await fx.detach();
      await fx.openCamera(CameraCaptureOptions(params: VideoParametersPresets.h540_169));
      expect(ch.calls.lastWhere((c) => c.startsWith('start')), contains('fps: 30'));
    });

    test('F2 switchCamera: E_NO_CAMERA from the engine surfaces with its code', () async {
      final fx = GravixBeautyEffect();
      await fx.openCamera(opts);
      ch.switchError = PlatformException(code: 'E_NO_CAMERA', message: 'no back camera');
      await expectLater(
        fx.switchCamera(),
        throwsA(isA<GravixCameraSwitchException>().having((e) => e.code, 'code', 'E_NO_CAMERA')),
      );
    });
  });

  // ─── room-level (F1 idle release, F2 switchCamera result) ────────────────────
  group('room service', () {
    late _Cap cap;
    setUp(() {
      GravixCameraGuard.resetForTesting();
      installRecoveryChannelMocks();
      cap = _Cap()..install();
    });

    Future<(GravixRoomService, FakeSignalServer)> service({
      GravixVideoEffect? effect,
      List<GravixVideoEffect>? effects,
      Duration? idleRelease,
      bool activeFollowsEnabled = true,
    }) async {
      final server = FakeSignalServer()
        ..joinResponse = ((_) => fakeJoinResponse())
        ..answerOffers = true
        ..answerMetadata = true;
      final pcs = FakeCamPcFactory();
      autoConnectPcs(pcs);
      final s = GravixRoomService(
        reconnectPolicy: FastPolicy(),
        videoEffect: effect,
        videoEffects: effects,
        videoEffectIdleRelease: idleRelease,
        videoEffectActiveFollowsEnabled: activeFollowsEnabled,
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
        await s.dispose();
        expect(GravixCameraGuard.effectCameraOpen, isFalse, reason: 'effect camera mark left open after dispose');
      });
      expect(await s.connect(url: 'wss://x.example', token: 'tok'), isTrue);
      return (s, server);
    }

    String? camTrackId(GravixRoomService s) =>
        s.localParticipant?.getTrackPublicationBySource(TrackSource.camera)?.track?.mediaStreamTrack.id;

    group('F2 switchCamera result', () {
      test('switchCamera() keeps its 0.12.2 signature (void) and still flips', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx);
        await s.setCameraEnabled(true);
        final Future<void> f = s.switchCamera();
        await f;
        expect(s.cameraPosition, CameraPosition.back);
      });

      test('two quick taps flip twice, in order', () async {
        final (s, _) = await service();
        await s.setCameraEnabled(true);
        final a = s.switchCameraWithResult();
        final b = s.switchCameraWithResult();
        final ra = await a, rb = await b;
        expect([ra.position, rb.position], [CameraPosition.back, CameraPosition.front]);
        expect(s.cameraPosition, CameraPosition.front);
      });

      test('F4 in a room the owner camera opens at 24 fps', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx);
        await s.setCameraEnabled(true);
        expect(fx.calls.first, 'open:24.0');
      });

      test('service rollback videoEffectActiveFollowsEnabled: false keeps active while disabled', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, activeFollowsEnabled: false);
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        expect(s.videoEffectActive.value, isTrue);
        expect(s.videoEffectAttached.value, isTrue);
      });

      test('owner camera, no camera on the other side: noCamera, position unchanged', () async {
        final fx = _Owner()..switchError = const GravixCameraSwitchException('E_NO_CAMERA', 'no back camera');
        final (s, _) = await service(effect: fx);
        expect(await s.setCameraEnabled(true), isTrue);
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.noCamera);
        expect(r.ok, isFalse);
        expect(r.code, 'E_NO_CAMERA');
        expect(r.position, CameraPosition.front);
        expect(s.cameraPosition, CameraPosition.front);
      });

      test('owner camera, flip works: switched + new position', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx);
        await s.setCameraEnabled(true);
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.switched);
        expect(r.ok, isTrue);
        expect(r.position, CameraPosition.back);
      });

      test('owner flip still works while the effect is disabled (F1 gate is "attached")', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx);
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.switched);
        expect(fx.calls, contains('switch'));
      });

      test('no camera track: noCameraTrack', () async {
        final (s, _) = await service();
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.noCameraTrack);
        expect(r.ok, isFalse);
      });

      // flutter_webrtc wraps the capture error in a plain Exception ("Unable to
      // getUserMedia: …"): no code survives, so the normal camera reports failed.
      test('normal camera, the other side fails: failed and cameraPosition unchanged', () async {
        final (s, _) = await service();
        expect(await s.setCameraEnabled(true), isTrue);
        cap.failVideo = true;
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.failed, reason: '${r.error}');
        expect(r.error, isNotNull);
        expect(s.cameraPosition, CameraPosition.front, reason: 'the flip failed: still front');
      });

      // flutter_webrtc opens the remaining camera when the asked side has none (Android
      // deviceNames[0], iOS captureDevices[0]): the open succeeds on the same device
      test('normal camera, no back camera: noCamera, position and options stay front, camera live', () async {
        final (s, _) = await service();
        expect(await s.setCameraEnabled(true), isTrue);
        cap.noBack = true;
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.noCamera);
        expect(r.code, 'E_NO_CAMERA');
        expect(s.cameraPosition, CameraPosition.front);
        final t = s.localVideoTrack!;
        expect((t.currentOptions as CameraCaptureOptions).cameraPosition, CameraPosition.front);
        expect(cap.open, {t.mediaStreamTrack.id}, reason: 'one live capture, the published one');
      });

      test('rollback flipDetectsSameCamera = false: the 0.12.2 report (switched, back)', () async {
        GravixRoomService.flipDetectsSameCamera = false;
        addTearDown(() => GravixRoomService.flipDetectsSameCamera = true);
        final (s, _) = await service();
        await s.setCameraEnabled(true);
        cap.noBack = true;
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.switched);
        expect(s.cameraPosition, CameraPosition.back);
      });

      test('normal camera, the back camera fails to open: failed, the front camera reopened (not dark)', () async {
        final (s, _) = await service();
        expect(await s.setCameraEnabled(true), isTrue);
        cap.failBack = true;
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.failed);
        final t = s.localVideoTrack!;
        expect(cap.open, {t.mediaStreamTrack.id}, reason: 'the published capture is running');
        expect((t.currentOptions as CameraCaptureOptions).cameraPosition, CameraPosition.front);
        expect(s.cameraPosition, CameraPosition.front);
        expect(s.isCameraEnabled.value, isTrue);
      });

      test('rollback gravixRestartReopensPrevious = false: the 0.12.2 way (dark after a failed open)', () async {
        LocalTrack.gravixRestartReopensPrevious = false;
        addTearDown(() => LocalTrack.gravixRestartReopensPrevious = true);
        final (s, _) = await service();
        await s.setCameraEnabled(true);
        cap.failBack = true;
        await s.switchCameraWithResult();
        expect(cap.open, isEmpty, reason: '0.12.2: the old capture was stopped and nothing reopened');
      });

      test('a restart to the same position that fails is not retried (unmute path unchanged)', () async {
        final (s, _) = await service();
        await s.setCameraEnabled(true);
        final t = s.localVideoTrack!;
        final before = cap.n;
        cap.failVideo = true;
        await expectLater(t.restartTrack(), throwsA(anything));
        expect(cap.n, before, reason: 'no second open for a non-flip restart');
      });

      test('normal camera, flip works: switched to back', () async {
        final (s, _) = await service();
        await s.setCameraEnabled(true);
        final r = await s.switchCameraWithResult();
        expect(r.status, GravixCameraSwitchStatus.switched);
        expect(r.position, CameraPosition.back);
        expect(s.cameraPosition, CameraPosition.back);
        expect(s.localVideoTrack!.mediaStreamTrack.getSettings()['deviceId'], 'cam-back');
        expect(cap.open, hasLength(1));
      });
    });

    group('F1 idle release (opt-in)', () {
      test('off by default: disabling keeps the owner camera', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx);
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        await settle(120);
        expect(fx.detached, 0);
        expect(camTrackId(s), 'owned-1');
        expect(s.videoEffectAttached.value, isTrue);
        expect(s.videoEffectActive.value, isFalse);
      });

      test('disabled for the idle time: the normal camera takes over; enable hands it back', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 50));
        await s.setCameraEnabled(true);
        expect(camTrackId(s), 'owned-1');
        expect(GravixCameraGuard.effectCameraOpen, isTrue);
        await s.setVideoEffectEnabled(false);
        expect(await eventually(() => camTrackId(s)?.startsWith('v-') ?? false), isTrue, reason: 'normal camera');
        expect(GravixCameraGuard.effectCameraOpen, isFalse, reason: 'released: the normal camera was not refused');
        expect(fx.detached, 1, reason: 'the engine camera is closed');
        expect(s.isCameraEnabled.value, isTrue);
        expect(s.videoEffectAttached.value, isFalse);
        await s.setVideoEffectEnabled(true);
        expect(camTrackId(s), 'owned-2', reason: 'the effect camera is back');
        expect(GravixCameraGuard.effectCameraOpen, isTrue, reason: 'reclaimed: marked again');
        expect(s.videoEffectActive.value, isTrue);
        expect(s.isCameraEnabled.value, isTrue);
      });

      test('the effect camera fails to open on re-enable: the normal camera stays on', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 30));
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        expect(await eventually(() => camTrackId(s)?.startsWith('v-') ?? false), isTrue);
        fx.failOpen = true;
        await s.setVideoEffectEnabled(true);
        expect(s.isCameraEnabled.value, isTrue);
        expect(camTrackId(s), startsWith('v-'), reason: 'beauty could not come back; the camera must not go dark');
        fx.failOpen = false;
        expect(await s.setCameraEnabled(false), isTrue);
        expect(await s.setCameraEnabled(true), isTrue);
        expect(camTrackId(s), startsWith('owned-'), reason: 'a later camera on tries the effect again');
      });

      test('re-enabled before the idle time: nothing is swapped', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 80));
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        await settle(20);
        await s.setVideoEffectEnabled(true);
        await settle(150);
        expect(fx.opened, 1);
        expect(fx.detached, 0);
        expect(camTrackId(s), 'owned-1');
      });

      test('released with the camera off: the next camera on is the normal one', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 30));
        await s.setVideoEffectEnabled(false);
        await settle(80);
        await s.setCameraEnabled(true);
        expect(camTrackId(s), startsWith('v-'));
        expect(fx.opened, 0);
      });

      test('camera turned off by the app during the release: stays off', () async {
        final fx = _Owner()..detachGate = Completer<void>();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        expect(await eventually(() => fx.detached == 1), isTrue, reason: 'release under way, held in detach');
        final off = s.setCameraEnabled(false);
        fx.detachGate!.complete();
        await off;
        await settle(50);
        expect(s.isCameraEnabled.value, isFalse);
        expect(s.localParticipant?.getTrackPublicationBySource(TrackSource.camera), isNull);
        expect(cap.n, 0, reason: 'the release did not open the normal camera after the app turned it off');
      });

      test('isCameraEnabled never goes false during a release', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setCameraEnabled(true);
        final seen = <bool>[];
        s.isCameraEnabled.addListener(() => seen.add(s.isCameraEnabled.value));
        await s.setVideoEffectEnabled(false);
        expect(await eventually(() => camTrackId(s)?.startsWith('v-') ?? false), isTrue);
        await s.setVideoEffectEnabled(true);
        expect(camTrackId(s), 'owned-2');
        expect(seen, isNot(contains(false)));
      });

      test('enable while the normal camera is opening: the effect camera comes back', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setCameraEnabled(true);
        cap.videoGate = Completer<void>();
        await s.setVideoEffectEnabled(false);
        expect(await eventually(() => fx.detached == 1), isTrue);
        await settle(20); // the normal camera's capture is held
        final on = s.setVideoEffectEnabled(true);
        cap.videoGate!.complete();
        await on;
        expect(camTrackId(s), 'owned-2');
        expect(s.videoEffectActive.value, isTrue);
      });

      test('owner + processor chain: re-enable brings the owner camera back', () async {
        final fx = _Owner();
        final (s, _) = await service(effects: [fx, _Proc()], idleRelease: const Duration(milliseconds: 20));
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        expect(await eventually(() => camTrackId(s)?.startsWith('v-') ?? false), isTrue);
        await s.setVideoEffectEnabled(true);
        expect(camTrackId(s), 'owned-2');
      });

      test('the owner declined the camera (normal camera already): no release, no republish', () async {
        final fx = _Owner()..canOwn = false;
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setCameraEnabled(true);
        final id = camTrackId(s);
        expect(id, startsWith('v-'));
        await s.setVideoEffectEnabled(false);
        await settle(100);
        expect(camTrackId(s), id);
        expect(cap.n, 1, reason: 'one capture only');
      });

      test('the timer fires while the owner camera is opening: retried, then released', () async {
        final fx = _Owner()..openGate = Completer<void>();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        final on = s.setCameraEnabled(true);
        expect(await eventually(() => fx.opened == 1), isTrue);
        await s.setVideoEffectEnabled(false);
        await settle(60); // the timer fired with the open still held: not released yet
        expect(fx.detached, 0);
        fx.openGate!.complete();
        await on;
        expect(fx.opened, 1, reason: 'the effect camera opened once (not marked released while opening)');
        expect(await eventually(() => camTrackId(s)?.startsWith('v-') ?? false), isTrue, reason: 'retried');
        expect(fx.detached, 1);
      });

      test('released; camera on and enable together (camera first): the effect camera wins', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setVideoEffectEnabled(false);
        await settle(60); // released with the camera off
        cap.videoGate = Completer<void>();
        final on = s.setCameraEnabled(true);
        await settle(20); // the normal capture is held
        final enable = s.setVideoEffectEnabled(true);
        cap.videoGate!.complete();
        await Future.wait([on, enable]);
        expect(await eventually(() => camTrackId(s) == 'owned-1'), isTrue);
        expect(await eventually(() => s.videoEffectActive.value), isTrue, reason: 'attached after the publish');
      });

      test('released; camera on and enable together (enable first): the effect camera', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setVideoEffectEnabled(false);
        await settle(60);
        await Future.wait([s.setVideoEffectEnabled(true), s.setCameraEnabled(true)]);
        expect(await eventually(() => camTrackId(s) == 'owned-1'), isTrue);
        expect(await eventually(() => s.videoEffectActive.value), isTrue);
      });

      test('disconnect during a release: camera state is off afterwards', () async {
        final fx = _Owner()..detachGate = Completer<void>();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        expect(await eventually(() => fx.detached == 1), isTrue);
        final leave = s.disconnect();
        await settle(20);
        fx.detachGate!.complete();
        await leave;
        await settle(50);
        expect(s.isCameraEnabled.value, isFalse);
        expect(cap.n, 0, reason: 'no normal camera opened for a room that left');
      });

      test('owner declined, later takes the camera while disabled: the idle release runs then', () async {
        final fx = _Owner()..canOwn = false;
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setCameraEnabled(true);
        await s.setVideoEffectEnabled(false);
        await settle(60); // the release found a normal camera: nothing to do
        fx.canOwn = true;
        await s.setCameraEnabled(false);
        await s.setCameraEnabled(true);
        expect(fx.opened, 1, reason: 'the owner took the camera');
        expect(await eventually(() => fx.detached >= 1 && (camTrackId(s)?.startsWith('v-') ?? false)), isTrue);
      });

      test('released, camera off (muted normal publication), enable, camera on: one camera publication', () async {
        final fx = _Owner();
        final (s, _) = await service(effect: fx, idleRelease: const Duration(milliseconds: 20));
        await s.setVideoEffectEnabled(false);
        await settle(60); // released with the camera off
        await s.setCameraEnabled(true);
        expect(camTrackId(s), startsWith('v-'));
        await s.setCameraEnabled(false);
        await s.setVideoEffectEnabled(true);
        await s.setCameraEnabled(true);
        final cams = s.localParticipant!.videoTrackPublications.where((p) => p.source == TrackSource.camera).toList();
        expect(cams, hasLength(1), reason: '${cams.map((p) => p.track?.mediaStreamTrack.id)}');
        expect(camTrackId(s), 'owned-1');
      });

      test('params set while the camera is off reach the replay (M1)', () async {
        final b = GravixVideoEffectBinding(_Mem());
        await b.setParams({'look': 'glow'});
        await b.setParams({
          'tone': {'whiten': 0.3},
        });
        expect((b.effect! as _Mem).remembered, hasLength(2));
      });
    });
  });
}

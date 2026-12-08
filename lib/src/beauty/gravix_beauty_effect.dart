// Copyright 2026 Gravity Compile, Inc.  Apache 2.0.
//
// The built-in beauty effect (2026-10-24): Gravix Effects (looks, reshape,
// makeup, stickers, 3D) as a GravixCameraEffect. Android only; elsewhere, or
// when the app stripped the native SDK, it declines and the room opens its
// normal camera.
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show MediaStream, MediaStreamTrack;
import 'package:gravix_effects_webrtc/gravix_effects_webrtc.dart';

import '../rtc_core/gravix_client.dart' show CameraCaptureOptions, CameraPosition, LocalVideoTrack, TrackSource;
import 'gravix_video_effect.dart';
import '../gravix_log.dart';

/// Real-time beauty effects from Gravix Effects: looks, face reshape, makeup,
/// stickers and 3D effects, on Android.
///
/// ```dart
/// final room = GravixRoomService(videoEffect: GravixBeautyEffect(licenseToken: token));
/// await room.setVideoEffectParams({'look': 'glow'});
/// ```
///
/// [licenseToken] is the App ID's effects token from your server (the Gravix
/// console issues it for apps with effects enabled). The native SDK checks it;
/// without a valid one the effects still run, with a watermark.
///
/// Parameters ([GravixRoomService.setVideoEffectParams]):
/// - `look`: a built-in look name (see [camera] → `builtinLooks()`);
/// - `lookBytes`: a `.gfx` look file exported from Gravix Studio;
/// - `tone`, `region`, `reshape`: `Map<String, double?>` adjustments, as
///   `GravixCamera.setAdjustments`.
///
/// For everything else (a preview widget, overlays, LUTs) use [camera] while
/// it is open.
///
/// Size: the native SDK adds about 13 MB to an Android app. An app that does
/// not use it can strip it; see the package README ("Beauty effects: removing
/// them"). [canOwnCamera] then answers false and the room uses its normal
/// camera.
class GravixBeautyEffect extends GravixCameraEffect implements GravixParamsMemory {
  GravixBeautyEffect({this.licenseToken, this.fps = 30, this.textureFrames = false, this.mergeParams = true});

  /// The App ID's effects license token (null = watermarked).
  final String? licenseToken;

  /// Engine frame rate, used only when the camera is opened without a frame
  /// rate. [GravixRoomService] always asks for one (24 fps, or a higher
  /// [GravixVideoEffect.minFps] of its effects), so inside a room this value
  /// has no effect and the room's rate wins. It applies to a direct
  /// [openCamera] call with `CameraCaptureOptions(maxFrameRate: null)`.
  final int fps;

  /// See `GravixWebRtc.attach`: true only when the video encoder is known to
  /// be hardware.
  final bool textureFrames;

  /// True (0.12.3, default): the effect keeps a merged copy of every
  /// [setParams] call (the latest `look` / `lookBytes`, and the union of the
  /// `tone`, `region` and `reshape` values per name; a null value drops that
  /// name) and replays it on each camera open, look first. A camera off/on or
  /// a rejoin then brings back the whole look, as the engine shows it, not just
  /// the last call. False is the 0.12.2 behaviour and the rollback: only the
  /// room's last map is applied again.
  ///
  /// Only what goes through [setParams] is replayed. LUTs, overlays and other
  /// settings made directly on [camera] are lost when the camera closes.
  final bool mergeParams;

  static const MethodChannel _probe = MethodChannel('com.gravitycompile.gravix_rtc/effects');

  /// Test seam: replaces the platform + native-SDK check.
  @visibleForTesting
  static Future<bool> Function()? debugNativeAvailable;

  /// Test seam: replaces `GravixWebRtc.attach` (the camera's WebRTC output).
  @visibleForTesting
  static Future<({MediaStream stream, MediaStreamTrack track})> Function(GravixCamera camera, bool textureFrames)?
  debugAttachOutput;

  static bool? _available;

  GravixCamera? _camera;
  LocalVideoTrack? _track;
  bool _licensed = false;

  // mergeParams: the look slot (`look` or `lookBytes`, the last one set) and
  // the adjustments merged per name.
  MapEntry<String, Object>? _look;
  final Map<String, Map<String, double>> _adjustments = {};
  Map<String, Object?>? _lastRemembered;

  /// The running Gravix camera, while the room's camera is on.
  GravixCamera? get camera => _camera;

  @override
  String get name => 'gravix-beauty';

  @override
  int? get minFps => 24;

  /// Loads the face model and the engine ahead of the first camera open
  /// (about 1 s on a mid-range phone; without it the first video after app
  /// start arrives seconds late). Call it when the screen that will join
  /// opens. Safe to call more than once, and a no-op where the effect cannot
  /// run (other platforms, a stripped native SDK). Returns whether it loaded.
  Future<bool> preload() async {
    if (!await canOwnCamera()) return false;
    try {
      return await GravixCamera.preload();
    } catch (e) {
      gravixDebugPrint('gravix-beauty: preload failed: $e');
      return false;
    }
  }

  @override
  Future<bool> canOwnCamera() async {
    final seam = debugNativeAvailable;
    if (seam != null) return seam();
    if (!GravixCamera.isSupported) return false;
    if (_available != null) return _available!;
    try {
      _available = (await _probe.invokeMethod<bool>('nativeAvailable')) ?? false;
    } catch (e) {
      gravixDebugPrint('gravix-beauty: native check failed: $e');
      _available = false;
    }
    if (!_available!) gravixDebugPrint('gravix-beauty: the Gravix Effects SDK is not in this app; using the normal camera');
    return _available!;
  }

  @override
  Future<LocalVideoTrack> openCamera(CameraCaptureOptions options) async {
    await _close();
    if (!_licensed) {
      final status = await GravixCamera.setLicense(licenseToken);
      gravixDebugPrint('gravix-beauty: license $status');
      _licensed = true;
    }
    if (!await GravixCamera.requestPermission()) {
      throw GravixException('E_PERMISSION', 'camera permission denied');
    }
    final d = options.params.dimensions;
    final shortSide = d.width < d.height ? d.width : d.height;
    final cam = await GravixCamera.start(
      lens: options.cameraPosition == CameraPosition.back ? GravixLens.back : GravixLens.front,
      fps: options.maxFrameRate?.round() ?? fps,
      streamResolution: shortSide,
    );
    try {
      if (mergeParams) await _replay(cam);
      final seam = debugAttachOutput;
      final (MediaStream stream, MediaStreamTrack videoTrack) = seam != null
          ? await seam(cam, textureFrames).then((o) => (o.stream, o.track))
          : await GravixWebRtc.attach(cam, textureFrames: textureFrames).then((o) => (o.stream, o.videoTrack));
      // ignore: invalid_use_of_internal_member
      final track = LocalVideoTrack(TrackSource.camera, stream, videoTrack, options);
      _camera = cam;
      _track = track;
      return track;
    } catch (_) {
      await cam.stop();
      rethrow;
    }
  }

  @override
  Future<bool> attach(GravixVideoEffectTarget target) async =>
      _track != null && target.trackId == _track!.mediaStreamTrack.id;

  @override
  Future<void> detach() => _close();

  @override
  Future<CameraPosition> switchCamera() async {
    final cam = _camera;
    if (cam == null) throw StateError('gravix-beauty: the camera is not open');
    final GravixLens lens;
    try {
      lens = await cam.switchCamera();
    } on GravixException catch (e) {
      throw GravixCameraSwitchException(e.code, e.message);
    }
    return lens == GravixLens.back ? CameraPosition.back : CameraPosition.front;
  }

  @override
  Future<void> setEnabled(bool enabled) async => _camera?.setEnabled(enabled);

  static const _groups = ['tone', 'region', 'reshape'];

  static Map<String, double?>? _adj(Object? v) =>
      v is Map ? v.map((k, x) => MapEntry('$k', (x as num?)?.toDouble())) : null;

  // the replay copy: a non-number value is skipped (the live call reports it)
  static Map<String, double?>? _adjLoose(Object? v) => v is Map
      ? {
          for (final e in v.entries)
            if (e.value == null || e.value is num) '${e.key}': (e.value as num?)?.toDouble(),
        }
      : null;

  /// Called by the room for every params map, attached or not (see
  /// [GravixParamsMemory]); [setParams] with the same map does not count it
  /// twice. Apps do not call it: use [GravixRoomService.setVideoEffectParams].
  @override
  void rememberParams(Map<String, Object?> params) {
    if (!mergeParams) return;
    _lastRemembered = params;
    _remember(params);
  }

  @override
  Future<void> setParams(Map<String, Object?> params) async {
    if (mergeParams && !identical(params, _lastRemembered)) _remember(params);
    final cam = _camera;
    if (cam == null) return;
    final look = params['look'];
    if (look is String) await cam.setBuiltinLook(look);
    final bytes = params['lookBytes'];
    if (bytes is Uint8List) await cam.setLookBytes(bytes);
    final tone = _adj(params['tone']), region = _adj(params['region']), reshape = _adj(params['reshape']);
    if (tone != null || region != null || reshape != null) {
      final warnings = await cam.setAdjustments(tone: tone, region: region, reshape: reshape);
      if (warnings.isNotEmpty) gravixDebugPrint('gravix-beauty: $warnings');
    }
  }

  /// Merges [params] into the replay copy, the way the engine applies them: a
  /// look replaces only the look (the adjustments stay on top); adjustments
  /// merge per name, a null value drops that name. `lookBytes` wins over `look`
  /// within one call, as in [setParams].
  void _remember(Map<String, Object?> params) {
    final bytes = params['lookBytes'];
    final look = params['look'];
    if (bytes is Uint8List) {
      _look = MapEntry('lookBytes', Uint8List.fromList(bytes));
    } else if (look is String) {
      _look = MapEntry('look', look);
    }
    for (final g in _groups) {
      final m = _adjLoose(params[g]);
      if (m == null) continue;
      final kept = _adjustments.putIfAbsent(g, () => {});
      m.forEach((k, v) => v == null ? kept.remove(k) : kept[k] = v);
      if (kept.isEmpty) _adjustments.remove(g);
    }
  }

  /// A new camera session starts empty: the look first, then the merged
  /// adjustments (before any look the engine draws none of them).
  Future<void> _replay(GravixCamera cam) async {
    final look = _look;
    try {
      if (look != null) {
        if (look.key == 'look') {
          await cam.setBuiltinLook(look.value as String);
        } else {
          await cam.setLookBytes(look.value as Uint8List);
        }
      }
    } catch (e) {
      gravixDebugPrint('gravix-beauty: replaying the look failed: $e');
    }
    try {
      if (_adjustments.isNotEmpty) {
        final warnings = await cam.setAdjustments(
          tone: _adjustments['tone'],
          region: _adjustments['region'],
          reshape: _adjustments['reshape'],
        );
        if (warnings.isNotEmpty) gravixDebugPrint('gravix-beauty: replay $warnings');
      }
    } catch (e) {
      gravixDebugPrint('gravix-beauty: replaying the adjustments failed: $e');
    }
  }

  Future<void> _close() async {
    final cam = _camera;
    _camera = null;
    _track = null;
    if (cam != null) await cam.stop(); // also detaches the WebRTC output (its stop hook)
  }
}

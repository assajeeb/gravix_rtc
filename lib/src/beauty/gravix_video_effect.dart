// Copyright 2026 Gravity Compile, Inc.  Apache 2.0.
//
// The local-camera video-effect hook (2026-09-27). Replaces the old
// `GravixBeautyFilter` stub, whose default implementation called a
// `gravity.beauty_filter` channel that no platform implemented and reported
// nothing about it.
import 'package:flutter/foundation.dart';

import '../rtc_core/gravix_client.dart' show CameraCaptureOptions, CameraPosition, LocalVideoTrack;
import '../gravix_log.dart';

/// The local camera track an effect is asked to process.
///
/// [trackId] is the flutter_webrtc `MediaStreamTrack.id` — the key under which
/// the native side of flutter_webrtc keeps the track
/// (`FlutterWebRTCPlugin.sharedSingleton.getLocalTrack(trackId)` on Android,
/// the plugin's `localTracks[trackId]` on iOS). A native effect registers its
/// frame processor on that track; see [GravixVideoEffect].
@immutable
class GravixVideoEffectTarget {
  const GravixVideoEffectTarget({required this.trackId, this.track});

  /// The target for a live SDK camera track.
  factory GravixVideoEffectTarget.fromTrack(LocalVideoTrack track) =>
      GravixVideoEffectTarget(trackId: track.mediaStreamTrack.id!, track: track);

  final String trackId;

  /// The SDK track, when the effect was attached by [GravixRoomService]. Null
  /// when an app attaches an effect to a bare track id.
  final LocalVideoTrack? track;

  @override
  bool operator ==(Object other) => other is GravixVideoEffectTarget && other.trackId == trackId;

  @override
  int get hashCode => trackId.hashCode;

  @override
  String toString() => 'GravixVideoEffectTarget($trackId)';
}

/// A real-time effect (beauty, background blur, filters …) on the LOCAL camera
/// track. Two kinds plug in here:
///
/// - a **frame processor** on the SDK's own camera track (this class): how a
///   third-party beauty SDK (Banuba, Tencent, FaceUnity …) is added, through
///   flutter_webrtc's processor chain (below);
/// - a **camera owner** ([GravixCameraEffect]): the effect opens the camera
///   itself and hands the SDK the finished picture as the camera track, like the
///   built-in `GravixBeautyEffect`.
///
/// ```dart
/// final room = GravixRoomService(videoEffect: GravixBeautyEffect(licenseToken: token));
/// final room = GravixRoomService(videoEffects: [MyBanubaEffect(), MyBlurEffect()]);
/// ```
///
/// With no effect passed, the service calls nothing and claims nothing.
///
/// ## Lifecycle, as driven by [GravixRoomService]
///
/// 1. the camera track starts → [attach] with that track;
/// 2. if [attach] returned true → [setEnabled]`(true)`;
/// 3. the camera flips → [attach] again with the (possibly new) track — must be
///    idempotent for the same track id;
/// 4. the camera stops, the room disconnects, or the service is disposed →
///    [detach].
///
/// The app drives [setEnabled] / [setParams] through
/// [GravixRoomService.setVideoEffectEnabled] /
/// [GravixRoomService.setVideoEffectParams] at any time; the service remembers
/// the last values and replays them after every successful [attach], so an
/// effect never has to cache what the app set before the camera was on. Only
/// the LAST params map is replayed (replace, not merge): an effect whose maps
/// are partial updates keeps its own merged copy, as `GravixBeautyEffect`
/// does.
///
/// ## Honest results (no silent fake success)
///
/// [attach] returns whether frames of that track will now actually go through
/// the effect. An effect whose native side is missing (plugin not registered
/// on this platform, unsupported device, web) MUST return false or throw — the
/// service then reports [GravixRoomService.videoEffectActive] = false and does
/// not call [setEnabled]. It must never answer true for a pipeline that is not
/// there.
///
/// ## Implementing one natively (flutter_webrtc 1.6.x)
///
/// The camera frames are produced by flutter_webrtc, which exposes a
/// per-track frame-processor chain on both mobile platforms. An effect plugin's
/// [attach] sends [GravixVideoEffectTarget.trackId] over its own method channel;
/// the native side then does:
///
/// **Android** (`com.cloudwebrtc.webrtc`):
/// ```java
/// LocalTrack t = FlutterWebRTCPlugin.sharedSingleton.getLocalTrack(trackId);
/// if (!(t instanceof LocalVideoTrack)) { result.success(false); return; }
/// ((LocalVideoTrack) t).addProcessor(myProcessor); // ExternalVideoFrameProcessing
/// result.success(true);
/// // detach: ((LocalVideoTrack) t).removeProcessor(myProcessor);
/// ```
/// `ExternalVideoFrameProcessing.onFrame(VideoFrame)` runs on the capture thread
/// for every frame and returns the processed frame (e.g. a GL texture frame).
///
/// **iOS** (`flutter_webrtc`):
/// ```objc
/// LocalVideoTrack *t = (LocalVideoTrack *)[FlutterWebRTCPlugin sharedSingleton].localTracks[trackId];
/// if (![t isKindOfClass:LocalVideoTrack.class]) { result(@NO); return; }
/// [t addProcessing:myProcessor]; // id<ExternalVideoProcessingDelegate>
/// result(@YES);
/// // detach: [t removeProcessing:myProcessor];
/// ```
///
/// **Web**: flutter_webrtc gives no frame hook; use insertable streams /
/// `MediaStreamTrackProcessor` in the effect package, or return false.
///
/// The processor is attached to the track's video SOURCE, so it survives a
/// camera flip ([LocalVideoTrack.setCameraPosition] keeps the source) and the
/// service's data-saver republish (the capturer is not stopped on unpublish).
/// Simulcast layers are encoder downscales of the processed frame: the effect
/// runs once per frame, not once per layer.
abstract class GravixVideoEffect {
  /// A short name for logs, e.g. `beauty` or `blur`.
  String get name;

  /// The lowest capture frame rate this effect wants (a hint). When set, the
  /// service captures at no less than this — e.g. 24 so that dim-light
  /// auto-exposure cannot drag the sensor down to ~13 fps. Null = no opinion
  /// (the service's default capture rate).
  int? get minFps => null;

  /// Start processing [target]'s frames. Returns true only when frames of that
  /// track now really go through the effect. Idempotent for the same track id.
  Future<bool> attach(GravixVideoEffectTarget target);

  /// Stop processing and release whatever [attach] took. Safe to call when not
  /// attached.
  Future<void> detach();

  /// Turn the effect on/off without detaching (a bypass). While off,
  /// [GravixRoomService.videoEffectActive] is false and
  /// [GravixRoomService.videoEffectAttached] stays true.
  Future<void> setEnabled(bool enabled);

  /// Effect-specific parameters, e.g. `{'smooth': 0.6, 'whiten': 0.3}`. The keys
  /// are the effect package's contract, not the SDK's.
  Future<void> setParams(Map<String, Object?> params);
}

/// An effect that keeps its own merged copy of the params (internal; not
/// exported). [GravixVideoEffectBinding] hands it every
/// [GravixRoomService.setVideoEffectParams] map, attached or not, so maps set
/// while the camera is off still count. The same map object then reaches
/// [GravixVideoEffect.setParams]; an implementation remembers it once.
abstract interface class GravixParamsMemory {
  void rememberParams(Map<String, Object?> params);
}

/// Drives a [GravixVideoEffect] from the service's camera lifecycle. Internal
/// to the SDK (the service owns one; not exported from the package barrel);
/// kept separate so the lifecycle can be tested without a camera.
class GravixVideoEffectBinding {
  GravixVideoEffectBinding(this.effect, {this.activeFollowsEnabled = true});

  final GravixVideoEffect? effect;

  /// True (0.12.3, default): [active] is false while the effect is disabled.
  /// False is the 0.12.2 meaning and the rollback: [active] = [attached].
  final bool activeFollowsEnabled;

  /// The effect that opens the camera itself, if any (alone or in a chain).
  GravixCameraEffect? get cameraOwner => switch (effect) {
    final GravixCameraEffect c => c,
    final GravixVideoEffectChain chain => chain.cameraOwner,
    _ => null,
  };

  /// True while the effect reported that it is attached to the current track
  /// (its [GravixVideoEffect.attach] answered true), enabled or not. The gate
  /// for every call into the effect.
  final ValueNotifier<bool> attached = ValueNotifier<bool>(false);

  /// True while the effect really changes the picture: [attached] and enabled
  /// (with [activeFollowsEnabled]; else the same as [attached]).
  final ValueNotifier<bool> active = ValueNotifier<bool>(false);

  void _syncActive() {
    if (_disposed) return;
    active.value = attached.value && (_enabled || !activeFollowsEnabled);
  }

  // active first, so a listener of [attached] reads the matching [active]
  void _setAttached(bool v) {
    active.value = v && (_enabled || !activeFollowsEnabled);
    attached.value = v;
  }

  Iterable<GravixParamsMemory> get _memories => switch (effect) {
    final GravixVideoEffectChain c => c.effects.whereType<GravixParamsMemory>(),
    final GravixParamsMemory m => [m],
    _ => const [],
  };

  bool _enabled = true;
  Map<String, Object?>? _params;
  GravixVideoEffectTarget? _target;
  bool _disposed = false;

  bool get enabled => _enabled;
  GravixVideoEffectTarget? get target => _target;

  /// The capture frame rate to ask for: [base], raised to the effect's
  /// [GravixVideoEffect.minFps] when that is higher.
  double captureFps(double base) {
    final min = effect?.minFps;
    return (min != null && min > base) ? min.toDouble() : base;
  }

  /// The camera track is live (first start or after a flip). Never throws.
  Future<bool> onCameraTrack(GravixVideoEffectTarget target) async {
    final fx = effect;
    if (fx == null || _disposed) return false;
    _target = target;
    bool ok;
    try {
      ok = await fx.attach(target);
    } catch (e) {
      gravixDebugPrint('video effect "${fx.name}" attach failed: $e');
      ok = false;
    }
    if (_disposed) return false;
    if (ok) {
      try {
        if (_params != null) await fx.setParams(_params!);
        await fx.setEnabled(_enabled);
      } catch (e) {
        gravixDebugPrint('video effect "${fx.name}" set-up failed: $e');
      }
    } else {
      gravixDebugPrint('video effect "${fx.name}" is not processing $target (attach answered false)');
    }
    _setAttached(ok);
    return ok;
  }

  /// The camera stopped / the room went away. Never throws.
  Future<void> onCameraStopped() async {
    final fx = effect;
    final wasAttached = _target != null;
    _target = null;
    if (!_disposed) _setAttached(false);
    if (fx == null || !wasAttached) return;
    try {
      await fx.detach();
    } catch (e) {
      gravixDebugPrint('video effect "${fx.name}" detach failed: $e');
    }
  }

  Future<void> setEnabled(bool enabled) async {
    _enabled = enabled;
    _syncActive();
    final fx = effect;
    if (fx == null || !attached.value) return;
    await fx.setEnabled(enabled);
  }

  Future<void> setParams(Map<String, Object?> params) async {
    _params = Map<String, Object?>.unmodifiable(params);
    for (final m in _memories) {
      try {
        m.rememberParams(_params!);
      } catch (e) {
        gravixDebugPrint('video effect params not remembered: $e');
      }
    }
    final fx = effect;
    if (fx == null || !attached.value) return;
    await fx.setParams(_params!);
  }

  Future<void> dispose() async {
    await onCameraStopped();
    _disposed = true;
    attached.dispose();
    active.dispose();
  }
}

/// A [GravixVideoEffect] that owns the camera: it opens the camera, renders the
/// effect, and gives the service the result as a [LocalVideoTrack], which the
/// service publishes as the room's camera. The built-in `GravixBeautyEffect` is
/// one. At most one per service.
///
/// The service asks [canOwnCamera] each time the camera turns on. False (wrong
/// platform, the native effect SDK stripped from the APK, no license check
/// possible …): the service opens its normal camera instead, and [attach] on
/// that track must then answer false.
///
/// Lifecycle: [openCamera] → the service publishes the track → [attach] with it
/// (answer true only for the track [openCamera] returned) → [switchCamera] on
/// flips (the track stays the same) → the service unpublishes the track →
/// [detach], which must stop the camera.
abstract class GravixCameraEffect extends GravixVideoEffect {
  /// Whether this effect can own the camera on this device right now.
  Future<bool> canOwnCamera();

  /// Opens the camera at [options] (position, size, frame rate) with the effect
  /// applied, and returns its track. Throws when the camera cannot open.
  Future<LocalVideoTrack> openCamera(CameraCaptureOptions options);

  /// Flips front ↔ back on the open camera; returns the new position.
  ///
  /// When the flip cannot happen, throw a [GravixCameraSwitchException] with a
  /// code (`E_NO_CAMERA`: no camera on the other side; the current one keeps
  /// running). [GravixRoomService.switchCamera] reports it to the app as a
  /// [GravixCameraSwitchResult].
  Future<CameraPosition> switchCamera();
}

/// A camera flip that did not happen; thrown by [GravixCameraEffect.switchCamera].
class GravixCameraSwitchException implements Exception {
  const GravixCameraSwitchException(this.code, [this.message]);

  /// `E_NO_CAMERA` (no camera on the other side) or the platform's code.
  final String code;
  final String? message;

  @override
  String toString() => 'GravixCameraSwitchException($code): $message';
}

/// How a [GravixRoomService.switchCamera] call ended.
enum GravixCameraSwitchStatus {
  /// The camera flipped; [GravixCameraSwitchResult.position] is the new side.
  switched,

  /// No camera on the other side (code `E_NO_CAMERA`); the current camera keeps
  /// running and the position is unchanged.
  noCamera,

  /// Nothing to flip: no camera track is published (camera off, not joined).
  noCameraTrack,

  /// Any other failure; see [GravixCameraSwitchResult.code] / `error`.
  failed,
}

/// The result of [GravixRoomService.switchCamera] (0.12.3). The call never
/// throws; check [ok] or [status].
@immutable
class GravixCameraSwitchResult {
  const GravixCameraSwitchResult(this.status, this.position, {this.code, this.error});

  final GravixCameraSwitchStatus status;

  /// The camera side after the call (unchanged unless [ok]).
  final CameraPosition position;

  /// The error code when the flip failed (`E_NO_CAMERA`, a platform code), else null.
  final String? code;

  /// The error behind a failure, for logs.
  final Object? error;

  bool get ok => status == GravixCameraSwitchStatus.switched;

  @override
  String toString() => 'GravixCameraSwitchResult(${status.name}, ${position.name}${code == null ? '' : ', $code'})';
}

/// Several effects run as one, in order, for `GravixRoomService(videoEffects:)`.
/// Internal: the service builds it; not exported from the package barrel.
///
/// [attach] answers true when at least one effect processes the track. A camera
/// owner's track is not a flutter_webrtc capturer track, so processor effects
/// answer false on it: a third-party processor and the built-in beauty effect do
/// not stack (the processor is skipped, honestly reported in the log).
class GravixVideoEffectChain extends GravixVideoEffect {
  GravixVideoEffectChain(List<GravixVideoEffect> effects)
    : effects = List.unmodifiable(effects),
      assert(effects.whereType<GravixCameraEffect>().length <= 1, 'at most one GravixCameraEffect'),
      assert(effects.isNotEmpty, 'an empty chain: pass no effect instead');

  final List<GravixVideoEffect> effects;
  final Set<GravixVideoEffect> _attached = {};

  /// The camera owner among [effects], if any.
  GravixCameraEffect? get cameraOwner => effects.whereType<GravixCameraEffect>().firstOrNull;

  @override
  String get name => effects.map((e) => e.name).join('+');

  @override
  int? get minFps {
    int? m;
    for (final e in effects) {
      final f = e.minFps;
      if (f != null && (m == null || f > m)) m = f;
    }
    return m;
  }

  @override
  Future<bool> attach(GravixVideoEffectTarget target) async {
    for (final e in effects) {
      bool ok;
      try {
        ok = await e.attach(target);
      } catch (err) {
        gravixDebugPrint('video effect "${e.name}" attach failed: $err');
        ok = false;
      }
      if (ok) {
        _attached.add(e);
      } else {
        _attached.remove(e);
        gravixDebugPrint('video effect "${e.name}" is not processing $target');
      }
    }
    return _attached.isNotEmpty;
  }

  @override
  Future<void> detach() async {
    _attached.clear();
    for (final e in effects.reversed) {
      try {
        await e.detach();
      } catch (err) {
        gravixDebugPrint('video effect "${e.name}" detach failed: $err');
      }
    }
  }

  @override
  Future<void> setEnabled(bool enabled) async {
    for (final e in effects.where(_attached.contains)) {
      await e.setEnabled(enabled);
    }
  }

  /// Every attached effect gets the same map; each reads its own keys.
  @override
  Future<void> setParams(Map<String, Object?> params) async {
    for (final e in effects.where(_attached.contains)) {
      await e.setParams(params);
    }
  }
}

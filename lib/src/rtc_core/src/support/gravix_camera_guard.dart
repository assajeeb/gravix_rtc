// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

import 'dart:async';

import 'package:meta/meta.dart';

import '../exceptions.dart';
import '../logger.dart';

/// Camera guard (2026-12-08, the React Native SDK's 0.6.2 fix; client report:
/// ERROR_CAMERA_IN_USE mid-live on a Unisoc phone).
///
/// While a camera effect (`GravixCameraEffect`, e.g. `GravixBeautyEffect`)
/// owns the device camera for a `GravixRoomService`, a second camera open
/// makes Android evict the effect camera: the live video stops for about a
/// second each time. The guard refuses such opens through the SDK with a
/// [GravixCameraGuardException] instead, so the live camera is never taken
/// away. Audio and screen share pass. Each refusal is added to the owning
/// room's `diagnostics` errors.
///
/// Guarded: every camera open of the SDK and its core
/// (`LocalVideoTrack.createCameraTrack`, `LocalParticipant.setCameraEnabled`,
/// `LocalTrack.restartTrack` / `setCameraPosition` / `switchCamera` on a
/// normal camera track, `Hardware.openCamera`). On the effect's own track
/// `restartTrack`, `setCameraPosition` and `switchCamera` do nothing (the
/// effect owns the camera; `GravixRoomService.switchCamera` flips it).
///
/// NOT guarded: an app calling flutter_webrtc's
/// `navigator.mediaDevices.getUserMedia` itself (its MediaDevices is a fixed
/// singleton on a private channel; nothing can wrap it from Dart). Such an
/// app checks [effectCameraOpen] (or [blocks]) before it opens a camera.
class GravixCameraGuard {
  GravixCameraGuard._();

  /// On (default): camera opens through the SDK are refused while an effect
  /// camera is open. False lets them through again (as up to 0.13.1); the
  /// effect track's restart / flip calls stay no-ops either way.
  static bool enabled = true;

  static final Map<Object, void Function(String message)?> _open = {};

  /// Whether a Gravix camera effect holds (or is opening) the device camera now.
  static bool get effectCameraOpen => _open.isNotEmpty;

  /// Pure decision for getUserMedia-style [constraints]: true when they ask for
  /// video while an effect camera is open and the guard is on.
  static bool blocks(Map<String, dynamic> constraints) => _blocksVideo(constraints['video']);

  static bool _blocksVideo(Object? video) => enabled && effectCameraOpen && video != null && video != false;

  /// The refusal text for [what] (the refused call).
  static String messageFor(String what) =>
      'Camera request refused ($what): a Gravix camera effect (a GravixCameraEffect such as '
      'GravixBeautyEffect) owns the camera for the live, and a second camera open would take the camera '
      'away from it (ERROR_CAMERA_IN_USE). Use GravixRoomService.setCameraEnabled() / switchCamera() and '
      'its published camera track instead, or turn this off with GravixCameraGuard.enabled = false.';

  /// @internal the service: its effect camera is open (or opening) / closed.
  /// [onBlocked] gets each refusal no known caller made while it is open.
  @internal
  static void mark(Object owner, bool open, {void Function(String message)? onBlocked}) {
    if (open) {
      _open[owner] = onBlocked;
    } else {
      _open.remove(owner);
    }
  }

  static final Object _ownerKey = Object();
  static final Object _callerKey = Object();

  /// @internal the service: runs a camera effect's own `openCamera` ([body]);
  /// a camera that effect opens through the SDK inside it is not refused. The
  /// pass is valid only until [body] completes: a timer or listener [body]
  /// left behind runs in the same zone, but finds the pass closed.
  @internal
  static Future<T> runAsEffectOwner<T>(Future<T> Function() body) async {
    final scope = _Scope(null);
    try {
      return await runZoned(body, zoneValues: {_ownerKey: scope});
    } finally {
      scope.open = false;
    }
  }

  /// @internal the service: runs one of its own camera calls ([body]); a
  /// refusal inside it goes to [report] (that room's diagnostics) only. Valid
  /// only until [body] completes, like [runAsEffectOwner].
  @internal
  static Future<T> runAsCaller<T>(void Function(String message) report, Future<T> Function() body) async {
    final scope = _Scope(report);
    try {
      return await runZoned(body, zoneValues: {_callerKey: scope});
    } finally {
      scope.open = false;
    }
  }

  static _Scope? _live(Object key) {
    final s = Zone.current[key];
    return s is _Scope && s.open ? s : null;
  }

  /// @internal the core, before a camera capture opens: throws
  /// [GravixCameraGuardException] when [video] (the `video` constraint) must be refused.
  @internal
  static void check(Object? video, {required String what}) {
    if (!_blocksVideo(video) || _live(_ownerKey) != null) return;
    final text = messageFor(what);
    logger.warning('[GravixCamera] $text');
    final report = 'camera guard: $what refused while an effect camera is live';
    final caller = _live(_callerKey);
    // the room that made the call hears it; a call from outside any room: every room with an effect camera
    final listeners = caller != null ? [caller.report] : List.of(_open.values);
    for (final onBlocked in listeners) {
      try {
        onBlocked?.call(report);
      } catch (_) {
        // a listener must never break the guard
      }
    }
    throw GravixCameraGuardException(what);
  }

  @visibleForTesting
  static void resetForTesting() {
    _open.clear();
    enabled = true;
  }
}

class _Scope {
  _Scope(this.report);
  final void Function(String message)? report;
  bool open = true;
}

/// A camera open refused by [GravixCameraGuard] (an effect camera is live).
class GravixCameraGuardException extends TrackCreateException {
  GravixCameraGuardException(this.what) : super(GravixCameraGuard.messageFor(what));

  /// The refused call (e.g. `getUserMedia`, `restartTrack`).
  final String what;
}

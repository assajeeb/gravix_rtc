// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

import 'dart:async';

import 'package:meta/meta.dart';

import '../gravix_log.dart';
import '../rtc_core/src/audio/audio_manager.dart';
import '../rtc_core/src/support/platform.dart';

/// The listener / seat playout profile of one `GravixRoomService` with
/// `recordableAudio: true` (0.14.0, Android).
///
/// Android's playback capture (what a screen recorder records as "internal
/// audio") never captures voice-communication audio. A listener (microphone
/// off) has no echo to cancel, so the room plays as media there; a seat (live
/// microphone) goes back to the voice-communication profile and
/// `MODE_IN_COMMUNICATION` BEFORE its capture opens, which the platform echo
/// cancellation needs. The way back to media waits [listenerDelay], so a quick
/// mute / unmute does not restart the playout twice.
///
/// Switches are serialised and the newest wish wins. The native side reports
/// what it really applied (`applied`: media | voice): a playout it could not
/// move (a local recording's interceptor, a failure, room music playing, no
/// answer within [AudioManager.androidPlayoutSwitchTimeout]) stays on voice,
/// and [mediaNow] says so. A listener switch refused while room music plays is
/// tried again after [musicRetry].
@internal
class GravixRecordablePlayout {
  GravixRecordablePlayout({
    Future<Map<String, Object?>?> Function(bool media, Object owner)? apply,
    this.listenerDelay = const Duration(milliseconds: 1200),
    this.musicRetry = const Duration(seconds: 3),
    bool Function()? isAndroid,
  }) : _apply = apply ?? ((media, owner) => AudioManager.instance.setAndroidMediaPlayout(media, owner: owner)),
       _isAndroid = isAndroid ?? (() => lkPlatformIs(PlatformType.android));

  final Future<Map<String, Object?>?> Function(bool media, Object owner) _apply;
  final bool Function() _isAndroid;

  /// How long the microphone stays off before the playout moves to media.
  final Duration listenerDelay;

  /// A listener switch the room music refused is tried again after this.
  final Duration musicRetry;

  bool _inRoom = false;
  bool? _target;
  bool? _applied;
  Timer? _listenerTimer;
  Future<void> _chain = Future<void>.value();

  /// Between [enterRoom] and [leaveRoom].
  bool get inRoom => _inRoom;

  /// The media (listener) profile is the applied one.
  bool get mediaNow => _applied == true;

  /// Connect: the first profile, before the room connects (the connect's
  /// session start then applies it). [seat]: the join publishes the mic.
  Future<void> enterRoom({required bool seat}) {
    if (!_isAndroid()) return Future<void>.value();
    _inRoom = true;
    _cancelTimer();
    return _set(!seat);
  }

  /// The microphone is about to go live: voice profile first.
  Future<void> toSeat() {
    if (!_inRoom) return Future<void>.value();
    _cancelTimer();
    return _set(false);
  }

  /// The microphone went off: media after [listenerDelay] unless it comes back.
  void toListenerSoon() => _armListener(listenerDelay);

  void _armListener(Duration after) {
    if (!_inRoom) return;
    _cancelTimer();
    if (_target == true && _applied == true) return;
    _listenerTimer = Timer(after, () {
      _listenerTimer = null;
      if (_inRoom) unawaited(_set(true));
    });
  }

  /// Leave: back to the voice profile, the default of every other room.
  Future<void> leaveRoom() {
    if (!_inRoom) return Future<void>.value();
    _inRoom = false;
    _cancelTimer();
    return _set(false);
  }

  void _cancelTimer() {
    _listenerTimer?.cancel();
    _listenerTimer = null;
  }

  Future<void> _set(bool media) {
    _target = media;
    return _chain = _chain.then((_) async {
      final want = _target;
      if (want == null || want == _applied) return;
      Map<String, Object?>? report;
      try {
        report = await _apply(want, this);
      } catch (e) {
        gravixDebugPrint('recordable audio: profile switch failed: $e');
      }
      // what the native side really applied; no answer = voice (the safe one)
      final applied = report?['applied'] == 'media';
      _applied = applied;
      gravixDebugPrint(
        'recordable audio: asked ${want ? 'listener (media)' : 'seat (voice)'}, '
        'applied ${applied ? 'media' : 'voice'}: $report',
      );
      if (want && !applied && report?['playout'] == 'refused: music' && _inRoom && _target == true) {
        _target = null;
        _armListener(musicRetry);
      }
    });
  }
}

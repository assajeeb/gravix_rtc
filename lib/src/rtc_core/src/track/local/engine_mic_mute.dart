// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

import 'package:meta/meta.dart';

import '../../logger.dart';
import '../../support/native.dart';
import '../../support/platform.dart';

/// Microphone mute inside the Android audio device module, with the recorder
/// left running.
///
/// Why (field 2026-09-30, Android): muting by disabling the mic track makes the
/// WebRTC engine (webrtc-sdk's stop-on-mute ADM, `WebRtcVoiceSendChannel::
/// MuteStream`) STOP the AudioRecord, and unmuting re-creates it. Closing and
/// re-opening a VOICE_COMMUNICATION input under a live call re-routes the voice
/// path on OEM audio HALs, and that interrupted the playout of the OTHER
/// participants: silent for a moment after each unmute, gone after rapid
/// toggling. With the track kept enabled the engine never sees a mute; the
/// module zeroes the captured PCM on its record thread instead
/// (`JavaAudioDeviceModule.setMicrophoneMute`, before any encoder or mixer), and
/// the native side also holds the music mixer, so nothing AUDIBLE is sent while
/// muted. The encoder keeps running on those zeros: packets still flow, at the
/// rate MicUplinkPause caps the sender to (~7 kbps measured 2026-10-02, was the
/// full 46-75 kbps before the cap).
///
/// The state is engine-wide (one audio device module per process), so it is
/// tracked here, released when the muted track stops, and cleared before any
/// new microphone capture starts.
class GravixEngineMicMute {
  GravixEngineMicMute._();

  static bool Function() _supported = _defaultSupported;
  static Future<bool> Function(bool mute) _setNative = Native.setMicrophoneMute;
  static Future<bool> Function(bool released, {bool waitOpen}) _setRecorderNative = _defaultSetRecorder;

  static Future<bool> _defaultSetRecorder(bool released, {bool waitOpen = false}) =>
      Native.setRecorderReleased(released, waitOpen: waitOpen);

  static bool _defaultSupported() => lkPlatformIs(PlatformType.android) && !lkPlatformIsTest();

  /// Whether the module's microphone mute is currently engaged by us.
  static bool get engaged => _engaged;
  static bool _engaged = false;

  /// The local audio track holding the mute (a `LocalAudioTrack`).
  @internal
  static Object? owner;

  /// Whether this platform mutes in the audio device module (Android).
  static bool get supported => _supported();

  /// Engages the module mute. Returns false (and engages nothing) when the
  /// platform or the native side cannot: the caller must then mute the old way.
  static Future<bool> engage() async {
    if (!_supported()) return false;
    bool ok;
    try {
      ok = await _setNative(true);
    } catch (e) {
      logger.warning('engine microphone mute failed: $e');
      ok = false;
    }
    _engaged = ok;
    return ok;
  }

  /// The hardware recorder is closed under the engaged mute (0.12.2, room music under a mute
  /// that releases the mic): the record thread delivers silence, the music mixer adds the music
  /// and clocks it. Only while [engaged].
  static bool get recorderReleased => _recorderReleased;
  static bool _recorderReleased = false;

  /// Closes the hardware recorder while the record thread keeps delivering frames. Needs the
  /// module mute ([engage]) first: it stays on for the whole release. False (nothing changed)
  /// when the native side refuses (no music mixer clocking the recorder, ...).
  static Future<bool> releaseRecorder() async {
    if (!_engaged || !_supported()) return false;
    if (_recorderReleased) return true;
    bool ok;
    try {
      ok = await _setRecorderNative(true);
    } catch (e) {
      logger.warning('recorder release failed: $e');
      ok = false;
    }
    _recorderReleased = ok;
    return ok;
  }

  /// Gives the recorder back. [waitOpen] (an unmute): returns once the reopened recorder
  /// records, false when it could not be reopened. Otherwise (the track was disabled first):
  /// waits for WebRTC to stop the record thread before the flag goes back, so no mic reopens;
  /// false when the thread was still running. True when nothing was released. Never throws.
  static Future<bool> restoreRecorder({required bool waitOpen}) async {
    if (!_recorderReleased) return true;
    _recorderReleased = false;
    try {
      return await _setRecorderNative(false, waitOpen: waitOpen);
    } catch (e) {
      logger.severe('recorder restore failed: $e');
      return false;
    }
  }

  /// After a failed reopen (the record thread fell back to no AudioRecord by itself): waits for
  /// the record thread to stop (the caller disabled the track) and puts the recorder flag back,
  /// so the next recording start opens a real microphone. Never throws.
  static Future<bool> reclaimRecorder() async {
    _recorderReleased = false;
    try {
      return await _setRecorderNative(false, waitOpen: false);
    } catch (e) {
      logger.severe('recorder reclaim failed: $e');
      return false;
    }
  }

  /// Releases the module mute if engaged. Never throws. A released recorder is given back first
  /// (after the record thread stopped): the module mute is the voice barrier while it is out.
  static Future<void> release() async {
    if (_recorderReleased && !await restoreRecorder(waitOpen: false)) {
      logger.warning('engine mute release: the record thread was still running when the recorder came back');
    }
    if (!_engaged) return;
    _engaged = false;
    owner = null;
    try {
      if (!await _setNative(false)) {
        logger.severe('engine microphone unmute was refused by the native side');
      }
    } catch (e) {
      logger.severe('engine microphone unmute failed: $e');
    }
  }

  @visibleForTesting
  static void debugReset({
    bool Function()? supported,
    Future<bool> Function(bool mute)? setNative,
    Future<bool> Function(bool released, {bool waitOpen})? setRecorder,
  }) {
    _supported = supported ?? _defaultSupported;
    _setNative = setNative ?? Native.setMicrophoneMute;
    _setRecorderNative = setRecorder ?? _defaultSetRecorder;
    _engaged = false;
    _recorderReleased = false;
    owner = null;
  }
}

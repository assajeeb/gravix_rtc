// Copyright 2024 LiveKit, Inc.
// Modifications Copyright 2024-2026 Gravity Compile
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'dart:async';

import 'package:flutter/services.dart' show PlatformException;

import 'package:collection/collection.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../../audio/audio_manager.dart';
import '../../events.dart';
import '../../exceptions.dart' show TrackCreateException;
import '../../internal/events.dart';
import '../../logger.dart';
import '../../options.dart';
import '../../stats/audio_source_stats.dart';
import '../../stats/stats.dart';
import '../../support/native.dart';
import '../../support/platform.dart';
import '../../types/other.dart';
import '../audio_management.dart';
import '../options.dart' as track_options;
import 'engine_mic_mute.dart';
import 'local.dart';
import 'mic_uplink_pause.dart';
import 'music_voice_mute.dart';
import '../../../../noise/gravix_noise_controller.dart' show GravixNoiseSuppression;

class LocalAudioTrack extends LocalTrack with AudioTrack, LocalAudioManagementMixin {
  // Options used for this track
  @override
  covariant track_options.AudioCaptureOptions currentOptions;

  AudioPublishOptions? lastPublishOptions;

  Future<void> setDeviceId(String deviceId) async {
    if (currentOptions.deviceId == deviceId) {
      return;
    }
    currentOptions = currentOptions.copyWith(deviceId: deviceId);
    if (!muted) {
      await restartTrack();
    }
  }

  /// Applies runtime audio processing options to this local audio track.
  ///
  /// On success, updates [currentOptions] and emits
  /// [LocalTrackOptionsUpdatedEvent]. When the native layer cannot apply the
  /// options, throws [track_options.AudioProcessingException] and leaves
  /// [currentOptions] unchanged.
  ///
  /// Experimental: this API may change in a future release.
  @experimental
  Future<void> setAudioProcessingOptions(track_options.AudioProcessingOptions options) async {
    final nextOptions = currentOptions.copyWith(processing: options);
    final response = await Native.setAudioProcessingOptions(mediaStreamTrack.id!, options.toMap());

    _throwIfAudioProcessingFailed(response);

    currentOptions = nextOptions;
    events.emit(LocalTrackOptionsUpdatedEvent(track: this, options: currentOptions));
  }

  num? _currentBitrate;
  num? get currentBitrate => _currentBitrate;

  AudioSenderStats? prevStats;

  /// This track is muted through [GravixEngineMicMute] (track enabled, recorder
  /// running, PCM zeroed in the audio device module) rather than disabled.
  bool _engineMuted = false;

  /// The track currently holding the engine-wide module mute.
  static LocalAudioTrack? get _engineMuteOwner => GravixEngineMicMute.owner as LocalAudioTrack?;
  static set _engineMuteOwner(LocalAudioTrack? t) => GravixEngineMicMute.owner = t;

  /// Mutes without stopping the Android recorder when [stopOnMute] is false.
  ///
  /// Disabling the track would make the engine stop the AudioRecord (and
  /// re-create it on unmute), which re-routes the voice path on OEM audio HALs
  /// and interrupts the OTHER participants' playout. Falls
  /// back to the disable path when the module mute is unavailable.
  ///
  /// Once muted, the RTP sender's bitrate is capped as well ([MicUplinkPause]):
  /// the zeroed audio costs ~7 kbps of uplink instead of the full publish rate.
  @override
  Future<bool> mute({bool stopOnMute = true}) async {
    if (muted) return false;
    // GRAVIX (0.12.1): a track whose mute releases the mic (stopAudioCaptureOnMute, the room
    // service's default) never takes a mute that keeps the capture: a stopOnMute: false caller
    // (a publish under way, a mic swap) gets a plain disable, and the capture closes once published
    final keepCapture = !stopOnMute && !currentOptions.stopAudioCaptureOnMute;
    // GRAVIX (0.12.2, owner 2026-11-28): room music playing on a mic whose mute releases the mic:
    // the voice-only mute below, with the HARDWARE recorder closed. The module zeroes the PCM
    // first, then the recorder is released while WebRTC's record thread keeps delivering frames
    // (silence + the music, clocked by the mixer). The publication stays live, not signalled.
    var releaseEngineAfter = false;
    if (currentOptions.stopAudioCaptureOnMute &&
        GravixMusicVoiceMute.releasedMic &&
        GravixEngineMicMute.supported &&
        GravixMusicVoiceMute.appliesTo(this)) {
      final previous = _engineMuteOwner;
      if (previous != null && !identical(previous, this)) await previous._leaveEngineMute();
      _engineMuteOwner = this;
      if (await GravixEngineMicMute.engage()) {
        if (await GravixEngineMicMute.releaseRecorder()) {
          _engineMuted = true;
          _voiceOnlyMuted = true;
          logger.info(
            'mic mute: voice-only with the recorder released (room music playing; the publication stays live)',
          );
          updateMuted(true, shouldSendSignal: false);
          return true;
        }
        // refused: the 0.12.1 mute (music silenced). The module mute stays on until the track is
        // disabled below: no voice frame in between
        logger.warning(
          'mic mute: recorder release refused; a mute that releases the mic (the music stops for the room)',
        );
        releaseEngineAfter = true;
      } else if (identical(_engineMuteOwner, this)) {
        _engineMuteOwner = null;
      }
    }
    if (releaseEngineAfter) {
      final did = await super.mute(stopOnMute: stopOnMute);
      if (did) await _uplinkPause.pause(sender);
      if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
      await GravixEngineMicMute.release();
      return did;
    }
    // Room music playing (gravix_rtc 0.4.10): a voice-only mute, whatever
    // stopOnMute says. The module zeroes the voice, the mixer keeps adding the
    // music, and the publication stays live on the wire (the SFU stops
    // forwarding a track signalled muted, which would cut the music): no
    // uplink cap, no mute signal. GravixRoomMusic turns it into a normal mute
    // when the music ends.
    if (keepCapture && GravixEngineMicMute.supported && GravixMusicVoiceMute.appliesTo(this)) {
      final previous = _engineMuteOwner;
      if (previous != null && !identical(previous, this)) await previous._leaveEngineMute();
      _engineMuteOwner = this; // before the wait: no other track may release it meanwhile
      if (await GravixEngineMicMute.engage()) {
        _engineMuted = true;
        _voiceOnlyMuted = true;
        logger.info('mic mute: voice-only (room music playing; the publication stays live)');
        updateMuted(true, shouldSendSignal: false);
        return true;
      }
      if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
    }
    if (keepCapture && GravixEngineMicMute.supported) {
      final previous = _engineMuteOwner;
      if (previous != null && !identical(previous, this)) await previous._leaveEngineMute();
      _engineMuteOwner = this; // before the wait: no other track may release it meanwhile
      if (await GravixEngineMicMute.engage()) {
        _engineMuted = true;
        // after the PCM is zeroed: a refused cap then only costs uplink
        await _uplinkPause.pause(sender);
        updateMuted(true, shouldSendSignal: true);
        return true;
      }
      if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
    }
    // 2026-11-30: a mute that releases the mic right after a publish (the app's mute just after
    // the join's publish, an off tap while the publish was out): WebRTC starts recording the new
    // send stream ~300 ms after the publish returned (Redmi 2026-11-28), and a stop before that
    // start left the OS recorder open, as for a mic published muted (0.12.2). Muted with the
    // capture kept, then the close that waits for that start. Rollback:
    // [gravixCloseAfterRecentPublish] false.
    // (only while WebRTC has not started that recording yet: once it runs, the disable below IS
    // the mute change that stops it, and the close would wait out its start for nothing and
    // reopen the recorder for its toggle)
    if (stopOnMute &&
        currentOptions.stopAudioCaptureOnMute &&
        gravixCloseAfterRecentPublish &&
        GravixEngineMicMute.supported &&
        _gravixPublishedRecently &&
        (await gravixRecorderState())?['nativeStart'] == false) {
      final did = await super.mute(stopOnMute: false);
      if (did) {
        await _uplinkPause.pause(sender);
        await gravixCloseMutedCapture();
      }
      return did;
    }
    final did = await super.mute(stopOnMute: stopOnMute);
    if (did) await _uplinkPause.pause(sender);
    return did;
  }

  /// GRAVIX (2026-11-30): a mute that releases the mic within [gravixRecentPublishWindow] of this
  /// track's publish closes the recorder the 0.12.2 way (waits for WebRTC's recording start).
  /// False: a plain stop, as before.
  static bool gravixCloseAfterRecentPublish = true;

  /// GRAVIX (2026-11-30, device): see [gravixCloseDetachedRecorder]. False: the detached republish
  /// is left as it is (the OS recorder WebRTC starts for it stays open while muted).
  static bool gravixCloseDetachedRepublish = true;

  /// How long after a publish WebRTC may still start recording it (device: ~300 ms; the close's
  /// own wait for that start is 1.5 s).
  static Duration gravixRecentPublishWindow = const Duration(seconds: 2);

  Stopwatch? _gravixSincePublish;
  bool get _gravixPublishedRecently {
    final w = _gravixSincePublish;
    return w != null && w.elapsed < gravixRecentPublishWindow;
  }

  /// The sender's bitrate is restored BEFORE the microphone goes live again
  /// (engine mute released / track enabled), so the first spoken word is not
  /// squeezed through the muted cap.
  @override
  Future<bool> unmute({bool stopOnMute = true}) async {
    // 2026-11-30: the detached republish's recorder close restarts the capture itself
    final closing = _gravixDetachedClosing;
    if (closing != null) await closing;
    if (!muted) return false;
    if (_voiceOnlyMuted) {
      // the wire never saw the mute: no signal, no cap to lift
      // (2026-11-30, device: the wire stays live through the awaits below - [wireMuted] would
      // otherwise read "muted" between the flag and updateMuted, and a participant update landing
      // there, e.g. the echo of the voice-muted attribute write, made the reconcile signal a mute
      // this unmute never takes back)
      _gravixVoiceUnmuting++;
      try {
        return await _gravixLeaveVoiceOnlyMute();
      } finally {
        _gravixVoiceUnmuting--;
      }
    }
    // A failed restore is logged (severe) and the unmute still goes ahead: the
    // user asked to be heard, and low-rate audio beats none.
    await _uplinkPause.resume(sender);
    if (_engineMuted) {
      _engineMuted = false;
      if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
      await GravixEngineMicMute.release();
      await enable(); // it stayed enabled; a no-op unless something else disabled it
      updateMuted(false, shouldSendSignal: true);
      return true;
    }
    return super.unmute(stopOnMute: stopOnMute);
  }

  /// The voice-only part of [unmute] (its wire stays live meanwhile).
  int _gravixVoiceUnmuting = 0;

  /// GRAVIX (2026-11-30, device): [wireMuted] stays false while a voice-only mute is undone (see
  /// [unmute]). False: as before (a participant update during the unmute can signal a mute).
  static bool gravixVoiceUnmuteKeepsWire = true;
  Future<bool> _gravixLeaveVoiceOnlyMute() async {
    _voiceOnlyMuted = false;
    _engineMuted = false;
    if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
    // 0.12.2: a released recorder is reopened first, still under the module mute
    if (GravixEngineMicMute.recorderReleased && !await GravixEngineMicMute.restoreRecorder(waitOpen: true)) {
      // the record thread gave up on AudioRecord (and turned the flag off itself): a stream stop
      // + start, still under the module mute, makes WebRTC open a fresh recorder
      logger.severe('mic unmute: the recorder could not be reopened; restarting the recording');
      await disable();
      if (!await GravixEngineMicMute.reclaimRecorder()) {
        logger.severe('mic unmute: the record thread did not stop; the microphone may stay silent');
      }
    }
    await GravixEngineMicMute.release();
    await enable();
    updateMuted(false, shouldSendSignal: false);
    return true;
  }

  final _uplinkPause = MicUplinkPause();

  /// Muted for the user (voice zeroed in the audio device module) while the
  /// publication stays live for room music. See [mute].
  bool _voiceOnlyMutedValue = false;
  bool get _voiceOnlyMuted => _voiceOnlyMutedValue;

  /// GRAVIX (0.12.3): every change is reported to [gravixOnVoiceOnlyChanged] (set by the local
  /// participant that publishes this track), because the room's speaker levels under a voice-only
  /// mute are the song's: the host's attribute (`kGravixVoiceMutedAttribute`) and its own speaker
  /// view follow this flag, wherever it flips (mute / unmute, music start or end under a mute, a
  /// refused engine mute on a new session). A plain callback, not a track event: one more
  /// listener on every track shifted the dispose timing of the publication's track listener
  /// (gulf_084_regressions "F ... after the app's own disconnect" failed with it).
  set _voiceOnlyMuted(bool v) {
    if (_voiceOnlyMutedValue == v) return;
    _voiceOnlyMutedValue = v;
    gravixOnVoiceOnlyChanged?.call();
  }

  /// GRAVIX (0.12.3): see the [_voiceOnlyMuted] setter.
  @internal
  void Function()? gravixOnVoiceOnlyChanged;

  /// Whether the current mute is a voice-only mute (room music playing).
  bool get voiceOnlyMuted => _voiceOnlyMuted;

  /// The mute state the server should have: a voice-only mute is not one.
  @override
  bool get wireMuted =>
      (muted && !_voiceOnlyMuted && (_gravixVoiceUnmuting == 0 || !gravixVoiceUnmuteKeepsWire)) || gravixMuteComing;

  @override
  bool get gravixMuteKeepsCapture => _engineMuted || _voiceOnlyMuted;

  /// Room music started while this track is muted: keeps the voice muted and
  /// puts the track back on the wire (the caller sends the unmute signal).
  /// Returns false when the platform cannot mute in the audio device module;
  /// the track is then left as it was.
  @internal
  Future<bool> enterMusicVoiceMute() async {
    if (!muted || _voiceOnlyMuted) return muted;
    if (!GravixEngineMicMute.supported) return false;
    if (!_engineMuted) {
      // a disabled (stopOnMute) mute: zero the voice in the module FIRST, then
      // bring the capture back, so not one frame of voice goes out
      final previous = _engineMuteOwner;
      if (previous != null && !identical(previous, this)) await previous._leaveEngineMute();
      _engineMuteOwner = this;
      if (!await GravixEngineMicMute.engage()) {
        if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
        return false;
      }
      if (!isActive) await restartTrack();
      await enable();
      _engineMuted = true;
    }
    await _uplinkPause.resume(sender);
    _voiceOnlyMuted = true;
    return true;
  }

  /// 0.12.2: room music starts on a mic muted with its capture RELEASED (a mute that releases the
  /// mic, no recorder): the mixer needs a running capture, so it comes back under the module mute
  /// first (not one frame of voice), enabled. [voiceOnly]: the voice-only mute (the room gets the
  /// music; the caller unmutes the wire and releases the hardware recorder once the music runs).
  /// Otherwise (rollback, music silenced by the mute): an engine mute, the wire stays muted, and
  /// [gravixEndMusicCapture] closes the capture when the music ends. False: nothing changed.
  @internal
  Future<bool> gravixCaptureForMusic({required bool voiceOnly}) async {
    if (!muted || isActive || _engineMuted || _voiceOnlyMuted) return false;
    if (!currentOptions.stopAudioCaptureOnMute || !GravixEngineMicMute.supported || sender == null) return false;
    final previous = _engineMuteOwner;
    if (previous != null && !identical(previous, this)) await previous._leaveEngineMute();
    _engineMuteOwner = this;
    if (!await GravixEngineMicMute.engage()) {
      if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
      return false;
    }
    try {
      await restartTrack();
      await enable();
    } catch (e) {
      logger.warning('mic mute: the capture for the music did not start: $e');
      await disable();
      if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
      await GravixEngineMicMute.release();
      await gravixCloseMutedCapture();
      return false;
    }
    _engineMuted = true;
    if (voiceOnly) {
      await _uplinkPause.resume(sender);
      _voiceOnlyMuted = true;
    }
    logger.info('mic mute: capture back under the module mute for room music (voiceOnly: $voiceOnly)');
    return true;
  }

  /// 0.12.2: the music that [gravixCaptureForMusic] started a capture for (rollback, engine mute)
  /// ended with the mic still muted: the capture closes again, as the mute that releases the mic.
  /// Also the voice-only released mute that [leaveMusicVoiceMute] left disabled but started: its
  /// capture closes too (the app's recording start would keep the recorder thread).
  @internal
  Future<void> gravixEndMusicCapture() async {
    if (!muted || _voiceOnlyMuted || !currentOptions.stopAudioCaptureOnMute) return;
    if (_engineMuted) {
      if (!identical(_engineMuteOwner, this)) return;
      await disable(); // the stream mute change: WebRTC stops its recording, still under the module mute
      _engineMuted = false;
      _engineMuteOwner = null;
      await GravixEngineMicMute.release();
    } else if (!isActive) {
      return;
    }
    await gravixCloseMutedCapture();
    logger.info('mic mute: music ended under the mute; the capture is released again');
  }

  /// Room music ended while voice-only muted: becomes a normal (module) mute,
  /// uplink capped; the caller sends the mute signal. Returns whether it was
  /// voice-only muted.
  @internal
  Future<bool> leaveMusicVoiceMute() async {
    if (!_voiceOnlyMuted) return false;
    _voiceOnlyMuted = false;
    if (GravixEngineMicMute.recorderReleased && identical(_engineMuteOwner, this)) {
      // 0.12.2: the mute that releases the mic, as without music: the track disabled first (WebRTC
      // stops its record thread on that stream mute change), then the recorder flag back once
      // the thread is gone (no mic reopens), then the module mute off. The track stays (disabled,
      // no recorder): the session's restore (processing, DTX) still applies to it, and the
      // unmute restarts the capture as after any such mute
      await disable();
      _engineMuted = false;
      _engineMuteOwner = null;
      if (!await GravixEngineMicMute.restoreRecorder(waitOpen: false)) {
        logger.warning('music end under a released mute: the record thread was still running');
      }
      await GravixEngineMicMute.release();
      await _uplinkPause.pause(sender);
      logger.info('mic mute: music ended under a released mute; a mute that releases the mic now');
      return true;
    }
    await _uplinkPause.pause(sender);
    return true;
  }

  /// Whether the muted-uplink bitrate cap is applied.
  @visibleForTesting
  bool get uplinkCapped => _uplinkPause.capped;

  /// A republish while muted (RED auto, full reconnect) creates a NEW sender,
  /// which starts uncapped: `publication.mute()` on an already-muted track is a
  /// no-op, so the cap is re-applied here. Not gated on super's result: a
  /// full reconnect re-publishes without unpublishing first.
  @override
  Future<bool> onPublish() async {
    final did = await super.onPublish();
    _gravixSincePublish = Stopwatch()..start();
    // GRAVIX (2026-11-04): a new session reads the mute back from the module, not from memory.
    // Refused, this track goes silent the old way: it must not be live on the new session.
    if (_engineMuted && !await GravixEngineMicMute.engage()) {
      logger.severe('mic mute: the engine mute was refused on the new session; disabling the track');
      await disable();
      _engineMuted = false;
      // 0.12.2: a released recorder comes back (once the disable stopped the record thread)
      await GravixEngineMicMute.restoreRecorder(waitOpen: false);
      if (_voiceOnlyMuted) {
        _voiceOnlyMuted = false;
        // now a plain mute, which the wire has to know
        updateMuted(false, shouldNotify: false);
        updateMuted(true, shouldSendSignal: true);
      }
      if (identical(_engineMuteOwner, this)) _engineMuteOwner = null;
    }
    if (wireMuted) await _uplinkPause.pause(sender);
    return did;
  }

  @override
  Future<bool> onUnpublish() async {
    _gravixSincePublish = null;
    _uplinkPause.forget();
    return super.onUnpublish();
  }

  /// Converts an engine mute into a plain disabled track and releases the
  /// module mute (the track stays muted, and silent).
  Future<void> _leaveEngineMute() async {
    if (!_engineMuted) return;
    await disable();
    _engineMuted = false;
    _voiceOnlyMuted = false;
    // GRAVIX (0.8.4): only its own: a newer track's mute in the module stays
    if (!identical(_engineMuteOwner, this)) return;
    _engineMuteOwner = null;
    await GravixEngineMicMute.release();
  }

  /// Whether this track's [startCapture] started the audio device module's
  /// recorder itself (the explicit start, `startLocalRecording`).
  bool _explicitRecording = false;

  @override
  Future<bool> stop() async {
    await _leaveEngineMute();
    final did = await super.stop();
    // GRAVIX(0.4.12, field 2026-10-06): the explicit start is a pre-warm that
    // WebRTC never adopts unless the track gets published and the engine starts
    // recording. A track stopped without that (a failed publish, a republish
    // that lost the race with a leave) left the Android recorder running after
    // the engine's StopRecording/Terminate: the microphone stayed open after
    // the leave. Released here; a recorder WebRTC itself is running is left
    // alone by the native side.
    if (_explicitRecording) {
      _explicitRecording = false;
      await gravixReleaseExplicitRecording();
    }
    return did;
  }

  /// GRAVIX (0.12.2, Tuki QA 2026-11-28): closes the mic of a track that was PUBLISHED while
  /// already muted (a mic swap on room music start / stop, a muted join mic).
  ///
  /// Stopping the track is not enough on Android: WebRTC starts the recorder when the send
  /// stream is added, muted or not, and stops it only on a mute CHANGE of the streams
  /// (AudioState::OnMuteStreamChanged). A plain mute is such a change; a track disabled before
  /// its publish never makes one, and its recorder stayed open (OS mic indicator on) after
  /// [stop]. So the stream is unmuted and muted again once, with the PCM zeroed in the audio
  /// device module meanwhile (no voice in that window), then the track stops.
  ///
  /// A mute that keeps the capture (engine / voice-only) is left as it is.
  @internal
  Future<void> gravixCloseMutedCapture() async {
    if (!muted || gravixMuteKeepsCapture) return;
    if (isActive && GravixEngineMicMute.supported) {
      // (an unmute during the waits below owns the track: see _closeRecorderUnderEngineMute)
      final engagedHere = !GravixEngineMicMute.engaged && await GravixEngineMicMute.engage();
      if (GravixEngineMicMute.engaged) {
        await _closeRecorderUnderEngineMute();
      } else {
        logger.warning('mic mute: no engine mute for the recorder close; the recorder may stay open');
      }
      if (engagedHere) await GravixEngineMicMute.release();
    }
    // 2026-11-30: unmuted while the close waited for the engine: the unmute owns the capture now
    if (!muted || gravixMuteKeepsCapture) {
      logger.info('mic mute: unmuted during the recorder close; the capture stays');
      return;
    }
    await stop();
    if (GravixEngineMicMute.supported) {
      final gone = await _waitRecorder((s) => s['thread'] == false, const Duration(seconds: 1));
      if (gone == false) logger.warning('mic mute: the record thread still runs after the close');
    }
  }

  /// GRAVIX (2026-11-30, device: Infinix, 3/3): a mic republished muted with no capture (a mute that
  /// released the mic, then a rejoin) goes out as a send stream with no track. WebRTC starts its
  /// recording for that stream too, and the stream never changes its mute afterwards, so the OS
  /// recorder stayed open for the whole mute (the SDK said muted, no capture). Once the engine
  /// started it, a capture is opened under the module mute (no voice), attached, and the 0.12.2
  /// toggle closes the recorder; then the capture stops again. Android only; nothing when the
  /// engine never started recording. Rollback: [gravixCloseDetachedRepublish].
  @internal
  Future<void> gravixCloseDetachedRecorder() {
    // one at a time, and an unmute waits for it (see [unmute]): both would restart the capture,
    // and two restarts in flight orphan one open microphone
    final running = _gravixDetachedClosing;
    if (running != null) return running;
    final c = _gravixCloseDetached();
    _gravixDetachedClosing = c;
    return c.whenComplete(() {
      if (identical(_gravixDetachedClosing, c)) _gravixDetachedClosing = null;
    });
  }

  Future<void>? _gravixDetachedClosing;

  Future<void> _gravixCloseDetached() async {
    if (!gravixCloseDetachedRepublish || !GravixEngineMicMute.supported) return;
    if (!muted || isActive || gravixMuteKeepsCapture || !currentOptions.stopAudioCaptureOnMute || sender == null) {
      return;
    }
    final started = await _waitRecorder((s) => s['nativeStart'] == true, const Duration(milliseconds: 1500));
    if (started != true || !muted || isActive) return;
    final engagedHere = !GravixEngineMicMute.engaged && await GravixEngineMicMute.engage();
    if (!GravixEngineMicMute.engaged) {
      logger.warning('mic mute: no engine mute for the detached recorder close; the recorder stays open');
      return;
    }
    try {
      logger.info('mic mute: the muted republish without a capture started the recorder; closing it');
      await restartTrack(); // the capture attached: a stream mute change, PCM zeroed by the module mute
      if (!muted) return; // unmuted meanwhile: the capture is the unmute's now
      await _closeRecorderUnderEngineMute();
    } catch (e) {
      logger.warning('mic mute: the detached recorder close failed: $e');
    } finally {
      if (engagedHere) await GravixEngineMicMute.release();
    }
    if (muted && !gravixMuteKeepsCapture && isActive) {
      await stop();
      final gone = await _waitRecorder((s) => s['thread'] == false, const Duration(seconds: 1));
      if (gone == false) logger.warning('mic mute: the record thread still runs after the detached close');
    }
  }

  /// Reads WebRTC's recorder state (Android). Tests replace it.
  @visibleForTesting
  static Future<Map<String, bool>?> Function() gravixRecorderState = Native.recorderNativeState;

  /// Polls [gravixRecorderState] every 20 ms until [ok] holds: true, false at the
  /// timeout, null when the state is unreadable.
  static Future<bool?> _waitRecorder(bool Function(Map<String, bool> s) ok, Duration timeout) async {
    final end = DateTime.now().add(timeout);
    while (true) {
      final s = await gravixRecorderState();
      if (s == null) return null;
      if (ok(s)) return true;
      if (!DateTime.now().isBefore(end)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  /// The stream mute toggle that makes WebRTC stop its recording (AudioState
  /// OnMuteStreamChanged), under the engine mute so nothing is heard.
  ///
  /// Device 2026-11-28 (Redmi, runs 12/13): WebRTC starts the recording of a
  /// new send stream ~300 ms AFTER the publish returns (AddSendingStream); a
  /// toggle before that start changed nothing and the recorder stayed open. So:
  /// wait for the engine's start (up to 1.5 s), toggle, and check that it
  /// stopped and stays stopped (250 ms); at most 3 rounds.
  Future<void> _closeRecorderUnderEngineMute() async {
    for (var round = 1; round <= 3; round++) {
      final started = await _waitRecorder((s) => s['nativeStart'] == true, const Duration(milliseconds: 1500));
      // 2026-11-30: unmuted meanwhile: no toggle (its disable would silence the unmuted mic)
      if (!muted) return;
      try {
        await enable();
      } finally {
        if (muted) await disable();
      }
      if (started == null) {
        logger.info('mic mute: recorder of the muted publish closed (toggle; recorder state unreadable)');
        return;
      }
      final stopped = await _waitRecorder((s) => s['nativeStart'] == false, const Duration(seconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final still = await _waitRecorder((s) => s['nativeStart'] == false, Duration.zero);
      if (stopped == true && still == true) {
        logger.info('mic mute: recorder of the muted publish closed (round $round, engine start seen: $started)');
        return;
      }
      logger.warning('mic mute: the engine still records after round $round; retrying');
    }
    logger.severe('mic mute: the engine kept the recorder after 3 rounds');
  }

  @override
  Future<void> startCapture() async {
    // A new microphone capture never inherits a stale module mute (it is
    // engine-wide): a still-muted older track is turned into a disabled one.
    final owner = _engineMuteOwner;
    if (owner != null && !identical(owner, this)) await owner._leaveEngineMute();
    if (GravixEngineMicMute.engaged && _engineMuteOwner == null) await GravixEngineMicMute.release();
    await super.startCapture();
    if (_gravixExplicitRecordingSupported()) {
      // Recording can start before any policy push (pre-connect audio,
      // pre-join mic). Hand native the resolved Dart policy first (cache-only
      // while the engine is idle), so the session is not left to the native
      // built-in preset (0.4.15, upstream 2.12.0 -9001 fix). iOS only.
      await AudioManager.instance.ensureAppleAudioSessionPolicy();
      // Match Swift: start the ADM before publishing so capture-time audio
      // processing options are applied before WebRTC opens the microphone.
      final args = <String, dynamic>{
        ...currentOptions.processing.toMap(),
        // GRAVIX (2026-10-13): who starts the Android record thread
        // (GravixAndroidRecorder; the native side's default is the capture start)
        if (_gravixExplicitRecordingIsAndroid()) 'gravixStartRecordThread': GravixAndroidRecorder.startThreadAtCapture,
      };
      if (await gravixStartExplicitRecording(() => Native.startLocalRecording(args))) {
        _explicitRecording = true;
      }
    }
  }

  @override
  Future<bool> monitorStats() async {
    if (events.isDisposed || !isActive) {
      _currentBitrate = 0;
      return false;
    }
    try {
      final stats = await getSenderStats();

      if (stats != null && prevStats != null && sender != null) {
        final bitrate = computeBitrateForSenderStats(stats, prevStats);
        _currentBitrate = bitrate;
        events.emit(AudioSenderStatsEvent(stats: stats, currentBitrate: bitrate));
      }

      prevStats = stats;
    } catch (e) {
      logger.warning('failed to get sender stats: $e');
      return false;
    }
    return true;
  }

  Future<AudioSenderStats?> getSenderStats() async {
    if (sender == null) {
      return null;
    }

    late List<rtc.StatsReport> stats;
    try {
      stats = await gravixTrackStats();
    } catch (e) {
      rethrow;
    }

    return audioSenderStatsFrom(stats);
  }

  // private constructor
  @internal
  LocalAudioTrack(TrackSource source, rtc.MediaStream stream, rtc.MediaStreamTrack track, this.currentOptions)
    : super(TrackType.AUDIO, source, stream, track);

  /// Creates a new audio track from the default audio input device.
  static Future<LocalAudioTrack> create([track_options.AudioCaptureOptions? options]) async {
    final base = options ?? const track_options.AudioCaptureOptions();
    // GRAVIX (noise suppression, 2026-10-21): while our NS runs, WebRTC's
    // software NS / AGC (and the Android platform NS) are decided here, before
    // the capture starts (unchanged when Gravix NS is off or not configured).
    options = GravixNoiseSuppression.instance.adjustCapture(base);
    final stream = await LocalTrack.createStream(options);

    final track = LocalAudioTrack(TrackSource.microphone, stream, stream.getAudioTracks().first, options);
    GravixNoiseSuppression.instance.trackCreated(track, base);

    try {
      if (options.processor != null) {
        await track.setProcessor(options.processor);
      }
    } catch (error, stackTrace) {
      try {
        await track.stop();
      } catch (stopError) {
        logger.warning('failed to stop audio track after processor setup failure: $stopError');
      }
      Error.throwWithStackTrace(error, stackTrace);
    }

    return track;
  }
}

/// GRAVIX (2026-10-13): who starts the Android recorder's record thread.
///
/// The explicit start at a microphone capture (`startLocalRecording`, see
/// [LocalAudioTrack.startCapture]) pre-warms the Android recorder: it applies
/// the platform audio processing options, installs the room-music mixer hook,
/// creates the AudioRecord AND starts its record thread, which the engine
/// adopts when the track is published. Field (an Android phone, 2026-10-13, 1 of ~15
/// host joins): SIGABRT in AudioRecordJava, a libc++ hardening assertion (span
/// index out of range) under `WebRtcAudioRecord.nativeDataIsRecorded`. The adoption
/// is racy: WebRtcAudioRecord.initRecording marks the native init done and
/// caches the direct buffer BEFORE the native side has set its frames per
/// buffer, and the running record thread delivered a buffer in that gap
/// (`direct buffer capacity: 1920` 17.958, abort 17.959, `frames_per_buffer:
/// 480` 17.960).
///
/// [startThreadAtCapture] false: the capture start only prepares the recorder
/// (options, mixer hook, AudioRecord) and the engine starts its thread in its
/// own StartRecording, after its InitRecording finished; nothing runs before
/// the native side is ready. The cost: the AudioRecord's start (about 150 ms
/// on that phone) is paid when the engine starts recording instead of ahead of
/// it. Set it before the first microphone capture. Android only; true (the
/// default) is the behaviour before.
abstract final class GravixAndroidRecorder {
  static bool startThreadAtCapture = true;
}

/// Runs the explicit audio-recording start. Returns false, and the caller goes
/// on, when the platform has no such start (no native implementation: the audio
/// device then starts when the track is published, as it always did); a real
/// processing failure still throws. 2026-09-27: treating "not implemented" as a
/// failure made every mic publish fail on Android.
///
/// The native plugin now implements the start on Android and iOS. On iOS the
/// audio device module can also report audio-session trouble
/// (`audioSessionConfigureFailed`, `audioSessionInvalidCategory`): those fall
/// back the same way, because the publish-time start is what 0.3.1 always
/// relied on. A missing microphone permission (`deviceAccessDenied`) is not
/// something a later start can fix, so it fails the track as a
/// [TrackCreateException] instead of being reported as an audio processing
/// failure.
/// Tests: the platform the explicit recording start/release pretend to run on
/// (null = the real one; under `flutter test` the explicit start is off).
@visibleForTesting
PlatformType? gravixExplicitRecordingDebugPlatform;

bool _gravixExplicitRecordingSupported() {
  final p = gravixExplicitRecordingDebugPlatform;
  if (p != null) return const [PlatformType.iOS, PlatformType.macOS, PlatformType.android].contains(p);
  return lkPlatformSupportsExplicitAudioRecordingStart();
}

bool _gravixExplicitRecordingIsAndroid() {
  final p = gravixExplicitRecordingDebugPlatform;
  if (p != null) return p == PlatformType.android;
  return lkPlatformIs(PlatformType.android);
}

/// Releases a recorder pre-warmed by the explicit start that WebRTC never
/// took over (0.4.12). Android only: `requestStopRecording` stops the Java
/// recorder only while the engine itself is not recording, so it can never cut
/// a live published microphone. iOS's `stopLocalRecording` stops the audio
/// engine unconditionally, so it is not called there. Never throws.
@internal
Future<void> gravixReleaseExplicitRecording() async {
  final p = gravixExplicitRecordingDebugPlatform;
  final android = p != null
      ? p == PlatformType.android
      : _gravixExplicitRecordingSupported() && lkPlatformIs(PlatformType.android);
  if (!android) return;
  try {
    await Native.stopLocalRecording();
  } catch (e) {
    logger.warning('releasing the explicit audio recording failed: $e');
  }
}

@visibleForTesting
Future<bool> gravixStartExplicitRecording(Future<void> Function() start) async {
  try {
    await start();
    return true;
  } on PlatformException catch (error) {
    switch (error.code) {
      case 'audioSessionConfigureFailed':
      case 'audioSessionInvalidCategory':
        logger.warning('explicit audio recording start failed (${error.code}); the track starts the device on publish');
        return false;
      case 'deviceAccessDenied':
        throw TrackCreateException(error.message ?? 'Microphone permission is not granted');
    }
    if (_gravixExplicitRecordingIsAndroid()) {
      // 0.4.15 (field report 2026-10-10 item 7c; upstream client SDK 2.12.0):
      // on Android the explicit start is only a recorder pre-warm. WebRTC
      // opens the recorder again when the track is published and reports its
      // own errors there, so no answer from the pre-warm (the native side now
      // answers success even when preparing failed; an older or foreign
      // native side may still say applyFailed) may abort the microphone
      // capture with an AudioProcessingException the options never caused.
      logger.warning(
        'explicit audio recording pre-warm failed (${error.code}); the track starts the device on publish',
      );
      return false;
    }
    final reason = _audioProcessingFailureReason(error.code);
    if (reason == track_options.AudioProcessingFailureReason.platformUnavailable) {
      logger.fine('explicit audio recording start unavailable; the track starts the device on publish');
      return false;
    }
    throw track_options.AudioProcessingException(reason, error.message ?? '');
  }
}

void _throwIfAudioProcessingFailed(Map<String, dynamic> response) {
  final code = response['code'] as String?;
  final message = (response['message'] as String?) ?? '';

  final reason = _audioProcessingFailureReason(code);
  switch (code) {
    case 'applied':
    case 'stored':
      return;
    case 'rejectedInvalidCombination':
    case 'rejectedPlatformUnavailable':
    case 'applyFailed':
    case 'unknown':
    case 'rejectedRemoteTrack':
      throw track_options.AudioProcessingException(reason, message);
    default:
      throw track_options.AudioProcessingException(
        track_options.AudioProcessingFailureReason.unknown,
        _unknownAudioProcessingMessage(code, message),
      );
  }
}

track_options.AudioProcessingFailureReason _audioProcessingFailureReason(String? code) {
  switch (code) {
    case 'rejectedInvalidCombination':
      return track_options.AudioProcessingFailureReason.invalidCombination;
    case 'rejectedPlatformUnavailable':
      return track_options.AudioProcessingFailureReason.platformUnavailable;
    case 'applyFailed':
      return track_options.AudioProcessingFailureReason.applyFailed;
    default:
      return track_options.AudioProcessingFailureReason.unknown;
  }
}

String _unknownAudioProcessingMessage(String? code, String message) {
  final trimmed = message.trim();
  if (trimmed.isNotEmpty) {
    return trimmed;
  }
  if (code != null && code.isNotEmpty) {
    return 'Unknown audio processing result code: $code.';
  }
  return '';
}

/// The sender stats of a published audio track from its getStats() reports.
///
/// GRAVIX 2026-09-29: packetsLost / roundTripTime / jitter are what the REMOTE
/// receiver (the SFU) reports back about our uplink: the `remote-inbound-rtp`
/// report (matched by the outbound-rtp `remoteId`, or its `localId`), as the video
/// path already did. They used to be read from `outbound-rtp`, which has none of
/// them: the Kuwait tester's app showed 0 % loss and no RTT while doh1 measured
/// ~15 % uplink loss. Null (not 0) until the first RTCP receiver report arrives.
AudioSenderStats? audioSenderStatsFrom(List<rtc.StatsReport> stats) {
  AudioSenderStats? senderStats;
  for (var v in stats) {
    if (v.type == 'outbound-rtp') {
      senderStats ??= AudioSenderStats(v.id, v.timestamp);
      senderStats.packetsSent = getNumValFromReport(v.values, 'packetsSent');
      senderStats.bytesSent = getNumValFromReport(v.values, 'bytesSent');

      final remoteId = getStringValFromReport(v.values, 'remoteId');
      final r =
          stats.firstWhereOrNull((e) => remoteId != null && e.id == remoteId) ??
          stats.firstWhereOrNull((e) => e.type == 'remote-inbound-rtp' && e.values['localId'] == v.id);
      if (r != null) {
        senderStats.packetsLost = getNumValFromReport(r.values, 'packetsLost');
        senderStats.roundTripTime = getNumValFromReport(r.values, 'roundTripTime');
        senderStats.jitter = getNumValFromReport(r.values, 'jitter');
        senderStats.remoteReportMarker = remoteReportMarkerFrom(r.timestamp, r.values);
      }

      final c = stats.firstWhereOrNull((element) => element.type == 'codec');
      if (c != null) {
        senderStats.mimeType = getStringValFromReport(c.values, 'mimeType');
        senderStats.payloadType = getNumValFromReport(c.values, 'payloadType');
        senderStats.channels = getNumValFromReport(c.values, 'channels');
        senderStats.clockRate = getNumValFromReport(c.values, 'clockRate');
      }
    } else if (v.type == 'media-source') {
      senderStats ??= AudioSenderStats(v.id, v.timestamp);
      senderStats.audioSourceStats = AudioSourceStats.fromReport(v);
    }
  }
  return senderStats;
}

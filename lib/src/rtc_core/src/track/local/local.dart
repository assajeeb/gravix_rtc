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

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../../audio/audio_engine_error.dart';
import '../../audio/audio_frame_capture.dart';
import '../../events.dart';
import '../../exceptions.dart';
import '../../extensions.dart';
import '../../internal/events.dart';
import '../../logger.dart';
import '../../participant/remote.dart';
import '../../support/gravix_camera_guard.dart';
import '../../support/native.dart';
import '../../support/platform.dart';
import '../../types/other.dart';
import '../options.dart';
import '../processor.dart';
import '../processor_native.dart' if (dart.library.js_interop) '../processor_web.dart';
import '../remote/audio.dart';
import '../remote/video.dart';
import '../track.dart';
import '../video_track_view_registration.dart';
import 'audio.dart';
import 'video.dart';
import '../../support/gravix_native_gate.dart';

/// Used to group [LocalVideoTrack] and [RemoteVideoTrack].
mixin VideoTrack on Track {
  /// The views attached to this track. Set by [VideoTrackRenderer] and read by
  /// the visibility observer to compute adaptive-stream dimensions.
  @internal
  final List<VideoTrackViewRegistration> viewRegistrations = [];

  @internal
  VoidCallback? onVideoViewBuild;

  @internal
  VideoTrackViewRegistration addViewRegistration({
    AdaptiveStreamPixelDensity pixelDensity = AdaptiveStreamPixelDensity.auto,
  }) {
    final registration = VideoTrackViewRegistration(pixelDensity: pixelDensity);
    viewRegistrations.add(registration);
    return registration;
  }

  @internal
  void removeViewRegistration(VideoTrackViewRegistration registration) {
    viewRegistrations.remove(registration);
  }
}

/// Used to group [LocalAudioTrack] and [RemoteAudioTrack].
mixin AudioTrack on Track {
  final Map<AudioRendererOptions, _AudioCaptureGroup> _captureGroups = {};

  /// Register a callback to receive raw PCM audio frames from this track.
  ///
  /// Multiple renderers with different [options] each get their own capture
  /// pipeline. Renderers sharing the same options share a single capture.
  ///
  /// Returns a function that, when called, removes this renderer.
  /// When the last renderer for a given options config is removed, that
  /// capture stops automatically.
  CancelListenFunc addAudioRenderer({
    required AudioFrameCallback onFrame,
    AudioRendererOptions options = const AudioRendererOptions(),
  }) {
    final group = _captureGroups.putIfAbsent(
      options,
      () => _AudioCaptureGroup(track: mediaStreamTrack, options: options),
    );
    group.renderers.add(onFrame);

    return () async {
      group.renderers.remove(onFrame);
      if (group.renderers.isEmpty) {
        _captureGroups.remove(options);
        await group.stop();
      }
    };
  }

  @override
  Future<void> startCapture() async {
    logger.fine('AudioTrack.startCapture()');
  }

  @override
  Future<void> stopCapture() async {
    logger.fine('AudioTrack.stopCapture()');
    for (final group in _captureGroups.values) {
      await group.stop();
    }
    _captureGroups.clear();
  }
}

class _AudioCaptureGroup {
  final List<AudioFrameCallback> renderers = [];
  late final Future<void> _startFuture;
  AudioFrameCapture? _capture;
  StreamSubscription? _subscription;

  _AudioCaptureGroup({required rtc.MediaStreamTrack track, required AudioRendererOptions options}) {
    _startFuture = _start(track, options);
  }

  Future<void> _start(rtc.MediaStreamTrack track, AudioRendererOptions options) async {
    final capture = createAudioFrameCapture();
    _capture = capture;

    final result = await capture.start(
      track: track,
      rendererId: Track.uuid.v4(),
      sampleRate: options.sampleRate,
      channels: options.channels,
      format: options.format,
    );

    if (!result) {
      logger.warning('Failed to start audio capture for renderer');
      return;
    }

    _subscription = capture.frameStream.listen((frame) {
      for (final renderer in List.of(renderers)) {
        renderer(frame);
      }
    });
  }

  Future<void> stop() async {
    await _startFuture;
    await _subscription?.cancel();
    _subscription = null;
    await _capture?.stop();
    _capture = null;
  }
}

/// Base class for [LocalAudioTrack] and [LocalVideoTrack].
abstract class LocalTrack extends Track {
  /// Options used for this track
  abstract LocalTrackOptions currentOptions;

  bool _published = false;
  bool get isPublished => _published;

  String? codec;

  bool _stopped = false;

  /// The mute state the server should see (an audio track muted for room
  /// music stays live on the wire, see LocalAudioTrack.mute).
  bool get wireMuted => muted || gravixMuteComing;

  /// GRAVIX (0.8.4): an off call is muting this track, which takes a few awaits: an AddTrack built
  /// meanwhile says muted.
  @internal
  bool gravixMuteComing = false;

  /// GRAVIX (0.8.4): a leave closed this track: a capture restart under way closes with it.
  @internal
  bool gravixClosedByLeave = false;

  /// GRAVIX (camera guard): a camera effect (`GravixCameraEffect`) opened this
  /// track and owns its camera. [restartTrack] (and `setCameraPosition` /
  /// `switchCamera`) do nothing on it: they would stop it and open a plain
  /// camera, which takes the camera away from the effect (the guard refuses
  /// that open anyway). `GravixRoomService.switchCamera` flips the effect.
  @internal
  bool gravixEffectCamera = false;

  /// GRAVIX (camera guard): called when this effect track's publication is lost without a call of
  /// the service's (the track ended, the server unpublished it), before it is removed.
  @internal
  void Function()? gravixOnEffectLost;

  /// GRAVIX (0.8.4): this track's mute needs its capture to stay open.
  @internal
  bool get gravixMuteKeepsCapture => false;

  TrackProcessor? _processor;

  TrackProcessor? get processor => _processor;

  LocalTrack(TrackType kind, TrackSource source, rtc.MediaStream mediaStream, rtc.MediaStreamTrack mediaStreamTrack)
    : super(kind, source, mediaStream, mediaStreamTrack) {
    mediaStreamTrack.onEnded = () {
      logger.fine('MediaStreamTrack.onEnded()');
      events.emit(TrackEndedEvent(track: this));
    };
  }

  /// Mutes this [LocalTrack]. This will stop the sending of track data
  /// and notify the [RemoteParticipant] with [TrackMutedEvent].
  /// Returns true if muted, false if unchanged.
  Future<bool> mute({bool stopOnMute = true}) async {
    logger.fine('LocalTrack.mute() muted: $muted');
    if (muted) return false; // already muted
    await disable();
    // GRAVIX (camera guard): the effect's track is never stopped by a mute (a server remote mute
    // included): its restart is a no-op, so a stopped one would stay dark after the unmute
    if (!skipStopForTrackMute() && stopOnMute && !gravixEffectCamera) {
      await stop();
    }
    updateMuted(true, shouldSendSignal: true);
    return true;
  }

  /// Un-mutes this [LocalTrack]. This will re-start the sending of track data
  /// and notify the [RemoteParticipant] with [TrackUnmutedEvent].
  /// Returns true if un-muted, false if unchanged.
  Future<bool> unmute({bool stopOnMute = true}) async {
    logger.fine('LocalTrack.unmute() muted: $muted');
    if (!muted) return false; // already un-muted
    // GRAVIX (2026-10-13): a track published muted without a capture (a muted
    // join microphone, a stopped muted track republished after a rejoin) has a
    // sender with no track: it needs a capture whatever stopOnMute says.
    // GRAVIX (0.8.4): so does any track closed by an earlier mute with other options
    final noCapture = !isActive && sender != null;
    if ((!skipStopForTrackMute() && stopOnMute) || noCapture) {
      await restartTrack();
    }
    await enable();
    updateMuted(false, shouldSendSignal: true);
    return true;
  }

  @override
  Future<bool> stop() async {
    final didStop = await super.stop() || !_stopped;
    if (didStop) {
      logger.fine('Stopping mediaStreamTrack...');
      try {
        await mediaStreamTrack.stop();
      } catch (error) {
        logger.severe('MediaStreamTrack.stop() did throw $error');
      }
      try {
        await mediaStream.dispose();
      } catch (error) {
        logger.severe('MediaStreamTrack.dispose() did throw $error');
      }
      _stopped = true;
      try {
        if (_processor != null) {
          await stopProcessor();
        }
      } catch (error) {
        logger.severe('LocalTrack.stopProcessor did throw: $error');
      }
    }
    return didStop;
  }

  /// Creates a [rtc.MediaStream] from [LocalTrackOptions].
  @internal
  static Future<rtc.MediaStream> createStream(LocalTrackOptions options) async {
    final constraints = <String, dynamic>{
      'audio': options is AudioCaptureOptions
          ? options.toMediaConstraintsMap()
          : options is ScreenShareCaptureOptions
          ? (options).captureScreenAudio
          : false,
      'video': options is VideoCaptureOptions ? options.toMediaConstraintsMap() : false,
    };

    if (options is AudioCaptureOptions && lkPlatformIsApple()) {
      // GRAVIX 0.4.15 (ported from the upstream client SDK 2.12.0): the WebRTC
      // audio device only checks microphone permission and fails when it is
      // missing, so the SDK requests it before opening the mic. On iOS this
      // fails fast while the app is not in the foreground instead of
      // suspending getUserMedia (and the publish queue behind it) on a prompt
      // the system cannot show yet.
      try {
        await Native.ensureMicrophoneAccess();
      } on PlatformException catch (error) {
        throw audioEngineExceptionFrom(error) ??
            TrackCreateException(error.message ?? 'Microphone permission is not granted');
      }
    }

    final rtc.MediaStream stream;
    if (options is ScreenShareCaptureOptions) {
      if (kIsWeb) {
        if (options.preferCurrentTab) {
          constraints['preferCurrentTab'] = true;
        }
        if (options.selfBrowserSurface != null) {
          constraints['selfBrowserSurface'] = options.selfBrowserSurface!;
        }

        // Remove resolution settings to fix low-resolution screen share on Safari 17.
        // related bug: https://bugs.webkit.org/show_bug.cgi?id=263015
        if (lkBrowser() == BrowserType.safari && lkBrowserVersion().major == 17) {
          constraints['video'] = true;
        }
      }
      stream = await GravixNativeGate.localTrack(
        () => rtc.navigator.mediaDevices.getDisplayMedia(constraints),
        what: 'getDisplayMedia',
      );
    } else {
      // options is CameraVideoTrackOptions
      // GRAVIX (camera guard): no second camera while an effect camera is live
      GravixCameraGuard.check(constraints['video'], what: 'getUserMedia');
      stream = await GravixNativeGate.localTrack(
        () => rtc.navigator.mediaDevices.getUserMedia(constraints),
        what: 'getUserMedia',
      );
    }

    // Check if the stream looks good
    if ((options is VideoCaptureOptions && stream.getVideoTracks().isEmpty) ||
        (options is AudioCaptureOptions && stream.getAudioTracks().isEmpty)) {
      throw TrackCreateException('Failed to create stream, at least 1 video or audio track should exist');
    }
    return stream;
  }

  /// GRAVIX (0.12.3): a camera flip ([restartTrack] to another position or
  /// device) whose new capture fails to open (no camera permission, the camera
  /// taken by another app) opens the previous one again, so the track is not
  /// left stopped (a dark camera), then reports the failure. Restarts with the
  /// same position (an unmute, new params) and microphones are unchanged. False
  /// is the 0.12.2 behaviour and the rollback: the track stays stopped.
  ///
  /// The old capture still stops first: opening a second camera beside it is
  /// refused or evicts the first on many phones, and flutter_webrtc reuses or
  /// falls back to the same device. A phone with no camera on the other side
  /// does not fail here at all: the plugin opens the remaining camera
  /// (GravixRoomService detects that by device id).
  static bool gravixRestartReopensPrevious = true;

  /// Restarts the track with new options. This is useful when switching between
  /// front and back cameras.
  Future<void> restartTrack([LocalTrackOptions? options]) async {
    // GRAVIX (camera guard): the effect owns this camera; a restart would stop it and open a plain one
    if (gravixEffectCamera) {
      logger.info('restartTrack on the effect camera track ignored (use GravixRoomService.switchCamera)');
      return;
    }
    if (sender == null) throw TrackCreateException('could not restart track');
    // GRAVIX (camera guard): refused before the stop, so the running camera is not left dark
    final want = options ?? currentOptions;
    if (want is CameraCaptureOptions) GravixCameraGuard.check(true, what: 'restartTrack');
    if (options != null && currentOptions.runtimeType != options.runtimeType) {
      throw Exception('options must be a ${currentOptions.runtimeType}');
    }

    final previous = currentOptions;
    final next = options ?? currentOptions;
    final wasActive = isActive;
    currentOptions = next;

    // stop if not already stopped...
    await stop();

    // create new track with options
    final rtc.MediaStream newStream;
    try {
      newStream = await LocalTrack.createStream(currentOptions);
    } catch (e) {
      // GRAVIX (0.12.3): a failed flip opens the previous camera again (not dark), then fails
      if (gravixRestartReopensPrevious &&
          wasActive &&
          _gravixIsFlip(previous, next) &&
          !isDisposed &&
          !gravixClosedByLeave) {
        currentOptions = previous;
        try {
          final back = await LocalTrack.createStream(previous);
          await _gravixAdoptStream(back);
        } catch (e2) {
          logger.severe('restartTrack: the previous camera did not reopen either: $e2');
        }
      }
      rethrow;
    }
    await _gravixAdoptStream(newStream);
  }

  static bool _gravixIsFlip(LocalTrackOptions a, LocalTrackOptions b) =>
      a is CameraCaptureOptions &&
      b is CameraCaptureOptions &&
      (a.cameraPosition != b.cameraPosition || a.deviceId != b.deviceId);

  Future<void> _gravixAdoptStream(rtc.MediaStream newStream) async {
    final newTrack = newStream.getTracks().first;

    // GRAVIX (0.8.4): unpublished or left while it opened: this capture is nobody's
    if (isDisposed || gravixClosedByLeave) {
      for (final t in newStream.getTracks()) {
        await t.stop();
      }
      await newStream.dispose();
      throw TrackCreateException('the track was closed while its capture restarted');
    }

    final processor = _processor;

    await stopProcessor();

    // replace track on sender
    try {
      await sender?.replaceTrack(newTrack);
      if (this is LocalVideoTrack) {
        final videoTrack = this as LocalVideoTrack;
        await videoTrack.replaceTrackForMultiCodecSimulcast(newTrack);
      }
    } catch (error) {
      logger.severe('RTCRtpSender.replaceTrack() did throw $error');
    }

    // set new stream & track to this object
    updateMediaStreamAndTrack(newStream, newTrack);

    if (processor != null) {
      await setProcessor(processor);
    }

    // mark as started
    await start();

    // notify so VideoView can re-compute mirror mode if necessary
    events.emit(LocalTrackOptionsUpdatedEvent(track: this, options: currentOptions));
  }

  Future<void> setProcessor(TrackProcessor? processor) async {
    if (processor == null) {
      return;
    }

    if (_processor != null) {
      await stopProcessor();
    }

    _processor = processor;

    final processorOptions = kind == TrackType.VIDEO
        ? VideoProcessorOptions(track: mediaStreamTrack)
        : AudioProcessorOptions(track: mediaStreamTrack);

    await _processor!.init(processorOptions);

    if (_processor?.processedTrack != null) {
      setProcessedTrack(processor.processedTrack!);
    }

    logger.fine('processor initialized');

    events.emit(TrackProcessorUpdateEvent(track: this, processor: _processor));
  }

  @internal
  Future<void> stopProcessor({bool keepElement = false}) async {
    if (_processor == null) return;

    logger.fine('stopping processor');
    await _processor?.destroy();
    _processor = null;

    if (!keepElement) {
      // processorElement?.remove();
      // processorElement = null;
    }

    // apply original track constraints in case the processor changed them
    //await this._mediaStreamTrack.applyConstraints(this._constraints);
    // force re-setting of the mediaStreamTrack on the sender
    //await this.setMediaStreamTrack(this._mediaStreamTrack, true);

    events.emit(TrackProcessorUpdateEvent(track: this));
  }

  @internal
  @mustCallSuper
  Future<bool> onPublish() async {
    if (_published) {
      // already published
      return false;
    }

    logger.fine('$objectId.publish()');
    _published = true;
    return true;
  }

  @internal
  @mustCallSuper
  Future<bool> onUnpublish() async {
    if (!_published) {
      // already unpublished
      return false;
    }

    logger.fine('$objectId.unpublish()');
    _published = false;
    return true;
  }
}

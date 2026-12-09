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

// ignore_for_file: deprecated_member_use_from_same_package

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data' show Uint8List;

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:async/async.dart';
import 'package:collection/collection.dart' show IterableExtension;
import 'package:fixnum/fixnum.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';
import 'package:mime_type/mime_type.dart';
import 'package:path/path.dart';
import 'package:uuid/uuid.dart';

import '../core/engine.dart';
import '../core/gravix_join_camera.dart';
import '../core/gravix_join_mic.dart';
import '../core/gravix_video_encoding.dart';
import '../core/room.dart';
import '../core/signal_client.dart';
import '../core/gravix_pub_log.dart';
import '../core/transport.dart';
import '../data_stream/stream_writer.dart';
import '../events.dart';
import '../../../connect/gravix_region_media.dart';
import '../exceptions.dart';
import '../extensions.dart';
import '../internal/events.dart';
import '../logger.dart';
import '../managers/android_screen_capture.dart';
import '../managers/broadcast_manager.dart';
import '../managers/gravix_foreground_service.dart';
import '../options.dart';
import '../proto/gravixcloud_models.pb.dart' as lk_models;
import '../proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import '../publication/local.dart';
import '../support/platform.dart';
import '../track/local/audio.dart';
import '../track/local/music_voice_mute.dart' show kGravixVoiceMutedAttribute;
import '../track/local/local.dart';
import '../track/local/video.dart';
import '../track/options.dart';
import '../types/audio_encoding.dart';
import '../types/data_stream.dart';
import '../types/other.dart';
import '../types/participant_permissions.dart';
import '../types/video_cap.dart';
import '../types/video_dimensions.dart';
import '../utils.dart'
    show buildStreamId, computeStartTargetBitrate, mimeTypeToVideoCodecString, Utils, isSVCCodec, isVideoCodec;
import 'gravix_publish_runners.dart';
import 'participant.dart';

/// Represents the current participant in the room. Instance of [LocalParticipant] is automatically
/// created after successfully connecting to a [Room] and will be accessible from [Room.localParticipant].
/// One track's republish (0.8.4).
class _GravixRepublishRun {
  _GravixRepublishRun(this.pub);
  final LocalTrackPublication pub;

  /// Unpublished meanwhile: it goes as soon as it lands.
  bool dropped = false;

  /// Dropped by a leave: whatever the room's unpublish options, it closes.
  bool leaving = false;

  /// Its "published" was not sent, so no "unpublished" follows.
  bool publishedWithheld = false;

  final done = Completer<void>();
}

class LocalParticipant extends Participant<LocalTrackPublication> {
  // Pending signal request responses (keyed by requestId)
  final Map<int, Completer<void>> _pendingSignalRequests = {};

  // Serializes publish operations to prevent duplicate tracks from concurrent calls
  // GRAVIX (0.4.8): one runner per source group instead of one for all (camera
  // beside microphone); see gravix_publish_runners.dart. GravixFastJoin off =
  // the single upstream runner.
  final _publishRunners = GravixPublishRunners<LocalTrackPublication?>();

  LocalParticipant._({required Room room, required String sid, required String identity, required String name})
    : super(room: room, sid: sid, identity: identity, name: name);

  @internal
  static Future<LocalParticipant> createFromInfo({required Room room, required lk_models.ParticipantInfo info}) async {
    final participant = LocalParticipant._(room: room, sid: info.sid, identity: info.identity, name: info.name);

    await participant.updateFromInfo(info);

    if (lkPlatformIs(PlatformType.iOS)) {
      BroadcastManager().addListener(participant._broadcastStateChanged);
    }

    participant.onDispose(() async {
      BroadcastManager().removeListener(participant._broadcastStateChanged);
      // Fail any pending signal requests
      for (final completer in participant._pendingSignalRequests.values) {
        if (!completer.isCompleted) {
          completer.completeError(UnexpectedStateException('Participant disposed'));
        }
      }
      participant._pendingSignalRequests.clear();
      await participant.unpublishAllTracks();
    });

    return participant;
  }

  @override
  @internal
  Future<bool> updateFromInfo(lk_models.ParticipantInfo info) async {
    final capBefore = GravixVideoCap.parse(attributes);
    final didUpdate = await super.updateFromInfo(info);
    if (!didUpdate) return false;

    // GRAVIX (0.12.3): the server's copy of the voice-muted attribute differs from what this
    // device sent: a full rejoin is a new server participant (token attributes only), so it is
    // sent again. (An echo of an older request may differ for a moment too: the resend is the
    // same value.)
    final sent = _gravixVoiceMutedSent;
    if (sent != null && (attributes[kGravixVoiceMutedAttribute] == '1') != sent) {
      _gravixVoiceMutedSent = null;
      gravixSyncVoiceMuted();
    }

    // The plan cap can change mid-session (plan up/downgrade). Only a LOWER
    // cap needs action on live senders; see [_applyVideoCapToPublished].
    final capAfter = GravixVideoCap.parse(attributes);
    if (capAfter != null && (capBefore == null || capAfter < capBefore)) {
      unawaited(_applyVideoCapToPublished(capAfter));
    }

    // Reconcile local mute state with the server's copy.
    for (final trackInfo in info.tracks) {
      final pub = trackPublications[trackInfo.sid];
      if (pub == null) continue;

      // a voice-only mute (room music) is live on the wire
      final localMuted = pub.track?.wireMuted ?? pub.muted;
      if (localMuted != trackInfo.muted) {
        logger.fine('updating server mute state after reconcile, track: ${trackInfo.sid}, muted: $localMuted');
        try {
          room.engine.signalClient.sendMuteTrack(trackInfo.sid, localMuted);
        } catch (e) {
          logger.warning('Failed to update server mute state after reconcile: $e');
        }
      }
    }

    return true;
  }

  /// Effective short-edge cap for a video track of [source] from the
  /// server-owned `gravix.max_video_height` attribute; null = no cap known.
  int? _videoCapFor(TrackSource source) {
    final cap = GravixVideoCap.parse(attributes);
    if (cap == null) return null;
    return GravixVideoCap.effective(cap, isScreenShare: source == TrackSource.screenShareVideo);
  }

  /// Best-effort: bring already-published video under a newly LOWERED cap.
  ///
  /// Capture can't be changed without a republish, so each sender encoding
  /// whose output short edge is above the cap gets a larger
  /// `scaleResolutionDownBy`. Limits (documented, accepted):
  ///  • the layer sizes the SFU was told at addTrack are not re-announced
  ///    (this core has no UpdateLocalVideoTrack sender), so the SFU may still
  ///    treat the old top layer as above-cap and stop forwarding it; lower
  ///    layers keep flowing;
  ///  • backup-codec senders and legacy-SVC senders are left as-is.
  /// A RAISED cap is not applied to live senders — it takes effect on the
  /// next publish. That is conservative: never above the cap, never rejected.
  Future<void> _applyVideoCapToPublished(int planCap) async {
    for (final pub in videoTrackPublications) {
      final track = pub.track;
      final sender = track?.transceiver?.sender;
      if (track == null || sender == null) continue;
      final cap = GravixVideoCap.effective(planCap, isScreenShare: track.source == TrackSource.screenShareVideo);
      final source = track.currentOptions.params.dimensions;
      if (source.min() <= 0) continue;
      try {
        final params = sender.parameters;
        final encodings = params.encodings;
        if (encodings == null || encodings.isEmpty) continue;
        var changed = false;
        for (final e in encodings) {
          final scale = e.scaleResolutionDownBy ?? 1.0;
          if (source.min() / scale > cap) {
            e.scaleResolutionDownBy = source.min() / cap;
            changed = true;
          }
        }
        if (!changed) continue;
        params.encodings = encodings;
        await sender.setParameters(params);
        logger.info('applied lowered video cap ${cap}p to ${pub.sid}');
      } catch (e) {
        logger.warning('failed to apply lowered video cap to ${pub.sid}: $e');
      }
    }
  }

  /// Handle broadcast state change (iOS only)
  void _broadcastStateChanged() {
    final isEnabled = BroadcastManager().isBroadcasting && BroadcastManager().shouldPublishTrack;
    // Listener must stay sync (void), so use unawaited here.
    unawaited(setScreenShareEnabled(isEnabled));
  }

  /// Publish an [AudioTrack] to the [Room].
  /// For most cases, using [setMicrophoneEnabled] would be simpler and recommended.
  Future<LocalTrackPublication<LocalAudioTrack>> publishAudioTrack(
    LocalAudioTrack track, {
    AudioPublishOptions? publishOptions,
  }) async {
    if (track.source == TrackSource.microphone) gravixMicWanted = true;
    return _gravixPublishAudio(track, publishOptions, asked: true);
  }

  /// GRAVIX (0.8.4): a room music / RED swap under way.
  @internal
  Future<void>? gravixMicSwap;

  /// GRAVIX (0.8.4): the room music / RED swap's publish: no request of the app's, so it says
  /// nothing of what the app wants; `gravixRepublishMic` applies that itself.
  @internal
  Future<LocalTrackPublication<LocalAudioTrack>> gravixPublishSwappedMic(
    LocalAudioTrack track,
    AudioPublishOptions options,
  ) => _gravixPublishAudio(track, options, asked: false);

  /// GRAVIX (0.8.4): the track of a publish the app asked for, after a wait or a capture: the
  /// newest call decides, so a later off is not overruled. It goes out muted, or mutes on landing.
  Future<void> _gravixMuteIfTurnedOff(LocalTrack track, {bool landed = false}) async {
    final source = track.source;
    if (!_gravixHonorOffCalls || (source != TrackSource.microphone && source != TrackSource.camera)) return;
    if (_gravixWanted(source)) return;
    // GRAVIX (0.12.1): once published, a mic turned off with the room's stop-on-mute keeps no
    // capture (before the publish it needs one)
    final release = landed && source == TrackSource.microphone && _gravixDefaultStopOnMute(source);
    if (!track.muted) {
      await track.mute(stopOnMute: release);
    } else {
      await track.disable(); // muted before it was started: a start leaves it enabled
      if (release && !track.gravixMuteKeepsCapture) {
        // 0.12.2: published muted, a stop alone left the Android recorder open
        if (track is LocalAudioTrack) {
          await track.gravixCloseMutedCapture();
        } else {
          await track.stop();
        }
      }
    }
  }

  Future<LocalTrackPublication<LocalAudioTrack>> _gravixPublishAudio(
    LocalAudioTrack track,
    AudioPublishOptions? publishOptions, {
    required bool asked,
  }) async {
    final isMic = track.source == TrackSource.microphone && asked;
    final wasActive = track.isActive;
    // GRAVIX (2026-11-04, Gulf test): a session replaced during the publish takes the track along
    for (var tries = 0; ; tries++) {
      try {
        final result = await _publishRunners.forSource(track.source).run(() async {
          if (asked) await _gravixMuteIfTurnedOff(track);
          return _publishAudioTrack(track, publishOptions: publishOptions);
        });
        if (asked) await _gravixMuteIfTurnedOff(track, landed: true);
        return result! as LocalTrackPublication<LocalAudioTrack>;
      } on GravixSessionReplacedException {
        if (tries < _gravixPublishRetries && await room.gravixAfterSessionReplaced() && (!isMic || gravixMicWanted)) {
          logger.info('publishing ${track.source.name} again on the new session');
          continue;
        }
        // kept running for the retry: nothing follows now
        if (!wasActive) await track.stop();
        rethrow;
      }
    }
  }

  /// GRAVIX (2026-10-12, fast publish): publishes the join's microphone
  /// ([GravixJoinMicAttempt], see GravixJoinMicrophone) at the JoinResponse,
  /// on the microphone's publish queue: a setMicrophoneEnabled that comes in
  /// meanwhile (GravixRoomService's mic step) waits for it and then finds the
  /// publication instead of publishing a second microphone. Null when nothing
  /// was published (the attempt ended, the capture failed, the microphone is
  /// not wanted any more, or one is published already); the hold on the
  /// publisher's first offer is released in every case.
  @internal
  Future<LocalTrackPublication<LocalAudioTrack>?> gravixPublishJoinMicrophone(GravixJoinMicAttempt join) async {
    final Object? result;
    try {
      result = await _publishRunners.forSource(TrackSource.microphone).run(() async {
        if (join.isAborted) return null;
        if (getTrackPublicationBySource(TrackSource.microphone) != null) {
          logger.fine('join microphone: a microphone is published already');
          join.releaseOffer(false);
          return null;
        }
        final track = await join.trackForPublish();
        if (track == null || join.isAborted) return null;
        if (!(join.options.wanted?.call() ?? true)) {
          logger.fine('join microphone: not wanted any more; not published');
          join.releaseOffer(false);
          return null;
        }
        return _publishAudioTrack(
          track,
          publishOptions: join.options.publishOptions,
          gravixJoin: join,
          // a muted join microphone: a transceiver without a track (no capture,
          // nothing can be sent), the AddTrack muted
          gravixDetached: join.options.muted,
        );
      });
    } on GravixSessionReplacedException {
      // GRAVIX (2026-11-04, Gulf test): the new session takes the microphone over. Not a muted
      // one: that stays closed until the app asks for it.
      if (!join.isAborted && !join.options.muted && (join.options.wanted?.call() ?? true)) {
        gravixMicWanted = true;
        _gravixInterrupted.add(TrackSource.microphone);
      }
      rethrow;
    }
    final pub = result as LocalTrackPublication<LocalAudioTrack>?;
    // a mute tapped while the publish was in flight
    if (pub != null && !join.isAborted && !(join.options.wanted?.call() ?? true)) {
      await pub.mute(stopOnMute: room.roomOptions.defaultAudioCaptureOptions.stopAudioCaptureOnMute);
    }
    return pub;
  }

  Future<LocalTrackPublication<LocalAudioTrack>?> _publishAudioTrack(
    LocalAudioTrack track, {
    AudioPublishOptions? publishOptions,
    // GRAVIX (0.4.15): republish a muted track whose capture is stopped without
    // a capture (see rePublishAllTracks)
    bool gravixDetached = false,
    // GRAVIX (2026-10-12, fast publish): the join's microphone. The AddTrack
    // and the transceiver go out side by side (whatever enabledPublishCodecs
    // says: the sequential branch adds the transceiver one round trip later);
    // the AddTrack wait ends when the join attempt does.
    GravixJoinMicAttempt? gravixJoin,
  }) async {
    if (audioTrackPublications.any((e) => e.track?.mediaStreamTrack.id == track.mediaStreamTrack.id)) {
      throw TrackPublishException('track already exists');
    }

    // Use defaultPublishOptions if options is null
    publishOptions ??= track.lastPublishOptions ?? room.roomOptions.defaultAudioPublishOptions;

    final audioEncoding = publishOptions.encoding ?? AudioEncoding.presetMusic;
    final List<rtc.RTCRtpEncoding> encodings = [audioEncoding.toRTCRtpEncoding()];

    final shouldStopOnFailure = !track.isActive && !gravixDetached;
    final leaves = _gravixLeaves;
    try {
      // Start capture before signaling so create-time audio processing failures
      // abort publish without creating a server-side publication.
      // (A detached republish has no capture to start: the unmute restarts it.)
      if (!gravixDetached) await track.start();

      // GRAVIX (2026-10-21, DTX): a stereo preset publishes stereo, without DTX
      final opusShape = gravixOpusPublishShape(publishOptions);

      final req = lk_rtc.AddTrackRequest(
        cid: track.getCid(),
        name: publishOptions.name ?? AudioPublishOptions.defaultMicrophoneName,
        type: track.kind.toPBType(),
        source: track.source.toPBType(),
        muted: track.wireMuted,
        stream: buildStreamId(publishOptions, track.source),
        disableDtx: !opusShape.dtx,
        disableRed: gravixDisableRed(e2ee: room.e2eeManager != null, red: publishOptions.red),
        encryption: room.roomOptions.lkEncryptionType,
      );

      // GRAVIX (2026-10-21, DTX): the answer for this section carries usedtx=1
      // (unless dtx is off) and stereo=1 only for a stereo publication, whatever
      // the SFU mirrored
      room.engine.publisher?.gravixSetOpusPin(track.getCid(), dtx: opusShape.dtx, stereo: opusShape.stereo);

      // Populate audio features (e.g., TF_STEREO, TF_NO_DTX, TF_PRECONNECT_BUFFER)
      req.audioFeatures.addAll([
        if (opusShape.stereo) lk_models.AudioTrackFeature.TF_STEREO,
        if (!opusShape.dtx) lk_models.AudioTrackFeature.TF_NO_DTX,
        if (publishOptions.preConnect) lk_models.AudioTrackFeature.TF_PRECONNECT_BUFFER,
      ]);

      Future<lk_models.TrackInfo> negotiate(AudioPublishOptions options) async {
        track.transceiver = await room.engine.createTransceiverRTCRtpSender(
          track,
          options,
          encodings,
          gravixDetached: gravixDetached,
        );
        // GRAVIX (2026-10-12): the join's microphone takes over the publisher's
        // held first offer (no await between: the engine must not make it too)
        gravixJoin?.noteNegotiating(firstOffer: !room.engine.gravixHasNegotiated);
        // GRAVIX (2026-10-13): with the join's camera, the offer is made once its
        // transceiver is added too (or it gave up): one first offer for both
        final peers = gravixJoin?.peersReady;
        if (peers != null) {
          await peers();
          if (gravixJoin!.isAborted) return lk_models.TrackInfo();
        }
        await room.engine.negotiate();
        return lk_models.TrackInfo();
      }

      // the session this AddTrack goes to (no await before it goes out)
      final gravixSessionGen = room.engine.gravixRestartGen;
      late lk_models.TrackInfo trackInfo;
      if (gravixJoin != null || (room.engine.enabledPublishCodecs?.isNotEmpty ?? false)) {
        final rets = await Future.wait<lk_models.TrackInfo>([
          room.engine.addTrack(req, gravixAbort: gravixJoin?.abortSignal),
          negotiate(publishOptions),
        ], eagerError: true);
        trackInfo = rets[0];
      } else {
        trackInfo = await room.engine.addTrack(req);

        final transceiverInit = rtc.RTCRtpTransceiverInit(
          direction: rtc.TransceiverDirection.SendOnly,
          sendEncodings: encodings,
        );
        // addTransceiver cannot pass in a kind parameter due to a bug in flutter-webrtc (web)
        final pc = room.engine.publisher?.pc;
        // a detached republish: a transceiver of the kind, no track (the
        // interface's track parameter is non-nullable, so it is left out)
        track.transceiver = gravixDetached
            ? await pc?.addTransceiver(kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio, init: transceiverInit)
            : await pc?.addTransceiver(
                track: track.mediaStreamTrack,
                kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio,
                init: transceiverInit,
              );

        await room.engine.negotiate();
      }

      logger.fine('publishAudioTrack engine.addTrack response: ${trackInfo}');

      track.lastPublishOptions = publishOptions;

      // GRAVIX (0.8.4): nothing stands after a leave
      if (leaves != _gravixLeaves) throw TrackPublishException('publish of ${track.source.name}: the room was left');
      // GRAVIX (0.8.4): its sid is the dead session's, and a republish may be publishing this track
      if (_gravixHonorOffCalls && room.engine.gravixRestartGen != gravixSessionGen) {
        throw GravixSessionReplacedException('publish of ${track.source.name}: landed after its session was replaced');
      }
      final pub = LocalTrackPublication<LocalAudioTrack>(participant: this, info: trackInfo, track: track);
      _gravixPublishedOnSession[pub] = gravixSessionGen;
      // GRAVIX (0.7.1): stats from the publisher's connection-wide getStats().
      track.gravixStatsPeerConnection = () => room.engine.publisher?.pc;
      addTrackPublication(pub);
      if (track.source == TrackSource.microphone) {
        // background capture needs the service's microphone type (when enabled)
        unawaited(GravixForegroundService.roomPublished(room, microphone: true));
      }

      // did publish
      await track.onPublish();
      await track.processor?.onPublish(room);

      final listener = track.createListener();
      listener.on((TrackEndedEvent event) async {
        logger.fine('TrackEndedEvent: ${event.track}');
        await gravixPublicationLost(pub.sid); // no request of the app's: it may still want it
      });

      if (!_gravixWithholdPublished(track)) {
        [events, room.events].emit(LocalTrackPublishedEvent(participant: this, publication: pub));
      }

      return pub;
    } catch (error) {
      // a replaced session is not this track's failure: the caller decides (Gulf test, 2026-11-04)
      if (shouldStopOnFailure && error is! GravixSessionReplacedException) {
        try {
          await track.stop();
        } catch (stopError) {
          logger.warning('failed to stop audio track after publish failure: $stopError');
        }
      }
      rethrow;
    }
  }

  /// Publish a [LocalVideoTrack] to the [Room].
  /// For most cases, using [setCameraEnabled] would be simpler and recommended.
  Future<LocalTrackPublication<LocalVideoTrack>> publishVideoTrack(
    LocalVideoTrack track, {
    VideoPublishOptions? publishOptions,
  }) async {
    final isCamera = track.source == TrackSource.camera;
    if (isCamera) gravixCameraWanted = true;
    if (_gravixJoinCameraBusy != null) await _gravixAfterJoinCamera(track.source);
    final started = Stopwatch()..start();
    Future<LocalTrackPublication<LocalVideoTrack>> publish() async {
      final result = await _publishRunners.forSource(track.source).run(() async {
        await _gravixMuteIfTurnedOff(track);
        return _publishVideoTrack(track, publishOptions: publishOptions);
      });
      await _gravixMuteIfTurnedOff(track);
      return result! as LocalTrackPublication<LocalVideoTrack>;
    }

    final bool moved;
    room.gravixForgetRefusal();
    try {
      moved = await room.gravixBeforeVideoPublish(track.source);
    } catch (e) {
      _gravixVideoEnableFailed(track.source, e, started);
      rethrow;
    }
    // a refused camera of the caller's is the caller's to publish again, not a new capture's
    if (isCamera) _gravixOwnCameraPublishes++;
    try {
      LocalTrackPublication<LocalVideoTrack> pub;
      try {
        pub = await publish();
      } catch (e) {
        // GRAVIX (2026-11-04, Gulf test): a session replaced during the publish takes the track along
        if (e is GravixSessionReplacedException) {
          if (!await room.gravixAfterSessionReplaced() || (isCamera && !gravixCameraWanted)) rethrow;
          track.clearSimulcastState();
          pub = await publish();
          if (moved) _gravixVideoEnableOk(track.source, started);
          return pub;
        }
        if (!gravixIsMediaNotAllowed(e)) rethrow;
        if (!await room.gravixAfterRefusedPublish(e)) {
          _gravixVideoEnableFailed(track.source, e, started);
          rethrow;
        }
        pub = await publish();
        _gravixVideoEnableOk(track.source, started);
        return pub;
      }
      if (moved) _gravixVideoEnableOk(track.source, started);
      return pub;
    } catch (_) {
      if (isCamera) gravixCameraEnableFailed();
      rethrow;
    } finally {
      if (isCamera) _gravixOwnCameraPublishes--;
    }
  }

  /// GRAVIX (0.8.4): a camera enable failed, for whatever reason: a later move must not turn it on,
  /// unless a camera is up anyway or a reconnect still has this one to publish.
  @internal
  void gravixCameraEnableFailed() {
    if (getTrackPublicationBySource(TrackSource.camera) != null) return;
    if (_gravixInterrupted.contains(TrackSource.camera)) return;
    _gravixCameraWanted = false;
    _gravixOffOpen.remove(TrackSource.camera);
  }

  /// GRAVIX (2026-11-04): a camera the app captured itself is on its way through
  /// [publishVideoTrack]: a media move's republish leaves the camera to that call.
  @internal
  bool get gravixPublishingOwnCamera => _gravixOwnCameraPublishes > 0;
  int _gravixOwnCameraPublishes = 0;

  void _gravixVideoEnableOk(TrackSource source, Stopwatch started) => GravixRegionLog.step(
    'videoEnable',
    'source=${source.name} ok region=${room.connectedRegion ?? '?'} waited=${started.elapsedMilliseconds}ms',
  );

  /// The call fails, so the camera isn't wanted any more: a later move must not turn it on.
  void _gravixVideoEnableFailed(TrackSource source, Object error, Stopwatch started) {
    if (source == TrackSource.camera) gravixCameraEnableFailed();
    final reason = gravixIsMediaNotAllowed(error) ? kGravixMediaNotAllowed : error.runtimeType;
    GravixRegionLog.step(
      'videoEnable',
      'source=${source.name} fail region=${room.connectedRegion ?? '?'} '
          'reason=$reason waited=${started.elapsedMilliseconds}ms',
    );
  }

  /// A capture this call opened closes with its failed publish: a move's republish opens its
  /// own, and a camera may not open twice.
  Future<LocalTrackPublication<LocalVideoTrack>?> _gravixPublishCapture(LocalVideoTrack track) async {
    try {
      return await _publishVideoTrack(track);
    } catch (_) {
      try {
        await track.stop();
        await track.dispose();
      } catch (e) {
        logger.warning('closing a capture after a failed publish: ${e.runtimeType}');
      }
      rethrow;
    }
  }

  /// GRAVIX (2026-10-13, fast publish for video): publishes the join's camera
  /// ([GravixJoinCameraAttempt], see GravixJoinCamera) at the JoinResponse, on
  /// the camera's publish queue (a setCameraEnabled meanwhile waits for it and
  /// finds the publication). The normal camera publish ([_publishVideoTrack]):
  /// codec, simulcast layers and encodings are the normal path's. Null when
  /// nothing was published (the attempt ended, the camera could not be opened
  /// or ended, it is not wanted any more, or a camera is published already);
  /// the hold on the publisher's first offer is released in every case. The
  /// caller releases a camera that was not published.
  @internal
  Future<LocalTrackPublication<LocalVideoTrack>?> gravixPublishJoinCamera(GravixJoinCameraAttempt join) async {
    final run = _publishRunners.forJoinCamera.run(() async {
      if (join.isAborted) return null;
      // GRAVIX (0.15.0 round 5, REVIEW3 item 3): the join camera is the first video publish of
      // GravixRoomService / prejoin / joinCamera apps and skips gravixBeforeVideoPublish: install
      // the even H.264 layers here too (Android; never throws; before the encoders exist)
      await gravixApplyH264EvenLayers();
      if (getTrackPublicationBySource(TrackSource.camera) != null) {
        logger.fine('join camera: a camera is published already');
        join.releaseOffer(false);
        return null;
      }
      final track = await join.trackForPublish();
      if (track == null || join.isAborted) return null;
      if (!(join.options.wanted?.call() ?? true)) {
        logger.fine('join camera: not wanted any more; not published');
        join.releaseOffer(false);
        return null;
      }
      if (getTrackPublicationBySource(TrackSource.camera) != null) {
        logger.fine('join camera: a camera is published already');
        join.releaseOffer(false);
        return null;
      }
      return _publishVideoTrack(track, publishOptions: join.options.publishOptions, gravixJoin: join);
    });
    final busy = run.then<void>((_) {}, onError: (Object _) {});
    _gravixJoinCameraBusy = busy;
    final LocalTrackPublication? result;
    try {
      result = await run;
    } on GravixSessionReplacedException {
      // GRAVIX (2026-11-04, Gulf test): see gravixPublishJoinMicrophone
      if (!join.isAborted && (join.options.wanted?.call() ?? true)) {
        gravixCameraWanted = true;
        _gravixInterrupted.add(TrackSource.camera);
      }
      rethrow;
    } finally {
      if (identical(_gravixJoinCameraBusy, busy)) _gravixJoinCameraBusy = null;
    }
    final pub = result as LocalTrackPublication<LocalVideoTrack>?;
    // turned off while the publish was in flight
    if (pub != null && !join.isAborted && !(join.options.wanted?.call() ?? true)) {
      await pub.mute(stopOnMute: room.roomOptions.defaultCameraCaptureOptions.stopCameraCaptureOnMute);
    }
    return pub;
  }

  /// GRAVIX (2026-10-13): the join's camera publish in flight (see
  /// [gravixPublishJoinCamera]); the app's camera publishes wait for it, then
  /// find its publication instead of opening a second camera.
  Future<void>? _gravixJoinCameraBusy;

  Future<void> _gravixAfterJoinCamera(TrackSource source) async {
    final busy = _gravixJoinCameraBusy;
    if (source == TrackSource.camera && busy != null) await busy;
  }

  Future<LocalTrackPublication<LocalVideoTrack>?> _publishVideoTrack(
    LocalVideoTrack track, {
    VideoPublishOptions? publishOptions,
    // GRAVIX (0.4.15): see _publishAudioTrack
    bool gravixDetached = false,
    // GRAVIX (2026-10-13, fast publish for video): the join's camera. With the
    // server's publish codecs (the parallel branch below, the normal path on a
    // Gravix server) its transceiver takes over the publisher's held first
    // offer; without them it is published as any camera, with an offer of its
    // own. The AddTrack wait ends when the join attempt does.
    GravixJoinCameraAttempt? gravixJoin,
  }) async {
    final leaves = _gravixLeaves;
    if (videoTrackPublications.any((e) => e.track?.mediaStreamTrack.id == track.mediaStreamTrack.id)) {
      throw TrackPublishException('track already exists');
    }

    // Use defaultPublishOptions if options is null
    publishOptions ??= track.lastPublishOptions ?? room.roomOptions.defaultVideoPublishOptions;

    if (publishOptions.videoCodec.toLowerCase() != publishOptions.videoCodec) {
      publishOptions = publishOptions.copyWith(videoCodec: publishOptions.videoCodec.toLowerCase());
    }

    if (room.engine.enabledPublishCodecs?.isNotEmpty ?? false) {
      // fallback to a supported codec if it is not supported
      if (!room.engine.enabledPublishCodecs!
          .where((c) => c.mime.startsWith('video/'))
          .where((c) => videoCodecs.any((v) => c.mime.toLowerCase().endsWith(v)))
          .any((c) => publishOptions?.videoCodec == mimeTypeToVideoCodecString(c.mime))) {
        publishOptions = publishOptions.copyWith(
          videoCodec: mimeTypeToVideoCodecString(room.engine.enabledPublishCodecs![0].mime).toLowerCase(),
        );
      }
    }

    // handle SVC publishing
    final isSVC = isSVCCodec(publishOptions.videoCodec);
    if (isSVC) {
      if (!room.roomOptions.dynacast) {
        room.engine.roomOptions = room.roomOptions.copyWith(dynacast: true);
      }

      if (publishOptions.scalabilityMode == null) {
        publishOptions = publishOptions.copyWith(scalabilityMode: 'L3T3_KEY');
      }

      // vp9 svc with screenshare has problem to encode, always use L1T3 here
      if (track.source == TrackSource.screenShareVideo) {
        publishOptions = publishOptions.copyWith(scalabilityMode: 'L1T3');
      }
    }

    // use finalraints passed to getUserMedia by default
    VideoDimensions dimensions = track.currentOptions.params.dimensions;

    if (kIsWeb || lkPlatformIsMobile()) {
      // getSettings() is only implemented for Web & Mobile
      try {
        // try to use getSettings for more accurate resolution
        final settings = track.mediaStreamTrack.getSettings();
        if ((settings['width'] is int && settings['width'] as int > 0) &&
            (settings['height'] is int && settings['height'] as int > 0)) {
          dimensions = dimensions.copyWith(width: settings['width'] as int);
          dimensions = dimensions.copyWith(height: settings['height'] as int);
        }
      } catch (_) {
        logger.warning('Failed to call `mediaStreamTrack.getSettings()`');
      }
    }

    // Gravix plan cap: clamp every published layer's short edge so a
    // compliant app is never rejected by the SFU. `dimensions` stays the real
    // capture size (encoder scale factors are relative to it);
    // `publishedDimensions` is what is actually sent and announced.
    final planCap = GravixVideoCap.parse(attributes);
    final videoCap = _videoCapFor(track.source);
    // Remember the app's own ladder: a republish after a cap raise should get
    // its rungs back rather than inherit today's clamp via lastPublishOptions.
    final requestedOptions = publishOptions;
    if (planCap != null) {
      publishOptions = GravixVideoCap.clampPublishOptions(publishOptions, planCap);
    }
    final publishedDimensions = videoCap == null ? dimensions : GravixVideoCap.clampDimensions(dimensions, videoCap);

    logger.fine('Compute encodings with resolution: ${dimensions}, cap: ${videoCap}, options: ${publishOptions}');

    // Video encodings and simulcasts
    var encodings = Utils.computeVideoEncodings(
      isScreenShare: track.source == TrackSource.screenShareVideo,
      dimensions: dimensions,
      options: publishOptions,
      codec: publishOptions.videoCodec,
      maxShortEdge: videoCap,
    );

    logger.fine('Using encodings: ${encodings?.map((e) => e.toMap())}');

    final simulcastCodecs = <lk_rtc.SimulcastCodec>[
      lk_rtc.SimulcastCodec(codec: publishOptions.videoCodec, cid: track.getCid()),
    ];

    if (publishOptions.backupVideoCodec.enabled && publishOptions.backupVideoCodec.codec != publishOptions.videoCodec) {
      simulcastCodecs.add(lk_rtc.SimulcastCodec(codec: publishOptions.backupVideoCodec.codec.toLowerCase(), cid: ''));
    }

    // The SVC branch ignores scaleResolutionDownBy and halves whatever size it
    // is given, so hand it the clamped size; simulcast derives from scale.
    final layers = Utils.computeVideoLayers(isSVC ? publishedDimensions : dimensions, encodings, isSVC);

    if (room.engine.isClosed) {
      throw UnexpectedConnectionState('cannot publish track when not connected');
    }

    logger.fine('Video layers: ${layers.map((e) => e)}');

    Future<lk_models.TrackInfo> negotiate(VideoPublishOptions options) async {
      track.transceiver = await room.engine.createTransceiverRTCRtpSender(
        track,
        options,
        encodings,
        gravixDetached: gravixDetached,
      );

      track.codec = options.videoCodec;
      if (lkBrowser() != BrowserType.firefox) {
        await room.engine.setPreferredCodec(track.transceiver!, 'video', options.videoCodec);
      }

      await track.setDegradationPreference(
        options.degradationPreference ?? getDefaultDegradationPreference(track.source),
      );
      if (gravixJoin != null && gravixJoin.isAborted) return lk_models.TrackInfo();

      if (kIsWeb && lkBrowser() == BrowserType.firefox && track.kind == TrackType.AUDIO) {
        //TOOD:
      } else if (isVideoCodec(options.videoCodec) && encodings?.first.maxBitrate != null) {
        // Apply start bitrate for all video codecs to prevent initial blurriness
        if (room.roomOptions.recovery.startBitrateBySetupTime) {
          // GRAVIX (0.4.15): upstream 2.13.1 (#1218): the target is the sum of the
          // simulcast layers (encodings[0] is the LOWEST one), screen share flagged
          final targetBitrate = computeStartTargetBitrate(options.videoCodec, options, encodings);
          if (targetBitrate > 0) {
            room.engine.publisher?.setTrackBitrateInfo(
              TrackBitrateInfo(
                cid: track.getCid(),
                transceiver: track.transceiver,
                codec: options.videoCodec,
                maxbr: targetBitrate ~/ 1000,
                isScreenShare: track.source == TrackSource.screenShareVideo,
              ),
            );
          }
        } else {
          room.engine.publisher?.setTrackBitrateInfo(
            TrackBitrateInfo(
              cid: track.getCid(),
              transceiver: track.transceiver,
              codec: options.videoCodec,
              maxbr: encodings![0].maxBitrate! ~/ 1000,
            ),
          );
        }
      }

      if (gravixJoin != null) {
        // GRAVIX (2026-10-13): the join's camera takes over the publisher's held
        // first offer; with the join's microphone, the offer is made once both
        // transceivers are added (or the other one gave up)
        gravixJoin.noteNegotiating(firstOffer: !room.engine.gravixHasNegotiated);
        final peers = gravixJoin.peersReady;
        if (peers != null) await peers();
        if (gravixJoin.isAborted) return lk_models.TrackInfo();
      }
      await room.engine.negotiate();

      return lk_models.TrackInfo();
    }

    final req = lk_rtc.AddTrackRequest(
      cid: track.getCid(),
      name:
          publishOptions.name ??
          (track.source == TrackSource.screenShareVideo
              ? VideoPublishOptions.defaultScreenShareName
              : VideoPublishOptions.defaultCameraName),
      type: track.kind.toPBType(),
      source: track.source.toPBType(),
      encryption: room.roomOptions.lkEncryptionType,
      simulcastCodecs: simulcastCodecs,
      muted: track.muted,
      stream: buildStreamId(publishOptions, track.source),
    );

    // video specific. Announce the size actually sent: the SFU checks the
    // cap against this, so the raw capture size would be rejected.
    if (publishedDimensions.width > 0 && publishedDimensions.height > 0) {
      req.width = publishedDimensions.width;
      req.height = publishedDimensions.height;
    }

    if (layers.isNotEmpty) {
      req.layers
        ..clear()
        ..addAll(layers);
    }
    // the session this AddTrack goes to
    final gravixSessionGen = room.engine.gravixRestartGen;
    late lk_models.TrackInfo trackInfo;
    if (room.engine.enabledPublishCodecs?.isNotEmpty ?? false) {
      try {
        final rets = await Future.wait<lk_models.TrackInfo>([
          room.engine.addTrack(req, gravixAbort: gravixJoin?.abortSignal),
          negotiate(publishOptions),
        ], eagerError: true);
        trackInfo = rets[0];
      } catch (_) {
        // negotiate() already attached a sender; on a refused/timed-out
        // addTrack drop it so a retry (e.g. at a lower resolution) starts clean.
        // (Not for a join attempt that ended: its connection is gone, and the
        // renegotiation must not reach the next attempt's.)
        final sender = track.transceiver?.sender;
        if (sender != null && !(gravixJoin?.isAborted ?? false)) {
          try {
            await room.engine.publisher?.pc.removeTrack(sender);
            await room.engine.negotiate();
          } catch (e) {
            logger.warning('cleanup after failed addTrack did throw $e');
          }
        }
        rethrow;
      }
    } else {
      // GRAVIX (2026-10-13): no publish codecs announced: the join's camera is
      // published as any camera (the server picks the codec), not in the first
      // offer
      if (gravixJoin != null) {
        gravixJoin.inFirstOffer = false;
        gravixJoin.releaseOffer(false);
      }
      trackInfo = await room.engine.addTrack(req, gravixAbort: gravixJoin?.abortSignal);

      String? primaryCodecMime;
      for (var codec in trackInfo.codecs) {
        primaryCodecMime ??= codec.mimeType;
      }

      if (primaryCodecMime != null) {
        final updatedCodec = mimeTypeToVideoCodecString(primaryCodecMime);
        if (updatedCodec != publishOptions.videoCodec) {
          logger.fine(
            'requested a different codec than specified by serverRequested: ${publishOptions.videoCodec}, server: ${updatedCodec}',
          );
          publishOptions = publishOptions.copyWith(videoCodec: updatedCodec);
          // recompute encodings since bitrates/etc could have changed
          encodings = Utils.computeVideoEncodings(
            isScreenShare: track.source == TrackSource.screenShareVideo,
            dimensions: dimensions,
            options: publishOptions,
            codec: publishOptions.videoCodec,
            maxShortEdge: videoCap,
          );
        }
      }

      final transceiverInit = rtc.RTCRtpTransceiverInit(
        direction: rtc.TransceiverDirection.SendOnly,
        sendEncodings: encodings,
      );

      logger.fine('publishVideoTrack publisher: ${room.engine.publisher}');

      final pc = room.engine.publisher?.pc;
      track.transceiver = gravixDetached
          ? await pc?.addTransceiver(kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo, init: transceiverInit)
          : await pc?.addTransceiver(
              track: track.mediaStreamTrack,
              kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo,
              init: transceiverInit,
            );

      track.codec = publishOptions.videoCodec;
      if (lkBrowser() != BrowserType.firefox) {
        await room.engine.setPreferredCodec(track.transceiver!, 'video', publishOptions.videoCodec);
      }

      await track.setDegradationPreference(
        publishOptions.degradationPreference ?? getDefaultDegradationPreference(track.source),
      );

      if (kIsWeb && lkBrowser() == BrowserType.firefox && track.kind == TrackType.AUDIO) {
        //TOOD:
      } else if (isVideoCodec(publishOptions.videoCodec) && encodings?.first.maxBitrate != null) {
        // Apply start bitrate for all video codecs to prevent initial blurriness
        if (room.roomOptions.recovery.startBitrateBySetupTime) {
          // GRAVIX (0.4.15): upstream 2.13.1 (#1218): the target is the sum of the
          // simulcast layers (encodings[0] is the LOWEST one), screen share flagged
          final targetBitrate = computeStartTargetBitrate(publishOptions.videoCodec, publishOptions, encodings);
          if (targetBitrate > 0) {
            room.engine.publisher?.setTrackBitrateInfo(
              TrackBitrateInfo(
                cid: track.getCid(),
                transceiver: track.transceiver,
                codec: publishOptions.videoCodec,
                maxbr: targetBitrate ~/ 1000,
                isScreenShare: track.source == TrackSource.screenShareVideo,
              ),
            );
          }
        } else {
          room.engine.publisher?.setTrackBitrateInfo(
            TrackBitrateInfo(
              cid: track.getCid(),
              transceiver: track.transceiver,
              codec: publishOptions.videoCodec,
              maxbr: encodings![0].maxBitrate! ~/ 1000,
            ),
          );
        }
      }

      await room.engine.negotiate();
    }

    logger.fine('publishVideoTrack engine.addTrack response: ${trackInfo}');

    track.lastPublishOptions = publishOptions.copyWith(
      videoSimulcastLayers: requestedOptions.videoSimulcastLayers,
      screenShareSimulcastLayers: requestedOptions.screenShareSimulcastLayers,
    );

    if (!gravixDetached) await track.start();

    // GRAVIX (0.8.4): see _publishAudioTrack
    if (leaves != _gravixLeaves) throw TrackPublishException('publish of ${track.source.name}: the room was left');
    if (_gravixHonorOffCalls && room.engine.gravixRestartGen != gravixSessionGen) {
      throw GravixSessionReplacedException('publish of ${track.source.name}: landed after its session was replaced');
    }
    final pub = LocalTrackPublication<LocalVideoTrack>(participant: this, info: trackInfo, track: track);
    _gravixPublishedOnSession[pub] = gravixSessionGen;
    // GRAVIX (0.7.1): stats from the publisher's connection-wide getStats().
    track.gravixStatsPeerConnection = () => room.engine.publisher?.pc;
    addTrackPublication(pub);
    if (track.source == TrackSource.camera) {
      unawaited(GravixForegroundService.roomPublished(room, camera: true));
    }
    pub.backupVideoCodec = publishOptions.backupVideoCodec;

    // did publish
    await track.onPublish();
    await track.processor?.onPublish(room);

    final listener = track.createListener();
    listener.on((TrackEndedEvent event) async {
      logger.fine('TrackEndedEvent: ${event.track}');
      await gravixPublicationLost(pub.sid); // no request of the app's: it may still want it
    });

    if (!_gravixWithholdPublished(track)) {
      [events, room.events].emit(LocalTrackPublishedEvent(participant: this, publication: pub));
    }

    return pub;
  }

  Future<void> removePublishedTrack(String trackSid, {bool notify = true}) async {
    // GRAVIX (0.8.4): the app's request: a later move must not open it again
    final asked = trackPublications[trackSid] ?? _gravixRepublishPending.firstWhereOrNull((p) => p.sid == trackSid);
    if (asked?.source == TrackSource.camera) {
      _gravixCameraWanted = false;
      _gravixOffOpen.remove(TrackSource.camera);
    }
    if (asked?.source == TrackSource.microphone) {
      _gravixMicWanted = false;
      _gravixOffOpen.remove(TrackSource.microphone);
    }
    await _gravixRemovePublished(trackSid, notify: notify);
  }

  @override
  @internal
  void addTrackPublication(LocalTrackPublication pub) {
    super.addTrackPublication(pub);
    // GRAVIX (0.12.3): a mic published while voice-only muted (a republish under music); its
    // voice-only changes from now on, while it is this participant's publication
    final track = pub.track;
    if (track is LocalAudioTrack && pub.source == TrackSource.microphone) {
      track.gravixOnVoiceOnlyChanged = () {
        if (identical(trackPublications[pub.sid], pub)) gravixSyncVoiceMuted();
      };
      gravixSyncVoiceMuted();
    }
  }

  /// GRAVIX (0.8.4): the server took it, or the capture ended: no request of the app's, which may
  /// still want it (the data saver reopens such a camera).
  @internal
  Future<void> gravixPublicationLost(String trackSid) {
    // GRAVIX (camera guard): the effect's own camera track lost: its service closes the effect camera
    final track = trackPublications[trackSid]?.track;
    if (track != null && track.gravixEffectCamera) {
      try {
        track.gravixOnEffectLost?.call();
      } catch (e) {
        logger.warning('effect camera loss hook: $e');
      }
    }
    return _gravixRemovePublished(trackSid, notify: true);
  }

  Future<void> _gravixRemovePublished(String trackSid, {required bool notify}) async {
    logger.finer('Unpublish track sid: $trackSid, notify: $notify');
    final pub = trackPublications.remove(trackSid);
    if (pub == null) {
      // GRAVIX (0.8.4): between sessions: a full rejoin has it, to publish again
      if (_gravixHonorOffCalls) {
        final pending = _gravixRepublishPending.firstWhereOrNull((p) => p.sid == trackSid);
        if (pending != null) {
          await _gravixDropPending(pending, notify: notify);
          return;
        }
      }
      logger.warning('Publication not found $trackSid');
      return;
    }
    final track = pub.track;
    if (track != null) {
      if (room.roomOptions.stopLocalTrackOnUnpublish) {
        await track.stop();
      }

      final sender = track.transceiver?.sender;
      var didRemoveSender = false;
      if (sender != null) {
        // GRAVIX (0.4.19): the m-line stays (inactive); its mid is not reused
        GravixPubLog.step(
          'senderRemove',
          pc: room.engine.publisher?.gravixLogLabel,
          detail: 'kind=${track.kind.name} source=${track.source.name} mid=${GravixPubLog.midOf(track.transceiver)}',
        );
        try {
          await room.engine.publisher?.pc.removeTrack(sender);
        } catch (e) {
          logger.warning('[$objectId] rtc.removeTrack() did throw $e');
        }
        didRemoveSender = true;
      }

      // not gated on the primary sender, stale backup codec state must not
      // survive unpublish even when the track never got a live sender
      if (track is LocalVideoTrack) {
        // remove each backup sender on its own, one failure should not
        // prevent removal of the others
        for (final simulcastTrack in track.simulcastCodecs.values.toList()) {
          final simulcastSender = simulcastTrack.sender;
          if (simulcastSender == null) {
            continue;
          }
          try {
            await room.engine.publisher?.pc.removeTrack(simulcastSender);
          } catch (e) {
            logger.warning('[$objectId] rtc.removeTrack() did throw $e');
          }
          simulcastTrack.sender = null;
          didRemoveSender = true;
        }
        track.clearSimulcastState();
      }

      // doesn't make sense to negotiate if already disposed
      if (didRemoveSender && !isDisposed) {
        // manual negotiation since track changed
        await room.engine.negotiate();
      }

      // did unpublish
      await track.onUnpublish();

      if (track.processor != null) {
        await track.processor?.onUnpublish();
        await track.stopProcessor();
      }
    }

    // After the capture is torn down: stopping the mediaProjection foreground
    // service ends the projection itself on Android 14+.
    if (pub.source == TrackSource.screenShareVideo && lkPlatformIs(PlatformType.android)) {
      await AndroidScreenCapture.release();
    }

    if (notify) {
      [events, room.events].emit(LocalTrackUnpublishedEvent(participant: this, publication: pub));
    }

    await pub.dispose();
    // GRAVIX (0.12.3): no mic, no voice-only mute
    if (pub.source == TrackSource.microphone) gravixSyncVoiceMuted();
  }

  /// Convenience method to unpublish all tracks.
  Future<void> unpublishAllTracks({bool notify = true, bool? stopOnUnpublish}) async {
    final trackSids = trackPublications.keys.toSet();
    for (final trackid in trackSids) {
      await removePublishedTrack(trackid, notify: notify);
    }
  }

  /// The full reconnect's generation each publication's AddTrack went out on: a reconnect's
  /// republish leaves alone what is on its own session already.
  final Expando<int> _gravixPublishedOnSession = Expando<int>('gravixPublishedOnSession');

  /// Publications a full rejoin is republishing that are not published yet. A
  /// newer rejoin takes them over (otherwise the muted mic could be lost between
  /// two back-to-back rejoins).
  final List<LocalTrackPublication> _gravixRepublishPending = [];

  /// GRAVIX (0.4.15): the room is left: nothing is republished any more, and (0.8.4) every track a
  /// reconnect still holds is closed.
  @internal
  Future<void> gravixForgetRepublish() async {
    final held = _gravixRepublishPending.toList();
    final run = _gravixRepublishing;
    _gravixRepublishPending.clear();
    _gravixScreenWanted = false;
    _gravixInterrupted.clear();
    _gravixOffOpen.clear();
    _gravixLeaves++;
    _gravixMicWanted = false;
    gravixMicOptions = null;
    // GRAVIX (0.8.4): this Room's next room must not open the camera of this one
    _gravixCameraWanted = false;
    gravixCameraOptions = null;
    for (final pub in held) {
      final track = pub.track;
      final publishing = run != null && identical(run.pub, pub);
      if (publishing) {
        run.dropped = true;
        run.leaving = true;
      }
      if (track != null) await _gravixCloseDropped(pub, track, always: true);
      [events, room.events].emit(LocalTrackUnpublishedEvent(participant: this, publication: pub));
      if (!publishing) await pub.dispose();
    }
  }

  bool get _gravixHonorOffCalls => room.roomOptions.recovery.republishHonorsOffCalls;

  /// GRAVIX (0.8.4): how many times the room was left: a capture that outlived a leave is no one's.
  int _gravixLeaves = 0;

  /// A capture just opened: closes it and says true if nobody wants it any more. The room was left
  /// meanwhile (whatever room this Room is in now never asked for it), or the app turned it off.
  Future<bool> _gravixCaptureUnwanted(LocalTrack track, int leaves) async {
    final left = leaves != _gravixLeaves || room.gravixIsLeaving;
    final source = track.source;
    final off =
        _gravixHonorOffCalls &&
        (source == TrackSource.microphone || source == TrackSource.camera || source == TrackSource.screenShareVideo) &&
        !_gravixWanted(source);
    if (!left && !off) return false;
    logger.info('closing a ${source.name} capture nobody wants any more (left=$left)');
    try {
      await track.stop();
      await track.dispose();
    } catch (e) {
      logger.warning('closing a capture: ${e.runtimeType}');
    }
    return true;
  }

  void _gravixReportRepublishFailed(LocalTrackPublication pub, Object error) {
    if (pub.source == TrackSource.camera) gravixCameraEnableFailed();
    [events, room.events].emit(LocalTrackRepublishFailedEvent(participant: this, publication: pub, error: error));
  }

  LocalTrackPublication? _gravixPendingFor(TrackSource source) =>
      _gravixRepublishPending.firstWhereOrNull((p) => p.source == source);

  /// The republish under way, or waiting for the publish queue. An older one superseded by a newer
  /// rejoin can still be ending.
  _GravixRepublishRun? _gravixRepublishing;

  /// The app already heard this track is gone: its publish is not reported.
  bool _gravixWithholdPublished(LocalTrack track) {
    final run = _gravixRepublishing;
    if (run == null || !run.dropped || !identical(run.pub.track, track)) return false;
    run.publishedWithheld = true;
    return true;
  }

  /// Mutes running on tracks still to be republished; their publish waits for them.
  final Map<LocalTrack, Future<void>> _gravixPendingMutes = {};

  /// Unmutes under way, see [_gravixMutePending].
  final Map<LocalTrack, Future<void>> _gravixUnmuting = {};

  /// Tracks whose capture closes when their republish landed.
  final Set<LocalTrack> _gravixStopWhenLanded = {};

  /// GRAVIX (0.8.4): an off call for a track between two sessions: there is no publication to find,
  /// so it acts on the track. The AddTrack reads the mute from here on, whatever the publish queue
  /// is doing. A publish under way needs its capture, so that one closes when it lands.
  Future<void> _gravixMutePending(LocalTrackPublication pub, {required bool stopOnMute}) {
    final track = pub.track;
    if (track == null) return Future<void>.value();
    // muted, but an unmute is under way: the newest call wins, so this mute follows it
    final unmuting = _gravixUnmuting[track];
    if (track.muted && unmuting == null) return Future<void>.value();
    final busy = _gravixPendingMutes[track];
    if (busy != null) return busy;
    final publishing = identical(_gravixRepublishing?.pub, pub);
    track.gravixMuteComing = true;
    final done = () async {
      try {
        if (unmuting != null) await unmuting.then<void>((_) {}, onError: (Object _) {});
        await track.mute(stopOnMute: stopOnMute && !publishing);
        if (publishing && stopOnMute) _gravixStopWhenLanded.add(track);
      } catch (e) {
        // the sender it pauses belongs to the old session; the track must go silent all the same
        logger.warning('muting a track being republished: ${e.runtimeType}');
        await track.disable();
        track.updateMuted(true, shouldSendSignal: false);
      } finally {
        track.gravixMuteComing = false;
        _gravixPendingMutes.remove(track);
      }
    }();
    _gravixPendingMutes[track] = done;
    return done;
  }

  /// GRAVIX (0.8.4): an unpublish for a track between two sessions. It never goes out, or, with its
  /// AddTrack already out, goes as soon as it lands.
  Future<void> _gravixDropPending(LocalTrackPublication pub, {required bool notify}) async {
    _gravixRepublishPending.removeWhere((p) => identical(p, pub));
    final track = pub.track;
    final run = _gravixRepublishing;
    if (run != null && identical(run.pub, pub)) {
      // its publish is under way, and needs the capture: the run closes it
      run.dropped = true;
      await _gravixMutePending(pub, stopOnMute: false);
      if (notify) [events, room.events].emit(LocalTrackUnpublishedEvent(participant: this, publication: pub));
      return;
    }
    if (track != null) await _gravixCloseDropped(pub, track);
    if (notify) [events, room.events].emit(LocalTrackUnpublishedEvent(participant: this, publication: pub));
    await pub.dispose();
  }

  /// A track dropped between two sessions that has no publication to remove: its capture, then the
  /// screen capture's service, in that order (stopping the service ends the projection).
  Future<void> _gravixCloseDropped(LocalTrackPublication pub, LocalTrack track, {bool always = false}) async {
    if (always) track.gravixClosedByLeave = true;
    if (always || room.roomOptions.stopLocalTrackOnUnpublish) await track.stop();
    await track.onUnpublish();
    if (track.processor != null) {
      await track.processor?.onUnpublish();
      await track.stopProcessor();
    }
    if (pub.source == TrackSource.screenShareVideo && lkPlatformIs(PlatformType.android)) {
      await AndroidScreenCapture.release();
    }
  }

  /// GRAVIX (0.8.4): an on call for a [source] track between two sessions waits for the reconnect to
  /// end. False: the room was left.
  @internal
  Future<bool> gravixAfterHeldTrack(TrackSource source) async {
    if (!_gravixHonorOffCalls || _gravixPendingFor(source) == null) return true;
    return room.gravixAfterSessionReplaced(untilItEnds: true);
  }

  /// The room service's camera effect turns off a camera a full rejoin still holds.
  @internal
  Future<void> gravixDropPendingRepublish(TrackSource source) async {
    if (!_gravixHonorOffCalls) return;
    final pending = _gravixPendingFor(source);
    if (pending != null) await _gravixDropPending(pending, notify: true);
  }

  /// 0.12.2: a mic republished muted with its capture still running (a mute that
  /// releases the mic): WebRTC opens the recorder for the new send stream even
  /// though it is muted, so it is closed once the publish landed.
  Future<void> _gravixCloseRepublishedMutedMic(LocalTrack track) async {
    // 2026-11-30: republished with no capture (detached): its recorder is closed too
    // (not awaited: up to ~3 s, and the rejoin's other tracks wait behind this one)
    if (track is LocalAudioTrack && track.muted && !track.isActive) {
      unawaited(track.gravixCloseDetachedRecorder());
      return;
    }
    if (track is! LocalAudioTrack || !track.muted || !track.isActive || track.gravixMuteKeepsCapture) return;
    if (!track.currentOptions.stopAudioCaptureOnMute) return;
    await track.gravixCloseMutedCapture();
  }

  /// One track's republish: the publish queue, then the mute state as it is by then.
  Future<void> _gravixRepublishOne(LocalTrackPublication pub, LocalTrack track, int restartGen) async {
    final detachStopped = room.roomOptions.recovery.republishStoppedTracksMuted;
    final run = _gravixRepublishing = _GravixRepublishRun(pub);
    Future<void> closeIfAsked() async {
      final muting = _gravixPendingMutes[track];
      if (muting != null) await muting;
      // an engine or voice-only mute lives on its capture: its unmute restarts nothing
      if (_gravixStopWhenLanded.remove(track) && track.muted && !track.gravixMuteKeepsCapture) {
        if (track is LocalAudioTrack) {
          await track.gravixCloseMutedCapture();
        } else {
          await track.stop();
        }
      } else {
        await _gravixCloseRepublishedMutedMic(track);
      }
    }

    try {
      final landed = await _publishRunners.forSource(track.source).run(() async {
        if (run.dropped) return null;
        // queued behind another publish while a newer rejoin began: that one republishes this track
        if (room.engine.gravixRestartGen != restartGen) {
          throw GravixSessionReplacedException(
            'republish of ${track.source.name}: its session was replaced in the queue',
          );
        }
        final muting = _gravixPendingMutes[track];
        if (muting != null) await muting;
        // a full reconnect replaced the peer connection, so any simulcast
        // codec senders the track still holds belong to the old one
        if (track is LocalVideoTrack) track.clearSimulcastState();
        final detached = detachStopped && track.muted && !track.isActive;
        if (detached) logger.info('republishing the stopped muted ${track.source} without a capture');
        return track is LocalAudioTrack
            ? _publishAudioTrack(track, gravixDetached: detached)
            : _publishVideoTrack(track as LocalVideoTrack, gravixDetached: detached);
      });
      final muting = _gravixPendingMutes[track];
      if (muting != null) await muting;
      if (landed == null) {
        if (run.dropped) {
          await _gravixCloseDropped(pub, track, always: run.leaving);
          await pub.dispose();
        }
        return;
      }
      if (run.dropped) {
        // a "published" that went out gets its "unpublished". Not the app's request: that was
        // made already, and a newer one may have followed it.
        await _gravixRemovePublished(landed.sid, notify: !run.publishedWithheld);
        if (run.leaving) await track.stop();
        return;
      }
      // muted after its AddTrack went out: the server is told under the new sid
      final info = landed.latestInfo;
      if (info != null && info.muted != track.wireMuted) {
        room.engine.signalClient.sendMuteTrack(landed.sid, track.wireMuted);
      }
      if (info != null && info.muted != track.muted) landed.updateFromInfo(info.deepCopy()..muted = track.muted);
      await closeIfAsked();
    } catch (_) {
      // a session replaced too: the next republish goes out without a capture
      await closeIfAsked();
      if (!run.dropped) rethrow;
      // the app already heard it is gone
      await _gravixCloseDropped(pub, track, always: run.leaving);
      await pub.dispose();
    } finally {
      if (identical(_gravixRepublishing, run)) _gravixRepublishing = null;
      run.done.complete();
    }
  }

  /// GRAVIX (2026-10-11): a rejoin still has to republish a [source] track. Its
  /// publication is missing on purpose meanwhile; the host-camera restore
  /// (GravixDataSaver) must not open a second camera into that window.
  @internal
  bool gravixRepublishPending(TrackSource source) => _gravixRepublishPending.any((p) => p.source == source);

  Future<void> rePublishAllTracks() async {
    final restartGen = room.engine.gravixRestartGen;
    bool superseded() => room.engine.gravixRestartGen != restartGen;
    // what the previous rejoin did not finish, then what is published now; one
    // entry per track
    final pubs = <LocalTrackPublication>[];
    final onThisSession = <String, LocalTrackPublication>{};
    final keep = room.roomOptions.recovery.republishKeepsNewSessionTracks;
    for (final pub in [..._gravixRepublishPending, ...trackPublications.values]) {
      if (keep && _gravixPublishedOnSession[pub] == restartGen) {
        onThisSession[pub.sid] = pub;
        continue;
      }
      if (pub.track == null) continue;
      final same = pubs.indexWhere((p) => identical(p.track, pub.track));
      if (same < 0) {
        pubs.add(pub);
      } else if (_gravixHonorOffCalls) {
        // a superseded republish landed it again and is still ending: the newest sid is the one the
        // app can name
        pubs[same] = pub;
      }
    }
    // GRAVIX (2026-11-04, simulator, 3 of 12 joins into a room with video): a publish that passed
    // its "move under way?" check before the move can reach its AddTrack after the new session's
    // JoinResponse (the recorder start takes 150 ms). It is published on this session; sending the
    // same cid again gets no answer from the SFU, the reconnect sits out the publish deadline, and
    // the publication is dropped with the mic still live at the server.
    pubs.removeWhere((p) => onThisSession.values.any((k) => identical(k.track, p.track)));
    _gravixRepublishPending
      ..clear()
      ..addAll(pubs);
    trackPublications.clear();
    trackPublications.addAll(onThisSession);
    // GRAVIX (0.8.4): turned off just before this, its off call not through yet
    if (_gravixHonorOffCalls) {
      for (final pub in pubs) {
        if (!_gravixOffOpen.contains(pub.source)) continue;
        unawaited(_gravixMutePending(pub, stopOnMute: _gravixDefaultStopOnMute(pub.source)));
      }
    }
    final detachStopped = room.roomOptions.recovery.republishStoppedTracksMuted;
    for (LocalTrackPublication pub in pubs) {
      if (superseded()) {
        // a newer rejoin replaced the session: it republishes what is left
        logger.info('republish: the session was replaced; ${_gravixRepublishPending.length} left for the next one');
        return;
      }
      final track = pub.track;
      // GRAVIX (0.8.4): unpublished while it waited
      if (_gravixHonorOffCalls && !_gravixRepublishPending.any((p) => identical(p, pub))) continue;
      // GRAVIX (0.4.15, field 2026-10-09 03:50:13.919): a track muted with
      // stopOnMute (stopAudioCaptureOnMute, the default) has no native track any
      // more; handing it to addTransceiver threw "track is null" out of the
      // rejoin, which then never emitted RoomReconnectedEvent. Republish it muted
      // with no capture behind it: the unmute restarts the capture on the new
      // sender (LocalTrack.unmute -> restartTrack -> replaceTrack), and the
      // microphone is not reopened while muted.
      final detached = detachStopped && track != null && track.muted && !track.isActive;
      try {
        if (_gravixHonorOffCalls && track != null) {
          // not through publishAudioTrack: a republish is no request of the app's, so it says nothing
          // of what the app wants. A replaced session is the next rejoin's, below.
          await _gravixRepublishOne(pub, track, restartGen);
        } else if (track is LocalAudioTrack) {
          if (detached) {
            logger.info('republishing the stopped muted ${track.source} without a capture');
            await _publishRunners.forSource(track.source).run(() => _publishAudioTrack(track, gravixDetached: true));
            unawaited(track.gravixCloseDetachedRecorder()); // see _gravixCloseRepublishedMutedMic
          } else {
            await publishAudioTrack(track);
            await _gravixCloseRepublishedMutedMic(track);
          }
        } else if (track is LocalVideoTrack) {
          // a full reconnect replaced the peer connection, so any simulcast
          // codec senders the track still holds belong to the old one
          track.clearSimulcastState();
          if (detached) {
            logger.info('republishing the stopped muted ${track.source} without a capture');
            await _publishRunners.forSource(track.source).run(() => _publishVideoTrack(track, gravixDetached: true));
          } else {
            // the queue, not publishVideoTrack: that one waits for the move this republish is part of
            if (_gravixJoinCameraBusy != null) await _gravixAfterJoinCamera(track.source);
            await _publishRunners.forSource(track.source).run(() => _publishVideoTrack(track));
          }
        }
        _gravixRepublishPending.removeWhere((p) => identical(p, pub));
      } catch (error) {
        if (error is GravixSessionReplacedException || superseded()) {
          // GRAVIX (0.4.15, F4): not a failure: the next session republishes it
          logger.info('republishing ${pub.source}: the session was replaced; the next rejoin republishes it');
          return;
        }
        _gravixRepublishPending.removeWhere((p) => identical(p, pub));
        // GRAVIX (0.4.15): one track that cannot be republished must not abort the
        // rejoin (the other tracks, RoomReconnectedEvent): report it instead.
        logger.severe('republishing ${pub.source} after the rejoin failed: $error');
        if (_gravixHonorOffCalls) {
          // nothing publishes it now: no capture stays open behind a track the app hears is gone
          await track?.stop();
          if (pub.source == TrackSource.screenShareVideo && lkPlatformIs(PlatformType.android)) {
            await AndroidScreenCapture.release();
          }
          _gravixReportRepublishFailed(pub, error);
        } else {
          [events, room.events].emit(LocalTrackRepublishFailedEvent(participant: this, publication: pub, error: error));
        }
      }
    }
  }

  /// Publish a new data payload to the room.
  /// @param reliable, when true, data will be sent reliably.
  /// @param destinationIdentities When empty, data will be forwarded to each participant in the room.
  /// @param topic, the topic under which the message gets published.
  Future<void> publishData(List<int> data, {bool? reliable, List<String>? destinationIdentities, String? topic}) async {
    final publishReliably = reliable == true;
    final packet = lk_models.DataPacket(
      kind: publishReliably ? lk_models.DataPacket_Kind.RELIABLE : lk_models.DataPacket_Kind.LOSSY,
      user: lk_models.UserPacket(
        payload: data,
        participantIdentity: identity,
        destinationIdentities: destinationIdentities,
        topic: topic,
      ),
    );

    await room.engine.sendDataPacket(packet, reliability: publishReliably ? Reliability.reliable : Reliability.lossy);
  }

  /// Sets and updates the metadata of the local participant.
  /// Note: this requires `CanUpdateOwnMetadata` permission encoded in the token.
  /// @param metadata
  Future<void> setMetadata(String metadata) {
    final requestId = room.engine.signalClient.sendUpdateLocalMetadata(
      lk_rtc.UpdateParticipantMetadata(name: name, metadata: metadata),
    );
    return _waitForRequestResponse(requestId);
  }

  /// GRAVIX (0.12.3): the voice-muted attribute value last sent (null: not known to be on the
  /// server, e.g. after a full rejoin).
  bool? _gravixVoiceMutedSent;

  /// GRAVIX (0.12.3): the published microphone is muted voice-only (room music keeps its audio
  /// live, so the room's speaker level for this participant is the song).
  bool get gravixVoiceOnlyMuted {
    for (final pub in trackPublications.values) {
      final t = pub.track;
      if (pub.source == TrackSource.microphone && t is LocalAudioTrack && t.voiceOnlyMuted) return true;
    }
    return false;
  }

  /// GRAVIX (0.12.3, Tuki 2026-11-28: a host muted mid-song showed as speaking to the whole room):
  /// the speakers this device shows, and the attribute every listener's SDK reads
  /// ([kGravixVoiceMutedAttribute]), follow [gravixVoiceOnlyMuted]. Called when the mic's
  /// voice-only mute changes and when a mic is published or unpublished.
  /// Rollback: [RoomOptions.gravixMutedMusicNotSpeaking] false.
  @internal
  void gravixSyncVoiceMuted() {
    if (!room.roomOptions.gravixMutedMusicNotSpeaking || isDisposed) return;
    room.gravixRefreshSpeakers();
    final want = gravixVoiceOnlyMuted;
    if (want != _gravixVoiceMutedLastWant) {
      // a new mute state (the user's toggle) gets its own attempts
      _gravixVoiceMutedLastWant = want;
      _gravixVoiceMutedWrites = 0;
    }
    if (want == _gravixVoiceMutedSent) return;
    if (_gravixVoiceMutedSent == null && !want && attributes[kGravixVoiceMutedAttribute] != '1') {
      // nothing on the server to clear (a plain mute, no music)
      _gravixVoiceMutedSent = false;
      return;
    }
    // bounded: a server that never keeps the value (no permission, a stripped key) must not get
    // a write per participant update for the whole mute
    if (_gravixVoiceMutedWrites >= _gravixVoiceMutedMaxWrites) return;
    _gravixVoiceMutedWrites++;
    _gravixVoiceMutedSent = want;
    logger.info('mic: voice-only mute ${want ? 'on' : 'off'}; attribute $kGravixVoiceMutedAttribute sent');
    // Only the attribute: a request carrying this participant's cached name and metadata could
    // revert an app's own setName / setMetadata still in flight (the server leaves an empty name
    // or metadata as it is, and an empty attribute value removes the key).
    final requestId = room.engine.signalClient.sendUpdateLocalMetadata(
      lk_rtc.UpdateParticipantMetadata(attributes: {kGravixVoiceMutedAttribute: want ? '1' : ''}.entries),
    );
    unawaited(
      _waitForRequestResponse(requestId).then(
        (_) {
          if (_gravixVoiceMutedSent == want) _gravixVoiceMutedWrites = 0;
        },
        onError: (Object e) {
          // e.g. a token without canUpdateOwnMetadata (listeners then see the 0.12.2 behaviour), or
          // a request lost with its socket: not known to be on the server, so tried again (bounded)
          logger.warning('mic: the $kGravixVoiceMutedAttribute attribute was not set: $e');
          if (_gravixVoiceMutedSent != want || isDisposed) return;
          _gravixVoiceMutedSent = null;
          Timer(_gravixVoiceMutedRetry, gravixSyncVoiceMuted);
        },
      ),
    );
  }

  /// GRAVIX (0.12.3): voice-muted attribute writes since the last one the server confirmed.
  int _gravixVoiceMutedWrites = 0;
  bool? _gravixVoiceMutedLastWant;
  static const _gravixVoiceMutedMaxWrites = 4;

  @visibleForTesting
  static Duration gravixVoiceMutedRetryDelay = const Duration(seconds: 2);
  Duration get _gravixVoiceMutedRetry => gravixVoiceMutedRetryDelay;

  /// Sets and updates the attributes of the local participant.
  /// @attributes key-value pairs to set
  Future<void> setAttributes(Map<String, String> attributes) {
    final requestId = room.engine.signalClient.sendUpdateLocalMetadata(
      lk_rtc.UpdateParticipantMetadata(name: name, metadata: metadata, attributes: attributes.entries),
    );
    return _waitForRequestResponse(requestId);
  }

  /// Sets and updates the name of the local participant.
  ///  Note: this requires `CanUpdateOwnMetadata` permission encoded in the token.
  ///  @param name
  Future<void> setName(String name) {
    final requestId = room.engine.signalClient.sendUpdateLocalMetadata(
      lk_rtc.UpdateParticipantMetadata(name: name, metadata: metadata),
    );
    return _waitForRequestResponse(requestId);
  }

  Future<void> _waitForRequestResponse(int requestId) {
    final completer = Completer<void>();
    _pendingSignalRequests[requestId] = completer;
    return completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        _pendingSignalRequests.remove(requestId);
        throw TimeoutException('Signal request timed out');
      },
    );
  }

  @internal
  void handleSignalRequestResponse(lk_rtc.RequestResponse response) {
    final completer = _pendingSignalRequests.remove(response.requestId);
    if (completer != null && !completer.isCompleted) {
      if (response.reason != lk_rtc.RequestResponse_Reason.OK) {
        completer.completeError(
          UnexpectedStateException('Signal request failed: ${response.reason} - ${response.message}'),
        );
      } else {
        completer.complete();
      }
    }
  }

  /// A convenience property to get all video tracks.
  @override
  List<LocalTrackPublication<LocalVideoTrack>> get videoTrackPublications =>
      trackPublications.values.whereType<LocalTrackPublication<LocalVideoTrack>>().toList();

  /// A convenience property to get all audio tracks.
  @override
  List<LocalTrackPublication<LocalAudioTrack>> get audioTrackPublications =>
      trackPublications.values.whereType<LocalTrackPublication<LocalAudioTrack>>().toList();

  @override
  LocalTrackPublication? getTrackPublicationByName(String name) {
    final track = super.getTrackPublicationByName(name);
    if (track != null) {
      return track;
    }
    return null;
  }

  @override
  LocalTrackPublication? getTrackPublicationBySid(String sid) {
    final track = super.getTrackPublicationBySid(sid);
    if (track != null) {
      return track;
    }
    return null;
  }

  @override
  LocalTrackPublication? getTrackPublicationBySource(TrackSource source) {
    final track = super.getTrackPublicationBySource(source);
    if (track != null) {
      return track;
    }
    return null;
  }

  /// Shortcut for publishing a [TrackSource.camera]
  Future<LocalTrackPublication?> setCameraEnabled(bool enabled, {CameraCaptureOptions? cameraCaptureOptions}) async {
    cameraCaptureOptions ??= room.roomOptions.defaultCameraCaptureOptions;
    return setSourceEnabled(TrackSource.camera, enabled, cameraCaptureOptions: cameraCaptureOptions);
  }

  /// Shortcut for publishing a [TrackSource.microphone]
  Future<LocalTrackPublication?> setMicrophoneEnabled(bool enabled, {AudioCaptureOptions? audioCaptureOptions}) async {
    audioCaptureOptions ??= room.roomOptions.defaultAudioCaptureOptions;
    return setSourceEnabled(TrackSource.microphone, enabled, audioCaptureOptions: audioCaptureOptions);
  }

  /// Shortcut for publishing a [TrackSource.screenShareVideo]
  Future<LocalTrackPublication?> setScreenShareEnabled(
    bool enabled, {
    bool? captureScreenAudio,
    ScreenShareCaptureOptions? screenShareCaptureOptions,
  }) async {
    screenShareCaptureOptions ??= room.roomOptions.defaultScreenShareCaptureOptions;
    return setSourceEnabled(
      TrackSource.screenShareVideo,
      enabled,
      captureScreenAudio: captureScreenAudio,
      screenShareCaptureOptions: screenShareCaptureOptions,
    );
  }

  /// A convenience method to publish a track for a specific [TrackSource].
  /// This is the recommended method to publish tracks.
  /// GRAVIX (2026-10-21): the camera's last setCameraEnabled / setSourceEnabled
  /// request (true = on), whether or not its publish succeeded.
  bool get gravixCameraWanted => _gravixCameraWanted;
  set gravixCameraWanted(bool wanted) {
    _gravixCameraWanted = wanted;
    _gravixNoteWanted(TrackSource.camera, wanted);
  }

  bool _gravixCameraWanted = false;

  /// GRAVIX (0.8.4): the app's last screen share request: nothing else reads it.
  bool _gravixScreenWanted = false;

  /// GRAVIX (0.8.4): how many requests each source has had: the newest call decides.
  final Map<TrackSource, int> _gravixAsks = {};

  int _gravixNoteAsk(TrackSource source) => _gravixAsks[source] = (_gravixAsks[source] ?? 0) + 1;

  /// How many requests [source] has had.
  @internal
  int gravixAskCount(TrackSource source) => _gravixAsks[source] ?? 0;

  /// GRAVIX (0.8.4): sources turned off whose off call has not been through yet. Not "not wanted",
  /// which is also the state of a join's microphone nobody asked for through these flags, or of a
  /// track unmuted on its publication.
  final Set<TrackSource> _gravixOffOpen = {};

  bool _gravixDefaultStopOnMute(TrackSource source) => switch (source) {
    TrackSource.camera => room.roomOptions.defaultCameraCaptureOptions.stopCameraCaptureOnMute,
    TrackSource.microphone => room.roomOptions.defaultAudioCaptureOptions.stopAudioCaptureOnMute,
    _ => true,
  };

  /// The app's request, set before any queue: a track between two sessions hears of it at once.
  void _gravixNoteWanted(TrackSource source, bool wanted) {
    _gravixNoteAsk(source);
    if (wanted) {
      _gravixOffOpen.remove(source);
      return;
    }
    _gravixOffOpen.add(source);
    if (!_gravixHonorOffCalls) return;
    final pending = _gravixPendingFor(source);
    if (pending != null) unawaited(_gravixMutePending(pending, stopOnMute: _gravixDefaultStopOnMute(source)));
  }

  /// GRAVIX (2026-11-04): the capture options of the app's last camera request: a media
  /// move's republish opens the same camera.
  @internal
  CameraCaptureOptions? gravixCameraOptions;

  /// GRAVIX (2026-11-04, Gulf test): the same for the microphone. A publish a full reconnect
  /// interrupts goes out on the new session unless this says the app changed its mind.
  bool get gravixMicWanted => _gravixMicWanted;
  set gravixMicWanted(bool wanted) {
    _gravixMicWanted = wanted;
    _gravixNoteWanted(TrackSource.microphone, wanted);
  }

  bool _gravixMicWanted = false;

  /// The capture options of the app's last microphone request.
  @internal
  AudioCaptureOptions? gravixMicOptions;

  /// Sources whose publish a full reconnect interrupted (`_gravixSessionWasReplaced`). They are
  /// not in [trackPublications], so [rePublishAllTracks] knows nothing of them:
  /// [gravixPublishInterrupted] does them, right after it.
  final Set<TrackSource> _gravixInterrupted = {};

  /// A publish whose session goes on being replaced stops trying at this many (each try is
  /// a whole reconnect's worth of waiting).
  static const int _gravixPublishRetries = 3;

  /// The session this publish started on is gone: its answer will never come.
  bool _gravixSessionWasReplaced(Object error, int gen) =>
      error is GravixSessionReplacedException || room.engine.gravixRestartGen != gen;

  bool _gravixWanted(TrackSource source) => switch (source) {
    TrackSource.microphone => gravixMicWanted,
    TrackSource.camera => gravixCameraWanted,
    TrackSource.screenShareVideo => _gravixScreenWanted,
    _ => false,
  };

  /// GRAVIX (2026-11-04, Gulf test): publishes on the new session what a full reconnect
  /// interrupted and the app still wants. Field, step b: `setMicEnabled(true)` ended with the
  /// session replaced and nothing tried again: app_mic_on true, no publication, nobody heard
  /// the user for the whole step. Runs in the reconnect, before "reconnected" is reported, so an
  /// app reading the state then sees the truth. Never throws: a failure is reported the way a
  /// failed republish is.
  @internal
  Future<void> gravixPublishInterrupted() async {
    for (final source in _gravixInterrupted.toList()) {
      _gravixInterrupted.remove(source);
      final name = source == TrackSource.microphone ? 'microphone' : source.name;
      if (!_gravixWanted(source)) {
        GravixRegionLog.step('mediaRepublish', '$name skip reason=not-wanted');
        continue;
      }
      if (getTrackPublicationBySource(source) != null || _gravixPendingFor(source) != null) continue;
      GravixRegionLog.step('mediaRepublish', '$name start region=${room.connectedRegion ?? '?'} reason=interrupted');
      final gen = room.engine.gravixRestartGen;
      try {
        await _gravixSetSourceEnabledNow(
          source,
          true,
          audioCaptureOptions: gravixMicOptions,
          cameraCaptureOptions: gravixCameraOptions,
        );
        GravixRegionLog.step('mediaRepublish', '$name ok');
      } catch (e) {
        GravixRegionLog.step('mediaRepublish', '$name fail reason=${e.runtimeType}');
        if (_gravixSessionWasReplaced(e, gen)) {
          _gravixInterrupted.add(source); // the next session's
        } else {
          logger.severe('publishing $name after the rejoin failed: $e');
          // a refused one is the media move's to publish again
          if (source == TrackSource.camera && !gravixIsMediaNotAllowed(e)) gravixCameraEnableFailed();
        }
      }
    }
  }

  Future<LocalTrackPublication?> setSourceEnabled(
    TrackSource source,
    bool enabled, {
    bool? captureScreenAudio,
    AudioCaptureOptions? audioCaptureOptions,
    CameraCaptureOptions? cameraCaptureOptions,
    ScreenShareCaptureOptions? screenShareCaptureOptions,
  }) async {
    if (_gravixJoinCameraBusy != null) await _gravixAfterJoinCamera(source);
    // GRAVIX (2026-10-21): what the app asked for last, so a region move after a
    // media refusal can publish the camera again (Room.gravixFailoverForMediaRefusal)
    if (source == TrackSource.camera) {
      _gravixCameraWanted = enabled;
      if (enabled) gravixCameraOptions = cameraCaptureOptions ?? gravixCameraOptions;
    }
    if (source == TrackSource.microphone) {
      _gravixMicWanted = enabled;
      if (enabled) gravixMicOptions = audioCaptureOptions ?? gravixMicOptions;
    }
    if (source == TrackSource.screenShareVideo) _gravixScreenWanted = enabled;
    final ask = _gravixNoteAsk(source);
    if (enabled) {
      _gravixOffOpen.remove(source);
    } else {
      _gravixOffOpen.add(source);
    }
    try {
      return await _gravixSetSourceEnabled(
        source,
        enabled,
        captureScreenAudio: captureScreenAudio,
        audioCaptureOptions: audioCaptureOptions,
        cameraCaptureOptions: cameraCaptureOptions,
        screenShareCaptureOptions: screenShareCaptureOptions,
      );
    } finally {
      // only while it is the newest call: a newer one may have opened it again
      if (!enabled && gravixAskCount(source) == ask) _gravixOffOpen.remove(source);
    }
  }

  Future<LocalTrackPublication?> _gravixSetSourceEnabled(
    TrackSource source,
    bool enabled, {
    bool? captureScreenAudio,
    AudioCaptureOptions? audioCaptureOptions,
    CameraCaptureOptions? cameraCaptureOptions,
    ScreenShareCaptureOptions? screenShareCaptureOptions,
  }) async {
    // GRAVIX (0.8.4): a mic swap holds the microphone for a moment: its result is what this call finds
    final swap = gravixMicSwap;
    if (enabled && source == TrackSource.microphone && _gravixHonorOffCalls && swap != null) await swap;
    // GRAVIX (0.8.4): a track between two sessions: its publication isn't there to be found
    final unpublishing = _gravixRepublishing;
    if (enabled &&
        _gravixHonorOffCalls &&
        unpublishing != null &&
        unpublishing.dropped &&
        unpublishing.pub.source == source) {
      await unpublishing.done.future; // its removal comes first: this call's camera is a new one
    }
    if (_gravixHonorOffCalls && _gravixPendingFor(source) != null) {
      if (enabled) {
        // an on call waits for the reconnect, however long, then the normal path below finds the
        // track; the newest call wins, and nothing opens beside it
        if (!await gravixAfterHeldTrack(source)) return null;
      } else {
        final pending = _gravixPendingFor(source)!;
        await _gravixOffForPending(source, pending, audioCaptureOptions, cameraCaptureOptions);
        return null;
      }
    }
    if (enabled &&
        _gravixHonorOffCalls &&
        (source == TrackSource.microphone || source == TrackSource.camera) &&
        !_gravixWanted(source)) {
      return null; // turned off again while it waited: that call has the last word
    }
    // GRAVIX (0.8.4): stopping a share doesn't wait for another track's publish, while it goes on
    if (!enabled && _gravixHonorOffCalls && source == TrackSource.screenShareVideo) {
      final share = getTrackPublicationBySource(source);
      if (share != null) {
        await removePublishedTrack(share.sid);
        final screenAudio = getTrackPublicationBySource(TrackSource.screenShareAudio);
        if (screenAudio != null) await removePublishedTrack(screenAudio.sid);
        return share;
      }
    }
    final isVideo = source == TrackSource.camera || source == TrackSource.screenShareVideo;
    final started = Stopwatch()..start();
    var moved = false;
    if (enabled && getTrackPublicationBySource(source) == null) {
      if (isVideo && !(source == TrackSource.screenShareVideo && lkPlatformIsWebMobile())) {
        // GRAVIX (2026-11-04): before the capture, so a call that can only fail opens no camera
        // and asks for no permission
        room.gravixForgetRefusal();
        try {
          moved = await room.gravixBeforeVideoPublish(source);
        } catch (e) {
          _gravixVideoEnableFailed(source, e, started);
          rethrow;
        }
        // turned off while it moved
        if (source == TrackSource.camera && !gravixCameraWanted) return null;
        if (source == TrackSource.screenShareVideo && _gravixHonorOffCalls && !_gravixScreenWanted) return null;
      } else if (source == TrackSource.microphone) {
        await room.gravixAfterMediaMove();
        // turned off while it waited (GRAVIX 0.8.4, as the camera above)
        if (_gravixHonorOffCalls && !_gravixMicWanted) return null;
      }
    }
    final gen = room.engine.gravixRestartGen;
    try {
      final publication = await _gravixSetSourceEnabledNow(
        source,
        enabled,
        captureScreenAudio: captureScreenAudio,
        audioCaptureOptions: audioCaptureOptions,
        cameraCaptureOptions: cameraCaptureOptions,
        screenShareCaptureOptions: screenShareCaptureOptions,
      );
      if (moved && publication != null) _gravixVideoEnableOk(source, started);
      return publication;
    } catch (e) {
      // GRAVIX (2026-11-04, Gulf test): a full reconnect, a media move or any other, ended this
      // publish. The reconnect publishes it on the new session; this call reports how that ended.
      final canResume = source == TrackSource.microphone || source == TrackSource.camera;
      if (enabled && canResume && !gravixIsMediaNotAllowed(e) && _gravixSessionWasReplaced(e, gen)) {
        _gravixInterrupted.add(source);
        // until a full reconnect ends, however long: a call that gave up here would report a failure
        // while the reconnect goes on to publish it live
        final back = await room.gravixAfterSessionReplaced(untilItEnds: _gravixHonorOffCalls);
        if (!_gravixWanted(source)) return null; // turned off meanwhile: that call has the last word
        // came too late for the reconnect's own round
        if (back) await gravixPublishInterrupted();
        final publication = getTrackPublicationBySource(source);
        if (publication != null) {
          if (isVideo) _gravixVideoEnableOk(source, started);
          return publication;
        }
        if (_gravixHonorOffCalls) {
          _gravixInterrupted.remove(source); // this call reports a failure: nothing may follow it
        }
        if (source == TrackSource.camera) gravixCameraEnableFailed();
        rethrow;
      }
      // GRAVIX (2026-11-04): the server refused the camera, or a media move ended its publish.
      // The move publishes it again, so this call reports how that ended: no failure when the
      // camera is up.
      final mediaLoss =
          enabled &&
          source == TrackSource.camera &&
          (gravixIsMediaNotAllowed(e) || (e is GravixSessionReplacedException && room.gravixMediaMoveUnderWay));
      if (!mediaLoss) {
        if (enabled && source == TrackSource.camera) gravixCameraEnableFailed();
        rethrow;
      }
      await room.gravixAfterRefusedPublish(e);
      final publication = getTrackPublicationBySource(source);
      if (publication != null) {
        _gravixVideoEnableOk(source, started);
        return publication;
      }
      _gravixVideoEnableFailed(source, e, started);
      rethrow;
    }
  }

  Future<LocalTrackPublication?> _gravixSetSourceEnabledNow(
    TrackSource source,
    bool enabled, {
    bool? captureScreenAudio,
    AudioCaptureOptions? audioCaptureOptions,
    CameraCaptureOptions? cameraCaptureOptions,
    ScreenShareCaptureOptions? screenShareCaptureOptions,
  }) {
    final leaves = _gravixLeaves;
    var held = false;
    return _publishRunners
        .forSource(source)
        .run(() async {
          if (TrackSource.screenShareVideo == source && lkPlatformIsWebMobile()) {
            throw TrackCreateException('Screen sharing is not supported on mobile devices');
          }

          logger.fine('setSourceEnabled(source: $source, enabled: $enabled)');

          // GRAVIX (0.8.4): queued meanwhile, so look again: the newest call decides, and a reconnect
          // may have taken the publication. On a track between two sessions an on opens nothing beside it.
          if (_gravixHonorOffCalls) {
            final pending = _gravixPendingFor(source);
            if (pending != null) {
              if (enabled) {
                held = true;
              } else {
                await _gravixOffForPending(source, pending, audioCaptureOptions, cameraCaptureOptions);
              }
              return null;
            }
            final tracked =
                source == TrackSource.microphone ||
                source == TrackSource.camera ||
                source == TrackSource.screenShareVideo;
            if (tracked && _gravixWanted(source) != enabled) return getTrackPublicationBySource(source);
          }

          final publication = getTrackPublicationBySource(source);
          if (publication != null) {
            final stopOnMute = switch (publication.source) {
              TrackSource.camera => cameraCaptureOptions?.stopCameraCaptureOnMute ?? true,
              TrackSource.microphone => audioCaptureOptions?.stopAudioCaptureOnMute ?? true,
              _ => true,
            };
            if (enabled) {
              final unmuting = publication.unmute(stopOnMute: stopOnMute);
              final track = publication.track;
              if (track != null) _gravixUnmuting[track] = unmuting;
              try {
                await unmuting;
              } finally {
                if (track != null) _gravixUnmuting.remove(track);
              }
            } else {
              if (source == TrackSource.screenShareVideo) {
                await removePublishedTrack(publication.sid);
                final screenAudio = getTrackPublicationBySource(TrackSource.screenShareAudio);
                if (screenAudio != null) {
                  await removePublishedTrack(screenAudio.sid);
                }
              } else {
                await publication.mute(stopOnMute: stopOnMute);
              }
            }
            return publication;
          } else if (enabled) {
            if (source == TrackSource.camera) {
              CameraCaptureOptions captureOptions =
                  cameraCaptureOptions ?? room.roomOptions.defaultCameraCaptureOptions;
              // Capture no bigger than the plan allows: encoding pixels the SFU
              // won't forward wastes CPU/battery. The publish-time clamp still
              // covers tracks created outside this path.
              final cap = _videoCapFor(TrackSource.camera);
              if (cap != null) {
                captureOptions = captureOptions.copyWith(
                  params: GravixVideoCap.clampParameters(captureOptions.params, cap),
                );
              }
              final track = await LocalVideoTrack.createCameraTrack(captureOptions);
              if (await _gravixCaptureUnwanted(track, leaves)) return null;
              return await _gravixPublishCapture(track);
            } else if (source == TrackSource.microphone) {
              final AudioCaptureOptions captureOptions =
                  audioCaptureOptions ?? room.roomOptions.defaultAudioCaptureOptions;
              final track = await LocalAudioTrack.create(captureOptions);
              if (await _gravixCaptureUnwanted(track, leaves)) return null;
              try {
                return await _publishAudioTrack(track);
              } catch (_) {
                // this call's capture closes with its publish, as the camera's does: the new session's
                // publish opens its own
                try {
                  await track.stop();
                  await track.dispose();
                } catch (e) {
                  logger.warning('closing a capture after a failed publish: ${e.runtimeType}');
                }
                rethrow;
              }
            } else if (source == TrackSource.screenShareVideo) {
              ScreenShareCaptureOptions captureOptions =
                  screenShareCaptureOptions ?? room.roomOptions.defaultScreenShareCaptureOptions;
              final screenCap = _videoCapFor(TrackSource.screenShareVideo);
              if (screenCap != null) {
                captureOptions = captureOptions.copyWith(
                  params: GravixVideoCap.clampParameters(captureOptions.params, screenCap),
                );
              }

              if (lkPlatformIs(PlatformType.iOS) && !BroadcastManager().isBroadcasting) {
                // Wait until broadcasting to publish track
                await BroadcastManager().requestActivation();
                return null;
              }
              if (lkPlatformIs(PlatformType.iOS) && BroadcastManager().isBroadcasting) {
                // The broadcast runs in the app's Broadcast Upload Extension, so the
                // frames arrive over its socket, not from in-app ReplayKit capture.
                captureOptions = captureOptions.copyWith(useiOSBroadcastExtension: true);
              }

              // Android: consent + mediaProjection foreground service BEFORE
              // getDisplayMedia (required on API 34+). Released on unpublish, or
              // right here if creating/publishing the track fails.
              final androidCapture = lkPlatformIs(PlatformType.android);
              if (androidCapture) {
                await AndroidScreenCapture.prepare();
              }
              try {
                /// When capturing chrome table audio, we can't capture audio/video
                /// track separately, it has to be returned once in getDisplayMedia,
                /// so we publish it twice here, but only return videoTrack to user.
                if (captureScreenAudio ?? false) {
                  captureOptions = captureOptions.copyWith(captureScreenAudio: true);
                  final tracks = await LocalVideoTrack.createScreenShareTracksWithAudio(captureOptions);
                  LocalTrackPublication<LocalVideoTrack>? publication;
                  for (final track in tracks) {
                    if (track is LocalVideoTrack) {
                      publication = await _publishVideoTrack(track);
                    } else if (track is LocalAudioTrack) {
                      await _publishAudioTrack(track);
                    }
                  }

                  /// just return the video track publication
                  return publication;
                }
                final track = await LocalVideoTrack.createScreenShareTrack(captureOptions);
                if (await _gravixCaptureUnwanted(track, leaves)) {
                  if (androidCapture) await AndroidScreenCapture.release();
                  return null;
                }
                return await _gravixPublishCapture(track);
              } catch (_) {
                if (androidCapture) await AndroidScreenCapture.release();
                rethrow;
              }
            }
          }
          return null;
        })
        .then((publication) async {
          if (!held) return publication;
          // after the queue: the reconnect's republish needs it
          if (!await gravixAfterHeldTrack(source)) return null;
          if (!_gravixWanted(source)) return null;
          return _gravixSetSourceEnabledNow(
            source,
            enabled,
            captureScreenAudio: captureScreenAudio,
            audioCaptureOptions: audioCaptureOptions,
            cameraCaptureOptions: cameraCaptureOptions,
            screenShareCaptureOptions: screenShareCaptureOptions,
          );
        });
  }

  /// An off for a track between two sessions: a share goes, a mic or camera goes out muted.
  Future<void> _gravixOffForPending(
    TrackSource source,
    LocalTrackPublication pending,
    AudioCaptureOptions? audioCaptureOptions,
    CameraCaptureOptions? cameraCaptureOptions,
  ) async {
    if (source == TrackSource.screenShareVideo) {
      await _gravixDropPending(pending, notify: true);
      final screenAudio = _gravixPendingFor(TrackSource.screenShareAudio);
      if (screenAudio != null) await _gravixDropPending(screenAudio, notify: true);
      return;
    }
    await _gravixMutePending(
      pending,
      stopOnMute: switch (source) {
        TrackSource.camera => cameraCaptureOptions?.stopCameraCaptureOnMute ?? true,
        TrackSource.microphone => audioCaptureOptions?.stopAudioCaptureOnMute ?? true,
        _ => true,
      },
    );
  }

  /// GRAVIX (0.8.4): the room service's leave: mic and camera off now, without the publish queue a
  /// slow publish may be holding. Never throws.
  @internal
  Future<void> gravixAllOffForLeave() async {
    gravixMicWanted = false;
    gravixCameraWanted = false;
    for (final source in [TrackSource.microphone, TrackSource.camera]) {
      try {
        await getTrackPublicationBySource(source)?.mute();
      } catch (e) {
        logger.warning('mute for the leave: ${e.runtimeType}');
      }
    }
  }

  bool _allParticipantsAllowed = true;
  List<ParticipantTrackPermission> _participantTrackPermissions = [];

  /// Control who can subscribe to LocalParticipant's published tracks.
  ///
  /// By default, all participants can subscribe. This allows fine-grained control over
  /// who is able to subscribe at a participant and track level.
  ///
  /// Note: if access is given at a track-level (i.e. both [allParticipantsAllowed] and
  /// [ParticipantTrackPermission.allTracksAllowed] are false), any newer published tracks
  /// will not grant permissions to any participants and will require a subsequent
  /// permissions update to allow subscription.
  ///
  /// [allParticipantsAllowed] Allows all participants to subscribe all tracks.
  /// Takes precedence over [trackPermissions] if set to true.
  /// By default this is set to true.
  ///
  /// [trackPermissions] Full list of individual permissions per
  /// participant/track. Any omitted participants will not receive any permissions.

  void setTrackSubscriptionPermissions({
    required bool allParticipantsAllowed,
    List<ParticipantTrackPermission> trackPermissions = const [],
  }) {
    _allParticipantsAllowed = allParticipantsAllowed;
    _participantTrackPermissions = trackPermissions;
    sendTrackSubscriptionPermissions();
  }

  void sendTrackSubscriptionPermissions() {
    if (room.engine.connectionState != ConnectionState.connected) {
      return;
    }
    room.engine.signalClient.sendUpdateSubscriptionPermissions(
      allParticipants: _allParticipantsAllowed,
      trackPermissions: _participantTrackPermissions.map((e) => e.toPBType()).toList(),
    );
  }

  @internal
  Iterable<lk_rtc.TrackPublishedResponse> publishedTracksInfo() =>
      trackPublications.values.map((e) => e.toPBTrackPublishedResponse());

  @internal
  @override
  ParticipantPermissions? setPermissions(ParticipantPermissions newValue) {
    final oldValue = super.setPermissions(newValue);
    if (oldValue != null) {
      // notify
      [
        events,
        room.events,
      ].emit(ParticipantPermissionsUpdatedEvent(participant: this, permissions: newValue, oldPermissions: oldValue));
    }
    return oldValue;
  }

  Future<void> publishAdditionalCodecForPublication(LocalTrackPublication publication, String backupCodec) async {
    if (publication.track is! LocalVideoTrack) {
      throw Exception('multi-codec simulcast is supported only for video');
    }
    final track = publication.track as LocalVideoTrack;

    final backupCodecOpts = publication.backupVideoCodec;
    if (backupCodecOpts == null) {
      throw Exception('backupCodec settings not specified');
    }

    var options = room.roomOptions.defaultVideoPublishOptions;
    options = options.copyWith(simulcast: backupCodecOpts.simulcast);

    if (backupCodec.toLowerCase() == publication.track?.codec?.toLowerCase()) {
      // not needed, same codec already published
      return;
    }

    if (backupCodec != backupCodecOpts.codec.toLowerCase()) {
      logger.warning(
        'requested a different codec than specified as backup serverRequested: ${backupCodec}, backup: ${backupCodecOpts.codec}',
      );
    }

    final encodings = Utils.computeTrackBackupEncodings(
      track,
      backupCodecOpts,
      maxShortEdge: _videoCapFor(track.source),
    );
    if (encodings == null) {
      logger.fine('backup codec has been disabled, ignoring request to add additional codec for track');
      return;
    }

    final simulcastTrack = track.addSimulcastTrack(backupCodec, encodings);
    final dimensions = track.currentOptions.params.dimensions;
    // Same plan-cap rule as the primary codec (see _publishVideoTrack).
    final backupCap = _videoCapFor(track.source);
    final publishedDimensions = backupCap == null ? dimensions : GravixVideoCap.clampDimensions(dimensions, backupCap);
    final backupIsSVC = isSVCCodec(backupCodec);
    final layers = Utils.computeVideoLayers(backupIsSVC ? publishedDimensions : dimensions, encodings, backupIsSVC);

    simulcastTrack.sender = await room.engine.createSimulcastTransceiverSender(
      track,
      simulcastTrack,
      encodings,
      publication,
      backupCodec,
    );

    // the backup codec publishes over its own sender, so it needs the same
    // degradation preference the primary sender resolved to.
    await track.applyDegradationPreference(simulcastTrack.sender);

    final cid = simulcastTrack.sender!.senderId;

    final req = lk_rtc.AddTrackRequest(
      cid: cid,
      name:
          options.name ??
          (track.source == TrackSource.screenShareVideo
              ? VideoPublishOptions.defaultScreenShareName
              : VideoPublishOptions.defaultCameraName),
      type: track.kind.toPBType(),
      source: track.source.toPBType(),
      muted: track.muted,
      layers: layers,
      sid: publication.sid,
      simulcastCodecs: <lk_rtc.SimulcastCodec>[lk_rtc.SimulcastCodec(codec: backupCodec.toLowerCase(), cid: cid)],
    );

    // video specific: announce the size actually sent (capped).
    if (publishedDimensions.width > 0 && publishedDimensions.height > 0) {
      req.width = publishedDimensions.width;
      req.height = publishedDimensions.height;
    }

    final trackInfo = await room.engine.addTrack(req);

    await room.engine.negotiate();

    logger.info('published backupCodec $backupCodec for track ${track.sid}, track info ${trackInfo}');
  }
}

extension DataStreamParticipantMethods on LocalParticipant {
  Future<TextStreamInfo> sendText(String text, {SendTextOptions? options}) async {
    final streamId = Uuid().v4();
    final textInBytes = text.codeUnits;
    final totalTextLength = textInBytes.length;

    final fileIds = options?.attachments.map((f) => Uuid().v4()).toList();
    var len = 0;
    if (fileIds != null && fileIds.isNotEmpty) {
      len = fileIds.length + 1;
    } else {
      len = 1;
    }
    final progresses = List<num>.filled(len, 0);

    handleProgress(num progress, int idx) {
      progresses[idx] = progress;
      final totalProgress = progresses.reduce((acc, val) => acc + val);
      options?.onProgress?.call(totalProgress.toDouble() / len);
    }

    final writer = await streamText(
      StreamTextOptions(
        streamId: streamId,
        totalSize: totalTextLength,
        destinationIdentities: options?.destinationIdentities ?? [],
        topic: options?.topic,
        attachedStreamIds: fileIds ?? [],
        attributes: options?.attributes ?? {},
      ),
    );

    await writer.write(text);
    // set text part of progress to 1
    handleProgress(1, 0);

    await writer.close();

    if (options?.attachments != null) {
      var idx = 0;
      await Future.wait<void>(
        options?.attachments.map((file) {
              final curIdx = idx++;
              return _sendFile(
                fileIds![curIdx],
                file,
                SendFileOptions(
                  topic: options.topic,
                  mimeType: mime(basename(file.path)),
                  onProgress: (progress) {
                    handleProgress(progress, curIdx + 1);
                  },
                ),
              );
            }).toList() ??
            [],
      );
    }
    return writer.info;
  }

  Future<TextStreamWriter> streamText(StreamTextOptions? options) async {
    final streamId = options?.streamId ?? Uuid().v4();
    final timestamp = DateTime.timestamp().millisecondsSinceEpoch;

    final info = TextStreamInfo(
      id: streamId,
      mimeType: 'text/plain',
      timestamp: timestamp,
      topic: options?.topic ?? '',
      size: options?.totalSize ?? 0,
      replyToStreamId: options?.replyToStreamId,
      attachedStreamIds: options?.attachedStreamIds ?? [],
      version: options?.version,
      generated: options?.generated ?? false,
      operationType: options?.type,
      sendingParticipantIdentity: identity,
    );

    final header = lk_models.DataStream_Header(
      streamId: streamId,
      mimeType: info.mimeType,
      topic: info.topic,
      timestamp: Int64(timestamp),
      totalLength: options?.totalSize != null ? Int64(options!.totalSize!) : null,
      attributes: options?.attributes.entries,
      textHeader: lk_models.DataStream_TextHeader(
        version: options?.version,
        attachedStreamIds: options?.attachedStreamIds,
        replyToStreamId: options?.replyToStreamId,
        generated: options?.generated ?? false,
        operationType: options?.type?.toPBType(),
      ),
    );

    final destinationIdentities = options?.destinationIdentities;
    final packet = lk_models.DataPacket(
      kind: lk_models.DataPacket_Kind.RELIABLE,
      destinationIdentities: destinationIdentities,
      streamHeader: header,
    );
    await room.engine.sendDataPacket(packet, reliability: Reliability.reliable);

    final writableStream = WritableStream<String>(
      destinationIdentities: destinationIdentities!,
      engine: room.engine,
      streamId: streamId,
    );

    onEngineClose() async {
      await writableStream.close();
    }

    final cancelFun = room.engine.events.once<EngineClosingEvent>((_) => onEngineClose);

    final writer = TextStreamWriter(writableStream: writableStream, info: info, onClose: cancelFun);

    return writer;
  }

  Future<Map<String, String>> sendFile(File file, {required SendFileOptions options}) async {
    final streamId = Uuid().v4();
    await _sendFile(streamId, file, options);
    return {'id': streamId};
  }

  Future<void> _sendFile(String streamId, File file, SendFileOptions options) async {
    final totalLength = await file.length();

    final streamBytesOptions = StreamBytesOptions(
      streamId: streamId,
      totalSize: totalLength,
      topic: options.topic,
      mimeType: options.mimeType ?? mime(basename(file.path)),
      name: basename(file.path),
      destinationIdentities: options.destinationIdentities,
      encryptionType: options.encryptionType,
    );

    final writer = await streamBytes(streamBytesOptions);

    final reader = ChunkedStreamReader(file.openRead());

    final totalChunks = (totalLength / kStreamChunkSize).ceil();
    for (var i = 0; i < totalChunks; i++) {
      final chunkData = await reader.readBytes(min((i + 1) * kStreamChunkSize, kStreamChunkSize));
      await writer.write(chunkData);
      options.onProgress?.call((i + 1) / totalChunks);
    }
    await writer.close();
  }

  Future<ByteStreamWriter> streamBytes(StreamBytesOptions? options) async {
    final streamId = options?.streamId ?? Uuid().v4();
    final timestamp = DateTime.timestamp().millisecondsSinceEpoch;

    final info = ByteStreamInfo(
      name: options?.name ?? 'unknown',
      id: streamId,
      mimeType: options?.mimeType ?? 'application/octet-stream',
      timestamp: timestamp,
      topic: options?.topic ?? '',
      size: options?.totalSize ?? 0,
      attributes: options?.attributes ?? {},
      sendingParticipantIdentity: identity,
    );

    final header = lk_models.DataStream_Header(
      totalLength: options?.totalSize != null ? Int64(options!.totalSize!) : null,
      mimeType: info.mimeType,
      streamId: streamId,
      topic: options?.topic,
      encryptionType: options?.encryptionType,
      timestamp: Int64(timestamp),
      byteHeader: lk_models.DataStream_ByteHeader(name: info.name),
      attributes: options?.attributes.entries,
    );

    final destinationIdentities = options?.destinationIdentities;
    final packet = lk_models.DataPacket(
      kind: lk_models.DataPacket_Kind.RELIABLE,
      destinationIdentities: destinationIdentities,
      streamHeader: header,
    );

    await room.engine.sendDataPacket(packet, reliability: Reliability.reliable);

    final writableStream = WritableStream<Uint8List>(
      destinationIdentities: destinationIdentities,
      streamId: streamId,
      engine: room.engine,
    );

    onEngineClose() async {
      await writableStream.close();
    }

    final cancelFun = room.engine.events.once<EngineClosingEvent>((_) => onEngineClose);

    final byteWriter = ByteStreamWriter(writableStream: writableStream, info: info, onClose: cancelFun);

    return byteWriter;
  }
}

/// The AddTrackRequest's `disableRed` for an audio publish. GRAVIX 2026-09-29: it
/// was `publishOptions.red ?? true`, i.e. RED DISABLED whenever it was asked for
/// (and by default), so no Flutter publisher ever sent redundant audio -- on the
/// Kuwaiti cellular uplink that lost ~15 % of packets. RED is on by default and
/// off when asked (`red: false`) or with E2EE (the SFU cannot rewrite encrypted
/// RED payloads).
bool gravixDisableRed({required bool e2ee, bool? red}) => e2ee ? true : !(red ?? true);

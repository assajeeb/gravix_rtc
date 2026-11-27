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
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:logging/logging.dart' show Level;
import 'package:meta/meta.dart';

import '../core/room.dart';
import '../events.dart';
import '../exceptions.dart';
import '../extensions.dart';
import '../internal/events.dart';
import '../logger.dart';
import '../proto/gravixcloud_models.pb.dart' as lk_models;
import '../publication/remote.dart';
import '../support/platform.dart';
import '../track/options.dart';
import '../track/remote/audio.dart';
import '../track/remote/remote.dart';
import '../track/remote/video.dart';
import '../types/other.dart';
import 'participant.dart';

/// Result of creating a RemoteParticipant with all its initial data populated.
///
/// This struct is returned by [RemoteParticipant.createFromInfo] and contains
/// the fully initialized participant along with the list of track publications
/// that were added during creation. The caller is responsible for emitting
/// events in the correct order.
@internal
class ParticipantCreationResult {
  /// The fully initialized remote participant with all basic info and tracks populated.
  final RemoteParticipant participant;

  /// List of new track publications that were added during participant creation.
  /// The caller should emit [TrackPublishedEvent] for each of these after
  /// emitting [ParticipantConnectedEvent].
  final List<RemoteTrackPublication> newPublications;

  const ParticipantCreationResult({required this.participant, required this.newPublications});
}

/// Represents other participant in the [Room].
class RemoteParticipant extends Participant<RemoteTrackPublication> {
  RemoteParticipant._({required Room room, required String sid, required String identity, required String name})
    : super(room: room, sid: sid, identity: identity, name: name);

  /// Creates a fully initialized RemoteParticipant without emitting events.
  ///
  /// Populates the participant with all data from [info] including metadata, permissions,
  /// and track publications. No events are emitted, allowing the caller to control event
  /// timing and order.
  ///
  /// Returns [ParticipantCreationResult] with the participant and new track publications.
  /// The caller should emit [ParticipantConnectedEvent] first, then [TrackPublishedEvent]
  /// for each track, ensuring the participant is fully populated when connected event fires.
  ///
  /// @internal - Should only be called by [Room].
  @internal
  static Future<ParticipantCreationResult> createFromInfo({
    required Room room,
    required lk_models.ParticipantInfo info,
  }) async {
    final participant = RemoteParticipant._(room: room, sid: info.sid, identity: info.identity, name: info.name);
    // Update basic participant info (state, metadata, etc.)
    await participant._updateBasicInfo(info);
    // Add tracks to participant without emitting events
    final newPubs = await participant._addTracks(info.tracks);
    // Return result for caller to emit events in correct order
    return ParticipantCreationResult(participant: participant, newPublications: newPubs);
  }

  Future<void> _updateBasicInfo(lk_models.ParticipantInfo info) async {
    // Only call superclass updateFromInfo to update basic participant state
    await super.updateFromInfo(info);
  }

  Future<List<RemoteTrackPublication>> _addTracks(List<lk_models.TrackInfo> tracks) async {
    final newPubs = <RemoteTrackPublication>[];
    for (final trackInfo in tracks) {
      final RemoteTrackPublication? pub = getTrackPublicationBySid(trackInfo.sid);
      if (pub == null) {
        final RemoteTrackPublication pub;
        if (trackInfo.type == lk_models.TrackType.VIDEO) {
          pub = RemoteTrackPublication<RemoteVideoTrack>(participant: this, info: trackInfo);
        } else if (trackInfo.type == lk_models.TrackType.AUDIO) {
          pub = RemoteTrackPublication<RemoteAudioTrack>(participant: this, info: trackInfo);
        } else {
          throw UnexpectedStateException('Unknown track type');
        }
        newPubs.add(pub);
        addTrackPublication(pub);
      } else {
        pub.updateFromInfo(trackInfo);
      }
    }
    return newPubs;
  }

  /// A convenience property to get all video tracks.
  @override
  List<RemoteTrackPublication<RemoteVideoTrack>> get videoTrackPublications =>
      trackPublications.values.whereType<RemoteTrackPublication<RemoteVideoTrack>>().toList();

  /// A convenience property to get all audio tracks.
  @override
  List<RemoteTrackPublication<RemoteAudioTrack>> get audioTrackPublications =>
      trackPublications.values.whereType<RemoteTrackPublication<RemoteAudioTrack>>().toList();

  List<RemoteTrackPublication> get subscribedTracks =>
      trackPublications.values.where((e) => e.subscribed).cast<RemoteTrackPublication>().toList();

  @override
  RemoteTrackPublication? getTrackPublicationByName(String name) {
    final track = super.getTrackPublicationByName(name);
    if (track != null) {
      return track;
    }
    return null;
  }

  @override
  RemoteTrackPublication? getTrackPublicationBySid(String sid) {
    final track = super.getTrackPublicationBySid(sid);
    if (track != null) {
      return track;
    }
    return null;
  }

  @override
  RemoteTrackPublication? getTrackPublicationBySource(TrackSource source) {
    final track = super.getTrackPublicationBySource(source);
    if (track != null) {
      return track;
    }
    return null;
  }

  @internal
  Future<void> addSubscribedMediaTrack(
    rtc.MediaStreamTrack mediaTrack,
    rtc.MediaStream stream,
    String trackSid, {
    rtc.RTCRtpReceiver? receiver,
    AudioOutputOptions audioOutputOptions = const AudioOutputOptions(),
  }) async {
    logger.fine('addSubscribedMediaTrack()');

    // If publication doesn't exist yet...
    RemoteTrackPublication? pub = getTrackPublicationBySid(trackSid) ?? gravixReplacementFor(trackSid, mediaTrack.kind);
    if (pub == null) {
      logger.fine('addSubscribedMediaTrack() pub is null, will wait...');
      logger.fine('addSubscribedMediaTrack() tracks: $trackPublications');
      // Wait for the metadata to arrive, or (GRAVIX 0.12.0) for this sid's
      // unpublish: a republish the server moved onto the same receiver
      final event = await events.waitFor<ParticipantEvent>(
        filter: (event) =>
            (event is TrackPublishedEvent && event.participant == this && event.publication.sid == trackSid) ||
            (event is TrackUnpublishedEvent && event.participant == this && event.publication.sid == trackSid),
        duration: room.connectOptions.timeouts.publish,
        onTimeout: () => throw TrackSubscriptionExceptionEvent(
          participant: this,
          sid: trackSid,
          reason: TrackSubscribeFailReason.notTrackMetadataFound,
        ),
      );
      if (event is TrackPublishedEvent) {
        pub = event.publication;
      } else {
        pub = gravixReplacementFor(trackSid, mediaTrack.kind);
        if (pub == null) {
          throw TrackSubscriptionExceptionEvent(
            participant: this,
            sid: trackSid,
            reason: TrackSubscribeFailReason.notTrackMetadataFound,
          );
        }
      }
      logger.fine('addSubscribedMediaTrack() did receive pub');
    }

    // GRAVIX (0.8.4): the app unsubscribed from this one
    if (pub.gravixRefusesTrack(mediaTrack)) return;

    // Check if track type is supported, throw if not.
    if (![lk_models.TrackType.AUDIO, lk_models.TrackType.VIDEO].contains(pub.kind.toPBType())) {
      throw TrackSubscriptionExceptionEvent(
        participant: this,
        sid: trackSid,
        reason: TrackSubscribeFailReason.unsupportedTrackType,
      );
    }

    // create Track
    final RemoteTrack track;
    if (pub.kind == TrackType.VIDEO) {
      // video track
      track = RemoteVideoTrack(pub.source, stream, mediaTrack, receiver: receiver);
    } else if (pub.kind == TrackType.AUDIO) {
      // audio track
      track = RemoteAudioTrack(pub.source, stream, mediaTrack, receiver: receiver);

      final listener = track.createListener();
      listener.on<AudioPlaybackStarted>((event) {
        logger.fine('AudioPlaybackStarted');
        room.engine.events.emit(event);
      });

      listener.on<AudioPlaybackFailed>((event) {
        logger.fine('AudioPlaybackFailed');
        room.engine.events.emit(event);
      });
    } else {
      throw UnexpectedStateException('Unknown track type');
    }

    /// Apply audio output selection for the web.
    if (pub.kind == TrackType.AUDIO && lkPlatformIs(PlatformType.web)) {
      if (audioOutputOptions.deviceId != null) {
        (track as RemoteAudioTrack).setSinkId(audioOutputOptions.deviceId!);
      }
    }

    // GRAVIX (0.7.1): stats from the subscriber's connection-wide getStats().
    track.gravixStatsPeerConnection = () => room.engine.subscriber?.pc;
    await pub.updateTrack(track);
    await pub.updateSubscriptionAllowed(true);
    addTrackPublication(pub);

    [events, room.events].emit(TrackSubscribedEvent(participant: this, track: track, publication: pub));

    await track.start();
  }

  @override
  @internal
  Future<bool> updateFromInfo(lk_models.ParticipantInfo info) async {
    // GRAVIX (2026-10-11, perf): guarded, see Participant.updateFromInfo.
    if (logger.isLoggable(Level.FINE)) logger.fine('RemoteParticipant.updateFromInfo(info: $info)');
    if (!await super.updateFromInfo(info)) {
      //return false;
    }

    await _updateTracks(info.tracks);

    return true;
  }

  Future<void> _updateTracks(List<lk_models.TrackInfo> tracks) async {
    // Add new tracks
    final newPubs = await _addTracks(tracks);

    // Emit events for new publications
    for (final pub in newPubs) {
      final event = TrackPublishedEvent(participant: this, publication: pub);
      if (room.connectionState == ConnectionState.connected) {
        [events, room.events].emit(event);
      }
      _gravixAdoptReleasedLater(pub);
    }

    // Remove any published track that is not in the info
    final validSids = tracks.map((e) => e.sid);
    final removeSids = trackPublications.keys.where((e) => !validSids.contains(e)).toSet();
    for (final sid in removeSids) {
      await removePublishedTrack(sid);
    }
  }

  /// GRAVIX (0.12.0): sids unpublished in the last [_gravixReplacedWindow].
  final Map<String, DateTime> _gravixUnpublishedAt = {};
  static const Duration _gravixReplacedWindow = Duration(seconds: 15);

  /// GRAVIX (0.12.0): the publication a media track for the already
  /// unpublished [trackSid] now carries. A quick republish (the singer's mic
  /// swap when music starts) can reach this phone as published A, unpublished
  /// A, published B, and then A's onTrack: the server moved B onto A's
  /// receiver (same m-line, no new onTrack), so B would stay silent here. The
  /// receiver carries B's media; adopt it when exactly one publication of the
  /// same kind is waiting for a track.
  @internal
  RemoteTrackPublication? gravixReplacementFor(String trackSid, String? kind) {
    final now = DateTime.now();
    _gravixUnpublishedAt.removeWhere((_, t) => now.difference(t) > _gravixReplacedWindow);
    if (!_gravixUnpublishedAt.containsKey(trackSid)) return null;
    final want = kind == 'video' ? TrackType.VIDEO : TrackType.AUDIO;
    final waiting = trackPublications.values
        .where((p) => p.kind == want && p.track == null && p.sid != trackSid)
        .toList();
    if (waiting.length != 1) return null;
    logger.info(
      '[GravixSub] track for replaced $trackSid adopted by ${waiting.single.sid} (republish on the same receiver)',
    );
    return waiting.single;
  }

  /// GRAVIX (0.12.0): media of recently unpublished, subscribed tracks. The
  /// native remote track survives its wrapper's stop (flutter_webrtc only
  /// disposes local tracks), so a republish the server moves onto the same
  /// receiver can take it back.
  final List<_GravixReleasedMedia> _gravixReleased = [];

  /// How long a new publication waits for its own onTrack before it takes a
  /// released receiver of its kind.
  @visibleForTesting
  static Duration gravixAdoptAfter = const Duration(milliseconds: 1500);

  void _gravixAdoptReleasedLater(RemoteTrackPublication pub) {
    if (!room.connectOptions.autoSubscribe) return;
    unawaited(() async {
      await Future<void>.delayed(gravixAdoptAfter);
      if (trackPublications[pub.sid] != pub || pub.track != null) return;
      final now = DateTime.now();
      _gravixReleased.removeWhere((r) => now.difference(r.at) > _gravixReplacedWindow);
      final want = pub.kind == TrackType.VIDEO ? 'video' : 'audio';
      final candidates = _gravixReleased.where((r) => r.kind == want).toList();
      if (candidates.length != 1) return;
      final r = candidates.single;
      _gravixReleased.remove(r);
      logger.info('[GravixSub] ${pub.sid} took the receiver of replaced ${r.sid} (republish on the same receiver)');
      try {
        await addSubscribedMediaTrack(
          r.track,
          r.stream,
          pub.sid,
          receiver: r.receiver,
          audioOutputOptions: room.roomOptions.defaultAudioOutputOptions,
        );
      } on TrackSubscriptionExceptionEvent catch (e) {
        room.events.emit(e);
      } catch (e) {
        logger.warning('[GravixSub] adopt ${pub.sid} failed: $e');
      }
    }());
  }

  Future<void> removePublishedTrack(String trackSid, {bool notify = true}) async {
    logger.finer('removePublishedTrack track sid: $trackSid, notify: $notify');
    _gravixUnpublishedAt[trackSid] = DateTime.now();
    final pub = trackPublications.remove(trackSid);
    if (pub == null) {
      logger.warning('Publication not found $trackSid');
      return;
    }
    final track = pub.track;
    // not on a teardown (notify: false: a rejoin, a disconnect): that session's receivers are gone
    if (track != null && notify && !kIsWeb) {
      _gravixReleased.add(
        _GravixReleasedMedia(
          sid: trackSid,
          kind: track.kind == TrackType.VIDEO ? 'video' : 'audio',
          track: track.mediaStreamTrack,
          stream: track.mediaStream,
          receiver: track.receiver,
          at: DateTime.now(),
        ),
      );
    }
    // if has track
    if (track != null) {
      await track.stop();
      [events, room.events].emit(TrackUnsubscribedEvent(participant: this, track: track, publication: pub));
    }

    if (notify) {
      [events, room.events].emit(TrackUnpublishedEvent(participant: this, publication: pub));
    }

    await pub.dispose();
  }

  Future<void> removeAllPublishedTracks({bool notify = true}) async {
    final sids = trackPublications.keys.toList();
    for (final sid in sids) {
      await removePublishedTrack(sid, notify: notify);
    }
  }

  @internal
  lk_models.ParticipantTracks participantTracks() =>
      lk_models.ParticipantTracks(participantSid: sid, trackSids: trackPublications.values.map((e) => e.sid));
}

/// GRAVIX (0.12.0): see [RemoteParticipant._gravixReleased].
class _GravixReleasedMedia {
  _GravixReleasedMedia({
    required this.sid,
    required this.kind,
    required this.track,
    required this.stream,
    required this.receiver,
    required this.at,
  });
  final String sid;
  final String kind;
  final rtc.MediaStreamTrack track;
  final rtc.MediaStream stream;
  final rtc.RTCRtpReceiver? receiver;
  final DateTime at;
}

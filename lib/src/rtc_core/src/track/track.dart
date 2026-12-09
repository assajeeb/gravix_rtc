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
import 'package:meta/meta.dart';
import 'package:uuid/uuid.dart';

import '../events.dart';
import '../extensions.dart';
import '../internal/events.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../stats/gravix_track_stats.dart';
import '../stats/stats.dart';
import '../support/disposable.dart';
import '../types/other.dart';
import '../support/gravix_native_gate.dart';
import '../../../gravix_log.dart';

/// Wrapper around a MediaStreamTrack with additional metadata.
/// Base for [AudioTrack] and [VideoTrack],
/// can not be instantiated directly.
abstract class Track extends DisposableChangeNotifier with EventsEmittable<TrackEvent> {
  static const uuid = Uuid();
  final TrackType kind;
  final TrackSource source;

  // read only
  rtc.MediaStream get mediaStream => _mediaStream;
  rtc.MediaStream _mediaStream;

  // read only
  rtc.MediaStreamTrack get mediaStreamTrack => _mediaStreamTrack;
  rtc.MediaStreamTrack _mediaStreamTrack;

  rtc.MediaStreamTrack? _originalTrack;

  String? sid;
  rtc.RTCRtpTransceiver? transceiver;
  String? _cid;

  // started / stopped
  bool _active = false;
  bool get isActive => _active;

  bool _muted = false;
  bool get muted => _muted;

  rtc.RTCRtpSender? get sender => transceiver?.sender;

  rtc.RTCRtpReceiver? receiver;

  /// GRAVIX (0.7.1): the peer connection this track's RTP stream is on (the
  /// publisher for a local track, the subscriber for a remote one), read when
  /// stats are taken so a replaced connection is followed. Set by the
  /// participant that publishes / receives the track.
  @internal
  rtc.RTCPeerConnection? Function()? gravixStatsPeerConnection;

  bool _gravixStatsLogged = false;

  /// GRAVIX (0.15.0 round 6, R13): how many reports the connection's getStats() answered in the
  /// last [gravixTrackStats] (null: no connection, or the read failed), so "this track has no
  /// RTP stream" can be told from "nothing could be read".
  @internal
  int? gravixLastStatsTotal;

  /// GRAVIX (0.7.1): this track's stats from the connection-wide getStats(),
  /// never from `sender/receiver.getStats()`: on Android those race the plugin's
  /// onAddTrack and abort the app (see gravix_track_stats.dart). Empty when the
  /// connection is unknown or the track has no RTP stream yet.
  @internal
  Future<List<rtc.StatsReport>> gravixTrackStats() async {
    gravixLastStatsTotal = null;
    final pc = gravixStatsPeerConnection?.call();
    final id = mediaStreamTrack.id ?? '';
    if (pc == null) {
      _logStatsOnce('pc=none');
      return const [];
    }
    final all = await pc.getStats();
    gravixLastStatsTotal = all.length;
    final scoped = gravixScopeStatsToTrack(all, id);
    _logStatsOnce('reports=${scoped.length}/${all.length}');
    return scoped;
  }

  void _logStatsOnce(String detail) {
    if (_gravixStatsLogged) return;
    _gravixStatsLogged = true;
    gravixDebugPrint('[GravixStats] track-scoped kind=${kind.name} source=${source.name} $detail');
  }

  Track(this.kind, this.source, this._mediaStream, this._mediaStreamTrack, {this.receiver}) {
    // Any event emitted will trigger ChangeNotifier
    events.listen((event) {
      logger.finer('[TrackEvent] $event, will notifyListeners()');
      notifyListeners();
    });

    onDispose(() async {
      logger.fine('${objectId} onDispose()');
      await stop();
      // dispose events
      await events.dispose();
    });
  }

  rtc.RTCRtpMediaType get mediaType {
    switch (kind) {
      case TrackType.AUDIO:
        return rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio;
      case TrackType.VIDEO:
        return rtc.RTCRtpMediaType.RTCRtpMediaTypeVideo;
      // this should never happen
      default:
        return rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio;
    }
  }

  String getCid() {
    var cid = _cid ?? mediaStreamTrack.id;

    if (cid == null) {
      cid = uuid.v4();
      _cid = cid;
    }
    return cid;
  }

  /// Start this [Track] if not started.
  /// Returns true if started, false if already started
  @mustCallSuper
  Future<bool> start() async {
    if (_active) {
      // already started
      return false;
    }

    logger.fine('$objectId.start()');

    await startCapture();

    _active = true;
    startMonitor();
    return true;
  }

  /// Stop this [Track] if not stopped.
  /// Returns true if stopped, false if already stopped
  @mustCallSuper
  Future<bool> stop() async {
    if (!_active) {
      // already stopped
      return false;
    }

    stopMonitor();

    await stopCapture();

    logger.fine('$objectId.stop()');

    if (!kIsWeb) {
      await mediaStreamTrack.stop();
    }

    if (_originalTrack != null) {
      await _originalTrack?.stop();
      _originalTrack = null;
    }

    _active = false;
    return true;
  }

  Future<void> enable() async {
    logger.fine('$objectId.enable() enabling ${mediaStreamTrack.objectId}...');
    // GRAVIX (0.7.1): a remote track's enable runs getTransceivers() natively.
    await GravixNativeGate.afterRemoteSet(what: 'trackEnable');
    try {
      if (_active) {
        mediaStreamTrack.enabled = true;
      }
    } catch (e) {
      logger.warning('[$objectId] set rtc.mediaStreamTrack.enabled did throw $e');
    }
  }

  Future<void> disable() async {
    logger.fine('$objectId.disable() disabling ${mediaStreamTrack.objectId}...');
    await GravixNativeGate.afterRemoteSet(what: 'trackDisable');
    try {
      if (_active) {
        mediaStreamTrack.enabled = false;
      }
    } catch (e) {
      logger.warning('[$objectId] set rtc.mediaStreamTrack.enabled did throw $e');
    }
  }

  Timer? _monitorTimer;

  @internal
  Future<bool> monitorStats();

  /// Called by [start] before this track is marked active.
  @internal
  Future<void> startCapture() async {}

  /// Called by [stop] while this track is still active, before the media track
  /// is stopped.
  @internal
  Future<void> stopCapture() async {}

  @internal
  void startMonitor() {
    // GRAVIX (0.4.15): upstream 2.13.1 (#1224) single-flight poll. A getStats
    // slower than the interval used to stack polls (phone CPU); a completion from
    // an old timer can neither stop nor block a restarted one.
    if (_monitorTimer != null) return;
    var inFlight = false;
    _monitorTimer = Timer.periodic(const Duration(milliseconds: monitorFrequency), (timer) async {
      if (inFlight || !identical(_monitorTimer, timer)) return;
      inFlight = true;
      try {
        if (!await monitorStats() && identical(_monitorTimer, timer)) stopMonitor();
      } finally {
        inFlight = false;
      }
    });
  }

  @internal
  void stopMonitor() {
    _monitorTimer?.cancel();
    _monitorTimer = null;
  }

  @internal
  void updateMuted(bool muted, {bool shouldNotify = true, bool shouldSendSignal = false}) {
    if (_muted == muted) return;
    _muted = muted;
    if (shouldNotify) {
      events.emit(InternalTrackMuteUpdatedEvent(track: this, muted: muted, shouldSendSignal: shouldSendSignal));
    }
  }

  @internal
  void updateMediaStreamAndTrack(rtc.MediaStream stream, rtc.MediaStreamTrack track) {
    _mediaStream = stream;
    _mediaStreamTrack = track;
    events.emit(TrackStreamUpdatedEvent(track: this, stream: stream));
  }

  @internal
  void setProcessedTrack(rtc.MediaStreamTrack track) {
    _originalTrack = _mediaStreamTrack;
    _mediaStreamTrack = track;
  }
}

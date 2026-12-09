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

import 'package:collection/collection.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../../events.dart';
import '../../logger.dart';
import '../../stats/stats.dart';
import '../../types/other.dart';
import '../local/local.dart';
import 'remote.dart';

class RemoteVideoTrack extends RemoteTrack with VideoTrack {
  RemoteVideoTrack(
    TrackSource source,
    rtc.MediaStream stream,
    rtc.MediaStreamTrack track, {
    rtc.RTCRtpReceiver? receiver,
  }) : super(TrackType.VIDEO, source, stream, track, receiver: receiver);

  VideoReceiverStats? prevStats;

  /// GRAVIX (0.15.0 round 6, R13): the track monitor's last stats poll: when, and whether it found
  /// this track's inbound-rtp entry. Null before the first poll, or when the poll could not read
  /// the subscriber pc (no pc, an empty answer, a failure): unknown.
  @internal
  ({DateTime at, bool found})? gravixInboundPoll;
  num? _currentBitrate;
  num? get currentBitrate => _currentBitrate;

  @internal
  String? getDecoderImplementation() {
    return prevStats?.decoderImplementation;
  }

  @override
  Future<bool> monitorStats() async {
    if (receiver == null || events.isDisposed || !isActive) {
      _currentBitrate = 0;
      return false;
    }
    try {
      gravixInboundPoll = null;
      final stats = await getReceiverStats();
      // GRAVIX (0.15.0 round 6, R13): the poll's outcome, for the receive watcher. Only a pc that
      // answered with reports makes "no entry" a fact (phones2 W-1: reports=0/12 on a receiver
      // that never had a packet); no pc / an empty answer stays unknown.
      final total = gravixLastStatsTotal;
      if (total != null && total > 0) gravixInboundPoll = (at: DateTime.now(), found: stats != null);

      if (stats != null && prevStats != null && receiver != null) {
        final bitrate = computeBitrateForReceiverStats(stats, prevStats);
        _currentBitrate = bitrate;
        events.emit(VideoReceiverStatsEvent(stats: stats, currentBitrate: bitrate));
      }

      prevStats = stats;
    } catch (e) {
      logger.warning('Failed to monitor stats: $e');
      return false;
    }

    return true;
  }

  Future<VideoReceiverStats?> getReceiverStats() async {
    if (receiver == null) {
      return null;
    }

    late List<rtc.StatsReport> stats;
    try {
      stats = await gravixTrackStats();
    } catch (e) {
      rethrow;
    }

    VideoReceiverStats? receiverStats;
    for (var v in stats) {
      if (v.type == 'inbound-rtp') {
        receiverStats ??= VideoReceiverStats(v.id, v.timestamp);
        receiverStats.jitter = getNumValFromReport(v.values, 'jitter');
        receiverStats.jitterBufferDelay = getNumValFromReport(v.values, 'jitterBufferDelay');
        receiverStats.bytesReceived = getNumValFromReport(v.values, 'bytesReceived');
        receiverStats.packetsLost = getNumValFromReport(v.values, 'packetsLost');
        receiverStats.framesDecoded = getNumValFromReport(v.values, 'framesDecoded');
        receiverStats.framesDropped = getNumValFromReport(v.values, 'framesDropped');
        receiverStats.framesReceived = getNumValFromReport(v.values, 'framesReceived');
        receiverStats.packetsReceived = getNumValFromReport(v.values, 'packetsReceived');
        receiverStats.framesPerSecond = getNumValFromReport(v.values, 'framesPerSecond');
        receiverStats.frameWidth = getNumValFromReport(v.values, 'frameWidth');
        receiverStats.frameHeight = getNumValFromReport(v.values, 'frameHeight');
        receiverStats.pliCount = getNumValFromReport(v.values, 'pliCount');
        receiverStats.firCount = getNumValFromReport(v.values, 'firCount');
        receiverStats.nackCount = getNumValFromReport(v.values, 'nackCount');
        receiverStats.freezeCount = getNumValFromReport(v.values, 'freezeCount');
        receiverStats.decoderImplementation = getStringValFromReport(v.values, 'decoderImplementation');

        final c = stats.firstWhereOrNull((element) => element.type == 'codec');
        if (c != null) {
          receiverStats.mimeType = getStringValFromReport(c.values, 'mimeType');
          receiverStats.payloadType = getNumValFromReport(c.values, 'payloadType');
          receiverStats.channels = getNumValFromReport(c.values, 'channels');
          receiverStats.clockRate = getNumValFromReport(c.values, 'clockRate');
        }
        break;
      }
    }

    return receiverStats;
  }
}

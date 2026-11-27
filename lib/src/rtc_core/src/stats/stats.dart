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

import 'package:flutter/foundation.dart' show kIsWeb;

import 'audio_source_stats.dart';

const monitorFrequency = 2000;

class CodecStats {
  String? mimeType;
  num? payloadType;
  num? channels;
  num? clockRate;
}

// key stats for senders and receivers
class SenderStats extends CodecStats {
  SenderStats(this.streamId, this.timestamp);

  /// number of packets sent
  num? packetsSent;

  /// number of bytes sent
  num? bytesSent;

  /// jitter as perceived by remote
  num? jitter;

  /// packets reported lost by remote
  num? packetsLost;

  /// RTT reported by remote
  num? roundTripTime;

  /// GRAVIX (2026-10-11, uplinkFeedbackStallFor): the values of the last
  /// receiver report the remote (the SFU) sent about this stream
  /// (`remote-inbound-rtp`); it changes with every new report. Null: no report
  /// has arrived yet.
  String? remoteReportMarker;

  /// ID of the outbound stream
  String streamId;

  String? encoderImplementation;

  num timestamp;
}

class AudioSenderStats extends SenderStats {
  AudioSenderStats(String streamId, num timestamp) : super(streamId, timestamp);
  AudioSourceStats? audioSourceStats;
}

class VideoSenderStats extends SenderStats {
  VideoSenderStats(String streamId, num timestamp) : super(streamId, timestamp);

  num? firCount;

  num? pliCount;

  num? nackCount;

  String? rid;

  num? frameWidth;

  num? frameHeight;

  num? framesSent;

  num? framesPerSecond;

  // bandwidth, cpu, other, none
  String? qualityLimitationReason;

  num? qualityLimitationResolutionChanges;

  num? retransmittedPacketsSent;
}

class ReceiverStats extends CodecStats {
  ReceiverStats(this.streamId, this.timestamp);
  num? jitterBufferDelay;

  /// packets reported lost by remote
  num? packetsLost;

  /// number of packets sent
  num? packetsReceived;

  num? bytesReceived;

  String streamId;

  num? jitter;

  num timestamp;
}

class AudioReceiverStats extends ReceiverStats {
  AudioReceiverStats(String streamId, num timestamp) : super(streamId, timestamp);

  num? concealedSamples;

  num? concealmentEvents;

  num? silentConcealedSamples;

  num? silentConcealmentEvents;

  num? totalAudioEnergy;

  num? totalSamplesDuration;

  /// Samples received (parity with the JS SDK, 2026-09-27): with
  /// [concealedSamples] it gives the share of audio that had to be invented.
  num? totalSamplesReceived;

  /// Samples the jitter buffer has emitted (0.12.0): with
  /// [ReceiverStats.jitterBufferDelay] (seconds, summed over emitted samples)
  /// it gives the playout delay; take deltas between two readings for the
  /// current value (both are lifetime totals).
  num? jitterBufferEmittedCount;

  AudioSourceStats? audioSourceStats;
}

class VideoReceiverStats extends ReceiverStats {
  VideoReceiverStats(String streamId, num timestamp) : super(streamId, timestamp);

  num? framesDecoded;

  num? framesDropped;

  num? framesReceived;

  num? framesPerSecond;

  num? frameWidth;

  num? frameHeight;

  num? firCount;

  num? pliCount;

  num? nackCount;

  /// Video freezes the receiver counted (parity with the JS SDK).
  num? freezeCount;

  String? decoderImplementation;
}

num computeBitrateForSenderStats(SenderStats currentStats, SenderStats? prevStats) {
  if (prevStats == null) {
    return 0;
  }
  num? bytesNow;
  num? bytesPrev;
  bytesNow = currentStats.bytesSent;
  bytesPrev = prevStats.bytesSent;
  if (bytesNow == null || bytesPrev == null) {
    return 0;
  }
  if (kIsWeb) {
    return ((bytesNow - bytesPrev) * 8) / (currentStats.timestamp - prevStats.timestamp);
  }

  return ((bytesNow - bytesPrev) * 8 * 1000) / (currentStats.timestamp - prevStats.timestamp);
}

num computeBitrateForReceiverStats(ReceiverStats currentStats, ReceiverStats? prevStats) {
  if (prevStats == null) {
    return 0;
  }
  num? bytesNow;
  num? bytesPrev;

  bytesNow = currentStats.bytesReceived;
  bytesPrev = prevStats.bytesReceived;

  if (bytesNow == null || bytesPrev == null) {
    return 0;
  }
  if (kIsWeb) {
    return ((bytesNow - bytesPrev) * 8) / (currentStats.timestamp - prevStats.timestamp);
  }

  return ((bytesNow - bytesPrev) * 8 * 1000) / (currentStats.timestamp - prevStats.timestamp);
}

num? getNumValFromReport(Map<dynamic, dynamic> values, String key) {
  if (values.containsKey(key)) {
    return (values[key] is String) ? num.tryParse(values[key]) : values[key] as num;
  }
  return null;
}

/// GRAVIX (2026-10-11, uplinkFeedbackStallFor): a value that changes with every
/// receiver report the remote sent about one of our streams: the
/// `remote-inbound-rtp` report's timestamp (libwebrtc stamps it with the time
/// the report arrived) and the values the report updates. Null without a
/// report.
String? remoteReportMarkerFrom(num? timestamp, Map<dynamic, dynamic>? values) {
  if (values == null) return null;
  return [
    timestamp,
    values['roundTripTimeMeasurements'],
    values['totalRoundTripTime'],
    values['packetsLost'],
    values['fractionLost'],
    values['jitter'],
  ].join('|');
}

String? getStringValFromReport(Map<dynamic, dynamic> values, String key) {
  if (values.containsKey(key)) {
    return values[key] as String;
  }
  return null;
}

bool getBoolValFromReport(Map<dynamic, dynamic> values, String key) {
  if (values.containsKey(key) && values[key] is bool) {
    return values[key] as bool;
  }
  return false;
}

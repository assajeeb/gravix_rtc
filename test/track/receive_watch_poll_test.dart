// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.

// 0.15.0 round 6 (SPEC section 8 R13, phones2 W-1), the Room side of the watcher's input: the
// phone's new receiver had no inbound-rtp entry (`[GravixStats] track-scoped kind=VIDEO
// reports=0/12`). The track monitor then emitted no VideoReceiverStatsEvent at all, so the
// watcher's sample for the new track stayed null for ever and it judged nothing.
//
// Now the remote video track records each poll ([RemoteVideoTrack.gravixInboundPoll]): found or
// not, but only when the subscriber pc answered with reports (no pc / an empty answer is
// unknown, not "no entry"), and [gravixWatchSample] turns a poll that found nothing (newer than
// the last reading of the track) into [GravixVideoSample.noInbound].
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/remote/video.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';

import '../support/fake_rtc.dart';

rtc.StatsReport report(String id, String type, Map<String, dynamic> values) =>
    rtc.StatsReport(id, type, 1.0, values);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakePeerConnection pc;
  late RemoteVideoTrack track;
  late bool pcGone;

  setUp(() {
    pc = FakePeerConnection(1);
    pcGone = false;
    final media = FakeMediaTrack('TR_new', kind: 'video');
    track = RemoteVideoTrack(TrackSource.camera, FakeMediaStream([media], id: 'PA_x|TR_v'), media, receiver: FakeReceiver());
    track.gravixStatsPeerConnection = () => pcGone ? null : pc;
  });

  Future<void> poll() async {
    await track.start();
    track.stopMonitor(); // the test drives the polls itself
    await track.monitorStats();
  }

  group('RemoteVideoTrack.gravixInboundPoll', () {
    test('the pc has reports, none for this track (the phone\'s 0/12): found = false', () async {
      pc.stats = [
        report('IT1', 'inbound-rtp', {'kind': 'audio', 'trackIdentifier': 'TR_audio', 'bytesReceived': 10}),
        report('T1', 'transport', {}),
        report('CP1', 'candidate-pair', {}),
      ];
      await poll();
      expect(track.gravixInboundPoll, isNotNull);
      expect(track.gravixInboundPoll!.found, isFalse);
    });

    test('an inbound-rtp entry for this track: found = true', () async {
      pc.stats = [
        report('IT2', 'inbound-rtp', {'kind': 'video', 'trackIdentifier': 'TR_new', 'bytesReceived': 0, 'framesDecoded': 0}),
        report('T1', 'transport', {}),
      ];
      await poll();
      expect(track.gravixInboundPoll!.found, isTrue);
    });

    test('an empty answer is unknown, not "no entry"', () async {
      pc.stats = const [];
      await poll();
      expect(track.gravixInboundPoll, isNull);
    });

    test('no subscriber pc is unknown, not "no entry"', () async {
      pcGone = true;
      await poll();
      expect(track.gravixInboundPoll, isNull);
    });
  });

  group('gravixWatchSample', () {
    final t = DateTime(2026, 12, 9, 23, 23, 12);
    final reading = GravixVideoSample(bytes: 5, frames: 1, at: t);

    test('no poll and no reading: null (unknown)', () {
      expect(gravixWatchSample(kept: null, poll: null), isNull);
    });

    test('a poll found nothing, no reading of this track yet: no entry', () {
      final s = gravixWatchSample(kept: null, poll: (at: t, found: false));
      expect(s, isNotNull);
      expect(s!.noInbound, isTrue);
      expect(s.at, t);
      expect(s.bytes, isNull);
    });

    test('a poll found nothing AFTER the last reading: no entry', () {
      final s = gravixWatchSample(kept: reading, poll: (at: t.add(const Duration(seconds: 2)), found: false));
      expect(s!.noInbound, isTrue);
    });

    test('the last reading is newer than a poll that found nothing: the reading', () {
      final s = gravixWatchSample(kept: reading, poll: (at: t.subtract(const Duration(seconds: 2)), found: false));
      expect(identical(s, reading), isTrue);
    });

    test('a poll that found an entry: the reading (null until the monitor has two readings)', () {
      expect(identical(gravixWatchSample(kept: reading, poll: (at: t, found: true)), reading), isTrue);
      expect(gravixWatchSample(kept: null, poll: (at: t, found: true)), isNull);
    });
  });
}

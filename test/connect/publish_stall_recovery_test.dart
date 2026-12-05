// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// GravixRecoveryOptions.publishStallRecovery (port of the RN SDK's publish stall
// recovery, 2026-12-05): the "180p stall" on a Redmi, a publisher flow capped at
// ~190 kbps that only a new peer connection cures. The watch is driven here with
// a fake clock and fake samples; two Room-level cases run it over the fake engine.
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_publish_stall_watch.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/platform.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/video.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/video_parameters.dart';

import '../support/fake_camera.dart';
import '../support/fake_rtc.dart';

const stuck = GravixPublishStallSample(
  availBps: 190000,
  rtt: Duration(milliseconds: 60),
  maxLoss: 0,
  wantedBps: 1700000,
);
const good = GravixPublishStallSample(
  availBps: 2000000,
  rtt: Duration(milliseconds: 60),
  maxLoss: 0,
  wantedBps: 1700000,
);

/// A watch on a fake clock: every sleep moves the clock, nothing really waits.
class Rig {
  Rig({this.config = const GravixPublishStallConfig(), GravixPublishStallBudget? budget})
    : budget = budget ?? GravixPublishStallBudget(now: () => _clock);

  static DateTime _clock = DateTime(2026, 12, 5);
  static void resetClock() => _clock = DateTime(2026, 12, 5);

  final GravixPublishStallConfig config;
  final GravixPublishStallBudget budget;
  GravixPublishStallSample Function(Duration sinceStart) sample = (_) => stuck;
  Duration? signalRtt = const Duration(milliseconds: 40);
  String? blockedWhy;
  bool accept = true;
  bool enabled = true;
  final reconnects = <String>[];
  final logs = <String>[];
  int reads = 0;

  GravixPublishStallWatch watch() {
    final start = _clock;
    return GravixPublishStallWatch(
      config: config,
      budget: budget,
      read: (_) async {
        reads++;
        return sample(_clock.difference(start));
      },
      blocked: () => blockedWhy,
      signalRtt: () => signalRtt,
      reconnect: (why) {
        if (!accept) return false;
        reconnects.add(why);
        return true;
      },
      enabled: () => enabled,
      log: logs.add,
      sleep: (d) async => _clock = _clock.add(d),
      now: () => _clock,
    );
  }

  Future<GravixPublishStallEnd> run() => watch().run();
}

void main() {
  setUp(Rig.resetClock);

  group('watch', () {
    test('a stuck-low estimate on a clean path triggers one full reconnect', () async {
      final r = Rig();
      expect(await r.run(), GravixPublishStallEnd.reconnected);
      expect(r.reconnects, hasLength(1));
      expect(r.reconnects.single, contains('publish stall 1/2'));
      expect(r.reconnects.single, contains('190 kbps'));
      expect(r.budget.recoveries, 1);
      expect(r.reads, 5, reason: '5 stalled samples after the grace');
      expect(r.logs.where((l) => l.startsWith('stalled:')), hasLength(5));
    });

    test('a leave during the 5th stats read: no reconnect (Fable review 2026-12-05)', () async {
      final r = Rig();
      late GravixPublishStallWatch w;
      r.sample = (t) {
        if (r.reads == 5) r.blockedWhy = 'left or replaced'; // the leave begins while getStats runs
        return stuck;
      };
      w = r.watch();
      final end = await w.run();
      expect(r.reconnects, isEmpty);
      expect(r.budget.recoveries, 0);
      expect(end, isNot(GravixPublishStallEnd.reconnected));
      expect(r.logs.any((l) => l.startsWith('reset: left or replaced')), isTrue);
    });

    test('stop() during the stats read ends the watch without a reconnect', () async {
      final r = Rig();
      late GravixPublishStallWatch w;
      r.sample = (t) {
        if (r.reads == 5) w.stop();
        return stuck;
      };
      w = r.watch();
      expect(await w.run(), GravixPublishStallEnd.stopped);
      expect(r.reconnects, isEmpty);
    });

    test('switched off during the stats read: no reconnect', () async {
      final r = Rig();
      r.sample = (t) {
        if (r.reads == 5) r.enabled = false;
        return stuck;
      };
      expect(await r.run(), GravixPublishStallEnd.stopped);
      expect(r.reconnects, isEmpty);
    });

    test('a recovered estimate does not reconnect', () async {
      final r = Rig()..sample = (t) => t < const Duration(seconds: 6) ? stuck : good;
      expect(await r.run(), GravixPublishStallEnd.windowOver);
      expect(r.reconnects, isEmpty);
      expect(r.budget.recoveries, 0);
      expect(r.logs.any((l) => l.startsWith('clear: estimate ok')), isTrue);
    });

    test('at most 2 full reconnects per call; a third publish is not watched', () async {
      final r = Rig();
      // the republish after each full reconnect starts a new watch on the same budget
      expect(await r.run(), GravixPublishStallEnd.reconnected);
      expect(await r.run(), GravixPublishStallEnd.reconnected);
      final readsBefore = r.reads;
      expect(await r.run(), GravixPublishStallEnd.capped);
      expect(r.reconnects, hasLength(2));
      expect(r.reconnects.last, contains('publish stall 2/2'));
      expect(r.reads, readsBefore, reason: 'a capped call reads no stats');
    });

    test('a bad network does not trigger: high media rtt, loss, or a slow signalling path', () async {
      final slowMedia = Rig()
        ..sample = (_) => const GravixPublishStallSample(
          availBps: 190000,
          rtt: Duration(milliseconds: 800),
          maxLoss: 0,
          wantedBps: 1700000,
        );
      expect(await slowMedia.run(), GravixPublishStallEnd.windowOver);
      expect(slowMedia.reconnects, isEmpty);

      Rig.resetClock();
      final lossy = Rig()
        ..sample = (_) => const GravixPublishStallSample(
          availBps: 190000,
          rtt: Duration(milliseconds: 60),
          maxLoss: 0.1,
          wantedBps: 1700000,
        );
      expect(await lossy.run(), GravixPublishStallEnd.windowOver);
      expect(lossy.reconnects, isEmpty);

      Rig.resetClock();
      final slowSignal = Rig()..signalRtt = const Duration(milliseconds: 600);
      expect(await slowSignal.run(), GravixPublishStallEnd.windowOver);
      expect(slowSignal.reconnects, isEmpty);
      expect(slowSignal.logs, isNot(contains(startsWith('stalled:'))));
    });

    test('unknown estimate or rtt, or low wanted bitrate, never counts as stuck', () async {
      expect(
        gravixPublishStallVeto(
          const GravixPublishStallSample(rtt: Duration(milliseconds: 50), wantedBps: 1700000),
          null,
          const GravixPublishStallConfig(),
        ),
        isNotNull,
      );
      expect(
        gravixPublishStallVeto(
          const GravixPublishStallSample(availBps: 100000, wantedBps: 1700000),
          null,
          const GravixPublishStallConfig(),
        ),
        isNotNull,
      );
      expect(
        gravixPublishStallVeto(
          const GravixPublishStallSample(availBps: 100000, rtt: Duration(milliseconds: 50), wantedBps: 300000),
          null,
          const GravixPublishStallConfig(),
        ),
        contains('want'),
      );
      // an unknown signalling round trip does not veto
      expect(gravixPublishStallVeto(stuck, null, const GravixPublishStallConfig()), isNull);
    });

    test('switched off: no stats read, no reconnect (the old behaviour)', () async {
      final r = Rig()..enabled = false;
      expect(await r.run(), GravixPublishStallEnd.stopped);
      expect(r.reads, 0);
      expect(r.reconnects, isEmpty);
    });

    test('a muted camera (or a reconnect / move running) does not count', () async {
      final r = Rig()..blockedWhy = 'camera muted';
      expect(await r.run(), GravixPublishStallEnd.windowOver);
      expect(r.reads, 0);
      expect(r.reconnects, isEmpty);
    });

    test('a reconnect that is not accepted is not counted and the watch goes on', () async {
      final r = Rig()..accept = false;
      expect(await r.run(), GravixPublishStallEnd.windowOver);
      expect(r.budget.recoveries, 0);
      expect(r.logs.any((l) => l.contains('not accepted')), isTrue);
    });

    test('no reconnect once 60 s passed since the call\'s first camera publish', () async {
      final r = Rig();
      // the call's first camera publish was 55 s ago: 3 s grace + 2 stalled samples, then the window ends
      r.budget.firstPublishAt = Rig._clock.subtract(const Duration(seconds: 55));
      expect(await r.run(), GravixPublishStallEnd.callWindowOver);
      expect(r.reconnects, isEmpty);
    });

    test('stop() ends the watch without a reconnect', () async {
      final r = Rig();
      final w = r.watch()..stop();
      expect(await w.run(), GravixPublishStallEnd.stopped);
      expect(r.reconnects, isEmpty);
    });

    group('early trigger (off by default)', () {
      // a stuck join's first seconds: media rtt in seconds, signalling rtt tens of ms
      GravixPublishStallSample queued(Duration _) => const GravixPublishStallSample(
        availBps: 300000,
        rtt: Duration(milliseconds: 1500),
        maxLoss: 0,
        wantedBps: 1700000,
      );

      test('off: a high media rtt is a slow path, no reconnect', () async {
        final r = Rig()..sample = queued;
        expect(await r.run(), GravixPublishStallEnd.windowOver);
        expect(r.reconnects, isEmpty);
      });

      test('on: media rtt far above the signalling rtt within 5 s reconnects at 2 s', () async {
        final r = Rig(config: const GravixPublishStallConfig().withEarlyTrigger(true))..sample = queued;
        expect(await r.run(), GravixPublishStallEnd.reconnected);
        expect(r.reconnects.single, contains('early'));
        expect(r.reads, 2);
      });

      test('on: not without a known, fast signalling rtt', () async {
        final unknown = Rig(config: const GravixPublishStallConfig().withEarlyTrigger(true))
          ..sample = queued
          ..signalRtt = null;
        expect(await unknown.run(), GravixPublishStallEnd.windowOver);
        expect(unknown.reconnects, isEmpty);

        Rig.resetClock();
        final slow = Rig(config: const GravixPublishStallConfig().withEarlyTrigger(true))
          ..sample = queued
          ..signalRtt = const Duration(milliseconds: 400);
        expect(await slow.run(), GravixPublishStallEnd.windowOver);
        expect(slow.reconnects, isEmpty);
      });
    });
  });

  group('sample from stats', () {
    rtc.StatsReport rep(String id, String type, Map<String, dynamic> v) => rtc.StatsReport(id, type, 0, v);

    test('reads the selected pair, sums the active encodings', () {
      final s = gravixPublishStallSampleOf(
        [
          rep('T1', 'transport', {'selectedCandidatePairId': 'CP2'}),
          rep('CP1', 'candidate-pair', {'availableOutgoingBitrate': 2000000, 'currentRoundTripTime': 0.5}),
          rep('CP2', 'candidate-pair', {'availableOutgoingBitrate': 190000, 'currentRoundTripTime': 0.06}),
        ],
        {},
        [
          rtc.RTCRtpEncoding(rid: 'q', maxBitrate: 150000),
          rtc.RTCRtpEncoding(rid: 'h', maxBitrate: 500000),
          rtc.RTCRtpEncoding(rid: 'f', maxBitrate: 1200000, active: false),
        ],
      );
      expect(s.availBps, 190000);
      expect(s.rtt, const Duration(milliseconds: 60));
      expect(s.wantedBps, 650000);
      expect(s.maxLoss, isNull);
    });

    test('loss counts only for layers that sent since the last sample', () {
      final prev = <String, num>{};
      List<rtc.StatsReport> at(int qBytes, int fBytes) => [
        rep('CP', 'candidate-pair', {
          'nominated': true,
          'state': 'succeeded',
          'availableOutgoingBitrate': 190000,
          'currentRoundTripTime': 0.06,
        }),
        rep('OQ', 'outbound-rtp', {'kind': 'video', 'bytesSent': qBytes}),
        rep('OF', 'outbound-rtp', {'kind': 'video', 'bytesSent': fBytes}),
        rep('RQ', 'remote-inbound-rtp', {'kind': 'video', 'localId': 'OQ', 'fractionLost': 0.01}),
        rep('RF', 'remote-inbound-rtp', {'kind': 'video', 'localId': 'OF', 'fractionLost': 0.4}),
      ];
      gravixPublishStallSampleOf(at(1000, 5000), prev, null);
      // f paused (no new bytes): its old start-up loss is ignored
      final s = gravixPublishStallSampleOf(at(2000, 5000), prev, null);
      expect(s.maxLoss, 0.01);
    });
  });

  group('options', () {
    test('on by default, off in legacy, copyWith', () {
      expect(const GravixRecoveryOptions().publishStallRecovery, isTrue);
      expect(const GravixRecoveryOptions().publishStallEarlyTrigger, isFalse);
      expect(GravixRecoveryOptions.legacy.publishStallRecovery, isFalse);
      final off = const GravixRecoveryOptions().copyWith(publishStallRecovery: false, publishStallEarlyTrigger: true);
      expect(off.publishStallRecovery, isFalse);
      expect(off.publishStallEarlyTrigger, isTrue);
      expect(off.copyWith().publishStallRecovery, isFalse);
    });
  });

  group('in a Room (fake engine, Android)', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    late FakeSignalServer server;
    late FakeCamPcFactory pcs;
    Room? room;

    setUp(() {
      installRecoveryChannelMocks();
      installCameraChannelMocks();
      debugLkPlatformOverride = PlatformType.android;
      // fast thresholds; the fake sender has no encodings, so no wanted-bitrate floor
      Room.gravixDebugPublishStallConfig = const GravixPublishStallConfig(
        minWantedBps: 0,
        samplesToAct: 3,
        interval: Duration(milliseconds: 20),
        grace: Duration(milliseconds: 40),
        watch: Duration(seconds: 2),
      );
    });
    tearDown(() async {
      await room?.dispose();
      room = null;
      debugLkPlatformOverride = null;
      Room.gravixDebugPublishStallConfig = null;
    });

    bool isResume(Uri u) => u.queryParameters['reconnect'] == '1';
    final stuckStats = [
      rtc.StatsReport('CP', 'candidate-pair', 0, {
        'nominated': true,
        'state': 'succeeded',
        'availableOutgoingBitrate': 190000,
        'currentRoundTripTime': 0.05,
      }),
    ];

    Future<Room> hostWithCamera({GravixRecoveryOptions recovery = const GravixRecoveryOptions()}) async {
      server = FakeSignalServer()..answerOffers = true;
      pcs = FakeCamPcFactory();
      final r = room = await connectedFakeRoom(
        server,
        pcs,
        roomOptions: RoomOptions(reconnectPolicy: FastPolicy(), recovery: recovery),
      );
      // every connection is stuck, the fresh ones after a full reconnect too
      for (final pc in pcs.all) {
        pc.stats = stuckStats;
      }
      final autoConnect = pcs.onCreate;
      pcs.onCreate = (pc) {
        pc.stats = stuckStats;
        autoConnect?.call(pc);
      };
      final cam = FakeMediaTrack('cam-1', kind: 'video');
      await r.localParticipant!.publishVideoTrack(
        LocalVideoTrack(
          TrackSource.camera,
          FakeMediaStream([cam], id: 'cam-stream-1'),
          cam,
          const CameraCaptureOptions(params: VideoParametersPresets.h540_169),
        ),
      );
      return r;
    }

    test('a stuck publisher flow gets a full reconnect (a new join, not a resume)', () async {
      await hostWithCamera();
      final dials = server.dials.length;
      expect(
        await eventually(() => server.dials.skip(dials).any((u) => !isResume(u)), timeout: const Duration(seconds: 3)),
        isTrue,
      );
    });

    test('a flow that stays stuck gets 2 full reconnects in the call, no more', () async {
      await hostWithCamera();
      final dials = server.dials.length;
      bool fullJoins(int n) => server.dials.skip(dials).where((u) => !isResume(u)).length >= n;
      expect(await eventually(() => fullJoins(2), timeout: const Duration(seconds: 4)), isTrue);
      await settle(800); // a third would come ~100 ms after the republish
      expect(server.dials.skip(dials).where((u) => !isResume(u)), hasLength(2));
    });

    test('publishStallRecovery false: no reconnect', () async {
      await hostWithCamera(recovery: const GravixRecoveryOptions(publishStallRecovery: false));
      final dials = server.dials.length;
      await settle(400);
      expect(server.dials.length, dials);
    });
  });
}

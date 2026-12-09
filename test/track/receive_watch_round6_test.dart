// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.

// 0.15.0 round 6 (SPEC section 8 R13, phones2 W-1): after cycle 1's resubscribe the publisher
// still sent nothing, so the NEW receiver never got a packet and libwebrtc made no inbound-rtp
// entry for it. The watcher returned early on missing stats (`if (st == null || bytes == null)
// return;`) on every tick for 5+ minutes: no cycle 2 at >= 30 s, no cycle 3 at >= 120 s, no
// give-up. Now a watched, rendered track whose stats poll found NO inbound-rtp entry for >= 4 s
// is media-stuck (bytes 0), with the same cycles / give-up / re-arm as R7 / R7-2.
//
// "No entry" is a positive observation: the track monitor polled the subscriber pc (which had
// reports) and none belonged to this track ([GravixVideoSample.noInbound]). A null sample (never
// polled, no pc, a read that failed) is still "unknown" and judges nothing.
//
// Also here: the watcher's lines reach the device log (phones2: zero `[GravixVideo]` lines in
// 5.5 min, although the steps ran: they went to the `gravix` Logger, which nothing printed).
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';

class FakeVideo implements GravixWatchedVideo {
  FakeVideo({bool withTrack = true, this.screenShare = false}) : track = withTrack ? Object() : null;
  @override
  String trackSid = 'TR_v';
  @override
  bool screenShare;
  @override
  bool desired = true;
  @override
  bool muted = false;
  @override
  bool enabled = true;
  @override
  bool notAllowed = false;
  @override
  Object? track;
  @override
  bool serverPaused = false;
  @override
  bool rendered = true;
  @override
  GravixVideoSample? stats;

  /// What the watcher's own resubscribe lands: a new track (null: it lands nothing).
  bool resubscribeLandsTrack = true;

  DateTime now = DateTime(2026);
  final keyframesAt = <DateTime>[];
  final resubsAt = <DateTime>[];

  @override
  void Function()? requestKeyframe(Duration gap) {
    keyframesAt.add(now);
    return () {};
  }

  @override
  void Function()? resubscribe(Duration gap) {
    resubsAt.add(now);
    if (resubscribeLandsTrack) track = Object();
    return () {};
  }
}

void main() {
  late List<String> lines;
  final t0 = DateTime(2026, 12, 9, 23, 21);

  setUp(() {
    GravixStuckVideoRefresh.restoreDefaults();
    lines = [];
    GravixStuckVideoRefresh.sink = lines.add;
  });
  tearDown(GravixStuckVideoRefresh.restoreDefaults);

  String log() => lines.join('\n');

  /// 1 s ticks for [seconds] s; a stats poll every [pollS] s (Flutter's track monitor: 2 s).
  /// [sample] makes the poll's reading (null: no poll this tick keeps the last one).
  DateTime run(
    GravixReceiveWatcher w,
    FakeVideo v,
    DateTime from,
    int seconds,
    GravixVideoSample? Function(DateTime at) sample, {
    int pollS = 2,
  }) {
    var t = from;
    for (var i = 0; i < seconds; i++) {
      t = t.add(const Duration(seconds: 1));
      v.now = t;
      if (t.difference(t0).inSeconds % pollS == 0) {
        v.stats = v.track == null ? null : sample(t);
      }
      w.tick(t);
    }
    return t;
  }

  num bytes = 0;
  num frames = 0;
  GravixVideoSample flowing(DateTime at) {
    bytes += 100000;
    frames += 40;
    return GravixVideoSample(bytes: bytes, frames: frames, at: at);
  }

  GravixVideoSample flat(DateTime at) => GravixVideoSample(bytes: bytes, frames: frames, at: at);
  GravixVideoSample none(DateTime at) => GravixVideoSample.noInbound(at: at);
  GravixVideoSample? unknown(DateTime at) => null;

  setUp(() {
    bytes = 0;
    frames = 0;
  });

  group('R13: no inbound-rtp entry counts as media-stuck', () {
    test('no entry from the first poll: keyframe once 4 s have no entry, resubscribe 3 s after the re-enable', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 5, none); // polls at +2 and +4: 2 s without an entry
      expect(v.keyframesAt, isEmpty, reason: log());
      t = run(w, v, t, 1, none); // +6: the 3rd poll, 4 s since the first one without an entry
      expect(v.keyframesAt, [t0.add(const Duration(seconds: 6))], reason: log());
      expect(log(), contains('keyframe track=TR_v cause=media-stuck for=4000ms bytes+=0'));
      expect(log(), contains('inbound=none'));
      // judged keyframeGap + resubscribeAfter (3.3 s) after the keyframe step: the poll at +10
      t = run(w, v, t, 3, none);
      expect(v.resubsAt, isEmpty, reason: log());
      run(w, v, t, 1, none);
      expect(v.resubsAt, [t0.add(const Duration(seconds: 10))], reason: log());
      expect(log(), contains('resubscribe track=TR_v cause=media-stuck after-keyframe=4000ms inbound=none'));
    });

    test('the W-1 case: stall, cycle 1, then every new receiver has no entry: cycles at >= 30 s and '
        '>= 120 s, one give-up, then silence', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 10, flowing);
      // the publisher stops sending without a mute: bytes flat on the old receiver
      t = run(w, v, t, 10, flat);
      expect(v.keyframesAt, hasLength(1), reason: log());
      expect(v.resubsAt, hasLength(1), reason: log());
      // the resubscribe landed a new track; it never gets a packet: no inbound-rtp entry, ever
      t = run(w, v, t, 600, none);
      expect(v.keyframesAt, hasLength(3), reason: log());
      final c1 = v.keyframesAt[0], c2 = v.keyframesAt[1], c3 = v.keyframesAt[2];
      expect(c2.difference(c1), greaterThanOrEqualTo(const Duration(seconds: 30)));
      expect(c2.difference(c1), lessThanOrEqualTo(const Duration(seconds: 33)));
      expect(c3.difference(c2), greaterThanOrEqualTo(const Duration(seconds: 120)));
      expect(c3.difference(c2), lessThanOrEqualTo(const Duration(seconds: 123)));
      expect(v.resubsAt, hasLength(3), reason: log());
      expect(lines.where((l) => l.contains('give-up')), hasLength(1), reason: log());
      expect(log(), contains('give-up track=TR_v cause=media-stuck cycles=3'));
      final giveUpAt = lines.indexWhere((l) => l.contains('give-up'));
      // nothing but the give-up after the last resubscribe's new track (10 min of no entry)
      expect(lines.sublist(giveUpAt + 1).where((l) => !l.contains('newTrack')), isEmpty, reason: log());
      expect(log(), isNot(contains('re-arm')));
    });

    test('warm-up: a new track with no entry for 2 polls, then media: no action, no line', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 4, none); // +2, +4: no entry yet (2 s)
      run(w, v, t, 60, flowing);
      expect(v.keyframesAt, isEmpty, reason: log());
      expect(v.resubsAt, isEmpty, reason: log());
      expect(lines, isEmpty);
    });

    test('a healthy new track whose first sample is late (null = never polled): no action', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 9, unknown);
      run(w, v, t, 60, flowing);
      expect(v.keyframesAt, isEmpty, reason: log());
      expect(v.resubsAt, isEmpty, reason: log());
    });

    test('null stats (unknown: no poll, no pc, a failed read) never judge, for a minute', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      run(w, v, t0, 60, unknown);
      expect(v.keyframesAt, isEmpty);
      expect(v.resubsAt, isEmpty);
    });

    test('stats that vanish mid-stream: keyframe 4 s after the first poll without an entry', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 10, flowing);
      t = run(w, v, t, 4, none); // +12, +14
      expect(v.keyframesAt, isEmpty, reason: log());
      run(w, v, t, 2, none); // +16
      expect(v.keyframesAt, [t0.add(const Duration(seconds: 16))], reason: log());
    });

    test('packets after the keyframe step: recovered, no resubscribe', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 6, none);
      expect(v.keyframesAt, hasLength(1));
      // the entry appears: a baseline, then moving frames
      run(w, v, t, 20, flowing);
      expect(v.resubsAt, isEmpty, reason: log());
      expect(log(), contains('recovered track=TR_v after=media-stuck'));
    });

    test('a screen share waits 3x (12 s)', () {
      final v = FakeVideo(screenShare: true);
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 12, none); // first poll +2, 10 s without an entry
      expect(v.keyframesAt, isEmpty, reason: log());
      run(w, v, t, 2, none); // +14: 12 s
      expect(v.keyframesAt, hasLength(1), reason: log());
    });

    test('rollback: enabled = false does nothing', () {
      GravixStuckVideoRefresh.enabled = false;
      final v = FakeVideo();
      run(GravixReceiveWatcher(() => [v]), v, t0, 60, none);
      expect(v.keyframesAt.length + v.resubsAt.length, 0);
    });
  });

  group('R13 gates (the same as the bytes rules, plus rendered)', () {
    for (final (name, apply) in <(String, void Function(FakeVideo))>[
      ('muted', (v) => v.muted = true),
      ('not desired', (v) => v.desired = false),
      ('disabled (off screen)', (v) => v.enabled = false),
      ('not allowed', (v) => v.notAllowed = true),
      ('paused by the server', (v) => v.serverPaused = true),
      ('not rendered (no VideoTrackRenderer)', (v) => v.rendered = false),
    ]) {
      test('$name: no action in 60 s without an entry', () {
        final v = FakeVideo();
        apply(v);
        run(GravixReceiveWatcher(() => [v]), v, t0, 60, none);
        expect(v.keyframesAt, isEmpty, reason: log());
        expect(v.resubsAt, isEmpty, reason: log());
      });
    }

    test('not rendered gates only R13: flat bytes on an unrendered track still recover (as before)', () {
      final v = FakeVideo()..rendered = false;
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 6, flowing);
      run(w, v, t, 8, flat);
      expect(v.keyframesAt, hasLength(1), reason: log());
    });

    test('in the background / reconnecting: no action', () {
      final v = FakeVideo();
      run(GravixReceiveWatcher(() => [v], foreground: () => false), v, t0, 60, none);
      final r = FakeVideo();
      run(GravixReceiveWatcher(() => [r], ready: () => false), r, t0, 60, none);
      expect(v.keyframesAt.length + r.keyframesAt.length, 0);
    });

    test('a given-up no-entry track re-arms on a mute edge: cycle 1 again 4 s after the unmute', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 400, none);
      expect(log(), contains('give-up'));
      final before = v.keyframesAt.length;
      v.muted = true;
      t = run(w, v, t, 4, none);
      v.muted = false;
      t = run(w, v, t, 4, none);
      expect(log(), contains('re-arm reason=mute'));
      run(w, v, t, 4, none);
      expect(v.keyframesAt, hasLength(before + 1), reason: log());
    });
  });

  group('R13 and the 6 s no-track rule never fire twice', () {
    test('no track for 5 s, then a track with no entry: one keyframe + one resubscribe, no no-track line', () {
      final v = FakeVideo(withTrack: false)..resubscribeLandsTrack = false;
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 5, none);
      v.track = Object();
      t = run(w, v, t, 4, none); // first poll without an entry at +6, then +8
      expect(v.keyframesAt, isEmpty, reason: log());
      run(w, v, t, 6, none); // +10: 4 s; resubscribe at +14
      expect(v.keyframesAt, hasLength(1), reason: log());
      expect(v.resubsAt, hasLength(1), reason: log());
      expect(log(), isNot(contains('cause=no-track')));
    });

    test('a no-track resubscribe (cycle 1) lands a track with no entry: R13 waits for cycle 2 (>= 30 s)', () {
      final v = FakeVideo(withTrack: false)..resubscribeLandsTrack = false;
      final w = GravixReceiveWatcher(() => [v]);
      var t = run(w, v, t0, 7, none); // no track since the first tick (+1): 6 s at +7
      expect(v.resubsAt, [t0.add(const Duration(seconds: 7))], reason: log());
      expect(log(), contains('cause=no-track'));
      v.track = Object(); // the resubscribe's track lands, empty
      t = run(w, v, t, 29, none); // up to +36; cycle 2 is due at +37, the next poll is +38
      expect(v.keyframesAt, isEmpty, reason: log());
      run(w, v, t, 4, none);
      expect(v.keyframesAt, hasLength(1), reason: log());
      expect(v.keyframesAt.first.difference(v.resubsAt.first), greaterThanOrEqualTo(const Duration(seconds: 30)));
      expect(log(), contains('cycle=2'));
    });

    test('a track that comes and goes (no entry 3 s, gone 3 s, back 3 s): neither rule acts', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = t0;
      for (var i = 0; i < 6; i++) {
        t = run(w, v, t, 3, none);
        v.track = v.track == null ? Object() : null;
      }
      expect(v.keyframesAt.length + v.resubsAt.length, 0, reason: log());
    });
  });

  group('the watcher lines reach the device log', () {
    test('with no sink set, a step line goes through debugPrint (gravixDebugPrint), not only the gravix Logger', () {
      GravixStuckVideoRefresh.sink = null;
      final printed = <String>[];
      final was = debugPrint;
      debugPrint = (String? m, {int? wrapWidth}) => printed.add(m ?? '');
      try {
        final v = FakeVideo();
        run(GravixReceiveWatcher(() => [v]), v, t0, 6, none);
      } finally {
        debugPrint = was;
      }
      expect(printed.where((l) => l.startsWith('[GravixVideo] keyframe ')), hasLength(1), reason: printed.join('\n'));
    });
  });
}

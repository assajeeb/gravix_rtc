// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 round 2: the remote video receive watcher, aligned with the JS core
// (src/core/room/gravix/receiveWatch.ts, test/receiveWatch.test.ts): fake receiver samples
// drive each trigger; the guards hold. The cases are the core's, plus Flutter's own 2 s stats
// cadence (the track monitor's).
//
// Before (round 1, flutter-round2-red-run.txt): one rule -- no packet or no new frame for 6 s,
// and only while ANOTHER track still flowed -- and one action, a keyframe request. A decoder
// that rejected keyframes (bytes rising, frames flat) needed 6 s and was never rebuilt; a lone
// video whose audio was muted never recovered; a desired track that never arrived was nobody's.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';

class FakeVideo implements GravixWatchedVideo {
  FakeVideo({this.screenShare = false, bool withTrack = true}) : track = withTrack ? Object() : null;
  @override
  String trackSid = 'TR_v1';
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

  num bytes = 0;
  num? frames = 0;
  int keyframes = 0;
  int resubs = 0;
  int cancelled = 0;
  final gaps = <Duration>[];

  // round 3: each step returns the cancel of its pending second half (the re-enable / the
  // subscribe), which the watcher calls when it stops
  @override
  void Function()? requestKeyframe(Duration gap) {
    keyframes++;
    gaps.add(gap);
    return () => cancelled++;
  }

  @override
  void Function()? resubscribe(Duration gap) {
    resubs++;
    return () => cancelled++;
  }
}

const healthy = (bytes: 50000, frames: 25);
const decoderStuck = (bytes: 50000, frames: 0);
const mediaStuck = (bytes: 0, frames: 0);

void main() {
  late List<String> lines;
  final t0 = DateTime(2026, 12, 9, 12);

  setUp(() {
    GravixStuckVideoRefresh.restoreDefaults();
    lines = [];
    GravixStuckVideoRefresh.sink = lines.add;
  });
  tearDown(GravixStuckVideoRefresh.restoreDefaults);

  GravixReceiveWatcher watcherOf(FakeVideo v, {bool Function()? ready, bool Function()? foreground}) =>
      GravixReceiveWatcher(() => [v], ready: ready, foreground: foreground);

  /// Runs [seconds] ticks of [everyS] s each, moving the fake stats by [step] (per second)
  /// and taking a new stats sample at each tick. Returns the clock.
  DateTime run(
    GravixReceiveWatcher w,
    FakeVideo v,
    DateTime from,
    int ticks,
    ({int bytes, int frames}) step, {
    int everyS = 1,
  }) {
    var t = from;
    for (var i = 0; i < ticks; i++) {
      t = t.add(Duration(seconds: everyS));
      v.bytes += step.bytes * everyS;
      if (v.frames != null) v.frames = v.frames! + step.frames * everyS;
      if (v.track != null) v.stats = GravixVideoSample(bytes: v.bytes, frames: v.frames, at: t);
      w.tick(t);
    }
    return t;
  }

  group('triggers', () {
    test('decoder stuck (bytes rise, frames flat 3 s): keyframe, then resubscribe after 3 s more', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 3, healthy);
      t = run(w, v, t, 2, decoderStuck);
      expect(v.keyframes, 0); // 2 s is not enough
      t = run(w, v, t, 1, decoderStuck);
      expect(v.keyframes, 1);
      expect(lines.any((l) => l.startsWith('[GravixVideo] keyframe') && l.contains('cause=decoder-stuck')), isTrue);
      // round 3 (R6): judged 3 s after the RE-ENABLE (>= 300 ms after the disable): 3.3 s
      t = run(w, v, t, 3, decoderStuck);
      expect(v.resubs, 0);
      run(w, v, t, 1, decoderStuck);
      expect(v.resubs, 1);
      expect(lines.any((l) => l.startsWith('[GravixVideo] resubscribe') && l.contains('cause=decoder-stuck')), isTrue);
    });

    test('media stuck (bytes flat 4 s, not paused by the server): keyframe then resubscribe', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 3, healthy);
      t = run(w, v, t, 3, mediaStuck);
      expect(v.keyframes, 0);
      t = run(w, v, t, 1, mediaStuck);
      expect(v.keyframes, 1);
      expect(lines.join('\n'), contains('cause=media-stuck'));
      t = run(w, v, t, 3, mediaStuck);
      expect(v.resubs, 0); // round 3 (R6): 3 s after the re-enable, not after the disable
      run(w, v, t, 1, mediaStuck);
      expect(v.resubs, 1);
    });

    test('a lone video (nothing else flowing, its audio muted) still recovers', () {
      // round 1 asked another track to flow first; the core has no such gate
      final v = FakeVideo();
      final w = watcherOf(v);
      final t = run(w, v, t0, 2, healthy);
      run(w, v, t, 5, mediaStuck);
      expect(v.keyframes, 1);
    });

    test('a keyframe that heals: no resubscribe, a recovered line', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 2, healthy);
      t = run(w, v, t, 3, decoderStuck);
      expect(v.keyframes, 1);
      run(w, v, t, 6, healthy);
      expect(v.resubs, 0);
      expect(lines.any((l) => l.startsWith('[GravixVideo] recovered')), isTrue);
    });

    test('desired with no track for 6 s: resubscribe (no keyframe)', () {
      final v = FakeVideo(withTrack: false);
      final w = watcherOf(v);
      final t = run(w, v, t0, 6, mediaStuck);
      expect(v.resubs, 0); // the first sample starts the window
      run(w, v, t, 1, mediaStuck);
      expect(v.resubs, 1);
      expect(v.keyframes, 0);
      expect(lines.join('\n'), contains('cause=no-track'));
    });

    // round 3 (R7, REVIEW H4) replaces round 2's "2 ladders per minute", which looped for ever
    test('cycle 2 no sooner than 30 s after cycle 1; cycle 3 not within 120 s of cycle 2', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 2, healthy);
      t = run(w, v, t, 40, decoderStuck);
      expect(v.keyframes, 2);
      expect(v.resubs, 2);
      // round 2 started a 3rd ladder a minute after the first
      run(w, v, t, 25, decoderStuck);
      expect(v.keyframes, 2);
    });

    test('a new track that the watcher\'s own resubscribe brought does not reset the count', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 2, healthy);
      for (var i = 0; i < 4; i++) {
        final before = v.resubs;
        t = run(w, v, t, 8, decoderStuck);
        // the watcher's resubscribe lands a new track, as stuck as the last (a track replaced
        // WITHOUT our resubscribe re-arms: receive_watch_round3_test.dart W3)
        if (v.resubs > before) v.track = Object();
      }
      // cycle 1 only: no 30 s spacing has passed at a detection point yet
      expect(v.keyframes, 1);
    });

    test('Flutter\'s 2 s stats: decoder stuck acts on the 2nd flat sample (4 s), resubscribe 4 s later', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 2, healthy, everyS: 2);
      t = run(w, v, t, 1, decoderStuck, everyS: 2);
      expect(v.keyframes, 0);
      t = run(w, v, t, 1, decoderStuck, everyS: 2);
      expect(v.keyframes, 1);
      t = run(w, v, t, 1, decoderStuck, everyS: 2);
      expect(v.resubs, 0);
      run(w, v, t, 1, decoderStuck, everyS: 2);
      expect(v.resubs, 1);
    });

    test('a 1 s tick between 2 s stats samples judges nothing twice', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 2, healthy);
      // stats stop changing their timestamp (no new sample): ticks go on
      final frozen = v.stats;
      for (var i = 0; i < 10; i++) {
        t = t.add(const Duration(seconds: 1));
        v.stats = frozen;
        w.tick(t);
      }
      expect(v.keyframes, 0);
      expect(v.resubs, 0);
    });
  });

  group('guards', () {
    test('no action while frames rise (low fps included)', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 3, healthy);
      // 1 frame every 2 s at a trickle of bytes
      for (var i = 0; i < 20; i++) {
        t = run(w, v, t, 1, (bytes: 2000, frames: i.isEven ? 1 : 0));
      }
      expect(v.keyframes, 0);
    });

    test('no action when the server paused the stream (dynacast / congestion)', () {
      final v = FakeVideo()..serverPaused = true;
      final w = watcherOf(v);
      run(w, v, t0, 12, mediaStuck);
      expect(v.keyframes + v.resubs, 0);
    });

    test('no action when not desired, muted, disabled (off screen), or not allowed', () {
      for (final set in <void Function(FakeVideo)>[
        (v) => v.desired = false,
        (v) => v.muted = true,
        (v) => v.enabled = false,
        (v) => v.notAllowed = true,
      ]) {
        final v = FakeVideo();
        set(v);
        final w = watcherOf(v);
        run(w, v, t0, 12, mediaStuck);
        expect(v.keyframes + v.resubs, 0);
        final n = FakeVideo(withTrack: false);
        set(n);
        run(watcherOf(n), n, t0, 12, mediaStuck);
        expect(n.resubs, 0);
      }
    });

    test('no action in the background; the window restarts in the foreground', () {
      final v = FakeVideo();
      var fg = false;
      final w = watcherOf(v, foreground: () => fg);
      var t = run(w, v, t0, 2, healthy);
      t = run(w, v, t, 10, mediaStuck);
      expect(v.keyframes, 0);
      fg = true;
      t = run(w, v, t, 3, mediaStuck);
      expect(v.keyframes, 0); // a fresh window
      run(w, v, t, 2, mediaStuck);
      expect(v.keyframes, 1);
    });

    test('no action while the room is not connected (reconnecting: the outage, not a stuck track)', () {
      final v = FakeVideo();
      var ready = false;
      final w = watcherOf(v, ready: () => ready);
      run(w, v, t0, 12, mediaStuck);
      expect(v.keyframes, 0);
      ready = true;
    });

    test('a gap in the ticks (a suspended isolate) is not a stall', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 3, healthy);
      t = run(w, v, t, 2, mediaStuck);
      t = t.add(const Duration(seconds: 20));
      v.stats = GravixVideoSample(bytes: v.bytes, frames: v.frames, at: t);
      w.tick(t);
      expect(v.keyframes, 0);
    });

    test('screen share gets 3x the thresholds', () {
      final v = FakeVideo(screenShare: true);
      final w = watcherOf(v);
      var t = run(w, v, t0, 2, healthy);
      t = run(w, v, t, 8, decoderStuck);
      expect(v.keyframes, 0);
      run(w, v, t, 2, decoderStuck);
      expect(v.keyframes, 1);
    });

    test('no framesDecoded in the stats: the decoder rule does not judge', () {
      final v = FakeVideo()..frames = null;
      final w = watcherOf(v);
      run(w, v, t0, 12, decoderStuck);
      expect(v.keyframes, 0);
    });

    test('a new track (resubscribe landed) starts a fresh window', () {
      final v = FakeVideo();
      final w = watcherOf(v);
      var t = run(w, v, t0, 2, healthy);
      t = run(w, v, t, 2, mediaStuck);
      v.track = Object();
      t = run(w, v, t, 3, mediaStuck);
      expect(v.keyframes, 0);
      expect(lines.join('\n'), contains('newTrack'));
    });

    test('rollback: enabled = false does nothing', () {
      GravixStuckVideoRefresh.enabled = false;
      final v = FakeVideo();
      final w = watcherOf(v);
      run(w, v, t0, 20, mediaStuck);
      final n = FakeVideo(withTrack: false);
      run(watcherOf(n), n, t0, 20, mediaStuck);
      expect(v.keyframes + v.resubs + n.resubs, 0);
    });
  });
}

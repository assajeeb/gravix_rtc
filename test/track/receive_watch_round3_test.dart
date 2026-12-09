// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.15.0 round 3 (SPEC 2026-12-09 section 8 R6 - R9, VECTORS.json W1 - W5; REVIEW.md H1, H4, L1):
//  - W1 / R6 (H1): the keyframe step sent `disabled` and the app's settings back to back. The SFU
//    debounces a disable for 100 ms (pkg/rtc/subscribedtrack.go:317-335, subscriptionDebounceInterval
//    :40): the immediate re-enable replaced the saved, never-applied disable, Forwarder.Mute(false)
//    changed nothing, and no PLI was sent. Now the re-enable goes out >= 300 ms later, and recovery
//    is judged 3 s after the re-enable.
//  - W2 / W3 / R7 (H4): round 2 ran 2 ladders a minute for as long as a publisher sent nothing
//    (camera taken, app backgrounded without a mute): ~200 subscription changes a minute in a
//    100-viewer room. Now 3 cycles (at detection, >= 30 s, >= 120 s later), then give-up until
//    something changes (re-arm).
//  - W4 / R8: a stream the server never reported ACTIVE is judged (not paused = eligible).
//  - W5 / R9: the watcher and every pending re-enable / re-subscribe end with the session.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';

class FakeVideo implements GravixWatchedVideo {
  FakeVideo();
  @override
  String trackSid = 'TR_v1';
  @override
  bool screenShare = false;
  @override
  bool desired = true;
  @override
  bool muted = false;
  @override
  bool enabled = true;
  @override
  bool notAllowed = false;
  @override
  Object? track = Object();
  @override
  bool serverPaused = false;
  @override
  bool rendered = true;
  @override
  GravixVideoSample? stats;

  num bytes = 0;
  num frames = 0;
  final keyframesAt = <DateTime>[];
  final resubsAt = <DateTime>[];
  final gaps = <Duration>[];
  int cancelled = 0;
  DateTime now = DateTime(2026);

  /// The SFU may answer our own disable with a PAUSED stream state for a moment: a self-caused
  /// edge, which must not re-arm a track.
  bool pauseOnKeyframe = false;

  @override
  void Function()? requestKeyframe(Duration gap) {
    keyframesAt.add(now);
    gaps.add(gap);
    if (pauseOnKeyframe) serverPaused = true;
    return () => cancelled++;
  }

  @override
  void Function()? resubscribe(Duration gap) {
    resubsAt.add(now);
    // the server delivers a new receive track (as stuck as the last one)
    track = Object();
    return () => cancelled++;
  }
}

const stuckBytes = 0;

void main() {
  late List<String> lines;
  final t0 = DateTime(2026, 12, 9, 12);

  setUp(() {
    GravixStuckVideoRefresh.restoreDefaults();
    lines = [];
    GravixStuckVideoRefresh.sink = lines.add;
  });
  tearDown(GravixStuckVideoRefresh.restoreDefaults);

  /// [ticks] 1 s ticks; bytes / frames per second from [step]; a self-caused PAUSED lasts one tick.
  DateTime run(GravixReceiveWatcher w, FakeVideo v, DateTime from, int ticks, {int bytes = 0, int frames = 0}) {
    var t = from;
    for (var i = 0; i < ticks; i++) {
      t = t.add(const Duration(seconds: 1));
      v.now = t;
      if (v.pauseOnKeyframe &&
          v.serverPaused &&
          v.keyframesAt.isNotEmpty &&
          t.difference(v.keyframesAt.last).inSeconds >= 1) {
        v.serverPaused = false;
      }
      v.bytes += bytes;
      v.frames += frames;
      v.stats = GravixVideoSample(bytes: v.bytes, frames: v.frames, at: t);
      w.tick(t);
    }
    return t;
  }

  String log() => lines.join('\n');

  test('W1 (R6): the keyframe step asks for a >= 300 ms gap; recovery is judged 3 s after the re-enable', () {
    final v = FakeVideo();
    final w = GravixReceiveWatcher(() => [v]);
    var t = run(w, v, t0, 2, bytes: 50000, frames: 25);
    t = run(w, v, t, 4); // media stuck 4 s
    expect(v.keyframesAt, hasLength(1));
    expect(v.gaps.single, greaterThanOrEqualTo(const Duration(milliseconds: 300)));
    final k = v.keyframesAt.single;
    // 3 s after the disable is only 2.7 s after the re-enable: not yet
    t = run(w, v, t, 3);
    expect(v.resubsAt, isEmpty, reason: log());
    run(w, v, t, 1);
    expect(v.resubsAt, hasLength(1));
    expect(
      v.resubsAt.single.difference(k),
      greaterThanOrEqualTo(GravixStuckVideoRefresh.keyframeGap + const Duration(seconds: 3)),
    );
  });

  test('W2 (R7): stuck for ever: cycles at detection, >= 30 s, >= 120 s later; then give-up, nothing more', () {
    final v = FakeVideo()..pauseOnKeyframe = true;
    final w = GravixReceiveWatcher(() => [v]);
    var t = run(w, v, t0, 2, bytes: 50000, frames: 25);
    t = run(w, v, t, 600); // ten minutes of a publisher that sends nothing
    final k = v.keyframesAt;
    expect(k, hasLength(3), reason: log());
    expect(k[1].difference(k[0]), greaterThanOrEqualTo(const Duration(seconds: 30)));
    expect(k[2].difference(k[1]), greaterThanOrEqualTo(const Duration(seconds: 120)));
    // each cycle's keyframe step is followed by a resubscribe (still stuck)
    expect(v.resubsAt, hasLength(3));
    expect(lines.where((l) => l.startsWith('[GravixVideo] give-up')), hasLength(1), reason: log());
    // the watcher's own resubscribe (a new track) and its own PAUSED blip never re-armed it
    expect(lines.where((l) => l.contains('re-arm')), isEmpty, reason: log());
  });

  group('W3 (R7): re-arm after give-up', () {
    // round 4: each event returns the time it ended at
    final events = <String, DateTime Function(FakeVideo v, GravixReceiveWatcher w, DateTime t)>{
      // round 4 (R7-2): only PAUSED -> ACTIVE after >= 5 s PAUSED
      'stream-state': (v, w, t) {
        v.serverPaused = true;
        final end = run(w, v, t, 6);
        v.serverPaused = false;
        return end;
      },
      'mute': (v, w, t) {
        v.muted = true;
        final end = run(w, v, t, 1);
        v.muted = false;
        return end;
      },
      'track': (v, w, t) {
        v.track = Object();
        return t;
      },
      // round 4 (R7-2): >= 30 s of continuous decoding
      'decoding': (v, w, t) => run(w, v, t, 31, bytes: 50000, frames: 25),
    };
    for (final e in events.entries) {
      test('after ${e.key}: the counter resets and a new stuck episode gets cycle 1 at once', () {
        final v = FakeVideo();
        final w = GravixReceiveWatcher(() => [v]);
        var t = run(w, v, t0, 2, bytes: 50000, frames: 25);
        t = run(w, v, t, 300);
        expect(v.keyframesAt, hasLength(3));
        expect(log(), contains('give-up'));
        t = e.value(v, w, t).add(const Duration(seconds: 10));
        final before = v.keyframesAt.length;
        run(w, v, t, 8);
        expect(v.keyframesAt.length, before + 1, reason: log());
        expect(log(), contains('re-arm reason=${e.key}'));
      });
    }

    test('after the app returns to the foreground', () {
      final v = FakeVideo();
      var fg = true;
      final w = GravixReceiveWatcher(() => [v], foreground: () => fg);
      var t = run(w, v, t0, 2, bytes: 50000, frames: 25);
      t = run(w, v, t, 300);
      expect(v.keyframesAt, hasLength(3));
      fg = false;
      t = run(w, v, t, 2);
      fg = true;
      final before = v.keyframesAt.length;
      run(w, v, t, 8);
      expect(v.keyframesAt.length, before + 1, reason: log());
      expect(log(), contains('re-arm reason=foreground'));
    });
  });

  test('W4 (R8): never reported ACTIVE, not paused, bytes flat 4 s: cycle 1 runs', () {
    final v = FakeVideo(); // serverPaused false: no stream state ever came
    final w = GravixReceiveWatcher(() => [v]);
    var t = run(w, v, t0, 2, bytes: 50000, frames: 25);
    t = run(w, v, t, 3);
    expect(v.keyframesAt, isEmpty);
    run(w, v, t, 1);
    expect(v.keyframesAt, hasLength(1));
  });

  test('W5 (R9): stop() cancels every pending re-enable / re-subscribe; nothing after it', () {
    final v = FakeVideo();
    final w = GravixReceiveWatcher(() => [v]);
    var t = run(w, v, t0, 2, bytes: 50000, frames: 25);
    t = run(w, v, t, 4);
    expect(v.keyframesAt, hasLength(1));
    expect(w.pending, 1);
    w.stop();
    expect(v.cancelled, 1);
    expect(w.pending, 0);
    run(w, v, t, 30);
    expect(v.keyframesAt, hasLength(1));
    expect(v.resubsAt, isEmpty);
  });

  test('rollback: enabled = false: no step, no timer', () {
    GravixStuckVideoRefresh.enabled = false;
    final v = FakeVideo();
    final w = GravixReceiveWatcher(() => [v]);
    run(w, v, t0, 600);
    expect(v.keyframesAt.length + v.resubsAt.length, 0);
    expect(w.pending, 0);
  });
}

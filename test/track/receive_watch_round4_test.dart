// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.

// 0.15.0 round 4 (SPEC section 8 R7-2, REVIEW2.md item 4): round 3's re-arms made the give-up
// unbounded for a flapping stream:
//  (a) video that decodes ~5 s, then stalls ~4 s, re-armed on every decode run: a cycle (disable /
//      enable, maybe a resubscribe) every ~10 s for as long as it lasted;
//  (b) every server stream-state change (dynacast pause / resume under congestion) re-armed.
// Now a decoding re-arm needs >= 30 s of CONTINUOUS decoding (a pause, a hidden / muted track, a
// new track or a stats hole starts the count again), and a stream-state re-arm counts only a
// PAUSED -> ACTIVE change whose PAUSED lasted >= 5 s. The other re-arms are unchanged.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/gravix_receive_watch.dart';

class FakeVideo implements GravixWatchedVideo {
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
  DateTime now = DateTime(2026);

  @override
  void Function()? requestKeyframe(Duration gap) {
    keyframesAt.add(now);
    return () {};
  }

  @override
  void Function()? resubscribe(Duration gap) {
    resubsAt.add(now);
    track = Object();
    return () {};
  }
}

void main() {
  late List<String> lines;
  final t0 = DateTime(2026, 12, 9, 12);

  setUp(() {
    GravixStuckVideoRefresh.restoreDefaults();
    lines = [];
    GravixStuckVideoRefresh.sink = lines.add;
  });
  tearDown(GravixStuckVideoRefresh.restoreDefaults);

  /// [ticks] 1 s ticks; per tick [bytes] / [frames]; [paused] = the server's stream state.
  DateTime run(
    GravixReceiveWatcher w,
    FakeVideo v,
    DateTime from,
    int ticks, {
    int bytes = 0,
    int frames = 0,
    bool? paused,
  }) {
    var t = from;
    if (paused != null) v.serverPaused = paused;
    for (var i = 0; i < ticks; i++) {
      t = t.add(const Duration(seconds: 1));
      v.now = t;
      v.bytes += bytes;
      v.frames += frames;
      v.stats = GravixVideoSample(bytes: v.bytes, frames: v.frames, at: t);
      w.tick(t);
    }
    return t;
  }

  DateTime decode(GravixReceiveWatcher w, FakeVideo v, DateTime t, int s) =>
      run(w, v, t, s, bytes: 50000, frames: 25, paused: false);
  DateTime stall(GravixReceiveWatcher w, FakeVideo v, DateTime t, int s) => run(w, v, t, s, paused: false);

  String log() => lines.join('\n');
  int reArms() => lines.where((l) => l.contains('re-arm')).length;

  /// A track that ran its 3 cycles and gave up.
  (FakeVideo, GravixReceiveWatcher, DateTime) gaveUp() {
    final v = FakeVideo();
    final w = GravixReceiveWatcher(() => [v]);
    var t = decode(w, v, t0, 2);
    t = stall(w, v, t, 300);
    expect(v.keyframesAt, hasLength(3));
    expect(log(), contains('give-up'));
    return (v, w, t);
  }

  group('decoding re-arm needs >= 30 s of continuous decoding', () {
    test('29 s of decoding: no re-arm, the next stall gets no cycle', () {
      final (v, w, start) = gaveUp();
      var t = decode(w, v, start, 29);
      t = stall(w, v, t, 8);
      expect(reArms(), 0, reason: log());
      expect(v.keyframesAt, hasLength(3));
    });

    test('31 s of decoding: re-arm reason=decoding, the next stall gets cycle 1 at once', () {
      final (v, w, start) = gaveUp();
      var t = decode(w, v, start, 31);
      expect(log(), contains('re-arm reason=decoding'));
      stall(w, v, t, 8);
      expect(v.keyframesAt, hasLength(4), reason: log());
    });

    test('20 s + a 2 s server pause + 15 s is not continuous: no re-arm', () {
      final (v, w, start) = gaveUp();
      var t = decode(w, v, start, 20);
      t = run(w, v, t, 2, paused: true);
      t = decode(w, v, t, 15);
      expect(reArms(), 0, reason: log());
    });

    test('20 s + a stats hole (> 7 s) + 15 s is not continuous: no re-arm', () {
      final (v, w, start) = gaveUp();
      var t = decode(w, v, start, 20);
      t = t.add(const Duration(seconds: 8));
      w.tick(t); // a gap: the watcher sees a suspended isolate
      t = decode(w, v, t, 15);
      expect(reArms(), 0, reason: log());
    });
  });

  group('stream-state re-arm counts only PAUSED -> ACTIVE after >= 5 s PAUSED', () {
    test('paused 6 s, then active: re-arm reason=stream-state', () {
      final (v, w, start) = gaveUp();
      var t = run(w, v, start, 6, paused: true);
      t = stall(w, v, t, 1);
      expect(log(), contains('re-arm reason=stream-state'));
      stall(w, v, t, 8);
      expect(v.keyframesAt, hasLength(4), reason: log());
    });

    test('paused 2 s, then active: no re-arm', () {
      final (v, w, start) = gaveUp();
      var t = run(w, v, start, 2, paused: true);
      stall(w, v, t, 10);
      expect(reArms(), 0, reason: log());
      expect(v.keyframesAt, hasLength(3));
    });

    test('ACTIVE -> PAUSED alone: no re-arm', () {
      final (v, w, start) = gaveUp();
      run(w, v, start, 30, paused: true);
      expect(reArms(), 0, reason: log());
    });
  });

  group('REVIEW2 item 4 flaps stay bounded (10 minutes)', () {
    test('(a) decode 5 s / stall 4 s: at most 3 cycles, no re-arm', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = decode(w, v, t0, 2);
      for (var i = 0; i < 600 ~/ 9; i++) {
        t = stall(w, v, t, 4);
        t = decode(w, v, t, 5);
      }
      expect(v.keyframesAt.length, lessThanOrEqualTo(3), reason: log());
      expect(reArms(), 0, reason: log());
    });

    test('(b) stream state paused 3 s / active-but-stuck 20 s: at most 3 cycles, no re-arm', () {
      final v = FakeVideo();
      final w = GravixReceiveWatcher(() => [v]);
      var t = decode(w, v, t0, 2);
      for (var i = 0; i < 600 ~/ 23; i++) {
        t = stall(w, v, t, 20);
        t = run(w, v, t, 3, paused: true);
      }
      expect(v.keyframesAt.length, lessThanOrEqualTo(3), reason: log());
      expect(reArms(), 0, reason: log());
    });
  });

  test('the other re-arms are unchanged: a mute edge re-arms at once', () {
    final (v, w, start) = gaveUp();
    v.muted = true;
    var t = stall(w, v, start, 1);
    v.muted = false;
    t = stall(w, v, t, 1);
    expect(log(), contains('re-arm reason=mute'));
  });
}

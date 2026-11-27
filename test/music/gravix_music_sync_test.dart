// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// Listener lyric sync (0.12.0): the singer's readings over room data, the
// listener's playout-delay correction, ordering, timeout and the wire format.

import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/music/gravix_music_sync.dart';

void main() {
  late Duration now;
  late List<List<int>> sent;
  late Map<String, ({num jitterBufferDelay, num emitted})> stats;

  GravixMusicSync make() {
    final s = GravixMusicSync(
      clock: () => now,
      send: (d) async => sent.add(d),
      jitterStats: (id) async => stats[id],
      sendInterval: const Duration(milliseconds: 20),
      delayInterval: const Duration(milliseconds: 20),
    );
    addTearDown(s.dispose);
    return s;
  }

  List<int> msg({required int seq, required int pos, bool playing = true, bool stopped = false, String? track}) =>
      GravixMusicSyncMessage(
        seq: seq,
        positionMs: pos,
        playing: playing,
        durationMs: 200000,
        trackId: track,
        stopped: stopped,
      ).encode();

  setUp(() {
    now = const Duration(seconds: 100);
    sent = [];
    stats = {};
    GravixMusicSync.extraDelay = const Duration(milliseconds: 40);
  });

  group('wire format', () {
    test('round trip; unknown versions and garbage are ignored', () {
      final m = GravixMusicSyncMessage.decode(msg(seq: 7, pos: 1234, track: 'song-1'))!;
      expect(m.seq, 7);
      expect(m.positionMs, 1234);
      expect(m.playing, isTrue);
      expect(m.durationMs, 200000);
      expect(m.trackId, 'song-1');
      expect(GravixMusicSyncMessage.decode('{"v":2,"s":1,"p":1}'.codeUnits), isNull);
      expect(GravixMusicSyncMessage.decode('not json'.codeUnits), isNull);
      expect(GravixMusicSyncMessage.decode('{"v":1,"s":"x","p":1}'.codeUnits), isNull);
    });
  });

  group('listener', () {
    test('position = reading + time since arrival - playout delay (first stats: lifetime mean)', () async {
      final s = make();
      stats['singer'] = (jitterBufferDelay: 48000.0, emitted: 480000); // 100 ms per sample
      s.onData('singer', msg(seq: 1, pos: 10000));
      await Future<void>.delayed(Duration.zero);
      now += const Duration(milliseconds: 300);
      // 10000 + 300 - (100 + 40)
      expect(s.positionNow('singer'), const Duration(milliseconds: 10160));
      expect(s.playoutDelay('singer'), const Duration(milliseconds: 140));
    });

    test('the delay follows deltas (the current network), smoothed', () async {
      final s = make();
      stats['singer'] = (jitterBufferDelay: 4800.0, emitted: 96000); // lifetime 50 ms
      s.onData('singer', msg(seq: 1, pos: 0));
      await Future<void>.delayed(Duration.zero);
      expect(s.playoutDelay('singer'), const Duration(milliseconds: 90));
      // the last 48000 samples sat 200 ms each in the buffer
      stats['singer'] = (jitterBufferDelay: 4800.0 + 9600.0, emitted: 96000 + 48000);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      // 0.7 * 50 + 0.3 * 200 = 95 (+40)
      expect(s.playoutDelay('singer'), const Duration(milliseconds: 135));
    });

    test('paused: no extrapolation; position never below 0 nor past the duration', () async {
      final s = make();
      s.onData('singer', msg(seq: 1, pos: 5000, playing: false));
      now += const Duration(seconds: 2);
      expect(s.positionNow('singer'), const Duration(milliseconds: 4960));
      s.onData('singer', msg(seq: 2, pos: 10));
      expect(s.positionNow('singer'), Duration.zero);
      s.onData('singer', msg(seq: 3, pos: 199990));
      now += const Duration(seconds: 1);
      expect(s.positionNow('singer'), const Duration(milliseconds: 200000));
    });

    test('late (reordered) readings are ignored', () {
      final s = make();
      s.onData('singer', msg(seq: 5, pos: 5000));
      s.onData('singer', msg(seq: 4, pos: 4000));
      expect(s.positionNow('singer'), const Duration(milliseconds: 4960));
    });

    test('stopped, left, or silent for the timeout: dropped with one stopped event', () async {
      final s = make();
      final events = <GravixRemoteMusicPosition>[];
      s.positions.listen(events.add);
      s.onData('a', msg(seq: 1, pos: 1000));
      s.onData('b', msg(seq: 1, pos: 1000));
      s.onData('c', msg(seq: 1, pos: 1000));
      s.onData('a', msg(seq: 2, pos: 0, stopped: true));
      s.onParticipantLeft('b');
      now += GravixMusicSync.timeout + const Duration(milliseconds: 1);
      expect(s.positionNow('c'), isNull);
      await Future<void>.delayed(Duration.zero);
      expect(s.singers, isEmpty);
      expect(events.where((e) => e.stopped).map((e) => e.participantId), ['a', 'b', 'c']);
      expect(s.positionNow('a'), isNull);
    });

    test('a stale stop (older seq) does not drop a newer session', () {
      final s = make();
      s.onData('a', msg(seq: 10, pos: 1000));
      s.onData('a', msg(seq: 9, pos: 0, stopped: true));
      expect(s.positionNow('a'), isNotNull);
    });
  });

  group('sender', () {
    test('sends now, every interval, at once on sendNow, and one stop', () async {
      final s = make();
      var pos = 1000;
      s.startSending(() => GravixMusicSyncMessage(seq: 0, positionMs: pos, playing: true, trackId: 't'));
      await Future<void>.delayed(Duration.zero);
      expect(sent, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(sent.length, greaterThanOrEqualTo(2));
      pos = 9000;
      final n = sent.length;
      s.sendNow();
      await Future<void>.delayed(Duration.zero);
      expect(sent.length, n + 1);
      final last = GravixMusicSyncMessage.decode(sent.last)!;
      expect(last.positionMs, 9000);
      expect(last.trackId, 't');
      final seqs = sent.map((d) => GravixMusicSyncMessage.decode(d)!.seq).toList();
      for (var i = 1; i < seqs.length; i++) {
        expect(seqs[i], greaterThan(seqs[i - 1]));
      }
      s.stopSending();
      await Future<void>.delayed(Duration.zero);
      expect(GravixMusicSyncMessage.decode(sent.last)!.stopped, isTrue);
      final after = sent.length;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(sent.length, after, reason: 'no readings after the stop');
    });

    test('a restarted singer sends higher seqs than its last session', () async {
      final a = make();
      a.startSending(() => const GravixMusicSyncMessage(seq: 0, positionMs: 0, playing: true));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final lastA = GravixMusicSyncMessage.decode(sent.last)!.seq;
      a.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final b = make();
      b.startSending(() => const GravixMusicSyncMessage(seq: 0, positionMs: 0, playing: true));
      await Future<void>.delayed(Duration.zero);
      expect(GravixMusicSyncMessage.decode(sent.last)!.seq, greaterThan(lastA));
    });

    test('a failed send is swallowed (lossy by design)', () async {
      final s = GravixMusicSync(
        clock: () => now,
        send: (_) async => throw Exception('no data channel'),
        jitterStats: (_) async => null,
      );
      s.startSending(() => const GravixMusicSyncMessage(seq: 0, positionMs: 0, playing: true));
      await Future<void>.delayed(Duration.zero);
      s.dispose();
    });
  });
}

// Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE.
//
// 0.12.4 (2026-12-05, research R2/R4): the 0.12.3 home guard still let ONE run move a
// Bangladesh user off dac1, and the pick then stuck:
//   1. a home probe that never answered skipped the guard (plain fastest on one sample);
//   2. with no anchor, a rival with two warm samples won at once (no confirm run);
//   3. the pick stuck as an anchor for 12 h, refreshed by every run;
//   4. the per-media selection, the background video probe and the race never passed home
//      (and the video probe's rebuild dropped homeHeld);
//   5. nothing reacted to a call that sat at 1.5-7 s on the far region;
//   6. the region report did not say what the guard decided from.
// One group per hole, each with its rollback (GravixRegionHomeGuard.rollbackTo0123 = 0.12.3).
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/backend/gravix_token_provider.dart';
import 'package:gravix_rtc/src/connect/gravix_connection_report.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_prober.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_restart_strategy.dart' show gravixRestartUndoUnansweredHome;
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_shortlist.dart';
import 'package:gravix_rtc/src/join/gravix_join_url.dart';

const _regionsUrl = 'https://gw.example.test/v1/regions';
const _stateKey = 'gravix.regionState:$_regionsUrl:cellular';

Future<String?> _cellular() async => 'cellular';

/// rtt[region][i] (last value repeats); null list = never answers; a null value = that
/// one request gets no answer.
GravixRegionSampler _table(Map<String, List<int?>?> rtt) {
  final seen = <String, int>{};
  return (GravixRegionUrl r) async {
    final i = seen[r.region] ?? 0;
    seen[r.region] = i + 1;
    final list = rtt[r.region];
    if (list == null) return null;
    final v = list[i < list.length ? i : list.length - 1];
    return v == null ? null : Duration(milliseconds: v);
  };
}

Map<String, Object?> _r(String slug, {List<String>? media, double? est}) => {
  'region': slug,
  'url': 'wss://$slug.gravix.test',
  'media': ?media,
  'est_rtt_ms': ?est,
};

final _bd = {
  'regions': [
    _r('dac1', est: 40),
    _r('blr1', est: 60),
    _r('sgp1', est: 90),
    _r('doh1', est: 120),
    _r('fra1', est: 160),
  ],
  'shortlist': ['dac1', 'blr1', 'sgp1'],
};

Future<GravixRegionMeasurementResult> _run(
  Map<String, List<int?>?> rtt, {
  Map<String, Object?>? body,
  List<String>? shortlist,
  required GravixRegionListStore store,
}) => gravixMeasureRegions(
  regionsUrl: _regionsUrl,
  fetchDirectory: (_) async => GravixRegionDirectory.fromJson(
    json.decode(json.encode({...(body ?? _bd), 'shortlist': ?shortlist})) as Map<String, Object?>,
  ),
  sampler: _table(rtt),
  store: store,
  budget: const Duration(seconds: 10),
  networkType: _cellular,
);

GravixRegionSample _s(String region, String status, [int? rtt]) =>
    GravixRegionSample(region: region, status: status, rttMs: rtt);

/// A stored state anchored on [anchor] since [age] ago (nothing fresh).
String _anchoredState(String anchor, int rttMs, Duration age) {
  final at = DateTime.now().subtract(age).millisecondsSinceEpoch;
  final r = {'region': anchor, 'url': 'wss://$anchor.gravix.test', 'rttMs': rttMs};
  return json.encode({
    'known': [anchor],
    'cursor': 0,
    'measuredAtMs': at,
    'ttlMs': 600000,
    'best': r,
    'regions': [r],
    'anchor': {...r, 'atMs': at},
  });
}

int? _storedAnchorAt(GravixRegionListStore store) {
  final m = json.decode(store.read(_stateKey)!) as Map<String, Object?>;
  return (m['anchor'] as Map?)?['atMs'] as int?;
}

/// A stored Gulf state: the main anchor on doh1 (home, audio-only), the video anchor on
/// [videoAnchor] since [age] ago. [fresh]: the answer itself is within its ttl.
String _videoAnchoredState(String videoAnchor, int rttMs, Duration age, {bool fresh = false}) {
  final now = DateTime.now();
  final at = now.subtract(age).millisecondsSinceEpoch;
  final measuredAt = (fresh ? now : now.subtract(const Duration(hours: 1))).millisecondsSinceEpoch;
  final home = {'region': 'doh1', 'url': 'wss://doh1.gravix.test', 'rttMs': 20};
  final v = {'region': videoAnchor, 'url': 'wss://$videoAnchor.gravix.test', 'rttMs': rttMs};
  return json.encode({
    'known': ['doh1', 'blr1', 'sgp1'],
    'cursor': 0,
    'measuredAtMs': measuredAt,
    'ttlMs': 600000,
    'best': home,
    'regions': [home, v],
    'anchor': {...home, 'atMs': measuredAt},
    'mediaAnchors': {
      'video': {...v, 'atMs': at},
    },
  });
}

Map<String, Object?>? _storedVideoAnchor(GravixRegionListStore store) {
  final m = json.decode(store.read(_stateKey)!) as Map<String, Object?>;
  return ((m['mediaAnchors'] as Map?)?['video'] as Map?)?.cast<String, Object?>();
}

void main() {
  final lines = <String>[];
  setUp(() {
    gravixClearRegionMeasurement();
    GravixRegionHomeGuard.restoreDefaults();
    lines.clear();
    GravixRegionLog.sink = lines.add;
  });
  tearDown(() {
    GravixRegionHomeGuard.restoreDefaults();
    GravixRegionLog.sink = null;
  });

  group('options', () {
    test('cap: max(300 ms, 3 x home est); floor 0 = off', () {
      expect(GravixRegionHomeGuard.rivalCapMs(null), 300);
      expect(GravixRegionHomeGuard.rivalCapMs(40), 300);
      expect(GravixRegionHomeGuard.rivalCapMs(150), 450);
      GravixRegionHomeGuard.rollbackTo0123();
      expect(GravixRegionHomeGuard.rivalCapMs(150), isNull);
      expect(GravixRegionHomeGuard.confirmWithoutAnchor, isFalse);
      expect(GravixRegionHomeGuard.everyPath, isFalse);
      expect(GravixRegionHomeGuard.awayAnchorLife, kGravixRegionAnchorLife);
      expect(GravixRegionHomeGuard.clearAwayAnchorOnHighRtt, isFalse);
      expect(GravixRegionHomeGuard.enabled, isTrue, reason: 'the 0.12.3 guard itself stays');
    });
  });

  group('hole 1: a home probe that never answers', () {
    test('pure: home failed, every rival above the cap -> no decision (fallback = home)', () {
      final samples = [_s('dac1', 'failed'), _s('blr1', 'ok', 95), _s('sgp1', 'ok', 900)];
      const warm = {
        'blr1': [95, 1400],
        'sgp1': [900, 1100],
      };
      expect(gravixSelectRegion(samples, home: 'dac1', warmMs: warm, rivalCapMs: 300), isNull);
      // 0.12.3 (no cap): the plain fastest on one lucky sample
      expect(gravixSelectRegion(samples, home: 'dac1', warmMs: warm)?.region, 'blr1');
    });

    test('pure: home failed, a rival under the cap -> that rival at once (home really down)', () {
      final sel = gravixSelectRegion(
        [_s('dac1', 'failed'), _s('blr1', 'ok', 95), _s('sgp1', 'ok', 900)],
        home: 'dac1',
        warmMs: const {
          'blr1': [95, 100],
          'sgp1': [900, 1100],
        },
        rivalCapMs: 300,
      );
      expect(sel?.region, 'blr1');
      expect(sel?.capped, ['sgp1']);
    });

    test('run: dac1 never answers on a weak link -> dac1 (the guess), not blr1; rollback -> blr1', () async {
      const rtt = <String, List<int?>?>{
        'dac1': null,
        'blr1': [510, 95, 1400],
        'sgp1': [600, 900, 1100],
      };
      final r = await _run(rtt, store: GravixMemoryRegionListStore());
      expect(r.best?.region, 'dac1');
      expect(r.best?.ok, isFalse);
      expect(r.homeHeld, isTrue);
      final entries = [
        for (final x in ['dac1', 'blr1', 'sgp1']) GravixRegionUrl(region: x, url: 'wss://$x.gravix.test'),
      ];
      expect(gravixPickRegionFor('wss://dac1.gravix.test', entries), isNull, reason: 'no measured pick');
      expect(lines.any((l) => l.contains('guard home=dac1 cap=300 capped=blr1,sgp1')), isTrue, reason: '$lines');

      gravixClearRegionMeasurement();
      GravixRegionHomeGuard.rollbackTo0123();
      expect((await _run(rtt, store: GravixMemoryRegionListStore())).best?.region, 'blr1');
    });

    test('run: dac1 never answers, rivals with ONE warm sample then a timeout -> dac1; rollback -> blr1', () async {
      for (final sgp in [
        <int?>[600, 900, 1100],
        <int?>[600, 200, null],
      ]) {
        gravixClearRegionMeasurement();
        final rtt = <String, List<int?>?>{
          'dac1': null,
          'blr1': [510, 95, null],
          'sgp1': sgp,
        };
        final r = await _run(rtt, store: GravixMemoryRegionListStore());
        expect(r.best?.region, 'dac1', reason: 'sgp1=$sgp');
        expect(r.best?.ok, isFalse);
        GravixRegionHomeGuard.rollbackTo0123();
        gravixClearRegionMeasurement();
        expect((await _run(rtt, store: GravixMemoryRegionListStore())).best?.region, 'blr1');
        GravixRegionHomeGuard.restoreDefaults();
      }
    });

    test('run: dac1 truly down, a clean rival -> moves at once (no added wait)', () async {
      final r = await _run({
        'dac1': null,
        'blr1': [510, 95, 100],
        'sgp1': [600, 120, 125],
      }, store: GravixMemoryRegionListStore());
      expect(r.best?.region, 'blr1');
    });
  });

  group('hole 2: no anchor, a rival wins at once', () {
    final samples = [_s('dac1', 'ok', 260), _s('blr1', 'ok', 95)];
    const warm = {
      'dac1': [260, 270],
      'blr1': [95, 101],
    };

    test('pure: first win holds home (confirming, a vote); the second switches', () {
      final first = gravixSelectRegion(samples, home: 'dac1', warmMs: warm, confirmWithoutAnchor: true);
      expect(first?.region, 'dac1');
      expect(first?.reason, GravixRegionSelectReason.confirming);
      expect(first?.challenger?.toJson(), {'region': 'blr1', 'wins': 1});
      final second = gravixSelectRegion(
        samples,
        home: 'dac1',
        warmMs: warm,
        confirmWithoutAnchor: true,
        challenger: first!.challenger,
      );
      expect(second?.region, 'blr1');
      expect(second?.reason, GravixRegionSelectReason.switched);
      // 0.12.3: at once
      expect(gravixSelectRegion(samples, home: 'dac1', warmMs: warm)?.region, 'blr1');
    });

    test('pure: home unmeasured, rival with evidence -> confirming on home (no number)', () {
      final sel = gravixSelectRegion(
        [_s('dac1', 'unmeasured'), _s('blr1', 'ok', 95)],
        home: 'dac1',
        anchorKnown: false,
        warmMs: const {
          'blr1': [95, 101],
        },
        confirmWithoutAnchor: true,
      );
      expect(sel?.region, 'dac1');
      expect(sel?.reason, GravixRegionSelectReason.confirming);
      expect(sel?.challenger?.region, 'blr1');
    });

    test('run: fresh install, a clean faster rival needs the confirm run; rollback = at once', () async {
      const rtt = <String, List<int?>?>{
        'dac1': [300, 260, 270],
        'blr1': [300, 95, 100],
        'sgp1': [300, 280, 290],
      };
      final store = GravixMemoryRegionListStore();
      final first = await _run(rtt, store: store);
      expect(first.best?.region, 'dac1');
      expect(first.selectReason, GravixRegionSelectReason.confirming, reason: 'the 20 s confirm timer keys on this');
      expect(first.challenger?.region, 'blr1');
      final second = await _run(rtt, store: store);
      expect(second.best?.region, 'blr1');
      expect(second.selectReason, GravixRegionSelectReason.switched);

      gravixClearRegionMeasurement();
      GravixRegionHomeGuard.rollbackTo0123();
      expect((await _run(rtt, store: GravixMemoryRegionListStore())).best?.region, 'blr1');
    });

    test('run: home unmeasured on the first run: home held, the vote survives to the confirm run', () async {
      final store = GravixMemoryRegionListStore();
      final first = await _run({
        'dac1': [420, null], // answered cold, then timed out (unmeasured, not failed)
        'blr1': [300, 95, 100],
        'sgp1': [300, 280, 290],
      }, store: store);
      expect(first.best?.region, 'dac1');
      expect(first.best?.ok, isFalse);
      expect(first.homeHeld, isTrue);
      expect(first.selectReason, GravixRegionSelectReason.confirming);
      final second = await _run({
        'dac1': [420, null], // answered cold, then timed out (unmeasured, not failed)
        'blr1': [300, 95, 100],
        'sgp1': [300, 280, 290],
      }, store: store);
      expect(second.best?.region, 'blr1');
      expect(second.selectReason, GravixRegionSelectReason.switched);
    });

    test('happy path: home fastest -> one run, no confirm', () async {
      final r = await _run({
        'dac1': [300, 40, 42],
        'blr1': [300, 90, 95],
        'sgp1': [300, 70, 75],
      }, store: GravixMemoryRegionListStore());
      expect(r.best?.region, 'dac1');
      expect(r.selectReason, GravixRegionSelectReason.fastest);
      expect(r.challenger, isNull);
    });

    test('cap: a rival beating a slow home on every sample but above the cap never counts', () {
      final samples = [_s('dac1', 'ok', 900), _s('blr1', 'ok', 400)];
      const warm = {
        'dac1': [900, 950],
        'blr1': [400, 420],
      };
      final sel = gravixSelectRegion(samples, home: 'dac1', warmMs: warm, rivalCapMs: 300, confirmWithoutAnchor: true);
      expect(sel?.region, 'dac1');
      expect(sel?.reason, GravixRegionSelectReason.homeHeld);
      expect(sel?.capped, ['blr1']);
      expect(
        gravixSelectRegion(samples, home: 'dac1', warmMs: warm)?.region,
        'blr1',
        reason: '0.12.3',
      );
    });
  });

  group('hole 3: the pick sticks as a 12 h anchor', () {
    test('an away anchor older than 1 h is dropped: home within the margin wins; rollback keeps blr1', () async {
      const rtt = <String, List<int?>?>{
        'dac1': [300, 60, 90],
        'blr1': [300, 50, 55],
        'sgp1': [300, 120, 125],
      };
      final store = GravixMemoryRegionListStore()
        ..write(_stateKey, _anchoredState('blr1', 50, const Duration(hours: 2)));
      final r = await _run(rtt, store: store);
      expect(r.best?.region, 'dac1');
      expect(lines.any((l) => l.contains('guard anchor=blr1 home=dac1 dropped cause=away-life(60m)')), isTrue);

      gravixClearRegionMeasurement();
      GravixRegionHomeGuard.rollbackTo0123();
      final old = GravixMemoryRegionListStore()..write(_stateKey, _anchoredState('blr1', 50, const Duration(hours: 2)));
      expect((await _run(rtt, store: old)).best?.region, 'blr1');
    });

    test('an expired away anchor that IS clearly faster comes back in one run (it keeps a vote)', () async {
      final store = GravixMemoryRegionListStore()
        ..write('gravix.regionState:$_regionsUrl:cellular', _anchoredState('fra1', 159, const Duration(hours: 2)));
      final r = await _run(
        {
          'doh1': [400, 215, 220],
          'fra1': [380, 159, 165],
        },
        shortlist: const ['doh1', 'fra1'],
        store: store,
      );
      expect(r.best?.region, 'fra1');
      expect(r.selectReason, GravixRegionSelectReason.switched);
    });

    test('an away anchor is not refreshed by each run (its life counts from when it became the anchor)', () async {
      final store = GravixMemoryRegionListStore()
        ..write(_stateKey, _anchoredState('blr1', 50, const Duration(minutes: 30)));
      final before = _storedAnchorAt(store);
      final r = await _run({
        'dac1': [300, 60, 90],
        'blr1': [300, 50, 55],
        'sgp1': [300, 120, 125],
      }, store: store);
      expect(r.best?.region, 'blr1');
      expect(_storedAnchorAt(store), before);

      gravixClearRegionMeasurement();
      GravixRegionHomeGuard.rollbackTo0123();
      final old = GravixMemoryRegionListStore()
        ..write(_stateKey, _anchoredState('blr1', 50, const Duration(minutes: 30)));
      await _run({
        'dac1': [300, 60, 90],
        'blr1': [300, 50, 55],
        'sgp1': [300, 120, 125],
      }, store: old);
      expect(_storedAnchorAt(old), greaterThan(before!), reason: '0.12.3 refreshes it');
    });

    test('pure: anchored away on a region above the cap, home answered faster -> home at once', () {
      final sel = gravixSelectRegion(
        [_s('dac1', 'ok', 200), _s('blr1', 'ok', 1500)],
        anchor: 'blr1',
        home: 'dac1',
        warmMs: const {
          'dac1': [200, 600],
          'blr1': [1500, 1600],
        },
        rivalCapMs: 300,
      );
      expect(sel?.region, 'dac1');
      expect(sel?.reason, GravixRegionSelectReason.homeHeld);
    });
  });

  group('hole 4: the guard on the per-media, video-probe and race paths', () {
    final gulf = {
      'regions': [
        _r('doh1', media: ['audio'], est: 20),
        _r('blr1', est: 100),
        _r('sgp1', est: 110),
        _r('dac1', est: 150),
        _r('fra1', est: 160),
      ],
      'shortlist': ['doh1', 'blr1', 'sgp1'],
    };
    const mediaRtt = <String, List<int?>?>{
      'doh1': [300, 20, 22],
      'blr1': [300, 120, 125],
      'sgp1': [300, 40, 1400], // one lucky sample
      'dac1': [300, 500, 520],
      'fra1': [300, 400, 420],
    };

    test('per-media: one lucky sgp1 sample does not take the video choice off blr1; rollback does', () async {
      final r = await _run(mediaRtt, body: gulf, store: GravixMemoryRegionListStore());
      expect(r.best?.region, 'doh1');
      expect(r.bestFor(GravixRoomMedia.video)?.region, 'blr1');
      await gravixVideoProbesDone();

      gravixClearRegionMeasurement();
      GravixRegionHomeGuard.rollbackTo0123();
      final old = await _run(mediaRtt, body: gulf, store: GravixMemoryRegionListStore());
      expect(old.bestFor(GravixRoomMedia.video)?.region, 'sgp1');
      await gravixVideoProbesDone();
    });

    test('per-media: video home with no number -> a video join does not take the lucky rival', () async {
      final r = await _run(
        {
          'doh1': [300, 20, 22],
          'blr1': [420, null], // the video home: answered cold, then timed out
          'sgp1': [300, 40, null], // one lucky warm sample
          'dac1': [300, 500, 520],
          'fra1': [300, 500, 520],
        },
        body: gulf,
        store: GravixMemoryRegionListStore(),
      );
      expect(r.mediaHomeHeld, contains(GravixRoomMedia.video));
      final creds = GravixJoinCredentials(
        token: 't',
        url: 'wss://doh1.gravix.test',
        regionEntries: const [],
        fetchedAt: DateTime.now(),
      );
      expect(gravixJoinUrl(creds, media: GravixRoomMedia.video).region, isNot('sgp1'), reason: '$lines');
      await gravixVideoProbesDone();
      expect(gravixJoinUrl(creds, media: GravixRoomMedia.video).region, isNot('sgp1'), reason: 'after the probe');
    });

    test('video probe: a lucky far video region above the cap does not win; rollback takes it', () async {
      const rtt = <String, List<int?>?>{
        'doh1': [300, 20, 22],
        'blr1': [300, 120, 125],
        'sgp1': [300, 130, 135],
        'dac1': [300, 60, 900], // background-probed, lucky then the real link
        'fra1': [300, 400, 420],
      };
      await _run(rtt, body: gulf, store: GravixMemoryRegionListStore());
      await gravixVideoProbesDone();
      expect(gravixRegionMeasurement()!.bestFor(GravixRoomMedia.video)?.region, 'blr1', reason: '$lines');

      gravixClearRegionMeasurement();
      GravixRegionHomeGuard.rollbackTo0123();
      await _run(rtt, body: gulf, store: GravixMemoryRegionListStore());
      await gravixVideoProbesDone();
      expect(gravixRegionMeasurement()!.bestFor(GravixRoomMedia.video)?.region, 'dac1');
    });

    test('video probe: the rebuilt held answer keeps homeHeld (no join on a lucky sample after it)', () async {
      final body = {
        'regions': [
          _r('dac1', est: 40),
          _r('doh1', media: ['audio'], est: 60),
          _r('blr1', est: 70),
          _r('sgp1', est: 90),
          _r('fra1', est: 160),
        ],
        'shortlist': ['dac1', 'doh1', 'blr1'],
      };
      final r = await _run(
        {
          'dac1': [420, null], // weak link: answered cold, then timed out
          'doh1': [300, 20, 22], // fastest, audio-only: triggers the video probe
          'blr1': [300, 95, 1400],
          'sgp1': [300, 500, 520],
          'fra1': [300, 500, 520],
        },
        body: body,
        store: GravixMemoryRegionListStore(),
      );
      expect(r.homeHeld, isTrue);
      await gravixVideoProbesDone();
      expect(lines.any((l) => l.contains('videoProbe measured=')), isTrue, reason: '$lines');
      expect(gravixRegionMeasurement()!.homeHeld, isTrue);
    });

    group('race (first responder)', () {
      final entries = [
        for (final x in ['dac1', 'blr1']) GravixRegionUrl(region: x, url: 'wss://$x.gravix.test'),
      ];
      GravixRegionRaceOutcome outcome(int blrMs, {bool dacFailed = false}) => GravixRegionRaceOutcome(
        results: [
          GravixRegionProbeResult(
            url: 'wss://blr1.gravix.test',
            elapsed: Duration(milliseconds: blrMs),
            ok: true,
          ),
          if (dacFailed)
            const GravixRegionProbeResult(
              url: 'wss://dac1.gravix.test',
              elapsed: Duration(milliseconds: 10),
              ok: false,
            ),
        ],
        elapsed: Duration(milliseconds: blrMs),
        winner: 'wss://blr1.gravix.test',
        fallbackReason: GravixRegionFallbackReason.none,
      );

      test('a winner above the cap -> home; under it, or home failed -> the winner', () {
        expect(
          gravixHomeGuardRace(outcome(900), entries, home: 'dac1', homeEstMs: 40, homeWarmOk: true).winner,
          'wss://dac1.gravix.test',
        );
        // Fable review 2026-12-05: home still in flight and no warm answer from it -> the winner
        expect(
          gravixHomeGuardRace(outcome(900), entries, home: 'dac1', homeEstMs: 40, homeWarmOk: false).winner,
          'wss://blr1.gravix.test',
        );
        expect(lines.any((l) => l.contains('kept-winner cause=home-unanswered')), isTrue);
        // without a fresh measurement there is no warm answer either
        expect(
          gravixHomeGuardRace(outcome(900), entries, home: 'dac1', homeEstMs: 40).winner,
          'wss://blr1.gravix.test',
        );
        expect(
          gravixHomeGuardRace(outcome(150), entries, home: 'dac1', homeEstMs: 40).winner,
          'wss://blr1.gravix.test',
        );
        expect(
          gravixHomeGuardRace(outcome(900, dacFailed: true), entries, home: 'dac1', homeEstMs: 40).winner,
          'wss://blr1.gravix.test',
        );
        GravixRegionHomeGuard.rollbackTo0123();
        expect(
          gravixHomeGuardRace(outcome(900), entries, home: 'dac1', homeEstMs: 40).winner,
          'wss://blr1.gravix.test',
        );
      });

      test('full reconnect: a guard-chosen home with no answer of its own is undone', () {
        final guarded = gravixHomeGuardRace(outcome(900), entries, home: 'dac1', homeEstMs: 40, homeWarmOk: true);
        expect(guarded.winner, 'wss://dac1.gravix.test');
        expect(gravixRestartUndoUnansweredHome(guarded).winner, 'wss://blr1.gravix.test');
        // a winner that answered is left alone
        final plain = outcome(150);
        expect(identical(gravixRestartUndoUnansweredHome(plain), plain), isTrue);
      });

      test('raceEntries applies it with the last directory home', () async {
        gravixNoteRegionDirectory(entries, shortlist: const ['dac1', 'blr1']);
        final never = Completer<void>();
        final prober = GravixRegionProber(
          probe: (url) => url.contains('blr1') ? Future.delayed(const Duration(milliseconds: 400)) : never.future,
          timeout: const Duration(seconds: 2),
        );
        // home black-holed and never measured warm: the guard keeps the answering winner
        final o = await prober.raceEntries(entries);
        expect(o.winner, 'wss://blr1.gravix.test');
        expect(lines.any((l) => l.contains('race winner=blr1') && l.contains('cause=home-unanswered')), isTrue);
      });
    });
  });

  group('hole 5: in-call high RTT on an away region', () {
    test('watch: fires once after 30 s above 800 ms; a dip resets; a missing sample does not', () {
      final w = GravixAwayRttWatch(limitMs: 800, forMs: 30000);
      expect(w.feed(1500, 0), isFalse);
      expect(w.feed(1500, 20000), isFalse);
      expect(w.feed(300, 25000), isFalse, reason: 'a dip resets');
      expect(w.feed(1500, 30000), isFalse);
      expect(w.feed(null, 45000), isFalse);
      expect(w.feed(1500, 60000), isTrue);
      expect(w.feed(1500, 90000), isFalse, reason: 'once');
    });

    test('clear: the away anchor and the held answer go; the next run decides home', () async {
      final store = GravixMemoryRegionListStore()
        ..write(_stateKey, _anchoredState('blr1', 50, const Duration(minutes: 10)));
      const rtt = <String, List<int?>?>{
        'dac1': [300, 60, 90],
        'blr1': [300, 50, 55],
        'sgp1': [300, 120, 125],
      };
      expect((await _run(rtt, store: store)).best?.region, 'blr1', reason: 'anchored, kept');
      expect(gravixClearAwayAnchor('blr1'), isTrue);
      expect(gravixRegionMeasurement()?.best?.region, isNot('blr1'));
      expect(lines.any((l) => l.contains('guard clear anchor=blr1 home=dac1 cause=in-call-rtt')), isTrue);
      expect((await _run(rtt, store: store)).best?.region, 'dac1');
      expect(gravixClearAwayAnchor('dac1'), isFalse, reason: 'never home');
    });
  });

  // 0.12.5: the per-media anchors (the doh1 audio / video split) kept the 12 h life, were
  // refreshed by every run and were not cleared by the in-call watch (0.12.4's known gap).
  group('per-media anchors: the away life and the in-call clear', () {
    final gulf = {
      'regions': [
        _r('doh1', media: ['audio'], est: 20),
        _r('blr1', est: 100),
        _r('sgp1', est: 110),
        _r('dac1', est: 150),
        _r('fra1', est: 160),
      ],
      'shortlist': ['doh1', 'blr1', 'sgp1'],
    };
    // blr1 (the video home) is not within the keep margin of sgp1 on every sample, so a live
    // sgp1 anchor is kept; sgp1 is not clearly faster either, so without it blr1 is held.
    const rtt = <String, List<int?>?>{
      'doh1': [300, 20, 22],
      'blr1': [300, 120, 160],
      'sgp1': [300, 110, 115],
      'dac1': [300, 500, 520],
      'fra1': [300, 400, 420],
    };
    const v = GravixRoomMedia.video;
    GravixRegionListStore seeded(Duration age, {String anchor = 'sgp1', bool fresh = false}) =>
        GravixMemoryRegionListStore()..write(_stateKey, _videoAnchoredState(anchor, 110, age, fresh: fresh));

    test('an away video anchor older than 1 h is dropped: the video home is held; rollback keeps sgp1', () async {
      final store = seeded(const Duration(hours: 2));
      final r = await _run(rtt, body: gulf, store: store);
      expect(r.best?.region, 'doh1');
      expect(r.bestFor(v)?.region, 'blr1', reason: '$lines');
      expect(
        lines.any((l) => l.contains('guard media=video anchor=sgp1 home=blr1 dropped cause=away-life(60m)')),
        isTrue,
        reason: '$lines',
      );
      await gravixVideoProbesDone();
      expect(gravixRegionMeasurement()!.bestFor(v)?.region, 'blr1', reason: 'after the probe');
      expect(_storedVideoAnchor(store)?['region'], 'blr1');

      // each rollback on its own, then all of them
      for (final rollback in <void Function()>[
        () => GravixRegionHomeGuard.awayAnchorLife = kGravixRegionAnchorLife,
        () => GravixRegionHomeGuard.everyPath = false,
        GravixRegionHomeGuard.rollbackTo0123,
      ]) {
        gravixClearRegionMeasurement();
        GravixRegionHomeGuard.restoreDefaults();
        rollback();
        final old = await _run(rtt, body: gulf, store: seeded(const Duration(hours: 2)));
        expect(old.bestFor(v)?.region, 'sgp1');
        await gravixVideoProbesDone();
        expect(gravixRegionMeasurement()!.bestFor(v)?.region, 'sgp1');
      }
    });

    test('an expired away video anchor that IS clearly faster comes back in one run (it keeps a vote)', () async {
      final r = await _run(
        {
          ...rtt,
          'sgp1': [300, 40, 45],
        },
        body: gulf,
        store: seeded(const Duration(hours: 2)),
      );
      expect(r.bestFor(v)?.region, 'sgp1', reason: '$lines');
      expect(r.mediaSelectReason[v], GravixRegionSelectReason.switched);
      await gravixVideoProbesDone();
    });

    test('an away video anchor is not refreshed by a run, nor by the video probe after it', () async {
      final store = seeded(const Duration(minutes: 30));
      final before = _storedVideoAnchor(store)!['atMs'] as int;
      final r = await _run(rtt, body: gulf, store: store);
      expect(r.bestFor(v)?.region, 'sgp1', reason: 'within its life: kept');
      expect(_storedVideoAnchor(store)?['atMs'], before);
      await gravixVideoProbesDone();
      expect(lines.any((l) => l.contains('videoProbe measured=')), isTrue, reason: '$lines');
      expect(_storedVideoAnchor(store)?['region'], 'sgp1');
      expect(_storedVideoAnchor(store)?['atMs'], before, reason: 'the probe');

      gravixClearRegionMeasurement();
      GravixRegionHomeGuard.awayAnchorLife = kGravixRegionAnchorLife;
      final old = seeded(const Duration(minutes: 30));
      await _run(rtt, body: gulf, store: old);
      await gravixVideoProbesDone();
      expect(_storedVideoAnchor(old)!['atMs'] as int, greaterThan(before), reason: '0.12.4 refreshes it');
    });

    test('an anchor on the video home keeps the 12 h life and is refreshed', () async {
      final store = seeded(const Duration(hours: 2), anchor: 'blr1');
      final before = _storedVideoAnchor(store)!['atMs'] as int;
      final r = await _run(rtt, body: gulf, store: store);
      expect(r.bestFor(v)?.region, 'blr1');
      expect(r.mediaSelectReason[v], GravixRegionSelectReason.kept, reason: '$lines');
      expect(lines.any((l) => l.contains('guard media=video')), isFalse);
      expect(_storedVideoAnchor(store)!['atMs'] as int, greaterThan(before));
      await gravixVideoProbesDone();
    });

    test('a fresh stored answer does not bring an expired away video anchor back before the run ends', () async {
      final store = seeded(const Duration(hours: 2), fresh: true);
      String? duringRun = 'unset';
      final table = _table(rtt);
      await gravixMeasureRegions(
        regionsUrl: _regionsUrl,
        fetchDirectory: (_) async =>
            GravixRegionDirectory.fromJson(json.decode(json.encode(gulf)) as Map<String, Object?>),
        sampler: (r) {
          if (duringRun == 'unset') duringRun = gravixRegionMeasurement()?.bestByMedia[v]?.region;
          return table(r);
        },
        store: store,
        budget: const Duration(seconds: 10),
        networkType: _cellular,
      );
      expect(duringRun, isNull);
      await gravixVideoProbesDone();
    });

    test(
      'in-call clear: the away video anchor goes, the main anchor stays; the next run holds the video home',
      () async {
        final store = seeded(const Duration(minutes: 20));
        expect(
          (await _run(rtt, body: gulf, store: store)).bestFor(v)?.region,
          'sgp1',
          reason: 'anchored, kept',
        );
        await gravixVideoProbesDone();
        expect(gravixClearAwayAnchor('sgp1'), isTrue);
        expect(
          lines.any(
            (l) => l.contains('guard clear anchor=sgp1 home=doh1 cause=in-call-rtt') && l.contains('media=video'),
          ),
          isTrue,
          reason: '$lines',
        );
        expect(_storedVideoAnchor(store), isNull);
        final held = gravixRegionMeasurement();
        expect(held?.best?.region, 'doh1', reason: 'the main answer is not on sgp1: kept');
        expect(held?.bestByMedia[v], isNull);
        final creds = GravixJoinCredentials(
          token: 't',
          url: 'wss://doh1.gravix.test',
          regionEntries: const [],
          fetchedAt: DateTime.now(),
        );
        expect(gravixJoinUrl(creds, media: v).region, isNot('sgp1'), reason: 'a join before the next run');
        final next = await _run(rtt, body: gulf, store: store);
        expect(next.best?.region, 'doh1');
        expect(next.bestFor(v)?.region, 'blr1', reason: '$lines');
        await gravixVideoProbesDone();
        expect(_storedVideoAnchor(store)?['region'], 'blr1');
      },
    );

    test('in-call clear while a run is in flight: the anchor that run writes back is not used', () async {
      final store = seeded(const Duration(minutes: 20));
      expect((await _run(rtt, body: gulf, store: store)).bestFor(v)?.region, 'sgp1');
      await gravixVideoProbesDone();
      final gate = Completer<void>();
      final table = _table(rtt);
      final inFlight = gravixMeasureRegions(
        regionsUrl: _regionsUrl,
        fetchDirectory: (_) async =>
            GravixRegionDirectory.fromJson(json.decode(json.encode(gulf)) as Map<String, Object?>),
        sampler: (r) async {
          await gate.future;
          return table(r);
        },
        store: store,
        budget: const Duration(seconds: 10),
        networkType: _cellular,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(gravixClearAwayAnchor('sgp1'), isTrue);
      gate.complete();
      await inFlight;
      await gravixVideoProbesDone();
      expect(_storedVideoAnchor(store)?['region'], 'sgp1', reason: 'the run in flight wrote it back');
      lines.clear();
      final next = await _run(rtt, body: gulf, store: store);
      expect(next.bestFor(v)?.region, 'blr1', reason: '$lines');
      expect(
        lines.any((l) => l.contains('guard media=video anchor=sgp1 home=blr1 dropped cause=in-call-rtt')),
        isTrue,
        reason: '$lines',
      );
      await gravixVideoProbesDone();
    });

    test('in-call clear, rollback (everyPath = false): the video anchor is kept, as in 0.12.4', () async {
      GravixRegionHomeGuard.everyPath = false;
      final store = seeded(const Duration(minutes: 20));
      expect((await _run(rtt, body: gulf, store: store)).bestFor(v)?.region, 'sgp1');
      await gravixVideoProbesDone();
      expect(gravixClearAwayAnchor('sgp1'), isTrue);
      expect(_storedVideoAnchor(store)?['region'], 'sgp1');
      expect(gravixRegionMeasurement()?.bestByMedia[v]?.region, 'sgp1');
      expect((await _run(rtt, body: gulf, store: store)).bestFor(v)?.region, 'sgp1');
      await gravixVideoProbesDone();
    });

    test('in-call clear on the video home leaves the video anchor alone', () async {
      final store = seeded(const Duration(minutes: 20), anchor: 'blr1');
      expect((await _run(rtt, body: gulf, store: store)).bestFor(v)?.region, 'blr1');
      await gravixVideoProbesDone();
      expect(gravixClearAwayAnchor('blr1'), isTrue, reason: 'not the main home: the main clear still runs');
      expect(_storedVideoAnchor(store)?['region'], 'blr1');
      expect(gravixRegionMeasurement()?.bestByMedia[v]?.region, 'blr1');
    });
  });

  group('hole 6: the region report', () {
    test('home, anchor and home_held are reported', () async {
      final r = await _run({
        'dac1': [300, 260, 310],
        'blr1': [300, 95, 1400],
        'sgp1': [300, 900, 1100],
      }, store: GravixMemoryRegionListStore());
      final report = gravixRegionsMeasuredReport(r)!;
      expect(report['home'], 'dac1');
      expect(report['home_held'], isFalse);
      expect(report['select_reason'], 'homeHeld');
      expect(report.containsKey('anchor'), isFalse, reason: 'no anchor on a first run');
    });
  });
}

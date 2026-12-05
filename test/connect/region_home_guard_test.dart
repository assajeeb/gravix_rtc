// Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE.
//
// 2026-11-26 (field data): about 52 of ~4,000 Bangladesh sessions a day
// joined blr1 instead of dac1, and those users then sat at 1.5-7 s server RTT (slowest
// 10 %: GP 222 vs 2,046 ms, Robi 156 vs 7,339 ms). On a weak mobile link the start-up
// measurement compares the MINIMUM of two warm samples: one lucky blr1 sample beat a
// congested dac1 moment, and with no anchor yet on that network the plain fastest won.
//
// Home guard: leaving the nearest region (the gateway's shortlist[0]) needs real
// evidence -- the home probe failed, or the rival is clearly faster on REPEATED samples
// (every warm sample beats home's best by the keep margin). One sample is never enough.
// Rollback: GravixRegionHomeGuard.enabled = false.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_shortlist.dart';

const _regionsUrl = 'https://gw.example.test/v1/regions';

Future<String?> _cellular() async => 'cellular';

/// Samples from a table: rtt[region][i] (last value repeats); null list = the region
/// never answers (failed); a null value = that one request gets no answer.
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

GravixRegionDirectoryFetcher _serve(List<String> shortlist) =>
    (_) async => GravixRegionDirectory.fromJson(
      json.decode(
        json.encode({
          'regions': [
            for (final r in ['dac1', 'blr1', 'sgp1', 'doh1', 'fra1']) {'region': r, 'url': 'wss://$r.gravix.test'},
          ],
          'shortlist': shortlist,
        }),
      ),
    );

Future<GravixRegionMeasurementResult> _run(
  Map<String, List<int?>?> rtt, {
  List<String> shortlist = const ['dac1', 'blr1', 'sgp1'],
  GravixRegionListStore? store,
}) => gravixMeasureRegions(
  regionsUrl: _regionsUrl,
  fetchDirectory: _serve(shortlist),
  sampler: _table(rtt),
  store: store ?? GravixMemoryRegionListStore(),
  budget: const Duration(seconds: 10),
  networkType: _cellular,
);

void main() {
  setUp(() {
    gravixClearRegionMeasurement();
    GravixRegionHomeGuard.restoreDefaults();
  });
  tearDown(GravixRegionHomeGuard.restoreDefaults);

  // samples: [cold, warm, warm]
  const bdWeakLink = <String, List<int>?>{
    'dac1': [420, 260, 310], // congested moment on the nearest region
    'blr1': [510, 95, 1400], // ONE lucky sample, then the real link
    'sgp1': [600, 900, 1100],
  };

  group('measurement run (scripted sampler)', () {
    test('BD weak link: one lucky blr1 sample does not move the user off dac1', () async {
      final r = await _run(bdWeakLink);
      expect(r.best?.region, 'dac1');
      expect(r.selectReason, GravixRegionSelectReason.homeHeld);
      // the lucky sample is still reported as measured (the map learns from it)
      expect(r.regions.firstWhere((m) => m.region == 'blr1').rttMs, 95);
    });

    test('BD weak link, rival with one warm sample, then no answer: still dac1', () async {
      // blr1 answers once warm, then its next request times out: one warm sample only
      final r = await _run({
        'dac1': [420, 260, 310],
        'blr1': [510, 95, null],
        'sgp1': [600, 900, 1100],
      });
      expect(r.best?.region, 'dac1');
    });

    test('dac1 answers its cold request, then times out (weak link, not down): still dac1', () async {
      final r = await _run({
        'dac1': [420, null],
        'blr1': [510, 95, 1400],
        'sgp1': [600, 900, 1100],
      });
      expect(r.best?.region, 'dac1');
      expect(r.best?.ok, isFalse, reason: 'the gateway guess (shortlist[0]), not a measured pick');
      // the join lookup must not take blr1's lucky sample either (review 2026-11-30)
      final entries = [
        for (final x in ['dac1', 'blr1', 'sgp1']) GravixRegionUrl(region: x, url: 'wss://$x.gravix.test'),
      ];
      expect(gravixPickRegion('wss://dac1.gravix.test', entries)?.entry.region, isNot('blr1'));
      expect(gravixPickRegionFor('wss://dac1.gravix.test', entries), isNull);
    });

    test('dac1 truly down: moves at once', () async {
      final r = await _run({
        'dac1': null,
        'blr1': [510, 95, 100],
        'sgp1': [600, 120, 125],
      });
      expect(r.best?.region, 'blr1');
      expect(r.regions.firstWhere((m) => m.region == 'dac1').state, GravixRegionMeasurementStatus.failed);
    });

    test('a genuinely faster far region on every sample still wins (Saudi: doh1 nearest, fra1 faster)', () async {
      // 0.12.4: with no anchor the first run holds home and votes; the confirm run moves
      final store = GravixMemoryRegionListStore();
      final rtt = <String, List<int?>?>{
        'doh1': [400, 215, 220],
        'fra1': [380, 159, 165],
      };
      final first = await _run(rtt, shortlist: const ['doh1', 'fra1'], store: store);
      expect(first.best?.region, 'doh1');
      expect(first.selectReason, GravixRegionSelectReason.confirming);
      final r = await _run(rtt, shortlist: const ['doh1', 'fra1'], store: store);
      expect(r.best?.region, 'fra1');
      expect(r.selectReason, GravixRegionSelectReason.switched);
    });

    test('anchored on dac1: a lucky rival gets no vote either', () async {
      final store = GravixMemoryRegionListStore();
      final first = await _run({
        'dac1': [300, 40, 42],
        'blr1': [320, 90, 95],
        'sgp1': [330, 70, 75],
      }, store: store);
      expect(first.best?.region, 'dac1');
      for (var i = 0; i < 2; i++) {
        final r = await _run(bdWeakLink, store: store);
        expect(r.best?.region, 'dac1', reason: 'run ${i + 2}');
        expect(r.challenger, isNull, reason: 'no vote from a one-sample lead');
      }
    });

    test('the two shared-fixture cases the guard changes: a lead within the margin keeps home', () async {
      // region_shortlist_cases.json "shortlist of 3 out of 50": r07 (shortlist[0]) 90/95 vs
      // r03 60/62 -- 28 ms at worst, under max(30 ms, 20 %) of 90: the guard keeps r07.
      final a = await gravixMeasureRegions(
        regionUrls: [
          for (final r in ['r07', 'r03', 'r21']) GravixRegionUrl(region: r, url: 'wss://$r.gravix.test'),
        ],
        shortlist: const ['r07', 'r03', 'r21'],
        sampler: _table({
          'r07': [300, 90, 95],
          'r03': [250, 60, 62],
          'r21': [400, 150, 140],
        }),
        store: GravixMemoryRegionListStore(),
        budget: const Duration(seconds: 10),
        networkType: _cellular,
      );
      expect(a.best?.region, 'r07');
      expect(a.selectReason, GravixRegionSelectReason.homeHeld);
    });

    test('a user already anchored on blr1 by a lucky sample goes back to dac1', () async {
      final store = GravixMemoryRegionListStore();
      GravixRegionHomeGuard.enabled = false;
      expect((await _run(bdWeakLink, store: store)).best?.region, 'blr1', reason: 'the old rule anchors blr1');
      GravixRegionHomeGuard.enabled = true;
      // dac1 45 ms vs the blr1 anchor 70 ms: under the 30 ms margin, the old rule kept blr1 forever
      final r = await _run({
        'dac1': [300, 45, 47],
        'blr1': [320, 70, 72],
        'sgp1': [330, 90, 95],
      }, store: store);
      expect(r.best?.region, 'dac1');
      expect(r.selectReason, GravixRegionSelectReason.homeHeld);
    });

    test('anchored on a far region that IS clearly faster: it stays', () async {
      final store = GravixMemoryRegionListStore();
      final rtt = <String, List<int?>?>{
        'doh1': [400, 215, 220],
        'fra1': [380, 159, 165],
      };
      await _run(rtt, shortlist: const ['doh1', 'fra1'], store: store); // 0.12.4: the vote
      expect((await _run(rtt, shortlist: const ['doh1', 'fra1'], store: store)).best?.region, 'fra1');
      final r = await _run(rtt, shortlist: const ['doh1', 'fra1'], store: store);
      expect(r.best?.region, 'fra1');
      expect(r.selectReason, isNot(GravixRegionSelectReason.homeHeld));
    });

    test('rollback flag off: the old rule (plain fastest) moves to blr1', () async {
      GravixRegionHomeGuard.enabled = false;
      final r = await _run(bdWeakLink);
      expect(r.best?.region, 'blr1');
    });
  });

  group('gravixSelectRegion home (pure)', () {
    GravixRegionSample s(String region, String status, [int? rtt]) =>
        GravixRegionSample(region: region, status: status, rttMs: rtt);

    test('no home: exactly the old rules (shared fixture semantics)', () {
      final sel = gravixSelectRegion([s('dac1', 'ok', 260), s('blr1', 'ok', 95)]);
      expect(sel?.region, 'blr1');
      expect(sel?.reason, GravixRegionSelectReason.fastest);
    });

    test('home kept when the rival lead rests on one sample', () {
      final sel = gravixSelectRegion(
        [s('dac1', 'ok', 260), s('blr1', 'ok', 95)],
        home: 'dac1',
        warmMs: const {
          'dac1': [260, 310],
          'blr1': [95],
        },
      );
      expect(sel?.region, 'dac1');
      expect(sel?.reason, GravixRegionSelectReason.homeHeld);
    });

    test('home failed: the fastest at once', () {
      final sel = gravixSelectRegion(
        [s('dac1', 'failed'), s('blr1', 'ok', 95)],
        home: 'dac1',
        warmMs: const {
          'blr1': [95],
        },
      );
      expect(sel?.region, 'blr1');
    });

    test('home unmeasured, no anchor, rival on one sample: no decision (the gateway guess = home)', () {
      final sel = gravixSelectRegion(
        [s('dac1', 'unmeasured'), s('blr1', 'ok', 95)],
        home: 'dac1',
        anchorKnown: false,
        warmMs: const {
          'blr1': [95],
        },
      );
      expect(sel, isNull);
    });

    test('home unmeasured, rival answered twice within the budget: the rival', () {
      final sel = gravixSelectRegion(
        [s('dac1', 'unmeasured'), s('blr1', 'ok', 95)],
        home: 'dac1',
        anchorKnown: false,
        warmMs: const {
          'blr1': [95, 101],
        },
      );
      expect(sel?.region, 'blr1');
    });

    test('anchored elsewhere, home no better on repeated samples: the old rules', () {
      final sel = gravixSelectRegion(
        [s('dac1', 'ok', 40), s('blr1', 'ok', 95)],
        anchor: 'blr1',
        home: 'dac1',
        warmMs: const {
          'dac1': [40, 160], // one good sample only
          'blr1': [95, 99],
        },
      );
      expect(sel?.reason, GravixRegionSelectReason.confirming);
    });

    test('anchored elsewhere, home no worse on every sample: home at once', () {
      final sel = gravixSelectRegion(
        [s('dac1', 'ok', 40), s('blr1', 'ok', 95)],
        anchor: 'blr1',
        home: 'dac1',
        warmMs: const {
          'dac1': [40, 44],
          'blr1': [95, 99],
        },
      );
      expect(sel?.region, 'dac1');
      expect(sel?.reason, GravixRegionSelectReason.homeHeld);
    });

    test('anchored on fra1 (really faster), one lucky doh1 sample: stays fra1', () {
      final sel = gravixSelectRegion(
        [s('doh1', 'ok', 150), s('fra1', 'ok', 159)],
        anchor: 'fra1',
        home: 'doh1',
        warmMs: const {
          'doh1': [150, 230],
          'fra1': [159, 165],
        },
      );
      expect(sel?.region, 'fra1');
    });
  });
}

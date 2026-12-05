// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.12.5 (GravixFirstJoin.directorySnapshot): the first measurement run of an install
// samples the compiled-in snapshot's regions while the /v1/regions fetch is out.
// Field 2026-12-05 (Redmi, LTE, fresh install): the fetch took 425 ms and the samples
// started only after it. The live directory still decides everything.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_sampler_isolate.dart';
import 'package:gravix_rtc/src/connect/gravix_region_selection.dart';
import 'package:gravix_rtc/src/connect/gravix_region_shortlist.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';

const dac = GravixRegionUrl(region: 'dac1', url: 'wss://dac1.example.test');
const sgp = GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1.example.test');
const blr = GravixRegionUrl(region: 'blr1', url: 'wss://blr1.example.test');
const gone = GravixRegionUrl(region: 'old1', url: 'wss://old1.example.test');
const doh = GravixRegionUrl(region: 'doh1', url: 'wss://doh1.example.test', media: ['audio']);

const regionsUrl = 'https://console.example.test/v1/regions';

GravixRegionDirectory live({List<GravixRegionUrl> regions = const [dac, sgp, blr], List<String>? shortlist}) =>
    GravixRegionDirectory.fromJson({
      'regions': [
        for (final r in regions) {'region': r.region, 'url': r.url, if (r.media != null) 'media': r.media},
      ],
      'shortlist': shortlist ?? [for (final r in regions) r.region],
    });

void main() {
  final lines = <String>[];
  setUp(() {
    gravixClearRegionMeasurement();
    GravixFirstJoin.restoreDefaults();
    GravixRegionHomeGuard.restoreDefaults();
    lines.clear();
    GravixRegionLog.sink = lines.add;
    gravixRegionSnapshotOverride = (_) => const [dac, sgp, blr, gone];
  });
  tearDown(() {
    GravixRegionLog.sink = null;
    gravixRegionSnapshotOverride = null;
    GravixFirstJoin.restoreDefaults();
  });
  String log() => lines.join('\n');

  group('the compiled-in snapshot', () {
    final fixture =
        json.decode(File('test/fixtures/regions_directory_live.json').readAsStringSync()) as Map<String, dynamic>;
    final liveRegions = {
      for (final r in (fixture['regions'] as List).cast<Map<String, dynamic>>()) r['region'] as String: r,
    };

    test('every snapshot region is a live one, with the live url and media', () {
      for (final r in kGravixRegionSnapshot) {
        final l = liveRegions[r.region];
        expect(l, isNotNull, reason: '${r.region} is not in the live directory: remove it from the snapshot');
        expect(r.url, l!['url'], reason: '${r.region}: the live url changed');
        expect(r.probeUrl, l['probe_url'], reason: '${r.region}: the live probe_url changed');
        expect(r.media, l['media'], reason: '${r.region}: the live media flags changed');
      }
    });

    test('it has not drifted badly: at least half of the live regions, and no more than 2 missing', () {
      final have = {for (final r in kGravixRegionSnapshot) r.region};
      final missing = liveRegions.keys.where((r) => !have.contains(r)).toList();
      expect(
        missing.length,
        lessThanOrEqualTo(2),
        reason: 'live regions the snapshot lacks: $missing (see gravix_region_snapshot.dart: REFRESH)',
      );
      expect(have.length * 2, greaterThanOrEqualTo(liveRegions.length));
    });

    test('fleet hosts only, none retired, no duplicate; only for the Gravix console', () {
      final seen = <String>{};
      for (final r in kGravixRegionSnapshot) {
        expect(gravixIsFleetHost(r.url), isTrue, reason: r.url);
        expect(RetiredServerException.retiredHostOf(r.url), isNull, reason: r.url);
        expect(seen.add(r.region), isTrue, reason: 'duplicate ${r.region}');
        expect(r.estRttMs, isNull, reason: 'an estimate is per caller: never in the snapshot');
      }
      gravixRegionSnapshotOverride = null;
      expect(gravixRegionSnapshotFor(kGravixDefaultRegionsUrl), same(kGravixRegionSnapshot));
      expect(gravixRegionSnapshotFor('https://regions.my-app.example/v1/regions'), isNull);
      expect(gravixRegionSnapshotFor('https://$kGravixDomain.evil.example/v1/regions'), isNull);
    });
  });

  /// One run: the fetch answers after [fetch]; every sample takes [sample].
  Future<({GravixRegionMeasurementResult result, int ms, Map<String, int> calls, int? firstSampleMs, int fetchedMs})>
  run({
    GravixRegionListStore? store,
    Duration fetch = const Duration(milliseconds: 200),
    Duration sample = const Duration(milliseconds: 50),
    GravixRegionDirectory? directory,
    bool fetchFails = false,
  }) async {
    final watch = Stopwatch()..start();
    final calls = <String, int>{};
    int? first;
    var fetched = 0;
    final result = await gravixMeasureRegions(
      regionsUrl: regionsUrl,
      fetchDirectory: (_) async {
        await Future<void>.delayed(fetch);
        fetched = watch.elapsedMilliseconds;
        if (fetchFails) throw const SocketException('down');
        return directory ?? live();
      },
      sampler: (r) async {
        first ??= watch.elapsedMilliseconds;
        calls[r.region] = (calls[r.region] ?? 0) + 1;
        await Future<void>.delayed(sample);
        return Duration(milliseconds: const {'dac1': 40, 'sgp1': 90, 'blr1': 110, 'old1': 5, 'doh1': 20}[r.region]!);
      },
      store: store ?? GravixMemoryRegionListStore(),
      networkType: () async => 'cellular',
      networkKey: () async => 'cellular',
    );
    return (result: result, ms: watch.elapsedMilliseconds, calls: calls, firstSampleMs: first, fetchedMs: fetched);
  }

  group('the first run of an install', () {
    test('samples start before the directory arrives; the run ends sooner', () async {
      final on = await run();
      expect(on.firstSampleMs, lessThan(on.fetchedMs), reason: log());
      expect(on.result.best?.region, 'dac1');
      expect(on.result.best?.ok, isTrue);
      expect(log(), contains('[GravixRegion] snapshot sampling dac1,sgp1,blr1,old1 before the directory'));
      expect(log(), contains('[GravixRegion] snapshot used regions='));
      expect(log(), contains('via=early-main'), reason: 'the early path was taken');
      for (final r in const ['dac1', 'sgp1', 'blr1']) {
        expect(on.calls[r], lessThanOrEqualTo(kGravixMeasureSamples), reason: '$r is not sampled twice over');
      }

      gravixClearRegionMeasurement();
      lines.clear();
      GravixFirstJoin.directorySnapshot = false;
      final off = await run();
      expect(off.firstSampleMs, greaterThanOrEqualTo(off.fetchedMs), reason: 'rollback: the fetch first');
      expect(log(), isNot(contains('snapshot')));
      expect(log(), contains('via=main'));
      expect(off.result.best?.region, 'dac1');
      // fetch 200 ms, 2-3 samples of 50 ms: the rollback pays them one after the other
      expect(on.ms, lessThan(off.ms - 60), reason: 'on=${on.ms} ms off=${off.ms} ms');
    });

    test('the live directory wins: a snapshot region it does not list adds nothing', () async {
      final store = GravixMemoryRegionListStore();
      final r = await run(store: store);
      expect(r.result.regions.map((m) => m.region), isNot(contains('old1')));
      expect(r.result.best?.region, 'dac1', reason: 'old1 answered in 5 ms and still is not a candidate');
      expect(gravixLastRegionDirectory().map((e) => e.region), ['dac1', 'sgp1', 'blr1']);
      final saved = store.read('gravix.regions:$regionsUrl');
      expect(saved, isNotNull, reason: 'the live directory is persisted');
      expect(saved, isNot(contains('old1')));
      // its url still counts as a production url: a token naming it gets the SDK's pick
      // (a region of the live directory), with that url only as the last fallback
      expect(gravixIsFleetUrl(gone.url), isTrue);
      expect(gravixMeasuredCandidates(gone.url).map((m) => m.region), isNot(contains('old1')));
    });

    test('a live region with another url than the snapshot: sampled after the directory, as before', () async {
      const moved = GravixRegionUrl(region: 'sgp1', url: 'wss://sgp1-new.example.test');
      final r = await run(directory: live(regions: const [dac, moved, blr]));
      expect(r.result.regions.firstWhere((m) => m.region == 'sgp1').url, moved.url);
      expect(r.result.regions.firstWhere((m) => m.region == 'sgp1').ok, isTrue);
      expect(log(), contains('not-in-snapshot=sgp1'));
    });

    test('a live region the snapshot lacks (doh1, audio-only) is still measured, with its media flag', () async {
      final r = await run(
        directory: live(regions: const [doh, dac, sgp], shortlist: ['doh1', 'dac1', 'sgp1']),
      );
      expect(r.result.regions.map((m) => m.region), containsAll(['doh1', 'dac1', 'sgp1']));
      expect(r.result.regions.firstWhere((m) => m.region == 'doh1').ok, isTrue);
      expect(log(), contains('not-in-snapshot=doh1'));
      expect(log(), contains('directory media-limited doh1(audio)'));
      expect(r.result.bestFor(GravixRoomMedia.video)?.region, isNot('doh1'));
    });

    test('no planned region in the snapshot: dropped, the run as before', () async {
      gravixRegionSnapshotOverride = (_) => const [gone];
      final r = await run();
      expect(r.result.best?.region, 'dac1');
      expect(log(), contains('snapshot dropped cause=no-planned-region-in-snapshot'));
      expect(log(), contains('via=main'));
    });

    test('the fetch fails with nothing persisted: no directory, as before (the snapshot is not one)', () async {
      final r = await run(fetchFails: true);
      expect(r.result.best, isNull);
      expect(r.result.error, isNotNull);
      expect(gravixRegionMeasurement(), isNull);
      expect(gravixLastRegionDirectory(), isEmpty);
      expect(log(), contains('snapshot dropped cause=no-live-directory'));
    });
  });

  test('a later start (a directory is persisted): no snapshot sampling', () async {
    final store = GravixMemoryRegionListStore();
    await run(store: store);
    gravixClearRegionMeasurement();
    lines.clear();
    final again = await run(store: store);
    expect(log(), isNot(contains('snapshot')));
    expect(again.firstSampleMs, greaterThanOrEqualTo(again.fetchedMs));
    expect(again.result.best?.region, 'dac1');
  });

  test('a fixed region list (no fetch) and an app directory without a snapshot: nothing early', () async {
    await gravixMeasureRegions(regionUrls: const [dac, sgp], sampler: (r) async => const Duration(milliseconds: 5));
    expect(log(), isNot(contains('snapshot')));
    gravixRegionSnapshotOverride = null; // the built-in rule: only the Gravix console
    gravixClearRegionMeasurement();
    lines.clear();
    final r = await run();
    expect(log(), isNot(contains('snapshot')));
    expect(r.result.best?.region, 'dac1');
  });

  test('with the helper isolate (the production sampler): the early samples reach the live plan', () async {
    final servers = <HttpServer>[];
    Future<GravixRegionUrl> region(String name) async {
      final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      servers.add(s);
      s.listen((req) async {
        req.response.headers.contentType = ContentType.json;
        req.response.write(json.encode({'region': name}));
        await req.response.close();
      });
      return GravixRegionUrl(region: name, url: 'ws://127.0.0.1:${s.port}');
    }

    final a = await region('dac1');
    final b = await region('sgp1');
    addTearDown(() async {
      GravixRegionMeasureIsolate.ignoreHttpOverrides = false;
      for (final s in servers) {
        await s.close(force: true);
      }
    });
    GravixRegionMeasureIsolate.ignoreHttpOverrides = true;
    gravixRegionSnapshotOverride = (_) => [a, b];
    final result = await gravixMeasureRegions(
      regionsUrl: regionsUrl,
      fetchDirectory: (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return live(regions: [a, b]);
      },
      store: GravixMemoryRegionListStore(),
      networkType: () async => 'wifi',
      networkKey: () async => 'wifi',
    );
    expect(log(), contains('via=early-isolate'), reason: log());
    expect(result.regions.where((m) => m.ok).map((m) => m.region), containsAll(['dac1', 'sgp1']), reason: log());
    expect(result.best?.ok, isTrue);
  });
}

// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.

// 0.15.0 round 4 (REVIEW2.md item 3, SPEC section 8 R2 "never the draining region"): a drain walk
// that ran out cleared the draining region with the rest of the walk (`_stop` -> `reset`), so the
// reconnect policy's next attempt walked a plain restart ladder in which the draining region was
// only RANKED last by the 60 s memory: rung 2 or 3 of that walk, and after 60 s rung 1. Core keeps
// it excluded until a restart lands (fleetRestart.ts `excluded`). Now Flutter does too.
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_fleet_restart.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';
import 'package:gravix_rtc/src/connect/gravix_region_media.dart';
import 'package:gravix_rtc/src/connect/gravix_region_report.dart';
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart';
import 'package:gravix_rtc/src/rtc_core/src/exceptions.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart';

GravixRegionUrl snap(String region) => kGravixRegionSnapshot.firstWhere((e) => e.region == region);

String regionOfUrl(String url) {
  final m = RegExp(r'^wss://(?:scratch-)?([a-z]{3}[0-9])\.gravixcloud\.com/?$').firstMatch(url);
  return m?.group(1) ?? url;
}

void main() {
  final lines = <String>[];

  setUp(() {
    gravixClearRegionMeasurement();
    GravixAutoRegion.restoreDefaults();
    gravixForgetRefusedRegions();
    lines.clear();
    GravixRegionLog.sink = lines.add;
    gravixAutoRegionMeasurement = false;
    gravixTimeZoneOverride = () => (name: 'Asia/Dhaka', offset: const Duration(hours: 6));
  });
  tearDown(() {
    gravixTimeZoneOverride = () => null;
    GravixRegionLog.sink = null;
    GravixAutoRegion.restoreDefaults();
    gravixForgetRefusedRegions();
  });

  String log() => lines.join('\n');

  /// Walks one restart attempt from [start] (every rung fails with no answer); the regions dialled.
  List<String> walk(GravixFleetRestartLadder ladder, String start, {List<String>? homes}) {
    final dialled = <String>[regionOfUrl(start)];
    var at = start;
    for (var i = 0; i < 10; i++) {
      final step = ladder.next(at, WebSocketException('closed'));
      switch (step) {
        case GravixRestartNext(:final url):
          dialled.add(regionOfUrl(url));
          at = url;
        case GravixRestartStop(:final home):
          if (home != null) homes?.add(home);
          return dialled;
      }
    }
    return dialled;
  }

  test('a drain walk that ran out: later restart walks never dial the draining region (60 s memory gone too)', () {
    final ladder = GravixFleetRestartLadder(names: () => kGravixRegionSnapshot, media: () => GravixRoomMedia.video);
    final first = ladder.startDrain(snap('dac1').url, [(region: 'blr1', url: snap('blr1').url)]);
    expect(first, snap('blr1').url);
    final homes = <String>[];
    final drainWalk = walk(ladder, first!, homes: homes);
    expect(drainWalk, isNot(contains('dac1')), reason: log());
    expect(homes.single, snap('blr1').url, reason: 'the policy\'s next attempt starts at the first target');
    // the 60 s memory has passed (or never held: the leave marked dac1, the memory is per region)
    gravixForgetRefusedRegions();
    // the reconnect policy's next attempts: plain restart walks from the handed-back home
    for (var attempt = 0; attempt < 3; attempt++) {
      final d = walk(ladder, homes.isEmpty ? snap('blr1').url : homes.last, homes: homes);
      expect(d, isNot(contains('dac1')), reason: 'attempt $attempt: $d\n${log()}');
      expect(d.length, greaterThan(1), reason: 'the walk still walks (not ladder-empty at once): $d');
      gravixForgetRefusedRegions();
    }
  });

  test('the exclusion ends when a restart lands (then dac1 is an ordinary region again)', () {
    final ladder = GravixFleetRestartLadder(names: () => kGravixRegionSnapshot, media: () => GravixRoomMedia.video);
    final first = ladder.startDrain(snap('dac1').url, [(region: 'blr1', url: snap('blr1').url)]);
    walk(ladder, first!);
    gravixForgetRefusedRegions();
    final step = ladder.next(snap('blr1').url, WebSocketException('closed'));
    expect(step, isA<GravixRestartNext>());
    ladder.joined((step as GravixRestartNext).url);
    gravixForgetRefusedRegions();
    final d = walk(ladder, snap('blr1').url);
    expect(d, contains('dac1'), reason: '$d\n${log()}');
  });

  test('a fresh connect (reset) ends the exclusion too', () {
    final ladder = GravixFleetRestartLadder(names: () => kGravixRegionSnapshot, media: () => GravixRoomMedia.video);
    final first = ladder.startDrain(snap('dac1').url, [(region: 'blr1', url: snap('blr1').url)]);
    walk(ladder, first!);
    ladder.reset();
    gravixForgetRefusedRegions();
    expect(walk(ladder, snap('blr1').url), contains('dac1'));
  });

  test('a 503 retry hint naming the draining region is not followed after the walk-out', () {
    final ladder = GravixFleetRestartLadder(names: () => kGravixRegionSnapshot, media: () => GravixRoomMedia.video);
    final first = ladder.startDrain(snap('dac1').url, [(region: 'blr1', url: snap('blr1').url)]);
    walk(ladder, first!);
    gravixForgetRefusedRegions();
    final err = ConnectException(
      '{"reason":"no_serving_node","region":"blr1","retry_region":"dac1"}',
      reason: gravixReasonForHttpStatus(503),
      statusCode: 503,
      gravixRetryHint: GravixRetryHint(region: 'dac1', url: snap('dac1').url, refusal: 'no_serving_node'),
    );
    final step = ladder.next(snap('blr1').url, err);
    expect(step, isA<GravixRestartNext>());
    expect(regionOfUrl((step as GravixRestartNext).url), isNot('dac1'), reason: log());
  });
}

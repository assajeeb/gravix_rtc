// Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE.

import 'package:flutter/foundation.dart';

import '../rtc_core/src/core/engine.dart' show GravixRestartRegionStrategy;
import 'gravix_region_cache.dart';
import 'gravix_region_join_wait.dart' show gravixRacePinnedUrl;
import 'gravix_region_media.dart' show GravixRegionLog, GravixRoomMedia, gravixRegionAllowsMedia;
import 'gravix_region_prober.dart';
import 'gravix_region_report.dart';
import '../gravix_log.dart';

/// Re-probes the regions on a FULL reconnect (`regionReprobeOnRestart`).
///
/// The probe-race contract has always said a full reconnect re-probes. Until
/// 2026-09-19 this SDK did not: the engine re-joined whatever url the session
/// was on. A full reconnect is exactly when that answer is most likely stale,
/// either because the region failed or, more often, because the client's
/// network changed and the nearest edge changed with it.
///
/// The region the session was on is deliberately NOT penalised. The usual cause
/// of a full reconnect is the client's own network, not the region, and the
/// fresh race is the evidence: a healthy current region simply wins again. Same
/// rules as the JS SDK's `createProbeRestartStrategy`.
class GravixProbeRestartStrategy implements GravixRestartRegionStrategy {
  GravixProbeRestartStrategy({
    required this.pinnedUrl,
    required this.entries,
    required GravixRegionProber prober,
    GravixRegionDecisionCache? cache,
    this.media,
  }) : _prober = prober,
       _cache = cache;

  final String pinnedUrl;
  final List<GravixRegionUrl> entries;
  final GravixRegionProber _prober;

  /// When set, the fresh race is folded into the decision cache as a connect's
  /// race would be.
  final GravixRegionDecisionCache? _cache;

  /// GRAVIX (2026-10-21, per-region media): the session's media now (it can rise
  /// to video after a refusal). Only the regions taking it race; none does: all.
  final GravixRoomMedia? Function()? media;

  List<GravixRegionUrl> _candidates() {
    final m = media?.call();
    if (m == null) return entries;
    final ok = [
      for (final e in entries)
        if (e.region == kGravixUnknownRegion || gravixRegionAllowsMedia(e, m)) e,
    ];
    return ok.isEmpty ? entries : ok;
  }

  List<String> _ladder = const [];

  @override
  Future<String?> getRestartUrl() async {
    _ladder = const [];
    // Fresh, never from the cache: whatever it holds was decided before
    // whatever just broke the session.
    final candidates = _candidates();
    final outcome = gravixRestartUndoUnansweredHome(
      await _prober.raceEntries(candidates, pinnedUrl: gravixRacePinnedUrl(pinnedUrl)),
    );
    _cache?.record(pinnedUrl, outcome, candidates: candidates);
    final winner = outcome.winner;
    _ladder = List.of(
      gravixRegionFallbackLadder(
        outcome: outcome,
        candidates: [for (final e in candidates) e.url],
        pinnedUrl: pinnedUrl,
      ),
    );
    gravixDebugPrint('🌍 full reconnect re-probed: ${winner ?? 'no responder, keeping the current url'}');
    // No responder: keep the engine's current url rather than guess.
    return winner;
  }

  @override
  Future<String?> getNextUrl() async => _ladder.isEmpty ? null : _ladder.removeAt(0);
}

/// 0.12.4 (Fable review 2026-12-05): the home guard may name home over a slow rival on the
/// strength of the warm measurement, which predates whatever broke the session. On a full
/// reconnect a home that has not answered this race gets no such credit: the fastest
/// responder wins again (home stays on the fallback ladder).
@visibleForTesting
GravixRegionRaceOutcome gravixRestartUndoUnansweredHome(GravixRegionRaceOutcome o) {
  final w = o.winner;
  if (w == null || o.results.any((r) => r.url == w && r.ok)) return o;
  final ok = [
    for (final r in o.results)
      if (r.ok) r,
  ]..sort((a, b) => a.elapsed.compareTo(b.elapsed));
  if (ok.isEmpty) return o;
  GravixRegionLog.step('guard', 'restart: home unanswered since the break, keeping ${ok.first.url}');
  return GravixRegionRaceOutcome(
    results: o.results,
    elapsed: o.elapsed,
    winner: ok.first.url,
    fallbackReason: o.fallbackReason,
  );
}

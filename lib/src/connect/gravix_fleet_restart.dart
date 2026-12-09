// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.
//
// 0.15.0 round 2 (2026-12-09; JS core region/fleetRestart.ts): the region ladder of a FULL
// reconnect (restart) of a fleet session.
//
// Before: a restart whose join failed retried the same url once, then asked the node that just
// failed for its `/settings/regions` (RegionUrlProvider), then wanted "evidence" -- the session's
// node unreachable and the next one reachable -- before leaving. A draining node refuses every
// NEW session with 503 yet answers, so the session sat in "reconnecting" on it until the
// reconnect policy gave up, while other regions served.
//
// Now the same rules as the join ladder (gravixConnectWithLadder / Room._gravixAutoFailover):
// at most GravixAutoRegion.maxRungs regions per restart attempt (the session's own included)
// inside GravixAutoRegion.connectBudget; the 503 retry hint first; a region with a server
// answer (a status) is bad for a minute, one with none (offline?) only once a later rung
// joins. Only the restart's own join failures move (the engine tells; an auth refusal never
// does). A walked-out attempt hands the engine its home url back, so the reconnect policy's
// next attempt starts where the session was (the network may simply have come back).
//
// Round 3 (SPEC section 8): the rules are GravixRungPolicy's (R3 / R4 / R5, shared with the join
// ladders), and a drain move (Leave{RECONNECT, MIGRATION, regions}) walks this ladder too
// ([GravixFleetRestartLadder.startDrain], R2).
//
// Rollback: `GravixAutoRegion.restartLadder = false` (or `GravixAutoRegion.enabled = false`).
import 'package:meta/meta.dart';

import '../rtc_core/src/exceptions.dart';
import 'gravix_auto_region.dart';
import 'gravix_region_failover.dart' show gravixNormalizeRegionUrl, gravixRegionOfUrl;
import 'gravix_region_media.dart' show GravixRegionLog, GravixRoomMedia, gravixRegionAllowsMedia, gravixUrlAllowsMedia;
import 'gravix_region_report.dart' show GravixRegionUrl;

/// What the restart ladder answers after a failed restart join.
sealed class GravixRestartStep {
  const GravixRestartStep();
}

/// Dial [url] next.
final class GravixRestartNext extends GravixRestartStep {
  const GravixRestartNext(this.url);
  final String url;
}

/// Stop walking: rethrow the error. [home] (non-null when the ladder ran out) is where the
/// policy's next attempt should start.
final class GravixRestartStop extends GravixRestartStep {
  const GravixRestartStop({this.home});
  final String? home;
}

class GravixFleetRestartLadder {
  GravixFleetRestartLadder({required this.names, this.media});

  /// Every region the session knows (token / measured / directory / built-in): names regions
  /// for the log and the memory, and carries their media rules.
  final List<GravixRegionUrl> Function() names;

  /// The session's media now (an audio-only region is no target for a video session).
  final GravixRoomMedia? Function()? media;

  String? _home;
  GravixRungPolicy? _policy;
  final _tried = <String>[];
  var _queue = <String>[];

  /// Round 3 (R2): the region a drain move leaves. Never dialled by this walk, and never the
  /// url a walked-out attempt hands back.
  ///
  /// Round 4 (REVIEW2 item 3, core fleetRestart.ts `excluded`): kept when the walk ends without a
  /// join, so the reconnect policy's later restart walks never dial it either (round 3 cleared it
  /// with the walk: the draining region was then only ranked last by the 60 s memory, rung 2 or
  /// 3 of the next walk, and rung 1 after 60 s). Cleared only when a restart lands ([joined]),
  /// by a fresh connect ([reset]) or by the next drain move ([startDrain]).
  String? _draining;
  String? _drainingRegion;

  /// Round 4: the walk under way is the drain move's (its gate and its queue); the exclusion
  /// above outlives it.
  bool _drainWalk = false;

  /// Whether a walk is under way (a restart attempt failed and the ladder took over, or a drain
  /// move is under way).
  @visibleForTesting
  bool get walking => _home != null;

  String _label(String u) => gravixRegionOfUrl(u, known: names()) ?? Uri.tryParse(u)?.host ?? '?';

  bool _isDraining(String u, List<GravixRegionUrl> known) {
    final d = _draining;
    if (d == null) return false;
    if (gravixNormalizeRegionUrl(u) == gravixNormalizeRegionUrl(d)) return true;
    final r = _drainingRegion;
    return r != null && gravixRegionOfUrl(u, known: known) == r;
  }

  /// Round 3 (SPEC section 8 R2, REVIEW M2): a `Leave{RECONNECT, MIGRATION, regions}` from the
  /// node at [drainingUrl]. Returns the first url the restart dials, null when nothing is usable
  /// (no fleet region but the draining one). The walk's queue is the leave's [offered] urls in
  /// SERVER order -- minus non-fleet urls, the draining region, regions bad in the last 60 s and
  /// regions that do not take the session's media -- then the SDK's own ladder minus the
  /// draining region; at most [GravixAutoRegion.maxRungs] rungs (the policy's). A failed target
  /// goes on down this queue ([next]); round 2 retried the failed target (core), or the restart
  /// ladder from it with the draining region only ranked last. [sessionMedia]: the session's
  /// (the engine's), default [media].
  String? startDrain(String drainingUrl, List<({String region, String url})> offered, {GravixRoomMedia? sessionMedia}) {
    try {
      final known = names();
      reset();
      _draining = drainingUrl;
      _drainingRegion = gravixRegionOfUrl(drainingUrl, known: known);
      _drainWalk = true;
      final m = sessionMedia ?? media?.call() ?? GravixRoomMedia.video;
      final queue = <String>[];
      final seen = <String>{};
      void add(String u, [String? named]) {
        final n = gravixNormalizeRegionUrl(u);
        final r = named ?? gravixRegionOfUrl(u, known: known);
        if (seen.contains(n) || (r != null && seen.contains('r:$r'))) return;
        if (_isDraining(u, known) || (r != null && r == _drainingRegion)) return;
        seen.add(n);
        if (r != null) seen.add('r:$r');
        queue.add(u);
      }

      for (final o in offered) {
        final u = o.url.trim();
        if (u.isEmpty || !gravixIsAutoRegionHint(u)) continue;
        // the leave names the region (its url may spell the host otherwise: doh1 vs scratch-doh1)
        final region = o.region.isNotEmpty ? o.region : gravixRegionOfUrl(u, known: known);
        if (gravixRegionRecentlyRefused(u, region: region)) continue;
        if (region != null) {
          // the media rule is the SDK's own entry (a leave names region + url only)
          final entry = known.where((e) => e.region == region).firstOrNull ?? GravixRegionUrl(region: region, url: u);
          if (!gravixRegionAllowsMedia(entry, m)) continue;
        } else if (!gravixUrlAllowsMedia(u, m, known: known)) {
          continue;
        }
        add(u, region);
      }
      // then the SDK ladder (directory, time-zone ranked built-in list), media-ordered
      for (final u in gravixAutoRegionLadder(first: drainingUrl, media: m)) {
        add(u);
      }
      final first = queue.firstOrNull;
      if (first == null) {
        // (nothing usable: the session rejoins the draining url, as round 3; no exclusion)
        reset();
        return null;
      }
      _home = first;
      _policy = GravixRungPolicy()..started();
      _queue = queue.sublist(1);
      _tried.add(first);
      return first;
    } catch (_) {
      reset();
      return null;
    }
  }

  /// Whether a drain move walk is under way.
  bool get draining => _drainWalk && _home != null;

  /// Round 4: whether a drain move's region is excluded from every walk until a restart lands.
  @visibleForTesting
  bool get excludesDrainingRegion => _draining != null;

  /// The restart's join at [failedUrl] failed with [error]. Returns the next url to dial, or a
  /// stop. Never throws.
  GravixRestartStep next(String failedUrl, Object error) {
    try {
      final on = _drainWalk ? GravixAutoRegion.drainMove : GravixAutoRegion.restartLadder;
      if (!GravixAutoRegion.failoverOn || !on) return _stop(false);
      // the token's: no other region changes that answer
      if (gravixIsAuthRefusal(error)) return _stop(false);
      final known = names();
      if (_home == null) {
        _home = failedUrl;
        _policy = GravixRungPolicy()..started();
        _tried.clear();
        _queue = [];
      }
      final policy = _policy!;
      final n = gravixNormalizeRegionUrl(failedUrl);
      if (!_tried.any((u) => gravixNormalizeRegionUrl(u) == n)) _tried.add(failedUrl);
      if (_tried.length == 1 && !_drainWalk) {
        final m = media?.call();
        // (the directory and the time-zone ranked built-in list, as the join's ladder)
        _queue = [
          for (final u in gravixAutoRegionLadder(first: _home!, media: m))
            if (!_tried.any((t) => gravixNormalizeRegionUrl(t) == gravixNormalizeRegionUrl(u))) u,
        ];
      }
      final region = gravixRegionOfUrl(failedUrl, known: known);
      if (policy.failed(failedUrl, error) == GravixFailClass.server) {
        gravixNoteRegionRefused(failedUrl, region: region, cause: gravixFailoverCause(error));
      }
      final hint = error is ConnectException ? error.gravixRetryHint : null;
      if (hint != null) {
        final hinted = gravixApplyRetryHint(_queue, hint, known: known, tried: _tried, media: media?.call());
        GravixRegionLog.step(
          'retryHint',
          'from=${_label(failedUrl)} -> ${hinted.used ?? 'ignored(${hint.region ?? Uri.tryParse(hint.url ?? '')?.host ?? '?'})'} (restart)',
        );
        _queue = hinted.queue;
      }
      // the draining region never comes back in this walk, nor in a later one until a restart
      // lands (round 4; a hint naming it included)
      _queue = [
        for (final u in _queue)
          if (!_isDraining(u, known)) u,
      ];
      final stop = policy.mayStart() ?? (_queue.isEmpty ? 'ladder-empty' : null);
      final next = stop == null ? _queue.removeAt(0) : null;
      GravixRegionLog.step(
        _drainWalk ? 'drainFailover' : 'restartFailover',
        'from=${_label(failedUrl)} cause=${gravixFailoverCause(error)} -> ${next != null ? _label(next) : 'none($stop)'}',
      );
      if (next == null) return _stop(true);
      _tried.add(next);
      policy.started();
      return GravixRestartNext(next);
    } catch (_) {
      return _stop(true);
    }
  }

  /// A restart joined at [landedUrl]: a rung after the first one joined, so the no-answer
  /// failures before it were the regions' (not the phone's). The walk ends.
  void joined(String? landedUrl) {
    final policy = _policy;
    if (_home != null && landedUrl != null && policy != null && _tried.length > 1) {
      final known = names();
      policy.joined(landedUrl, (u) => gravixRegionOfUrl(u, known: known));
    }
    reset();
  }

  /// Forgets the walk and the drain exclusion (a fresh connect, a landed restart).
  void reset() {
    endWalk();
    _draining = null;
    _drainingRegion = null;
  }

  /// Round 4: ends the walk under way (a stop, the engine staying on the session's url) but keeps
  /// the drain exclusion: the session has not landed anywhere since the drain.
  void endWalk() {
    _home = null;
    _policy = null;
    _tried.clear();
    _queue = [];
    _drainWalk = false;
  }

  GravixRestartStop _stop(bool ranOut) {
    // a walked-out drain hands back its first target, never the draining node (R2)
    final home = ranOut ? _home : null;
    endWalk();
    return GravixRestartStop(home: home);
  }
}

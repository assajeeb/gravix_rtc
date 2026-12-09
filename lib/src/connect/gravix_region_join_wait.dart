// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.
//
// 0.9.0 (2026-11-08): a join waits, briefly, for the start-up region measurement.
//
// Field, Tuki app: a viewer in Doha joining a room whose home is dac1 (Dhaka)
// landed on dac1 at ~320 ms instead of doh1 (~20 ms). The app had called
// gravixStartRegionMeasurement at start, but the join's url lookup is a lookup
// only: with the run still in flight nothing was measured, and the token's url
// (the home region) stayed for the whole call.
//
// Now a join with nothing fresh measured for this network waits for the run in
// flight (or kicks one) for at most [kGravixJoinMeasureWait]; then, still with
// nothing measured, the gateway's `est_rtt_ms` decides between home and the best
// estimated region (gravixEstFallbackPick). The wait never throws and never
// fails a join. A join that still landed unmeasured kicks a refresh
// ([gravixRefreshAfterJoin]), so the in-session latency move (Room,
// RoomOptions.recovery.latencyRegionMove) can correct it within seconds.
import 'dart:async';

import 'gravix_auto_region.dart' show GravixAutoRegion, gravixTimeZoneKey;
import 'gravix_early_signal.dart';
import 'gravix_init_measure.dart';
import 'gravix_region_failover.dart' show gravixNormalizeRegionUrl;
import 'gravix_region_media.dart';
import 'gravix_region_report.dart';
import 'gravix_region_selection.dart';
import 'gravix_region_shortlist.dart' show GravixRegionDirectory, gravixFallbackRegion;

/// How long a join waits for the region measurement when nothing fresh is
/// measured for this network.
///
/// Why 800 ms: the tap-to-audio target is ~1-1.5 s, and a wrong region costs the
/// whole call (Doha -> dac1: +300 ms RTT for every word). The run's own budget is
/// longer on purpose (1.5 s Wi-Fi / 3 s cellular, for a cold TLS handshake on a
/// bad link): this bound is not meant to see every run to its end. A run whose
/// best clearly wins stops early (usually well inside 800 ms on Wi-Fi), the
/// region directory is in hand once its fetch answered (before any sample), so
/// a join that stops waiting still has `est_rtt_ms` for its fallback, and the
/// latency move corrects what is left.
const kGravixJoinMeasureWait = Duration(milliseconds: 800);

/// A run ended less than this long ago is not re-run by a join (the gateway
/// down, every card tap would start a run: a probe storm), nor by a refresh
/// after a join ([gravixRefreshAfterJoin]).
const kGravixRegionRefreshMinAge = Duration(seconds: 30);

/// What the join's wait found and did.
class GravixJoinMeasureWait {
  const GravixJoinMeasureWait({
    required this.before,
    this.waited = Duration.zero,
    this.kicked = false,
    this.skipped,
    this.homeFast,
  });

  /// The state before the wait: `fresh`, `no-handle`, `no-measurement`, `stale`
  /// or `failed`.
  final String before;

  /// How long the join waited.
  final Duration waited;

  /// The join started the run it waited for.
  final bool kicked;

  /// Why nothing was waited for although nothing was measured (e.g.
  /// `refresh-skipped age=4s`).
  final String? skipped;

  /// 0.13.0 (GravixFirstJoin.homeFastPick): the wait ended early because the home region
  /// answered warm and fast: `home-fast(dac1 34ms)`.
  final String? homeFast;

  /// The log's cause: the state, then the wait.
  String get cause =>
      'cause=${homeFast == null ? before : 'home-fast'}'
      '${homeFast == null ? '' : ' was=$before $homeFast'}'
      '${waited > Duration.zero || kicked ? ' waited=${waited.inMilliseconds}ms${kicked ? ' kicked' : ''}' : ''}'
      '${skipped == null ? '' : ' $skipped'}';
}

/// The measurement's state for a join now: `fresh` (a fresh answer measured
/// `ok`), `stale` (an answer past its TTL), `failed` (an answer with nothing
/// measured: an error, or only the gateway's guess), `no-measurement`.
String gravixJoinMeasureState({DateTime? now}) {
  final m = gravixRegionMeasurement(now: now);
  if (m != null) return m.best?.ok ?? false ? 'fresh' : 'failed';
  return gravixHeldRegionMeasurement() != null ? 'stale' : 'no-measurement';
}

/// Waits for the start-up / refresh run when nothing fresh is measured, at most
/// [bound]. With no run in flight (and the last one ended at least
/// [refreshMinAge] ago) it starts one. No handle registered: returns at once.
/// Never throws.
///
/// 0.12.5, with the join's [url] (and the token's region list, [candidates]) and
/// [GravixRegionHomeGuard.fleetUrlIsFallback]:
///  - a fleet url ([gravixIsFleetJoinUrl]: a region of the directory / the production list,
///    or any gravixcloud host while no directory is known; or a fleet region in
///    [candidates]) and no handle: the SDK starts the measurement itself
///    ([gravixEnsureRegionMeasurement]) and the join waits for that run as for an app's;
///  - any other url is dialled at once: no wait (`non-fleet-url`), and nothing is started
///    for it. Only while the fleet is known -- a `/v1/regions` answer is held, or the
///    handle fetches a gravixcloud regions url; an app's own regions url whose answer is
///    still out is waited for as before (its regions are not known yet).
///
/// [earlySignal] (0.12.5, GravixFirstJoin.earlySignalConnect): a join that really waits
/// here opens the signalling connection to the home region when home's first warm sample
/// comes in (gravix_early_signal.dart). The caller MUST then call
/// `GravixEarlySignal.settle(pickedUrl, owner: earlySignalOwner)` with its pick. Nothing is
/// opened for a join that cannot land on home ([homeRegion] another region, a home that
/// does not take [media]).
///
/// [homeFast] (0.13.0, GravixFirstJoin.homeFastPick): the wait ends as soon as the home
/// region has 2 warm samples at or under 80 ms and no sampled rival ahead by the keep
/// margin, not before 300 ms, and only when the lookup then takes home for this join
/// ([gravixHomeWarmJoinRegion] with [homeRegion] and [media]: home is in [candidates] when
/// the join has a list, and takes its media, unknown = video), and no stored anchor of
/// this network is on another region ([gravixRegionRunHomeFast]). The result's
/// [GravixJoinMeasureWait.homeFast] says so (log `cause=home-fast`).
Future<GravixJoinMeasureWait> gravixAwaitRegionForJoin({
  Duration bound = kGravixJoinMeasureWait,
  Duration refreshMinAge = kGravixRegionRefreshMinAge,
  String? url,
  List<GravixRegionUrl> candidates = const [],
  bool earlySignal = false,
  Object? earlySignalOwner,
  bool homeFast = false,
  String? homeRegion,
  GravixRoomMedia? media,
}) async {
  try {
    var fleetJoin = false;
    if (url != null && GravixRegionHomeGuard.fleetUrlIsFallback) {
      if (gravixIsFleetJoinUrl(url) || candidates.any((c) => gravixIsFleetUrl(c.url))) {
        fleetJoin = true;
        gravixEnsureRegionMeasurement();
      } else {
        final h = gravixActiveRegionMeasurement();
        if (h == null) return const GravixJoinMeasureWait(before: 'no-handle');
        final hUrl = h.regionsUrl;
        final fleetKnown =
            gravixLastRegionDirectory().isNotEmpty || h.startedBySdk || (hUrl != null && gravixIsFleetHost(hUrl));
        // (an app's own server that its own directory or measurement lists is the app's
        // own region choice: that join waits for the app's run, as since 0.9.0)
        final n = gravixNormalizeRegionUrl(url);
        final ownListed =
            gravixLastRegionDirectory().any((e) => gravixNormalizeRegionUrl(e.url) == n) ||
            (gravixHeldRegionMeasurement()?.regions.any((r) => gravixNormalizeRegionUrl(r.url) == n) ?? false);
        if (fleetKnown && !ownListed) {
          return GravixJoinMeasureWait(before: gravixJoinMeasureState(), skipped: 'non-fleet-url');
        }
      }
    }
    final handle = gravixActiveRegionMeasurement();
    if (handle == null) return const GravixJoinMeasureWait(before: 'no-handle');
    final before = gravixJoinMeasureState();
    if (before == 'fresh') return GravixJoinMeasureWait(before: before);
    var run = handle.inFlight;
    var kicked = false;
    if (run == null) {
      final last = handle.lastRunEndedAt;
      final age = last == null ? null : DateTime.now().difference(last);
      if (age != null && age < refreshMinAge) {
        return GravixJoinMeasureWait(before: before, skipped: 'refresh-skipped age=${age.inSeconds}s');
      }
      run = handle.refresh();
      kicked = true;
    }
    if (bound <= Duration.zero) return GravixJoinMeasureWait(before: before, kicked: kicked);
    final watch = Stopwatch()..start();
    // 0.12.5 (GravixFirstJoin.earlySignalConnect): while this join waits, home's first warm
    // sample opens the signalling connection to home (TCP + TLS only). The caller settles
    // it with its pick (GravixEarlySignal.settle).
    void Function(GravixRegionUrl home, int rttMs)? onHomeWarm;
    if (earlySignal && fleetJoin && GravixFirstJoin.earlySignalConnect) {
      final already = gravixRegionRunHomeFirstWarm();
      // (a join that cannot land on home -- a room home region, a home that does not
      // take its media -- opens nothing)
      bool wanted(GravixRegionUrl home) =>
          (homeRegion == null || homeRegion.isEmpty || homeRegion == home.region) &&
          (candidates.isEmpty || candidates.any((c) => c.region == home.region)) &&
          gravixRegionAllowsMedia(home, media ?? GravixRoomMedia.video);
      if (already != null) {
        if (wanted(already.entry)) GravixEarlySignal.homeWarm(already.entry, already.rttMs, owner: earlySignalOwner);
      } else {
        onHomeWarm = (home, rtt) {
          if (wanted(home)) GravixEarlySignal.homeWarm(home, rtt, owner: earlySignalOwner);
        };
        gravixAddHomeFirstWarmListener(onHomeWarm);
      }
    }
    // 0.13.0 (GravixFirstJoin.homeFastPick): home answered warm and fast, no rival ahead:
    // the join stops waiting and takes home (the lookup's home-warm pick), from
    // homeFastFrom on
    final fast = Completer<String>();
    Timer? fastTimer;
    void checkFast() {
      if (fast.isCompleted) return;
      // (no stored anchor of this network on another region: the anchor wins)
      final h = gravixRegionRunHomeFast(media: media);
      if (h == null) return;
      // only when the lookup that follows takes home for THIS join: home is in the join's
      // candidate list (or the join has none), takes its media, and the join has no room home
      if (gravixHomeWarmJoinRegion(url!, candidates, homeRegion: homeRegion, media: media) == null) return;
      final left = GravixFirstJoin.homeFastFrom - watch.elapsed;
      if (left > Duration.zero) {
        fastTimer ??= Timer(left, () {
          fastTimer = null;
          checkFast();
        });
        return;
      }
      fast.complete('home-fast(${h.entry.region} ${h.rttMs}ms)');
    }

    final watchFast =
        homeFast &&
        url != null &&
        fleetJoin &&
        GravixFirstJoin.homeFastPick &&
        GravixRegionHomeGuard.enabled &&
        GravixRegionHomeGuard.homeWarmJoin;
    if (watchFast) {
      gravixAddRegionRunSampleListener(checkFast);
      checkFast();
    }
    String? endedFast;
    try {
      final done = run.timeout(bound).then<String?>((_) => null, onError: (Object _) => null);
      // (the bound, or the run's own failure: the join goes on with what there is)
      endedFast = watchFast ? await Future.any<String?>([done, fast.future]) : await done;
    } catch (_) {
      // never fails a join
    } finally {
      if (onHomeWarm != null) gravixRemoveHomeFirstWarmListener(onHomeWarm);
      if (watchFast) gravixRemoveRegionRunSampleListener(checkFast);
      fastTimer?.cancel();
    }
    // (the run ended in the same moment: its answer decides, as always)
    if (endedFast != null && (gravixRegionMeasurement()?.best?.ok ?? false)) endedFast = null;
    return GravixJoinMeasureWait(before: before, waited: watch.elapsed, kicked: kicked, homeFast: endedFast);
  } catch (_) {
    return const GravixJoinMeasureWait(before: 'error');
  }
}

/// The est fallback for a join with [homeRegion] and nothing measured: the region
/// to dial instead of [pinnedUrl], with the pick, or null (the token url stays).
///
/// Only when [pinnedUrl] is a fleet url of the last `/v1/regions` answer (a url
/// outside it, e.g. the app's own server, is never redirected). The dialled entry
/// is the [candidates]' (the token's region list) when it has one for the region,
/// else the directory's; with a non-empty [candidates] lacking the region, null.
({GravixRegionUrl entry, GravixEstPick pick})? gravixEstJoinRegion(
  String pinnedUrl,
  List<GravixRegionUrl> candidates, {
  required String? homeRegion,
  GravixRoomMedia? media,
  DateTime? now,
}) {
  if (homeRegion == null || homeRegion.isEmpty) return null;
  final dir = gravixLastRegionDirectory();
  if (dir.isEmpty) return null;
  if (!_fleetForFallback(pinnedUrl, dir)) return null;
  final pick = gravixEstFallbackPick(
    [
      for (final e in dir)
        GravixEstRegion(
          region: e.region,
          estRttMs: e.estRttMs,
          allowsMedia: media == null || gravixRegionAllowsMedia(e, media, now: now),
        ),
    ],
    homeRegion: homeRegion,
    shortlist: gravixLastRegionShortlist(),
  );
  if (pick == null) return null;
  final offered = candidates.where((c) => c.region == pick.region).firstOrNull;
  if (offered == null && candidates.isNotEmpty) return null;
  final entry = offered ?? dir.firstWhere((e) => e.region == pick.region);
  return (entry: entry, pick: pick);
}

/// 0.12.5 ([GravixRegionHomeGuard.homeWarmJoin]): a join WITHOUT a room home region whose
/// wait ran out with nothing measured, while the run is still sampling: the home region
/// (the gateway's nearest, the guard's home) to dial instead of [pinnedUrl], when home
/// already answered warm in that run and no sampled rival leads it
/// ([gravixRegionRunHomeWarm]). No wait. Null: the token url stays.
///
/// Field 2026-12-05, Dhaka LTE, first start after an install (nothing cached): directory
/// fetch ~300-400 ms + samples ~500-600 ms, so the run ended 75-190 ms after the 800 ms
/// wait in 3 of 4 starts and the join took the token's region (blr1, 113 ms) although
/// dac1 had both its warm samples (42 ms) by then.
///
/// The same limits as [gravixEstJoinRegion]: only when [pinnedUrl] is a fleet url of the
/// last `/v1/regions` answer; the dialled entry is the [candidates]' when it has one for
/// home, else the directory's; a non-empty [candidates] lacking home: null. Home must
/// allow [media]. A join with [homeRegion] set is the est fallback's: null here.
({GravixRegionUrl entry, int rttMs})? gravixHomeWarmJoinRegion(
  String pinnedUrl,
  List<GravixRegionUrl> candidates, {
  required String? homeRegion,
  GravixRoomMedia? media,
  DateTime? now,
}) {
  try {
    if (!GravixRegionHomeGuard.enabled || !GravixRegionHomeGuard.homeWarmJoin) return null;
    if (homeRegion != null && homeRegion.isNotEmpty) return null;
    if (gravixActiveRegionMeasurement()?.inFlight == null) return null;
    if (gravixRegionMeasurement(now: now)?.best?.ok ?? false) return null;
    final warm = gravixRegionRunHomeWarm();
    if (warm == null) return null;
    final dir = gravixLastRegionDirectory();
    if (!_fleetForFallback(pinnedUrl, dir)) return null;
    final offered = candidates.where((c) => c.region == warm.entry.region).firstOrNull;
    if (offered == null && candidates.isNotEmpty) return null;
    final entry = offered ?? dir.where((e) => e.region == warm.entry.region).firstOrNull;
    if (entry == null) return null;
    // unknown media counts as video: never an audio-only home for it
    if (!gravixRegionAllowsMedia(entry, media ?? GravixRoomMedia.video, now: now)) return null;
    return (entry: entry, rttMs: warm.rttMs);
  } catch (_) {
    return null;
  }
}

/// 0.13.0: a join WITHOUT a room home region whose wait ran out with nothing measured,
/// while the run is still sampling: this network's stored anchor ([gravixRegionRunAwayAnchor]:
/// under its life, on another region than home) to dial instead of [pinnedUrl]. It beats
/// the warm-home and the nearest pick: the stored evidence of this network said that
/// region, twice, less than an hour ago (0.12.4 joined it for a token naming it).
///
/// The same limits as [gravixHomeWarmJoinRegion]: a fleet [pinnedUrl]; the entry is the
/// [candidates]' when the join has a list (lacking the region: null), else the
/// directory's; the region takes [media] (unknown = video). Null: the other picks decide.
({GravixRegionUrl entry, int rttMs})? gravixAnchorJoinRegion(
  String pinnedUrl,
  List<GravixRegionUrl> candidates, {
  required String? homeRegion,
  GravixRoomMedia? media,
  DateTime? now,
}) {
  try {
    if (!GravixRegionHomeGuard.enabled || !GravixRegionHomeGuard.fleetUrlIsFallback) return null;
    if (homeRegion != null && homeRegion.isNotEmpty) return null;
    if (gravixActiveRegionMeasurement()?.inFlight == null) return null;
    if (gravixRegionMeasurement(now: now)?.best?.ok ?? false) return null;
    final a = gravixRegionRunAwayAnchor(media: media);
    if (a == null) return null;
    final dir = gravixLastRegionDirectory();
    if (!_fleetForFallback(pinnedUrl, dir)) return null;
    final offered = candidates.where((c) => c.region == a.region).firstOrNull;
    if (offered == null && candidates.isNotEmpty) return null;
    final entry = offered ?? dir.where((e) => e.region == a.region).firstOrNull;
    if (entry == null) return null;
    if (!gravixRegionAllowsMedia(entry, media ?? GravixRoomMedia.video, now: now)) return null;
    return (entry: entry, rttMs: a.rttMs);
  } catch (_) {
    return null;
  }
}

// A url the unmeasured fallbacks may redirect: a region of the last `/v1/regions` answer;
// with [GravixRegionHomeGuard.fleetUrlIsFallback] any fleet url ([gravixIsFleetUrl]).
bool _fleetForFallback(String pinnedUrl, List<GravixRegionUrl> dir) {
  final n = gravixNormalizeRegionUrl(pinnedUrl);
  if (dir.any((e) => gravixNormalizeRegionUrl(e.url) == n)) return true;
  return GravixRegionHomeGuard.fleetUrlIsFallback && gravixIsFleetUrl(pinnedUrl);
}

/// 0.12.5 ([GravixRegionHomeGuard.fleetUrlIsFallback]): the url a connect / restart race
/// gives the tie-break to: none for a fleet url (the race decides), [pinnedUrl] otherwise.
String? gravixRacePinnedUrl(String pinnedUrl) =>
    GravixRegionHomeGuard.fleetUrlIsFallback && gravixIsFleetUrl(pinnedUrl) ? null : pinnedUrl;

/// 0.12.5 ([GravixRegionHomeGuard.fleetUrlIsFallback]): a join WITHOUT a room home region
/// that no measured pick, est fallback or warm home decided (nothing measured after the
/// wait, or the guard held home without a number): the gateway's nearest region allowing
/// [media] (`shortlist[0]`, the guard's home; else the lowest `est_rtt_ms`:
/// [gravixFallbackRegion]) to dial instead of the fleet url [pinnedUrl], which stays the
/// last fallback. [media] null (unknown) counts as video. Null too when the directory is
/// older than [GravixRegionHomeGuard.awayAnchorLife] (a saved copy from before a trip).
/// Null (the url stands): the option is off, [pinnedUrl] is not a fleet url
/// ([gravixIsFleetUrl]), no `/v1/regions` answer is held, or a non-empty [candidates]
/// (the token's region list) lacks that region. A join with [homeRegion] is the est
/// fallback's: null here. A lookup. Never throws.
({GravixRegionUrl entry, String cause})? gravixNearestJoinRegion(
  String pinnedUrl,
  List<GravixRegionUrl> candidates, {
  required String? homeRegion,
  GravixRoomMedia? media,
  DateTime? now,
}) {
  try {
    if (!GravixRegionHomeGuard.fleetUrlIsFallback) return null;
    if (homeRegion != null && homeRegion.isNotEmpty) return null;
    final dir = gravixLastRegionDirectory();
    if (dir.isEmpty || !gravixIsFleetUrl(pinnedUrl, now: now)) return null;
    // A directory read back from the device may be from another place (travel): past the
    // away-anchor life its shortlist does not beat the url the token server just gave.
    final at = gravixLastRegionDirectoryAt();
    final age = at == null ? null : (now ?? DateTime.now()).difference(at);
    // 0.15.0 (the same-place rule, SPEC 2026-12-09): a saved copy up to 48 h old still
    // names the nearest region when the device is in the time zone it was saved in -- the
    // server ranked it for this caller, which beats the time-zone table below it.
    final samePlace =
        GravixAutoRegion.enabled &&
        age != null &&
        age <= GravixAutoRegion.sameZoneDirectoryLife &&
        gravixLastRegionDirectoryTimeZone() != null &&
        gravixLastRegionDirectoryTimeZone() == gravixTimeZoneKey();
    if (samePlace && age > GravixRegionHomeGuard.awayAnchorLife) {
      GravixRegionLog.step('nearest', 'saved directory age=${age.inMinutes}m same-zone=${gravixTimeZoneKey()} kept');
    }
    if (!samePlace && (age == null || age > GravixRegionHomeGuard.awayAnchorLife)) {
      GravixRegionLog.step(
        'nearest',
        'skipped cause=stale-directory age=${age == null ? '?' : '${age.inMinutes}m'} max=${GravixRegionHomeGuard.awayAnchorLife.inMinutes}m -> the token url',
      );
      return null;
    }
    final fb = gravixFallbackRegion(
      GravixRegionDirectory(regions: dir, shortlist: gravixLastRegionShortlist()),
      // unknown media counts as video: never an audio-only region for it
      media: media ?? GravixRoomMedia.video,
    );
    if (fb == null) return null;
    final offered = candidates.where((c) => c.region == fb.entry.region).firstOrNull;
    if (offered == null && candidates.isNotEmpty) return null;
    return (entry: offered ?? fb.entry, cause: fb.source.name);
  } catch (_) {
    return null;
  }
}

/// Step 4 of 0.9.0: a join that landed with a url NOT from a fresh measurement
/// ([unmeasured]: the token's, an estimate, a fallback) kicks a measurement
/// refresh when a handle is registered, no run is in flight, and the last one
/// ended at least [kGravixRegionRefreshMinAge] ago -- so the latency move can
/// act after the confirm delay (~20 s) instead of the next 5-minute refresh.
/// True when it kicked one. Never throws.
///
/// [minAge]: the floor (a latency move that just landed passes Duration.zero:
/// the run that moved it ended seconds ago).
bool gravixRefreshAfter(String cause, {DateTime? now, Duration minAge = kGravixRegionRefreshMinAge}) {
  try {
    final handle = gravixActiveRegionMeasurement();
    if (handle == null || handle.inFlight != null) return false;
    final last = handle.lastRunEndedAt;
    if (last != null && (now ?? DateTime.now()).difference(last) < minAge) return false;
    GravixRegionLog.step('refresh', 'cause=$cause');
    unawaited(handle.refresh().then((_) {}, onError: (Object _) {}));
    return true;
  } catch (_) {
    return false;
  }
}

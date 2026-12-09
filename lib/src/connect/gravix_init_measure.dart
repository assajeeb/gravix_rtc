// Copyright 2026 Gravity Compile, Inc.  Apache 2.0.
//
// Region choice at start-up, like Agora (parity with the React SDK's
// src/core/room/region/initMeasure.ts, 0.4.0 + 0.5.0 + 0.6.4; 2026-09-27).
//
// The app calls [gravixStartRegionMeasurement] once when it starts -- before any
// room or token exists. Each region gets up to [kGravixMeasureSamples] requests on
// ONE keep-alive connection ([GravixRegionProbeClient]): the FIRST opens it (DNS +
// TCP + TLS, dropped), the rest reuse it and each measures one round trip; the
// minimum of those is the region's RTT. A region stops at its first failure.
//
// 0.4.6 (field 2026-10-01, Bangladesh, one phone on one Wi-Fi): the samples used
// to go through `sdkHttpGet`, a new client per request, so every "warm" sample was
// a full cold handshake (sgp1 190-265 / blr1 200-333 ms, flip-flopping, joined
// blr1) while the web SDK on the same phone measured sgp1 61 / blr1 ~120. And the
// regions went one after another: 5 regions x 4 cold samples = 13-15 s per
// measurement on Wi-Fi. Now the regions are measured in PARALLEL, each on its own
// connection, samples sequential within a region. The reason they were sequential
// -- concurrent TLS handshakes contend for the uplink and bias each other --
// applies to the cold sample, which is dropped; the warm samples are ~45-byte
// requests.
//
// 0.4.6, second change (owner 2026-10-02, "scale to 20-50 servers / 10-20
// regions"): which regions are measured is planned by gravix_region_shortlist.dart
// (the gateway's `shortlist`, else `est_rtt_ms`, else a rotating exploration of a
// long list), at most [kGravixMeasureConcurrency] at a time, 1 cold + up to 2 warm
// samples, stopped early once the best clearly wins, and bounded by a TOTAL budget
// (`probe_budget_ms`, default 1.5 s Wi-Fi / 3 s cellular). At the budget the best
// so far is the answer; a region that had not answered is `unmeasured`, not
// failed. Nothing measured: `shortlist[0]`, else the lowest `est_rtt_ms`, else
// nothing -- a guess that only feeds the token's region hint and never moves a
// join. The answer is cached PER NETWORK (type, plus a hashed SSID / carrier the
// app may supply) for `shortlist_ttl_s` (default 10 min): a start-up or network
// change on a known network has its answer at once, the measurement runs behind it.
//
// `connect()` then goes straight to the measured region: a lookup, nothing sent,
// nothing awaited. With a token minted by the app's own backend (Gravix token
// libraries) there is usually no region list: the measured regions are the list
// then, as long as the connect url is one of them.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../rtc_core/src/exceptions.dart' show RetiredServerException;
import '../rtc_core/src/support/http_client.dart';
import 'gravix_analytics.dart' show gravixNetworkTypeFrom;
import 'gravix_region_cache.dart';
import 'gravix_region_failover.dart' show gravixNormalizeRegionUrl;
import 'gravix_region_media.dart';
import 'gravix_region_probe_client.dart';
import 'gravix_region_report.dart';
import 'gravix_region_sampler_isolate.dart';
import 'gravix_region_selection.dart';
import 'gravix_region_shortlist.dart';
import 'gravix_auto_region.dart' show gravixTimeZoneKey;
import 'gravix_region_snapshot.dart';
import '../gravix_log.dart';

/// Requests per region: one cold (dropped) + up to two warm. Was 4 until the
/// shortlist change (2026-10-02): the third warm sample rarely moved the minimum
/// and cost a round trip per region. Same as React 0.6.4.
const kGravixMeasureSamples = 3;
const kGravixRegionMeasurementTtl = Duration(minutes: 10);
const kGravixRegionMeasurementRefresh = Duration(minutes: 5);

/// Per-request ceiling of the default sampler. Each request is also cut when the
/// run's total budget ends.
const kGravixMeasureTimeout = Duration(milliseconds: 1500);

/// `ok` = measured (has a warm sample); `failed` = answered with an error, or not
/// at all within its request timeout; `unmeasured` = cut off by the budget, the
/// early exit or a stop before it had a warm sample -- no evidence either way.
enum GravixRegionMeasurementStatus { ok, failed, unmeasured }

/// Where [GravixRegionMeasurementResult.best] came from. `kept` = the held region,
/// within the switch margin of the fastest; `cache` = this network's cached answer
/// (no new measurement yet); `shortlist`/`est` = nothing measured, the gateway's
/// guess. Wire names = [name].
enum GravixRegionBestSource { measured, kept, cache, shortlist, est }

class GravixRegionMeasurement {
  const GravixRegionMeasurement({
    required this.entry,
    required this.rttMs,
    required this.samplesMs,
    this.connections,
    this.status,
    this.source = GravixRegionCandidateSource.all,
    this.budgetHit = false,
    this.retried = false,
  });
  final GravixRegionUrl entry;
  String get region => entry.region;
  String get url => entry.url;

  /// Minimum of the warm samples, ms; null when the region has none.
  final int? rttMs;
  bool get ok => rttMs != null;

  /// Every sample taken, the dropped first one included.
  final List<int> samplesMs;

  /// Sockets the region's probe client opened (1 = every warm sample reused the
  /// first one's connection). Null when a custom stateless [GravixRegionSampler]
  /// measured, or on web.
  final int? connections;

  final GravixRegionMeasurementStatus? status;

  /// [status], or derived from [ok] when constructed without one.
  GravixRegionMeasurementStatus get state =>
      status ?? (ok ? GravixRegionMeasurementStatus.ok : GravixRegionMeasurementStatus.failed);

  /// Why this region was probed.
  final GravixRegionCandidateSource source;

  /// Still being measured when the total budget ran out.
  final bool budgetHit;

  /// The first request got no answer and the region was asked again.
  final bool retried;
}

class GravixRegionMeasurementResult {
  const GravixRegionMeasurementResult({
    required this.measuredAt,
    required this.regions,
    this.best,
    this.error,
    this.elapsed,
    this.bestSource,
    this.mode,
    this.budget,
    this.budgetHit = false,
    this.earlyExit = false,
    this.networkKey,
    this.ttl = kGravixRegionMeasurementTtl,
    this.selectReason,
    this.challenger,
    this.bestByMedia = const {},
    this.mediaSelectReason = const {},
    this.mediaChallenger = const {},
    this.homeHeld = false,
    this.home,
    this.anchor,
    this.mediaHomeHeld = const {},
  });
  final DateTime measuredAt;

  /// 0.12.4: the media whose guarded selection held its home without a number this run
  /// (no [bestByMedia] entry): a join of that medium must not take the fastest measured
  /// region either ([homeHeld]'s rule, per medium).
  final Set<GravixRoomMedia> mediaHomeHeld;

  /// 0.12.4 (R4): the home region the guard used this run (the gateway's `shortlist[0]`
  /// when it was probed; null when the guard is off or home was not probed).
  final String? home;

  /// 0.12.4 (R4): the anchor the run's selection compared against (null = none).
  final String? anchor;

  /// The home guard decided nothing this run (home answered too little to compare, no
  /// rival had repeated evidence), so [best] is the gateway's guess = home, not a measured
  /// pick, although other regions measured `ok`. A join lookup then must not take the
  /// fastest of those (review 2026-11-30: the join went to blr1 on its one lucky sample
  /// while the run itself had held dac1).
  final bool homeHeld;

  /// Per-region media (2026-10-21): for a medium some measured region does not
  /// take, the region joins of that medium use -- the same hysteresis as [best]
  /// (an anchor per medium, a rival must win twice by the keep margin), over the
  /// regions that take it. Absent: [best] serves (it takes the medium, or no
  /// region was filtered). See [GravixRegionMeasurementResult.bestFor].
  final Map<GravixRoomMedia, GravixRegionMeasurement> bestByMedia;

  /// How [bestByMedia] was chosen, per medium.
  final Map<GravixRoomMedia, GravixRegionSelectReason> mediaSelectReason;

  /// A rival not yet confirmed, per medium.
  final Map<GravixRoomMedia, GravixRegionChallenger> mediaChallenger;

  /// The region a [media] join should prefer: [bestByMedia], else [best].
  GravixRegionMeasurement? bestFor(GravixRoomMedia? media) => (media == null ? null : bestByMedia[media]) ?? best;

  /// 0.12.5 (in-call clear of a per-media anchor): this answer without the picks of [media],
  /// each marked as held ([mediaHomeHeld]) so a join of it takes no measured pick.
  GravixRegionMeasurementResult _withoutMediaPicks(Set<GravixRoomMedia> media) => GravixRegionMeasurementResult(
    measuredAt: measuredAt,
    regions: regions,
    best: best,
    error: error,
    elapsed: elapsed,
    bestSource: bestSource,
    mode: mode,
    budget: budget,
    budgetHit: budgetHit,
    earlyExit: earlyExit,
    networkKey: networkKey,
    ttl: ttl,
    selectReason: selectReason,
    challenger: challenger,
    bestByMedia: {
      for (final e in bestByMedia.entries)
        if (!media.contains(e.key)) e.key: e.value,
    },
    mediaSelectReason: {
      for (final e in mediaSelectReason.entries)
        if (!media.contains(e.key)) e.key: e.value,
    },
    mediaChallenger: {
      for (final e in mediaChallenger.entries)
        if (!media.contains(e.key)) e.key: e.value,
    },
    homeHeld: homeHeld,
    home: home,
    anchor: anchor,
    mediaHomeHeld: {...mediaHomeHeld, ...media},
  );

  /// How the hysteresis chose [best] (gravix_region_selection.dart). Null when
  /// nothing was measured `ok`, or for an answer seeded from the cache.
  final GravixRegionSelectReason? selectReason;

  /// A rival that beat the held region in this measurement but is not yet
  /// confirmed (with [selectReason] `confirming`).
  final GravixRegionChallenger? challenger;

  /// How long sampling took (the list fetch excluded). Null when nothing was sampled.
  final Duration? elapsed;

  /// The probed regions: measured fastest first, then unmeasured, then failed.
  final List<GravixRegionMeasurement> regions;

  /// The region joins should use: the fastest, unless the held one is within the
  /// switch margin of it. With nothing measured, the gateway's guess (not [ok],
  /// see [bestSource]). Null when there is none.
  final GravixRegionMeasurement? best;
  final GravixRegionBestSource? bestSource;

  /// Why nothing was measured (the list could not be had), when that is the case.
  final String? error;

  /// How the candidates were chosen.
  final GravixRegionPlanMode? mode;

  /// The total budget this run had.
  final Duration? budget;

  /// The budget ran out with regions still being measured.
  final bool budgetHit;

  /// Stopped early: the remaining samples could not change the choice.
  final bool earlyExit;

  /// The per-network cache key this answer belongs to.
  final String? networkKey;

  /// How long this answer is trusted (`shortlist_ttl_s`, default 10 min).
  final Duration ttl;
}

/// One timed request to a region; null when it failed.
typedef GravixRegionSampler = Future<Duration?> Function(GravixRegionUrl region);

/// Makes the sampler for ONE region's samples, sending them on [client] -- the
/// region's keep-alive connection, closed by the measurement when the region is
/// done. Wrap [GravixRegionProbeClient.probe] / [GravixRegionProbeClient.verifiedProbe]
/// to change the timeout or retries without losing the connection reuse.
typedef GravixRegionSamplerFactory = GravixRegionSampler Function(GravixRegionProbeClient client);

/// Fetches the region list from the gateway's `GET /v1/regions` (regions only;
/// the pre-shortlist hook).
typedef GravixRegionListFetcher = Future<List<GravixRegionUrl>> Function(String regionsUrl);

/// Fetches the gateway's whole `GET /v1/regions` answer (shortlist, budget, ttl).
typedef GravixRegionDirectoryFetcher = Future<GravixRegionDirectory> Function(String regionsUrl);

/// Where the last region list (and the per-network answers) are kept, so a
/// start-up with the gateway unreachable still measures and a start-up on a known
/// network has an answer at once. [gravixStartRegionMeasurement] uses
/// [GravixSharedPrefsRegionListStore] (kept across launches) by default, and falls
/// back to [GravixMemoryRegionListStore] (this process only) when
/// shared_preferences is unavailable.
abstract class GravixRegionListStore {
  String? read(String key);
  void write(String key, String value);
}

class GravixMemoryRegionListStore implements GravixRegionListStore {
  final _m = <String, String>{};
  @override
  String? read(String key) => _m[key];
  @override
  void write(String key, String value) => _m[key] = value;
}

/// A [GravixRegionListStore] backed by shared_preferences, so the region list
/// survives an app restart: a cold start with the gateway unreachable still
/// measures the regions it saw last time.
///
/// Reads are synchronous (shared_preferences keeps a cache); writes are
/// written through in the background and never throw.
class GravixSharedPrefsRegionListStore implements GravixRegionListStore {
  GravixSharedPrefsRegionListStore(this._prefs);

  /// With the app's shared preferences instance.
  static Future<GravixSharedPrefsRegionListStore> create() async =>
      GravixSharedPrefsRegionListStore(await SharedPreferences.getInstance());

  final SharedPreferences _prefs;

  @override
  String? read(String key) {
    try {
      return _prefs.getString(key);
    } catch (_) {
      return null; // a non-string value under our key: treat as absent
    }
  }

  @override
  void write(String key, String value) {
    unawaited(
      _prefs
          .setString(key, value)
          .then((_) {}, onError: (Object e) => gravixDebugPrint('region list not persisted: $e')),
    );
  }
}

final GravixRegionListStore _defaultStore = GravixMemoryRegionListStore();
Future<GravixRegionListStore>? _defaultPersistentStore;

/// The store [gravixStartRegionMeasurement] uses when none is passed: shared
/// preferences when the plugin answers, else the in-process store.
Future<GravixRegionListStore> _persistentStore() =>
    _defaultPersistentStore ??= GravixSharedPrefsRegionListStore.create()
        .timeout(const Duration(seconds: 2))
        .then<GravixRegionListStore>(
          (s) => s,
          onError: (Object e) {
            gravixDebugPrint('shared_preferences unavailable ($e): region list kept for this process only');
            return _defaultStore;
          },
        );

@visibleForTesting
void gravixResetDefaultRegionListStore() => _defaultPersistentStore = null;
GravixRegionMeasurementResult? _held;

typedef _RegionRtt = ({String region, String url, int rttMs});

Map<String, Object?> _rttJson(_RegionRtt r) => {'region': r.region, 'url': r.url, 'rttMs': r.rttMs};

_RegionRtt? _rttFrom(Object? b) => b is Map && b['region'] is String && b['url'] is String && b['rttMs'] is int
    ? (region: b['region'] as String, url: b['url'] as String, rttMs: b['rttMs'] as int)
    : null;

/// Per-network state (in memory, and in the store when there is one).
class _NetworkState {
  _NetworkState({
    required this.known,
    required this.cursor,
    required this.measuredAt,
    required this.ttl,
    this.best,
    this.regions = const [],
    this.anchor,
    this.anchorAt,
    this.challenger,
    this.mediaAnchors = const {},
    this.mediaChallengers = const {},
    this.videoExtra = const [],
    this.videoExtraAt,
  });
  final List<String> known;

  /// Video regions outside the plan, measured in the background because the fastest region is
  /// audio-only ([_gravixProbeOtherVideoRegions]): wire `videoExtra` / `videoExtraAtMs`.
  final List<_RegionRtt> videoExtra;
  final DateTime? videoExtraAt;

  bool videoExtraFreshAt(DateTime now) => videoExtraAt != null && now.difference(videoExtraAt!) <= ttl;

  /// Per-medium anchors (2026-10-21): wire `mediaAnchors: {video: {region, url,
  /// rttMs, atMs}}`, and `mediaChallengers: {video: {region, wins}}` -- the same
  /// keys in every SDK (the shared fixture seeds them).
  final Map<GravixRoomMedia, ({_RegionRtt rtt, DateTime at})> mediaAnchors;
  final Map<GravixRoomMedia, GravixRegionChallenger> mediaChallengers;

  /// The anchor of [m], while it is within its life: [kGravixRegionAnchorLife], or [awayLife]
  /// for one on a region other than [home], the medium's own home (0.12.5, as [liveAnchor];
  /// null [home] = the 12 h life for any).
  _RegionRtt? liveMediaAnchor(GravixRoomMedia m, DateTime now, {String? home, Duration? awayLife}) {
    final a = mediaAnchors[m];
    if (a == null) return null;
    final life = home != null && awayLife != null && a.rtt.region != home && awayLife < kGravixRegionAnchorLife
        ? awayLife
        : kGravixRegionAnchorLife;
    return now.difference(a.at) <= life ? a.rtt : null;
  }

  final int cursor;
  final DateTime measuredAt;
  final Duration ttl;
  final _RegionRtt? best;

  /// Every region the last measuring run measured `ok`, fastest first: a start-up
  /// seeded from this cache has the whole picture, so the join's keep-pinned and
  /// home-region rules can compare (with only [best] they could not, and the
  /// lookup moved to [best] whatever the pinned / home region measured).
  final List<_RegionRtt> regions;

  /// The last good region, kept for [kGravixRegionAnchorLife] (see
  /// gravix_region_selection.dart), and when it was last confirmed.
  final _RegionRtt? anchor;
  final DateTime? anchorAt;

  /// A rival that beat the anchor in the previous measurement(s).
  final GravixRegionChallenger? challenger;

  bool freshAt(DateTime now) => now.difference(measuredAt) <= ttl;

  _NetworkState withVideo({
    required List<_RegionRtt> extra,
    required DateTime? extraAt,
    required Map<GravixRoomMedia, ({_RegionRtt rtt, DateTime at})> anchors,
    required Map<GravixRoomMedia, GravixRegionChallenger> challengers,
  }) => _NetworkState(
    known: known,
    cursor: cursor,
    measuredAt: measuredAt,
    ttl: ttl,
    best: best,
    regions: regions,
    anchor: anchor,
    anchorAt: anchorAt,
    challenger: challenger,
    mediaAnchors: anchors,
    mediaChallengers: challengers,
    videoExtra: extra,
    videoExtraAt: extraAt,
  );

  /// The anchor, while it is within its life: [kGravixRegionAnchorLife], or [awayLife] for an
  /// anchor on a region other than [home] (0.12.4; null [home] = the 12 h life for any).
  _RegionRtt? liveAnchor(DateTime now, {String? home, Duration? awayLife}) {
    if (anchor == null || anchorAt == null) return null;
    final life = home != null && awayLife != null && anchor!.region != home && awayLife < kGravixRegionAnchorLife
        ? awayLife
        : kGravixRegionAnchorLife;
    return now.difference(anchorAt!) <= life ? anchor : null;
  }

  /// A copy with the anchor, its votes and the fresh answer dropped (0.12.4 in-call clear).
  /// 0.12.5: [anchors] / [challengers] = the per-media ones to keep (default: all, as 0.12.4).
  _NetworkState withoutAnchor({
    Map<GravixRoomMedia, ({_RegionRtt rtt, DateTime at})>? anchors,
    Map<GravixRoomMedia, GravixRegionChallenger>? challengers,
  }) => _NetworkState(
    known: known,
    cursor: cursor,
    measuredAt: DateTime.fromMillisecondsSinceEpoch(0),
    ttl: ttl,
    mediaAnchors: anchors ?? mediaAnchors,
    mediaChallengers: challengers ?? mediaChallengers,
    videoExtra: videoExtra,
    videoExtraAt: videoExtraAt,
  );

  String encode() => json.encode({
    'known': known,
    'cursor': cursor,
    'measuredAtMs': measuredAt.millisecondsSinceEpoch,
    'ttlMs': ttl.inMilliseconds,
    if (best != null) 'best': _rttJson(best!),
    if (regions.isNotEmpty) 'regions': [for (final r in regions) _rttJson(r)],
    if (anchor != null && anchorAt != null) 'anchor': {..._rttJson(anchor!), 'atMs': anchorAt!.millisecondsSinceEpoch},
    if (challenger != null) 'challenger': challenger!.toJson(),
    if (mediaAnchors.isNotEmpty)
      'mediaAnchors': {
        for (final e in mediaAnchors.entries)
          e.key.name: {..._rttJson(e.value.rtt), 'atMs': e.value.at.millisecondsSinceEpoch},
      },
    if (mediaChallengers.isNotEmpty)
      'mediaChallengers': {for (final e in mediaChallengers.entries) e.key.name: e.value.toJson()},
    if (videoExtraAt != null) ...{
      'videoExtra': [for (final r in videoExtra) _rttJson(r)],
      'videoExtraAtMs': videoExtraAt!.millisecondsSinceEpoch,
    },
  });

  static _NetworkState? decode(String raw) {
    try {
      final m = json.decode(raw);
      if (m is! Map || m['measuredAtMs'] is! int || m['known'] is! List) return null;
      final a = m['anchor'];
      final anchor = _rttFrom(a);
      final regs = m['regions'];
      return _NetworkState(
        known: [
          for (final k in m['known'] as List)
            if (k is String) k,
        ],
        cursor: m['cursor'] is int ? m['cursor'] as int : 0,
        measuredAt: DateTime.fromMillisecondsSinceEpoch(m['measuredAtMs'] as int),
        ttl: Duration(milliseconds: m['ttlMs'] is int ? m['ttlMs'] as int : kGravixRegionMeasurementTtl.inMilliseconds),
        best: _rttFrom(m['best']),
        regions: [
          if (regs is List)
            for (final r in regs)
              if (_rttFrom(r) != null) _rttFrom(r)!,
        ],
        anchor: anchor != null && a is Map && a['atMs'] is int ? anchor : null,
        anchorAt: anchor != null && a is Map && a['atMs'] is int
            ? DateTime.fromMillisecondsSinceEpoch(a['atMs'] as int)
            : null,
        challenger: GravixRegionChallenger.fromJson(m['challenger']),
        mediaAnchors: {
          if (m['mediaAnchors'] is Map)
            for (final e in (m['mediaAnchors'] as Map).entries)
              if (GravixRoomMedia.values.asNameMap()[e.key] != null &&
                  _rttFrom(e.value) != null &&
                  (e.value as Map)['atMs'] is int)
                GravixRoomMedia.values.asNameMap()[e.key]!: (
                  rtt: _rttFrom(e.value)!,
                  at: DateTime.fromMillisecondsSinceEpoch((e.value as Map)['atMs'] as int),
                ),
        },
        mediaChallengers: {
          if (m['mediaChallengers'] is Map)
            for (final e in (m['mediaChallengers'] as Map).entries)
              if (GravixRoomMedia.values.asNameMap()[e.key] != null && GravixRegionChallenger.fromJson(e.value) != null)
                GravixRoomMedia.values.asNameMap()[e.key]!: GravixRegionChallenger.fromJson(e.value)!,
        },
        videoExtra: [
          if (m['videoExtra'] is List)
            for (final r in m['videoExtra'] as List)
              if (_rttFrom(r) != null) _rttFrom(r)!,
        ],
        videoExtraAt: m['videoExtraAtMs'] is int
            ? DateTime.fromMillisecondsSinceEpoch(m['videoExtraAtMs'] as int)
            : null,
      );
    } catch (_) {
      return null;
    }
  }
}

final _memoryStates = <String, _NetworkState>{};

/// 0.12.4: per network state key, a region whose anchor an in-call watch cleared, until when
/// ([gravixClearAwayAnchor]). Runs before then do not take it back as the anchor through the
/// fresh answer / held result; a run that picks it again by the guard's rules ends it.
final _clearedAway = <String, ({String region, DateTime until})>{};

/// The last run's state key and store, for [gravixClearAwayAnchor].
String? _lastStateKey;
GravixRegionListStore? _lastStateStore;

/// 0.12.4 (R4c): the connected [region] is not home and its media round trip stayed high
/// ([GravixRegionHomeGuard.clearAwayAnchorOnHighRtt]): drop it as this network's anchor, its
/// votes and the fresh / held answer, so the NEXT join re-decides (home, by the guard). The
/// call itself is not moved. [reason] goes into the log line. True when something was
/// cleared. Never throws.
bool gravixClearAwayAnchor(String region, {String reason = 'in-call-rtt'}) {
  try {
    final sKey = _lastStateKey;
    final home = gravixLastRegionShortlist().firstOrNull;
    if (sKey == null || home == null || region == home) {
      GravixRegionLog.step('guard', 'clear anchor=$region skipped cause=${sKey == null ? 'no-run' : 'home'}');
      return false;
    }
    final state = _memoryStates[sKey];
    final held = gravixRegionMeasurement();
    _clearedAway[sKey] = (region: region, until: DateTime.now().add(GravixRegionHomeGuard.awayAnchorLife));
    // 0.12.5: the per-media anchors on [region] too (0.12.4 kept them, so a video join went
    // straight back). Never one on its medium's own home: in the Gulf split the video home
    // (blr1) is not the main home (doh1, audio-only). `everyPath = false` = 0.12.4.
    final mediaOn = GravixRegionHomeGuard.enabled && GravixRegionHomeGuard.everyPath;
    final dir = GravixRegionDirectory(regions: gravixLastRegionDirectory(), shortlist: gravixLastRegionShortlist());
    final awayFor = <GravixRoomMedia>{
      if (mediaOn)
        for (final m in GravixRoomMedia.values)
          if (gravixFallbackRegion(dir, media: m)?.entry.region != region) m,
    };
    final dropAnchors = <GravixRoomMedia>{
      if (state != null)
        for (final m in awayFor)
          if (state.mediaAnchors[m]?.rtt.region == region) m,
    };
    final dropVotes = <GravixRoomMedia>{
      ...dropAnchors,
      if (state != null)
        for (final m in awayFor)
          if (state.mediaChallengers[m]?.region == region) m,
    };
    final mainHit = state != null && (state.anchor?.region == region || state.best?.region == region);
    if (state != null && (mainHit || dropAnchors.isNotEmpty || dropVotes.isNotEmpty)) {
      final anchors = {
        for (final e in state.mediaAnchors.entries)
          if (!dropAnchors.contains(e.key)) e.key: e.value,
      };
      final challengers = {
        for (final e in state.mediaChallengers.entries)
          if (!dropVotes.contains(e.key)) e.key: e.value,
      };
      // a media-only hit keeps the main anchor and the fresh main answer as they are
      final next = mainHit
          ? state.withoutAnchor(anchors: anchors, challengers: challengers)
          : state.withVideo(
              extra: state.videoExtra,
              extraAt: state.videoExtraAt,
              anchors: anchors,
              challengers: challengers,
            );
      _memoryStates[sKey] = next;
      try {
        _lastStateStore?.write(sKey, next.encode());
      } catch (_) {
        // the memory copy still serves this process
      }
    }
    final heldMedia = <GravixRoomMedia>{
      if (held != null)
        for (final m in awayFor)
          if (held.bestByMedia[m]?.region == region) m,
    };
    if (held != null && held.best?.region == region) {
      _held = null;
    } else if (held != null && heldMedia.isNotEmpty) {
      // The main answer is on another region: only the media picks on [region] go. A join of
      // that medium then takes no measured pick (mediaHomeHeld's rule), not the fastest.
      _held = held._withoutMediaPicks(heldMedia);
    }
    final mediaCleared = {...dropAnchors, ...heldMedia};
    GravixRegionLog.step(
      'guard',
      'clear anchor=$region home=$home cause=$reason held=${held?.best?.region == region ? 'dropped' : 'kept'}'
          '${mediaCleared.isEmpty ? '' : ' media=${mediaCleared.map((m) => m.name).join(',')}'}',
    );
    return true;
  } catch (e) {
    GravixRegionLog.step('guard', 'clear anchor=$region fail reason=${e.runtimeType}');
    return false;
  }
}

@visibleForTesting
void gravixClearRegionMeasurement() {
  _homeWarmInRun = null;
  _homeFirstWarmInRun = null;
  _homeFirstWarmListeners.clear();
  _homeFastInRun = null;
  _awayAnchorInRun = null;
  _runSampleListeners.clear();
  _held = null;
  _memoryStates.clear();
  _clearedAway.clear();
  _lastStateKey = null;
  _lastStateStore = null;
  gravixClearRegionMedia();
  // 0.9.0: a test's handle must not make the next test's joins wait for it
  _activeHandle = null;
}

/// 0.9.0 (2026-11-08): the handle [gravixStartRegionMeasurement] started last,
/// while it is not stopped. A join with nothing fresh measured waits for its run
/// (gravix_region_join_wait.dart); none registered = no wait, as before 0.9.0.
GravixRegionMeasurementHandle? _activeHandle;

/// See [_activeHandle]. Null when the app never started a measurement, or
/// stopped it.
GravixRegionMeasurementHandle? gravixActiveRegionMeasurement() => _activeHandle;

final StreamController<GravixRegionMeasurementResult> _runs = StreamController.broadcast();

/// 0.9.0: every finished [gravixMeasureRegions] run, after joins can see its
/// answer ([gravixRegionMeasurement]). A connected Room listens for the latency
/// move (RoomOptions.recovery.latencyRegionMove).
Stream<GravixRegionMeasurementResult> get gravixRegionMeasurementRuns => _runs.stream;

/// 0.9.0: the last answer held, fresh or not (a join tells `stale` from
/// `no-measurement` by it). Joins use [gravixRegionMeasurement].
GravixRegionMeasurementResult? gravixHeldRegionMeasurement() => _held;

/// 0.12.5: the run under way answers "home, warm and not led" here (null: no run sampling).
/// Owned by [gravixMeasureRegions]: set once its tracks exist, dropped when sampling ends.
({GravixRegionUrl entry, int rttMs})? Function()? _homeWarmInRun;

/// 0.12.5 (GravixFirstJoin.earlySignalConnect): home's first warm sample of the run under
/// way (null: no run sampling, or home has none yet), and who is told when it comes in.
({GravixRegionUrl entry, int rttMs})? _homeFirstWarmInRun;
final _homeFirstWarmListeners = <void Function(GravixRegionUrl home, int rttMs)>[];

/// 0.12.5: the home region (the guard's home, probed this run) and its first warm sample,
/// while a measurement run is sampling and home has answered warm. Unlike
/// [gravixRegionRunHomeWarm] a rival ahead does not matter. Null otherwise.
({GravixRegionUrl entry, int rttMs})? gravixRegionRunHomeFirstWarm() => _homeFirstWarmInRun;

({GravixRegionUrl entry, int rttMs})? Function(GravixRoomMedia? media)? _homeFastInRun;
final _runSampleListeners = <void Function()>[];

/// 0.13.0 (GravixFirstJoin.homeFastPick): a measurement run is sampling now, its home
/// region has [GravixFirstJoin.homeFastSamples] warm samples, the best of them at or under
/// [GravixFirstJoin.homeFastMaxRtt], and no sampled rival is ahead of it by the keep
/// margin ([gravixRegionRunHomeWarm]): home and that rtt. Null otherwise.
///
/// Null too while this network's stored anchor (the main one, or the one of [media];
/// unknown = video) is on another region than home: the anchor wins, the run decides.
({GravixRegionUrl entry, int rttMs})? gravixRegionRunHomeFast({GravixRoomMedia? media}) {
  try {
    return _homeFastInRun?.call(media);
  } catch (_) {
    return null;
  }
}

({String region, String url, int rttMs})? Function(GravixRoomMedia? media)? _awayAnchorInRun;

/// 0.13.0: while a measurement run is sampling: this network's stored anchor (the one of
/// [media], unknown = video; else the main one), still within its life, when it is on
/// another region than the home region. Null otherwise.
({String region, String url, int rttMs})? gravixRegionRunAwayAnchor({GravixRoomMedia? media}) {
  try {
    return _awayAnchorInRun?.call(media);
  } catch (_) {
    return null;
  }
}

/// 0.13.0: [listener] is called after every sample of the measurement run under way.
void gravixAddRegionRunSampleListener(void Function() listener) => _runSampleListeners.add(listener);

void gravixRemoveRegionRunSampleListener(void Function() listener) => _runSampleListeners.remove(listener);

/// 0.12.5: [listener] is called once per measurement run, when home's first warm sample
/// comes in. Remove it with [gravixRemoveHomeFirstWarmListener].
void gravixAddHomeFirstWarmListener(void Function(GravixRegionUrl home, int rttMs) listener) =>
    _homeFirstWarmListeners.add(listener);

void gravixRemoveHomeFirstWarmListener(void Function(GravixRegionUrl home, int rttMs) listener) =>
    _homeFirstWarmListeners.remove(listener);

/// 0.12.5: a measurement run is sampling now, its home region (the guard's home: the
/// gateway's nearest region, probed this run) already has a warm sample, and no other
/// region sampled so far beats home's best by the keep margin ([gravixSwitchMargin]).
/// The entry and home's best warm sample so far, for a join whose wait ran out
/// (gravixHomeWarmJoinRegion). Null with the guard off, no run sampling, home not
/// answered yet, or a rival ahead. Never throws.
({GravixRegionUrl entry, int rttMs})? gravixRegionRunHomeWarm() {
  try {
    return _homeWarmInRun?.call();
  } catch (_) {
    return null;
  }
}

/// The current answer, when fresh.
GravixRegionMeasurementResult? gravixRegionMeasurement({DateTime? now}) {
  final held = _held;
  if (held == null || (now ?? DateTime.now()).difference(held.measuredAt) > held.ttl) {
    return null;
  }
  return held;
}

Future<GravixRegionDirectory> _defaultFetchDirectory(String regionsUrl) async {
  final response = await sdkHttpGet(Uri.parse(regionsUrl)).timeout(const Duration(seconds: 5));
  if (response.statusCode == 404) {
    return const GravixRegionDirectory(regions: []); // no list configured: nothing to measure
  }
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw StateError('region list answered ${response.statusCode}');
  }
  return GravixRegionDirectory.fromJson(json.decode(response.body));
}

/// The default sampler: one request on [client], timed; null when it failed,
/// timed out ([timeout]) or the probe endpoint named another region.
GravixRegionSampler gravixDefaultRegionSampler(
  GravixRegionProbeClient client, {
  Duration timeout = kGravixMeasureTimeout,
}) => (GravixRegionUrl r) async {
  final watch = Stopwatch()..start();
  try {
    final probeUrl = r.probeUrl;
    if (probeUrl != null) {
      final named = await client.verifiedProbe(probeUrl).timeout(timeout);
      if (named != null && named != r.region) return null; // a misrouted region never wins
    } else {
      await client.probe(r.url).timeout(timeout);
    }
    return watch.elapsed;
  } catch (_) {
    return null;
  }
};

/// The network type for the default budget and cache key: `wifi`, `cellular`,
/// `ethernet` or `unknown`.
typedef GravixRegionNetworkReader = Future<String?> Function();

Future<List<ConnectivityResult>?> _connectivity() async {
  try {
    return await Connectivity().checkConnectivity().timeout(const Duration(seconds: 1));
  } catch (_) {
    return null;
  }
}

/// The per-network cache key for a connectivity reading: the network type, plus
/// `+vpn` while a VPN is up.
///
/// Field 2026-10-04: a tester in Saudi Arabia on mobile data measured doh1 for
/// five sessions, then turned a VPN on (exit: a hosting network in Canada). The
/// measurement through the VPN correctly picked nyc1 -- the packets left from
/// Canada -- but VPN on and VPN off were both `cellular`, so after the VPN went
/// off the nyc1 answer (~300 ms from Saudi) was still this network's cached
/// answer for up to 10 minutes and the anchor the next measurement had to beat.
/// Android reports a VPN as its own transport next to the underlying one
/// (connectivity_plus: `[mobile, vpn]`), so the two now cache apart.
String gravixRegionNetworkKeyFrom(List<ConnectivityResult> results) {
  final type = gravixNetworkTypeFrom(results);
  return results.contains(ConnectivityResult.vpn) ? '$type+vpn' : type;
}

GravixRegionMeasurementResult? _resultFromState(
  _NetworkState s,
  String networkKey, {
  bool Function(GravixRoomMedia media)? mediaLive,
}) {
  final b = s.best;
  if (b == null) return null;
  GravixRegionMeasurement toM(_RegionRtt r) => GravixRegionMeasurement(
    entry: GravixRegionUrl(region: r.region, url: r.url),
    rttMs: r.rttMs,
    samplesMs: const [],
    status: GravixRegionMeasurementStatus.ok,
    source: GravixRegionCandidateSource.cache,
  );
  final m = toM(b);
  // Every region measured last time (fastest first), [best] first: the join's
  // keep-pinned and home-region rules need the others' numbers too.
  final others = [
    for (final r in s.regions)
      if (r.region != b.region) toM(r),
  ];
  return GravixRegionMeasurementResult(
    measuredAt: s.measuredAt,
    regions: [m, ...others],
    best: m,
    // 0.12.5: not a per-media anchor that ran out of its away life ([mediaLive])
    bestByMedia: {
      for (final e in s.mediaAnchors.entries)
        if (mediaLive == null || mediaLive(e.key)) e.key: toM(e.value.rtt),
    },
    bestSource: GravixRegionBestSource.cache,
    networkKey: networkKey,
    ttl: s.ttl,
  );
}

/// 0.12.5 ([GravixFirstJoin.directorySnapshot]): samples of the snapshot's regions taken
/// while the `/v1/regions` fetch is out. Events are kept until the run, with the live
/// directory in hand, attaches its tracks ([attach]); then they flow through. The same
/// samplers as the run: the helper isolate when it can be used, else this isolate.
class _EarlySampling {
  _EarlySampling._(this.regions);
  final List<GravixRegionUrl> regions;
  final _buffer = <GravixRegionSampleEvent>[];
  void Function(GravixRegionSampleEvent e)? _listener;
  GravixRegionSamplingRun? _iso;
  final _clients = <GravixRegionProbeClient>[];
  bool _stopped = false;
  bool _ended = false;
  String via = 'main';
  final watch = Stopwatch()..start();

  static _EarlySampling start(
    List<GravixRegionUrl> regions, {
    GravixRegionSampler? sampler,
    GravixRegionSamplerFactory? samplerFor,
  }) {
    final e = _EarlySampling._(List.unmodifiable(regions));
    final isolate =
        sampler == null &&
        samplerFor == null &&
        GravixRegionMeasureIsolate.enabled &&
        gravixRegionIsolateUnavailable() == null;
    if (isolate) {
      e.via = 'isolate';
      unawaited(
        gravixStartRegionSamplingIsolate(
          regions: e.regions,
          samples: kGravixMeasureSamples,
          timeout: kGravixMeasureTimeout,
          concurrency: e.regions.length,
          budget: kGravixMeasureBudgetCellular,
          onEvent: e._emit,
          onExit: () => e._emit(const GravixRegionSampleEvent(-1, GravixRegionSampleEventKind.complete)),
        ).then(
          (run) {
            if (e._stopped) {
              run.stop();
            } else {
              e._iso = run;
            }
          },
          onError: (Object _) {
            // the isolate could not start: this isolate samples instead
            e.via = 'main';
            if (!e._stopped) e._runMain(sampler, samplerFor);
          },
        ),
      );
    } else {
      e._runMain(sampler, samplerFor);
    }
    return e;
  }

  void _runMain(GravixRegionSampler? sampler, GravixRegionSamplerFactory? samplerFor) {
    Future<void> one(int i) async {
      final client = sampler == null ? GravixRegionProbeClient() : null;
      if (client != null) _clients.add(client);
      try {
        final sample = sampler ?? (samplerFor ?? gravixDefaultRegionSampler)(client!);
        var got = 0;
        var retried = false;
        for (var n = 0; n < kGravixMeasureSamples && !_stopped; n++) {
          Duration? d;
          try {
            d = await sample(regions[i]);
          } catch (_) {
            d = null;
          }
          if (_stopped) return;
          if (d == null) {
            if (got == 0 && !retried) {
              retried = true;
              n--;
              _emit(GravixRegionSampleEvent(i, GravixRegionSampleEventKind.retry));
              continue;
            }
            _emit(GravixRegionSampleEvent(i, GravixRegionSampleEventKind.failed));
            return;
          }
          got++;
          _emit(GravixRegionSampleEvent(i, GravixRegionSampleEventKind.sample, elapsed: d));
        }
        _emit(GravixRegionSampleEvent(i, GravixRegionSampleEventKind.done));
      } catch (_) {
        _emit(GravixRegionSampleEvent(i, GravixRegionSampleEventKind.failed));
      }
    }

    unawaited(
      Future.wait([
        for (var i = 0; i < regions.length; i++) one(i),
      ]).then((_) => _emit(const GravixRegionSampleEvent(-1, GravixRegionSampleEventKind.complete))),
    );
  }

  void _emit(GravixRegionSampleEvent e) {
    if (_stopped || _ended) return;
    if (e.index < 0) _ended = true;
    final l = _listener;
    if (l != null) {
      l(e);
    } else {
      _buffer.add(e);
    }
  }

  /// The index of the snapshot region that is [live]: the same url and the same probe
  /// endpoint (a sample timed elsewhere is not that entry's sample), or -1.
  int indexOf(GravixRegionUrl live) {
    final n = gravixNormalizeRegionUrl(live.url);
    return regions.indexWhere(
      (r) => gravixNormalizeRegionUrl(r.url) == n && (r.probeUrl ?? '') == (live.probeUrl ?? ''),
    );
  }

  /// What was sampled so far, then every later event to [listener].
  List<GravixRegionSampleEvent> attach(void Function(GravixRegionSampleEvent e) listener) {
    _listener = listener;
    final kept = List<GravixRegionSampleEvent>.of(_buffer);
    _buffer.clear();
    return kept;
  }

  void stop() {
    if (_stopped) return;
    _stopped = true;
    _iso?.stop();
    for (final c in _clients) {
      c.close();
    }
  }
}

// When the directory saved under [key] was saved (0.12.5); the epoch when unknown (a copy
// saved by an older SDK: as old as can be).
DateTime _savedDirectoryAt(GravixRegionListStore st, String key) {
  try {
    final ms = int.tryParse(st.read('$key:at') ?? '');
    if (ms != null) return DateTime.fromMillisecondsSinceEpoch(ms);
  } catch (_) {
    // unknown
  }
  return DateTime.fromMillisecondsSinceEpoch(0);
}

// The device time zone the directory under [key] was saved in (0.15.0); null: unknown.
String? _savedDirectoryZone(GravixRegionListStore st, String key) {
  try {
    final z = st.read('$key:tz');
    return z == null || z.isEmpty ? null : z;
  } catch (_) {
    return null;
  }
}

class _Track {
  _Track(this.entry, this.source);
  final GravixRegionUrl entry;
  final GravixRegionCandidateSource source;
  final samples = <int>[];
  bool failed = false;
  bool done = false;
  bool retried = false;
  GravixRegionProbeClient? client;

  /// Sockets the helper isolate's probe client for this region had opened (0.9.1).
  int? isolateConnections;
}

/// Measures the planned regions in parallel within the total budget (each on its
/// own keep-alive connection, its samples one after another), and remembers the
/// answer for `connect()`. Never throws. A run with no list, or in which no region
/// answered, keeps a fresh MEASURED answer for this network until its TTL; a
/// gateway guess (`bestSource` shortlist/est) is held only when there is none.
///
/// [samplerFor] (default [gravixDefaultRegionSampler]) makes each region's sampler
/// on that region's [GravixRegionProbeClient]. [sampler], when given, is used
/// instead for every sample with no client (the pre-0.4.6 stateless hook: it gets
/// no connection reuse unless it keeps its own). With neither (0.9.1), the default
/// sampler runs in a helper isolate on dart:io, so a busy app isolate does not
/// delay its timestamps ([GravixRegionMeasureIsolate]).
///
/// [budget]: total time, default the gateway's `probe_budget_ms`, else
/// [kGravixMeasureBudget] ([kGravixMeasureBudgetCellular] on cellular).
/// [currentRegion]: the region joins use now when the app holds one (its own
/// cache); default this network's cached answer. Probed even when the plan leaves
/// it out. [networkKey]: the per-network cache key, default the network type; use
/// [gravixRegionNetworkKey] to add an SSID / carrier (hashed). [shortlist]: with
/// [regionUrls], the regions to probe.
Future<GravixRegionMeasurementResult> gravixMeasureRegions({
  String? regionsUrl,
  List<GravixRegionUrl>? regionUrls,
  List<String>? shortlist,
  GravixRegionSampler? sampler,
  GravixRegionSamplerFactory? samplerFor,
  GravixRegionListFetcher? fetchList,
  GravixRegionDirectoryFetcher? fetchDirectory,
  GravixRegionListStore? store,
  Duration? budget,
  String? currentRegion,
  GravixRegionNetworkReader? networkKey,
  GravixRegionNetworkReader? networkType,
}) async {
  // One connectivity reading serves both the type (budget) and the cache key,
  // unless the app supplied either.
  final connF = networkType != null && networkKey != null ? Future.value(null) : _connectivity();
  final netTypeF = networkType != null
      ? networkType().then((v) => v, onError: (Object _) => null)
      : connF.then((c) => c == null ? 'unknown' : gravixNetworkTypeFrom(c));
  final netKeyF = networkKey != null
      ? networkKey().then((v) => v, onError: (Object _) => null)
      : networkType != null
      ? netTypeF // an app that names the type keys by it (pre-VPN behaviour)
      : connF.then((c) => c == null ? 'unknown' : gravixRegionNetworkKeyFrom(c));

  GravixRegionDirectory dir;
  DateTime? dirAt; // null: answered now
  String? dirZone; // 0.15.0: the device time zone of the directory (saved copy: when saved)
  _EarlySampling? early;
  try {
    if (regionUrls != null) {
      dir = GravixRegionDirectory(regions: regionUrls, shortlist: shortlist);
    } else if (regionsUrl != null) {
      final st = store ?? _defaultStore;
      final key = 'gravix.regions:$regionsUrl';
      // 0.12.5 (GravixFirstJoin.directorySnapshot): nothing persisted and nothing known
      // (the first run of an install): the snapshot's regions are sampled from now, while
      // the fetch below is out. The live answer still decides everything.
      try {
        if (GravixFirstJoin.directorySnapshot && gravixLastRegionDirectory().isEmpty && st.read(key) == null) {
          final snap = gravixRegionSnapshotFor(regionsUrl);
          if (snap != null && snap.isNotEmpty) {
            early = _EarlySampling.start(snap, sampler: sampler, samplerFor: samplerFor);
            GravixRegionLog.step(
              'snapshot',
              'sampling ${snap.map((r) => r.region).join(',')} before the directory cause=nothing-persisted via=${early.via}',
            );
          }
        }
      } catch (_) {
        early = null;
      }
      // 0.9.0: a repeat launch knows the last directory (its `est_rtt_ms`, `media`)
      // before the fetch answers: a join that stops waiting for this run still has
      // the estimates for its fallback (gravix_region_join_wait.dart).
      if (gravixLastRegionDirectory().isEmpty) {
        try {
          final saved = st.read(key);
          final d = saved == null ? null : GravixRegionDirectory.fromJson(json.decode(saved));
          if (d != null) {
            gravixNoteRegionDirectory(
              d.regions,
              shortlist: d.shortlist,
              at: _savedDirectoryAt(st, key),
              console: gravixIsConsoleRegionsUrl(regionsUrl),
              timeZone: _savedDirectoryZone(st, key),
            );
          }
        } catch (_) {
          // a bad saved copy: the fetch decides
        }
      }
      try {
        if (fetchList != null && fetchDirectory == null) {
          dir = GravixRegionDirectory(regions: await fetchList(regionsUrl));
        } else {
          dir = await (fetchDirectory ?? _defaultFetchDirectory)(regionsUrl);
        }
        // The whole answer (shortlist, budget, ttl), so an offline start plans the same way.
        if (dir.regions.isNotEmpty) {
          st.write(key, json.encode(dir.toJson()));
          // 0.12.5: when, so a copy read back later is not taken for a fresh answer
          st.write('$key:at', '${DateTime.now().millisecondsSinceEpoch}');
          // 0.15.0: and where (the device time zone), for the 48 h same-place rule
          final zone = gravixTimeZoneKey();
          if (zone != null) st.write('$key:tz', zone);
          dirZone = zone;
        }
      } catch (e) {
        // Gateway unreachable: the list this device saw last. Never on the join path.
        final saved = st.read(key);
        final d = saved == null ? null : GravixRegionDirectory.fromJson(json.decode(saved));
        if (d == null || d.regions.isEmpty) rethrow;
        dir = d;
        dirAt = _savedDirectoryAt(st, key);
        dirZone = _savedDirectoryZone(st, key);
        early?.stop();
        early = null;
      }
    } else {
      throw ArgumentError('gravixMeasureRegions needs regionUrls or regionsUrl');
    }
  } catch (e) {
    final msg = e.toString();
    // the snapshot is never the directory: its samples are dropped with the run
    if (early != null) GravixRegionLog.step('snapshot', 'dropped cause=no-live-directory(${e.runtimeType})');
    early?.stop();
    GravixRegionLog.step('select', '-> none reason=no-directory cause=${e.runtimeType}');
    return GravixRegionMeasurementResult(
      measuredAt: DateTime.now(),
      regions: const [],
      error: msg.length > 200 ? msg.substring(0, 200) : msg,
    );
  }

  // What each region allows (`media`), for the join's media filter: a lookup
  // there, never a fetch (gravix_region_media.dart).
  gravixNoteRegionDirectory(
    dir.regions,
    shortlist: dir.shortlist,
    at: dirAt,
    console: regionsUrl != null && gravixIsConsoleRegionsUrl(regionsUrl),
    timeZone: regionUrls != null ? null : dirZone,
  );
  final mediaLimited = [
    for (final r in dir.regions)
      if (r.media != null) '${r.region}(${r.media!.join('+')})',
  ];
  if (mediaLimited.isNotEmpty) GravixRegionLog.step('directory', 'media-limited ${mediaLimited.join(' ')}');

  final netType = (await netTypeF) ?? 'unknown';
  final rawKey = await netKeyF;
  final netKey = rawKey == null || rawKey.isEmpty ? netType : rawKey;
  final sKey = 'gravix.regionState:${regionsUrl ?? 'app'}:$netKey';
  // Per-network answers live in memory, and in [store] when the app (or
  // gravixStartRegionMeasurement's shared-preferences default) gave one.
  final savedState = store?.read(sKey);
  final state = _memoryStates[sKey] ?? (savedState == null ? null : _NetworkState.decode(savedState));
  final ttl = dir.shortlistTtl ?? kGravixRegionMeasurementTtl;
  final stateFresh = state != null && state.freshAt(DateTime.now());

  // The anchor: the region joins use now on this network. Kept for hours, not
  // just while the answer is fresh (gravix_region_selection.dart).
  final nowAtStart = DateTime.now();
  // The home guard (gravix_region_selection.dart, GravixRegionHomeGuard): the nearest
  // region by the gateway's own ranking -- the region a run with nothing measured would
  // use. Null when the guard is off.
  final homeFb = GravixRegionHomeGuard.enabled ? gravixFallbackRegion(dir)?.entry.region : null;
  // 0.12.4: an anchor on another region than home lives GravixRegionHomeGuard.awayAnchorLife
  // (1 h), not 12 h; an in-call clear (gravixClearAwayAnchor) drops it at once.
  final awayLife = GravixRegionHomeGuard.awayAnchorLife;
  final awayLifeOn = homeFb != null && awayLife < kGravixRegionAnchorLife;
  // 0.12.5: the same life for a per-media anchor on another region than that medium's home
  // (the nearest region taking it), where the per-media guard is on. 0.12.4 kept 12 h,
  // refreshed by every run. Rollback: `awayAnchorLife = kGravixRegionAnchorLife` (or
  // `everyPath = false`, the per-media guard as a whole).
  final mediaAwayLifeOn =
      GravixRegionHomeGuard.enabled && GravixRegionHomeGuard.everyPath && awayLife < kGravixRegionAnchorLife;
  final mediaGuardOn = GravixRegionHomeGuard.enabled && GravixRegionHomeGuard.everyPath;
  String? mediaHomeFb(GravixRoomMedia media) =>
      mediaGuardOn ? gravixFallbackRegion(dir, media: media)?.entry.region : null;
  String? mediaHomeOf(GravixRoomMedia media) => mediaAwayLifeOn ? mediaHomeFb(media) : null;
  final cleared = _clearedAway[sKey];
  final clearedRegion = cleared != null && nowAtStart.isBefore(cleared.until) ? cleared.region : null;
  if (cleared != null && clearedRegion == null) _clearedAway.remove(sKey);
  // An in-call clear's region is not a per-media anchor either until the clear ends (a run or
  // a video probe in flight when the watch fired writes its anchor back).
  bool mediaCleared(_RegionRtt? a, GravixRoomMedia media) =>
      a != null && mediaGuardOn && a.region == clearedRegion && a.region != mediaHomeFb(media);
  _RegionRtt? liveMediaAnchor(GravixRoomMedia media) {
    final a = state?.liveMediaAnchor(media, nowAtStart, home: mediaHomeOf(media), awayLife: awayLife);
    return mediaCleared(a, media) ? null : a;
  }

  // Never block a join on this run: a fresh answer for THIS network is used now.
  final heldNow = gravixRegionMeasurement();
  if (stateFresh && (heldNow == null || heldNow.networkKey != netKey)) {
    final seeded = _resultFromState(state, netKey, mediaLive: mediaGuardOn ? (m) => liveMediaAnchor(m) != null : null);
    if (seeded != null) _held = seeded;
  }
  final heldSame = gravixRegionMeasurement();
  final anchorIn12h = state?.liveAnchor(nowAtStart);
  var liveAnchor = state?.liveAnchor(nowAtStart, home: homeFb, awayLife: awayLifeOn ? awayLife : null);
  if (liveAnchor != null && liveAnchor.region == clearedRegion) liveAnchor = null;
  // The away anchor that just ran out of its 1 h (or was cleared in-call): not "current" through
  // the fresh answer or the held result either, else it would come straight back.
  final String? expiredAway = anchorIn12h != null && liveAnchor == null && anchorIn12h.region != homeFb
      ? anchorIn12h.region
      : clearedRegion;
  if (expiredAway != null) {
    GravixRegionLog.step(
      'guard',
      'anchor=$expiredAway home=${homeFb ?? '-'} dropped cause=${expiredAway == clearedRegion ? 'in-call-rtt' : 'away-life(${awayLife.inMinutes}m)'}',
    );
  }
  String? notExpired(String? r) => r != null && r == expiredAway ? null : r;
  final current =
      currentRegion ??
      liveAnchor?.region ??
      notExpired(stateFresh ? state.best?.region : null) ??
      notExpired(heldSame?.networkKey == netKey && (heldSame?.best?.ok ?? false) ? heldSame?.best?.region : null);

  final plan = gravixPlanRegionCandidates(
    dir,
    state: state == null ? null : GravixRegionPlanState(known: state.known, cursor: state.cursor),
    currentRegion: current,
  );
  // On cellular the SDK's own 3 s is a FLOOR under the gateway's budget: the
  // console answers `probe_budget_ms: 1500` for every caller (a Wi-Fi-sized
  // number), which used to replace the cellular default outright, so a cellular
  // start-up never had more than 1.5 s for a cold TLS handshake plus two samples.
  // An app's explicit [budget] still wins.
  final Duration runBudget;
  if (budget != null) {
    runBudget = budget;
  } else if (netType == 'cellular') {
    final b = dir.probeBudget;
    runBudget = b != null && b > kGravixMeasureBudgetCellular ? b : kGravixMeasureBudgetCellular;
  } else {
    runBudget = dir.probeBudget ?? kGravixMeasureBudget;
  }

  final tracks = [for (final c in plan.candidates) _Track(c.entry, c.source)];
  // The home guard's home: [homeFb] when it is probed this run.
  final home = homeFb != null && tracks.any((t) => t.entry.region == homeFb) ? homeFb : null;
  final sw = Stopwatch()..start();
  final end = Completer<String>();
  void finish(String why) {
    if (!end.isCompleted) end.complete(why);
  }

  // 0.12.5: for a join whose wait ran out (gravixHomeWarmJoinRegion).
  ({GravixRegionUrl entry, int rttMs})? homeWarm() {
    if (home == null) return null;
    _Track? h;
    for (final t in tracks) {
      if (t.entry.region == home) h = t;
    }
    if (h == null || h.failed || h.samples.length < 2) return null;
    final hMs = h.samples.skip(1).reduce(math.min);
    for (final t in tracks) {
      if (identical(t, h) || t.samples.length < 2) continue;
      final m = t.samples.skip(1).reduce(math.min);
      if (hMs - m > gravixSwitchMargin(hMs)) return null;
    }
    return (entry: h.entry, rttMs: hMs);
  }

  _homeWarmInRun = homeWarm;
  // 0.12.5 (GravixFirstJoin.earlySignalConnect): home's first warm sample, told once
  _homeFirstWarmInRun = null;
  var homeFirstWarmTold = false;
  ({GravixRegionUrl entry, int rttMs})? homeFast(GravixRoomMedia? media) {
    final w = homeWarm();
    if (w == null || w.rttMs > GravixFirstJoin.homeFastMaxRtt.inMilliseconds) return null;
    // a stored anchor of this network on another region wins: the run decides, not home
    final a = liveAnchor;
    if (a != null && a.region != home) return null;
    final ma = liveMediaAnchor(media ?? GravixRoomMedia.video);
    if (ma != null && ma.region != home) return null;
    for (final t in tracks) {
      if (t.entry.region == home) {
        // + the cold one; and the LATEST warm sample is fast too, not only the best
        return t.samples.length > GravixFirstJoin.homeFastSamples &&
                t.samples.last <= GravixFirstJoin.homeFastMaxRtt.inMilliseconds
            ? w
            : null;
      }
    }
    return null;
  }

  _homeFastInRun = homeFast;
  // 0.13.0: this network's stored anchor on another region than home (the main one, or
  // the medium's), for a join whose wait ran out before this run did
  // The newer of the two decides (a newer medium anchor on home means: no away anchor),
  // and an away anchor older than 1 h is never dialled, whatever the guard's options say
  // (with everyPath off a medium's anchor lives 12 h).
  _awayAnchorInRun = (media) {
    final m = media ?? GravixRoomMedia.video;
    final ma = liveMediaAnchor(m);
    final maAt = ma == null ? null : state?.mediaAnchors[m]?.at;
    final a = liveAnchor;
    final aAt = a == null ? null : state?.anchorAt;
    final useMedia = ma != null && maAt != null && (a == null || aAt == null || !maAt.isBefore(aAt));
    final pick = useMedia ? ma : a;
    final at = useMedia ? maAt : aAt;
    if (pick == null || at == null || pick.region == home) return null;
    if (nowAtStart.difference(at) > kGravixAwayAnchorLife) return null;
    return (region: pick.region, url: pick.url, rttMs: pick.rttMs);
  };
  final awayAnchorOfRun = _awayAnchorInRun;
  void noteHomeFirstWarm(_Track t) {
    for (final l in List.of(_runSampleListeners)) {
      try {
        l();
      } catch (_) {
        // a listener never fails the run
      }
    }
    if (homeFirstWarmTold || home == null || t.entry.region != home || t.samples.length < 2) return;
    homeFirstWarmTold = true;
    _homeFirstWarmInRun = (entry: t.entry, rttMs: t.samples[1]);
    for (final l in List.of(_homeFirstWarmListeners)) {
      try {
        l(t.entry, t.samples[1]);
      } catch (_) {
        // a listener never fails the run
      }
    }
  }

  final budgetTimer = Timer(runBudget, () => finish('budget'));
  List<GravixMeasureProgress> progress() => [
    for (final t in tracks) GravixMeasureProgress(warm: t.samples.skip(1).toList(), done: t.done || t.failed),
  ];
  // The early exit, plus (home guard): never while a rival leads home on fewer warm
  // samples than the guard needs. The early exit fired once every region had ONE warm
  // sample, so a rival could never collect its second -- the run would end with a
  // one-sample lead the guard then ignores, every time, even for a region that is
  // genuinely faster.
  bool shouldStop() {
    if (!gravixShouldStopMeasuring(progress())) return false;
    if (home == null) return true;
    _Track? lead;
    var leadMs = 0;
    for (final t in tracks) {
      final warm = t.samples.skip(1);
      if (warm.isEmpty) continue;
      final m = warm.reduce((a, b) => a < b ? a : b);
      if (lead == null || m < leadMs) (lead, leadMs) = (t, m);
    }
    return lead == null ||
        lead.entry.region == home ||
        lead.done ||
        lead.failed ||
        lead.samples.length - 1 >= kGravixHomeEvidenceSamples;
  }

  const cut = Duration(days: -1); // sentinel: the run ended while this sample was out
  Future<void> measureOne(_Track t) async {
    final client = sampler == null ? GravixRegionProbeClient() : null;
    t.client = client;
    try {
      final sample = sampler ?? (samplerFor ?? gravixDefaultRegionSampler)(client!);
      for (var i = 0; i < kGravixMeasureSamples && !end.isCompleted; i++) {
        // the budget is spent: END the run as a budget stop. Returning alone let
        // every worker skip its remaining regions at once and the run end as
        // 'complete' before a delayed budget Timer fired (busy event loop), so a
        // run that ran out of budget reported budgetHit=false (2026-10-11, the
        // flaky "scale: 50 regions" test; region_budget_race_test.dart).
        if (sw.elapsed >= runBudget) {
          finish('budget');
          return;
        }
        Duration? d;
        try {
          d = await Future.any<Duration?>([sample(t.entry), end.future.then((_) => cut)]);
        } catch (_) {
          d = null;
        }
        if (end.isCompleted || d == cut) return; // an answer after the end is not part of this run
        if (d == null) {
          if (t.samples.isEmpty && !t.retried) {
            // A lost SYN or TLS flight on a lossy link is the common cause; the retry
            // starts with DNS cached.
            t.retried = true;
            i--;
            continue;
          }
          t.failed = true;
          break;
        }
        t.samples.add(d.inMilliseconds);
        noteHomeFirstWarm(t);
        if (t.samples.length >= 2 && shouldStop()) {
          finish('early');
          return;
        }
      }
      t.done = true;
      if (shouldStop()) finish('early');
    } catch (_) {
      t.failed = true;
    }
  }

  // What one sampling event does to its track ([check]: the early stop after it).
  void onTrackEvent(_Track t, GravixRegionSampleEvent e, {bool check = true}) {
    if (e.connections != null) t.isolateConnections = e.connections;
    switch (e.kind) {
      case GravixRegionSampleEventKind.sample:
        t.samples.add(e.elapsed!.inMilliseconds);
        noteHomeFirstWarm(t);
        if (check && t.samples.length >= 2 && shouldStop()) finish('early');
      case GravixRegionSampleEventKind.retry:
        t.retried = true;
      case GravixRegionSampleEventKind.failed:
        t.failed = true;
        t.done = true;
        if (check && shouldStop()) finish('early');
      case GravixRegionSampleEventKind.done:
        t.done = true;
        if (check && shouldStop()) finish('early');
      case GravixRegionSampleEventKind.budget:
      case GravixRegionSampleEventKind.complete:
        break;
    }
  }

  // The run is complete when every sampling session is (one, or with early samples two).
  var sessions = 0;
  void sessionEnded({bool budget = false}) {
    if (budget) {
      finish('budget');
    } else if (--sessions <= 0) {
      finish('complete');
    }
  }

  var via = 'main';
  // 0.12.5 (GravixFirstJoin.directorySnapshot): the samples taken while the directory
  // fetch was out go to the tracks of the LIVE plan; a snapshot region that plan does not
  // probe is ignored, a planned region the snapshot lacks is sampled now, as before.
  var runTracks = tracks;
  final earlyRun = early;
  if (earlyRun != null) {
    final byIndex = <int, _Track>{};
    for (final t in tracks) {
      final i = earlyRun.indexOf(t.entry);
      if (i >= 0) byIndex[i] = t;
    }
    if (byIndex.isEmpty) {
      earlyRun.stop();
      GravixRegionLog.step('snapshot', 'dropped cause=no-planned-region-in-snapshot');
    } else {
      runTracks = [
        for (final t in tracks)
          if (!byIndex.containsValue(t)) t,
      ];
      via = 'early-${earlyRun.via}';
      sessions++;
      final kept = earlyRun.attach((e) {
        if (end.isCompleted) return;
        if (e.index < 0) {
          sessionEnded(budget: e.kind == GravixRegionSampleEventKind.budget);
          return;
        }
        final t = byIndex[e.index];
        if (t != null) onTrackEvent(t, e);
      });
      // every sample already in first, then ONE early-stop check
      var earlyEnd = false;
      var earlyBudget = false;
      for (final e in kept) {
        if (e.index < 0) {
          earlyEnd = true;
          earlyBudget = e.kind == GravixRegionSampleEventKind.budget;
          continue;
        }
        final t = byIndex[e.index];
        if (t != null) onTrackEvent(t, e, check: false);
      }
      GravixRegionLog.step(
        'snapshot',
        'used regions=${byIndex.values.map((t) => '${t.entry.region}:${t.samples.length}').join(',')}'
            ' head-start=${earlyRun.watch.elapsedMilliseconds}ms'
            '${runTracks.isEmpty ? '' : ' not-in-snapshot=${runTracks.map((t) => t.entry.region).join(',')}'}',
      );
      if (earlyEnd) {
        // (with planned regions the snapshot lacks, their session below ends the run)
        if (earlyBudget || runTracks.isEmpty) {
          sessionEnded(budget: earlyBudget);
        } else {
          sessions--;
        }
      }
      if (!end.isCompleted && byIndex.values.any((t) => t.samples.length >= 2 || t.done) && shouldStop()) {
        finish('early');
      }
    }
  }

  var next = 0;
  Future<void> worker() async {
    while (!end.isCompleted && next < runTracks.length) {
      await measureOne(runTracks[next++]);
    }
  }

  // 0.9.1: the default sampler times its requests in a helper isolate, so a busy app
  // isolate (start-up) does not add its event-loop delay to every sample. The budget,
  // the early stop and the choice stay here (gravix_region_sampler_isolate.dart).
  GravixRegionSamplingRun? isoRun;
  if (sampler == null &&
      samplerFor == null &&
      GravixRegionMeasureIsolate.enabled &&
      runTracks.isNotEmpty &&
      !end.isCompleted) {
    final unavailable = gravixRegionIsolateUnavailable();
    if (unavailable != null) {
      if (unavailable != 'web') GravixRegionLog.step('sampler', 'via=main cause=$unavailable');
    } else {
      try {
        final isoTracks = runTracks;
        var isoEnded = false;
        sessions++;
        isoRun = await gravixStartRegionSamplingIsolate(
          regions: [for (final t in isoTracks) t.entry],
          samples: kGravixMeasureSamples,
          timeout: kGravixMeasureTimeout,
          concurrency: kGravixMeasureConcurrency,
          budget: runBudget - sw.elapsed,
          onEvent: (e) {
            if (end.isCompleted) return; // an answer after the end is not part of this run
            if (e.index < 0) {
              if (isoEnded) return;
              isoEnded = true;
              sessionEnded(budget: e.kind == GravixRegionSampleEventKind.budget);
              return;
            }
            onTrackEvent(isoTracks[e.index], e);
          },
          onExit: () {
            if (isoEnded) return;
            isoEnded = true;
            // an isolate gone mid-run: what it sent stands
            if (!end.isCompleted) GravixRegionLog.step('sampler', 'isolate-exit before the end of the run');
            sessionEnded();
          },
        );
        if (earlyRun == null) via = 'isolate';
      } catch (e) {
        sessions--;
        GravixRegionLog.step('sampler', 'via=main cause=isolate-failed(${e.runtimeType})');
      }
    }
  }
  if (isoRun == null && runTracks.isNotEmpty) {
    sessions++;
    final workers = [for (var i = 0; i < runTracks.length && i < kGravixMeasureConcurrency; i++) worker()];
    unawaited(Future.wait(workers).then((_) => sessionEnded()));
  } else if (isoRun == null && sessions <= 0) {
    finish('complete');
  }
  final why = await end.future;
  if (identical(_homeWarmInRun, homeWarm)) {
    _homeWarmInRun = null;
    _homeFirstWarmInRun = null;
    _homeFastInRun = null;
  }
  if (identical(_awayAnchorInRun, awayAnchorOfRun)) _awayAnchorInRun = null;
  budgetTimer.cancel();
  final elapsed = sw.elapsed;
  isoRun?.stop(); // aborts what is in flight there; the isolate exits
  early?.stop();
  for (final t in tracks) {
    t.client?.close(); // aborts a request still in flight
  }

  final measured = <GravixRegionMeasurement>[
    for (final t in tracks)
      () {
        final warm = t.samples.skip(1).toList();
        final status = warm.isNotEmpty
            ? GravixRegionMeasurementStatus.ok
            : t.failed
            ? GravixRegionMeasurementStatus.failed
            : GravixRegionMeasurementStatus.unmeasured;
        return GravixRegionMeasurement(
          entry: t.entry,
          rttMs: warm.isEmpty ? null : warm.reduce((a, b) => a < b ? a : b),
          samplesMs: List.unmodifiable(t.samples),
          connections: t.client?.connections ?? t.isolateConnections,
          status: status,
          source: t.source,
          budgetHit: why == 'budget' && !t.done && !t.failed,
          retried: t.retried,
        );
      }(),
  ];
  // 0.9.1: the raw samples of every planned region, so a device log shows what the
  // choice below was made from (cold = the dropped first request, `-` = none).
  for (final m in measured) {
    final warm = m.samplesMs.skip(1).join(',');
    GravixRegionLog.step(
      'sample',
      'region=${m.region} warm=[$warm] cold=${m.samplesMs.isEmpty ? '-' : m.samplesMs.first} status=${m.state.name}'
          '${m.retried ? ' retried' : ''}${m.connections == null ? '' : ' conns=${m.connections}'} via=$via',
    );
  }
  measured.sort((a, b) {
    if (a.state != b.state) return a.state.index.compareTo(b.state.index);
    if (!a.ok) return 0;
    return a.rttMs!.compareTo(b.rttMs!);
  });

  // The last-known RTT of the anchor, for keeping it through a run in which it
  // got no answer within the budget (`unmeasured`, not failed).
  _RegionRtt? lastKnown(String region) =>
      (liveAnchor?.region == region ? liveAnchor : null) ??
      state?.regions.where((r) => r.region == region).firstOrNull ??
      (state?.best?.region == region ? state?.best : null);
  final anchorLast = current == null ? null : lastKnown(current);
  // 0.12.4: the absolute cap (from home's est_rtt_ms) and the no-anchor confirm run.
  final rivalCap = home == null
      ? null
      : GravixRegionHomeGuard.rivalCapMs(dir.regions.where((r) => r.region == home).firstOrNull?.estRttMs);
  final confirmOn = home != null && GravixRegionHomeGuard.confirmWithoutAnchor;
  final selection = gravixSelectRegion(
    [
      for (final m in measured)
        GravixRegionSample(
          region: m.region,
          // Home guard: a home region that answered (its cold request) and then timed out
          // on a warm one is a weak link, not a dead server: no evidence either way. Only a
          // home that never answered counts as failed and moves the user at once.
          status: m.region == home && m.state == GravixRegionMeasurementStatus.failed && m.samplesMs.isNotEmpty
              ? GravixRegionMeasurementStatus.unmeasured.name
              : m.state.name,
          rttMs: m.rttMs,
        ),
    ],
    anchor: current,
    // The votes belong to the anchor they were cast against. 0.12.4, no anchor: the votes of
    // the no-anchor confirm (an away anchor that ran out of its life keeps one, not an
    // in-call clear's).
    challenger: current != null
        ? (liveAnchor == null || current == liveAnchor.region ? state?.challenger : null)
        : (confirmOn
              ? (expiredAway != null && expiredAway != clearedRegion
                    ? GravixRegionChallenger(expiredAway, 1)
                    : (state?.challenger?.region == clearedRegion ? null : state?.challenger))
              : null),
    anchorKnown: anchorLast != null,
    home: home,
    warmMs: {for (final m in measured) m.region: m.samplesMs.skip(1).toList()},
    homeColdMs: measured.where((m) => m.region == home && m.samplesMs.isNotEmpty).firstOrNull?.samplesMs.first,
    rivalCapMs: rivalCap,
    confirmWithoutAnchor: confirmOn,
  );
  if (selection != null && selection.capped.isNotEmpty) {
    GravixRegionLog.step(
      'guard',
      'home=$home cap=$rivalCap capped=${selection.capped.join(',')} cause=slowest-warm-above-cap',
    );
  } else if (selection == null && rivalCap != null && home != null) {
    final over = [
      for (final m in measured)
        if (m.region != home && m.ok && m.samplesMs.skip(1).reduce(math.max) > rivalCap) m.region,
    ];
    if (over.isNotEmpty) {
      GravixRegionLog.step('guard', 'home=$home cap=$rivalCap capped=${over.join(',')} -> hold home (no decision)');
    }
  }
  GravixRegionMeasurement? best;
  GravixRegionBestSource? bestSource;
  var noNumber = false;
  if (selection != null) {
    final m = measured.where((m) => m.region == selection.region).first;
    if (m.ok) {
      best = m;
    } else if (anchorLast == null) {
      // 0.12.4: `confirming` on a home with no number this run (no anchor to stand in): the
      // gateway's guess (home), as with no decision; the vote is kept for the confirm run.
      noNumber = true;
      best = m;
    } else {
      // `confirming` with an unmeasured anchor: its last-known number stands in.
      best = GravixRegionMeasurement(
        entry: m.entry,
        rttMs: anchorLast.rttMs,
        samplesMs: m.samplesMs,
        connections: m.connections,
        status: GravixRegionMeasurementStatus.ok,
        source: GravixRegionCandidateSource.cache,
        budgetHit: m.budgetHit,
        retried: m.retried,
      );
    }
    bestSource = noNumber
        ? GravixRegionBestSource.shortlist
        : selection.reason == GravixRegionSelectReason.kept || selection.reason == GravixRegionSelectReason.confirming
        ? GravixRegionBestSource.kept
        : GravixRegionBestSource.measured;
  }
  if (selection == null) {
    final fb = gravixFallbackRegion(dir);
    if (fb != null) {
      best =
          measured.where((m) => m.region == fb.entry.region).firstOrNull ??
          GravixRegionMeasurement(
            entry: fb.entry,
            rttMs: null,
            samplesMs: const [],
            status: GravixRegionMeasurementStatus.unmeasured,
            source: fb.source,
          );
      bestSource = fb.source == GravixRegionCandidateSource.shortlist
          ? GravixRegionBestSource.shortlist
          : GravixRegionBestSource.est;
    }
  }

  // 0.9.1: the run's answer, on every path (budget cut, nothing answered, fallback).
  GravixRegionLog.step(
    'select',
    '-> ${best?.region ?? 'none'} rtt=${best?.rttMs ?? '-'} reason=${selection?.reason.name ?? 'fallback'}'
        ' source=${bestSource?.name ?? 'none'}${current == null ? '' : ' anchor=$current'}${home == null ? '' : ' home=$home'}'
        '${rivalCap == null ? '' : ' cap=$rivalCap'}'
        '${selection?.challenger == null ? '' : ' challenger=${selection!.challenger!.region}x${selection.challenger!.wins}'}'
        ' why=$why ms=${elapsed.inMilliseconds} budget=${runBudget.inMilliseconds}',
  );

  // Per-region media (2026-10-21): for each medium some measured region does
  // not take, the same hysteresis over the regions that do, with its own anchor,
  // so joins of that medium do not flip between two close regions either.
  // The video regions the background probe measured lately stand in for a new measurement
  // until the ttl, for video only: `best` and the audio pick are about the plan's regions.
  final extraNow = state != null && state.videoExtraFreshAt(nowAtStart)
      ? [
          for (final r in state.videoExtra)
            if (!measured.any((m) => m.region == r.region)) _extraMeasurement(r),
        ]
      : const <GravixRegionMeasurement>[];
  final bestByMedia = <GravixRoomMedia, GravixRegionMeasurement>{};
  final mediaReason = <GravixRoomMedia, GravixRegionSelectReason>{};
  final mediaChallenger = <GravixRoomMedia, GravixRegionChallenger>{};
  final mediaHomeHeld = <GravixRoomMedia>{};
  final mediaAnchorsNext = <GravixRoomMedia, ({_RegionRtt rtt, DateTime at})>{...?state?.mediaAnchors};
  final mediaChallengersNext = <GravixRoomMedia, GravixRegionChallenger>{...?state?.mediaChallengers};
  for (final media in GravixRoomMedia.values) {
    final takes = [
      for (final m in measured)
        if (gravixRegionAllowsMedia(m.entry, media)) m,
      if (media == GravixRoomMedia.video)
        for (final m in extraNow)
          if (gravixRegionAllowsMedia(m.entry, media)) m,
    ];
    final audioOnlySeen = takes.length != measured.length + (media == GravixRoomMedia.video ? extraNow.length : 0);
    if (!audioOnlySeen || takes.isEmpty) continue;
    final mAnchor = liveMediaAnchor(media);
    // 0.12.5: an away media anchor that ran out of its life is not the anchor any more; like
    // the main one it keeps one vote (with the confirm run on), so a region that really is
    // faster comes back after one clean run. The votes cast against it go with it. One an
    // in-call clear dropped keeps no vote.
    final mAwayHome = mediaHomeOf(media);
    final mIn12h = mAnchor == null ? state?.liveMediaAnchor(media, nowAtStart) : null;
    final mCleared = mediaCleared(mIn12h, media);
    final mExpired = mIn12h != null && (mCleared || (mAwayHome != null && mIn12h.region != mAwayHome))
        ? mIn12h.region
        : null;
    final mExpiredVote = mExpired != null && !mCleared && GravixRegionHomeGuard.confirmWithoutAnchor
        ? GravixRegionChallenger(mExpired, 1)
        : null;
    if (mExpired != null) {
      mediaAnchorsNext.remove(media);
      if (mExpiredVote != null) {
        mediaChallengersNext[media] = mExpiredVote;
      } else {
        mediaChallengersNext.remove(media);
      }
      GravixRegionLog.step(
        'guard',
        'media=${media.name} anchor=$mExpired home=${mediaHomeFb(media) ?? '-'} dropped cause=${mCleared ? 'in-call-rtt' : 'away-life(${awayLife.inMinutes}m)'}',
      );
    }
    // 0.12.4 (GravixRegionHomeGuard.everyPath): the same guard, with the nearest region that
    // takes [media] as its home. A video region the background probe measured (no warm list
    // kept) counts with its number twice: it passed that probe's guard; the cap still applies.
    final mHomeFb = GravixRegionHomeGuard.enabled && GravixRegionHomeGuard.everyPath
        ? gravixFallbackRegion(dir, media: media)?.entry.region
        : null;
    final mHome = mHomeFb != null && measured.any((m) => m.region == mHomeFb) ? mHomeFb : null;
    final mCap = mHome == null
        ? null
        : GravixRegionHomeGuard.rivalCapMs(dir.regions.where((r) => r.region == mHome).firstOrNull?.estRttMs);
    final sel = gravixSelectRegion(
      [
        for (final m in _sortedRegions(takes))
          GravixRegionSample(region: m.region, status: m.state.name, rttMs: m.rttMs),
      ],
      anchor: mAnchor?.region,
      challenger: mExpired != null ? mExpiredVote : state?.mediaChallengers[media],
      anchorKnown: mAnchor != null,
      home: mHome,
      warmMs: mHome == null
          ? const {}
          : {
              for (final m in takes)
                m.region: m.samplesMs.isEmpty && m.ok ? [m.rttMs!, m.rttMs!] : m.samplesMs.skip(1).toList(),
            },
      homeColdMs: mHome == null
          ? null
          : measured.where((m) => m.region == mHome && m.samplesMs.isNotEmpty).firstOrNull?.samplesMs.first,
      rivalCapMs: mCap,
      confirmWithoutAnchor: mHome != null && GravixRegionHomeGuard.confirmWithoutAnchor,
    );
    if (sel == null) {
      // no evidence: the anchor and its votes stay. 0.12.4: a guarded hold (media home with no
      // number, no rival with evidence) must not let a join take the fastest of [takes]
      if (mHome != null && takes.any((t) => t.ok)) {
        mediaHomeHeld.add(media);
        GravixRegionLog.step('select', 'media=${media.name} -> none reason=homeHeld home=$mHome (no number)');
      }
      continue;
    }
    final m = takes.where((t) => t.region == sel.region).first;
    if (!m.ok && mAnchor == null) {
      mediaHomeHeld.add(media);
      // 0.12.4: `confirming` on a media home with no number: no media pick (joins of that
      // medium use [best] / the failover order), the vote is kept for the next run.
      mediaReason[media] = sel.reason;
      if (sel.challenger != null) {
        mediaChallenger[media] = sel.challenger!;
        mediaChallengersNext[media] = sel.challenger!;
      }
      GravixRegionLog.step(
        'select',
        'media=${media.name} -> none reason=${sel.reason.name} home=$mHome (no number)'
            '${sel.challenger == null ? '' : ' challenger=${sel.challenger!.region}x${sel.challenger!.wins}'}',
      );
      continue;
    }
    final chosen = m.ok
        ? m
        : GravixRegionMeasurement(
            entry: m.entry,
            rttMs: mAnchor!.rttMs,
            samplesMs: m.samplesMs,
            status: GravixRegionMeasurementStatus.ok,
            source: GravixRegionCandidateSource.cache,
          );
    bestByMedia[media] = chosen;
    mediaReason[media] = sel.reason;
    if (sel.challenger != null) {
      mediaChallenger[media] = sel.challenger!;
      mediaChallengersNext[media] = sel.challenger!;
    } else {
      mediaChallengersNext.remove(media);
    }
    // 0.12.5: an away media anchor's age is NOT refreshed while it stays the anchor, so its
    // life means something (0.12.4 refreshed it every run: it never ran out).
    final mKeptAt =
        mAnchor != null && mAwayHome != null && chosen.region == mAnchor.region && chosen.region != mAwayHome
        ? state?.mediaAnchors[media]?.at
        : null;
    mediaAnchorsNext[media] = (
      rtt: (region: chosen.region, url: chosen.url, rttMs: chosen.rttMs!),
      at: mKeptAt ?? DateTime.now(),
    );
    GravixRegionLog.step(
      'select',
      'media=${media.name} -> ${chosen.region} rtt=${chosen.rttMs} reason=${sel.reason.name}'
          '${mAnchor == null ? '' : ' anchor=${mAnchor.region}'}'
          '${mHome == null ? '' : ' home=$mHome${mCap == null ? '' : ' cap=$mCap'}'}'
          '${sel.capped.isEmpty ? '' : ' capped=${sel.capped.join(',')}'}'
          '${sel.challenger == null ? '' : ' challenger=${sel.challenger!.region}x${sel.challenger!.wins}'}',
    );
  }

  final result = GravixRegionMeasurementResult(
    measuredAt: DateTime.now(),
    regions: List.unmodifiable(_sortedRegions([...measured, ...extraNow])),
    best: best,
    bestSource: bestSource,
    elapsed: elapsed,
    mode: plan.mode,
    budget: runBudget,
    budgetHit: why == 'budget',
    earlyExit: why == 'early',
    networkKey: netKey,
    ttl: ttl,
    selectReason: selection?.reason,
    challenger: selection?.challenger,
    bestByMedia: bestByMedia,
    mediaSelectReason: mediaReason,
    mediaChallenger: mediaChallenger,
    homeHeld: (selection == null || noNumber) && home != null && measured.any((m) => m.ok),
    home: home,
    anchor: current,
    mediaHomeHeld: mediaHomeHeld,
  );

  final measuredBest = best != null && best.ok ? best : null;
  final newState = _NetworkState(
    known: gravixNextKnown(
      [
        for (final m in measured)
          if (m.ok) m.region,
      ],
      [for (final m in measured) m.region],
      state?.known ?? const [],
    ),
    cursor: plan.cursor,
    measuredAt: measuredBest != null ? DateTime.now() : (state?.measuredAt ?? DateTime.fromMillisecondsSinceEpoch(0)),
    ttl: measuredBest != null ? ttl : (state?.ttl ?? ttl),
    best: measuredBest != null
        ? (region: measuredBest.region, url: measuredBest.url, rttMs: measuredBest.rttMs!)
        : (stateFresh ? state.best : null),
    regions: measuredBest != null
        ? [
            for (final m in measured)
              if (m.ok) (region: m.region, url: m.url, rttMs: m.rttMs!),
          ]
        : (stateFresh ? state.regions : const []),
    // A run with no measured region keeps the anchor (and its age) as it was.
    anchor: measuredBest != null
        ? (region: measuredBest.region, url: measuredBest.url, rttMs: measuredBest.rttMs!)
        : liveAnchor,
    // 0.12.4: an away anchor's age is NOT refreshed while it stays the anchor, so its 1 h
    // life means something (0.12.3 refreshed it every run: it never ran out).
    anchorAt: measuredBest != null
        ? (awayLifeOn &&
                  liveAnchor != null &&
                  measuredBest.region == liveAnchor.region &&
                  measuredBest.region != homeFb &&
                  state?.anchorAt != null
              ? state!.anchorAt
              : DateTime.now())
        : (liveAnchor != null ? state?.anchorAt : null),
    challenger: selection != null ? selection.challenger : state?.challenger,
    mediaAnchors: mediaAnchorsNext,
    mediaChallengers: mediaChallengersNext,
    videoExtra: state?.videoExtra ?? const [],
    videoExtraAt: state?.videoExtraAt,
  );
  _memoryStates[sKey] = newState;
  _lastStateKey = sKey;
  _lastStateStore = store;
  if (clearedRegion != null && best != null && best.ok && best.region == clearedRegion) {
    _clearedAway.remove(sKey); // picked again by the guard's own rules: a real decision
  }
  try {
    store?.write(sKey, newState.encode());
  } catch (_) {
    // the memory copy still serves this process
  }

  final currentHeld = gravixRegionMeasurement();
  final currentIsMeasured = currentHeld?.networkKey == netKey && (currentHeld?.best?.ok ?? false);
  if (best != null && best.ok) {
    _held = result;
  } else if (!currentIsMeasured) {
    // A guess (or nothing) for this network: never over a fresh measured answer.
    _held = best != null ? result : (currentHeld?.networkKey == netKey ? currentHeld : null);
  }

  // Owner, 2026-11-04 (R1): see _gravixProbeOtherVideoRegions. Not awaited: joins never wait for it.
  final fastestMeasured = measured.isNotEmpty && measured.first.ok ? measured.first : null;
  if (fastestMeasured != null &&
      !gravixRegionAllowsMedia(fastestMeasured.entry, GravixRoomMedia.video) &&
      !newState.videoExtraFreshAt(DateTime.now()) &&
      !_videoProbing.contains(sKey)) {
    final others = gravixUnmeasuredVideoRegions(dir, measured: [for (final m in measured) m.region]);
    if (others.isNotEmpty) {
      _videoProbing.add(sKey);
      final probe = _gravixProbeOtherVideoRegions(
        others: others,
        sKey: sKey,
        netKey: netKey,
        store: store,
        budget: runBudget,
        priorAnchor: liveMediaAnchor(GravixRoomMedia.video),
        sampler: sampler,
        samplerFor: samplerFor,
      ).whenComplete(() => _videoProbing.remove(sKey));
      _videoProbes.add(probe);
      unawaited(probe.whenComplete(() => _videoProbes.remove(probe)));
    }
  }
  _runs.add(result);
  return result;
}

/// Most regions one background video probe measures.
const kGravixVideoProbeMax = kGravixMeasureConcurrency;

final _videoProbing = <String>{};
final _videoProbes = <Future<void>>{};

/// The background video probes still running have ended (tests).
@visibleForTesting
Future<void> gravixVideoProbesDone() async {
  while (_videoProbes.isNotEmpty) {
    await Future.wait(_videoProbes.toList());
    await Future<void>.delayed(Duration.zero);
  }
}

/// [gravixSelectRegion] as the probe calls it (tests).
@visibleForTesting
GravixRegionSelection? gravixVideoProbeSelectForTest(List<GravixRegionSample> samples, {String? anchor}) =>
    gravixSelectRegion(samples, anchor: anchor, anchorKnown: anchor != null);

/// The video regions of [dir] [measured] leaves out, lowest `est_rtt_ms` first, at most
/// [kGravixVideoProbeMax]. Pure.
List<GravixRegionUrl> gravixUnmeasuredVideoRegions(GravixRegionDirectory dir, {required List<String> measured}) {
  final seen = <String>{};
  final left = [
    for (final r in dir.regions)
      if (!measured.contains(r.region) && seen.add(r.region) && gravixRegionAllowsMedia(r, GravixRoomMedia.video)) r,
  ];
  // list order breaks ties (a stable sort), and a region with no estimate goes last
  final order = {for (var i = 0; i < left.length; i++) left[i].region: i};
  left.sort((a, b) {
    final x = a.estRttMs ?? double.infinity;
    final y = b.estRttMs ?? double.infinity;
    final c = x.compareTo(y);
    return c != 0 ? c : order[a.region]!.compareTo(order[b.region]!);
  });
  return left.take(kGravixVideoProbeMax).toList();
}

GravixRegionMeasurement _extraMeasurement(_RegionRtt r) => GravixRegionMeasurement(
  entry: GravixRegionUrl(region: r.region, url: r.url),
  rttMs: r.rttMs,
  samplesMs: const [],
  status: GravixRegionMeasurementStatus.ok,
  source: GravixRegionCandidateSource.explore,
);

/// Measured fastest first, then unmeasured, then failed.
List<GravixRegionMeasurement> _sortedRegions(List<GravixRegionMeasurement> regions) {
  final sorted = [...regions];
  sorted.sort((a, b) {
    if (a.state != b.state) return a.state.index.compareTo(b.state.index);
    if (!a.ok) return 0;
    return a.rttMs!.compareTo(b.rttMs!);
  });
  return sorted;
}

/// Owner, 2026-11-04 (R1): when the fastest measured region is audio-only, a shortlist still
/// only names the video regions that looked near from the server's side. A Saudi user's shortlist
/// was doh1, blr1, dac1: fra1 was never measured, and "the nearest region with video" was the
/// nearer of two. This measures the other video regions once per shortlist ttl and network, with
/// the same sampler, concurrency and total budget as a measurement, after it and never on a join
/// path, and offers the results to the video choice by the same hysteresis. [priorAnchor] is the
/// video anchor from before the measurement this follows: one that measurement has just created
/// has no history a rival should have to beat twice. Never throws.
Future<void> _gravixProbeOtherVideoRegions({
  required List<GravixRegionUrl> others,
  required String sKey,
  required String netKey,
  required GravixRegionListStore? store,
  required Duration budget,
  required _RegionRtt? priorAnchor,
  GravixRegionSampler? sampler,
  GravixRegionSamplerFactory? samplerFor,
}) async {
  try {
    final tracks = [for (final e in others) _Track(e, GravixRegionCandidateSource.explore)];
    final sw = Stopwatch()..start();
    final over = Completer<void>();
    final timer = Timer(budget, () {
      if (!over.isCompleted) over.complete();
    });
    Future<void> one(_Track t) async {
      final client = sampler == null ? GravixRegionProbeClient() : null;
      t.client = client;
      final sample = sampler ?? (samplerFor ?? gravixDefaultRegionSampler)(client!);
      for (var i = 0; i < kGravixMeasureSamples && !over.isCompleted && sw.elapsed < budget; i++) {
        Duration? d;
        try {
          d = await Future.any<Duration?>([sample(t.entry), over.future.then((_) => null)]);
        } catch (_) {
          d = null;
        }
        if (d == null) return;
        t.samples.add(d.inMilliseconds);
      }
    }

    await Future.any<void>([Future.wait(tracks.map(one)), over.future]);
    timer.cancel();
    for (final t in tracks) {
      t.client?.close();
    }

    final state = _memoryStates[sKey];
    final held = gravixRegionMeasurement();
    if (state == null || held == null || held.networkKey != netKey) return;
    final now = DateTime.now();
    final extra = <_RegionRtt>[
      for (final t in tracks)
        if (t.samples.length > 1)
          (region: t.entry.region, url: t.entry.url, rttMs: t.samples.skip(1).reduce((a, b) => a < b ? a : b)),
    ];
    final extraM = [
      for (final r in extra)
        if (!held.regions.any((m) => m.region == r.region)) _extraMeasurement(r),
    ];
    GravixRegionLog.step(
      'videoProbe',
      'measured=${tracks.map((t) => '${t.entry.region}:${t.samples.length > 1 ? extra.firstWhere((r) => r.region == t.entry.region).rttMs : 'none'}').join(',')} '
          'ms=${sw.elapsedMilliseconds} budget=${budget.inMilliseconds}',
    );
    final regions = _sortedRegions([...held.regions, ...extraM]);
    final takes = [
      for (final m in regions)
        if (gravixRegionAllowsMedia(m.entry, GravixRoomMedia.video)) m,
    ];
    final media = GravixRoomMedia.video;
    // 0.12.4 (GravixRegionHomeGuard.everyPath): the guard here too, home = the nearest
    // region taking video. Warm lists: this probe's own samples, the run's for its regions.
    // Evidence and the cap only, no confirm run: this probe runs once per shortlist ttl,
    // after a measurement, and never on a join path (a vote here would wait 5 min).
    final guardOn = GravixRegionHomeGuard.enabled && GravixRegionHomeGuard.everyPath;
    final vDir = GravixRegionDirectory(regions: gravixLastRegionDirectory(), shortlist: gravixLastRegionShortlist());
    final vHomeFb = guardOn ? gravixFallbackRegion(vDir, media: media)?.entry.region : null;
    final vHome = vHomeFb != null && takes.any((m) => m.region == vHomeFb) ? vHomeFb : null;
    final vCap = vHome == null
        ? null
        : GravixRegionHomeGuard.rivalCapMs(vDir.regions.where((r) => r.region == vHome).firstOrNull?.estRttMs);
    final vWarm = <String, List<int>>{
      if (vHome != null) ...{
        for (final m in takes)
          m.region: m.samplesMs.isEmpty && m.ok ? [m.rttMs!, m.rttMs!] : m.samplesMs.skip(1).toList(),
        for (final t in tracks)
          if (t.samples.length > 1) t.entry.region: t.samples.skip(1).toList(),
      },
    };
    final sel = gravixSelectRegion(
      [for (final m in takes) GravixRegionSample(region: m.region, status: m.state.name, rttMs: m.rttMs)],
      anchor: priorAnchor?.region,
      challenger: priorAnchor == null ? null : state.mediaChallengers[media],
      anchorKnown: priorAnchor != null,
      home: vHome,
      warmMs: vWarm,
      rivalCapMs: vCap,
    );
    final vNoNumber = sel != null && priorAnchor == null && !takes.firstWhere((t) => t.region == sel.region).ok;
    final anchors = {...state.mediaAnchors};
    final challengers = {...state.mediaChallengers};
    var bestByMedia = held.bestByMedia;
    var reasons = held.mediaSelectReason;
    var challenger = held.mediaChallenger;
    var vHeld = guardOn ? held.mediaHomeHeld : const <GravixRoomMedia>{};
    if (vNoNumber) {
      vHeld = {...vHeld, media};
      // 0.12.4: `confirming` on a video home with no number: no video pick, the vote is kept
      reasons = {...reasons, media: sel.reason};
      if (sel.challenger != null) {
        challenger = {...challenger, media: sel.challenger!};
        challengers[media] = sel.challenger!;
      }
      GravixRegionLog.step(
        'select',
        'media=video -> none reason=${sel.reason.name} source=videoProbe home=$vHome (no number)',
      );
    } else if (sel != null) {
      vHeld = {...vHeld}..remove(media);
      final m = takes.firstWhere((t) => t.region == sel.region);
      final chosen = m.ok
          ? m
          : GravixRegionMeasurement(
              entry: m.entry,
              rttMs: priorAnchor!.rttMs,
              samplesMs: m.samplesMs,
              status: GravixRegionMeasurementStatus.ok,
              source: GravixRegionCandidateSource.cache,
            );
      bestByMedia = {...bestByMedia, media: chosen};
      reasons = {...reasons, media: sel.reason};
      challenger = {...challenger};
      if (sel.challenger != null) {
        challenger[media] = sel.challenger!;
        challengers[media] = sel.challenger!;
      } else {
        challenger.remove(media);
        challengers.remove(media);
      }
      // 0.12.5: no refresh of an away video anchor that stays (as the measurement run)
      final prev = state.mediaAnchors[media];
      final keepAt =
          guardOn &&
          GravixRegionHomeGuard.awayAnchorLife < kGravixRegionAnchorLife &&
          priorAnchor != null &&
          vHomeFb != null &&
          chosen.region == priorAnchor.region &&
          chosen.region != vHomeFb &&
          prev?.rtt.region == chosen.region;
      anchors[media] = (
        rtt: (region: chosen.region, url: chosen.url, rttMs: chosen.rttMs!),
        at: keepAt ? prev!.at : now,
      );
      GravixRegionLog.step(
        'select',
        'media=video -> ${chosen.region} rtt=${chosen.rttMs} reason=${sel.reason.name} source=videoProbe'
            '${priorAnchor == null ? '' : ' anchor=${priorAnchor.region}'}'
            '${vHome == null ? '' : ' home=$vHome${vCap == null ? '' : ' cap=$vCap'}'}'
            '${sel.capped.isEmpty ? '' : ' capped=${sel.capped.join(',')}'}'
            '${sel.challenger == null ? '' : ' challenger=${sel.challenger!.region}x${sel.challenger!.wins}'}',
      );
    }
    final next = state.withVideo(extra: extra, extraAt: now, anchors: anchors, challengers: challengers);
    _memoryStates[sKey] = next;
    try {
      store?.write(sKey, next.encode());
    } catch (_) {
      // the memory copy still serves this process
    }
    _held = GravixRegionMeasurementResult(
      measuredAt: held.measuredAt,
      regions: List.unmodifiable(regions),
      best: held.best,
      bestSource: held.bestSource,
      error: held.error,
      elapsed: held.elapsed,
      mode: held.mode,
      budget: held.budget,
      budgetHit: held.budgetHit,
      earlyExit: held.earlyExit,
      networkKey: held.networkKey,
      ttl: held.ttl,
      selectReason: held.selectReason,
      challenger: held.challenger,
      bestByMedia: bestByMedia,
      mediaSelectReason: reasons,
      mediaChallenger: challenger,
      // 0.12.4: kept through the rebuild (0.12.3 dropped homeHeld here, so a join after the
      // probe took the fastest measured region although the run had held home)
      homeHeld: guardOn && held.homeHeld,
      home: held.home,
      anchor: held.anchor,
      mediaHomeHeld: vHeld,
    );
  } catch (e) {
    GravixRegionLog.step('videoProbe', 'fail reason=${e.runtimeType}');
  }
}

/// The region a move for [media] goes to: the choice joins of that medium use, with its
/// hysteresis, so two near-equal regions don't flip between steps (Gulf test: `select media=video
/// -> blr1 reason=kept`, then the move -> dac1, 2 ms ahead). Null when nothing is measured for it
/// or it doesn't take [media] now (it refused lately): the failover order decides then.
GravixRegionMeasurement? gravixMediaMoveTarget(GravixRoomMedia media, {DateTime? now}) {
  final m = gravixRegionMeasurement(now: now);
  final chosen = m?.bestByMedia[media];
  if (chosen == null || !chosen.ok || !gravixRegionAllowsMedia(chosen.entry, media, now: now)) return null;
  return chosen;
}

/// Why [gravixMediaMoveTarget] chose its region, for the log: its RTT, how it was chosen and the
/// fastest measured region taking [media].
String gravixMediaMoveWhy(GravixRoomMedia media, {DateTime? now}) {
  final m = gravixRegionMeasurement(now: now);
  final chosen = gravixMediaMoveTarget(media, now: now);
  if (m == null || chosen == null) return 'why=failover-order';
  final fastest = m.regions.where((r) => r.ok && gravixRegionAllowsMedia(r.entry, media, now: now)).firstOrNull;
  return 'rtt=${chosen.rttMs} why=${m.mediaSelectReason[media]?.name ?? 'measured'}'
      '${fastest == null ? '' : ' fastest=${fastest.region} rtt=${fastest.rttMs}'} measured=${m.regions.length}';
}

/// The measurement as the analytics / connection reports carry it (wire names,
/// shared with the React SDK and the tester's `regions_measured`): per probed
/// region its samples, connections, why it was probed and whether the budget cut
/// it. The backend learns its latency map (`est_rtt_ms`, shortlists) from these.
/// Null when nothing was sampled (e.g. only a cached answer).
Map<String, Object?>? gravixRegionsMeasuredReport([GravixRegionMeasurementResult? result]) {
  final r = result ?? gravixRegionMeasurement();
  if (r == null || !r.regions.any((m) => m.samplesMs.isNotEmpty)) return null;
  return {
    'measured_at': gravixIsoMs(r.measuredAt),
    'mode': (r.mode ?? GravixRegionPlanMode.all).name,
    'network': r.networkKey ?? 'unknown',
    'budget_ms': r.budget?.inMilliseconds ?? 0,
    'budget_hit': r.budgetHit,
    'early_exit': r.earlyExit,
    'elapsed_ms': r.elapsed?.inMilliseconds ?? 0,
    'best': r.best?.region,
    'best_source': r.bestSource?.name,
    if (r.selectReason != null) 'select_reason': r.selectReason!.name,
    // 0.12.4 (R4): what the home guard decided from (additive keys)
    if (r.home != null) 'home': r.home,
    if (r.anchor != null) 'anchor': r.anchor,
    'home_held': r.homeHeld,
    'regions': [
      for (final m in r.regions)
        {
          'region': m.region,
          'rtt_ms': m.rttMs,
          'status': m.state.name,
          'samples_ms': m.samplesMs,
          'conns': m.connections,
          'source': m.source.name,
          'budget_hit': m.budgetHit,
        },
    ],
  };
}

/// Why [gravixPickRegion] chose its region. Wire names = [name].
///
/// - `measured`: the measured best region (or the fastest the room offers);
/// - `pinned`: the pinned url, kept because the pick was not clearly faster;
/// - `home`: the room's home region, within the home margin of the fastest;
/// - `fallback` (2026-10-21): no measured region the room offers allows the
///   join's media and the pinned url's region does not either: the first
///   shortlist region allowing it (else the lowest `est_rtt_ms`, else the first
///   offered one that does).
enum GravixRegionPickReason { measured, pinned, home, fallback }

/// A [gravixPickRegionFor] answer: the region, why, and what the media filter did.
@immutable
class GravixRegionPick {
  const GravixRegionPick({
    required this.entry,
    required this.reason,
    this.media,
    this.skipped = const [],
    this.mediaIgnored = false,
  });

  final GravixRegionUrl entry;
  final GravixRegionPickReason reason;

  /// The join's media (null: no filter).
  final GravixRoomMedia? media;

  /// Measured regions the room offers that were passed over because they do not
  /// allow [media], fastest first.
  final List<String> skipped;

  /// No offered region allows [media]: the pick ignored it, so the join still has
  /// a region (the server refuses what it does not take; see
  /// gravix_region_failover.dart).
  final bool mediaIgnored;
}

/// The join path's choice: the measured best region if [candidates] offers it,
/// else the fastest measured region it does offer. A lookup, never a probe.
/// Null -- and `connect()` does what it did before -- when nothing fresh is
/// measured or no measured region is offered. Matched by url, else by region.
///
/// The pinned url (the token's region: the app's own choice) is kept unless the
/// pick is clearly faster in the same measurement -- the decision cache's rule,
/// more than [GravixRegionDecisionCache.switchMinGain] AND more than
/// [GravixRegionDecisionCache.switchMinGainRatio] lower. Field 2026-09-30: the
/// tester kept sgp1 (180 ms) over blr1 (167 ms), minted its token and opened its
/// standby for sgp1, and this lookup moved the join to blr1 anyway: a cold dial
/// (wsOpen 200-1300 ms instead of ~80) to another region than the token named,
/// and the region flip-flop the app was avoiding.
///
/// [homeRegion] (a viewer / guest joining someone else's room): the region the
/// room lives on, when the app's backend knows it (e.g. the token response's
/// `home_region`, [gravixHomeRegionFrom]). It wins when it is offered, measured
/// `ok`, and within [gravixHomeRegionMargin] (max(25 ms, 30 %)) of the fastest
/// offered region: joining it saves the relay hop between the viewer's region and
/// the host's (e.g. a host in sgp1 and a viewer in blr1: a few ms apart, yet
/// 2.9-3.4 % loss measured on the relay leg). Further away, the viewer's own pick stands (the room
/// is relayed to it) and the pinned rule is skipped, so a pinned home url cannot
/// keep it either. Home not measured: as if none were given. Hosts pass none.
///
/// [media] (2026-10-21, gravix_region_media.dart): only regions allowing the
/// join's media are offered -- measured, pinned and home alike. See
/// [gravixPickRegionFor].
GravixRegionUrl? gravixPickMeasuredRegion(
  String pinnedUrl,
  List<GravixRegionUrl> candidates, {
  DateTime? now,
  String? homeRegion,
  GravixRoomMedia? media,
}) => gravixPickRegionFor(pinnedUrl, candidates, now: now, homeRegion: homeRegion, media: media)?.entry;

/// [gravixPickMeasuredRegion], with why it chose that region.
({GravixRegionUrl entry, GravixRegionPickReason reason})? gravixPickRegion(
  String pinnedUrl,
  List<GravixRegionUrl> candidates, {
  DateTime? now,
  String? homeRegion,
  GravixRoomMedia? media,
}) {
  final p = gravixPickRegionFor(pinnedUrl, candidates, now: now, homeRegion: homeRegion, media: media);
  return p == null ? null : (entry: p.entry, reason: p.reason);
}

String _normUrl(String u) => u.replaceAll(RegExp(r'/+$'), '');

/// [gravixPickRegion] with the media filter's details, and one
/// `[GravixRegion] pick` line when [media] is given (the decision and its cause).
///
/// With [media]:
///  1. the candidates that allow it are the offer (entry `media`, else the last
///     `/v1/regions` answer, else allowed; a region that refused it lately is
///     not) -- none does: every candidate, [GravixRegionPick.mediaIgnored];
///  2. the measured pick, the pinned rule and the home rule run on that offer;
///  3. nothing measured on it: the pinned url stays (null, as before) when its
///     region allows [media] or is unknown; else the first shortlist region
///     allowing it, the lowest `est_rtt_ms` allowing it, or the first offered
///     one (`fallback`).
///
/// [log] false (0.9.0): no `pick` line; the caller writes its own (the join's
/// [gravixJoinUrlAsync] line carries the wait and its cause too).
GravixRegionPick? gravixPickRegionFor(
  String pinnedUrl,
  List<GravixRegionUrl> candidates, {
  DateTime? now,
  String? homeRegion,
  GravixRoomMedia? media,
  bool log = true,
}) {
  if (candidates.isEmpty) return null;
  final m = gravixRegionMeasurement(now: now);
  final allowed = media == null
      ? candidates
      : [
          for (final c in candidates)
            if (gravixRegionAllowsMedia(c, media, now: now)) c,
        ];
  final ignored = media != null && allowed.isEmpty;
  final offer = ignored ? candidates : allowed;
  final skipped = <String>[];
  final skipWhy = <String>[];
  if (m != null && media != null && !ignored) {
    final best = m.bestFor(media);
    final order = [?best, ...m.regions.where((r) => r.region != best?.region)];
    for (final r in order) {
      if (!r.ok || skipped.contains(r.region)) continue;
      final c =
          candidates.where((c) => c.url == r.url).firstOrNull ??
          candidates.where((c) => c.region == r.region).firstOrNull;
      if (c != null && !offer.contains(c)) {
        skipped.add(r.region);
        skipWhy.add('${r.region}(${gravixMediaSkipWhy(c, media, now: now)})');
      }
    }
  }

  GravixRegionPick? pick = _pickMeasured(
    pinnedUrl,
    offer,
    m,
    homeRegion: homeRegion,
    media: media,
    skipped: skipped,
    ignored: ignored,
  );
  if (pick == null && media != null && !ignored) {
    // Nothing measured on the offer. The pinned url stays unless its region is
    // known not to take [media].
    final n = gravixNormalizeRegionUrl(pinnedUrl);
    final pinnedEntry =
        candidates.where((c) => gravixNormalizeRegionUrl(c.url) == n).firstOrNull ??
        gravixLastRegionDirectory().where((c) => gravixNormalizeRegionUrl(c.url) == n).firstOrNull;
    if (pinnedEntry != null && !gravixRegionAllowsMedia(pinnedEntry, media, now: now)) {
      final fb = gravixFallbackRegion(
        GravixRegionDirectory(regions: gravixLastRegionDirectory(), shortlist: gravixLastRegionShortlist()),
        media: media,
      );
      final offered = fb == null ? null : offer.where((c) => c.region == fb.entry.region).firstOrNull;
      pick = GravixRegionPick(
        entry: offered ?? offer.first,
        reason: GravixRegionPickReason.fallback,
        media: media,
        skipped: skipped,
      );
      if (log) {
        GravixRegionLog.step(
          'pick',
          'media=${media.name} nothing-measured pinned=${pinnedEntry.region}(${gravixMediaSkipWhy(pinnedEntry, media, now: now)})'
              ' -> ${pick.entry.region} reason=fallback cause=${offered != null ? fb!.source.name : 'first-offered'}',
        );
      }
      return pick;
    }
  }
  if (media != null && log) {
    final rtt = pick == null
        ? null
        : m?.regions.where((r) => r.region == pick!.entry.region && r.ok).firstOrNull?.rttMs;
    GravixRegionLog.step(
      'pick',
      'media=${media.name}${skipWhy.isEmpty ? '' : ' skip=${skipWhy.join(',')}'}'
          '${ignored ? ' mediaIgnored(no region allows ${media.name})' : ''}'
          ' -> ${pick == null ? 'token-url cause=${m == null ? 'no-measurement' : 'nothing-measured'}' : '${pick.entry.region} rtt=${rtt ?? '?'} reason=${pick.reason.name}'}',
    );
  }
  return pick;
}

GravixRegionPick? _pickMeasured(
  String pinnedUrl,
  List<GravixRegionUrl> candidates,
  GravixRegionMeasurementResult? m, {
  String? homeRegion,
  GravixRoomMedia? media,
  List<String> skipped = const [],
  bool ignored = false,
}) {
  if (m == null || m.best == null || candidates.isEmpty) return null;
  final first = m.bestFor(media)!;
  // Home guard held home without a measured number: no measured pick (the token url /
  // the est fallback decide, as with nothing measured).
  if (m.homeHeld && !first.ok) return null;
  // 0.12.4: the same per medium (the guarded media selection held its home without a number)
  if (media != null && m.mediaHomeHeld.contains(media) && !m.bestByMedia.containsKey(media)) return null;
  GravixRegionPick answer(GravixRegionUrl e, GravixRegionPickReason reason) =>
      GravixRegionPick(entry: e, reason: reason, media: media, skipped: skipped, mediaIgnored: ignored);
  GravixRegionUrl? offeredFor(GravixRegionMeasurement r) =>
      candidates.where((c) => c.url == r.url).firstOrNull ?? candidates.where((c) => c.region == r.region).firstOrNull;
  final order = [first, ...m.regions.where((r) => r.region != first.region)];
  GravixRegionMeasurement? pickedM;
  GravixRegionUrl? picked;
  for (final r in order) {
    if (!r.ok) continue;
    final offered = offeredFor(r);
    if (offered != null) {
      pickedM = r;
      picked = offered;
      break;
    }
  }
  if (picked == null || pickedM == null) return null;

  if (homeRegion != null && homeRegion.isNotEmpty) {
    final homeM = order.where((r) => r.ok && r.region == homeRegion).firstOrNull;
    final homeOffered = homeM == null ? null : offeredFor(homeM);
    if (homeM != null && homeOffered != null) {
      var fastest = homeM;
      for (final r in order) {
        if (r.ok && offeredFor(r) != null && r.rttMs! < fastest.rttMs!) fastest = r;
      }
      if (gravixHomeRegionWithinMargin(homeMs: homeM.rttMs!, fastestMs: fastest.rttMs!)) {
        return answer(homeOffered, GravixRegionPickReason.home);
      }
      return answer(picked, GravixRegionPickReason.measured);
    }
  }

  if (_normUrl(picked.url) == _normUrl(pinnedUrl)) return answer(picked, GravixRegionPickReason.measured);
  // 0.12.5: a pinned url that is offered and measured is a fleet url; it does not hold the
  // measured pick back (the measurement's own anchor is the keep rule)
  if (GravixRegionHomeGuard.fleetUrlIsFallback) return answer(picked, GravixRegionPickReason.measured);
  final pinnedM = m.regions.where((r) => r.ok && _normUrl(r.url) == _normUrl(pinnedUrl)).firstOrNull;
  final pinned = candidates.where((c) => _normUrl(c.url) == _normUrl(pinnedUrl)).firstOrNull;
  if (pinnedM == null || pinned == null) return answer(picked, GravixRegionPickReason.measured);
  final gain = pinnedM.rttMs! - pickedM.rttMs!;
  final needed = [
    GravixRegionDecisionCache.switchMinGain.inMilliseconds.toDouble(),
    pinnedM.rttMs! * GravixRegionDecisionCache.switchMinGainRatio,
  ].reduce((a, b) => a > b ? a : b);
  return gain > needed
      ? answer(picked, GravixRegionPickReason.measured)
      : answer(pinned, GravixRegionPickReason.pinned);
}

/// 0.12.5: [url] is a region of the Gravix production fleet, one the SDK may replace by its
/// own region pick ([GravixRegionHomeGuard.fleetUrlIsFallback]): a server of the compiled-in
/// production list (gravix_region_snapshot.dart), or a region of the last `/v1/regions`
/// answer when that answer is the Gravix console's ([gravixLastRegionDirectoryIsConsole]).
///
/// Any other url is dialled as given: an app's own server -- also one its own directory or
/// its own `regionUrls` measurement lists -- and any other Gravix-domain
/// host (a separate or test fleet has its own keys: a token for it is
/// refused by the production regions). A retired host
/// ([RetiredServerException.retiredHosts]) is never one, so its connect still fails with
/// the typed error. A lookup. Never throws.
bool gravixIsFleetUrl(String url, {DateTime? now}) {
  try {
    if (RetiredServerException.retiredHostOf(url) != null) return false;
    // the same server whatever the scheme (wss / https), an explicit default port or a path
    final n = _serverOf(url);
    if (n == null) return false;
    if (gravixLastRegionDirectoryIsConsole() && gravixLastRegionDirectory().any((e) => _serverOf(e.url) == n)) {
      return true;
    }
    // ignore: invalid_use_of_visible_for_testing_member
    final testSuffixes = gravixTestFleetHostSuffixes;
    if (testSuffixes.isNotEmpty) {
      final host = n.substring(0, n.lastIndexOf(':'));
      if (testSuffixes.any(host.endsWith)) {
        if (gravixLastRegionDirectory().any((e) => _serverOf(e.url) == n)) return true;
        final m = gravixRegionMeasurement(now: now);
        if (m != null && m.regions.any((r) => _serverOf(r.url) == n)) return true;
      }
    }
    final production = gravixRegionSnapshotFor(kGravixDefaultRegionsUrl) ?? const <GravixRegionUrl>[];
    return production.any((e) => _serverOf(e.url) == n);
  } catch (_) {
    return false;
  }
}

/// 0.12.5: a join to [url] takes part in the SDK's region choice: [gravixIsFleetUrl], or a
/// Gravix-domain host while no console directory is known yet (the
/// measurement is started and waited for; only then is it known whether the directory
/// lists that host -- if it does not, the url is dialled as given). Never a retired host,
/// never an app's own server.
bool gravixIsFleetJoinUrl(String url) {
  if (gravixIsFleetUrl(url)) return true;
  final known =
      gravixLastRegionDirectoryIsConsole() ||
      // ignore: invalid_use_of_visible_for_testing_member
      (gravixTestFleetHostSuffixes.isNotEmpty && gravixLastRegionDirectory().isNotEmpty);
  return !known && gravixIsFleetHost(url) && RetiredServerException.retiredHostOf(url) == null;
}

// host:port of [url] (the scheme's default port when none is given); null: no host.
String? _serverOf(String url) {
  final u = Uri.tryParse(url.trim());
  if (u == null || u.host.isEmpty) return null;
  final secure = u.scheme == 'wss' || u.scheme == 'https';
  return '${u.host.toLowerCase()}:${u.hasPort ? u.port : (secure ? 443 : 80)}';
}

/// 0.12.5: [url]'s host is [kGravixDomain] / [kGravixTestDomain] or under one of them (any
/// scheme; a look-alike with the domain in the middle is not). Never throws.
bool gravixIsFleetHost(String url) {
  try {
    var host = (Uri.tryParse(url.trim())?.host ?? '').toLowerCase();
    while (host.endsWith('.')) {
      host = host.substring(0, host.length - 1);
    }
    for (final d in const [kGravixDomain, kGravixTestDomain]) {
      if (host == d || host.endsWith('.$d')) return true;
    }
  } catch (_) {
    // not a url
  }
  return false;
}

/// 0.12.5: the regions url the SDK measures with when the app never called
/// [gravixStartRegionMeasurement].
const kGravixDefaultRegionsUrl = 'https://console.gravixcloud.com/v1/regions';

/// 0.12.5 (owner 2026-12-06: an app cannot pin the region by leaving the measurement
/// out): a connect / join with a fleet url starts the region measurement itself when
/// none is running ([gravixEnsureRegionMeasurement]), with [kGravixDefaultRegionsUrl].
/// An app's own [gravixStartRegionMeasurement] call (its url) replaces it. False: only
/// the app starts it (0.12.4 and before); also off with
/// `GravixRegionHomeGuard.fleetUrlIsFallback = false`.
bool gravixAutoRegionMeasurement = true;

/// Replaces the start of the SDK's own measurement (tests: nothing may reach the network).
@visibleForTesting
GravixRegionMeasurementHandle? Function(String regionsUrl)? gravixAutoRegionMeasurementStart;

/// 0.12.5: the measurement handle in use; when there is none and
/// [gravixAutoRegionMeasurement] is on, the SDK starts one with
/// [kGravixDefaultRegionsUrl] (periodic refresh and network watch as an app's own).
/// Called by a connect / join whose url is a fleet url; an app may call it at start-up
/// instead of [gravixStartRegionMeasurement]. Null: off, or the start failed. Never throws.
GravixRegionMeasurementHandle? gravixEnsureRegionMeasurement() {
  final active = _activeHandle;
  if (active != null) return active;
  if (!gravixAutoRegionMeasurement || !GravixRegionHomeGuard.fleetUrlIsFallback) return null;
  try {
    final start = gravixAutoRegionMeasurementStart;
    final h = start != null
        ? start(kGravixDefaultRegionsUrl)
        : gravixStartRegionMeasurement(regionsUrl: kGravixDefaultRegionsUrl);
    if (h == null) return null;
    h._startedBySdk = true;
    GravixRegionLog.step(
      'measure',
      'started by the SDK cause=no-app-start url=${Uri.tryParse(kGravixDefaultRegionsUrl)?.host}',
    );
    return h;
  } catch (e) {
    GravixRegionLog.step('measure', 'SDK start failed (${e.runtimeType})');
    return null;
  }
}

/// The measured regions as join candidates, for a connect whose token came with
/// no region list -- only when [connectUrl] is itself a measured region (a url
/// outside them, e.g. the app's own server, is never redirected). Else empty.
///
/// [media] (2026-10-27): [connectUrl] is a fleet region of the last
/// `/v1/regions` answer that was not measured (outside this caller's shortlist)
/// and does not allow [media] (doh1 audio-only, a video join): the candidates
/// are the measured regions plus the directory, so [gravixPickRegionFor] moves
/// the join to the best measured region allowing [media], else the first
/// shortlist region allowing it. No region allows [media]: empty (the token url
/// stays) and the log says why. A lookup, nothing sent. Field 2026-10-27: such a
/// video join stayed on doh1 and its camera publish was refused.
///
/// [homeRegion] (0.9.0, a viewer's join): [connectUrl] is a fleet region of the
/// last `/v1/regions` answer that this caller's measurement never probed (outside
/// its shortlist, e.g. a Dhaka home from Doha): the candidates are the measured
/// regions plus the directory, so the viewer goes to the measured best (an
/// unmeasured home counts as none). A host (no [homeRegion]) keeps its url.
List<GravixRegionUrl> gravixMeasuredCandidates(
  String connectUrl, {
  DateTime? now,
  GravixRoomMedia? media,
  String? homeRegion,
}) {
  final m = gravixRegionMeasurement(now: now);
  String norm(String u) => u.replaceAll(RegExp(r'/+$'), '');
  if (m != null && m.regions.any((r) => norm(r.url) == norm(connectUrl))) {
    return [for (final r in m.regions) r.entry];
  }
  // 0.12.5 (GravixRegionHomeGuard.fleetUrlIsFallback): a fleet url that was not measured
  // (outside the shortlist, or a fleet host the directory does not list) does not keep the
  // join: the measured regions plus the directory are the candidates, for a host too.
  // (a directory region that does not take [media] keeps the media rule below, and its log)
  final fleetDirEntry = gravixLastRegionDirectory()
      .where((c) => gravixNormalizeRegionUrl(c.url) == gravixNormalizeRegionUrl(connectUrl))
      .firstOrNull;
  final mediaRule = media != null && fleetDirEntry != null && !gravixRegionAllowsMedia(fleetDirEntry, media, now: now);
  if (GravixRegionHomeGuard.fleetUrlIsFallback &&
      !mediaRule &&
      m != null &&
      (m.best?.ok ?? false) &&
      gravixIsFleetUrl(connectUrl)) {
    final out = <GravixRegionUrl>[for (final r in m.regions) r.entry];
    for (final c in gravixLastRegionDirectory()) {
      if (!out.any((o) => o.region == c.region || norm(o.url) == norm(c.url))) out.add(c);
    }
    GravixRegionLog.step(
      'candidates',
      'fleet-url=${Uri.tryParse(connectUrl)?.host ?? '?'} unmeasured -> directory+measured${homeRegion == null || homeRegion.isEmpty ? '' : ' home=$homeRegion'}',
    );
    return out;
  }
  if (homeRegion != null && homeRegion.isNotEmpty && m != null && (m.best?.ok ?? false)) {
    final dir = gravixLastRegionDirectory();
    final n = gravixNormalizeRegionUrl(connectUrl);
    final token = dir.where((c) => gravixNormalizeRegionUrl(c.url) == n).firstOrNull;
    if (token != null && (media == null || gravixRegionAllowsMedia(token, media, now: now))) {
      final out = <GravixRegionUrl>[for (final r in m.regions) r.entry];
      for (final c in dir) {
        if (!out.any((o) => o.region == c.region || norm(o.url) == norm(c.url))) out.add(c);
      }
      GravixRegionLog.step('candidates', 'home=$homeRegion pinned=${token.region} unmeasured -> directory+measured');
      return out;
    }
  }
  if (media == null) return const [];
  final dir = gravixLastRegionDirectory();
  final n = gravixNormalizeRegionUrl(connectUrl);
  final token = dir.where((c) => gravixNormalizeRegionUrl(c.url) == n).firstOrNull;
  if (token == null || gravixRegionAllowsMedia(token, media, now: now)) return const [];
  final why = '${token.region}(${gravixMediaSkipWhy(token, media, now: now)})';
  if (!dir.any((c) => gravixRegionAllowsMedia(c, media, now: now))) {
    GravixRegionLog.step('candidates', 'media=${media.name} pinned=$why kept cause=no-region-allows-${media.name}');
    return const [];
  }
  final out = <GravixRegionUrl>[for (final r in m?.regions ?? const <GravixRegionMeasurement>[]) r.entry];
  for (final c in dir) {
    if (!out.any((o) => o.region == c.region || norm(o.url) == norm(c.url))) out.add(c);
  }
  GravixRegionLog.step(
    'candidates',
    'media=${media.name} pinned=$why unmeasured -> directory+measured cause=media-not-allowed',
  );
  return out;
}

/// Measure now, then every [refresh] and whenever the network changes. Call once
/// when the app starts, e.g. with `https://<console host>/v1/regions`. Never throws.
class GravixRegionMeasurementHandle {
  GravixRegionMeasurementHandle._(this._run, this._timer, this._sub, this._onStop, this._inFlight, this._lastEnded);
  final Future<GravixRegionMeasurementResult> Function() _run;
  final Timer? _timer;
  final StreamSubscription<Object?>? _sub;
  final void Function() _onStop;
  final Future<GravixRegionMeasurementResult>? Function() _inFlight;
  final DateTime? Function() _lastEnded;
  late final Future<GravixRegionMeasurementResult> ready;

  /// 0.12.5: the `/v1/regions` url this handle fetches (null: a fixed region list).
  String? get regionsUrl => _regionsUrl;
  String? _regionsUrl;

  /// 0.12.5: the SDK started this handle itself ([gravixEnsureRegionMeasurement]): the
  /// app never called [gravixStartRegionMeasurement].
  bool get startedBySdk => _startedBySdk;
  bool _startedBySdk = false;
  // started with a regions url and nothing else: a repeated start is a no-op
  bool _plain = false;

  /// Measure again now (joins the run in flight, if any).
  Future<GravixRegionMeasurementResult> refresh() => _run();

  /// 0.9.0: the run under way (start-up, refresh, network change, confirm), or
  /// null when none is.
  Future<GravixRegionMeasurementResult>? get inFlight => _inFlight();

  /// 0.9.0: when the last run of this handle ended (null: none has yet).
  DateTime? get lastRunEndedAt => _lastEnded();

  /// Stop re-measuring. The last answer stays until its TTL.
  void stop() {
    _timer?.cancel();
    _sub?.cancel();
    _onStop();
    if (identical(_activeHandle, this)) _activeHandle = null;
  }
}

///
/// [store] keeps the fetched list for a start-up with the gateway unreachable;
/// default [GravixSharedPrefsRegionListStore] (see [GravixRegionListStore]).
/// [sampler], [samplerFor], [fetchList] and [fetchDirectory] replace the network
/// steps, and [shortlist], [budget], [networkKey] and [networkType] are passed
/// through, as in [gravixMeasureRegions]. [currentRegion] is read at every run
/// (the app's region in use may change between runs).
GravixRegionMeasurementHandle gravixStartRegionMeasurement({
  String? regionsUrl,
  List<GravixRegionUrl>? regionUrls,
  Duration refresh = kGravixRegionMeasurementRefresh,
  GravixRegionListStore? store,
  bool watchNetwork = true,
  GravixRegionSampler? sampler,
  GravixRegionSamplerFactory? samplerFor,
  GravixRegionListFetcher? fetchList,
  GravixRegionDirectoryFetcher? fetchDirectory,
  List<String>? shortlist,
  Duration? budget,
  String? Function()? currentRegion,
  GravixRegionNetworkReader? networkKey,
  GravixRegionNetworkReader? networkType,
}) {
  // 0.12.5: a second start is a no-op (the same regions url, nothing else given), and an
  // app's start replaces the one the SDK made itself (the app's url wins).
  final plain =
      regionsUrl != null &&
      regionUrls == null &&
      store == null &&
      sampler == null &&
      samplerFor == null &&
      fetchList == null &&
      fetchDirectory == null &&
      shortlist == null &&
      budget == null &&
      currentRegion == null &&
      networkKey == null &&
      networkType == null &&
      watchNetwork &&
      refresh == kGravixRegionMeasurementRefresh;
  final active = _activeHandle;
  if (active != null) {
    if (GravixRegionHomeGuard.fleetUrlIsFallback && plain && active._plain && active.regionsUrl == regionsUrl) {
      if (active._startedBySdk) GravixRegionLog.step('measure', "app start: the SDK's run kept (the same url)");
      active._startedBySdk = false;
      return active;
    }
    if (active._startedBySdk) {
      GravixRegionLog.step('measure', "app start replaces the SDK's");
      active.stop();
    }
  }
  Future<GravixRegionMeasurementResult>? running;
  DateTime? lastEnded;
  // The list store matters only when the list is fetched.
  Future<GravixRegionListStore?> resolveStore() async =>
      store ?? (regionUrls == null && regionsUrl != null ? await _persistentStore() : null);
  Future<GravixRegionMeasurementResult> run() => running ??= resolveStore()
      .then(
        (st) => gravixMeasureRegions(
          regionsUrl: regionsUrl,
          regionUrls: regionUrls,
          store: st,
          sampler: sampler,
          samplerFor: samplerFor,
          fetchList: fetchList,
          fetchDirectory: fetchDirectory,
          shortlist: shortlist,
          budget: budget,
          currentRegion: currentRegion?.call(),
          networkKey: networkKey,
          networkType: networkType,
        ),
      )
      .whenComplete(() {
        running = null;
        lastEnded = DateTime.now();
      });
  // A rival that won once (`confirming`) is measured again soon instead of at
  // the next refresh: joins move only after a second win, and that second run
  // should not be 5 minutes away when the held region really got worse.
  Timer? confirm;
  var stopped = false;
  Future<GravixRegionMeasurementResult> runAndConfirm() => run().then((r) {
    final mediaConfirming =
        GravixRegionHomeGuard.everyPath && r.mediaSelectReason.values.contains(GravixRegionSelectReason.confirming);
    if (!stopped && (r.selectReason == GravixRegionSelectReason.confirming || mediaConfirming) && confirm == null) {
      confirm = Timer(kGravixRegionConfirmDelay, () {
        confirm = null;
        if (!stopped) runAndConfirm();
      });
    }
    return r;
  });
  final timer = refresh > Duration.zero ? Timer.periodic(refresh, (_) => runAndConfirm()) : null;
  StreamSubscription<Object?>? sub;
  if (watchNetwork) {
    try {
      sub = Connectivity().onConnectivityChanged.listen((_) => runAndConfirm());
    } catch (_) {
      // no connectivity plugin on this platform: the periodic refresh still runs
    }
  }
  final handle = GravixRegionMeasurementHandle._(
    runAndConfirm,
    timer,
    sub,
    () {
      stopped = true;
      confirm?.cancel();
    },
    () => running,
    () => lastEnded,
  );
  handle
    .._regionsUrl = regionUrls == null ? regionsUrl : null
    .._plain = plain;
  // 0.9.0: registered first, so a join made while the first run is out waits for it
  _activeHandle = handle;
  handle.ready = runAndConfirm();
  return handle;
}

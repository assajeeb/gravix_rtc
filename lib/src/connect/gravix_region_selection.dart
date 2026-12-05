// Copyright (c) 2024-2026 Gravity Compile. MIT License; see LICENSE.
//
// Which measured region joins use: the pure half of the start-up measurement's
// decision, rule for rule the React SDK's src/core/room/region/regionSelection.ts.
// Both SDKs run test/fixtures/region_selection_cases.json; the same fixture must
// give the same choice.
//
// Why (field test 2026-10-04, owner's phone in Bangladesh): sgp1 and blr1 measure
// within a few ms of each other from there. Four sessions in 15 minutes went
// blr1, sgp1, sgp1, blr1, and one audio room ended up cross-region (host sgp1,
// viewer blr1, 2.9-3.4 % loss on the relay leg). The keep-current rule existed,
// but it had nothing to keep:
//   - the region in use was only remembered while the per-network answer was
//     fresh (10 min). After that, every measurement picked the plain fastest, so
//     noise of a few ms moved the user;
//   - one measurement was enough to move, so one noisy run (a cold radio, a
//     sample cut by the budget) moved the user too.
//
// Now the last good region is an ANCHOR, kept per network for
// [kGravixRegionAnchorLife] (hours, not the 10-minute answer TTL), and a rival
// must beat it by the keep-current margin (max(30 ms, 20 %), the decision cache's
// rule) in [kGravixRegionConfirmRuns] CONSECUTIVE measurements before joins move.
// Only a failed anchor (it answered with an error / not at all) moves at once.
//
// The home-region rule ([gravixHomeRegionWithinMargin]) is the viewer side of
// the same problem: a viewer that picks its own fastest region while the host is
// on another one a few ms slower pays a relay hop (latency, a server hop, relay
// bandwidth, and that leg's loss) for nothing.
import 'dart:math' as math;

import 'gravix_region_cache.dart';

/// How long the last good region is kept as the anchor for a network, measured or
/// not. The answer TTL (`shortlist_ttl_s`, 10 min) only decides whether a start-up
/// may use the cached answer before measuring; the anchor decides what a new
/// measurement must beat.
const kGravixRegionAnchorLife = Duration(hours: 12);

/// Consecutive measurements a rival must win (by the keep-current margin) before
/// joins move to it.
const kGravixRegionConfirmRuns = 2;

/// After a measurement in which a rival won once, measure again this soon, so a
/// genuinely better region (or a degraded anchor) is confirmed in seconds rather
/// than at the next 5-minute refresh.
const kGravixRegionConfirmDelay = Duration(seconds: 20);

/// The home-region margin: a viewer joins the room's home region when its RTT is
/// at most this much above the fastest region's -- the larger of an absolute
/// floor and a fraction of the fastest region's RTT.
const kGravixHomeRegionMarginMin = Duration(milliseconds: 25);
const kGravixHomeRegionMarginRatio = 0.3;

/// One measured region as the selection sees it. [status] = `ok` | `failed` |
/// `unmeasured` (the measurement's wire names).
class GravixRegionSample {
  const GravixRegionSample({required this.region, required this.status, this.rttMs});
  final String region;
  final String status;
  final int? rttMs;
  bool get ok => status == 'ok' && rttMs != null;
}

/// A rival that beat the anchor by the margin in [wins] consecutive measurements.
class GravixRegionChallenger {
  const GravixRegionChallenger(this.region, this.wins);
  final String region;
  final int wins;

  Map<String, Object?> toJson() => {'region': region, 'wins': wins};

  static GravixRegionChallenger? fromJson(Object? o) => o is Map && o['region'] is String && o['wins'] is int
      ? GravixRegionChallenger(o['region'] as String, o['wins'] as int)
      : null;
}

/// Why [GravixRegionSelection.region] was chosen. Wire names = [name].
///
/// - `fastest`: no anchor (or the anchor is the fastest);
/// - `kept`: the anchor, within the margin of the fastest;
/// - `confirming`: the anchor, although a rival beat it by the margin (or the
///   anchor got no answer within the budget) -- not yet in enough consecutive runs;
/// - `switched`: the rival won its confirming run;
/// - `anchorFailed`: the anchor failed, the fastest at once;
/// - `anchorGone`: the anchor was not measured this run at all (no longer listed).
/// - `homeHeld` (2026-11-26): the nearest region ([gravixSelectRegion]'s `home`),
///   although a rival measured faster -- its lead was not on repeated samples.
enum GravixRegionSelectReason { fastest, kept, confirming, switched, anchorFailed, anchorGone, homeHeld }

/// The home guard (2026-11-26). Field: about 52 of ~4,000
/// Bangladesh sessions a day joined blr1 instead of dac1 and then sat at 1.5-7 s server
/// RTT. On a weak mobile link a region's RTT is the minimum of two warm samples, so ONE
/// lucky blr1 sample beat a congested dac1 moment; with no anchor yet on that network
/// (first run, a new carrier key) the plain fastest won, and became the anchor.
///
/// With the guard, leaving the nearest region (the gateway's `shortlist[0]`) needs real
/// evidence: the home region failed (no answer at all), or a rival beat home's best
/// sample by the keep margin on EVERY one of at least two warm samples. Setting
/// [enabled] to false is the rollback to the 0.12.1 rule (plain fastest / anchor only).
abstract final class GravixRegionHomeGuard {
  /// On by default. Read at the start of every measurement run.
  static bool enabled = true;

  // 0.12.4 (2026-12-05, research R2/R4): the guard still let ONE run move a user off home
  // (a home probe that never answered skipped it; with no anchor a rival with evidence won
  // at once), the pick then stuck for 12 h, and the per-media / video-probe / race paths
  // never passed home. Each option below has a rollback value that restores 0.12.3; see
  // [rollbackTo0123]. All read at the start of every run (and by the race / in-call watch).

  /// The absolute cap's floor: a rival whose SLOWEST warm sample is above
  /// max([rivalCapFloor], [rivalCapHomeEstRatio] x home's `est_rtt_ms`) is a weak link,
  /// not a better region: it never takes the user off home (nor wins a race over home).
  /// [Duration.zero] = no cap (0.12.3).
  static Duration rivalCapFloor = kGravixHomeRivalCapFloor;

  /// The cap's multiple of home's `est_rtt_ms` (home without an estimate: the floor alone).
  static double rivalCapHomeEstRatio = kGravixHomeRivalCapEstRatio;

  /// With no anchor (first run on a network), a rival that beats home on repeated samples
  /// gets a vote and the run holds home (`confirming`); the confirm run 20 s later may
  /// switch. Only when a rival beats home: a healthy home costs nothing. False = 0.12.3
  /// (the rival at once).
  static bool confirmWithoutAnchor = true;

  /// The guard on the per-media selection, the background video probe and the connect /
  /// restart race (first-responder race: the cap only). False = 0.12.3 (main pick only).
  static bool everyPath = true;

  /// How long an anchor on a region OTHER than home lives, counted from when that region
  /// became the anchor (no refresh while it stays). [kGravixRegionAnchorLife] (12 h,
  /// refreshed by every run) = 0.12.3. An expired away anchor keeps one vote, so a region
  /// that really is faster comes back after one clean run.
  static Duration awayAnchorLife = kGravixAwayAnchorLife;

  /// In-call: when the connected region is not home and the media round trip stays above
  /// [inCallRttLimit] for [inCallRttFor], clear that region's anchor (and the held answer),
  /// so the NEXT join re-decides. Never moves the call itself. False = 0.12.3 (no watch).
  static bool clearAwayAnchorOnHighRtt = true;
  static Duration inCallRttLimit = const Duration(milliseconds: 800);
  static Duration inCallRttFor = const Duration(seconds: 30);

  /// 0.12.5: a join whose wait for the run in flight ran out
  /// (gravix_region_join_wait.dart, 800 ms) with nothing measured dials HOME at once when
  /// home already answered warm in that run and no sampled rival leads it by the keep
  /// margin, instead of the token's url. No extra wait. Only for a token without a room
  /// home region (the est fallback decides for the others). Field 2026-12-05 (Dhaka LTE,
  /// first start after an install): the run ended 75-190 ms after the wait in 3 of 4
  /// starts and the join took the token's region (blr1, 113 ms) although dac1 had
  /// answered twice (42 ms). False = 0.12.4 and before (the token's url).
  static bool homeWarmJoin = true;

  /// 0.12.5 (owner 2026-12-06): the SDK chooses the region. A fleet url handed over by the
  /// app or its token server (a production region: gravixIsFleetUrl -- a region of the last
  /// `/v1/regions` answer / the measurement: [gravixIsFleetUrl]) is only the LAST fallback:
  ///  - a join without a token region list whose url was not measured (outside the
  ///    shortlist) takes the measured pick all the same;
  ///  - a measured pick is not held back by the url's 30 ms / 20 % keep rule, and a
  ///    connect / restart race gives the url no 15 ms tie-break;
  ///  - nothing measured (or home held without a number): the gateway's nearest region
  ///    allowing the join's media, the url as the last rung;
  ///  - a standby opened at the token's url while nothing was known does not beat a later
  ///    pick; a raw `Room.connect(url, token)` runs the same lookup first.
  /// A url on any other host is dialled as given, and a token with a room `homeRegion`
  /// keeps the home rule. Independent of [enabled]. False = 0.12.4 and before (the url
  /// keeps the join on each of those paths).
  static bool fleetUrlIsFallback = true;

  /// Every option above at its 0.12.3 value ([enabled] stays as it is).
  static void rollbackTo0123() {
    fleetUrlIsFallback = false;
    homeWarmJoin = false;
    rivalCapFloor = Duration.zero;
    confirmWithoutAnchor = false;
    everyPath = false;
    awayAnchorLife = kGravixRegionAnchorLife;
    clearAwayAnchorOnHighRtt = false;
    // 0.13.0: and the first-join additions (snapshot sampling, early signalling, home-fast)
    GravixFirstJoin.rollback();
  }

  /// Every option at its default (tests).
  static void restoreDefaults() {
    enabled = true;
    rivalCapFloor = kGravixHomeRivalCapFloor;
    rivalCapHomeEstRatio = kGravixHomeRivalCapEstRatio;
    confirmWithoutAnchor = true;
    everyPath = true;
    awayAnchorLife = kGravixAwayAnchorLife;
    clearAwayAnchorOnHighRtt = true;
    inCallRttLimit = const Duration(milliseconds: 800);
    inCallRttFor = const Duration(seconds: 30);
    homeWarmJoin = true;
    fleetUrlIsFallback = true;
    GravixFirstJoin.restoreDefaults();
  }

  /// The cap for a home with [homeEstMs] (`est_rtt_ms`), or null when the cap is off.
  static int? rivalCapMs(double? homeEstMs) {
    final floor = rivalCapFloor.inMilliseconds;
    if (floor <= 0) return null;
    final byEst = homeEstMs == null ? 0 : (homeEstMs * rivalCapHomeEstRatio).round();
    return math.max(floor, byEst);
  }
}

/// 0.12.5: two first-join speed-ups for apps whose users join a room seconds after the
/// app opens (field 2026-12-05, LTE, fresh install: directory fetch 425 ms + measurement
/// wait ~390 ms + signalling connect ~450 ms + ICE/DTLS ~410 ms = 1.69 s). Each has its
/// own rollback; both are read when a run / a join starts.
abstract final class GravixFirstJoin {
  /// The first measurement run of an install samples the regions of the compiled-in
  /// snapshot (gravix_region_snapshot.dart) from t=0, in parallel with the `/v1/regions`
  /// fetch, instead of after it. The live directory still decides everything: which
  /// regions count, home, the selection, the anchor. Only while nothing is persisted.
  /// False = 0.12.4 (fetch first, then sample).
  static bool directorySnapshot = true;

  /// A join waiting for the measurement opens the signalling connection to the home
  /// region (TCP + TLS only: a host standby, no join request) as soon as home's first
  /// warm sample is in. The pick lands on home: the join's upgrade goes over it. Elsewhere:
  /// it is closed at once. One at a time, fleet hosts only (gravix_early_signal.dart).
  /// False = 0.12.4 (the connection starts after the pick).
  static bool earlySignalConnect = true;

  /// A join waiting for the measurement stops waiting and takes the home region as soon
  /// as home has [homeFastSamples] warm samples at or under [homeFastMaxRtt] and no sampled
  /// rival is ahead by the keep margin -- from [homeFastFrom] after the wait began (log
  /// `cause=home-fast`). Field 2026-12-06 (Redmi, LTE): home warm at 244 ms with 34 ms,
  /// but the run was still out, so the pick waited the full 800 ms (first join 1.78 s).
  /// Needs [GravixRegionHomeGuard.homeWarmJoin]. False = wait for the run or the bound.
  static bool homeFastPick = true;
  static Duration homeFastMaxRtt = const Duration(milliseconds: 80);
  static Duration homeFastFrom = const Duration(milliseconds: 300);
  static const homeFastSamples = 2;

  /// All three off: the 0.12.4 first join.
  static void rollback() {
    directorySnapshot = false;
    earlySignalConnect = false;
    homeFastPick = false;
  }

  /// All at their defaults (tests).
  static void restoreDefaults() {
    directorySnapshot = true;
    earlySignalConnect = true;
    homeFastPick = true;
    homeFastMaxRtt = const Duration(milliseconds: 80);
    homeFastFrom = const Duration(milliseconds: 300);
  }
}

/// Defaults of [GravixRegionHomeGuard]'s 0.12.4 options.
const kGravixHomeRivalCapFloor = Duration(milliseconds: 300);
const kGravixHomeRivalCapEstRatio = 3.0;
const kGravixAwayAnchorLife = Duration(hours: 1);

/// Warm samples a rival needs before it can count as faster than the home region.
const kGravixHomeEvidenceSamples = 2;

class GravixRegionSelection {
  const GravixRegionSelection({required this.region, required this.reason, this.challenger, this.capped = const []});

  /// The region joins should use.
  final String region;
  final GravixRegionSelectReason reason;

  /// The challenger state to keep for the next measurement (null = none).
  final GravixRegionChallenger? challenger;

  /// 0.12.4: the rivals the absolute cap set aside this run (for the log).
  final List<String> capped;
}

/// The keep-current margin against an anchor measured at [anchorMs]: max(30 ms,
/// 20 %), the decision cache's rule.
double gravixAnchorMargin(int anchorMs) => math.max(
  GravixRegionDecisionCache.switchMinGain.inMilliseconds.toDouble(),
  anchorMs * GravixRegionDecisionCache.switchMinGainRatio,
);

/// Picks the region joins use from one measurement, with hysteresis. Pure: same
/// inputs, same answer, in both SDKs. Null when no region measured `ok` (the
/// caller falls back to the gateway's guess).
///
/// [anchor]: the last good region for this network (null = none).
/// [challenger]: the rival state from the previous measurement on this network.
///
/// Rules:
/// 1. no `ok` region: null, challenger unchanged (a run with no evidence neither
///    confirms nor resets anything);
/// 2. no anchor, or the anchor is the fastest: the fastest, challenger cleared;
/// 3. the anchor not among the samples: the fastest (`anchorGone`);
/// 4. the anchor `failed`: the fastest at once (`anchorFailed`);
/// 5. the anchor `ok` and the fastest beats it by no more than the margin: the
///    anchor (`kept`), challenger cleared;
/// 6. otherwise (beaten by more than the margin, or the anchor `unmeasured`: the
///    rival answered within the budget and the anchor did not) the fastest gets a
///    vote -- one more if it is the same challenger as last time, else its first.
///    At [kGravixRegionConfirmRuns] votes: the fastest (`switched`); before that:
///    the anchor (`confirming`) -- when [anchorKnown] says the caller can still
///    use it (an `unmeasured` anchor needs a last-known RTT), else the fastest.
///
/// [home] (the home guard, [GravixRegionHomeGuard]; null = the rules above, exactly):
/// the nearest region, with [warmMs] every region's warm samples. When the run would
/// leave [home] -- no anchor, or the anchor IS home -- and home did not fail, a rival
/// counts only with >= [kGravixHomeEvidenceSamples] warm samples, at its SLOWEST one
/// ("clearly faster on repeated samples"):
/// - home `ok`, no rival with evidence beats it by the margin: home (`homeHeld`, or
///   `fastest` when home is the plain fastest; `kept` when home is the anchor);
/// - otherwise, no anchor: the fastest rival with evidence at once; anchor = home: the
///   rules above over home and the rivals with evidence (a vote, two to switch);
/// - home `unmeasured` (no answer within the budget, not a failure) and no rival with
///   evidence: null (no decision; the caller falls back to `shortlist[0]` = home), or
///   the anchor kept when it is home and [anchorKnown]. [homeColdMs]: home's cold
///   (first) sample when it gave one -- a rival must then beat it on every warm sample.
/// - anchored on another region than home: home (`homeHeld`) when home has repeated
///   evidence of being no worse (every warm sample within the margin of the anchor's
///   best); else the rules above.
///
/// 0.12.4 (both null / false = exactly 0.12.3):
/// - [rivalCapMs]: a rival (not home) whose slowest warm sample (its RTT when it has no
///   warm list) is above the cap never counts: not against a measured home, not when home
///   failed (then a rival also needs >= [kGravixHomeEvidenceSamples] warm samples; none
///   left: null, the caller's fallback = home), not when the anchor failed. Anchored away on a capped region with home `ok` and faster:
///   home (`homeHeld`) at once.
/// - [confirmWithoutAnchor]: no anchor and a rival with evidence beats home: home
///   (`confirming`, a vote for the rival, [challenger] counted as for an anchor); the
///   rival only on its [kGravixRegionConfirmRuns]th consecutive win (`switched`). Home
///   `unmeasured` gives a `confirming` selection on home with no number: the caller treats
///   it as its fallback (home).
GravixRegionSelection? gravixSelectRegion(
  List<GravixRegionSample> samples, {
  String? anchor,
  GravixRegionChallenger? challenger,
  bool anchorKnown = true,
  String? home,
  Map<String, List<int>> warmMs = const {},
  int? homeColdMs,
  int? rivalCapMs,
  bool confirmWithoutAnchor = false,
}) {
  // The slowest warm sample of [s] (its RTT when there is no warm list).
  int? slowest(GravixRegionSample s) {
    final w = warmMs[s.region];
    if (w != null && w.isNotEmpty) return w.reduce(math.max);
    return s.ok ? s.rttMs : null;
  }

  final capped = <String>[
    if (home != null && rivalCapMs != null)
      for (final s in samples)
        if (s.region != home && (slowest(s) ?? 0) > rivalCapMs) s.region,
  ];
  GravixRegionSelection withCapped(GravixRegionSelection sel) => capped.isEmpty
      ? sel
      : GravixRegionSelection(region: sel.region, reason: sel.reason, challenger: sel.challenger, capped: capped);
  GravixRegionSelection? wc(GravixRegionSelection? sel) => sel == null ? null : withCapped(sel);
  final uncapped = capped.isEmpty
      ? samples
      : [
          for (final s in samples)
            if (!capped.contains(s.region)) s,
        ];

  if (home != null && (anchor == null || anchor == home)) {
    final h = samples.where((s) => s.region == home).firstOrNull;
    if (h != null && h.status != 'failed') {
      return wc(
        _gravixSelectHomeGuarded(
          uncapped,
          h,
          anchor: anchor,
          challenger: challenger,
          anchorKnown: anchorKnown,
          warmMs: warmMs,
          homeColdMs: homeColdMs,
          confirmWithoutAnchor: confirmWithoutAnchor,
          all: samples,
        ),
      );
    }
    if (h != null && rivalCapMs != null) {
      // 0.12.4: home failed (no answer at all, after the measurement's one retry). Only a
      // rival under the cap AND with repeated evidence (>= kGravixHomeEvidenceSamples warm
      // samples) may take the user: one lucky sample then a timeout is a weak link too. None:
      // no decision (the caller's fallback = home; its connect ladder covers a dead home).
      final eligible = [
        for (final s in uncapped)
          if (s.region != home && s.ok && (warmMs[s.region]?.length ?? 0) >= kGravixHomeEvidenceSamples) s,
      ];
      if (eligible.isEmpty) return null;
      return wc(
        _gravixSelectRegion([h, ...eligible], anchor: anchor, challenger: challenger, anchorKnown: anchorKnown),
      );
    }
  }
  if (home != null && anchor != null && anchor != home) {
    // Anchored AWAY from home (review 2026-11-30): a user moved to blr1 by one lucky sample
    // before the guard kept blr1 as the anchor for good (anchorAt refreshes on every run,
    // and home had to win twice by the margin to get back: dac1 45 ms vs blr1 70 ms never
    // did). Back home at once when home shows REPEATED evidence of being no worse: every
    // home warm sample within the keep margin of the anchor's best. Symmetric with leaving,
    // so one lucky home sample does not pull a user off a far region that is really
    // faster (Saudi: fra1 159 ms vs doh1 215 ms stays fra1).
    final h = samples.where((s) => s.region == home && s.ok).firstOrNull;
    final a = samples.where((s) => s.region == anchor && s.ok).firstOrNull;
    final hw = warmMs[home] ?? const <int>[];
    if (h != null &&
        a != null &&
        hw.length >= kGravixHomeEvidenceSamples &&
        hw.reduce(math.max) - a.rttMs! <= gravixAnchorMargin(a.rttMs!)) {
      return withCapped(GravixRegionSelection(region: home, reason: GravixRegionSelectReason.homeHeld));
    }
    // 0.12.4: the away anchor itself is above the cap (a weak link) and home answered
    // faster: home at once.
    if (h != null && a != null && capped.contains(anchor) && h.rttMs! < a.rttMs!) {
      return withCapped(GravixRegionSelection(region: home, reason: GravixRegionSelectReason.homeHeld));
    }
    if (capped.isNotEmpty) {
      // the anchor stays in the list (it is what a rival must beat); other capped rivals do not count
      final list = [
        for (final s in samples)
          if (s.region == anchor || !capped.contains(s.region)) s,
      ];
      return wc(_gravixSelectRegion(list, anchor: anchor, challenger: challenger, anchorKnown: anchorKnown));
    }
  }
  return wc(_gravixSelectRegion(samples, anchor: anchor, challenger: challenger, anchorKnown: anchorKnown));
}

GravixRegionSelection? _gravixSelectHomeGuarded(
  List<GravixRegionSample> samples,
  GravixRegionSample h, {
  required String? anchor,
  required GravixRegionChallenger? challenger,
  required bool anchorKnown,
  required Map<String, List<int>> warmMs,
  required int? homeColdMs,
  required bool confirmWithoutAnchor,
  required List<GravixRegionSample> all,
}) {
  // A rival's evidence: its slowest warm sample, when it has enough of them.
  int? evidence(GravixRegionSample s) {
    final w = warmMs[s.region] ?? const <int>[];
    if (!s.ok || w.length < kGravixHomeEvidenceSamples) return null;
    return w.reduce(math.max);
  }

  // 0.12.4: no anchor, a rival with evidence beat home: a vote, home held until the
  // rival's confirming run.
  GravixRegionSelection confirmOrSwitch(GravixRegionSample rival) {
    final wins = challenger != null && challenger.region == rival.region ? challenger.wins + 1 : 1;
    if (wins >= kGravixRegionConfirmRuns) {
      return GravixRegionSelection(region: rival.region, reason: GravixRegionSelectReason.switched);
    }
    return GravixRegionSelection(
      region: h.region,
      reason: GravixRegionSelectReason.confirming,
      challenger: GravixRegionChallenger(rival.region, wins),
    );
  }

  final rivals = [
    for (final s in samples)
      if (s.region != h.region && evidence(s) != null) s,
  ];
  if (h.ok) {
    final beaten = rivals.where((s) => h.rttMs! - evidence(s)! > gravixAnchorMargin(h.rttMs!)).toList();
    if (beaten.isEmpty) {
      // over every sample: a capped rival that measured faster still makes this a hold
      final plainFastest = all.every((s) => !s.ok || s.rttMs! >= h.rttMs!);
      return GravixRegionSelection(
        region: h.region,
        reason: anchor != null
            ? GravixRegionSelectReason.kept
            : (plainFastest ? GravixRegionSelectReason.fastest : GravixRegionSelectReason.homeHeld),
      );
    }
    if (anchor == null) {
      beaten.sort((a, b) => a.rttMs!.compareTo(b.rttMs!));
      if (confirmWithoutAnchor) return confirmOrSwitch(beaten.first);
      return GravixRegionSelection(region: beaten.first.region, reason: GravixRegionSelectReason.fastest);
    }
    return _gravixSelectRegion([h, ...beaten], anchor: anchor, challenger: challenger, anchorKnown: anchorKnown);
  }
  // home unmeasured: no warm number of its own this run. When it answered its cold
  // request (connect + TLS + one round trip, so well above its real RTT) a rival must at
  // least beat that on every warm sample: a weak link where home answered once and then
  // timed out is no reason to take a rival measured at 1.4 s.
  if (homeColdMs != null) rivals.removeWhere((s) => evidence(s)! >= homeColdMs);
  if (rivals.isEmpty) {
    if (anchor != null && anchorKnown) {
      return GravixRegionSelection(region: h.region, reason: GravixRegionSelectReason.kept);
    }
    return null;
  }
  if (anchor == null) {
    rivals.sort((a, b) => a.rttMs!.compareTo(b.rttMs!));
    if (confirmWithoutAnchor) return confirmOrSwitch(rivals.first);
    return GravixRegionSelection(region: rivals.first.region, reason: GravixRegionSelectReason.fastest);
  }
  return _gravixSelectRegion([h, ...rivals], anchor: anchor, challenger: challenger, anchorKnown: anchorKnown);
}

GravixRegionSelection? _gravixSelectRegion(
  List<GravixRegionSample> samples, {
  String? anchor,
  GravixRegionChallenger? challenger,
  bool anchorKnown = true,
}) {
  GravixRegionSample? fastest;
  for (final s in samples) {
    if (s.ok && (fastest == null || s.rttMs! < fastest.rttMs!)) fastest = s;
  }
  if (fastest == null) return null;
  if (anchor == null || anchor == fastest.region) {
    return GravixRegionSelection(region: fastest.region, reason: GravixRegionSelectReason.fastest);
  }
  final a = samples.where((s) => s.region == anchor).firstOrNull;
  if (a == null) return GravixRegionSelection(region: fastest.region, reason: GravixRegionSelectReason.anchorGone);
  if (a.status == 'failed') {
    return GravixRegionSelection(region: fastest.region, reason: GravixRegionSelectReason.anchorFailed);
  }
  if (a.ok && a.rttMs! - fastest.rttMs! <= gravixAnchorMargin(a.rttMs!)) {
    return GravixRegionSelection(region: anchor, reason: GravixRegionSelectReason.kept);
  }
  final wins = challenger != null && challenger.region == fastest.region ? challenger.wins + 1 : 1;
  if (wins >= kGravixRegionConfirmRuns) {
    return GravixRegionSelection(region: fastest.region, reason: GravixRegionSelectReason.switched);
  }
  if (!a.ok && !anchorKnown) {
    return GravixRegionSelection(region: fastest.region, reason: GravixRegionSelectReason.anchorFailed);
  }
  return GravixRegionSelection(
    region: anchor,
    reason: GravixRegionSelectReason.confirming,
    challenger: GravixRegionChallenger(fastest.region, wins),
  );
}

/// The home-region margin against the fastest region at [fastestMs]:
/// max(25 ms, 30 %).
double gravixHomeRegionMargin(int fastestMs) =>
    math.max(kGravixHomeRegionMarginMin.inMilliseconds.toDouble(), fastestMs * kGravixHomeRegionMarginRatio);

/// True when the room's home region, measured at [homeMs], is close enough to the
/// fastest region ([fastestMs]) that a viewer should join it instead and skip the
/// relay hop.
bool gravixHomeRegionWithinMargin({required int homeMs, required int fastestMs}) =>
    homeMs - fastestMs <= gravixHomeRegionMargin(fastestMs);

// ---------------------------------------------------------------------------
// 0.9.0 (2026-11-08): the join's est_rtt_ms fallback and the in-session latency
// move. Field, Tuki app: a viewer in Doha joined a room whose home is dac1
// (Dhaka) and landed on dac1 at ~320 ms instead of doh1 (~20 ms): the join did
// not wait for the start-up measurement, and with nothing measured the token's
// url (the home) stayed. Both rules are pure and run the shared fixture
// (`estFallback`, `latencyMove` in test/fixtures/region_selection_cases.json).
// ---------------------------------------------------------------------------

/// One region of the last `/v1/regions` answer as the est fallback sees it.
class GravixEstRegion {
  const GravixEstRegion({required this.region, this.estRttMs, this.allowsMedia = true});
  final String region;

  /// The gateway's estimate (`est_rtt_ms`); null = none.
  final double? estRttMs;

  /// Whether the region takes the join's media (gravix_region_media.dart).
  final bool allowsMedia;
}

/// Why [gravixEstFallbackPick] chose its region. Wire names = [wire].
enum GravixEstPickReason {
  /// The room's home region, within the home margin of the best estimate.
  home('home'),

  /// The best estimated region: home was too far.
  est('est');

  const GravixEstPickReason(this.wire);
  final String wire;
}

class GravixEstPick {
  const GravixEstPick({
    required this.region,
    required this.reason,
    required this.homeEstMs,
    required this.bestRegion,
    required this.bestEstMs,
  });
  final String region;
  final GravixEstPickReason reason;
  final int homeEstMs;
  final String bestRegion;
  final int bestEstMs;
}

/// A join with [homeRegion] set and NOTHING measured: the gateway's estimates
/// decide between home and the best estimated region. Pure.
///
/// 1. home must be listed, allow the media and have an estimate, else null (the
///    token url, as before 0.9.0);
/// 2. the best: the first [shortlist] region that allows the media and has an
///    estimate (the console sorts its shortlist by the caller's IP), else the
///    lowest estimate that allows the media (list order breaks ties);
/// 3. home within [gravixHomeRegionMargin] (max(25 ms, 30 %)) of the best: home
///    (`home`), else the best (`est`).
GravixEstPick? gravixEstFallbackPick(
  List<GravixEstRegion> regions, {
  required String homeRegion,
  List<String> shortlist = const [],
}) {
  bool usable(GravixEstRegion r) => r.allowsMedia && r.estRttMs != null;
  final home = regions.where((r) => r.region == homeRegion && usable(r)).firstOrNull;
  if (home == null) return null;
  GravixEstRegion? best;
  for (final s in shortlist) {
    best = regions.where((r) => r.region == s && usable(r)).firstOrNull;
    if (best != null) break;
  }
  if (best == null) {
    for (final r in regions) {
      if (usable(r) && (best == null || r.estRttMs! < best.estRttMs!)) best = r;
    }
  }
  final homeMs = home.estRttMs!.round();
  final bestMs = best!.estRttMs!.round();
  final keepHome = best.region == home.region || gravixHomeRegionWithinMargin(homeMs: homeMs, fastestMs: bestMs);
  return GravixEstPick(
    region: keepHome ? home.region : best.region,
    reason: keepHome ? GravixEstPickReason.home : GravixEstPickReason.est,
    homeEstMs: homeMs,
    bestRegion: best.region,
    bestEstMs: bestMs,
  );
}

/// The latency move's gain floor: a listener moves only when the held region is
/// at least the larger of this and [kGravixLatencyMoveMinGainRatio] of the
/// connected region's RTT faster. Higher than the join's keep-current margin
/// (max(30 ms, 20 %)): a move is a full reconnect (a second or two without
/// audio), worth it only for a gain the listener hears for the rest of the call.
const kGravixLatencyMoveMinGain = Duration(milliseconds: 50);
const kGravixLatencyMoveMinGainRatio = 0.3;

/// The gain [gravixLatencyMoveDecision] needs over a connected region at
/// [connectedMs]: max(50 ms, 30 %).
double gravixLatencyMoveMinGain(int connectedMs) =>
    math.max(kGravixLatencyMoveMinGain.inMilliseconds.toDouble(), connectedMs * kGravixLatencyMoveMinGainRatio);

/// What [gravixLatencyMoveDecision] decided. [wire] is what the
/// `[GravixRegion] latencyMove` line prints (`stay reason=<wire>` / `move`).
enum GravixLatencyMoveReason {
  move('move'),
  optionOff('option-off'),
  alreadyMoved('already-moved'),
  busy('busy'),
  noMeasurement('no-measurement'),
  sameRegion('same-region'),
  targetMedia('target-media'),
  connectedUnmeasured('connected-unmeasured'),
  home('home'),
  smallGain('small-gain'),
  publishing('publishing');

  const GravixLatencyMoveReason(this.wire);
  final String wire;
  bool get moves => this == GravixLatencyMoveReason.move;
}

/// Whether a connected session moves to the region the measurement now holds
/// for its network ([targetRegion], the anchor: a rival only gets there through
/// the confirm hysteresis, see [gravixSelectRegion]). Pure, the rules in order:
///
/// 1. [enabled] off: `option-off`; one move per session ([moved]):
///    `already-moved`; a media move or a reconnect under way ([busy]): `busy`;
/// 2. no held region: `no-measurement`; it is the connected one: `same-region`;
///    it does not take the session's media: `target-media`;
/// 3. the connected region has no RTT this run: its `est_rtt_ms`
///    ([connectedEstMs], e.g. the home region outside the caller's shortlist, so
///    never probed) stands in; neither: `connected-unmeasured` (no evidence of a
///    gain);
/// 4. the room's home region ([homeRegion], measured at [homeRttMs]) is within
///    the home margin of the held region: `home` (the viewer stays: no relay hop);
/// 5. the gain is under [gravixLatencyMoveMinGain]: `small-gain`;
/// 6. the local participant publishes a track ([publishing]): `publishing` -- a
///    publisher moving mid-speech is an audible cut for everyone in the room;
/// 7. otherwise `move`.
GravixLatencyMoveReason gravixLatencyMoveDecision({
  bool enabled = true,
  bool moved = false,
  bool busy = false,
  bool publishing = false,
  required String? connectedRegion,
  int? connectedRttMs,
  int? connectedEstMs,
  String? targetRegion,
  int? targetRttMs,
  bool targetAllowsMedia = true,
  String? homeRegion,
  int? homeRttMs,
}) {
  if (!enabled) return GravixLatencyMoveReason.optionOff;
  if (moved) return GravixLatencyMoveReason.alreadyMoved;
  if (busy) return GravixLatencyMoveReason.busy;
  if (targetRegion == null || targetRttMs == null) return GravixLatencyMoveReason.noMeasurement;
  if (connectedRegion == targetRegion) return GravixLatencyMoveReason.sameRegion;
  if (!targetAllowsMedia) return GravixLatencyMoveReason.targetMedia;
  final connectedMs = connectedRttMs ?? connectedEstMs;
  if (connectedRegion == null || connectedMs == null) return GravixLatencyMoveReason.connectedUnmeasured;
  if (homeRegion != null &&
      homeRttMs != null &&
      gravixHomeRegionWithinMargin(homeMs: homeRttMs, fastestMs: targetRttMs)) {
    return GravixLatencyMoveReason.home;
  }
  if (connectedMs - targetRttMs < gravixLatencyMoveMinGain(connectedMs)) return GravixLatencyMoveReason.smallGain;
  if (publishing) return GravixLatencyMoveReason.publishing;
  return GravixLatencyMoveReason.move;
}

/// 0.12.4 (R4c): watches the media round trip of a call on a region other than home. Feed
/// it one sample every few seconds; [feed] is true ONCE, when the RTT stayed above
/// [limitMs] for at least [forMs] (every sample in between above it). A missing sample
/// neither confirms nor resets. Pure: the clock is the caller's.
class GravixAwayRttWatch {
  GravixAwayRttWatch({required this.limitMs, required this.forMs});
  final int limitMs;
  final int forMs;
  int? _highSince;
  bool _fired = false;

  bool get fired => _fired;

  /// Starts over (the call moved, e.g. to home).
  void reset() => _highSince = null;

  bool feed(double? rttMs, int nowMs) {
    if (_fired || rttMs == null) return false;
    if (rttMs <= limitMs) {
      _highSince = null;
      return false;
    }
    final since = _highSince ??= nowMs;
    if (nowMs - since < forMs) return false;
    _fired = true;
    return true;
  }
}

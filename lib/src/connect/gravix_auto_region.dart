// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.
//
// 0.15.0 (2026-12-09, owner: "nothing url given ... nearest region should everything be
// handled from our side"): the join needs only a token. The SDK picks the region and,
// when that region refuses, walks a short ladder of other regions by itself.
//
// What was missing before this file (0.14.0):
//  - a join with nothing measured and no `/v1/regions` answer held (cold start, first
//    run of an install) dialled the url the app passed. A Dhaka app that passed blr1
//    got blr1. Now the compiled-in region list is ranked by the device time zone
//    ([gravixTimeZoneRegionOrder]) and its head is dialled; a fleet url the app passed
//    is only the last rung;
//  - the failover ladder after a pick other than the start-up measurement / race was
//    just `[the app's url]`, and nothing at all when the app passed no url or the pick
//    WAS that url. A drained node (it answers a NEW room with HTTP 500, selector
//    ErrNoAvailableNodes) then ended the join. Now [gravixAutoRegionLadder] fills the
//    ladder from the token's regions, the server-ranked directory and the time-zone
//    ranked snapshot, at most [GravixAutoRegion.maxRungs] dials per connect;
//  - a 5xx from `/rtc/validate` counted as a refusal of the token (ConnectionErrorReason
//    .NotAllowed for any status >= 400), so even a ladder that existed stopped at a
//    drained node. Only 4xx is a refusal now ([gravixIsAuthRefusal]);
//  - a region that refused was retried first by the very next connect. Now it is
//    passed over for [GravixAutoRegion.badRegionMemory] ([gravixNoteRegionRefused]).
//
// Rollback: `GravixAutoRegion.rollbackTo0140()` is the 0.14.0 SDK (one call, round 4; it also turns
// the remote video receive watcher off). `GravixAutoRegion.enabled = false` alone is the 0.14.0 join.
import 'dart:async';
import 'dart:async' as async show TimeoutException;
import 'dart:convert' show jsonDecode;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../rtc_core/src/core/gravix_receive_watch.dart' show GravixStuckVideoRefresh;
import '../rtc_core/src/core/gravix_video_encoding.dart' show GravixVideoEncoding;
import '../rtc_core/src/exceptions.dart';
import 'gravix_init_measure.dart';
import 'gravix_region_failover.dart';
import 'gravix_region_media.dart';
import 'gravix_region_report.dart';
import 'gravix_region_snapshot.dart';

/// Switches of the URL-free join and the region failover ladder (0.15.0).
abstract final class GravixAutoRegion {
  /// Master switch. False: every behaviour of this file is off, the join is 0.14.0's
  /// (the app's url when nothing is known, a 5xx validate answer ends the join, no
  /// ladder beyond the pick source's own, no refused-region memory).
  static bool enabled = true;

  /// The ladder: after a failed dial, the next region of the token / directory /
  /// snapshot list, not only the app's url. Off with [enabled].
  static bool autoFailover = true;

  /// Nothing measured and no directory held: the compiled-in region list ranked by the
  /// device time zone decides, the app's fleet url is the last rung.
  static bool timeZonePick = true;

  /// At most this many region dials per connect (the pick included). Each dial keeps the
  /// per-attempt signal timeout, so a dead path cannot hold a join for long.
  static int maxRungs = 3;

  /// A region whose dial failed (not an auth refusal, not a cancel) is not the first pick
  /// of a connect for this long. It stays on the ladder, last.
  static Duration badRegionMemory = const Duration(seconds: 60);

  /// No new rung is started once a connect has run this long (the dial in flight is not
  /// cut; its own timeout bounds it). Round 3 (SPEC section 8 R5): one exception, a rung that
  /// ended by a timeout may be followed by exactly one [afterTimeoutRung] rung whatever the time.
  static Duration connectBudget = const Duration(seconds: 15);

  /// A saved directory older than the away-anchor life (1 h) still names the nearest
  /// region up to this age when the device time zone is the one it was saved in (the
  /// 0.12.3 same-place rule, owner spec 2026-12-09).
  static Duration sameZoneDirectoryLife = const Duration(hours: 48);

  /// Round 2 (core `GravixRegionFailover.retryHint`): a draining node's 503 names a region
  /// (`retry_region` / `retry_url`); it goes first in the rest of the ladder when it is a fleet
  /// region this connect did not dial, that did not refuse in the last minute and takes the
  /// join's media. False: the SDK's own order only.
  static bool retryHint = true;

  /// The in-call drain move (core `leaveRegionsMove`): a server leave RECONNECT that names
  /// regions moves a fleet session to the first usable one instead of rejoining the node that
  /// sent it. False: the session's own url (upstream).
  static bool drainMove = true;

  /// Round 2 (core `restartLadder`, region/fleetRestart.ts): a full reconnect of a fleet
  /// session whose join fails walks the same ladder (same cap, budget, 60 s memory) instead
  /// of asking the failed node for its region list. False: the 0.14.0 restart.
  static bool restartLadder = true;

  /// Round 3 (SPEC section 8 R5, REVIEW M1): the dial bound of every rung after a rung of the
  /// same connect ended by a TIMEOUT. Until then a rung keeps the platform's own slow-network
  /// bounds (the 2026-10-11 hedged dial: v0.14.0 `Timeouts.connection` 10 s per hedge,
  /// `signalDialCap` 30 s, `signalDialCeiling` 45 s). A timeout on a bad radio is the phone's
  /// path, so a second region gets only this long; a drained node, a closed socket, DNS fail
  /// fast anyway. Round 2 cut rung 1 to 7.5 s with the hedge off whenever more rungs followed.
  static Duration afterTimeoutRung = const Duration(seconds: 5);

  /// Round 4 (SPEC section 8 R12, REVIEW2 item 7): THE rollback, one call. Turns every 0.15.0
  /// switch off -- [enabled], [autoFailover], [timeZonePick], [retryHint], [drainMove],
  /// [restartLadder], the remote video receive watcher (`GravixStuckVideoRefresh.enabled`) and the
  /// even H.264 simulcast layers on Android (`GravixVideoEncoding.h264EvenLayers`) --
  /// so joins, failover, reconnects, drains and remote video behave as gravix_rtc 0.14.0.
  /// Call it once at app start, before the first join.
  ///
  /// One thing 0.14.0 did not have stays: a join with no url (`Room.connectToken`, a token-only
  /// `GravixRoomService.connect`) still dials the SDK's start region, with no ladder (0.14.0
  /// needed a url there). [restoreDefaults] (with `GravixStuckVideoRefresh.restoreDefaults` and
  /// `GravixVideoEncoding.restoreDefaults`) turn everything on again.
  static void rollbackTo0140() {
    enabled = false;
    autoFailover = false;
    timeZonePick = false;
    retryHint = false;
    drainMove = false;
    restartLadder = false;
    GravixStuckVideoRefresh.enabled = false;
    GravixVideoEncoding.h264EvenLayers = false;
  }

  static void restoreDefaults() {
    retryHint = true;
    drainMove = true;
    restartLadder = true;
    afterTimeoutRung = const Duration(seconds: 5);
    enabled = true;
    autoFailover = true;
    timeZonePick = true;
    maxRungs = 3;
    badRegionMemory = const Duration(seconds: 60);
    connectBudget = const Duration(seconds: 15);
    sameZoneDirectoryLife = const Duration(hours: 48);
  }

  /// Whether the ladder is on now.
  static bool get failoverOn => enabled && autoFailover;

  /// Whether the time-zone pick is on now.
  static bool get timeZoneOn => enabled && timeZonePick;
}

// ── time zone ────────────────────────────────────────────────────────────────────

/// The region order of each place group: the head is the nearest region, the rest is the
/// order of the ladder (and the fall-through for a join whose media the head does not
/// take: doh1 is audio-only). ONE table for every Gravix SDK (SPEC 2026-12-09 section 2):
/// this is the JS core's table (core-RESULTS.md, 2026-12-09) row for row.
const Map<String, List<String>> kGravixTimeZoneRegionOrder = {
  'dhaka': ['dac1', 'blr1', 'sgp1', 'doh1', 'fra1', 'nyc1'],
  'india': ['blr1', 'dac1', 'sgp1', 'doh1', 'fra1', 'nyc1'],
  'pakistan': ['doh1', 'blr1', 'dac1', 'fra1', 'sgp1', 'nyc1'],
  'gulf': ['doh1', 'fra1', 'blr1', 'dac1', 'sgp1', 'nyc1'],
  'seasia': ['sgp1', 'dac1', 'blr1', 'doh1', 'fra1', 'nyc1'],
  'europe': ['fra1', 'nyc1', 'doh1', 'blr1', 'dac1', 'sgp1'],
  'africa': ['fra1', 'doh1', 'nyc1', 'blr1', 'dac1', 'sgp1'],
  'america': ['nyc1', 'fra1', 'doh1', 'blr1', 'dac1', 'sgp1'],
  // a zone name that says no place (UTC, GMT): the built-in list's own order
  'none': ['dac1', 'blr1', 'sgp1', 'fra1', 'nyc1', 'doh1'],
};

const _zoneGroups = <String, String>{
  'Asia/Dhaka': 'dhaka',
  'Asia/Dacca': 'dhaka',
  'Asia/Thimphu': 'dhaka',
  'Asia/Thimbu': 'dhaka',
  'Asia/Kolkata': 'india',
  'Asia/Calcutta': 'india',
  'Asia/Colombo': 'india',
  'Asia/Kathmandu': 'india',
  'Asia/Katmandu': 'india',
  'Indian/Maldives': 'india',
  'Asia/Karachi': 'pakistan',
  'Asia/Riyadh': 'gulf',
  'Asia/Dubai': 'gulf',
  'Asia/Qatar': 'gulf',
  'Asia/Bahrain': 'gulf',
  'Asia/Kuwait': 'gulf',
  'Asia/Muscat': 'gulf',
  'Asia/Aden': 'gulf',
  'Asia/Baghdad': 'gulf',
  'Asia/Singapore': 'seasia',
  'Asia/Kuala_Lumpur': 'seasia',
  'Asia/Kuching': 'seasia',
  'Asia/Jakarta': 'seasia',
  'Asia/Pontianak': 'seasia',
  'Asia/Makassar': 'seasia',
  'Asia/Jayapura': 'seasia',
  'Asia/Bangkok': 'seasia',
  'Asia/Ho_Chi_Minh': 'seasia',
  'Asia/Saigon': 'seasia',
  'Asia/Phnom_Penh': 'seasia',
  'Asia/Vientiane': 'seasia',
  'Asia/Manila': 'seasia',
  'Asia/Brunei': 'seasia',
  'Asia/Yangon': 'seasia',
  'Asia/Rangoon': 'seasia',
  'UTC': 'none',
  'Etc/UTC': 'none',
  'GMT': 'none',
  'Etc/GMT': 'none',
  'Etc/Universal': 'none',
  'Etc/UCT': 'none',
  'UCT': 'none',
  'Universal': 'none',
  'Etc/Zulu': 'none',
  'Zulu': 'none',
};

/// The place group of an IANA time-zone name; null when the table does not name it (the
/// UTC offset decides then; `Etc/GMT+N` names land there too).
String? gravixTimeZoneGroupOfName(String? name) {
  if (name == null || name.isEmpty) return null;
  final g = _zoneGroups[name];
  if (g != null) return g;
  if (name.startsWith('Europe/')) return 'europe';
  if (name.startsWith('Africa/')) return 'africa';
  if (name.startsWith('America/')) return 'america';
  return null;
}

/// The place group of a UTC offset, for a zone the names do not cover -- and for a device
/// whose IANA name is not known yet (Dart's `DateTime.timeZoneName` is an abbreviation such
/// as `+06`, not a name). Coarser than the name: +03:00 is Riyadh and also Moscow / Nairobi.
String gravixTimeZoneGroupOfOffset(Duration offset) {
  final m = offset.inMinutes;
  if (m >= 420) return 'seasia'; // +07:00 and east
  if (m >= 360) return 'dhaka'; // +06:00 .. +06:59
  if (m >= 300) return 'india'; // +05:00 .. +05:59
  if (m >= 180) return 'gulf'; // +03:00 .. +04:59
  if (m >= -60) return 'europe'; // -01:00 .. +02:59
  return 'america';
}

/// The device time zone the SDK goes by: the IANA name when the platform gave it
/// ([gravixLoadDeviceTimeZone]) or the app set [gravixDeviceTimeZoneName], else the UTC
/// offset alone.
typedef GravixDeviceTimeZone = ({String? name, Duration offset});

/// The IANA name of the device time zone, when known. The SDK asks the platform once
/// ([gravixLoadDeviceTimeZone], never awaited on a join); an app that already holds the
/// name may set it.
String? gravixDeviceTimeZoneName;

/// Tests: replaces the device time zone (null result = not known: no time-zone pick).
@visibleForTesting
GravixDeviceTimeZone? Function()? gravixTimeZoneOverride;

/// The device time zone now; null only when a test says it is unknown.
GravixDeviceTimeZone? gravixDeviceTimeZone() {
  final o = gravixTimeZoneOverride;
  if (o != null) return o();
  return (name: gravixDeviceTimeZoneName, offset: DateTime.now().timeZoneOffset);
}

/// A key for "the same place" (the directory's save-time zone): the IANA name when
/// known, else the offset in minutes.
String? gravixTimeZoneKey([GravixDeviceTimeZone? tz]) {
  final z = tz ?? gravixDeviceTimeZone();
  if (z == null) return null;
  return z.name ?? 'utc${z.offset.inMinutes}';
}

bool _tzLoadStarted = false;

/// Asks the platform for the IANA time-zone name once (Android `TimeZone.getDefault()`,
/// iOS `TimeZone.current`) and keeps it in [gravixDeviceTimeZoneName]. Never throws,
/// never blocks a join: until it answers, the UTC offset is used.
void gravixLoadDeviceTimeZone() {
  if (_tzLoadStarted || gravixDeviceTimeZoneName != null || kIsWeb) return;
  _tzLoadStarted = true;
  unawaited(() async {
    try {
      final name = await const MethodChannel('gravix_client').invokeMethod<String>('timeZoneId');
      if (name != null && name.isNotEmpty) gravixDeviceTimeZoneName ??= name;
    } catch (_) {
      // an older native side / a test without the channel: the offset decides
    }
  }());
}

/// The region slugs nearest first for [tz] (default the device's). Empty when the time
/// zone is unknown (a test) or the time-zone pick is off.
List<String> gravixTimeZoneRegionOrder([GravixDeviceTimeZone? tz]) {
  if (!GravixAutoRegion.timeZoneOn) return const [];
  final z = tz ?? gravixDeviceTimeZone();
  if (z == null) return const [];
  final group = gravixTimeZoneGroupOfName(z.name) ?? gravixTimeZoneGroupOfOffset(z.offset);
  return kGravixTimeZoneRegionOrder[group] ?? const [];
}

/// The compiled-in production regions ([kGravixRegionSnapshot]) nearest first by the
/// device time zone. Regions the table does not rank keep their snapshot order, after.
/// Empty when the time zone is unknown.
List<GravixRegionUrl> gravixSnapshotByTimeZone({GravixDeviceTimeZone? tz}) {
  final order = gravixTimeZoneRegionOrder(tz);
  if (order.isEmpty) return const [];
  final snap = gravixRegionSnapshotFor(kGravixDefaultRegionsUrl) ?? kGravixRegionSnapshot;
  int rank(GravixRegionUrl e) {
    final i = order.indexOf(e.region);
    return i < 0 ? order.length : i;
  }

  final out = [...snap];
  // a stable sort: List.sort is not guaranteed stable, so index ties explicitly
  final idx = {for (var i = 0; i < snap.length; i++) snap[i]: i};
  out.sort((a, b) {
    final r = rank(a).compareTo(rank(b));
    return r != 0 ? r : idx[a]!.compareTo(idx[b]!);
  });
  return out;
}

/// The time-zone pick for a join: the first region of [candidates] (the token's region
/// list) by the time-zone order when the join has a list, else the first snapshot
/// region by the time-zone order, that takes [media] (unknown = video) and did not
/// refuse in the last [GravixAutoRegion.badRegionMemory]. Null: off, the time zone is
/// unknown, or nothing fits.
GravixRegionUrl? gravixTimeZoneJoinRegion(List<GravixRegionUrl> candidates, {GravixRoomMedia? media, DateTime? now}) {
  try {
    final order = gravixTimeZoneRegionOrder();
    if (order.isEmpty) return null;
    final List<GravixRegionUrl> pool;
    final known = [
      for (final c in candidates)
        if (c.region != kGravixUnknownRegion) c,
    ];
    if (known.isNotEmpty) {
      pool = [...known]
        ..sort((a, b) {
          int r(GravixRegionUrl e) {
            final i = order.indexOf(e.region);
            return i < 0 ? order.length : i;
          }

          return r(a).compareTo(r(b));
        });
    } else {
      pool = gravixSnapshotByTimeZone();
    }
    final m = media ?? GravixRoomMedia.video;
    final fits = [
      for (final e in pool)
        if (gravixRegionAllowsMedia(e, m, now: now)) e,
    ];
    final fresh = [
      for (final e in fits)
        if (!gravixRegionRecentlyRefused(e.url, region: e.region, now: now)) e,
    ];
    return fresh.firstOrNull ?? fits.firstOrNull;
  } catch (_) {
    return null;
  }
}

// ── refused-region memory ────────────────────────────────────────────────────────

final Map<String, ({DateTime at, String cause})> _refused = {};

/// Tests: the clock of the refused-region memory.
@visibleForTesting
DateTime Function()? gravixAutoRegionClock;

DateTime _now([DateTime? now]) => now ?? gravixAutoRegionClock?.call() ?? DateTime.now();

String _refusedKey(String url, String? region) => region != null && region.isNotEmpty && region != kGravixUnknownRegion
    ? 'r:$region'
    : 'u:${gravixNormalizeRegionUrl(url)}';

/// Notes that a dial to [url] (region [region], when known) failed for [cause] (not an
/// auth refusal, not a cancel). A drained node refuses every new room, so the next
/// connect within [GravixAutoRegion.badRegionMemory] does not start there. Off with
/// [GravixAutoRegion.enabled].
///
/// Round 2: callers note a region only on [gravixIsRegionEvidence] (the server answered), or
/// once a later rung of the same connect joined (the failure was the region's, not the
/// phone's network). [evidence] is the caller's statement of that; kept for the log.
void gravixNoteRegionRefused(String url, {String? region, required String cause, DateTime? now, bool evidence = true}) {
  if (!GravixAutoRegion.enabled) return;
  _refused[_refusedKey(url, region)] = (at: _now(now), cause: cause);
  if (_refused.length > 32) _refused.remove(_refused.keys.first);
}

/// A join landed on [url] / [region]: whatever it refused before is forgotten (core
/// `noteRegionJoined`).
void gravixNoteRegionJoined(String url, {String? region}) {
  _refused.remove(_refusedKey(url, region));
  _refused.remove('u:${gravixNormalizeRegionUrl(url)}');
}

/// Whether [url] / [region] refused within [GravixAutoRegion.badRegionMemory].
bool gravixRegionRecentlyRefused(String url, {String? region, DateTime? now}) {
  if (!GravixAutoRegion.enabled) return false;
  final r = _refused[_refusedKey(url, region)] ?? _refused['u:${gravixNormalizeRegionUrl(url)}'];
  if (r == null) return false;
  return _now(now).difference(r.at) < GravixAutoRegion.badRegionMemory;
}

@visibleForTesting
void gravixForgetRefusedRegions() => _refused.clear();

// ── failover causes ──────────────────────────────────────────────────────────────

/// A refusal of the token / the join itself ([ConnectionErrorReason.NotAllowed]: 401 bad or
/// expired token, 403 not allowed, 404 "requested room does not exist"): every region signs
/// with the same keys, so trying another one cannot help. Round 2 (core `isFailoverCause`):
/// exactly NotAllowed; which statuses make it is [gravixReasonForHttpStatus]'s.
bool gravixIsAuthRefusal(Object error) => error is ConnectException && error.reason == ConnectionErrorReason.NotAllowed;

/// The reason enum for a validate answer with HTTP [status] (not 200) and [body]. As the JS
/// core (SignalClient.handleConnectionError): 401 / 403 refuse the token, and a 404 whose
/// text says the room does not exist refuses the join; every other status (500 / 503 of a
/// drained node, 400, 404, 429, ...) is the server's trouble and the ladder moves on.
/// Round 1 counted every 4xx as a refusal: a 429 from a busy node ended the join there.
/// Rollback ([GravixAutoRegion.enabled] false, 0.14.0): every status >= 400 was a refusal,
/// so a drained node's 500 ended the join.
ConnectionErrorReason gravixReasonForHttpStatus(int status, [String body = '']) {
  if (!GravixAutoRegion.enabled) {
    return status >= 400 ? ConnectionErrorReason.NotAllowed : ConnectionErrorReason.InternalError;
  }
  if (status == 401 || status == 403) return ConnectionErrorReason.NotAllowed;
  if (status == 404 && body.contains('requested room does not exist')) return ConnectionErrorReason.NotAllowed;
  return ConnectionErrorReason.InternalError;
}

/// Whether [error] says something about the REGION (it is then remembered for
/// [GravixAutoRegion.badRegionMemory] at once) rather than about the device's network: the
/// server answered with a 5xx ([GravixFailClass.server]). A failure with no answer (a socket
/// closed with no answer, a signal timeout, DNS) may be the phone offline: remembering it would
/// send the next join of a Dhaka user to another region after one blip (core
/// `isRegionEvidence`); such a region is remembered only when a later rung of the same connect
/// joins. Round 3 (SPEC section 8 R3 / R4, REVIEW M4): a 4xx is no evidence either -- round 2
/// remembered any status, so a malformed join request (400) or a rate limit (429) marked three
/// regions bad for a minute and the device's next join started far away.
bool gravixIsRegionEvidence(Object error) => gravixFailClass(error) == GravixFailClass.server;

/// A short cause for the log line of a failed rung.
String gravixFailoverCause(Object error) {
  if (error is ConnectException) {
    if (error.statusCode > 0) return 'http-${error.statusCode}';
    return error.reason == ConnectionErrorReason.Timeout ? 'signal-timeout' : 'connect';
  }
  if (error is TimeoutException) return 'timeout';
  final t = error.runtimeType.toString();
  if (t.contains('WebSocket')) return 'ws-closed';
  if (t.contains('Socket') || t.contains('Http') || t.contains('Lookup')) return 'network';
  return t.length > 40 ? t.substring(0, 40) : t;
}

// ── the ladder ───────────────────────────────────────────────────────────────────

/// The urls one connect dials, in order: [first] (the pick), then [sourceLadder] (the
/// pick source's own rungs: the measured order, the race's other responders), then the
/// token's region list ([tokenEntries]), the server-ranked directory (shortlist order,
/// then the rest), then the time-zone ranked snapshot -- each region once; regions
/// that do not take [media] after all the others; regions that refused within
/// [GravixAutoRegion.badRegionMemory] after those (never dropped: they may be all
/// there is); then [hintUrl] (the app's fleet url, never deciding); at most
/// [GravixAutoRegion.maxRungs] urls.
///
/// Off ([GravixAutoRegion.failoverOn] false): `[first, ...sourceLadder]` as 0.14.0.
List<String> gravixAutoRegionLadder({
  required String first,
  List<String> sourceLadder = const [],
  String? hintUrl,
  List<GravixRegionUrl> tokenEntries = const [],
  GravixRoomMedia? media,
  DateTime? now,
}) {
  if (!GravixAutoRegion.failoverOn) return [first, ...sourceLadder];
  final dir = gravixLastRegionDirectory();
  final shortlist = gravixLastRegionShortlist();
  final dirRanked = <GravixRegionUrl>[
    for (final s in shortlist) ...dir.where((e) => e.region == s),
    for (final e in dir)
      if (!shortlist.contains(e.region)) e,
  ];
  final known = <GravixRegionUrl>[...tokenEntries, ...dir, ...kGravixRegionSnapshot];
  String? regionOf(String url) => gravixRegionOfUrl(url, known: known, now: now);
  final hint = hintUrl == null ? null : gravixNormalizeRegionUrl(hintUrl);

  final seenRegions = <String>{};
  final seenUrls = <String>{};
  // the entry (when one names the region) carries its `media`: doh1 is audio-only
  final ordered = <({String url, String? region, GravixRegionUrl? entry})>[];
  void add(String url, [GravixRegionUrl? entry]) {
    final n = gravixNormalizeRegionUrl(url);
    final named = entry == null || entry.region == kGravixUnknownRegion ? null : entry;
    final r = named?.region ?? regionOf(url);
    if (seenUrls.contains(n) || (r != null && seenRegions.contains(r))) return;
    seenUrls.add(n);
    if (r != null) seenRegions.add(r);
    ordered.add((url: url, region: r, entry: named ?? known.where((e) => e.region == r).firstOrNull));
  }

  add(first);
  for (final u in sourceLadder) {
    // the app's url is the hint: last, after the SDK's own candidates
    if (hint != null && gravixNormalizeRegionUrl(u) == hint) continue;
    add(u);
  }
  for (final e in tokenEntries) {
    add(e.url, e);
  }
  for (final e in dirRanked) {
    add(e.url, e);
  }
  for (final e in gravixSnapshotByTimeZone()) {
    add(e.url, e);
  }

  final m = media ?? GravixRoomMedia.video;
  bool allows(({String url, String? region, GravixRegionUrl? entry}) c) =>
      c.region == null ||
      gravixRegionAllowsMedia(
        GravixRegionUrl(region: c.region!, url: c.url, media: c.entry?.media),
        m,
        now: now,
      );
  bool bad(({String url, String? region, GravixRegionUrl? entry}) c) =>
      gravixRegionRecentlyRefused(c.url, region: c.region, now: now);
  // keep the pick first unless it refused lately (V9): it was chosen for a reason the
  // ordering here does not know (the measurement, the race, the home rule)
  final good = [
    for (final c in ordered)
      if (!bad(c)) c,
  ];
  final refused = [
    for (final c in ordered)
      if (bad(c)) c,
  ];
  final out = <String>[
    for (final c in good)
      if (allows(c)) c.url,
    for (final c in good)
      if (!allows(c)) c.url,
    for (final c in refused) c.url,
  ];
  if (hintUrl != null && !out.any((u) => gravixNormalizeRegionUrl(u) == hint)) {
    final hr = regionOf(hintUrl);
    if (hr == null || !seenRegions.contains(hr)) out.add(hintUrl);
  }
  final max = GravixAutoRegion.maxRungs < 1 ? 1 : GravixAutoRegion.maxRungs;
  return out.length > max ? out.sublist(0, max) : out;
}

/// The url a URL-free join starts its pick from (0.15.0): the token's region list ranked
/// by the time zone when it has one (its first url when its regions are not named), else
/// the server-ranked directory's head, else the time-zone ranked built-in list's head,
/// else the first built-in region. Always a url (the pick chain needs one); the measured,
/// estimated and nearest picks still replace it as they replace any fleet url.
String gravixAutoRegionStartUrl(List<GravixRegionUrl> entries, {GravixRoomMedia? media}) {
  final named = [
    for (final e in entries)
      if (e.region != kGravixUnknownRegion) e,
  ];
  if (entries.isNotEmpty && named.isEmpty) return entries.first.url;
  final tz = gravixTimeZoneJoinRegion(named, media: media);
  if (tz != null) return tz.url;
  if (named.isNotEmpty) return named.first.url;
  final dir = gravixLastRegionDirectory();
  final head = gravixLastRegionShortlist().firstOrNull;
  final fromDir = dir.where((e) => e.region == head).firstOrNull ?? dir.firstOrNull;
  if (fromDir != null) return fromDir.url;
  return kGravixRegionSnapshot.first.url;
}

/// A url the SDK treats as a hint, not a decision (0.15.0): a production fleet url
/// ([gravixIsFleetUrl]: the built-in list, the console's directory) or a legacy
/// production region host (`blr1.` / `rtc-blr1.` style names under the Gravix domain).
/// Any other url -- an app's own server, a test fleet (`*.gravixcloud.run`), localhost --
/// is dialled as given.
bool gravixIsAutoRegionHint(String url) {
  if (gravixIsFleetUrl(url)) return true;
  final host = (Uri.tryParse(url.trim())?.host ?? '').toLowerCase();
  return RegExp(r'^(rtc-|scratch-)?[a-z]{3}[0-9]\.' + RegExp.escape(kGravixDomain) + r'$').hasMatch(host) &&
      RetiredServerException.retiredHostOf(url) == null;
}

// ── round 2: the 503 retry hint, the rung bound ─────────────────────────────────────

/// The retry hint of a draining node's 503 body (server 2026-12-09:
/// `{"reason":"no_serving_node","region":"dac1","draining":true,"retry_region":"blr1",
/// "retry_url":"wss://blr1..."}`), as the JS core's `parseRetryHint`. Both fields optional (the
/// server omits them without a region list); a text body (an older server) has none. Strings
/// only, trimmed, bounded. [refusal] is the `X-Gravix-Refusal` header, carried for the log.
GravixRetryHint? gravixParseRetryHint(String body, {String? refusal}) {
  final text = body.trim();
  if (!text.startsWith('{') || text.length > 4096) return null;
  try {
    final j = jsonDecode(text);
    if (j is! Map) return null;
    String? str(Object? v) => v is String && v.trim().isNotEmpty && v.length <= 512 ? v.trim() : null;
    final region = str(j['retry_region']);
    final url = str(j['retry_url']);
    if (region == null && url == null) return null;
    return GravixRetryHint(region: region, url: url, refusal: refusal);
  } catch (_) {
    return null;
  }
}

/// Round 2 (core `applyRetryHint`): the hinted region goes FIRST in the rest of the ladder
/// [queue] (the server knows which region serves; our ranking may be minutes old). Only a
/// Gravix fleet url ([gravixIsAutoRegionHint]: a hint never sends a join to a host the SDK does
/// not know), not dialled by this connect ([tried]), not refused in the last minute, and taking
/// the join's [media] by the SDK's own entry for that region ([known]: the snapshot's doh1 is
/// audio-only whatever host the server names). A region the queue holds moves first; one it
/// does not is added (the max-rungs cap and the budget still bound the connect). `used` is the
/// hinted region, null when the hint was not usable (the queue is then unchanged).
({List<String> queue, String? used}) gravixApplyRetryHint(
  List<String> queue,
  GravixRetryHint? hint, {
  required List<GravixRegionUrl> known,
  required List<String> tried,
  GravixRoomMedia? media,
  DateTime? now,
}) {
  final unchanged = (queue: [...queue], used: null);
  if (hint == null || !GravixAutoRegion.enabled || !GravixAutoRegion.retryHint) return unchanged;
  String? regionOf(String u) => gravixRegionOfUrl(u, known: known, now: now);
  final hr = hint.region;
  final url =
      hint.url ??
      (hr == null
          ? null
          : queue.where((u) => regionOf(u) == hr).firstOrNull ?? known.where((e) => e.region == hr).firstOrNull?.url);
  if (url == null || !gravixIsAutoRegionHint(url)) return unchanged;
  final region = hr ?? regionOf(url);
  final n = gravixNormalizeRegionUrl(url);
  if (tried.any((u) => gravixNormalizeRegionUrl(u) == n)) return unchanged;
  if (region != null && tried.any((u) => regionOf(u) == region)) return unchanged;
  if (gravixRegionRecentlyRefused(url, region: region, now: now)) return unchanged;
  if (media != null && region != null) {
    final entry = known.where((e) => e.region == region).firstOrNull ?? GravixRegionUrl(region: region, url: url);
    if (!gravixRegionAllowsMedia(entry, media, now: now)) return unchanged;
  }
  final rest = [
    for (final u in queue)
      if (gravixNormalizeRegionUrl(u) != n && !(region != null && regionOf(u) == region)) u,
  ];
  return (queue: [url, ...rest], used: region ?? Uri.tryParse(url)?.host ?? url);
}

// ── round 3: one rung policy for the region ladders ──────────────────────────────────

/// Tests: the elapsed time of a ladder ([GravixRungPolicy]) from its real stopwatch reading.
@visibleForTesting
Duration Function(Duration real)? gravixLadderElapsedOverride;

/// What a failed rung says (SPEC section 8 R3 / R4).
enum GravixFailClass {
  /// 401 / 403 / 404 "requested room does not exist" ([gravixIsAuthRefusal]): every region signs
  /// with the same keys and holds the same rooms. The join stops, nothing is remembered.
  refusal,

  /// The server answered 5xx (503 with no body included: an SFU restarting behind the proxy, a
  /// drained node's 500 / 503): fail over, the region is remembered at once.
  server,

  /// Any other 4xx (400, 409, 429, a 404 without the room text): the request, not the region.
  /// At most one more rung, never remembered.
  client,

  /// The rung ran out its bound: the join response never came, the dial timed out. Remembered
  /// only when a later rung joins; every later rung gets [GravixAutoRegion.afterTimeoutRung].
  timeout,

  /// No answer at all (a socket closed before any response, DNS, refused, the SDK's own "no
  /// internet connection"): remembered only when a later rung joins.
  noAnswer,
}

/// The class of a failed rung's [error]. A dial that timed out and whose `/rtc/validate` then
/// answered 5xx is [GravixFailClass.server]: the server answered (signal_client.dart throws the
/// validate answer).
GravixFailClass gravixFailClass(Object error) {
  if (gravixIsAuthRefusal(error)) return GravixFailClass.refusal;
  if (error is ConnectException) {
    final code = error.statusCode;
    // the SDK's own 503 "no internet connection" (signal_client.dart): no request was made
    if (code >= 500 && !error.message.startsWith('no internet connection')) return GravixFailClass.server;
    if (code >= 400 && code < 500) return GravixFailClass.client;
    if (error.reason == ConnectionErrorReason.Timeout) return GravixFailClass.timeout;
    return GravixFailClass.noAnswer;
  }
  // the bounded dial's own timeout (GravixDialTimeoutException) is the package's TimeoutException
  if (error is TimeoutException || error is async.TimeoutException) return GravixFailClass.timeout;
  return GravixFailClass.noAnswer;
}

/// The rules every region ladder of one connect shares (the service's
/// [gravixConnectWithLadder], the raw Room's, the full reconnect's and the drain move's
/// [GravixFleetRestartLadder]). Round 2 kept a copy of them in each ladder; round 3 changes them
/// in one place (SPEC section 8):
///  - R5: a rung's dial keeps the platform's slow-network bounds ([nextBound] null) until a rung
///    ended by a timeout; then [GravixAutoRegion.afterTimeoutRung]. A new rung starts only while
///    fewer than [GravixAutoRegion.maxRungs] ran and [GravixAutoRegion.connectBudget] is not
///    spent, except exactly one more rung right after a timeout, whatever the time;
///  - R4: a 4xx other than a refusal allows at most one more rung (the next one is the last);
///  - R3: [failed] classes the failure; regions with no answer wait in [unconfirmed] until a
///    later rung joins ([joined]).
class GravixRungPolicy {
  /// [budget]: default [GravixAutoRegion.connectBudget]; [timed] false: no time budget (a
  /// caller that gave none), the cap and the 4xx rule still hold.
  GravixRungPolicy({Duration? budget, this.timed = true}) : _budget = budget, _sw = Stopwatch()..start();

  final bool timed;
  final Duration? _budget;
  final Stopwatch _sw;

  Duration get budget => _budget ?? GravixAutoRegion.connectBudget;
  int _rungs = 0;
  bool _timedOut = false;
  bool _lastTimedOut = false;
  bool _exceptionUsed = false;
  int? _rungCap;

  /// The urls that failed with no answer (or a timeout) in this connect, in order.
  final unconfirmed = <String>[];

  Duration get elapsed => gravixLadderElapsedOverride?.call(_sw.elapsed) ?? _sw.elapsed;

  /// Rungs started so far.
  int get rungs => _rungs;

  int get _max => GravixAutoRegion.maxRungs < 1 ? 1 : GravixAutoRegion.maxRungs;

  /// The dial bound of the next rung: null = the platform's own (the hedged dial), or
  /// [GravixAutoRegion.afterTimeoutRung] once a rung of this connect timed out.
  Duration? get nextBound => _timedOut ? GravixAutoRegion.afterTimeoutRung : null;

  /// A rung starts (the first one too).
  void started() => _rungs++;

  /// The rung at [url] failed with [error]: its class. Notes a timeout and a client 4xx, and
  /// [url] in [unconfirmed] when the region is not remembered now. The caller remembers the
  /// region at once when this is [GravixFailClass.server] ([gravixNoteRegionRefused]).
  GravixFailClass failed(String url, Object error) {
    final c = gravixFailClass(error);
    _lastTimedOut = c == GravixFailClass.timeout;
    if (_lastTimedOut) _timedOut = true;
    // one more rung after a client 4xx, then stop (V16: 400, 400 -> two dials)
    if (c == GravixFailClass.client && _rungCap == null) _rungCap = _rungs + 1;
    if (c == GravixFailClass.timeout || c == GravixFailClass.noAnswer) unconfirmed.add(url);
    return c;
  }

  /// Whether one more rung may start now; null = yes, else why not (for the log). Call once per
  /// decision: it spends the one rung allowed past the budget after a timeout.
  String? mayStart() {
    if (_rungs >= _max) return 'max=$_max';
    final cap = _rungCap;
    if (cap != null && _rungs >= cap) return 'client-4xx';
    final spent = elapsed;
    if (!timed || spent < budget) return null;
    if (_lastTimedOut && !_exceptionUsed) {
      _exceptionUsed = true;
      return null;
    }
    return 'budget=${budget.inSeconds}s spent=${spent.inMilliseconds}ms';
  }

  /// A later rung joined at [landed]: the regions that failed with no answer were the regions'
  /// (not the phone's), so they are remembered now. [regionOf] names them.
  void joined(String landed, String? Function(String url) regionOf) {
    for (final u in unconfirmed) {
      if (gravixNormalizeRegionUrl(u) == gravixNormalizeRegionUrl(landed)) continue;
      gravixNoteRegionRefused(u, region: regionOf(u), cause: 'no-answer', evidence: false);
    }
    unconfirmed.clear();
    gravixNoteRegionJoined(landed, region: regionOf(landed));
  }
}

// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.
//
// 0.15.0 remote video receive watcher (SPEC 2026-12-09 section 6, video-REPORT.md section 3),
// aligned in round 2 with the JS core (src/core/room/gravix/receiveWatch.ts): the same
// triggers, ladder, limits and guards, so a stuck remote video recovers the same way in every
// Gravix SDK. A remote video that stops moving with nothing on screen saying why used to need a
// rejoin. Three field causes:
//  - a lost keyframe / a decoder that rejected one (MTK decoders refuse the SFU's 2x2 blank
//    flush keyframe): packets keep arriving, `framesDecoded` stays flat;
//  - a dead relay serve leg (fra1 -> dac1, healed after 6 s only because a keyframe request
//    reached the origin; libwebrtc stops asking for keyframes ~5 s after the last packet):
//    bytes stay flat while the server has not paused the stream and the publisher is unmuted;
//  - a subscription the server holds whose track never bound: desired, no track.
//
// Ladder per track: (1) a keyframe request (UpdateTrackSettings disabled -> current: the SFU
// answers with a PLI, which a relay forwards to the origin); (2) still stuck after
// [GravixStuckVideoRefresh.resubscribeAfter]: unsubscribe + subscribe (a new receive stream and
// decoder). No track: straight to (2). Round 3: at most [GravixStuckVideoRefresh.maxCycles] cycles
// per track, spaced by [GravixStuckVideoRefresh.cycleSpacing], then give-up until a re-arm. One
// `[GravixVideo]` line per step.
//
// Never acts on a track that is not desired, muted, disabled (by the app or by adaptive stream:
// off screen), not allowed, paused by the server (dynacast / congestion), while the app is in
// the background or the room is not connected, or across a gap in the ticks (a suspended
// isolate). No framesDecoded in the stats: the decoder rule does not judge. A screen share gets
// 3x the thresholds (low fps by nature).
//
// Flutter differences (cadence only): the remote track's stats arrive every 2 s
// (monitorFrequency) and are not read again here (no extra getStats on the phone), so a window
// starts one stats period before its first flat sample and each rule acts on the first sample
// at or past its threshold: decoder / media stuck at ~4 s, the resubscribe ~4 s after the
// keyframe. The no-track rule runs on the 1 s tick. "Active" (core: the server's StreamState)
// is "not paused by the server": Flutter starts every stream as unreported (no ACTIVE is ever
// waited for: server-RESULTS.md task 3 lists the cases with none).
//
// Round 1 (replaced): no packet or no new frame for 6 s, and only while ANOTHER track still
// flowed; one action (the keyframe request). A decoder that rejected keyframes was never
// rebuilt, a lone video beside muted audio never recovered, a missing track was nobody's.
//
// Round 3 (SPEC 2026-12-09 section 8, REVIEW.md H1 / H4 / L1):
//  - R6 (H1): the keyframe step sent `disabled` and the app's settings back to back. The SFU
//    debounces a disable for 100 ms (pkg/rtc/subscribedtrack.go:317-335,
//    subscriptionDebounceInterval :40; read at the fleet image f4553c81, not run): the re-enable
//    is applied at once and replaces the saved, never-applied disable, Forwarder.Mute(false)
//    changes nothing, so no PLI went out and only the resubscribe ~3 s later helped. Now the
//    re-enable goes [GravixStuckVideoRefresh.keyframeGap] (>= 300 ms) after the disable, and
//    recovery is judged [GravixStuckVideoRefresh.resubscribeAfter] after the RE-ENABLE;
//  - R7 (H4): round 2 ran 2 ladders a minute per track for as long as a publisher sent nothing
//    without a mute (camera taken by another app, app backgrounded): ~200 subscription changes a
//    minute against the SFU in a 100-viewer room and a flickering tile on every viewer. Now a
//    track gets at most 3 cycles (at detection, >= 30 s and >= 120 s later), then the watcher
//    gives up on it until something changes (re-arm, see [_TrackState]); the watcher's own
//    resubscribe and its own disable never count as a change;
//  - R9 (L1 / L2): the re-enable and re-subscribe timers are the watcher's; [stop] (the Room's
//    disconnect / dispose) cancels them with the tick timer.
//
// Round 4 (SPEC section 8 R7-2, REVIEW2 item 4): the decoding re-arm needs 30 s of continuous
// decoding (was 5 s) and the stream-state re-arm counts only PAUSED -> ACTIVE after a PAUSED of
// >= 5 s (was any change), so a decode / stall flap or a dynacast flap no longer re-arms the
// give-up every few seconds.
//
// Round 6 (SPEC section 8 R13, phones2 W-1): after cycle 1's resubscribe the publisher still sent
// nothing, so the new receiver never got a packet and libwebrtc made no inbound-rtp entry for it.
// The track monitor then emitted no reading, the sample stayed null and every tick returned early
// (`if (st == null || bytes == null) return;`): no cycle 2 / 3, no give-up, for 5+ minutes. Now a
// poll that found NO inbound-rtp entry ([GravixVideoSample.noInbound], a positive observation: the
// pc answered with reports and none was this track's) on a watched, RENDERED track ([GravixWatchedVideo.rendered])
// opens the media-stuck window at that poll (not backdated); 4 s later the track is media-stuck
// with bytes 0, through the same cycles / give-up / re-arm code (log lines end ` inbound=none`, as
// in core and Android). A null sample stays "unknown" (never polled, no pc, a failed read) and
// judges nothing, so a healthy new track whose first reading is late is left alone. The 6 s
// no-track rule runs only without a track and R13 only with one; a new track resets the window,
// and both take cycles from the one R7 budget, so they never fire twice for one stretch.
// The `[GravixVideo]` lines now go through gravixDebugPrint (as `[GravixPub]` / `[GravixGate]`):
// they went to the `gravix` Logger only, which nothing printed, so the phone showed none although
// cycle 1 ran (its resubscribe was the "server re-offer" at stall + 9.7 s).
//
// Rollback, one line: `GravixStuckVideoRefresh.enabled = false`.
import 'package:meta/meta.dart';

import '../../../gravix_log.dart';
import '../logger.dart';

/// Switches and thresholds of the remote video receive watcher (core `GravixReceiveWatch`).
abstract final class GravixStuckVideoRefresh {
  static bool enabled = true;

  /// The watcher's tick (the no-track rule, the background / connected checks).
  static Duration interval = const Duration(seconds: 1);

  /// Bytes rising, frames flat this long: decoder stuck.
  static Duration decoderStuck = const Duration(seconds: 3);

  /// Bytes flat this long while the stream is not paused by the server: media stuck.
  static Duration mediaStuck = const Duration(seconds: 4);

  /// After the keyframe request, still stuck this long: resubscribe.
  static Duration resubscribeAfter = const Duration(seconds: 3);

  /// Desired, no track this long: resubscribe.
  static Duration noTrack = const Duration(seconds: 6);

  /// Bytes per second that count as "rising" (RTCP / padding alone is less).
  static int minBytesPerSecond = 1000;

  /// How long the resubscribe leaves the track unsubscribed.
  static Duration resubscribeGap = const Duration(milliseconds: 500);

  /// Round 3 (R6): how long the keyframe step leaves the track disabled before it sends the
  /// app's settings again. More than the SFU's 100 ms subscription debounce, or the two messages
  /// cancel each other and no keyframe is asked for.
  static Duration keyframeGap = const Duration(milliseconds: 300);

  /// Round 3 (R7): recovery cycles per track before the watcher gives up on it.
  static int maxCycles = 3;

  /// Round 3 (R7): the least time between the start of cycle n and cycle n + 1 (index n - 1).
  static List<Duration> cycleSpacing = const [Duration(seconds: 30), Duration(seconds: 120)];

  /// Round 3 (R7): frames decoding this long re-arm a track (the cycle count starts over).
  /// Round 4 (SPEC section 8 R7-2, REVIEW2 item 4): 30 s of CONTINUOUS decoding (round 3: 5 s,
  /// so video that decoded ~5 s and stalled ~4 s re-armed every ~10 s, a cycle each time).
  /// A pause, a hidden / muted / background track, a new track or a stats hole starts it over.
  static Duration reArmDecoding = const Duration(seconds: 30);

  /// Round 4 (R7-2): a server stream-state re-arm counts only a PAUSED -> ACTIVE change whose
  /// PAUSED lasted at least this long (round 3: any change, so dynacast pause / resume under
  /// congestion re-armed on every flap).
  static Duration reArmPausedFor = const Duration(seconds: 5);

  /// Round 3 (R7): edges this soon after the watcher's own step (a stream state the SFU sends
  /// for our own disable, the new track our own resubscribe brings) are not a re-arm.
  static Duration selfEdgeWindow = const Duration(seconds: 10);

  /// Where the lines go instead of the SDK logger (tests).
  @visibleForTesting
  static void Function(String line)? sink;

  static void restoreDefaults() {
    enabled = true;
    interval = const Duration(seconds: 1);
    decoderStuck = const Duration(seconds: 3);
    mediaStuck = const Duration(seconds: 4);
    resubscribeAfter = const Duration(seconds: 3);
    noTrack = const Duration(seconds: 6);
    minBytesPerSecond = 1000;
    resubscribeGap = const Duration(milliseconds: 500);
    keyframeGap = const Duration(milliseconds: 300);
    maxCycles = 3;
    cycleSpacing = const [Duration(seconds: 30), Duration(seconds: 120)];
    reArmDecoding = const Duration(seconds: 30);
    reArmPausedFor = const Duration(seconds: 5);
    selfEdgeWindow = const Duration(seconds: 10);
    sink = null;
  }
}

/// One receiver stats reading of a remote video (the track monitor's).
@immutable
class GravixVideoSample {
  const GravixVideoSample({this.bytes, this.frames, required this.at}) : noInbound = false;

  /// Round 6 (R13): the poll at [at] read the subscriber pc's stats (it had reports) and found
  /// no inbound-rtp entry for the track: a receiver that has never had a packet.
  const GravixVideoSample.noInbound({required this.at}) : bytes = null, frames = null, noInbound = true;

  final num? bytes;
  final num? frames;
  final DateTime at;

  /// See [GravixVideoSample.noInbound].
  final bool noInbound;
}

/// Round 6 (R13): the watcher's sample of a remote video from the last reading of its CURRENT
/// track ([kept], null when none yet) and the track monitor's last poll ([poll], null when none
/// or unknown): a poll that found no inbound-rtp entry, newer than the reading, is
/// [GravixVideoSample.noInbound]; otherwise the reading.
GravixVideoSample? gravixWatchSample({
  required GravixVideoSample? kept,
  required ({DateTime at, bool found})? poll,
}) {
  if (poll != null && !poll.found && (kept == null || poll.at.isAfter(kept.at))) {
    return GravixVideoSample.noInbound(at: poll.at);
  }
  return kept;
}

/// What the watcher reads of a remote video publication (Room adapts RemoteTrackPublication).
abstract interface class GravixWatchedVideo {
  String get trackSid;
  bool get screenShare;

  /// The app wants it (subscribe / autoSubscribe) and the publisher allows it.
  bool get desired;
  bool get muted;

  /// Not disabled by the app, nor by adaptive stream (off screen).
  bool get enabled;

  /// The publisher's permissions refuse it: no track comes, a resubscribe changes nothing.
  bool get notAllowed;

  /// The current track (its identity), null when none.
  Object? get track;

  /// The server said it paused this stream (dynacast / congestion): nothing should arrive.
  bool get serverPaused;

  /// Round 6 (R13): a view shows the track (Flutter: a `VideoTrackRenderer` registered on it;
  /// an app that draws it with its own RTCVideoView registers nothing and reads as false). Gates
  /// only the no-inbound rule: the bytes rules judge as before.
  bool get rendered;

  /// The latest stats reading of [track], null when none yet.
  GravixVideoSample? get stats;

  /// Step 1 (R6): sends this track's settings disabled now and the app's settings [gap] later
  /// (the SFU then asks the publisher for a keyframe). Returns the cancel of the pending
  /// re-enable; null when nothing was sent (not wanted now).
  void Function()? requestKeyframe(Duration gap);

  /// Step 2: unsubscribe now, subscribe [gap] later (a new receive stream and decoder). Returns
  /// the cancel of the pending subscribe; null when nothing was sent.
  void Function()? resubscribe(Duration gap);
}

enum _Step { idle, keyframe }

class _TrackState {
  Object? track;
  DateTime? sampleAt;
  num? bytes;
  num? frames;
  DateTime? decoderSince;
  DateTime? mediaSince;
  DateTime? noTrackSince;
  // round 6 (R13): the last poll found no inbound-rtp entry
  bool noInbound = false;
  _Step step = _Step.idle;
  DateTime stepAt;
  String? cause;

  // round 3 (R7): the recovery cycles since the last re-arm, when the last one started, whether
  // the watcher gave up; the last own step (its edges are no re-arm)
  int cycles = 0;
  DateTime? cycleAt;
  bool gaveUp = false;
  DateTime? ownAt;
  DateTime? decodingSince;

  // round 3 (R7): what the last look saw, for the re-arm edges
  bool? lastPaused;
  // round 4 (R7-2): when the server's PAUSED began (null: not paused)
  DateTime? pausedSince;
  bool? lastMuted;
  bool? lastDesired;
  bool seenTrack = false;
  Object? lastTrack;
  _TrackState(this.stepAt);
}

void _line(String step, String detail) {
  final text = '[GravixVideo] $step $detail';
  try {
    final sink = GravixStuckVideoRefresh.sink;
    if (sink != null) {
      sink(text);
    } else {
      // round 6: the device log (as [GravixPub]); the gravix Logger too, for an app that listens
      gravixDebugPrint(text);
      logger.fine(text);
    }
  } catch (_) {
    // never
  }
}

/// The watcher of one Room. [tick] is driven by a timer (Room) or by a test.
class GravixReceiveWatcher {
  GravixReceiveWatcher(this.videos, {this.ready, this.foreground});

  /// The remote videos now.
  final Iterable<GravixWatchedVideo> Function() videos;

  /// The session is up (Room connected, no reconnect running). While the engine resumes or
  /// restarts, flat bytes are the outage, not a stuck track, and its own recovery re-subscribes.
  final bool Function()? ready;

  /// The app is in the foreground.
  final bool Function()? foreground;

  final _states = <String, _TrackState>{};
  DateTime? _lastTick;
  bool? _wasForeground;
  bool _stopped = false;

  // round 3 (R9): the cancels of the pending second halves (re-enable, re-subscribe) and when
  // each fires
  final _pending = <({void Function() cancel, DateTime until})>[];

  /// The steps whose second half (the re-enable / the subscribe) has not fired yet.
  int get pending => _pending.length;

  /// Round 3 (R9): the session ended (Room disconnect / dispose): every pending re-enable and
  /// re-subscribe is cancelled and [tick] does nothing until [start].
  void stop() {
    _stopped = true;
    final all = [..._pending];
    _pending.clear();
    for (final p in all) {
      try {
        p.cancel();
      } catch (_) {
        // never
      }
    }
    _states.clear();
    _lastTick = null;
    _wasForeground = null;
  }

  /// A new session: watch again (after [stop]).
  void start() {
    stop();
    _stopped = false;
  }

  /// Forgets everything (a new session).
  void reset() {
    _states.clear();
    _lastTick = null;
    _wasForeground = null;
  }

  void _keep(void Function()? cancel, DateTime now, Duration gap) {
    if (cancel == null) return;
    // (a margin: the timer fires on its own; the entry only has to outlive it)
    _pending.add((cancel: cancel, until: now.add(gap + const Duration(seconds: 1))));
  }

  /// One look at every remote video. Never throws.
  void tick(DateTime now) {
    if (!GravixStuckVideoRefresh.enabled || _stopped) return;
    _pending.removeWhere((p) => !now.isBefore(p.until));
    final last = _lastTick;
    // a gap of more than 3 ticks: a suspended isolate, not a stall
    final gap = last != null && now.difference(last) > GravixStuckVideoRefresh.interval * 3;
    _lastTick = now;
    bool ok(bool Function()? f) {
      try {
        return f?.call() ?? true;
      } catch (_) {
        return true;
      }
    }

    final fg = ok(foreground);
    // R7: back in the foreground re-arms every track (the publisher may be back too)
    final cameBack = _wasForeground == false && fg;
    _wasForeground = fg;
    final canAct = !gap && fg && ok(ready);
    final seen = <String>{};
    List<GravixWatchedVideo> list;
    try {
      list = videos().toList();
    } catch (_) {
      return;
    }
    for (final v in list) {
      seen.add(v.trackSid);
      try {
        _sample(v, now, canAct, cameBack: cameBack);
      } catch (_) {
        // one track never stops the others
      }
    }
    _states.removeWhere((sid, _) => !seen.contains(sid));
  }

  /// Forget the samples (not the tries): the next sample starts a fresh window.
  void _reset(_TrackState s) {
    s.sampleAt = null;
    s.bytes = null;
    s.frames = null;
    s.decoderSince = null;
    s.mediaSince = null;
    s.noTrackSince = null;
    s.step = _Step.idle;
    // round 4 (R7-2): decoding must be continuous to re-arm
    s.decodingSince = null;
    s.noInbound = false;
  }

  /// R7: the cycle count starts over ([reason] for the log; only a track that had cycles says so).
  void _reArm(_TrackState s, String key, String reason) {
    if (s.cycles == 0 && !s.gaveUp) return;
    _line('re-arm', 'reason=$reason $key cycles=${s.cycles}');
    s.cycles = 0;
    s.cycleAt = null;
    s.gaveUp = false;
  }

  /// R7: whether a new recovery cycle may start now (and counts it); false = wait or given up.
  bool _cycle(_TrackState s, String key, String cause, DateTime now) {
    if (s.gaveUp) return false;
    if (s.cycles >= GravixStuckVideoRefresh.maxCycles) {
      s.gaveUp = true;
      _line('give-up', '$key cause=$cause cycles=${s.cycles}');
      return false;
    }
    final at = s.cycleAt;
    if (at != null && s.cycles > 0) {
      final spacing = GravixStuckVideoRefresh.cycleSpacing;
      final need = spacing.isEmpty ? Duration.zero : spacing[(s.cycles - 1).clamp(0, spacing.length - 1)];
      if (now.difference(at) < need) return false;
    }
    s.cycles++;
    s.cycleAt = now;
    return true;
  }

  bool _own(_TrackState s, DateTime now) {
    final own = s.ownAt;
    return own != null && now.difference(own) < GravixStuckVideoRefresh.selfEdgeWindow;
  }

  void _sample(GravixWatchedVideo v, DateTime now, bool canAct, {bool cameBack = false}) {
    final s = _states.putIfAbsent(v.trackSid, () => _TrackState(now));
    final scale = v.screenShare ? 3 : 1;
    final key = 'track=${v.trackSid}';
    // R7: the re-arm edges, read whether or not the track is watched now. Not the watcher's own:
    // its disable may bring a PAUSED stream state, its resubscribe a new track.
    final own = _own(s, now);
    final paused = v.serverPaused;
    final muted = v.muted;
    final desired = v.desired;
    final track = v.track;
    if (cameBack) _reArm(s, key, 'foreground');
    // round 4 (R7-2): only PAUSED -> ACTIVE after a PAUSED of >= reArmPausedFor
    if (paused) {
      s.pausedSince ??= now;
    } else {
      final since = s.pausedSince;
      s.pausedSince = null;
      if (s.lastPaused == true &&
          since != null &&
          now.difference(since) >= GravixStuckVideoRefresh.reArmPausedFor &&
          !own) {
        _reArm(s, key, 'stream-state');
      }
    }
    if (s.lastMuted != null && s.lastMuted != muted) _reArm(s, key, 'mute');
    if (s.lastDesired == false && desired) _reArm(s, key, 'subscription');
    if (s.seenTrack && track != null && !identical(s.lastTrack, track) && s.lastTrack != null && !own) {
      _reArm(s, key, 'track');
    }
    s.lastPaused = paused;
    s.lastMuted = muted;
    s.lastDesired = desired;
    if (track != null) {
      s.seenTrack = true;
      s.lastTrack = track;
    }
    // not watched now: the window starts again when it is
    if (!canAct || !v.desired || v.muted || !v.enabled || v.notAllowed) {
      _reset(s);
      return;
    }

    if (track == null) {
      s.track = null;
      s.sampleAt = null;
      s.bytes = null;
      s.frames = null;
      s.noTrackSince ??= now;
      final since = s.noTrackSince!;
      if (now.difference(since) >= GravixStuckVideoRefresh.noTrack * scale && _cycle(s, key, 'no-track', now)) {
        _line('resubscribe', '$key cause=no-track for=${now.difference(since).inMilliseconds}ms cycle=${s.cycles}');
        s.noTrackSince = now;
        s.ownAt = now;
        final gap = GravixStuckVideoRefresh.resubscribeGap;
        _keep(v.resubscribe(gap), now, gap);
      }
      return;
    }
    s.noTrackSince = null;
    if (!identical(s.track, track)) {
      // a new receive stream (a resubscribe landed, a move): a fresh window
      final was = s.track != null;
      s.track = track;
      _reset(s);
      if (was) _line('newTrack', key);
    }
    // paused by the server (dynacast, congestion): nothing is supposed to arrive
    if (v.serverPaused) {
      _reset(s);
      return;
    }
    final st = v.stats;
    // null: unknown (never polled, no pc, a failed read): judge nothing
    if (st == null) return;
    // round 6 (R13): the poll found no inbound-rtp entry for the track
    if (st.noInbound) {
      _noInbound(v, s, st, now, key, scale);
      return;
    }
    final bytes = st.bytes;
    if (bytes == null) return;
    // the same reading as last time (stats come every 2 s, the tick every 1 s): nothing new
    final seenAt = s.sampleAt;
    if (seenAt != null && !st.at.isAfter(seenAt)) return;
    s.sampleAt = st.at;
    s.noInbound = false;
    // no framesDecoded (some stacks omit it): the decoder rule cannot judge; bytes only
    final framesKnown = st.frames != null;
    final frames = st.frames ?? 0;
    final prevBytes = s.bytes;
    final prevFrames = s.frames;
    s.bytes = bytes;
    s.frames = frames;
    // the first reading or a counter reset: a baseline
    if (seenAt == null || prevBytes == null || prevFrames == null || bytes < prevBytes) {
      s.decodingSince = null; // (round 4: a baseline is no decoding run)
      return;
    }
    final period = st.at.difference(seenAt);
    // readings far apart (the monitor paused): no window spans the hole
    if (period > const Duration(seconds: 7)) {
      s.decoderSince = null;
      s.mediaSince = null;
      s.decodingSince = null;
      return;
    }
    final dBytes = bytes - prevBytes;
    final dFrames = frames - prevFrames;

    if (dFrames > 0) {
      if (s.step != _Step.idle) {
        _line('recovered', '$key after=${s.cause ?? '?'} in=${now.difference(s.stepAt).inMilliseconds}ms');
      }
      s.step = _Step.idle;
      s.decoderSince = null;
      s.mediaSince = null;
      // R7: frames decoding again for a while re-arm the track
      s.decodingSince ??= now.subtract(period);
      if (now.difference(s.decodingSince!) >= GravixStuckVideoRefresh.reArmDecoding) _reArm(s, key, 'decoding');
      return;
    }
    s.decodingSince = null;
    // frames flat
    final rising = GravixStuckVideoRefresh.minBytesPerSecond * period.inMilliseconds / 1000;
    if (dBytes > 0 && dBytes >= rising) {
      if (!framesKnown) {
        s.decoderSince = null;
        s.mediaSince = null;
        return;
      }
      s.decoderSince ??= now.subtract(period);
      s.mediaSince = null;
    } else if (dBytes <= 0) {
      s.mediaSince ??= now.subtract(period);
      s.decoderSince = null;
    } else {
      // a trickle (padding, RTCP-sized): neither rule; the window waits
      return;
    }
    final decoder = s.decoderSince;
    final media = s.mediaSince;
    final String? cause = decoder != null && now.difference(decoder) >= GravixStuckVideoRefresh.decoderStuck * scale
        ? 'decoder-stuck'
        : media != null && now.difference(media) >= GravixStuckVideoRefresh.mediaStuck * scale
        ? 'media-stuck'
        : null;
    if (cause == null) return;
    final since = (cause == 'decoder-stuck' ? decoder : media) ?? now;
    _judge(v, s, now, key, scale, cause, since, dBytes);
  }

  /// Round 6 (R13): a poll found no inbound-rtp entry for the (present, watched) track. The
  /// media-stuck window opens at the first such poll (not backdated; a window already open from
  /// flat bytes carries on), the baseline is dropped (an entry that appears is a fresh baseline),
  /// and the decision is the bytes rules' own ([_judge]: cycles, give-up, the keyframe step and
  /// the resubscribe). Not rendered: the rule does not judge.
  void _noInbound(GravixWatchedVideo v, _TrackState s, GravixVideoSample st, DateTime now, String key, int scale) {
    if (!v.rendered) {
      _reset(s);
      return;
    }
    // the same poll as last time (polls come every 2 s, the tick every 1 s): nothing new
    final seenAt = s.sampleAt;
    if (seenAt != null && !st.at.isAfter(seenAt)) return;
    s.sampleAt = st.at;
    // a hole between polls (the monitor paused): no window spans it
    if (seenAt != null && st.at.difference(seenAt) > const Duration(seconds: 7)) s.mediaSince = null;
    s.bytes = null;
    s.frames = null;
    s.decoderSince = null;
    s.decodingSince = null;
    s.noInbound = true;
    s.mediaSince ??= now;
    final media = s.mediaSince!;
    if (now.difference(media) < GravixStuckVideoRefresh.mediaStuck * scale) return;
    _judge(v, s, now, key, scale, 'media-stuck', media, 0);
  }

  /// The decision of a stuck track (both stats paths): R7 admits a cycle, then step 1 (the
  /// keyframe request); still stuck R6's time after the re-enable: step 2 (the resubscribe).
  void _judge(
    GravixWatchedVideo v,
    _TrackState s,
    DateTime now,
    String key,
    int scale,
    String cause,
    DateTime since,
    num dBytes,
  ) {
    final tag = s.noInbound ? ' inbound=none' : '';
    if (s.step == _Step.idle) {
      if (!_cycle(s, key, cause, now)) return;
      s.step = _Step.keyframe;
      s.stepAt = now;
      s.ownAt = now;
      s.cause = cause;
      final gap = GravixStuckVideoRefresh.keyframeGap;
      _line(
        'keyframe',
        '$key cause=$cause for=${now.difference(since).inMilliseconds}ms bytes+=$dBytes '
            'gap=${gap.inMilliseconds}ms cycle=${s.cycles}$tag',
      );
      _keep(v.requestKeyframe(gap), now, gap);
      return;
    }
    // R6: judged resubscribeAfter after the RE-ENABLE (keyframeGap after the disable)
    if (s.step == _Step.keyframe &&
        now.difference(s.stepAt) >=
            GravixStuckVideoRefresh.keyframeGap + GravixStuckVideoRefresh.resubscribeAfter * scale) {
      _line('resubscribe', '$key cause=$cause after-keyframe=${now.difference(s.stepAt).inMilliseconds}ms$tag');
      s.ownAt = now;
      final gap = GravixStuckVideoRefresh.resubscribeGap;
      _keep(v.resubscribe(gap), now, gap);
      _reset(s);
    }
  }
}

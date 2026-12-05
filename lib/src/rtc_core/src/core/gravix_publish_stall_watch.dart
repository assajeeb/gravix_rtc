// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

/// Camera publish stuck at the lowest layer (the "180p stall"); port of the
/// React Native SDK's `publishStallRecovery` (RN 0.3.x, 2026-12-03).
///
/// Measured on a Redmi (Wi-Fi, 2026-12-01..03, 1/3 to 7/8 of joins): the media
/// flow of a stuck join carries only ~190 kbps. The start probe leaves in
/// 11-17 ms but reaches the SFU spread at ~190 kbps, its feedback comes ~1 s
/// late, and the start burst queues (RTT 0.7-3.7 s in the first 6 s; clean joins
/// 0.06-0.17 s). Holding 600 kbps on such a flow for 4 s pushed RTT to 7-9 s and
/// the estimate to 30 kbps: the estimate is right and the cap lasts. Gateway
/// pings stayed at 2-100 ms, so the cap belongs to this peer connection, not to
/// the link. An ICE restart (new ports) kept it in 0 of 3 runs; re-seeding the
/// estimator on the same flow changed nothing. A new peer connection (full
/// reconnect) gets ~2 Mbps every time. RN measured 8 of 8 stuck joins recovered
/// with the watcher, 4 of 12 stuck for the whole call without it.
///
/// Recovery: when the camera has sent for a while with a low estimate on a
/// clean path (low RTT, no loss on the media path, and a signalling round trip
/// that is not slow either), a full reconnect: a new connection is a new flow
/// with a fresh estimator. At most [GravixPublishStallConfig.maxRecoveries]
/// (2) per call and none past [GravixPublishStallConfig.callWindow] (60 s, the
/// owner's limit on move tries). Rollback:
/// `GravixRecoveryOptions(publishStallRecovery: false)`.
class GravixPublishStallConfig {
  const GravixPublishStallConfig({
    this.lowAvailBps = 400000,
    this.maxRtt = const Duration(milliseconds: 300),
    this.maxLoss = 0.02,
    this.minWantedBps = 500000,
    this.samplesToAct = 5,
    this.interval = const Duration(seconds: 1),
    this.grace = const Duration(seconds: 3),
    this.watch = const Duration(seconds: 45),
    this.maxRecoveries = 2,
    this.callWindow = const Duration(seconds: 60),
    this.maxSignalRtt = const Duration(milliseconds: 300),
    this.earlyTrigger = false,
    this.earlyWindow = const Duration(seconds: 5),
    this.earlyMinRtt = const Duration(milliseconds: 500),
    this.earlyRttFactor = 5,
    this.earlySamples = 2,
  });

  /// An estimate (`availableOutgoingBitrate`) below this counts as low.
  final int lowAvailBps;

  /// A media-path round trip (selected candidate pair) at or below this counts as clean.
  final Duration maxRtt;

  /// A loss fraction at or below this counts as clean (layers that sent only).
  final double maxLoss;

  /// Only when the active encodings could use at least this much.
  final int minWantedBps;

  /// Consecutive stalled samples before acting.
  final int samplesToAct;

  /// Sampling interval.
  final Duration interval;

  /// The first part of a publish is ignored (start-up is noisy).
  final Duration grace;

  /// Watching stops this long after the publish.
  final Duration watch;

  /// Full reconnects per call. The slow first second can hit the fresh
  /// connection too (seen 1 of 3 on the Redmi), so a second try is allowed.
  final int maxRecoveries;

  /// No reconnect once this long has passed since the call's first camera
  /// publish (the owner's 60 s limit on move tries, 2026-11-05).
  final Duration callWindow;

  /// The link is bad, not this flow, when the signalling round trip is above
  /// this: no sample counts then. Unknown (no pong yet) does not veto.
  final Duration maxSignalRtt;

  /// Research 2026-12-05 item 1b, UNMEASURED (off by default): within
  /// [earlyWindow] of the publish, a media-path round trip above
  /// max([earlyMinRtt], [earlyRttFactor] x signalling round trip) for
  /// [earlySamples] samples in a row reconnects at once. Stuck joins showed
  /// 0.7-3.7 s on the media path while the signalling path stayed at tens of ms.
  /// Needs a known signalling round trip at or below [maxSignalRtt]; shares the
  /// cap and the window.
  final bool earlyTrigger;
  final Duration earlyWindow;
  final Duration earlyMinRtt;
  final int earlyRttFactor;
  final int earlySamples;

  /// This config with [earlyTrigger] set to [on].
  GravixPublishStallConfig withEarlyTrigger(bool on) => on == earlyTrigger
      ? this
      : GravixPublishStallConfig(
          lowAvailBps: lowAvailBps,
          maxRtt: maxRtt,
          maxLoss: maxLoss,
          minWantedBps: minWantedBps,
          samplesToAct: samplesToAct,
          interval: interval,
          grace: grace,
          watch: watch,
          maxRecoveries: maxRecoveries,
          callWindow: callWindow,
          maxSignalRtt: maxSignalRtt,
          earlyTrigger: on,
          earlyWindow: earlyWindow,
          earlyMinRtt: earlyMinRtt,
          earlyRttFactor: earlyRttFactor,
          earlySamples: earlySamples,
        );
}

/// One reading of the publisher connection for the camera.
@immutable
class GravixPublishStallSample {
  const GravixPublishStallSample({this.availBps, this.rtt, this.maxLoss, required this.wantedBps});

  /// The selected candidate pair's `availableOutgoingBitrate` (bps); null: unknown.
  final double? availBps;

  /// The selected candidate pair's `currentRoundTripTime`; null: unknown.
  final Duration? rtt;

  /// The highest `remote-inbound-rtp` fractionLost over video layers that sent since the last sample.
  final double? maxLoss;

  /// The sum of the active encodings' maxBitrate (bps).
  final int wantedBps;

  @override
  String toString() =>
      'avail=${availBps == null ? '?' : '${(availBps! / 1000).round()}kbps'} '
      'rtt=${rtt == null ? '?' : '${rtt!.inMilliseconds}ms'} '
      'loss=${maxLoss == null ? '?' : maxLoss!.toStringAsFixed(3)} '
      'wanted=${(wantedBps / 1000).round()}kbps';
}

/// Null when [s] says "stuck low on a clean path", else why not (for the log).
/// Unknown values never count as stuck. [signalRtt]: null when unknown.
@internal
String? gravixPublishStallVeto(GravixPublishStallSample s, Duration? signalRtt, GravixPublishStallConfig cfg) {
  final avail = s.availBps, rtt = s.rtt;
  if (avail == null || rtt == null) return 'unknown estimate or rtt';
  if (s.wantedBps < cfg.minWantedBps) return 'encodings want ${s.wantedBps} bps only';
  if (avail >= cfg.lowAvailBps) return 'estimate ok';
  if (rtt > cfg.maxRtt) return 'media rtt ${rtt.inMilliseconds} ms: slow path';
  if ((s.maxLoss ?? 0) > cfg.maxLoss) return 'loss ${s.maxLoss}: lossy path';
  if (signalRtt != null && signalRtt > cfg.maxSignalRtt) {
    return 'signal rtt ${signalRtt.inMilliseconds} ms: the link is slow';
  }
  return null;
}

/// Whether [s] matches the early trigger ([GravixPublishStallConfig.earlyTrigger]).
@internal
bool gravixPublishStallEarly(GravixPublishStallSample s, Duration? signalRtt, GravixPublishStallConfig cfg) {
  final rtt = s.rtt;
  if (rtt == null || signalRtt == null || signalRtt <= Duration.zero) return false;
  if (signalRtt > cfg.maxSignalRtt) return false;
  if (s.wantedBps < cfg.minWantedBps) return false;
  final limitUs = math.max(cfg.earlyMinRtt.inMicroseconds, signalRtt.inMicroseconds * cfg.earlyRttFactor);
  return rtt.inMicroseconds > limitUs;
}

/// Reads one sample from the publisher connection's [stats] and the camera
/// sender's [encodings]. Loss counts only for video layers that sent since the
/// previous sample ([prevBytes], updated here): a paused layer keeps its last
/// receiver report, often the start-up burst's loss.
@internal
GravixPublishStallSample gravixPublishStallSampleOf(
  List<rtc.StatsReport> stats,
  Map<String, num> prevBytes,
  List<rtc.RTCRtpEncoding>? encodings,
) {
  String? selectedId;
  final pairs = <String, rtc.StatsReport>{};
  final sending = <String>{};
  final losses = <(Object?, double)>[];
  bool isVideo(rtc.StatsReport r) => r.values['kind'] == 'video' || r.values['mediaType'] == 'video';
  for (final r in stats) {
    switch (r.type) {
      case 'transport':
        final id = r.values['selectedCandidatePairId'];
        if (id is String && id.isNotEmpty) selectedId = id;
      case 'candidate-pair':
        pairs[r.id] = r;
      case 'outbound-rtp' when isVideo(r):
        final b = r.values['bytesSent'];
        final bytes = b is num ? b : 0;
        final before = prevBytes[r.id];
        if (before != null && bytes > before) sending.add(r.id);
        prevBytes[r.id] = bytes;
      case 'remote-inbound-rtp' when isVideo(r):
        final l = r.values['fractionLost'];
        if (l is num && l.isFinite) losses.add((r.values['localId'], l.toDouble()));
    }
  }
  var pair = selectedId == null ? null : pairs[selectedId];
  pair ??=
      pairs.values.where((p) => p.values['nominated'] == true && p.values['state'] == 'succeeded').firstOrNull ??
      pairs.values.where((p) => p.values['selected'] == true || p.values['state'] == 'succeeded').firstOrNull;
  double? maxLoss;
  for (final (localId, loss) in losses) {
    if (localId != null && !sending.contains('$localId')) continue;
    maxLoss = math.max(maxLoss ?? 0, loss);
  }
  var wanted = 0;
  for (final e in encodings ?? const <rtc.RTCRtpEncoding>[]) {
    if (!e.active) continue;
    wanted += e.maxBitrate ?? 0;
  }
  final avail = pair?.values['availableOutgoingBitrate'];
  final rttS = pair?.values['currentRoundTripTime'];
  return GravixPublishStallSample(
    availBps: avail is num && avail.isFinite ? avail.toDouble() : null,
    rtt: rttS is num && rttS.isFinite ? Duration(microseconds: (rttS * 1000000).round()) : null,
    maxLoss: maxLoss,
    wantedBps: wanted,
  );
}

/// The reconnects of one call (one Room session). Kept by the Room across its
/// full reconnects; a new connect() starts a new budget.
class GravixPublishStallBudget {
  GravixPublishStallBudget({DateTime Function()? now}) : _now = now ?? DateTime.now;
  final DateTime Function() _now;

  /// Full reconnects requested in this call.
  int recoveries = 0;

  /// The call's first camera publish that was watched.
  DateTime? firstPublishAt;

  void noteWatchStart() => firstPublishAt ??= _now();

  /// Time since [firstPublishAt] (zero before it).
  Duration get sinceFirstPublish {
    final at = firstPublishAt;
    return at == null ? Duration.zero : _now().difference(at);
  }
}

/// How a watch ended.
enum GravixPublishStallEnd {
  /// A full reconnect was requested (and accepted).
  reconnected,

  /// The watch window ended without a stall (or the stall cleared).
  windowOver,

  /// The call's window ([GravixPublishStallConfig.callWindow]) is over.
  callWindowOver,

  /// The call used all its reconnects.
  capped,

  /// Stopped from outside (a new publish, a disconnect, dispose), or switched off.
  stopped,

  /// The stats read failed.
  readFailed,
}

/// Watches one camera publish (no timers of its own besides [sleep]; every
/// input is a callback, so tests drive it with fakes). Owned by the Room.
class GravixPublishStallWatch {
  GravixPublishStallWatch({
    required this.config,
    required this.budget,
    required this.read,
    required this.blocked,
    required this.signalRtt,
    required this.reconnect,
    required this.enabled,
    void Function(String message)? log,
    Future<void> Function(Duration d)? sleep,
    DateTime Function()? now,
  }) : _log = log ?? ((_) {}),
       _sleep = sleep ?? ((d) => Future<void>.delayed(d)),
       _now = now ?? DateTime.now;

  final GravixPublishStallConfig config;
  final GravixPublishStallBudget budget;

  /// One sample of the publisher connection (see [gravixPublishStallSampleOf];
  /// the map keeps each video layer's bytesSent between samples); throws when
  /// stats cannot be read.
  final Future<GravixPublishStallSample> Function(Map<String, num> prevBytes) read;

  /// Why no sample counts now (camera muted or gone, not connected, a
  /// reconnect or region move running), or null when the camera should flow.
  final String? Function() blocked;

  /// The signalling round trip, null while unknown.
  final Duration? Function() signalRtt;

  /// Requests the full reconnect; false when it was not accepted (a reconnect
  /// already runs, say): then nothing is counted and the watch goes on.
  final bool Function(String why) reconnect;

  /// The rollback switch, read at every step.
  final bool Function() enabled;

  final void Function(String message) _log;
  final Future<void> Function(Duration d) _sleep;
  final DateTime Function() _now;

  bool _stopped = false;

  /// Ends the watch at its next step.
  void stop() => _stopped = true;

  bool get isStopped => _stopped;

  Future<GravixPublishStallEnd> run() async {
    final cfg = config;
    final start = _now();
    budget.noteWatchStart();
    Duration elapsed() => _now().difference(start);
    _log(
      'watch: camera published (recoveries ${budget.recoveries}/${cfg.maxRecoveries}, '
      'early trigger ${cfg.earlyTrigger ? 'on' : 'off'})',
    );
    if (budget.recoveries >= cfg.maxRecoveries) return _end(GravixPublishStallEnd.capped, 'no reconnects left');
    var count = 0, earlyCount = 0;
    final prev = <String, num>{};
    await _sleep(cfg.earlyTrigger ? cfg.interval : cfg.grace);
    while (elapsed() < cfg.watch) {
      if (_stopped) return _end(GravixPublishStallEnd.stopped, 'stopped');
      if (!enabled()) return _end(GravixPublishStallEnd.stopped, 'switched off (publishStallRecovery false)');
      if (budget.recoveries >= cfg.maxRecoveries) return _end(GravixPublishStallEnd.capped, 'no reconnects left');
      if (budget.sinceFirstPublish >= cfg.callWindow) {
        return _end(
          GravixPublishStallEnd.callWindowOver,
          'call window over (${cfg.callWindow.inSeconds} s since the first camera publish)',
        );
      }
      final why = blocked();
      if (why != null) {
        if (count > 0 || earlyCount > 0) _log('reset: $why');
        count = earlyCount = 0;
        await _sleep(cfg.interval);
        continue;
      }
      final GravixPublishStallSample s;
      try {
        s = await read(prev);
      } catch (e) {
        return _end(GravixPublishStallEnd.readFailed, 'stats read failed: $e');
      }
      if (_stopped) return _end(GravixPublishStallEnd.stopped, 'stopped');
      // The stats read can span a leave, a reconnect or a mute: check again before the
      // sample counts (Fable review 2026-12-05: no full reconnect requested mid-leave).
      if (!enabled()) return _end(GravixPublishStallEnd.stopped, 'switched off (publishStallRecovery false)');
      final whyAfter = blocked();
      if (whyAfter != null) {
        if (_stopped) return _end(GravixPublishStallEnd.stopped, 'stopped');
        if (count > 0 || earlyCount > 0) _log('reset: $whyAfter');
        count = earlyCount = 0;
        await _sleep(cfg.interval);
        continue;
      }
      final sig = signalRtt();
      final t = elapsed();
      String? act;
      if (cfg.earlyTrigger && t <= cfg.earlyWindow) {
        if (gravixPublishStallEarly(s, sig, cfg)) {
          earlyCount++;
          _log('early: $s signalRtt=${sig?.inMilliseconds ?? '?'}ms ($earlyCount/${cfg.earlySamples})');
          if (earlyCount >= cfg.earlySamples) {
            act =
                'early: media rtt ${s.rtt?.inMilliseconds} ms vs signal rtt ${sig?.inMilliseconds} ms '
                'for $earlyCount samples within ${cfg.earlyWindow.inSeconds} s of the publish';
          }
        } else {
          earlyCount = 0;
        }
      }
      if (act == null && t >= cfg.grace) {
        final veto = gravixPublishStallVeto(s, sig, cfg);
        if (veto == null) {
          count++;
          _log('stalled: $s signalRtt=${sig?.inMilliseconds ?? '?'}ms ($count/${cfg.samplesToAct})');
          if (count >= cfg.samplesToAct) {
            act =
                'estimate ${((s.availBps ?? 0) / 1000).round()} kbps < ${cfg.lowAvailBps ~/ 1000} kbps on a clean path '
                '(rtt ${s.rtt?.inMilliseconds} ms) for $count samples';
          }
        } else {
          if (count > 0) _log('clear: $veto ($s)');
          count = 0;
        }
      }
      if (act != null) {
        final n = budget.recoveries + 1;
        if (reconnect('publish stall $n/${cfg.maxRecoveries}: $act')) {
          budget.recoveries = n;
          return _end(GravixPublishStallEnd.reconnected, 'full reconnect $n/${cfg.maxRecoveries} requested ($act)');
        }
        _log('full reconnect not accepted now (a reconnect runs or the session is not connected); watching on');
        count = earlyCount = 0;
      }
      await _sleep(cfg.interval);
    }
    return _end(GravixPublishStallEnd.windowOver, 'watch window over (${cfg.watch.inSeconds} s), no stall');
  }

  GravixPublishStallEnd _end(GravixPublishStallEnd end, String why) {
    _log('stop: ${end.name}: $why');
    return end;
  }
}

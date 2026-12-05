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
/// per call and none past [GravixPublishStallConfig.callWindow] (60 s, the
/// owner's limit on move tries). Rollback:
/// `GravixRecoveryOptions(publishStallRecovery: false)`.
///
/// 0.12.5 (2026-12-05, owner-approved): the reconnect is conservative. The
/// Redmi cap is most likely a real per-flow limit (600 kbps forced on a stuck
/// flow took RTT to 5-9 s), and no major vendor reconnects because bandwidth is
/// low. So:
///  - 1 full reconnect per call (was 2). The republish after it is watched on:
///    an estimate that is still low marks the call's link narrow
///    ([GravixPublishStallBudget.narrow]) and nothing reconnects again.
///  - The link gate ([GravixPublishStallConfig.linkGate]): the low window must
///    be clean as a whole ([gravixPublishStallLinkVerdict]): median loss, median
///    RTT, an RTT that does not rise, and a send rate near the estimate. A
///    window that fails is skipped (`cause=lossy-link` / `encoder-limited`).
/// Rollback to 0.12.4 exactly (2 reconnects, per-sample checks only):
/// `GravixRecoveryOptions(publishStallConservative: false)`.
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
    this.maxRecoveries = 1,
    this.linkGate = true,
    this.rttRiseFactor = 1.5,
    this.minSendRatio = 0.5,
    this.rttRiseSlack = const Duration(milliseconds: 50),
    this.idleSendBps = 150000,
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

  /// Full reconnects per call: 1 (0.12.4: 2, see [asV0124]).
  final int maxRecoveries;

  /// The 0.12.5 link gate and the narrow-link mark (see the class comment).
  /// False: the 0.12.4 behaviour (every sample checked on its own, a capped
  /// call reads no stats).
  final bool linkGate;

  /// Link gate: the window's last RTT may be at most this multiple of the
  /// window's lowest (a rising RTT is a queue: the link is full).
  final double rttRiseFactor;

  /// Link gate: the camera's send rate (window median) must reach this part of
  /// the estimate (window median), else the encoder is the limiter, not the
  /// flow. The send rate is video payload only and the estimate covers the whole
  /// transport, so the ratio is lenient (the stuck Redmi: ~150 of ~190 kbps).
  final double minSendRatio;

  /// Link gate: the last RTT may always be this much above the window's lowest,
  /// so a small RTT (20 -> 31 ms) does not read as rising. The limit is
  /// max([rttRiseFactor] x lowest, lowest + this).
  final Duration rttRiseSlack;

  /// Link gate: a send rate below [minSendRatio] of the estimate AND below this
  /// is an idle encoder (a static scene), not a limiter: the send-rate check
  /// passes then (`ratio=idle` in the log).
  final int idleSendBps;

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
  GravixPublishStallConfig withEarlyTrigger(bool on) => on == earlyTrigger ? this : _copy(earlyTrigger: on);

  /// The 0.12.4 behaviour exactly: 2 full reconnects per call (the slow first
  /// second can hit the fresh connection too, seen 1 of 3 on the Redmi) and no
  /// link gate. Every other value is kept.
  GravixPublishStallConfig asV0124() => _copy(maxRecoveries: 2, linkGate: false);

  GravixPublishStallConfig _copy({int? maxRecoveries, bool? linkGate, bool? earlyTrigger}) => GravixPublishStallConfig(
    lowAvailBps: lowAvailBps,
    maxRtt: maxRtt,
    maxLoss: maxLoss,
    minWantedBps: minWantedBps,
    samplesToAct: samplesToAct,
    interval: interval,
    grace: grace,
    watch: watch,
    maxRecoveries: maxRecoveries ?? this.maxRecoveries,
    linkGate: linkGate ?? this.linkGate,
    rttRiseFactor: rttRiseFactor,
    minSendRatio: minSendRatio,
    rttRiseSlack: rttRiseSlack,
    idleSendBps: idleSendBps,
    callWindow: callWindow,
    maxSignalRtt: maxSignalRtt,
    earlyTrigger: earlyTrigger ?? this.earlyTrigger,
    earlyWindow: earlyWindow,
    earlyMinRtt: earlyMinRtt,
    earlyRttFactor: earlyRttFactor,
    earlySamples: earlySamples,
  );
}

/// One reading of the publisher connection for the camera.
@immutable
class GravixPublishStallSample {
  const GravixPublishStallSample({this.availBps, this.rtt, this.maxLoss, this.sentBytes, required this.wantedBps});

  /// The selected candidate pair's `availableOutgoingBitrate` (bps); null: unknown.
  final double? availBps;

  /// The selected candidate pair's `currentRoundTripTime`; null: unknown.
  final Duration? rtt;

  /// The highest `remote-inbound-rtp` fractionLost over video layers that sent since the last sample.
  final double? maxLoss;

  /// The sum of `bytesSent` over the video `outbound-rtp` layers (a running
  /// total; the watch turns two samples into a send rate); null: unknown.
  final num? sentBytes;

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
/// [linkChecks] false (the 0.12.5 link gate is on): this sample's RTT and loss
/// are not judged here but over the whole window ([gravixPublishStallLinkVerdict]).
@internal
String? gravixPublishStallVeto(
  GravixPublishStallSample s,
  Duration? signalRtt,
  GravixPublishStallConfig cfg, {
  bool linkChecks = true,
}) {
  final avail = s.availBps, rtt = s.rtt;
  if (avail == null || rtt == null) return 'unknown estimate or rtt';
  if (s.wantedBps < cfg.minWantedBps) return 'encodings want ${s.wantedBps} bps only';
  if (avail >= cfg.lowAvailBps) return 'estimate ok';
  if (linkChecks && rtt > cfg.maxRtt) return 'media rtt ${rtt.inMilliseconds} ms: slow path';
  if (linkChecks && (s.maxLoss ?? 0) > cfg.maxLoss) return 'loss ${s.maxLoss}: lossy path';
  if (signalRtt != null && signalRtt > cfg.maxSignalRtt) {
    return 'signal rtt ${signalRtt.inMilliseconds} ms: the link is slow';
  }
  return null;
}

/// One sample of a low window, as the link gate sees it.
typedef GravixPublishStallWindowEntry = ({GravixPublishStallSample sample, double? sendBps});

/// The link gate's verdict on a low window.
@immutable
class GravixPublishStallLinkVerdict {
  const GravixPublishStallLinkVerdict(this.cause, this.reason);

  /// `clean-link`, `lossy-link` (loss, a high RTT or a rising RTT: the link is
  /// narrow or congested) or `encoder-limited` (the camera sends far less than
  /// the estimate allows).
  final String cause;
  final String reason;

  bool get clean => cause == 'clean-link';
}

double? _median(Iterable<double> values) {
  final v = values.toList()..sort();
  if (v.isEmpty) return null;
  final mid = v.length ~/ 2;
  return v.length.isOdd ? v[mid] : (v[mid - 1] + v[mid]) / 2;
}

/// The 0.12.5 link gate: whether the low window [w] (oldest first) is a clean
/// link, where a new connection can help. All must hold:
///  - the median `fractionLost` is at most [GravixPublishStallConfig.maxLoss];
///  - the median RTT is at most [GravixPublishStallConfig.maxRtt] and the last
///    RTT at most max([GravixPublishStallConfig.rttRiseFactor] x the lowest,
///    the lowest + [GravixPublishStallConfig.rttRiseSlack]);
///  - no single sample above either limit (the 0.12.4 per-sample checks, kept);
///  - the median send rate reaches [GravixPublishStallConfig.minSendRatio] of
///    the median estimate, unless it is also below
///    [GravixPublishStallConfig.idleSendBps] (an idle encoder: passes).
/// A value the stats do not carry passes its check (missing = clean), so a
/// platform without a field acts as 0.12.4 did, on the new cap.
@internal
GravixPublishStallLinkVerdict gravixPublishStallLinkVerdict(
  List<GravixPublishStallWindowEntry> w,
  GravixPublishStallConfig cfg,
) {
  final loss = _median(w.map((e) => e.sample.maxLoss).nonNulls);
  final rtts = w.map((e) => e.sample.rtt?.inMicroseconds.toDouble()).nonNulls.toList();
  final rttMed = _median(rtts);
  final send = _median(w.map((e) => e.sendBps).nonNulls);
  final avail = _median(w.map((e) => e.sample.availBps).nonNulls);
  String ms(double us) => '${(us / 1000).round()} ms';
  final seen =
      'loss median ${loss?.toStringAsFixed(3) ?? '?'}, rtt median ${rttMed == null ? '?' : ms(rttMed)}, '
      'send ${send == null ? '?' : '${(send / 1000).round()} kbps'} of '
      '${avail == null ? '?' : '${(avail / 1000).round()} kbps'}';
  if (loss != null && loss > cfg.maxLoss) {
    return GravixPublishStallLinkVerdict('lossy-link', 'loss median ${loss.toStringAsFixed(3)} > ${cfg.maxLoss}');
  }
  if (rttMed != null && rttMed > cfg.maxRtt.inMicroseconds) {
    return GravixPublishStallLinkVerdict(
      'lossy-link',
      'rtt median ${ms(rttMed)} > ${cfg.maxRtt.inMilliseconds} ms: slow path',
    );
  }
  // the 0.12.4 per-sample limits stay on top of the medians: one bad sample fails the window
  final worstLoss = w.map((e) => e.sample.maxLoss).nonNulls.fold<double>(0, math.max);
  if (worstLoss > cfg.maxLoss) {
    return GravixPublishStallLinkVerdict(
      'lossy-link',
      'loss ${worstLoss.toStringAsFixed(3)} > ${cfg.maxLoss} in one sample',
    );
  }
  if (rtts.isNotEmpty && rtts.reduce(math.max) > cfg.maxRtt.inMicroseconds) {
    return GravixPublishStallLinkVerdict(
      'lossy-link',
      'rtt ${ms(rtts.reduce(math.max))} > ${cfg.maxRtt.inMilliseconds} ms in one sample: slow path',
    );
  }
  if (rtts.isNotEmpty) {
    final low = rtts.reduce(math.min), last = rtts.last;
    final limit = math.max(low * cfg.rttRiseFactor, low + cfg.rttRiseSlack.inMicroseconds);
    if (last > limit) {
      return GravixPublishStallLinkVerdict(
        'lossy-link',
        'rtt rising: last ${ms(last)} > ${ms(limit)} (max of ${cfg.rttRiseFactor} x the window minimum ${ms(low)} '
            'and +${cfg.rttRiseSlack.inMilliseconds} ms)',
      );
    }
  }
  var ratio = 'ratio=${send == null || avail == null || avail <= 0 ? '?' : (send / avail).toStringAsFixed(2)}';
  if (send != null && avail != null && send < avail * cfg.minSendRatio) {
    if (send < cfg.idleSendBps) {
      // an idle or static scene sends little on any link: not evidence against the flow
      ratio = 'ratio=idle';
    } else {
      return GravixPublishStallLinkVerdict(
        'encoder-limited',
        'send rate ${(send / 1000).round()} kbps < ${cfg.minSendRatio} x the estimate ${(avail / 1000).round()} kbps: '
            'the encoder is the limiter',
      );
    }
  }
  return GravixPublishStallLinkVerdict('clean-link', '$seen, $ratio');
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
  num? sentBytes;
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
        if (b is num) sentBytes = (sentBytes ?? 0) + b;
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
    sentBytes: sentBytes,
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

  /// 0.12.5: the estimate stayed low after the call's one full reconnect, so the
  /// link itself is narrow. Nothing reconnects for a stall in this call again.
  bool narrow = false;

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

  /// 0.12.5: the estimate is still low after the call's full reconnect; the
  /// link is marked narrow ([GravixPublishStallBudget.narrow]).
  narrow,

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
      'link gate ${cfg.linkGate ? 'on' : 'off (0.12.4)'}, early trigger ${cfg.earlyTrigger ? 'on' : 'off'})',
    );
    final gate = cfg.linkGate;
    if (gate && budget.narrow) {
      return _end(
        GravixPublishStallEnd.capped,
        'the link was marked narrow in this call: no reconnect',
        cause: 'narrow-link',
      );
    }
    // 0.12.5: the republish after the last reconnect is watched on, to tell a cured flow from a narrow link
    if (budget.recoveries >= cfg.maxRecoveries && !gate) {
      return _end(GravixPublishStallEnd.capped, 'no reconnects left', cause: 'cap-reached');
    }
    var count = 0, earlyCount = 0;
    final prev = <String, num>{};
    final window = <GravixPublishStallWindowEntry>[];
    num? lastBytes;
    DateTime? lastBytesAt;
    await _sleep(cfg.earlyTrigger ? cfg.interval : cfg.grace);
    while (elapsed() < cfg.watch) {
      if (_stopped) return _end(GravixPublishStallEnd.stopped, 'stopped', cause: 'stopped');
      if (!enabled()) {
        return _end(GravixPublishStallEnd.stopped, 'switched off (publishStallRecovery false)', cause: 'switched-off');
      }
      final capped = budget.recoveries >= cfg.maxRecoveries;
      if (capped && !gate) return _end(GravixPublishStallEnd.capped, 'no reconnects left', cause: 'cap-reached');
      if (budget.sinceFirstPublish >= cfg.callWindow) {
        return _end(
          GravixPublishStallEnd.callWindowOver,
          'call window over (${cfg.callWindow.inSeconds} s since the first camera publish)',
          cause: 'call-window',
        );
      }
      final why = blocked();
      if (why != null) {
        if (count > 0 || earlyCount > 0) _log('reset: $why');
        count = earlyCount = 0;
        window.clear();
        lastBytes = lastBytesAt = null;
        await _sleep(cfg.interval);
        continue;
      }
      final GravixPublishStallSample s;
      try {
        s = await read(prev);
      } catch (e) {
        return _end(GravixPublishStallEnd.readFailed, 'stats read failed: $e', cause: 'stats-read-failed');
      }
      // the camera's send rate since the previous sample, on this watch's clock (null: unknown)
      final readAt = _now();
      final bytes = s.sentBytes;
      double? sendBps;
      if (bytes != null && lastBytes != null && lastBytesAt != null && bytes >= lastBytes) {
        final us = readAt.difference(lastBytesAt).inMicroseconds;
        if (us > 0) sendBps = (bytes - lastBytes) * 8 * 1000000 / us;
      }
      lastBytes = bytes;
      lastBytesAt = bytes == null ? null : readAt;
      if (_stopped) return _end(GravixPublishStallEnd.stopped, 'stopped', cause: 'stopped');
      // The stats read can span a leave, a reconnect or a mute: check again before the
      // sample counts (Fable review 2026-12-05: no full reconnect requested mid-leave).
      if (!enabled()) {
        return _end(GravixPublishStallEnd.stopped, 'switched off (publishStallRecovery false)', cause: 'switched-off');
      }
      final whyAfter = blocked();
      if (whyAfter != null) {
        if (_stopped) return _end(GravixPublishStallEnd.stopped, 'stopped', cause: 'stopped');
        if (count > 0 || earlyCount > 0) _log('reset: $whyAfter');
        count = earlyCount = 0;
        window.clear();
        lastBytes = lastBytesAt = null;
        await _sleep(cfg.interval);
        continue;
      }
      final sig = signalRtt();
      final t = elapsed();
      if (capped) {
        // The call's reconnects are used (link gate on). Still low: the link is narrow, not the flow.
        final low =
            t >= cfg.grace && s.availBps != null && s.availBps! < cfg.lowAvailBps && s.wantedBps >= cfg.minWantedBps;
        if (low) {
          count++;
          _log('still low after the reconnect: $s ($count/${cfg.samplesToAct})');
          if (count >= cfg.samplesToAct) {
            budget.narrow = true;
            return _end(
              GravixPublishStallEnd.narrow,
              'estimate ${(s.availBps! / 1000).round()} kbps < ${cfg.lowAvailBps ~/ 1000} kbps for $count samples '
              'after full reconnect ${budget.recoveries}/${cfg.maxRecoveries}: the link is narrow, '
              'no more reconnects in this call',
              cause: 'narrow-link',
            );
          }
        } else {
          if (count > 0) _log('clear: not low now ($s) cause=estimate-ok');
          count = 0;
        }
        await _sleep(cfg.interval);
        continue;
      }
      String? act;
      var cause = 'stuck-estimate';
      if (cfg.earlyTrigger && t <= cfg.earlyWindow) {
        if (gravixPublishStallEarly(s, sig, cfg)) {
          earlyCount++;
          _log('early: $s signalRtt=${sig?.inMilliseconds ?? '?'}ms ($earlyCount/${cfg.earlySamples})');
          if (earlyCount >= cfg.earlySamples) {
            act =
                'early: media rtt ${s.rtt?.inMilliseconds} ms vs signal rtt ${sig?.inMilliseconds} ms '
                'for $earlyCount samples within ${cfg.earlyWindow.inSeconds} s of the publish';
            cause = 'early-rtt';
          }
        } else {
          earlyCount = 0;
        }
      }
      if (act == null && t >= cfg.grace) {
        final veto = gravixPublishStallVeto(s, sig, cfg, linkChecks: !gate);
        if (veto == null) {
          count++;
          window.add((sample: s, sendBps: sendBps));
          _log(
            'stalled: $s send=${sendBps == null ? '?' : '${(sendBps / 1000).round()}kbps'} '
            'signalRtt=${sig?.inMilliseconds ?? '?'}ms ($count/${cfg.samplesToAct})',
          );
          if (count >= cfg.samplesToAct) {
            final verdict = gate ? gravixPublishStallLinkVerdict(window, cfg) : null;
            if (verdict != null && !verdict.clean) {
              // a narrow or congested link (or an idle encoder): a new connection would not help
              _log(
                'skip: no reconnect, estimate low for $count samples but ${verdict.reason} '
                'cause=${verdict.cause}; watching on',
              );
              count = 0;
              window.clear();
            } else {
              if (verdict != null) _log('link gate: clean (${verdict.reason}) cause=clean-link');
              act =
                  'estimate ${((s.availBps ?? 0) / 1000).round()} kbps < ${cfg.lowAvailBps ~/ 1000} kbps on a clean path '
                  '(rtt ${s.rtt?.inMilliseconds} ms) for $count samples';
            }
          }
        } else {
          if (count > 0) _log('clear: $veto ($s)');
          count = 0;
          window.clear();
        }
      }
      if (act != null) {
        final n = budget.recoveries + 1;
        if (reconnect('publish stall $n/${cfg.maxRecoveries}: $act')) {
          budget.recoveries = n;
          return _end(
            GravixPublishStallEnd.reconnected,
            'full reconnect $n/${cfg.maxRecoveries} requested ($act)',
            cause: cause,
          );
        }
        _log(
          'full reconnect not accepted now (a reconnect runs or the session is not connected); watching on '
          'cause=not-accepted',
        );
        count = earlyCount = 0;
        window.clear();
      }
      await _sleep(cfg.interval);
    }
    return _end(
      GravixPublishStallEnd.windowOver,
      budget.recoveries >= cfg.maxRecoveries
          ? 'watch window over (${cfg.watch.inSeconds} s), the estimate is not low after the reconnect'
          : 'watch window over (${cfg.watch.inSeconds} s), no stall',
      cause: 'no-stall',
    );
  }

  GravixPublishStallEnd _end(GravixPublishStallEnd end, String why, {required String cause}) {
    _log('stop: ${end.name}: $why cause=$cause');
    return end;
  }
}

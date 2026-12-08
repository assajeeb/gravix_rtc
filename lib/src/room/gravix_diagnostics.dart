// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// Developer diagnostics (RN `useGravixDiagnostics`): one snapshot every 2 s of
// what the call is really doing, plus plain-language warnings, so a developer
// can see why video is soft, slow or frozen: camera / beauty output fps,
// encoder hardware or software, CPU or bandwidth limit, packet loss, round
// trip, what this device receives, and the recent errors.
//
// Off unless used: stats are read only while listened to (a
// GravixDiagnosticsOverlay on screen, or an app listener) and connected.
// Nothing in a snapshot names a server address.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../connect/gravix_join_timeline.dart' show GravixStat, gravixSelectedPairRttMs;
import '../gravix_log.dart';

@immutable
class GravixOutboundVideoLayer {
  const GravixOutboundVideoLayer({
    required this.rid,
    this.width,
    this.height,
    this.fps,
    this.kbps,
    this.qualityLimitation,
    this.encoder,
    this.hardware,
    this.lossPct,
    this.nacks,
    this.keyframeRequests,
  });

  /// Simulcast layer id (q / h / f), or '' for a single layer.
  final String rid;
  final int? width, height;
  final double? fps;
  final int? kbps;

  /// 'none' | 'cpu' | 'bandwidth' | 'other'.
  final String? qualityLimitation;

  /// e.g. 'MediaCodec' / 'c2.unisoc.avc.encoder' (hardware) or 'libvpx' (software).
  final String? encoder;

  /// true = a hardware encoder (when the platform reports it).
  final bool? hardware;

  /// Upload loss the server reports for this layer, %.
  final double? lossPct;
  final int? nacks, keyframeRequests;

  Map<String, Object?> toJson() => {
    'rid': rid,
    'width': width,
    'height': height,
    'fps': fps,
    'kbps': kbps,
    'qualityLimitation': qualityLimitation,
    'encoder': encoder,
    'hardware': hardware,
    'lossPct': lossPct,
    'nacks': nacks,
    'keyframeRequests': keyframeRequests,
  };
}

@immutable
class GravixInboundVideo {
  const GravixInboundVideo({
    this.participant,
    this.width,
    this.height,
    this.fps,
    this.kbps,
    this.lossPct,
    this.framesDropped,
    this.freezes,
    this.freezesNew,
    this.droppedPct,
    this.decoder,
  });
  final String? participant;
  final int? width, height;
  final double? fps;
  final int? kbps;
  final double? lossPct;
  final int? framesDropped, freezes;

  /// Freezes since the previous sample (null on a track's first sample).
  final int? freezesNew;

  /// Share of frames dropped since the previous sample, % (null on the first
  /// sample or with fewer than 30 frames).
  final int? droppedPct;
  final String? decoder;

  Map<String, Object?> toJson() => {
    'participant': participant,
    'width': width,
    'height': height,
    'fps': fps,
    'kbps': kbps,
    'lossPct': lossPct,
    'framesDropped': framesDropped,
    'freezes': freezes,
    'freezesNew': freezesNew,
    'droppedPct': droppedPct,
    'decoder': decoder,
  };
}

@immutable
class GravixInboundAudio {
  const GravixInboundAudio({this.participant, this.lossPct, this.concealedPct, this.jitterMs});
  final String? participant;
  final double? lossPct;

  /// Share of played audio that was concealed (made up for lost packets), %.
  final double? concealedPct;
  final int? jitterMs;

  Map<String, Object?> toJson() => {
    'participant': participant,
    'lossPct': lossPct,
    'concealedPct': concealedPct,
    'jitterMs': jitterMs,
  };
}

@immutable
class GravixDiagnosticsError {
  const GravixDiagnosticsError(this.at, this.message);
  final DateTime at;
  final String message;
}

@immutable
class GravixDiagnosticsSnapshot {
  const GravixDiagnosticsSnapshot({
    required this.at,
    this.rttMs,
    this.transport,
    this.availableUplinkKbps,
    this.cameraWidth,
    this.cameraHeight,
    this.cameraFps,
    this.videoCodec,
    this.videoLayers = const [],
    this.audioOutKbps,
    this.audioOutLossPct,
    this.inboundVideo = const [],
    this.inboundAudio = const [],
    this.warnings = const [],
    this.errors = const [],
  });

  final DateTime at;

  /// Round trip to the Gravix server, ms.
  final int? rttMs;

  /// 'udp' | 'tcp' | 'relay' (TURN) for the selected path.
  final String? transport;
  final int? availableUplinkKbps;

  /// The camera (or beauty effect output) as it reaches the encoder.
  final int? cameraWidth, cameraHeight;
  final double? cameraFps;

  /// 'video/H264', 'video/VP8', ...
  final String? videoCodec;

  /// Largest first.
  final List<GravixOutboundVideoLayer> videoLayers;
  final int? audioOutKbps;
  final double? audioOutLossPct;
  final List<GravixInboundVideo> inboundVideo;
  final List<GravixInboundAudio> inboundAudio;

  /// Plain-language findings.
  final List<String> warnings;

  /// Recent errors and disconnects (newest last), at most 20.
  final List<GravixDiagnosticsError> errors;

  Map<String, Object?> toJson() => {
    'at': at.toIso8601String(),
    'rttMs': rttMs,
    'transport': transport,
    'availableUplinkKbps': availableUplinkKbps,
    'camera': {'width': cameraWidth, 'height': cameraHeight, 'fps': cameraFps},
    'videoCodec': videoCodec,
    'videoLayers': [for (final l in videoLayers) l.toJson()],
    'audioOut': {'kbps': audioOutKbps, 'lossPct': audioOutLossPct},
    'inboundVideo': [for (final v in inboundVideo) v.toJson()],
    'inboundAudio': [for (final a in inboundAudio) a.toJson()],
    'warnings': warnings,
    'errors': [
      for (final e in errors) {'at': e.at.toIso8601String(), 'message': e.message},
    ],
  };

  /// One line for logs (no server address).
  String toLine() {
    final top = videoLayers.isEmpty ? null : videoLayers.first;
    String q(Object? v) => v?.toString() ?? '?';
    final parts = <String>[
      'rtt=${q(rttMs)}ms',
      'path=${q(transport)}',
      if (cameraWidth != null) 'cam=${cameraWidth}x$cameraHeight@${q(cameraFps)}',
      if (top != null)
        'send=${q(videoCodec)} ${top.width}x${top.height}@${q(top.fps)} ${q(top.kbps)}kbps '
            'enc=${q(top.encoder)}${top.hardware == null ? '' : (top.hardware! ? '(hw)' : '(sw)')} '
            'limit=${q(top.qualityLimitation)} loss=${q(top.lossPct)}%',
      if (audioOutKbps != null || audioOutLossPct != null) 'mic=${q(audioOutKbps)}kbps loss=${q(audioOutLossPct)}%',
      for (final v in inboundVideo)
        'recv[${q(v.participant)}]=${v.width}x${v.height}@${q(v.fps)} loss=${q(v.lossPct)}%${(v.freezesNew ?? 0) == 0 ? '' : ' freeze+${v.freezesNew}'}${v.droppedPct == null ? '' : ' drop=${v.droppedPct}%'}',
    ];
    return '[GravixDiag] ${parts.join(' ')}${warnings.isEmpty ? '' : ' | ${warnings.length} warning(s)'}';
  }
}

/// Removes server addresses from a message before it is kept or shown: URLs,
/// IP addresses and host names become placeholders.
String gravixRedact(String message) => message
    .replaceAll(RegExp(r'''\b[a-z][a-z0-9+.-]*://[^\s'"<>)]+''', caseSensitive: false), '<url>')
    .replaceAll(RegExp(r'\b\d{1,3}(?:\.\d{1,3}){3}(?::\d+)?\b'), '<ip>')
    .replaceAll(RegExp(r'\[?[0-9a-f]{1,4}(?::[0-9a-f]{0,4}){2,7}\]?', caseSensitive: false), '<ip>')
    .replaceAll(
      RegExp(r'\b(?:[a-z0-9-]+\.)+(?:com|net|org|io|dev|app|cloud|co|xyz|in|bd|sg)\b(?::\d+)?', caseSensitive: false),
      '<host>',
    );

/// Byte counters kept between samples (for kbps).
typedef GravixDiagnosticsMemory = Map<String, ({double bytes, int atMs})>;

double? _num(Object? v) {
  if (v is num) return v.toDouble().isFinite ? v.toDouble() : null;
  if (v is String) return double.tryParse(v);
  return null;
}

int? _int(Object? v) => _num(v)?.round();
double? _r1(double? v) => v == null ? null : (v * 10).round() / 10;
bool _yes(Object? v) => v == true || v == 'true';
String? _str(Object? v) => v is String && v.isNotEmpty ? v : null;

/// Per-sample delta of a cumulative counter, kept in [mem] (the byte slot
/// holds the counter). Null on the first sample or after a counter reset.
double? _delta(GravixDiagnosticsMemory mem, String key, double? value, int nowMs) {
  if (value == null) return null;
  final prev = mem[key];
  mem[key] = (bytes: value, atMs: nowMs);
  if (prev == null || value < prev.bytes) return null;
  return value - prev.bytes;
}

int? _kbps(GravixStat r, String field, GravixDiagnosticsMemory mem, int nowMs) {
  final bytes = _num(r.values[field]);
  if (bytes == null) return null;
  final key = '$field:${r.id}';
  final prev = mem[key];
  mem[key] = (bytes: bytes, atMs: nowMs);
  if (prev == null || nowMs <= prev.atMs || bytes < prev.bytes) return null;
  return ((bytes - prev.bytes) * 8 / (nowMs - prev.atMs)).round();
}

double? _lossPct(double? lost, double? received) {
  if (lost == null || received == null) return null;
  final total = lost + received;
  return total > 0 ? _r1(math.max(0, lost) / total * 100) : null;
}

bool? _isHardware(String? name, Object? power) {
  if (power == true || power == 'true') return true;
  if (power == false || power == 'false') return false;
  if (name == null) return null;
  final n = name.toLowerCase();
  if (n.contains('libvpx') || n.contains('openh264') || n.contains('libaom')) return false;
  if (n.contains('mediacodec') || n.contains('videotoolbox') || RegExp(r'^(c2|omx)\.').hasMatch(n)) return true;
  return null;
}

/// Builds a snapshot from the publisher's and the subscriber's stats. Pure
/// except for the byte counters kept in [mem].
GravixDiagnosticsSnapshot gravixDiagnosticsFrom(
  List<GravixStat> publisher,
  List<GravixStat> subscriber,
  GravixDiagnosticsMemory mem,
  DateTime now, {
  Map<String, String> trackOwners = const {},
  List<GravixDiagnosticsError> errors = const [],
}) {
  final nowMs = now.millisecondsSinceEpoch;
  final pub = {for (final s in publisher) s.id: s};
  final sub = {for (final s in subscriber) s.id: s};

  ({double? rtt, GravixStat? pair, String? transport}) pathOf(Map<String, GravixStat> all) {
    final rtt = gravixSelectedPairRttMs(all.values);
    GravixStat? pair;
    for (final r in all.values) {
      if (r.type == 'transport') {
        final id = _str(r.values['selectedCandidatePairId']);
        if (id != null) pair = all[id];
      }
    }
    pair ??= all.values
        .where((r) => r.type == 'candidate-pair' && _yes(r.values['nominated']) && r.values['state'] == 'succeeded')
        .firstOrNull;
    final local = pair == null ? null : all[_str(pair.values['localCandidateId'])];
    final transport = local == null
        ? null
        : (local.values['candidateType'] == 'relay' ? 'relay' : _str(local.values['protocol']));
    return (rtt: rtt, pair: pair, transport: transport);
  }

  final p = pathOf(pub);
  final s = pathOf(sub);
  final avail = _num(p.pair?.values['availableOutgoingBitrate']);

  final remoteInbound = <String, GravixStat>{
    for (final r in pub.values)
      if (r.type == 'remote-inbound-rtp' && _str(r.values['localId']) != null) _str(r.values['localId'])!: r,
  };

  int? camW, camH;
  double? camFps;
  String? codec;
  final layers = <GravixOutboundVideoLayer>[];
  int? audioKbps;
  double? audioLoss;
  for (final r in pub.values) {
    final kind = r.values['kind'] ?? r.values['mediaType'];
    if (r.type == 'media-source' && kind == 'video') {
      camW = _int(r.values['width']);
      camH = _int(r.values['height']);
      camFps = _r1(_num(r.values['framesPerSecond']));
    } else if (r.type == 'outbound-rtp' && kind == 'video') {
      final ri = remoteInbound[r.id];
      final c = pub[_str(r.values['codecId']) ?? ''];
      if (codec == null && c != null && r.values['active'] != false) codec = _str(c.values['mimeType']);
      final enc = _str(r.values['encoderImplementation']);
      final fl = _num(ri?.values['fractionLost']);
      layers.add(
        GravixOutboundVideoLayer(
          rid: _str(r.values['rid']) ?? '',
          width: _int(r.values['frameWidth']),
          height: _int(r.values['frameHeight']),
          fps: _r1(_num(r.values['framesPerSecond'])),
          kbps: _kbps(r, 'bytesSent', mem, nowMs),
          qualityLimitation: _str(r.values['qualityLimitationReason']),
          encoder: enc,
          hardware: _isHardware(enc, r.values['powerEfficientEncoder']),
          lossPct: fl == null ? null : _r1(fl * 100),
          nacks: _int(r.values['nackCount']),
          keyframeRequests: _int(r.values['pliCount']),
        ),
      );
    } else if (r.type == 'outbound-rtp' && kind == 'audio') {
      final fl = _num(remoteInbound[r.id]?.values['fractionLost']);
      audioKbps = _kbps(r, 'bytesSent', mem, nowMs);
      audioLoss = fl == null ? null : _r1(fl * 100);
    }
  }
  layers.sort((a, b) => (b.width ?? 0).compareTo(a.width ?? 0));

  final inV = <GravixInboundVideo>[];
  final inA = <GravixInboundAudio>[];
  // Received media is on the subscriber connection, or on the one connection of
  // a single-peer-connection session: read both.
  final inbound = <String, GravixStat>{
    for (final r in [...pub.values, ...sub.values])
      if (r.type == 'inbound-rtp') r.id: r,
  };
  for (final r in inbound.values) {
    final kind = r.values['kind'] ?? r.values['mediaType'];
    final owner = trackOwners[_str(r.values['trackIdentifier']) ?? ''];
    final loss = _lossPct(_num(r.values['packetsLost']), _num(r.values['packetsReceived']));
    if (kind == 'video') {
      final tk = _str(r.values['trackIdentifier']) ?? r.id;
      final dFreeze = _delta(mem, 'inv:freeze:$tk', _num(r.values['freezeCount']), nowMs);
      final dropped = _num(r.values['framesDropped']);
      final dDropped = _delta(mem, 'inv:dropped:$tk', dropped, nowMs);
      final recv = _num(r.values['framesReceived']);
      final dRecv = _delta(
        mem,
        'inv:recv:$tk',
        recv ?? (_num(r.values['framesDecoded']) == null ? null : _num(r.values['framesDecoded'])! + (dropped ?? 0)),
        nowMs,
      );
      inV.add(
        GravixInboundVideo(
          participant: owner,
          width: _int(r.values['frameWidth']),
          height: _int(r.values['frameHeight']),
          fps: _r1(_num(r.values['framesPerSecond'])),
          kbps: _kbps(r, 'bytesReceived', mem, nowMs),
          lossPct: loss,
          framesDropped: _int(r.values['framesDropped']),
          freezes: _int(r.values['freezeCount']),
          freezesNew: dFreeze?.round(),
          droppedPct: dDropped != null && dRecv != null && dRecv >= 30 ? (100 * dDropped / dRecv).round() : null,
          decoder: _str(r.values['decoderImplementation']),
        ),
      );
    } else if (kind == 'audio') {
      final concealed = _num(r.values['concealedSamples']);
      final total = _num(r.values['totalSamplesReceived']);
      final jitter = _num(r.values['jitter']);
      inA.add(
        GravixInboundAudio(
          participant: owner,
          lossPct: loss,
          concealedPct: concealed != null && total != null && total > 0 ? _r1(concealed / total * 100) : null,
          jitterMs: jitter == null ? null : (jitter * 1000).round(),
        ),
      );
    }
  }

  final rtt = p.rtt ?? s.rtt;
  final base = GravixDiagnosticsSnapshot(
    at: now,
    rttMs: rtt?.round(),
    transport: p.transport ?? s.transport,
    availableUplinkKbps: avail == null ? null : (avail / 1000).round(),
    cameraWidth: camW,
    cameraHeight: camH,
    cameraFps: camFps,
    videoCodec: codec,
    videoLayers: layers,
    audioOutKbps: audioKbps,
    audioOutLossPct: audioLoss,
    inboundVideo: inV,
    inboundAudio: inA,
    errors: List.unmodifiable(errors),
  );
  return GravixDiagnosticsSnapshot(
    at: base.at,
    rttMs: base.rttMs,
    transport: base.transport,
    availableUplinkKbps: base.availableUplinkKbps,
    cameraWidth: camW,
    cameraHeight: camH,
    cameraFps: camFps,
    videoCodec: codec,
    videoLayers: layers,
    audioOutKbps: audioKbps,
    audioOutLossPct: audioLoss,
    inboundVideo: inV,
    inboundAudio: inA,
    warnings: gravixDiagnosticWarnings(base),
    errors: base.errors,
  );
}

String _n(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();

/// The plain-language checks (same wording as the RN SDK).
List<String> gravixDiagnosticWarnings(GravixDiagnosticsSnapshot s) {
  final w = <String>[];
  final top = s.videoLayers.isEmpty ? null : s.videoLayers.first;
  final sending = s.videoLayers.where((l) => (l.fps ?? 0) > 0).toList();
  if (top?.qualityLimitation == 'cpu') {
    w.add(
      'Video is CPU-limited: the phone cannot encode (or run the beauty filter) fast enough. '
      "Try H.264 (hardware), a lower resolution or fps, or a lighter beauty look.",
    );
  }
  if (top != null && top.hardware == false && (s.videoCodec?.toUpperCase().contains('VP8') ?? false)) {
    w.add(
      'The video encoder is software (${top.encoder ?? 'VP8'}). On low-end phones this limits resolution '
      "and fps; videoCodec 'h264' uses the hardware encoder.",
    );
  }
  if (top?.qualityLimitation == 'bandwidth') {
    w.add('Video is bandwidth-limited: the uplink cannot carry the target bitrate.');
  }
  final camFps = s.cameraFps;
  if (camFps != null && camFps > 0 && camFps < 15) {
    w.add(
      'The camera / beauty output runs at only ${_n(camFps)} fps (before the encoder). '
      'A heavy beauty look or a dark scene (long exposure) does this.',
    );
  }
  final topFps = sending.isEmpty ? null : sending.first.fps;
  if (camFps != null && camFps > 0 && topFps != null && topFps < camFps * 0.6) {
    w.add(
      'The encoder sends ${_n(topFps)} fps of the ${_n(camFps)} fps it gets: frames are dropped before sending (CPU or bandwidth).',
    );
  }
  final vLoss = s.videoLayers.fold<double>(0, (m, l) => math.max(m, l.lossPct ?? 0));
  if (vLoss >= 5) w.add('Upload packet loss is high: ${_n(vLoss)}% (video).');
  if ((s.audioOutLossPct ?? 0) >= 5) w.add('Upload packet loss is high: ${_n(s.audioOutLossPct!)}% (audio).');
  if (s.rttMs != null && s.rttMs! >= 300) {
    w.add('High round trip to the server: ${s.rttMs} ms (weak or congested network).');
  }
  if (s.transport == 'tcp' || s.transport == 'relay') {
    w.add(
      'Media runs over ${s.transport == 'tcp' ? 'TCP' : 'TURN relay'} (UDP blocked or failing): expect more delay.',
    );
  }
  for (final v in s.inboundVideo) {
    final who = v.participant == null ? '' : ' from ${v.participant}';
    if ((v.lossPct ?? 0) >= 5) w.add('Download packet loss$who: ${_n(v.lossPct!)}% (video).');
    if (v.fps != null && v.fps! > 0 && v.fps! < 12) w.add('Received video$who plays at ${_n(v.fps!)} fps.');
    final n = v.freezesNew ?? 0;
    if (n >= 1) w.add('Received video$who froze $n time${n == 1 ? '' : 's'} since the last check (lost packets or a slow decoder).');
    final p = v.droppedPct ?? 0;
    if (p >= 10) w.add('Received video$who: $p% of frames were dropped before display (the decoder or rendering is too slow).');
  }
  for (final a in s.inboundAudio) {
    final who = a.participant == null ? '' : ' from ${a.participant}';
    if ((a.concealedPct ?? 0) >= 5) {
      w.add('Received audio$who: ${_n(a.concealedPct!)}% was concealed (lost or late packets).');
    }
  }
  return w;
}

/// The stats a [GravixDiagnostics] reads: publisher and subscriber reports,
/// and which remote participant owns each track id.
typedef GravixDiagnosticsRead =
    Future<({List<GravixStat> publisher, List<GravixStat> subscriber, Map<String, String> owners})> Function();

/// A room's diagnostics: a [GravixDiagnosticsSnapshot] every [interval] while
/// listened to and connected (null before). Errors are collected always.
class GravixDiagnostics extends ChangeNotifier implements ValueListenable<GravixDiagnosticsSnapshot?> {
  GravixDiagnostics(this._read, {required ValueListenable<bool> connected, this.interval = const Duration(seconds: 2)})
    : _connected = connected;

  final GravixDiagnosticsRead _read;
  final ValueListenable<bool> _connected;
  final Duration interval;

  /// Also print [GravixDiagnosticsSnapshot.toLine] (and each new warning).
  /// Printed only when [GravixLog.level] allows info (off in a release build
  /// unless the app raised it).
  bool log = false;

  bool get _logging => log && GravixLog.allows(GravixLogLevel.info);

  final GravixDiagnosticsMemory _mem = {};
  final List<GravixDiagnosticsError> _errors = [];
  GravixDiagnosticsSnapshot? _value;
  Timer? _timer;
  bool _reading = false;
  bool _watching = false;
  bool _disposed = false;
  Set<String> _lastWarnings = {};

  @override
  GravixDiagnosticsSnapshot? get value => _value;

  /// Adds an error (the SDK reports disconnects and failed republishes; an
  /// app can add its own, e.g. a beauty filter failure).
  void reportError(String message) {
    if (_disposed) return;
    message = gravixRedact(message);
    _errors.add(GravixDiagnosticsError(DateTime.now(), message));
    if (_errors.length > 20) _errors.removeAt(0);
    if (_logging) gravixDebugPrint('[GravixDiag] error: $message');
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (!_watching) {
      _watching = true;
      _connected.addListener(_sync);
    }
    _sync();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      if (_watching) {
        _watching = false;
        _connected.removeListener(_sync);
      }
      _sync();
    }
  }

  void _sync() {
    if (_disposed) return;
    final on = hasListeners && _connected.value;
    if (on && _timer == null) {
      _timer = Timer.periodic(interval, (_) => unawaited(sample()));
      unawaited(sample());
    } else if (!on && _timer != null) {
      _timer!.cancel();
      _timer = null;
      // the next sample after a pause must not count the whole gap as "since the last check"
      _mem.removeWhere((k, _) => k.startsWith('inv:'));
    }
  }

  /// One snapshot now (also works without listeners). Never throws.
  Future<GravixDiagnosticsSnapshot?> sample() async {
    if (_reading || _disposed) return _value;
    _reading = true;
    try {
      final r = await _read();
      if (_disposed) return _value;
      final snap = gravixDiagnosticsFrom(
        r.publisher,
        r.subscriber,
        _mem,
        DateTime.now(),
        trackOwners: r.owners,
        errors: _errors,
      );
      _value = snap;
      if (_logging) {
        gravixDebugPrint(snap.toLine());
        for (final w in snap.warnings) {
          if (!_lastWarnings.contains(w)) gravixDebugPrint('[GravixDiag] $w');
        }
      }
      _lastWarnings = snap.warnings.toSet();
      notifyListeners();
      return snap;
    } catch (_) {
      return _value;
    } finally {
      _reading = false;
    }
  }

  /// The snapshot as JSON (for a bug report).
  String? toJsonString() => _value == null ? null : jsonEncode(_value!.toJson());

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    if (_watching) _connected.removeListener(_sync);
    _watching = false;
    super.dispose();
  }
}

/// A developer overlay with the live diagnostics, warnings and errors. Not
/// for end users: it shows nothing in a release build unless [enabledInRelease].
class GravixDiagnosticsOverlay extends StatelessWidget {
  const GravixDiagnosticsOverlay({
    super.key,
    required this.diagnostics,
    this.maxHeight = 260,
    this.enabledInRelease = false,
  });

  final GravixDiagnostics diagnostics;
  final double maxHeight;

  /// Show it in a release build too (default false: debug builds only).
  final bool enabledInRelease;

  static String _f(Object? v, [String unit = '']) => v == null ? '?' : '$v$unit';

  @override
  Widget build(BuildContext context) {
    if (kReleaseMode && !enabledInRelease) return const SizedBox.shrink();
    return ValueListenableBuilder<GravixDiagnosticsSnapshot?>(
      valueListenable: diagnostics,
      builder: (context, s, _) {
        const style = TextStyle(color: Color(0xFFFFFFFF), fontSize: 10, fontFamily: 'monospace');
        final rows = <Widget>[];
        if (s == null) {
          rows.add(const Text('diagnostics: waiting for the room…', style: style));
        } else {
          rows.add(
            Text(
              'rtt ${_f(s.rttMs, ' ms')}  path ${_f(s.transport)}  uplink ${_f(s.availableUplinkKbps, ' kbps')}',
              style: style,
            ),
          );
          if (s.cameraWidth != null) {
            rows.add(Text('camera/beauty ${s.cameraWidth}x${s.cameraHeight} @ ${_f(s.cameraFps)} fps', style: style));
          }
          for (final l in s.videoLayers) {
            rows.add(
              Text(
                'send ${l.rid.isEmpty ? 'video' : l.rid} ${s.videoCodec ?? ''} ${_f(l.width)}x${_f(l.height)} @ ${_f(l.fps)} fps '
                '${_f(l.kbps, ' kbps')} ${l.hardware == null ? '' : (l.hardware! ? 'HW' : 'SW')} ${l.encoder ?? ''} '
                'limit ${_f(l.qualityLimitation)} loss ${_f(l.lossPct, '%')}',
                style: style,
              ),
            );
          }
          if (s.audioOutKbps != null || s.audioOutLossPct != null) {
            rows.add(Text('mic ${_f(s.audioOutKbps, ' kbps')} loss ${_f(s.audioOutLossPct, '%')}', style: style));
          }
          for (final v in s.inboundVideo) {
            rows.add(
              Text(
                'recv video ${_f(v.participant)} ${_f(v.width)}x${_f(v.height)} @ ${_f(v.fps)} fps loss ${_f(v.lossPct, '%')} '
                'dropped ${_f(v.framesDropped)} freezes ${_f(v.freezes)}',
                style: style,
              ),
            );
          }
          for (final a in s.inboundAudio) {
            rows.add(
              Text(
                'recv audio ${_f(a.participant)} loss ${_f(a.lossPct, '%')} concealed ${_f(a.concealedPct, '%')} jitter ${_f(a.jitterMs, ' ms')}',
                style: style,
              ),
            );
          }
          for (final w in s.warnings) {
            rows.add(Text('⚠ $w', style: style.copyWith(color: const Color(0xFFF1C40F))));
          }
          final errs = s.errors.length > 5 ? s.errors.sublist(s.errors.length - 5) : s.errors;
          for (final e in errs) {
            rows.add(Text('✖ ${e.message}', style: style.copyWith(color: const Color(0xFFFF6B6B))));
          }
        }
        return Container(
          constraints: BoxConstraints(maxHeight: maxHeight),
          padding: const EdgeInsets.all(6),
          decoration: const BoxDecoration(color: Color(0xB3000000), borderRadius: BorderRadius.all(Radius.circular(6))),
          child: SingleChildScrollView(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: rows),
          ),
        );
      },
    );
  }
}

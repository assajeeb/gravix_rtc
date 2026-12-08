// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:meta/meta.dart' as meta;
import '../gravix_log.dart';

/// The room-data topic the singer's position travels on (0.12.0).
const String kGravixMusicSyncTopic = 'gx.music';

/// Payload version; a receiver ignores versions it does not know.
const int kGravixMusicSyncVersion = 1;

/// A remote singer's track position as this listener hears it (0.12.0).
///
/// [position] is where the song is in the audio this phone plays right now
/// (the singer's reading, moved forward by the time since it arrived, minus
/// this listener's playout delay for the singer's microphone).
@immutable
class GravixRemoteMusicPosition {
  const GravixRemoteMusicPosition({
    required this.participantId,
    required this.position,
    required this.playing,
    required this.playoutDelay,
    this.duration,
    this.trackId,
    this.title,
    this.stopped = false,
  });

  /// The singer's participant identity.
  final String participantId;
  final Duration position;
  final bool playing;
  final Duration? duration;

  /// [GravixMusicOptions.trackId] / [GravixMusicOptions.title] of the singer's track.
  final String? trackId;
  final String? title;

  /// The delay subtracted for this listener (jitter buffer + output).
  final Duration playoutDelay;

  /// The singer stopped (or left, or went silent for [GravixMusicSync.timeout]).
  final bool stopped;

  @override
  bool operator ==(Object other) =>
      other is GravixRemoteMusicPosition &&
      other.participantId == participantId &&
      other.position == position &&
      other.playing == playing &&
      other.duration == duration &&
      other.trackId == trackId &&
      other.title == title &&
      other.playoutDelay == playoutDelay &&
      other.stopped == stopped;

  @override
  int get hashCode => Object.hash(participantId, position, playing, duration, trackId, title, playoutDelay, stopped);

  @override
  String toString() =>
      'GravixRemoteMusicPosition($participantId ${position.inMilliseconds} ms'
      '${playing ? '' : ' paused'}${stopped ? ' stopped' : ''}, delay ${playoutDelay.inMilliseconds} ms)';
}

/// One singer reading, as sent.
@immutable
@meta.internal
class GravixMusicSyncMessage {
  const GravixMusicSyncMessage({
    required this.seq,
    required this.positionMs,
    required this.playing,
    this.durationMs,
    this.trackId,
    this.title,
    this.stopped = false,
  });

  final int seq;
  final int positionMs;
  final bool playing;
  final int? durationMs;
  final String? trackId;
  final String? title;
  final bool stopped;

  List<int> encode() => utf8.encode(
    jsonEncode(<String, Object?>{
      'v': kGravixMusicSyncVersion,
      's': seq,
      'p': positionMs,
      'pl': playing ? 1 : 0,
      if (durationMs != null) 'd': durationMs,
      if (trackId != null) 't': trackId,
      if (title != null) 'n': title,
      if (stopped) 'st': 1,
    }),
  );

  /// Null for anything that is not a known-version sync message.
  static GravixMusicSyncMessage? decode(List<int> data) {
    try {
      final m = jsonDecode(utf8.decode(data));
      if (m is! Map || m['v'] != kGravixMusicSyncVersion) return null;
      final seq = m['s'];
      final pos = m['p'];
      if (seq is! int || pos is! int) return null;
      return GravixMusicSyncMessage(
        seq: seq,
        positionMs: pos,
        playing: m['pl'] == 1,
        durationMs: m['d'] is int ? m['d'] as int : null,
        trackId: m['t'] is String ? m['t'] as String : null,
        title: m['n'] is String ? m['n'] as String : null,
        stopped: m['st'] == 1,
      );
    } catch (_) {
      return null;
    }
  }
}

class _Remote {
  _Remote(this.id);
  final String id;
  int seq = -1;
  int positionMs = 0;
  bool playing = false;
  int? durationMs;
  String? trackId;
  String? title;
  Duration receivedAt = Duration.zero;
  Duration playoutDelay = Duration.zero;
  // jitter-buffer deltas
  num? jbDelay;
  num? jbEmitted;
}

/// Listener-side lyric sync and the singer's sender (0.12.0). Owned by
/// [GravixRoomMusic]; the clock, the send function and the playout-delay
/// source are seams so it is unit-tested without a room.
@meta.internal
class GravixMusicSync {
  GravixMusicSync({
    required Duration Function() clock,
    required Future<void> Function(List<int> data) send,
    required Future<({num jitterBufferDelay, num emitted})?> Function(String participantId) jitterStats,
    this.sendInterval = const Duration(milliseconds: 500),
    this.delayInterval = const Duration(seconds: 1),
  }) : _clock = clock,
       _send = send,
       _jitterStats = jitterStats;

  /// A singer silent for this long counts as stopped (lossy messages).
  static const Duration timeout = Duration(seconds: 3);

  /// Fixed part of the listener delay the stats do not show: the singer's
  /// encoder frame (Opus 20 ms) and this phone's output buffer. Tunable;
  /// the two-phone click-track run calibrates it.
  static Duration extraDelay = const Duration(milliseconds: 40);

  final Duration sendInterval;
  final Duration delayInterval;
  final Duration Function() _clock;
  final Future<void> Function(List<int> data) _send;
  final Future<({num jitterBufferDelay, num emitted})?> Function(String participantId) _jitterStats;

  final _remotes = <String, _Remote>{};
  final _positions = StreamController<GravixRemoteMusicPosition>.broadcast();
  Timer? _delayTimer;
  Timer? _sendTimer;
  // starts at the wall clock (ms): a restarted singer always sends higher
  // numbers than its previous session (at 2 readings/s, far below 1000/s)
  int _seq = DateTime.now().millisecondsSinceEpoch;
  GravixMusicSyncMessage Function()? _reading;
  bool _disposed = false;

  /// Readings from remote singers (on every message, and `stopped` once).
  Stream<GravixRemoteMusicPosition> get positions => _positions.stream;

  /// The singers heard right now.
  Iterable<String> get singers => _remotes.keys;

  // ---------------------------------------------------------------- sender

  /// Starts sending [reading] every [sendInterval] (and now).
  void startSending(GravixMusicSyncMessage Function() reading) {
    _reading = reading;
    _sendTimer?.cancel();
    _sendTimer = Timer.periodic(sendInterval, (_) => sendNow());
    sendNow();
  }

  /// One reading now (a seek, pause, resume): the listeners re-anchor at once.
  void sendNow() {
    final r = _reading;
    if (r == null || _disposed) return;
    final m = r();
    _emit(
      GravixMusicSyncMessage(
        seq: _seq++,
        positionMs: m.positionMs,
        playing: m.playing,
        durationMs: m.durationMs,
        trackId: m.trackId,
        title: m.title,
      ),
    );
  }

  /// Stops sending; the listeners get one `stopped` message.
  void stopSending() {
    _sendTimer?.cancel();
    _sendTimer = null;
    if (_reading == null) return;
    _reading = null;
    if (_disposed) return;
    _emit(GravixMusicSyncMessage(seq: _seq++, positionMs: 0, playing: false, stopped: true));
  }

  void _emit(GravixMusicSyncMessage m) {
    unawaited(
      _send(m.encode()).catchError((Object e) {
        // lossy by design: the next reading follows within sendInterval
        gravixDebugPrint('room music sync: send failed: $e');
      }),
    );
  }

  // ---------------------------------------------------------------- receiver

  /// A room-data packet on [kGravixMusicSyncTopic] from [participantId].
  void onData(String participantId, List<int> data) {
    if (_disposed) return;
    final m = GravixMusicSyncMessage.decode(data);
    if (m == null) return;
    var r = _remotes[participantId];
    if (m.stopped) {
      if (r != null && m.seq > r.seq) _drop(participantId);
      return;
    }
    if (r == null) {
      r = _Remote(participantId);
      _remotes[participantId] = r;
      _ensureDelayTimer();
      unawaited(_refreshDelay(r));
    } else if (m.seq <= r.seq) {
      return; // late (lossy reordering)
    }
    r
      ..seq = m.seq
      ..positionMs = m.positionMs
      ..playing = m.playing
      ..durationMs = m.durationMs
      ..trackId = m.trackId
      ..title = m.title
      ..receivedAt = _clock();
    if (!_positions.isClosed) _positions.add(_snapshot(r));
  }

  /// The participant left.
  void onParticipantLeft(String participantId) {
    if (_remotes.containsKey(participantId)) _drop(participantId);
  }

  /// [participantId]'s song position in the audio playing on this phone now,
  /// or null when that participant is not singing.
  Duration? positionNow(String participantId) {
    final r = _remotes[participantId];
    if (r == null) return null;
    final age = _clock() - r.receivedAt;
    if (age > timeout) {
      _drop(participantId);
      return null;
    }
    return _positionOf(r, age);
  }

  /// The playout delay used for [participantId] (null when not singing).
  Duration? playoutDelay(String participantId) {
    final r = _remotes[participantId];
    return r == null ? null : r.playoutDelay + extraDelay;
  }

  Duration _positionOf(_Remote r, Duration age) {
    var ms = r.positionMs - (r.playoutDelay + extraDelay).inMilliseconds;
    if (r.playing) ms += age.inMilliseconds;
    if (ms < 0) ms = 0;
    final d = r.durationMs;
    if (d != null && d > 0 && ms > d) ms = d;
    return Duration(milliseconds: ms);
  }

  GravixRemoteMusicPosition _snapshot(_Remote r, {bool stopped = false}) => GravixRemoteMusicPosition(
    participantId: r.id,
    position: _positionOf(r, _clock() - r.receivedAt),
    playing: r.playing && !stopped,
    duration: r.durationMs == null ? null : Duration(milliseconds: r.durationMs!),
    trackId: r.trackId,
    title: r.title,
    playoutDelay: r.playoutDelay + extraDelay,
    stopped: stopped,
  );

  void _drop(String participantId) {
    final r = _remotes.remove(participantId);
    if (r != null && !_positions.isClosed) _positions.add(_snapshot(r, stopped: true));
    if (_remotes.isEmpty) {
      _delayTimer?.cancel();
      _delayTimer = null;
    }
  }

  void _ensureDelayTimer() {
    _delayTimer ??= Timer.periodic(delayInterval, (_) {
      final now = _clock();
      for (final r in _remotes.values.toList()) {
        if (now - r.receivedAt > timeout) {
          _drop(r.id);
        } else {
          unawaited(_refreshDelay(r));
        }
      }
    });
  }

  /// Jitter-buffer delay over the last interval: Δdelay / Δemitted (both
  /// lifetime totals, so the lifetime mean would lag a changing network).
  Future<void> _refreshDelay(_Remote r) async {
    ({num jitterBufferDelay, num emitted})? s;
    try {
      s = await _jitterStats(r.id);
    } catch (_) {
      return; // a metric; keep the last value
    }
    if (s == null || _disposed) return;
    final prevD = r.jbDelay;
    final prevE = r.jbEmitted;
    r
      ..jbDelay = s.jitterBufferDelay
      ..jbEmitted = s.emitted;
    num? perSample;
    if (prevD != null && prevE != null && s.emitted > prevE && s.jitterBufferDelay >= prevD) {
      perSample = (s.jitterBufferDelay - prevD) / (s.emitted - prevE);
    } else if (prevE == null && s.emitted > 0) {
      perSample = s.jitterBufferDelay / s.emitted; // first reading: the lifetime mean
    }
    if (perSample == null) return;
    final ms = (perSample * 1000).round().clamp(0, 2000);
    // smooth: a single burst must not jump the lyrics
    final cur = r.playoutDelay.inMilliseconds;
    final next = prevE == null ? ms : (cur * 0.7 + ms * 0.3).round();
    r.playoutDelay = Duration(milliseconds: next);
  }

  void dispose() {
    if (_disposed) return;
    stopSending();
    _disposed = true;
    _sendTimer?.cancel();
    _delayTimer?.cancel();
    _remotes.clear();
    unawaited(_positions.close());
  }
}

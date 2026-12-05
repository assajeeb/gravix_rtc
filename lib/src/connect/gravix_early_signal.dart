// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.
//
// 0.12.5 (GravixFirstJoin.earlySignalConnect): the signalling connection to the home
// region is opened while a join still waits for the region measurement.
//
// Field 2026-12-05 (Redmi, LTE, fresh install, join ~15 ms after the app start): the
// join's signalling connect to dac1 took ~450 ms and started only after the pick. Home's
// first warm sample is in well before the pick, and the pick lands on home for almost
// every user, so the TCP + TLS handshake can run during the wait.
//
// What is opened is a HOST standby (GravixStandby.open(url, '')): TCP + TLS and one HEAD,
// nothing of the join. No token travels and no join request is sent before the pick; the
// join's WebSocket upgrade (which is the join) goes over the connection only once the
// pick is home (Room.connect takes a host standby by itself: outcome `usedHost`). Rules:
//  - one speculative connection at a time;
//  - fleet hosts only (gravixIsFleetHost; never a retired host);
//  - never when a host standby for home exists already (that one is not ours to close),
//    nor when the standby pool is full (ours must not evict an app's standby);
//  - the pick lands elsewhere: closed at once. No pick within [guard]: closed;
//  - it belongs to one join (its owner): another join's pick does not decide about it,
//    and a join that leaves or is disposed before it dials closes it ([release]).
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../rtc_core/src/exceptions.dart' show RetiredServerException;
import '../rtc_core/src/support/websocket/standby.dart';
import 'gravix_init_measure.dart' show gravixIsFleetHost;
import 'gravix_region_media.dart' show GravixRegionLog;
import 'gravix_region_report.dart';
import 'gravix_region_selection.dart' show GravixFirstJoin;
import 'gravix_standby.dart';

abstract final class GravixEarlySignal {
  static String? _url;
  static String? _region;
  static Object? _owner;
  // a connection kept for its join's dial: closed if that join leaves without dialling
  static String? _keptUrl;
  static Object? _keptOwner;
  static Timer? _keptTimer;
  static Timer? _guardTimer;
  static Stopwatch? _watch;

  /// How long a speculative connection may wait for its join's pick.
  static Duration guard = const Duration(seconds: 5);

  @visibleForTesting
  static Future<bool> Function(String url, int? rttMs) opener = _defaultOpen;
  @visibleForTesting
  static Future<void> Function(String url) closer = _defaultClose;
  @visibleForTesting
  static GravixStandbyState Function(String url) stateOf = _defaultState;
  @visibleForTesting
  static bool Function() poolFull = _defaultPoolFull;

  static Future<bool> _defaultOpen(String url, int? rttMs) => GravixStandby.open(url, '', rttMs: rttMs);
  static Future<void> _defaultClose(String url) => GravixSignalStandby.close(url, '');
  static GravixStandbyState _defaultState(String url) => GravixSignalStandby.state(url, '');
  static bool _defaultPoolFull() => GravixSignalStandby.poolFull;

  /// The url of the speculative connection that waits for its pick, or null.
  static String? get pendingUrl => _url;

  /// Home's first warm sample is in while a join waits: opens the speculative connection
  /// to [home]. True when it started one. Never throws.
  ///
  /// [owner]: the join it is for (a room, a service, a GravixJoin). Only that owner's
  /// [settle] decides about it, and [release] with it closes a kept one that was not used.
  static bool homeWarm(GravixRegionUrl home, int rttMs, {Object? owner}) {
    try {
      if (!GravixFirstJoin.earlySignalConnect) return false;
      String skip(String cause) {
        GravixRegionLog.step('earlySignal', 'skip home=${home.region} cause=$cause');
        return cause;
      }

      if (_url != null) {
        skip('one-at-a-time');
        return false;
      }
      if (!gravixIsFleetHost(home.url) || RetiredServerException.retiredHostOf(home.url) != null) {
        skip('not-a-fleet-host');
        return false;
      }
      final state = stateOf(home.url).state;
      if (state == 'open' || state == 'opening') {
        skip('standby-exists($state)');
        return false;
      }
      if (poolFull()) {
        skip('standby-pool-full');
        return false;
      }
      final url = home.url;
      _url = url;
      _region = home.region;
      _owner = owner;
      final watch = _watch = Stopwatch()..start();
      GravixRegionLog.step(
        'earlySignal',
        'open home=${home.region} rtt=$rttMs cause=home-first-warm (TCP+TLS only, no join)',
      );
      _guardTimer?.cancel();
      _guardTimer = Timer(guard, () => _settle(null, why: 'no-pick(${guard.inMilliseconds}ms)'));
      unawaited(
        opener(url, rttMs).then(
          (ok) {
            GravixRegionLog.step(
              'earlySignal',
              '${ok ? 'ready' : 'open-failed'} home=${home.region} ms=${watch.elapsedMilliseconds}',
            );
            if (!ok && _url == url) _forget();
          },
          onError: (Object e) {
            GravixRegionLog.step('earlySignal', 'open-failed home=${home.region} cause=${e.runtimeType}');
            if (_url == url) _forget();
          },
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  static void _forget() {
    _url = null;
    _region = null;
    _owner = null;
    _watch = null;
    _guardTimer?.cancel();
    _guardTimer = null;
  }

  /// The pick of the join [owner] is [pickedUrl] (null: there will be none). Its
  /// speculative connection stays when the pick is its host (the join's upgrade takes it;
  /// [release] closes it if the join never dials), else it is closed at once. Another
  /// join's connection is left alone; nothing pending: nothing happens. Never throws.
  static void settle(String? pickedUrl, {Object? owner, String? why}) {
    if (_url != null && !identical(_owner, owner)) return;
    _settle(pickedUrl, why: why);
  }

  static void _settle(String? pickedUrl, {String? why}) {
    try {
      final url = _url;
      if (url == null) return;
      final region = _region;
      final owner = _owner;
      final ms = _watch?.elapsedMilliseconds;
      _forget();
      if (pickedUrl != null && _sameHost(url, pickedUrl)) {
        GravixRegionLog.step(
          'earlySignal',
          'keep home=$region cause=pick-home state=${stateOf(url).state} after=${ms}ms -> the join uses it',
        );
        _keptTimer?.cancel();
        _keptUrl = url;
        _keptOwner = owner;
        // the join dials right after its pick; one that never does (no release call
        // either) does not leave the connection in the pool
        _keptTimer = Timer(guard, () => _release('no-dial(${guard.inMilliseconds}ms)'));
        return;
      }
      GravixRegionLog.step(
        'earlySignal',
        'close home=$region cause=${why ?? 'pick-elsewhere(${Uri.tryParse(pickedUrl ?? '')?.host ?? '-'})'} after=${ms}ms',
      );
      unawaited(closer(url).then((_) {}, onError: (Object _) {}));
    } catch (_) {
      // never fails a join
    }
  }

  /// The join [owner] is over (it dialled, failed, left or was disposed): its pending
  /// connection is closed, and its kept one too when the dial did not take it (it is still
  /// in the pool). After a dial that took it nothing is left to close. Never throws.
  static void release(Object? owner, {String why = 'join-ended'}) {
    try {
      if (_url != null && identical(_owner, owner)) _settle(null, why: why);
      if (_keptUrl != null && identical(_keptOwner, owner)) _release(why);
    } catch (_) {
      // never fails a leave
    }
  }

  static void _release(String why) {
    final url = _keptUrl;
    _keptTimer?.cancel();
    _keptTimer = null;
    _keptUrl = null;
    _keptOwner = null;
    if (url == null) return;
    try {
      final state = stateOf(url).state;
      if (state != 'open' && state != 'opening') return; // the join's dial took it
      GravixRegionLog.step('earlySignal', 'close kept host=${Uri.tryParse(url)?.host ?? '?'} cause=$why (not used)');
      unawaited(closer(url).then((_) {}, onError: (Object _) {}));
    } catch (_) {
      // nothing to close
    }
  }

  static bool _sameHost(String a, String b) {
    ({String host, int port})? of(String u) {
      final x = Uri.tryParse(u.trim());
      if (x == null || x.host.isEmpty) return null;
      final secure = x.scheme == 'wss' || x.scheme == 'https';
      return (host: x.host.toLowerCase(), port: x.hasPort ? x.port : (secure ? 443 : 80));
    }

    final x = of(a), y = of(b);
    return x != null && y != null && x == y;
  }

  /// Seams and state back to their defaults; a pending connection is forgotten (tests).
  @visibleForTesting
  static void reset() {
    _forget();
    _keptTimer?.cancel();
    _keptTimer = null;
    _keptUrl = null;
    _keptOwner = null;
    guard = const Duration(seconds: 5);
    opener = _defaultOpen;
    closer = _defaultClose;
    stateOf = _defaultState;
    poolFull = _defaultPoolFull;
  }
}

// Copyright 2024 LiveKit, Inc.
// Modifications Copyright 2024-2026 Gravity Compile
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:fixnum/fixnum.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:logging/logging.dart' show Level;
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../events.dart';
import '../exceptions.dart';
import '../extensions.dart';
import '../internal/events.dart';
import '../logger.dart';
import '../managers/event.dart';
import '../options.dart';
import '../proto/gravixcloud_models.pb.dart' as lk_models;
import '../proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import '../support/disposable.dart';
import '../support/http_client.dart';
import '../support/platform.dart';
import '../support/websocket.dart';
import '../support/websocket/signal_isolate.dart' show GravixSignalIsolateRuntime;
import '../support/websocket/standby.dart';
import '../types/other.dart';
import '../utils.dart' show Utils, UriExt;
import '../../../connect/gravix_auto_region.dart'
    show gravixParseRetryHint, gravixReasonForHttpStatus; // GRAVIX (0.15.0)

class SignalClient extends Disposable with EventsEmittable<SignalEvent> {
  ConnectionState _connectionState = ConnectionState.disconnected;
  ConnectionState get connectionState => _connectionState;

  final WebSocketConnector _wsConnector;
  GravixRtcWebSocket? _ws;

  final _queue = Queue<lk_rtc.SignalRequest>();
  Duration? _pingTimeoutDuration;
  Timer? _pingTimeoutTimer;

  Duration? _pingIntervalDuration;
  Timer? _pingIntervalTimer;

  int get pingCount => _pingCount;
  int _pingCount = 0;

  /// Signal round-trip time in milliseconds, calculated from pingReq/pongResp.
  ///
  /// GRAVIX (2026-10-13): over a socket in the signal isolate
  /// (GravixSignalIsolate) the network's round trip: that isolate stamps the
  /// ping's write and the pong's arrival ([GravixRtcWebSocket.gravixSendPing]),
  /// so a busy app isolate in between is not counted ([rttNetworkOnly]).
  /// Otherwise as before: stamped when this isolate sent the ping and when it
  /// decoded the pong, the app isolate's delay included.
  int get rtt => _rtt;
  int _rtt = 0;

  /// GRAVIX (2026-10-13): how many recent round trips [rttRecent] keeps.
  static const rttWindow = 5;

  /// GRAVIX (2026-10-13): the last [rttWindow] round trips of the current
  /// connection, ms, oldest first (cleared by [cleanUp]: a new connection may
  /// be a new path). Unmodifiable.
  List<int> get rttRecent => List.unmodifiable(_rttRecent);
  final _rttRecent = Queue<int>();

  /// GRAVIX (2026-10-13): round trips measured since this client was created;
  /// only grows (a sample is new when the count grew since an earlier read).
  int get rttCount => _rttCount;
  int _rttCount = 0;

  /// GRAVIX (2026-10-13): the last round trip was timed in the signal
  /// isolate (network only); false: on this isolate, where the app's own work
  /// between the ping and the pong is counted too.
  bool get rttNetworkOnly => _rttNetworkOnly;
  bool _rttNetworkOnly = false;

  /// GRAVIX (2026-10-13): every sample in [rttRecent] was timed in the signal
  /// isolate (false when the window is empty). An app can trust such a
  /// window even while its own isolate is busy.
  bool get rttRecentNetworkOnly => _rttRecentNetwork.isNotEmpty && _rttRecentNetwork.every((n) => n);
  final _rttRecentNetwork = Queue<bool>();

  /// GRAVIX (2026-10-13): [requestPing] sends nothing within this of the last
  /// ping (requested or periodic): that one's pong is on its way.
  static const requestedPingGap = Duration(seconds: 1);
  DateTime? _lastPingAt;

  /// GRAVIX (2026-10-13, Room.requestSignalPing): one ping now, so a fresh
  /// round trip is known one round trip later instead of at the next periodic
  /// ping (every 5 s on the fleet: the SFU's PingIntervalSeconds). For an app
  /// whose own isolate just got idle (its join done): its earlier samples may
  /// carry its delay (see [rttNetworkOnly]). Returns whether it was sent: not
  /// when the socket is not connected, when the server asked for no pings
  /// (no ping config in the JoinResponse), or within [requestedPingGap] of
  /// the last ping.
  bool requestPing() {
    if (isDisposed || _connectionState != ConnectionState.connected || _ws == null) return false;
    if (_pingIntervalDuration == null || _pingTimeoutDuration == null) return false;
    final last = _lastPingAt;
    if (last != null && DateTime.timestamp().difference(last) < requestedPingGap) return false;
    _sendPing();
    return true;
  }

  void _noteRtt(int ms, {required bool networkOnly}) {
    _rtt = ms;
    _rttNetworkOnly = networkOnly;
    _rttCount++;
    _rttRecent.addLast(ms);
    _rttRecentNetwork.addLast(networkOnly);
    while (_rttRecent.length > rttWindow) {
      _rttRecent.removeFirst();
      _rttRecentNetwork.removeFirst();
    }
  }

  /// GRAVIX (2026-10-13, first ping): the ping due at the JoinResponse /
  /// ReconnectResponse, held until the socket counts as connected (a first
  /// frame read before the dial returned).
  bool _firstPingPending = false;
  String? participantSid;

  int _requestId = 0;

  /// GRAVIX: what the last (non-reconnect) connect found of the standby
  /// connection (standby_io.dart): `outcome`, `ageMs`, `waitedMs`, `reused`
  /// (the upgrade went over the warm connection) and `mechanism`. The join
  /// timeline's `standby` block; null before the first connect.
  Map<String, Object?>? gravixStandby;

  @internal
  int getNextRequestId() {
    _requestId += 1;
    return _requestId;
  }

  List<ConnectivityResult> _connectivityResult = [];
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;

  Future<bool> networkIsAvailable() async {
    // Skip check for web or flutter test
    if (kIsWeb || lkPlatformIsTest()) {
      return true;
    }
    _connectivityResult = await Connectivity().checkConnectivity();
    return _connectivityResult.isNotEmpty && !_connectivityResult.contains(ConnectivityResult.none);
  }

  @internal
  SignalClient(WebSocketConnector wsConnector) : _wsConnector = wsConnector {
    events.listen((event) {
      // GRAVIX (2026-10-11, perf): guarded. The interpolation stringified every
      // signal event (protobuf lists as text) in release too, where INFO drops it.
      if (logger.isLoggable(Level.FINE)) logger.fine('[SignalEvent] $event');
    });

    onDispose(() async {
      // GRAVIX: a signal client disposed while connected (the app tore the room
      // down without disconnect(), or is going away) tells the server it left.
      // Without it the SFU keeps the participant until its ping timeout: field
      // 2026-09-30, six app restarts mid-call left ghost participants for 10-20 s
      // each. Written straight to the socket (_sendRequest drops everything once
      // disposed); the socket's close below flushes it first.
      gravixLeaveOnDispose();
      await cleanUp();
      await events.cancelAll();
      await events.dispose();
      if (!kIsWeb && !lkPlatformIsTest()) {
        await _connectivitySubscription?.cancel();
        _connectivitySubscription = null;
      }
    });
  }

  /// GRAVIX (0.4.15): the dial timeout of the next [connect] only.
  @internal
  Duration? gravixNextDialTimeout;

  /// GRAVIX (0.15.0 round 2): [gravixNextDialTimeout] is a region-ladder rung's share of the
  /// connect budget: the dial AND the /rtc/validate request after a refused socket fit in it
  /// (bounded separately, a rung could take twice its share). Once, like the timeout.
  @internal
  bool gravixNextDialIsRung = false;

  /// GRAVIX (0.15.0): tests: answers the `/rtc/validate` request after a refused socket
  /// instead of the network. Null: the real request.
  @visibleForTesting
  Future<http.Response> Function(Uri uri)? gravixValidateGet;

  /// GRAVIX (0.10.2, GravixRecoveryOptions.reconnectDialTimeout): the next [connect] only: no
  /// connection up within this, the dial gives up (a dial whose connection is up keeps its
  /// bounds). Where the connector cannot tell (web, unbounded), it caps the dial timeout.
  @internal
  Duration? gravixNextConnectWithin;

  /// GRAVIX (0.10.2): the last [connect]'s dial failed with no connection up within its bound.
  @internal
  bool gravixLastDialNoConnection = false;

  /// GRAVIX (2026-10-11, GravixRecoveryOptions.silentHostFailFast): the host
  /// whose last signal dial failed with no connection up at all, and when.
  String? _gravixSilentHost;
  DateTime? _gravixSilentAt;
  static const _gravixSilentMemory = Duration(seconds: 60);

  bool _gravixWasSilent(String host) {
    final at = _gravixSilentAt;
    return _gravixSilentHost == host && at != null && DateTime.timestamp().difference(at) < _gravixSilentMemory;
  }

  /// GRAVIX (2026-10-11, silentHostFailFast): a reconnect attempt that ends
  /// without leaving the url forgets the silent host (Engine.restartConnection):
  /// failing fast only pays when it leads to another region.
  @internal
  void gravixForgetSilentHost() {
    _gravixSilentHost = null;
    _gravixSilentAt = null;
  }

  void _gravixNoteDialFailure(String host, Object error) {
    if (error is! GravixDialTimeoutException) return;
    if (error.noConnection) {
      _gravixSilentHost = host;
      _gravixSilentAt = DateTime.timestamp();
    } else if (_gravixSilentHost == host) {
      // a connection came up: the host answers (a slow path, not a silent host)
      gravixForgetSilentHost();
    }
  }

  @internal
  Future<void> connect(
    String uriString,
    String token, {
    required ConnectOptions connectOptions,
    required RoomOptions roomOptions,
    bool reconnect = false,
    lk_models.ReconnectReason? reconnectReason,
  }) async {
    // GRAVIX (0.4.15): the WebSocket open timeout of this dial only (a short
    // same-url retry, set by the engine); null = timeouts.connection
    final gravixDialTimeout = gravixNextDialTimeout;
    gravixNextDialTimeout = null;
    final gravixWithin = gravixNextConnectWithin;
    gravixNextConnectWithin = null;
    final rungBound = gravixNextDialIsRung && gravixDialTimeout != null;
    gravixNextDialIsRung = false;
    final rungWatch = Stopwatch()..start();
    gravixLastDialNoConnection = false;
    var dialTimeout = gravixDialTimeout ?? connectOptions.timeouts.connection;
    // GRAVIX (0.10.2): a connector that cannot see the connection come up gets a shorter timeout
    final gravixWithinSeen =
        !kIsWeb && roomOptions.recovery.boundedSignalConnect && _wsConnector is GravixBoundedWebSocketConnector;
    final gravixWithinAsTimeout = gravixWithin != null && !gravixWithinSeen && gravixWithin < dialTimeout;
    if (gravixWithinAsTimeout) dialTimeout = gravixWithin;
    // GRAVIX (2026-10-11, GravixRecoveryOptions.boundedSignalConnect): every
    // network step of this connect -- the dial, and the validate request after a
    // failed dial -- ends at [dialTimeout] and closes its socket. Soak 2026-10-11
    // (route to the SFUs blackholed for ~2 min): the full reconnect's validate
    // request had no timeout and held the host's reconnect for 133 s (Android's
    // SYN timeout), 46 s past the path's return. Null: the 0.4.14 connect.
    final gravixDialBound = roomOptions.recovery.boundedSignalConnect ? dialTimeout : null;
    if (!kIsWeb && !lkPlatformIsTest()) {
      _connectivityResult = await Connectivity().checkConnectivity();
      await _connectivitySubscription?.cancel();
      _connectivitySubscription = Connectivity().onConnectivityChanged.listen((List<ConnectivityResult> result) {
        if (_connectivityResult != result) {
          if (result.contains(ConnectivityResult.none)) {
            logger.warning('lost connectivity');
          } else {
            logger.info('Connectivity changed, ${_connectivityResult} => ${result}');
          }
          events.emit(SignalConnectivityChangedEvent(oldState: _connectivityResult, state: result));
          _connectivityResult = result;
        }
      });

      if (_connectivityResult.contains(ConnectivityResult.none)) {
        logger.warning('no internet connection');
        throw ConnectException('no internet connection', reason: ConnectionErrorReason.InternalError, statusCode: 503);
      }
    }

    final rtcUri = await Utils.buildUri(
      uriString,
      token: token,
      connectOptions: connectOptions,
      roomOptions: roomOptions,
      reconnect: reconnect,
      sid: reconnect ? participantSid : null,
      reconnectReason: reconnectReason,
    );

    logger.fine('SignalClient connecting with url: $rtcUri');

    try {
      if (reconnect == true) {
        _connectionState = ConnectionState.reconnecting;
        events.emit(const SignalReconnectingEvent());
      } else {
        _connectionState = ConnectionState.connecting;
        events.emit(const SignalConnectingEvent());
      }
      // Clean up existing socket
      await cleanUp();
      // GRAVIX(one-session, 2026-10-05): this connect's generation. A cleanUp()
      // or a newer connect() while the dial is in flight supersedes it: its
      // socket is closed when it lands and its events are never delivered, so a
      // late resume socket can never run beside a fresh join (field 2026-10-05:
      // a resume on one node raced a fresh join on another for the same identity).
      final gen = _connectGen;
      var socketClosed = false;
      // GRAVIX standby: a connection to this host opened ahead of the tap
      // (GravixRoomService.standby) carries the upgrade. A first join only: a
      // reconnect keeps its own path.
      var taken = GravixStandbyTaken.none;
      if (!reconnect) {
        final half = connectOptions.timeouts.connection ~/ 2;
        taken = await GravixSignalStandby.take(
          uriString,
          token,
          wait: half < kGravixStandbyJoinWait ? half : kGravixStandbyJoinWait,
        );
      }
      // Attempt to connect
      final handlers = WebSocketEventHandlers(
        onData: (dynamic m) {
          if (gen == _connectGen) return _onSocketData(m);
        },
        onDispose: () {
          socketClosed = true;
          if (gen == _connectGen) _onSocketDispose();
        },
        onError: (dynamic e) {
          if (gen == _connectGen) _onSocketError(e);
        },
      );
      final headers = {'Authorization': 'Bearer $token'};
      // the taken standby itself: its client and its upgrade bound
      final preconnected = taken.usable ? taken : null;
      final connector = _wsConnector;
      final bounded = gravixDialBound != null && connector is GravixBoundedWebSocketConnector;
      // GRAVIX (2026-10-11, signalDialCap): a fresh join's dial on the default
      // timeout may take up to the cap, raced by a parallel connection every
      // [dialTimeout]. Device recheck 2026-10-11 ("Very Bad Network", RTT 1-2 s,
      // 25-35 % loss): a dial not through within 10 s failed the join, on main
      // 36862c4 too, on a path that works. Not a resume (the server's disconnect
      // grace, the resume -> full escalation) nor the short same-url retry.
      final cap = roomOptions.recovery.signalDialCap;
      final hedged = bounded && !reconnect && gravixDialTimeout == null && cap != null && cap > dialTimeout;
      final dialCap = hedged ? cap : dialTimeout;
      // GRAVIX (2026-10-11, silentHostFailFast): the last dial to this host got
      // no connection at all (REGION-FAILOVER r552: two resumes, then a 30 s
      // race and a 10 s validate to a DROPped blr1). This one must get a
      // connection within [dialTimeout], without a race; one that comes up keeps
      // [dialCap] for the upgrade's answer.
      final failFast = bounded && roomOptions.recovery.silentHostFailFast;
      final silentBefore = failFast && hedged && _gravixWasSilent(rtcUri.host);
      // GRAVIX (2026-10-11, signalUpgradeWindow): RECHECK r366 / r375 ("Very Bad
      // Network"): the race won (TCP + TLS up at 14.3 / 24.3 s) and the 30 s cap
      // closed the dial before the upgrade's answer. Once a connection is up the
      // host is alive: the upgrade gets its own window, up to the ceiling.
      final window = roomOptions.recovery.signalUpgradeWindow;
      final ceiling = roomOptions.recovery.signalDialCeiling;
      final extended = hedged && window != null;
      final dialEnd = extended && ceiling > dialCap ? ceiling : dialCap;
      // GRAVIX (2026-10-11, boundedSignalConnect): the dial closes its socket at
      // this bound instead of leaving it to the OS (see websocket/io.dart _bounded)
      final dialing = bounded
          ? connector(
              rtcUri,
              options: handlers,
              headers: headers,
              networkOptions: roomOptions.networkOptions,
              preconnected: preconnected,
              connectTimeout: dialCap,
              hedgeAfter: hedged && !silentBefore ? dialTimeout : null,
              connectWithin: gravixWithin ?? (silentBefore ? dialTimeout : null),
              upgradeWindow: extended ? window : null,
              dialCeiling: extended ? ceiling : null,
            )
          : connector(
              rtcUri,
              options: handlers,
              headers: headers,
              networkOptions: roomOptions.networkOptions,
              preconnected: preconnected,
            );
      try {
        // (failFast: the connector ends the dial itself at its bounds and says
        // whether any connection came up; this is only the safety net)
        final ws = await dialing.timeout(failFast || extended ? dialEnd + const Duration(seconds: 1) : dialCap);
        if (gen != _connectGen || isDisposed) {
          // superseded while dialling (cleanUp / a newer connect): this socket
          // must not become the session. A fresh join's socket gets the leave
          // (it may already be a server session); a resume's is just closed.
          if (!reconnect) {
            try {
              ws.send(_leaveBytes);
            } catch (_) {}
          }
          unawaited(ws.dispose());
          throw WebSocketException('connect superseded (cleanUp or a newer connect while dialling)');
        }
        if (socketClosed) {
          // the server closed it before the dial returned (a resume it refused)
          throw WebSocketException('socket closed during connect');
        }
        _ws = ws;
        if (failFast) gravixForgetSilentHost();
      } catch (e) {
        if (failFast) _gravixNoteDialFailure(rtcUri.host, e);
        gravixLastDialNoConnection =
            (e is GravixDialTimeoutException && e.noConnection) || (gravixWithinAsTimeout && e is TimeoutException);
        // GRAVIX: a dial that answers after the join gave up (the connection
        // timeout) is a server session nobody reads -- a ghost participant until
        // the SFU's ping timeout: close it when it lands. (Caught broadly: this
        // file's TimeoutException is the package's, not dart:async's.)
        unawaited(dialing.then((ws) => ws.dispose(), onError: (Object _) {}));
        rethrow;
      } finally {
        if (!reconnect) {
          final dial = _ws?.gravixDial;
          gravixStandby = <String, Object?>{
            // `stalled_redialed`: the upgrade over the standby connection did not
            // answer within its bound; that connection was closed and a fresh one
            // carried the join (websocket/io.dart)
            'outcome': dial?.path == 'redial' ? 'stalled_redialed' : taken.outcome,
            'ageMs': taken.ageMs,
            'waitedMs': taken.waitedMs,
            // standby | standby_late | redial | cold_after_error; null without one
            'path': dial?.path,
            'boundMs': dial?.boundMs ?? taken.upgradeBound?.inMilliseconds,
            'stalledAfterMs': dial?.stalledAfterMs,
            'dialMs': dial?.totalMs,
            // (0.9.0, after a race) the fresh dial's socket up, from the start of
            // the standby upgrade (redial only), and the sockets it started (> 1:
            // its first one was not up within a bound; websocket/io.dart)
            'freshUpMs': dial?.freshUpMs,
            'freshConnects': dial?.freshConnects,
            // false: the warm connection was gone and the upgrade opened a new one
            // (only meaningful when the upgrade went over it: a redial or a cold
            // dial after an error never touches the standby client's counter)
            'reused': taken.usable && (dial == null || dial.path.startsWith('standby'))
                ? GravixSignalStandby.connectsOf(taken.client) == taken.connectsAtTake
                : (taken.usable ? false : null),
            'mechanism': GravixSignalStandby.mechanism,
            // GRAVIX (2026-10-12): the socket lives in the signal isolate
            // (GravixSignalIsolate); only reported when the switch is on
            if (GravixSignalIsolateRuntime.enabled) 'signalIsolate': _ws?.gravixViaIsolate ?? false,
          };
        }
        GravixSignalStandby.release(taken.client);
      }
      // Successful connection
      _connectionState = ConnectionState.connected;
      if (_firstPingPending) _sendFirstPing();
      events.emit(const SignalConnectedEvent());
    } catch (socketError) {
      if (socketError is CertificatePinningException) {
        // In reconnect mode the engine owns state and event emission,
        // emitting here would race its reconnect handling.
        if (!reconnect) {
          _connectionState = ConnectionState.disconnected;
          events.emit(SignalDisconnectedEvent(reason: DisconnectReason.signalingConnectionFailure));
        }
        rethrow;
      }

      // Skip validation if reconnect mode
      if (reconnect) rethrow;

      // GRAVIX (2026-10-11, silentHostFailFast): no connection to this host came
      // up, so its /rtc/validate would time out the same way (r552: 10 s more
      // before the failover); a 401/403 can only come over a connection.
      if (roomOptions.recovery.silentHostFailFast &&
          socketError is GravixDialTimeoutException &&
          socketError.noConnection) {
        logger.fine('no connection to ${rtcUri.host} came up: not asking it /rtc/validate');
        events.emit(SignalDisconnectedEvent(reason: DisconnectReason.signalingConnectionFailure));
        rethrow;
      }

      // Attempt Validation
      var finalError = socketError;
      try {
        // Re-build same uri for validate mode
        final validateUri = await Utils.buildUri(
          uriString,
          token: token,
          connectOptions: connectOptions,
          roomOptions: roomOptions,
          validate: true,
          forceSecure: rtcUri.isSecureScheme,
        );

        // GRAVIX (0.15.0 round 2): a ladder rung's validate gets what is left of its share
        // (at least 1 s: the answer that names the drained region is short and near)
        var validateBound = gravixDialBound;
        if (rungBound) {
          final left = gravixDialTimeout - rungWatch.elapsed;
          validateBound = left < const Duration(seconds: 1) ? const Duration(seconds: 1) : left;
        }
        final validateGet = gravixValidateGet;
        final validateResponse = validateGet != null
            ? await validateGet(validateUri)
            : await sdkHttpGet(
                validateUri,
                headers: {'Authorization': 'Bearer $token'},
                networkOptions: roomOptions.networkOptions,
                // GRAVIX (2026-10-11): bounded like the dial (null: unbounded, 0.4.14)
                timeout: validateBound,
              );
        if (validateResponse.statusCode != 200) {
          final status = validateResponse.statusCode;
          finalError = ConnectException(
            validateResponse.body,
            // GRAVIX (0.15.0): which statuses refuse the token is the JS core's (401 / 403,
            // a 404 "requested room does not exist"). Up to 0.14.0 every status >= 400 was
            // NotAllowed, so a drained node answering a NEW room with 500 (selector
            // ErrNoAvailableNodes) or 503 counted as a refused token and no region
            // failover ran: the join just failed.
            reason: gravixReasonForHttpStatus(status, validateResponse.body),
            statusCode: status,
            // GRAVIX (0.15.0 round 2): a draining node's 503 (X-Gravix-Refusal, JSON body)
            // names a region that may serve this join; the ladder tries it next
            gravixRetryHint: status >= 500
                ? gravixParseRetryHint(validateResponse.body, refusal: validateResponse.headers['x-gravix-refusal'])
                : null,
          );
        }
      } catch (error) {
        if (socketError.runtimeType != error.runtimeType) {
          finalError = error;
        }
      } finally {
        events.emit(SignalDisconnectedEvent(reason: DisconnectReason.signalingConnectionFailure));
        throw finalError;
      }
    }
  }

  /// GRAVIX: a leave was written on the current socket (sent once per socket).
  bool get gravixLeaveSent => _leaveSentOn != null && identical(_leaveSentOn, _ws);
  Object? _leaveSentOn;

  static final _leaveBytes = lk_rtc.SignalRequest(
    leave: lk_rtc.LeaveRequest(
      reason: lk_models.DisconnectReason.CLIENT_INITIATED,
      action: lk_rtc.LeaveRequest_Action.DISCONNECT,
    ),
  ).writeToBuffer();

  /// GRAVIX: the best-effort leave of the dispose / app-detached paths: written on
  /// the socket if it is open and no leave went out on it yet. Never throws.
  @internal
  void gravixLeaveOnDispose() {
    final ws = _ws;
    if (ws == null || _connectionState != ConnectionState.connected || gravixLeaveSent) return;
    try {
      ws.send(_leaveBytes);
      _leaveSentOn = ws;
    } catch (_) {}
  }

  Future<void> sendLeave() async {
    // GRAVIX: once per socket (a best-effort leave may have gone out already)
    if (gravixLeaveSent) return;
    if (_connectionState == ConnectionState.connected) _leaveSentOn = _ws;
    _sendRequest(
      lk_rtc.SignalRequest(
        leave: lk_rtc.LeaveRequest(
          reason: lk_models.DisconnectReason.CLIENT_INITIATED,
          // server doesn't process this field, keeping it here to indicate the intent of a full disconnect
          action: lk_rtc.LeaveRequest_Action.DISCONNECT,
        ),
      ),
    );
  }

  /// GRAVIX: bumped by every cleanUp(); a connect() whose generation is no
  /// longer current is superseded (see connect()).
  int _connectGen = 0;

  // resets internal state to a re-usable state
  @internal
  Future<void> cleanUp() async {
    logger.fine('[${objectId}] cleanUp()');
    _connectGen++;
    _connectionState = ConnectionState.disconnected;
    await _ws?.dispose();
    _ws = null;
    _queue.clear();
    _clearPingInterval();
    _rttRecent.clear();
    _rttRecentNetwork.clear();
  }

  /// [pingTimestamp] (GRAVIX, 2026-10-13): [req] is the ping request with that
  /// timestamp; the socket times its round trip where it can
  /// ([GravixRtcWebSocket.gravixSendPing]).
  void _sendRequest(lk_rtc.SignalRequest req, {bool enqueueIfReconnecting = true, int? pingTimestamp}) {
    if (isDisposed) {
      logger.warning('[$objectId] Could not send message, already disposed');
      return;
    }

    if (connectionState == ConnectionState.reconnecting && req._canQueue() && enqueueIfReconnecting) {
      _queue.add(req);
      return;
    }

    if (connectionState != ConnectionState.connected) {
      logger.warning('[$objectId] Could not send message, socket not connected');
      return;
    }

    final ws = _ws;
    if (ws == null) return;
    if (pingTimestamp != null) {
      ws.gravixSendPing(req.writeToBuffer(), pingTimestamp);
    } else {
      ws.send(req.writeToBuffer());
    }
  }

  Future<void> _onSocketData(dynamic message) async {
    if (message is! List<int>) return;
    final msg = lk_rtc.SignalResponse.fromBuffer(message);

    switch (msg.whichMessage()) {
      case lk_rtc.SignalResponse_Message.join:
        if (msg.join.pingTimeout > 0) {
          _pingTimeoutDuration = Duration(seconds: msg.join.pingTimeout);
          _pingIntervalDuration = Duration(seconds: msg.join.pingInterval);
          logger.info('ping config timeout: ${msg.join.pingTimeout}, interval: ${msg.join.pingInterval} ');
          // GRAVIX (2026-10-13, first ping): one ping now, so the round trip is
          // known one round trip after the JoinResponse, not one interval later
          _startPingInterval(pingNow: true);
        }
        participantSid = msg.join.participant.sid;
        events.emit(SignalJoinResponseEvent(response: msg.join));
        break;
      case lk_rtc.SignalResponse_Message.answer:
        events.emit(SignalAnswerEvent(sd: msg.answer.toSDKType()));
        break;
      case lk_rtc.SignalResponse_Message.offer:
        events.emit(SignalOfferEvent(sd: msg.offer.toSDKType()));
        break;
      case lk_rtc.SignalResponse_Message.trickle:
        events.emit(
          SignalTrickleEvent(
            candidate: RTCIceCandidateExt.fromJson(msg.trickle.candidateInit),
            target: msg.trickle.target,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.update:
        events.emit(SignalParticipantUpdateEvent(participants: msg.update.participants));
        break;
      case lk_rtc.SignalResponse_Message.trackPublished:
        events.emit(SignalLocalTrackPublishedEvent(cid: msg.trackPublished.cid, track: msg.trackPublished.track));
        break;
      case lk_rtc.SignalResponse_Message.trackUnpublished:
        events.emit(SignalTrackUnpublishedEvent(trackSid: msg.trackUnpublished.trackSid));
        break;
      case lk_rtc.SignalResponse_Message.trackSubscribed:
        events.emit(SignalLocalTrackSubscribedEvent(trackSid: msg.trackSubscribed.trackSid));
        break;
      case lk_rtc.SignalResponse_Message.speakersChanged:
        events.emit(SignalSpeakersChangedEvent(speakers: msg.speakersChanged.speakers));
        break;
      case lk_rtc.SignalResponse_Message.roomUpdate:
        events.emit(SignalRoomUpdateEvent(room: msg.roomUpdate.room));
        break;
      case lk_rtc.SignalResponse_Message.connectionQuality:
        events.emit(SignalConnectionQualityUpdateEvent(updates: msg.connectionQuality.updates));
        break;
      case lk_rtc.SignalResponse_Message.leave:
        events.emit(SignalLeaveEvent(request: msg.leave));
        break;
      case lk_rtc.SignalResponse_Message.mute:
        events.emit(SignalRemoteMuteTrackEvent(sid: msg.mute.sid, muted: msg.mute.muted));
        break;
      case lk_rtc.SignalResponse_Message.streamStateUpdate:
        events.emit(SignalStreamStateUpdatedEvent(updates: msg.streamStateUpdate.streamStates));
        break;
      case lk_rtc.SignalResponse_Message.subscribedQualityUpdate:
        events.emit(
          SignalSubscribedQualityUpdatedEvent(
            trackSid: msg.subscribedQualityUpdate.trackSid,
            // ignore: deprecated_member_use_from_same_package
            subscribedQualities: msg.subscribedQualityUpdate.subscribedQualities,
            subscribedCodecs: msg.subscribedQualityUpdate.subscribedCodecs,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.subscriptionPermissionUpdate:
        events.emit(
          SignalSubscriptionPermissionUpdateEvent(
            participantSid: msg.subscriptionPermissionUpdate.participantSid,
            trackSid: msg.subscriptionPermissionUpdate.trackSid,
            allowed: msg.subscriptionPermissionUpdate.allowed,
          ),
        );
        break;
      case lk_rtc.SignalResponse_Message.refreshToken:
        events.emit(SignalTokenUpdatedEvent(token: msg.refreshToken));
        break;
      case lk_rtc.SignalResponse_Message.notSet:
        logger.info('signal message not set');
        break;
      case lk_rtc.SignalResponse_Message.pong:
        _pingCount++;
        _resetPingTimeout();
        break;
      case lk_rtc.SignalResponse_Message.pongResp:
        // GRAVIX (2026-10-13, network RTT): the socket's own timing when it has
        // one for this ping (the signal isolate's), else today's measurement
        final ts = msg.pongResp.lastPingTimestamp.toInt();
        final timed = _ws?.gravixPongRttMs(ts);
        _noteRtt(timed ?? DateTime.timestamp().millisecondsSinceEpoch - ts, networkOnly: timed != null);
        _pingCount++;
        _resetPingTimeout();
        break;
      case lk_rtc.SignalResponse_Message.reconnect:
        // GRAVIX (2026-10-13, first ping): the resume's cleanUp() stopped the
        // pings and only a JoinResponse started them again (upstream too), so a
        // resumed session never pinged: ping now and every interval again.
        if (_pingIntervalDuration != null && _pingTimeoutDuration != null) _startPingInterval(pingNow: true);
        events.emit(SignalReconnectResponseEvent(response: msg.reconnect));
        break;
      case lk_rtc.SignalResponse_Message.requestResponse:
        logger.fine('received request response: ${msg.requestResponse.reason}');
        events.emit(SignalRequestResponseEvent(response: msg.requestResponse));
        break;
      case lk_rtc.SignalResponse_Message.roomMoved:
        logger.fine('received room moved: ${msg.roomMoved.room.name}');
        if (msg.roomMoved.token.isNotEmpty) {
          events.emit(SignalTokenUpdatedEvent(token: msg.roomMoved.token));
        }
        events.emit(SignalRoomMovedEvent(response: msg.roomMoved));
        break;
      default:
        logger.warning('received unknown signal message');
    }
  }

  void _onSocketError(dynamic error) {
    logger.warning('received websocket error $error');
  }

  void _onSocketDispose() {
    // don't emit event's when reconnecting state
    logger.fine('SignalClient did disconnect ${_connectionState}');
    if (_connectionState == ConnectionState.reconnecting) {
      return;
    }
    _connectionState = ConnectionState.disconnected;
    events.emit(SignalDisconnectedEvent(reason: DisconnectReason.disconnected));
  }

  void _sendPing() {
    _lastPingAt = DateTime.timestamp();
    final now = DateTime.timestamp().millisecondsSinceEpoch;
    // Send both ping and pingReq for compatibility with old and new servers
    _sendRequest(lk_rtc.SignalRequest()..ping = Int64(now));
    _sendRequest(
      lk_rtc.SignalRequest()..pingReq = lk_rtc.Ping(timestamp: Int64(now), rtt: Int64(_rtt)),
      pingTimestamp: now,
    );
  }

  /// [pingNow]: also one ping right away (GRAVIX, 2026-10-13).
  void _startPingInterval({bool pingNow = false}) {
    _clearPingInterval();
    _resetPingTimeout();

    if (_pingIntervalDuration == null) {
      logger.warning('ping timeout duration not set');
      return;
    }

    _pingIntervalTimer ??= Timer.periodic(_pingIntervalDuration!, (_) => _sendPing());
    if (pingNow) _sendFirstPing();
  }

  /// GRAVIX (2026-10-13, first ping): sends the first ping now when the socket
  /// counts as connected, else when it does ([connect]).
  void _sendFirstPing() {
    if (_connectionState == ConnectionState.connected && _ws != null) {
      _firstPingPending = false;
      _sendPing();
    } else {
      _firstPingPending = true;
    }
  }

  void _clearPingInterval() {
    _clearPingTimeout();
    _pingIntervalTimer?.cancel();
    _pingIntervalTimer = null;
    _firstPingPending = false;
  }

  void _resetPingTimeout() {
    _clearPingTimeout();
    if (_pingTimeoutDuration == null) {
      logger.warning('ping timeout duration not set');
      return;
    }
    _pingTimeoutTimer ??= Timer(_pingTimeoutDuration!, () {
      logger.warning('ping timeout');
      _onSocketDispose();
    });
  }

  void _clearPingTimeout() {
    _pingTimeoutTimer?.cancel();
    _pingTimeoutTimer = null;
  }
}

extension SignalClientRequests on SignalClient {
  @internal
  void sendOffer(rtc.RTCSessionDescription offer) => _sendRequest(lk_rtc.SignalRequest(offer: offer.toPBType()));

  @internal
  void sendAnswer(rtc.RTCSessionDescription answer) => _sendRequest(lk_rtc.SignalRequest(answer: answer.toPBType()));

  @internal
  void sendIceCandidate(rtc.RTCIceCandidate candidate, lk_rtc.SignalTarget target) => _sendRequest(
    lk_rtc.SignalRequest(
      trickle: lk_rtc.TrickleRequest(candidateInit: candidate.toJson(), target: target),
    ),
  );

  @internal
  void sendMuteTrack(String trackSid, bool muted) => _sendRequest(
    lk_rtc.SignalRequest(
      mute: lk_rtc.MuteTrackRequest(sid: trackSid, muted: muted),
    ),
  );

  @internal
  void sendAddTrack(lk_rtc.AddTrackRequest req) => _sendRequest(lk_rtc.SignalRequest(addTrack: req));

  @internal
  int sendUpdateLocalMetadata(lk_rtc.UpdateParticipantMetadata metadata) {
    final requestId = getNextRequestId();
    metadata.requestId = requestId;
    _sendRequest(lk_rtc.SignalRequest(updateMetadata: metadata));
    return requestId;
  }

  @internal
  void sendUpdateTrackSettings(lk_rtc.UpdateTrackSettings settings) =>
      _sendRequest(lk_rtc.SignalRequest(trackSetting: settings));

  @internal
  void sendUpdateSubscription(lk_rtc.UpdateSubscription subscription) =>
      _sendRequest(lk_rtc.SignalRequest(subscription: subscription));

  @internal
  void sendUpdateSubscriptionPermissions({
    required bool allParticipants,
    required Iterable<lk_rtc.TrackPermission> trackPermissions,
  }) => _sendRequest(
    lk_rtc.SignalRequest(
      subscriptionPermission: lk_rtc.SubscriptionPermission(
        allParticipants: allParticipants,
        trackPermissions: trackPermissions,
      ),
    ),
  );

  @internal
  void sendSyncState({
    required lk_rtc.SessionDescription? answer,
    required lk_rtc.SessionDescription? offer,
    required lk_rtc.UpdateSubscription subscription,
    required Iterable<lk_rtc.TrackPublishedResponse>? publishTracks,
    required Iterable<lk_rtc.DataChannelInfo>? dataChannelInfo,
    required List<String> trackSidsDisabled,
    List<lk_rtc.DataChannelReceiveState>? dataChannelReceiveStates,
  }) => _sendRequest(
    lk_rtc.SignalRequest(
      syncState: lk_rtc.SyncState(
        answer: answer,
        offer: offer,
        subscription: subscription,
        publishTracks: publishTracks,
        dataChannels: dataChannelInfo,
        trackSidsDisabled: trackSidsDisabled,
        datachannelReceiveStates: dataChannelReceiveStates,
      ),
    ),
  );

  @internal
  void sendSimulateScenario({
    int? speakerUpdate,
    bool? nodeFailure,
    bool? migration,
    bool? serverLeave,
    bool? switchCandidate,
  }) => _sendRequest(
    lk_rtc.SignalRequest(
      simulate: lk_rtc.SimulateScenario(
        speakerUpdate: speakerUpdate,
        nodeFailure: nodeFailure,
        migration: migration,
        serverLeave: serverLeave,
        switchCandidateProtocol: (switchCandidate != null && switchCandidate) ? lk_rtc.CandidateProtocol.TCP : null,
      ),
    ),
  );
}

// private methods
extension on lk_rtc.SignalRequest {
  // returns if this request can be queued
  bool _canQueue() => ![
    // list of types that cannot be queued
    lk_rtc.SignalRequest_Message.syncState,
    lk_rtc.SignalRequest_Message.trickle,
    lk_rtc.SignalRequest_Message.answer,
    lk_rtc.SignalRequest_Message.simulate,
  ].contains(whichMessage());
}

// internal methods
extension SignalClientInternalMethods on SignalClient {
  @internal
  void sendQueuedRequests() {
    // queue is empty
    if (_queue.isEmpty) return;
    // send requests
    final queueCopy = List.of(_queue);
    _queue.clear();
    for (final request in queueCopy) {
      _sendRequest(request, enqueueIfReconnecting: false);
    }
  }

  @internal
  void clearQueue() => _queue.clear();
}

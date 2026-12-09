import 'dart:async';

import 'package:audio_session/audio_session.dart';
import 'package:collection/collection.dart'; // firstOrNull
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCPeerConnection, RTCPeerConnectionState;
import 'package:uuid/uuid.dart';

import '../audio/gravix_audio_host.dart';
import '../audio/gravix_audio_routing.dart';
import '../audio/gravix_recordable_playout.dart';
import '../audio/gravix_early_call_audio.dart';
import '../backend/gravix_token_provider.dart';
import '../beauty/gravix_beauty_filter.dart';
import '../beauty/gravix_video_effect.dart';
import '../connect/gravix_viewer_fast_start.dart' show GravixViewerFastStart;
import '../connect/gravix_analytics.dart';
import '../connect/gravix_auto_region.dart';
import '../connect/gravix_region_snapshot.dart' show kGravixRegionSnapshot;
import '../connect/gravix_connection_report.dart';
import '../connect/gravix_fast_join.dart';
import '../connect/gravix_join_phases.dart';
import '../connect/gravix_join_timeline.dart';
import '../connect/gravix_join_timeline_log.dart';
import '../connect/gravix_prewarm.dart';
import '../connect/gravix_early_signal.dart';
import '../connect/gravix_init_measure.dart';
import '../connect/gravix_region_cache.dart';
import '../connect/gravix_region_failover.dart' show gravixNormalizeRegionUrl, gravixRegionOfUrl;
import '../connect/gravix_region_join_wait.dart';
import '../connect/gravix_region_media.dart';
import '../connect/gravix_restart_strategy.dart';
import '../connect/gravix_region_prober.dart';
import '../connect/gravix_region_report.dart';
import '../connect/gravix_region_selection.dart' show GravixAwayRttWatch, GravixRegionHomeGuard;
import '../connect/gravix_standby.dart';
import 'gravix_audio_first.dart' show audioFirstSampleFromStats;
import '../music/gravix_music_controller.dart';
import '../music/gravix_room_music.dart';
import '../noise/gravix_noise_controller.dart' show GravixNoiseSuppression;
import '../noise/gravix_noise_options.dart' show GravixNoiseSuppressionOptions;
import '../rtc_core/gravix_client.dart';
import '../rtc_core/src/support/http_client.dart' show sdkHttpHead;
import '../rtc_core/src/support/region_url_provider.dart' show toHttpUrl;
import '../rtc_core/src/support/websocket/standby.dart';
import 'gravix_data_saver.dart';
import 'gravix_diagnostics.dart';
import 'gravix_ping.dart';
import 'gravix_red_mode.dart';
import 'gravix_singer_mode.dart';
import '../noise/gravix_noise_native.dart' show GravixNoiseNative;
import '../large_room/gravix_publish_presets.dart' show GravixPublishPresets;
import '../rtc_core/src/track/local/engine_mic_mute.dart' show GravixEngineMicMute;
import '../rtc_core/src/track/local/mic_republish.dart';
import '../rtc_core/src/internal/events.dart'
    show
        EngineJoinMicPublishedEvent,
        LocalTrackOptionsUpdatedEvent,
        EngineJoinResponseEvent,
        EnginePeerStateUpdatedEvent,
        SignalConnectedEvent,
        SignalConnectingEvent,
        EngineTrackAddedEvent,
        SignalJoinResponseEvent,
        SignalOfferEvent,
        SignalParticipantUpdateEvent;
import '../gravix_log.dart';

/// ════════════════════════════════════════════════════════════════════════════
///  GravixRoomService — ONE service for ALL room/call work in the app.
/// ════════════════════════════════════════════════════════════════════════════
///
/// Used by the audio room, video room, and multi-room. It replaces the legacy
/// Agora `RtcEngine` everywhere. Nothing about Parse / LiveQuery / seats /
/// gifts / PK lives here — this layer is pure RTC transport.
///
/// State management is agnostic: every observable field is a [ValueNotifier],
/// so apps built on GetX, BLoC, Riverpod, or plain `StatefulWidget`s can
/// subscribe however they like. Instantiate it with whatever DI the app
/// already uses and call [dispose] when the app tears down.
///
/// ── Why a single service ─────────────────────────────────────────────────────
/// The RTC core gives you ONE `Room` object. This service is the direct
/// equivalent: one `Room` at a time, one set of event callbacks, one
/// mic/role API. Each room screen calls `connect(...)` on entry and
/// `disconnect()` on exit and wires its callbacks. Video rooms additionally
/// use the video helpers at the bottom; audio rooms ignore them.
///
/// ── Identity model (IMPORTANT) ───────────────────────────────────────────────
/// Users are identified by an integer `uid` across the app (CohostList
/// ['userId'], BlockListUids, activeSpeakers as a Set, etc.). The room
/// `identity` is therefore the uid as a string: identity == uid.toString().
/// The token server MUST set the same identity. Events here parse identity
/// back to a String uid so the rest of the app code is unchanged.
///
/// ── Roles ────────────────────────────────────────────────────────────────────
/// Publishing vs not publishing: there is no role call — you just enable or
/// disable the mic (or camera). The PERMISSION to publish comes from the token
/// (canPublish), granted server-side. A listener token has canPublish=false;
/// a host/cohost token has canPublish=true. To promote a viewer to speaker
/// mid-room: reconnect with a publish-token (see [reconnectWithToken]) or have
/// the server call its participant-update API.
///
/// ── Optional layers ──────────────────────────────────────────────────────────
/// - [roomMusic]: room music (a local file mixed into the published mic), bound
///   to each room this service connects; [music] is its low-level bridge.
/// - [videoEffect]: an optional [GravixVideoEffect] (beauty, blur, …) on the
///   local camera track: the built-in `GravixBeautyEffect` or a third-party
///   one. [videoEffects] runs several in order (at most one camera owner).
///   None by default: the service then calls no effect code and
///   [videoEffectActive] stays false.
class GravixRoomService implements GravixAudioHost {
  GravixRoomService({
    GravixLogLevel? logLevel,
    GravixVideoEffect? videoEffect,
    List<GravixVideoEffect>? videoEffects,
    @Deprecated('Pass videoEffect: (a GravixVideoEffect). Removal no earlier than 2027-09.') GravixBeautyFilter? beauty,
    GravixMusicController? music,
    GravixRoomMusic? roomMusic,
    this.analytics,
    this.reconnectPolicy,
    this.connectOptions,
    this.recovery = const GravixRecoveryOptions(),
    this.regionWait = kGravixJoinMeasureWait,
    this.noiseSuppression = const GravixNoiseSuppressionOptions(),
    this.muteReleasesMic = true,
    this.recordableAudio = false,
    bool videoEffectActiveFollowsEnabled = true,
    this.videoEffectIdleRelease,
    this.mutedMusicNotSpeaking = true,
    GravixRegionProber? regionProber,
    GravixRegionDecisionCache? regionDecisionCache,
    @visibleForTesting Future<void> Function(Room room, String url, String token)? connectRoom,
    @visibleForTesting Room Function(RoomOptions options)? createRoom,
    @visibleForTesting Future<void> Function(String httpUrl)? prepareConnection,
    @visibleForTesting Future<bool> Function()? requestMicPermission,
    @visibleForTesting Future<void> Function(bool enabled)? applyMic,
    @visibleForTesting Future<LocalAudioTrack> Function(AudioCaptureOptions options)? createMicTrack,
    @visibleForTesting GravixRecordablePlayout? recordablePlayout,
  }) : _applyMic = applyMic,
       _recordable = recordablePlayout ?? GravixRecordablePlayout(),
       _createMicTrackSeam = createMicTrack,
       _prepareConnection = prepareConnection ?? _defaultPrepareConnection,
       _requestMicPermission = requestMicPermission ?? _defaultRequestMicPermission,
       assert(videoEffect == null || beauty == null, 'pass videoEffect OR the deprecated beauty, not both'),
       assert(
         videoEffects == null || (videoEffect == null && beauty == null),
         'pass videoEffects OR videoEffect, not both',
       ),
       _effect = GravixVideoEffectBinding(switch (videoEffects) {
         final List<GravixVideoEffect> l when l.length > 1 => GravixVideoEffectChain(l),
         final List<GravixVideoEffect> l when l.length == 1 => l.single,
         _ => videoEffect ?? (beauty == null ? null : GravixBeautyFilterEffect(beauty)),
       }, activeFollowsEnabled: videoEffectActiveFollowsEnabled),
       music = music ?? GravixMusicController(),
       roomMusic = roomMusic ?? GravixRoomMusic(null),
       _regionProber = regionProber ?? GravixRegionProber(),
       _regionCache = regionDecisionCache ?? GravixRegionDecisionCache.shared,
       _connectRoomSeam = connectRoom,
       _createRoomSeam = createRoom {
    // The SDK's log level (default off in a release build): see GravixLog.
    if (logLevel != null) GravixLog.level = logLevel;
    this.roomMusic.gravixMicProfileHeld = () => _singer.active;
    GravixNoiseSuppression.instance.gravixProcessingHeld = () => _singer.active;
  }

  // ══ SINGER MODE (2026-11-20) ═══════════════════════════════════════════════

  late final GravixSingerModeController _singer = GravixSingerModeController(
    mic: () {
      final local = localParticipant;
      final t = local?.getTrackPublicationBySource(TrackSource.microphone)?.track;
      if (local == null || t is! LocalAudioTrack) return null;
      final room = _room;
      return GravixSingerTrackMic(
        local,
        t,
        // still this room, connected and not leaving (0.4.12)
        stillWanted: () => identical(_room, room) && (room?.gravixCanRepublish ?? false),
      );
    },
    music: () => GravixSingerRoomMusicHooks(roomMusic),
    native: (on, options) async {
      final r = await GravixNoiseNative.setSingerMode(
        on,
        (options?.captureSource ?? GravixSingerCaptureSource.keep).name,
        options: options,
      );
      return r != null && r['ok'] == true;
    },
    defaults: () => (
      processing: GravixNoiseSuppression.instance.adjustCapture(_audioCaptureOptions).processing,
      dtx: _dtx,
      bitrate: _micBaseBitrate,
    ),
  );

  /// Singer / music mode for the published microphone: an explicit opt-in for
  /// singers and live-stream sound cards (V8-type cards, a mixer). Runtime,
  /// mid-room, on or off at any time (also together with a room music preset
  /// such as karaoke); stays on across rooms until switched off.
  ///
  /// On: our noise suppression, AGC and pause expander off (only the limiter
  /// near clip), WebRTC's NS/AGC/high-pass off and echo cancellation off unless
  /// [GravixSingerOptions.echoCancellation], the phone's platform effects off,
  /// Android capture from [GravixSingerOptions.captureSource] (MIC) instead of
  /// the call path, the sender at [GravixSingerOptions.maxBitrate] (96 kbps),
  /// Opus DTX off. The audio device module is not rebuilt; only the DTX change
  /// republishes the microphone (a ~100-300 ms gap, a new track for the
  /// listeners; [GravixSingerOptions.disableDtx] false skips it), and the
  /// Android capture source change restarts the recorder (tens to a few
  /// hundred ms). Not changed: the capture rate (fixed when WebRTC
  /// initialises: 48 kHz in the standard scenario, 16 kHz under
  /// GravixAudioScenario.chatRoom) and the audio mode (the audio session's:
  /// AudioManager.setAudioSessionOptions).
  ///
  /// Echo: with echo cancellation off the loudspeaker's sound reaches the
  /// microphone and the room hears itself. Meant for headphones / a sound
  /// card's monitor; on the loudspeaker pass `echoCancellation: true`. Never
  /// switched on by the SDK (not on a wired route either).
  Future<GravixSingerModeState> setSingerMode(bool on, {GravixSingerOptions options = const GravixSingerOptions()}) {
    gravixDebugPrint('singer mode -> ${on ? options : 'off'}');
    return _singer.set(on, options).then((s) {
      gravixDebugPrint('singer mode: $s');
      return s;
    });
  }

  /// Singer mode is on ([setSingerMode]).
  bool get singerMode => _singer.active;

  /// Singer mode's options while it is on.
  GravixSingerOptions? get singerOptions => _singer.options;

  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _becomingNoisySub;
  bool _wasMicEnabledBeforeInterruption = false;

  // ══ v2 AUDIO ROUTING (GravixAudioRouting.v2) ═══════════════════════════════
  // Everything below is inert while the flag is false; the v1 path above and
  // in _configureAudioSession is then byte-for-byte unchanged.

  /// Captured once per connect, so a mid-room flag flip cannot leave the
  /// service half-wired (v2 started but torn down on the v1 path, or worse).
  bool _v2Active = false;

  bool _appBackgrounded = false;

  /// Tell the routing stack the app went to / came back from the background.
  ///
  /// The session guard stands down while backgrounded: an app that released
  /// the audio session on purpose so other apps can record is *supposed* to be
  /// in `MODE_NORMAL`, and "repairing" that would grab the session straight
  /// back. The SDK installs no lifecycle observer of its own — call this from
  /// the app's `didChangeAppLifecycleState` — except while the Android call
  /// foreground service is enabled for the connect ([GravixForegroundService]):
  /// then the SDK forwards it (calling it from the app as well is harmless).
  ///
  /// No-op unless [GravixAudioRouting.v2] is on.
  void setAppBackgrounded(bool backgrounded) {
    _appBackgrounded = backgrounded;
    // the data saver (video rooms): a camera publication lost in the background
    // is restored now, and the stale score of the paused camera is ignored
    if (!backgrounded && _room != null) unawaited(_dataSaver.onForeground());
    if (!_v2Active) return;
    if (!backgrounded) {
      // Coming back to the foreground is one of the moments another app's call
      // most often has just ended.
      GravixAudioRouting.foreignCall.probeSoon();
      GravixAudioRouting.routeManager.applyAfterTrackStart(reason: 'foreground');
    }
  }

  @override
  bool get isRoomConnected => isConnected.value;

  @override
  bool get appBackgrounded => _appBackgrounded;

  /// Something is actually playing or capturing. Android resets an IDLE
  /// communication-mode owner to `MODE_NORMAL` after ~6s, and the guard must
  /// not read that as a dead session — see [GravixAndroidAudioSessionGuard].
  @override
  bool get audioFlowing {
    if (!isConnected.value) return false;
    if (!isMicMuted.value) return true;
    final room = _room;
    if (room == null) return false;
    for (final p in room.remoteParticipants.values) {
      for (final pub in p.audioTrackPublications) {
        if (pub.subscribed && !pub.muted) return true;
      }
    }
    return false;
  }

  /// The room plays on the media profile right now: a listener with
  /// [recordableAudio] (0.14.0). False otherwise: the voice-communication
  /// profile, whose `MODE_IN_COMMUNICATION` the session guard checks.
  @override
  bool get recordableRoomAudio => recordableAudio && _recordable.mediaNow;

  Room? _room;
  Timer? _statsTimer; // debug video stats loop

  // ══ AUTO DATA-SAVER (host uplink protection) ═══════════════════════════════
  // Simulcast serves weak VIEWERS; this protects weak HOSTS: see
  // [GravixDataSaver] (poor/lost for ≥10s → low-data profile, excellent for
  // ≥45s → normal profile, 60s minimum gap between switches). Since
  // 2026-10-11 (recovery.hostCameraGuard) the switch is in place, paused
  // cameras / a backgrounded app are not read as a poor network, and a lost
  // camera publication is restored.
  final ValueNotifier<bool> lowDataActive = ValueNotifier<bool>(false);
  late final GravixDataSaver _dataSaver = GravixDataSaver(
    room: () => _room,
    cameraEnabled: isCameraEnabled,
    lowDataActive: lowDataActive,
    publishOptions: _videoPublishOptions,
    inForeground: () => gravixHostInForeground(appBackgrounded: _appBackgrounded, state: _lifecycleState()),
    reopenCamera: _reopenCamera,
    guard: recovery.hostCameraGuard,
    onEvent: _onDataSaverEvent,
  );

  @visibleForTesting
  GravixDataSaver get debugDataSaver => _dataSaver;

  /// The data saver's last event: a profile switch, a failed one (and its
  /// rollback), a restored or lost camera publication. Null until the first.
  final ValueNotifier<GravixDataSaverEvent?> dataSaverEvent = ValueNotifier<GravixDataSaverEvent?>(null);

  /// Called with every [dataSaverEvent].
  void Function(GravixDataSaverEvent event)? onDataSaverEvent;

  void _onDataSaverEvent(GravixDataSaverEvent event) {
    gravixDebugPrint('📶 data-saver event: $event');
    if (_disposed) return;
    dataSaverEvent.value = event;
    onDataSaverEvent?.call(event);
  }

  static AppLifecycleState? _lifecycleState() {
    try {
      return WidgetsBinding.instance.lifecycleState;
    } catch (_) {
      return null;
    }
  }

  /// A fresh camera capture, published (the camera-on path). The data saver's
  /// restore and rollback: the old track is disposed or its publication gone.
  Future<bool> _reopenCamera() async {
    final swap = _effectSwap;
    if (swap != null) await swap;
    await _setCameraEnabledNow(true);
    return localParticipant?.getTrackPublicationBySource(TrackSource.camera) != null;
  }

  /// Background-music mixing bridge. Playback
  /// (start/pause/resume/stop/seek/volume) is app-controlled through this
  /// field; the native callback is installed automatically on connect.
  final GravixMusicController music;

  /// Room music for the connected room: `start`, `pause`, `stop`, volumes,
  /// ducking, loop and a state listenable. Re-bound to every room this service
  /// connects; a disconnect stops the music. See [GravixRoomMusic].
  final GravixRoomMusic roomMusic;

  /// How the engine backs off (and when it gives up) after the connection is
  /// lost mid-session. Null = the SDK default ([DefaultReconnectPolicy]).
  final ReconnectPolicy? reconnectPolicy;

  /// Join-report upload to a Gravix analytics collector (ANALYTICS_CONTRACT §2).
  /// Null = off (the default). A connect's `analyticsUrl:` overrides it for that
  /// join. The upload never delays or fails a join.
  final GravixAnalytics? analytics;

  /// The report of the current join, held until its timeline is final when the
  /// join records one (first audio, [kGravixFirstAudioTimeout], or disconnect —
  /// whichever comes first), so the upload can carry it.
  ({GravixAnalytics sink, String token, GravixJoinAnalyticsReport report})? _pendingAnalytics;

  /// Uploads made by this service, for tests. Completed uploads only.
  @visibleForTesting
  Future<bool>? debugLastAnalyticsUpload;

  void _queueJoinAnalytics(GravixAnalytics? sink, String token, GravixJoinAnalyticsReport report) {
    if (sink == null) return;
    // Anything still held belongs to an earlier join: send it as it is.
    _flushJoinAnalytics(null);
    // Sent at once, like the React SDK's report: waiting for the join timeline
    // (up to kGravixFirstAudioTimeout) lost the report whenever the app was closed
    // in that window. A timeline that has already been emitted still rides along.
    final t = joinTimeline.value?.connectionId == report.connectionId ? joinTimeline.value : null;
    debugLastAnalyticsUpload = sink.reportJoin(report.withTimeline(t?.toJson()), token: token);
  }

  void _flushJoinAnalytics(GravixJoinTimeline? timeline) {
    final p = _pendingAnalytics;
    if (p == null) return;
    _pendingAnalytics = null;
    debugLastAnalyticsUpload = p.sink.reportJoin(p.report.withTimeline(timeline?.toJson()), token: p.token);
  }

  /// The local-camera effect hook; see [GravixVideoEffect].
  final GravixVideoEffectBinding _effect;

  /// The effect passed to the constructor (a deprecated `beauty:` filter shows
  /// up wrapped in a [GravixBeautyFilterEffect]); null when none.
  GravixVideoEffect? get videoEffect => _effect.effect;

  /// True while [videoEffect] changes the live camera picture: it is attached
  /// to the camera track ([videoEffectAttached]) AND enabled
  /// ([setVideoEffectEnabled]). Always false with no effect, with the camera
  /// off, or when the effect's native side is missing.
  ///
  /// 0.12.3: false while the effect is disabled. Up to 0.12.2 it stayed true
  /// (it meant "attached"); `videoEffectActiveFollowsEnabled: false` is that
  /// behaviour and the rollback.
  ValueListenable<bool> get videoEffectActive => _effect.active;

  /// True while [videoEffect] is attached to the live camera track (its
  /// `attach` answered true), enabled or not: a disabled effect is bypassed but
  /// stays ready, so a re-enable is instant. Show a beauty on/off control from
  /// this one.
  ValueListenable<bool> get videoEffectAttached => _effect.attached;

  /// Turn [videoEffect] on/off. Remembered and applied at the next attach when
  /// the camera is off.
  ///
  /// Off is a bypass: the picture is the plain camera at once, and on again
  /// takes about one frame with `GravixBeautyEffect`. A camera
  /// owner (`GravixBeautyEffect`) keeps its engine running while bypassed (the
  /// camera, face tracker and frame copy), so off saves no CPU by itself; see
  /// [videoEffectIdleRelease] for that.
  Future<void> setVideoEffectEnabled(bool enabled) async {
    await _effect.setEnabled(enabled);
    _scheduleEffectIdleRelease(enabled);
    if (enabled && _effectReleased) await _serialEffectSwap(_reclaimEffectCameraNow);
  }

  /// Effect-specific parameters for [videoEffect]. The service remembers the
  /// LAST map and sends it again after every attach. An effect whose maps are
  /// partial updates keeps its own merged copy (`GravixBeautyEffect` does:
  /// see its `mergeParams`).
  Future<void> setVideoEffectParams(Map<String, Object?> params) => _effect.setParams(params);

  /// How long a camera-owner effect (`GravixBeautyEffect`) may stay disabled
  /// before the service closes its camera engine and hands the room's camera
  /// to the normal camera, to save the engine's CPU and memory (0.12.3, opt-in;
  /// null = never, the default and the 0.12.2 behaviour).
  ///
  /// The cost: the camera track is unpublished and published again (viewers
  /// see a short gap, about 0.3–1 s), and the next [setVideoEffectEnabled]
  /// `(true)` does the same back to the effect camera (hundreds of ms instead
  /// of one frame). While released, [videoEffectAttached] is false and a camera
  /// turned on opens the normal camera, also in the next room (the released
  /// state lasts until [setVideoEffectEnabled]`(true)`). Ignored without a
  /// camera owner. Use
  /// seconds (e.g. 30 s): while a camera call or a rejoin is under way the
  /// service checks again at this interval.
  final Duration? videoEffectIdleRelease;

  Timer? _effectIdleTimer;
  bool _effectReleased = false;
  int _cameraCalls = 0; // public setCameraEnabled calls: a swap in flight yields to the app
  String? _ownerTrackId; // the track the camera owner last opened
  int _effectReleaseFailures = 0; // releases whose normal camera did not open (stops retrying at 2)

  /// A swap in flight; app camera calls, the data saver's reopen and a leave wait for it.
  Future<void>? _effectSwap;

  bool _ownerCameraPublished() {
    final id = localParticipant?.getTrackPublicationBySource(TrackSource.camera)?.track?.mediaStreamTrack.id;
    return id != null && id == _ownerTrackId;
  }

  void _scheduleEffectIdleRelease(bool enabled) {
    _effectIdleTimer?.cancel();
    _effectIdleTimer = null;
    final idle = videoEffectIdleRelease;
    if (enabled || idle == null || _disposed || _effect.cameraOwner == null || _effectReleased) return;
    _effectIdleTimer = Timer(idle, () => unawaited(_serialEffectSwap(_releaseEffectCameraNow)));
  }

  /// One swap at a time; each step decides on the state it finds when it runs.
  Future<void> _serialEffectSwap(Future<void> Function() step) async {
    final done = Completer<void>();
    final before = _effectSwap;
    _effectSwap = done.future;
    try {
      if (before != null) await before;
      await step();
    } catch (e) {
      gravixDebugPrint('video effect camera swap failed: $e');
    } finally {
      if (identical(_effectSwap, done.future)) _effectSwap = null;
      done.complete();
    }
  }

  /// The idle time passed: the owner's camera closed, the normal camera published in its place
  /// (isCameraEnabled stays true).
  // a swap step goes on only while the room it started in is still joined
  bool _swapStale(Room? room) => _disposed || room == null || !identical(_room, room) || room.gravixIsLeaving;

  Future<void> _releaseEffectCameraNow() async {
    _effectIdleTimer = null;
    if (_disposed || _effect.enabled || _effectReleased || videoEffectIdleRelease == null) return;
    final room = _room;
    final local = localParticipant;
    final pub = local?.getTrackPublicationBySource(TrackSource.camera);
    final busy = _ownedCameraInFlight > 0 || (local?.gravixRepublishPending(TrackSource.camera) ?? false);
    if (pub == null && !isCameraEnabled.value && !busy) {
      _effectReleased = true; // camera off: the next camera on is the normal one
      return;
    }
    if (busy || !_ownerCameraPublished()) {
      // a camera call or a rejoin under way: try again later; a normal camera (the owner declined): nothing to save
      if (pub == null || busy) _scheduleEffectIdleRelease(false);
      return;
    }
    if (_swapStale(room)) return;
    gravixDebugPrint(
      'video effect "${_effect.effect?.name}" disabled for ${videoEffectIdleRelease!.inMilliseconds} ms: normal camera',
    );
    _effectReleased = true;
    final calls = _cameraCalls;
    try {
      _ownerTrackId = null;
      if (pub?.sid != null) await local!.removePublishedTrack(pub!.sid);
      if (_effect.target != null) {
        await _effect.onCameraStopped(); // the owner's detach closes its camera
      } else {
        try {
          await _effect.cameraOwner?.detach(); // published but not yet attached: close it directly
        } catch (e) {
          gravixDebugPrint('video effect release: detach failed: $e');
        }
      }
    } finally {
      _markEffectCamera(false); // closed (or failing): the normal camera below may open
    }
    // the app set the camera meanwhile (its call decides), or the room is leaving
    if (calls != _cameraCalls || _swapStale(room)) return;
    await _setCameraEnabledNow(true); // the owner declines while released: the normal camera
    if (!_swapStale(room) && localParticipant?.getTrackPublicationBySource(TrackSource.camera) == null) {
      gravixDebugPrint('video effect release: the normal camera did not open; the effect camera again');
      _effectReleased = false;
      await _setCameraEnabledNow(true);
      // still disabled: try once more later, then leave the effect camera on (no gap every period)
      if (!_swapStale(room) && ++_effectReleaseFailures < 2) _scheduleEffectIdleRelease(_effect.enabled);
      return;
    }
    if (!_swapStale(room) && localParticipant?.getTrackPublicationBySource(TrackSource.camera) != null) {
      _effectReleaseFailures = 0;
    }
  }

  /// Enabled again after a release: the effect's camera back in place of the normal one.
  Future<void> _reclaimEffectCameraNow() async {
    if (!_effect.enabled || !_effectReleased) return; // disabled again meanwhile: stays released
    _effectReleased = false;
    // a normal camera-on still in flight queues _putOwnerCameraBackNow when it ends (wasReleased)
    await _putOwnerCameraBackNow();
  }

  /// The normal camera is published while the effect is enabled and not released: the effect's
  /// camera in its place.
  Future<void> _putOwnerCameraBackNow() async {
    final room = _room;
    final local = localParticipant;
    final pub = local?.getTrackPublicationBySource(TrackSource.camera);
    if (_swapStale(room) || local == null || !_effect.enabled || _effectReleased) return;
    if (!isCameraEnabled.value || pub == null || _ownerCameraPublished()) return;
    final calls = _cameraCalls;
    // the normal camera's off only mutes it (it stays published): unpublish it, so the
    // effect opens a fresh camera instead of finding this publication
    await local.removePublishedTrack(pub.sid);
    await _effect.onCameraStopped();
    if (calls != _cameraCalls || _swapStale(room)) return;
    await _setCameraEnabledNow(true);
    if (calls == _cameraCalls &&
        !_swapStale(room) &&
        localParticipant?.getTrackPublicationBySource(TrackSource.camera) == null) {
      // the effect's camera did not open: the normal camera again, not a dark one (the next camera on
      // tries the effect again)
      gravixDebugPrint('video effect camera restore failed: back to the normal camera');
      _effectReleased = true;
      try {
        await _setCameraEnabledNow(true);
      } finally {
        _effectReleased = false;
      }
    }
  }

  bool _disposed = false;

  // ══ PROBE-RACE CONNECT (connect(regionProbe: true)) ════════════════════════
  final GravixRegionProber _regionProber;
  final GravixRegionDecisionCache _regionCache;

  /// The one place a url becomes a connection. A seam so the connect ladder can be
  /// tested without a transport.
  final Future<void> Function(Room room, String url, String token)? _connectRoomSeam;
  final Room Function(RoomOptions options)? _createRoomSeam;

  Future<void> _connectRoom(Room room, String url, String token) {
    room.gravixUrlChosen = true; // 0.12.5: [url] is this service's pick (or a ladder rung)
    // round 3 (REVIEW H2): this service walks the region ladder (gravixConnectWithLadder), so the
    // Room under each rung must not walk a second one (round 2's nested ladders)
    room.gravixLadderOwnedByCaller = true;
    return _connectRoomSeam?.call(room, url, token) ??
        room.connect(
          url,
          token,
          connectOptions: _attemptConnectOptions ?? connectOptions,
          joinMicrophone: _attemptJoinMic,
        );
  }

  /// GRAVIX (0.4.15): region failover, resume and rejoin behaviour of every room
  /// this service joins ([RoomOptions.recovery]). `GravixRecoveryOptions.legacy`
  /// = the 0.4.14 behaviour.
  final GravixRecoveryOptions recovery;

  /// GRAVIX (0.9.0): how long a connect waits for the start-up region measurement
  /// (gravixStartRegionMeasurement) when nothing fresh is measured for this
  /// network: a run in flight is waited for, or one is started (not when the
  /// last ended under 30 s ago). No measurement started by the app: no wait.
  /// Duration.zero: no wait. See gravix_region_join_wait.dart.
  final Duration regionWait;

  /// GRAVIX (2026-10-21): on-device noise suppression of the microphone
  /// ([RoomOptions.noiseSuppression]); configured before the mic track is
  /// created. ON by default (mode auto); off: [GravixNoiseSuppressionOptions.off]
  /// (WebRTC's own NS). An explicit `null` leaves the noise suppression as it is
  /// (off when never configured). Runtime changes:
  /// `GravixNoiseSuppression.instance.setMode`.
  final GravixNoiseSuppressionOptions? noiseSuppression;

  /// Whether a microphone mute stops the capture (0.12.1, default true).
  ///
  /// True: the recorder is released on mute (the OS microphone indicator goes
  /// off) and reopened on unmute, about 100-300 ms. Nothing can reach the room
  /// while muted. While room music plays (Android, 0.12.2) the music keeps
  /// going for the room with the hardware microphone closed
  /// ([GravixMusicOptions.continueWhileMicReleased]; false there silences the
  /// voice and the music, as in 0.12.1).
  ///
  /// False is the 0.12.0 behaviour and the rollback: the capture keeps running
  /// and the audio device module zeroes the voice (Android), so unmute is
  /// instant and room music continues under a mute
  /// ([GravixMusicOptions.continueWhileMicMuted]).
  final bool muteReleasesMic;

  /// Screen recordings capture the room's audio (0.14.0, opt-in, Android; off
  /// = exactly the 0.13 behaviour).
  ///
  /// Android's playback capture (a screen recorder's "internal audio") never
  /// records voice-communication audio, and the room plays on that profile so
  /// the platform echo cancellation works. With this on, a listener (the
  /// microphone off) plays the room as media (USAGE_MEDIA, capture allowed,
  /// `MODE_NORMAL`: the speaker or the headset, the media volume), which a
  /// recorder captures; turning the microphone on (a seat) switches back to the
  /// voice-communication profile before the capture opens, and turning it off
  /// returns to media after ~1.2 s. Each switch restarts the playout in place
  /// (a short gap) and moves the volume keys between the call and the media
  /// volume. A seat's audio is still not recordable. The app manifest must not
  /// set `android:allowAudioPlaybackCapture="false"`. iOS: unchanged (a
  /// listener already plays on the playback category).
  final bool recordableAudio;

  final GravixRecordablePlayout _recordable;

  @visibleForTesting
  GravixRecordablePlayout get debugRecordablePlayout => _recordable;

  /// A participant whose microphone is muted while room music keeps playing for the room
  /// (Android) is not in [activeSpeakers] (0.12.3, default true): the room's speaker levels under
  /// that mute are the song's. The muted host tells the others in a participant attribute
  /// (`kGravixVoiceMutedAttribute`); listeners on an SDK before 0.12.3 still see it speaking.
  /// False is the rollback (`RoomOptions.gravixMutedMusicNotSpeaking`): no attribute, the
  /// speakers as the server reports them (0.12.2).
  final bool mutedMusicNotSpeaking;

  /// The core's connect options for every join of this service: timeouts and
  /// the join retry (`ConnectOptions.joinRetries`, default 2 retries;
  /// `ConnectOptions(joinRetries: 0)` = the 0.4.12 single attempt). Null = the
  /// defaults. With a region ladder (several urls) only the LAST url retries;
  /// the urls before it hand a failure to the next url instead.
  final ConnectOptions? connectOptions;

  /// The options of the ladder attempt in flight (null = [connectOptions]).
  ConnectOptions? _attemptConnectOptions;

  @visibleForTesting
  ConnectOptions? get debugAttemptConnectOptions => _attemptConnectOptions;

  /// The microphone the join in flight publishes inside the join
  /// (connect's `publishMicOnJoin`); null otherwise.
  GravixJoinMicrophone? _attemptJoinMic;

  @visibleForTesting
  GravixJoinMicrophone? get debugAttemptJoinMicrophone => _attemptJoinMic;

  final Future<LocalAudioTrack> Function(AudioCaptureOptions options)? _createMicTrackSeam;

  /// GRAVIX(0.4.13): the Room a connect() is joining, until it is connected or
  /// has failed; disconnect() marks it as left so its join stops retrying.
  Room? _joiningRoom;

  /// disconnect() (or a connect() for another session) came while the current
  /// connect() was joining.
  bool _joinLeaveRequested = false;

  void _abandonJoining() {
    // also before the join has a Room (region probe, audio session): its ladder
    // then dials nothing (the connect's own leading disconnect() clears this)
    if (_connectInFlight != null) _joinLeaveRequested = true;
    final joining = _joiningRoom;
    if (joining != null && !identical(joining, _room)) {
      _joinLeaveRequested = true;
      joining.gravixMarkLeaving();
    }
  }

  /// True while (and after) a connect() that has more than one url to try. A
  /// failed ladder attempt makes the core emit RoomDisconnectedEvent(joinFailure);
  /// passing that on would tell the app the session dropped - and let it tear the
  /// screen down - while the next region is still being tried. A connected room
  /// never emits joinFailure later, so it is safe to keep ignoring for the
  /// session. If the WHOLE ladder fails, connect() reports it exactly once itself.
  bool _ignoreJoinFailureEvents = false;

  /// What happened during the most recent [connect]: which region won the probe
  /// race (or why the pinned URL was used), and how long the user waited to
  /// hear the first remote participant.
  ///
  /// `joinToFirstAudio` lands after connect returns, so read this again once
  /// audio has started rather than caching the value seen at connect time.
  /// Null before the first connect.
  GravixConnectionReport? get lastConnectionReport => connectionReport.value;

  /// [lastConnectionReport] as a listenable, for a diagnostics panel.
  final ValueNotifier<GravixConnectionReport?> connectionReport = ValueNotifier<GravixConnectionReport?>(null);

  /// Wall clock for the current join, used for join-to-first-audio.
  Stopwatch? _joinWatch;
  bool _firstAudioSeen = false;

  // ══ SPLIT PROBE TELEMETRY (cross-SDK contract) ═════════════════════════════
  //
  // Two events, not one. The combined [GravixConnectionReport] below carries
  // join-to-first-audio, so it cannot be final until first audio arrives or
  // its 30s timeout elapses — which loses every session that ends inside that
  // window, i.e. exactly the sessions where region selection went wrong.
  // [regionReport] is emitted at connectedAt and waits on nothing;
  // [firstAudioReport] follows later and is correlated by `connectionId`.
  // See `lib/src/connect/gravix_region_report.dart` and
  // `doc/PROBE_RACE_PARITY.md`.

  /// The region decision for the most recent probed connect, emitted at
  /// connect time and never withheld. Null when the connect did not probe.
  final ValueNotifier<GravixRegionReport?> regionReport = ValueNotifier<GravixRegionReport?>(null);

  /// First-audio timing for the most recent probed connect. Arrives after
  /// [regionReport]; correlate on `connectionId`. Emitted exactly once per
  /// probed connect, with null audio fields when nothing was heard.
  final ValueNotifier<GravixFirstAudioReport?> firstAudioReport = ValueNotifier<GravixFirstAudioReport?>(null);

  /// Called as soon as the region decision is known — at connectedAt, with no
  /// dependency on audio. Ship this to telemetry.
  void Function(GravixRegionReport report)? onRegionReport;

  /// Called once first audio arrives, or once [kGravixFirstAudioTimeout]
  /// elapses, or on disconnect — whichever happens first. Join to
  /// [onRegionReport] on `connectionId`.
  void Function(GravixFirstAudioReport report)? onFirstAudioReport;

  /// Per-connect correlation id shared by the two events above.
  String? _connectionId;

  /// Everything the region event needs that is only known before connect.
  DateTime? _connectStartedAt;
  DateTime? _probeStartedAt;
  DateTime? _connectedAt;
  List<GravixRegionUrl> _regionEntries = const [];

  /// connect's `media` (reconnectWithToken keeps it).
  GravixRoomMedia? _declaredMedia;
  Timer? _firstAudioTimeout;
  bool _firstAudioEmitted = false;

  EventsListener<RoomEvent>? _listener;

  // ══ JOIN TIMELINE (connect(joinTimeline: …)) ═══════════════════════════════
  // Off unless the app passes a GravixJoinTimelineInput. See
  // lib/src/connect/gravix_join_timeline.dart for what it measures and why.

  /// The step-by-step timeline of the most recent `connect(joinTimeline: …)`.
  /// Set once per join: at the first-audio playout proxy, else at
  /// [kGravixFirstAudioTimeout], else at disconnect.
  final ValueNotifier<GravixJoinTimeline?> joinTimeline = ValueNotifier<GravixJoinTimeline?>(null);

  /// Called with the same value as [joinTimeline]. `report.toJsonLine()` is the
  /// one-line form for a log.
  void Function(GravixJoinTimeline report)? onJoinTimeline;

  /// 0.4.8: every [GravixJoinPhase] of each [connect] as it is reached (WS open,
  /// JoinResponse, peer connections connected, first local publish and first
  /// remote track per kind) -- the same hooks an app that drives `Room` itself
  /// gets from `room.watchJoinPhases()`. `elapsed` counts from the
  /// `joinTimeline.tapAt` when one is passed, else from connect(). Set before
  /// connect(); null (default) attaches nothing.
  void Function(GravixJoinPhaseEvent event)? onJoinPhase;

  /// The join-phase hooks of the current / last room (with [onJoinPhase] set).
  GravixJoinPhases? get joinPhases => _joinPhases;
  GravixJoinPhases? _joinPhases;

  /// Write every join timeline to the device log (tag `GRAVIX_JOIN_TIMELINE`,
  /// one line of JSON, RELEASE builds included) — see [gravixLogJoinTimeline].
  /// The one switch a production app flips to be measurable by a
  /// logcat-scraping script. Off by default. A join still
  /// needs `joinTimeline:` passed to [connect] for there to be a timeline.
  bool logJoinTimelines = false;

  GravixJoinTimelineRecorder? _timeline;

  /// The join's mic/camera publication while it runs behind a connect() that
  /// already returned (`publishInBackground`). setMicEnabled / setCameraEnabled /
  /// disconnect wait for it, so a fast toggle never races the initial publish.
  Future<void>? _initialPublish;
  bool _timelineEmitted = false;
  Timer? _timelinePoll;
  Timer? _timelineIcePoll;
  Timer? _timelineTimeout;
  // <candidate:earlyCallAudio>
  /// Whether the current/last connect() activated call audio early.
  @visibleForTesting
  bool earlyCallAudioStarted = false;
  CancelListenFunc? _earlyCallAudioCancel;
  // </candidate:earlyCallAudio>
  bool _timelinePolling = false;
  bool _timelineIcePolling = false;

  /// The selected-pair read started at PC-connected. It may still be retrying
  /// past the stats cache when first audio arrives; the report waits for it
  /// (bounded) rather than going out with `pair: null` on a connected join.
  Future<void>? _timelinePairRead;
  final List<CancelListenFunc> _timelineCancels = <CancelListenFunc>[];

  /// Reads getStats() of a peer connection as plain records. A seam, so the
  /// timeline wiring can be tested without a native peer connection.
  @visibleForTesting
  Future<List<GravixStat>> Function(Room room, {required bool inbound})? debugTimelineStats;

  // Cached connect params so we can reconnect on role promotion / token refresh.
  String? _url;

  Room? get room => _room;
  LocalParticipant? get localParticipant => _room?.localParticipant;

  /// Mirrors `AgoraRtcEngine.activeSpeakers` — uids currently speaking.
  /// Wire your seat-glow / sound-wave UI to `.value` / `.addListener`.
  final ValueNotifier<Set<String>> activeSpeakers = ValueNotifier<Set<String>>(<String>{});

  /// True once connected to a room.
  final ValueNotifier<bool> isConnected = ValueNotifier<bool>(false);

  /// The network ping in ms: the round trip of the live media path to the
  /// Gravix server this room is on (null while not connected or before the
  /// first measurement). Measured only while listened to, every 2 s; show it
  /// with `GravixPingChip(ping: service.ping)`.
  late final GravixPing ping = GravixPing(readPingMs, connected: isConnected);

  /// Developer diagnostics: every 2 s while listened to, what the call really
  /// does (camera / beauty fps, encoder hardware or software, CPU or bandwidth
  /// limit, loss, round trip, what this device receives), plain-language
  /// warnings and recent errors. Show it with
  /// `GravixDiagnosticsOverlay(diagnostics: service.diagnostics)` (debug builds
  /// only by default). No server address is ever in it.
  late final GravixDiagnostics diagnostics = GravixDiagnostics(_readDiagnosticsStats, connected: isConnected);

  Future<({List<GravixStat> publisher, List<GravixStat> subscriber, Map<String, String> owners})>
  _readDiagnosticsStats() async {
    final room = _room;
    const empty = <GravixStat>[];
    if (room == null) return (publisher: empty, subscriber: empty, owners: const <String, String>{});
    Future<List<GravixStat>> read(RTCPeerConnection? pc) async {
      if (pc == null) return empty;
      try {
        return [
          for (final r in await pc.getStats()) (id: r.id, type: r.type, timestampUs: r.timestamp, values: r.values),
        ];
      } catch (_) {
        return empty;
      }
    }

    final engine = room.engine;
    final pubPc = engine.publisher?.pc;
    final subPc = engine.subscriber?.pc;
    final pub = await read(pubPc);
    final sub = identical(subPc, pubPc) ? pub : await read(subPc);
    final owners = <String, String>{};
    for (final p in room.remoteParticipants.values) {
      for (final t in p.trackPublications.values) {
        final id = t.track?.mediaStreamTrack.id;
        if (id != null) owners[id] = p.identity;
      }
    }
    return (publisher: pub, subscriber: sub, owners: owners);
  }

  /// 0.4.13: true while a [connect] is joining (from the call until it
  /// returns). Gate join-dependent UI ("Take seat", the mic button) on
  /// [isConnected], and show a spinner on this.
  final ValueNotifier<bool> isJoining = ValueNotifier<bool>(false);

  /// 0.4.13: the join retry in progress, null otherwise. Set when an attempt of
  /// the current [connect] failed on the way to the media connection and the
  /// SDK joins again (`ConnectOptions.joinRetries`); cleared when the connect
  /// returns. Show "Reconnecting… (retry n of m)" while it is non-null.
  final ValueNotifier<RoomJoinRetryEvent?> joinRetry = ValueNotifier<RoomJoinRetryEvent?>(null);

  /// 0.4.13: called once per join retry (same value as [joinRetry]).
  void Function(RoomJoinRetryEvent event)? onJoinRetry;

  /// Local mic muted (not publishing audio).
  final ValueNotifier<bool> isMicMuted = ValueNotifier<bool>(true);

  /// Local camera enabled (video rooms only).
  final ValueNotifier<bool> isCameraEnabled = ValueNotifier<bool>(false);

  /// Latest `cameraFacing` attribute ('front'/'back') per remote uid.
  final ValueNotifier<Map<String, String>> remoteFacing = ValueNotifier<Map<String, String>>(<String, String>{});

  /// Current camera facing. The RTC core has no getter for this, so we track
  /// it ourselves and flip it in [switchCamera].
  CameraPosition cameraPosition = CameraPosition.front;

  // ── Callbacks the screens assign (replaces the engine event handler) ────────
  void Function(String uid)? onUserJoined; // ≈ onUserJoined
  void Function(String uid)? onUserOffline; // ≈ onUserOffline
  void Function(String uid, bool muted)? onUserMuteAudio;
  void Function()? onDisconnected; // terminal disconnect
  /// Video rooms: a remote track is ready to render. Build a VideoTrackRenderer.
  void Function(String uid, VideoTrack track)? onRemoteVideoTrack;
  void Function(String uid)? onRemoteVideoTrackRemoved;

  VideoPublishOptions _videoPublishOptions(bool lowData) => videoPublishOptionsFor(lowData: lowData);

  /// The publish options [GravixRoomService] uses for the camera: normal, or the
  /// data saver's (`lowData`).
  @visibleForTesting
  static VideoPublishOptions videoPublishOptionsFor({required bool lowData}) {
    // ══ SIMULCAST, COST-MINIMIZED ══
    // History: simulcast was OFF because it previously made SIM-data hosts
    // lag — that pain was the old h720 ladder bug (TWO full-res encodings,
    // limit=cpu), not simulcast itself. Beauty is NOT rendered per layer:
    // the GL pipeline runs once; layers are encoder downscales.
    //  • Normal: one extra 180p rung (~+11% encoder pixels / +160kbps worst
    //    case), and dynacast pauses it whenever no weak viewer needs it. The
    //    rung runs at the top layer's 24 fps (GravixPublishPresets.lowLayer):
    //    layers with different maxFramerate kept cross-region viewers on the
    //    lowest layer (server relay bug, fixed separately).
    //  • Data saver (auto): single layer @600kbps for hosts whose own
    //    uplink is the bottleneck.
    return VideoPublishOptions(
      simulcast: !lowData,
      videoEncoding: VideoEncoding(maxBitrate: lowData ? 600_000 : 800_000, maxFramerate: 24),
      degradationPreference: DegradationPreference.balanced,
      // f=540p is added automatically at capture res; q=180p is the only
      // extra encoding.
      videoSimulcastLayers: lowData ? const [] : const [GravixPublishPresets.lowLayer],
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  CONNECT  — replaces createRtcEngine + initialize + joinChannel
  // ═══════════════════════════════════════════════════════════════════════════
  /// [url]        e.g. 'wss://rtc.example.com'; a retired Gravix host fails with
  ///              [RetiredServerException] before anything is sent
  /// [token]      JWT from your token server (room + identity=uid + canPublish)
  /// [publishMic] start publishing audio immediately (host = true, viewer = false)
  /// [enableVideo]video rooms only — start publishing camera too
  /// [lowDataMode] host escape hatch for very weak SIM-data uplinks:
  ///   single-layer publish at 600kbps (no simulcast). Wire to a "Data
  ///   saver" toggle in the go-live sheet, or set automatically when
  ///   connectionQuality stays poor.
  /// [regionUrls] the `region_urls` from the token response, if the gateway
  ///   sent any — `gravixRegionUrlsFrom(tokenResponse)` pulls them out.
  /// [regionProbe] race a lightweight HEAD at each of [regionUrls] and connect
  ///   to the first responder, falling back to [url] on timeout. Opt-in. With
  ///   it off, or with [regionUrls] empty, the connect is exactly the connect
  ///   it was before this option existed: [url] is used, no probe is sent, and
  ///   no extra await is introduced.
  /// [regionDecisionCache] with [regionProbe]: a repeat join connects to the
  ///   region the last race picked (10 min memory) without racing again; the
  ///   race runs in the background to keep the memory fresh. ON by default since
  ///   2026-09-19 (JS parity; it removed the probe's round trips from repeat
  ///   joins in a real-browser measurement). Pass `false` to race on every join.
  ///   See [GravixRegionDecisionCache].
  /// [regionReprobeOnRestart] with [regionProbe]: when the engine has to do a
  ///   FULL reconnect (a new session, not a resume) it races the regions again
  ///   instead of re-joining the region it was on. Opt-in, JS parity. See
  ///   [GravixProbeRestartStrategy].
  /// [parallelAudioSession] run the audio-session bring-up alongside the network
  ///   steps instead of before them. Opt-in. v1 routing: alongside the probe race
  ///   AND the transport. v2 routing: alongside the probe race only (v2 must own
  ///   the session before a Room exists). The session is always ready before the
  ///   mic is enabled or the route is applied. One known edge: on v1, a remote
  ///   track that is subscribed before a very slow session bring-up finishes
  ///   starts playout under the platform's previous session settings until it
  ///   does.
  /// (The experimental fast-connect options are documented at their parameters below.)
  Future<bool> connect({
    // 0.15.0: optional. Leave it out: the SDK picks the region (the token's region list,
    //   the server-ranked directory it keeps, the built-in region list ranked by the
    //   device time zone) and moves on to another region when one refuses. A Gravix fleet
    //   url is only a hint (the last rung); any other url (your own server) is dialled as
    //   given, as before. Round 3 (SPEC section 8 R11): deprecated, still accepted.
    @Deprecated('Pass only the token: connect(token: ...). The SDK picks the region; a Gravix url is only a hint.')
    String? url,
    required String token,
    bool publishMic = false,
    bool enableVideo = false,
    bool lowDataMode = false,
    List<String> regionUrls = const <String>[],
    List<GravixRegionUrl> regionEntries = const <GravixRegionUrl>[],
    // The room's home region (a viewer / guest in someone else's room; the
    // token's `home_region`): the start-up measurement's pick moves to it when it
    // is within max(25 ms, 30 %) of the fastest region, so the join skips the
    // relay hop to the host's region. Hosts pass none. See gravixPickMeasuredRegion.
    String? homeRegion,
    // [media] optional (2026-11-04, auto-detect). Null: the join goes to the fastest
    //   region, and the session moves once if the room turns out to carry video.
    //   video: never lands on an audio-only region (e.g. doh1), so no move. audio: a
    //   voice room. A join camera or a token that may publish the camera makes it
    //   video; a mic-only token doesn't (the user may still watch video). See
    //   gravix_region_media.dart.
    GravixRoomMedia? media,
    bool regionProbe = false,
    bool regionDecisionCache = true,
    bool regionReprobeOnRestart = false,
    GravixJoinTimelineInput? joinTimeline,
    bool parallelAudioSession = false,
    // [analyticsUrl] the analytics collector's base url for THIS join's report
    //   (overrides the service's [analytics]); see [GravixAnalytics].
    String? analyticsUrl,
    // <candidate:fastAnswer>
    // [fastAnswer] null = GravixViewerFastStart.fastAnswer (on since 0.13.1). Send the subscriber answer as soon as it
    //   is created instead of after `setLocalDescription` returns. On a phone the
    //   first audio offer's `setLocalDescription` takes ~350 ms (audio playout
    //   starts inside it) and the SFU forwards nothing until it has the answer.
    //   Risk: media can arrive before the local description is applied - see
    //   `gravixAnswerSubscriberOffer` and doc/FAST_CONNECT_INTEGRATION.md.
    bool? fastAnswer,
    // </candidate:fastAnswer>
    // <candidate:earlyCallAudio>
    // [earlyCallAudio] EXPERIMENTAL, opt-in, Android only. Activate call audio
    //   (focus, communication mode, route) at the WebSocket dial instead of when the
    //   first remote audio track arrives - see [GravixEarlyCallAudio]. The user
    //   hears other apps' audio pause ~0.5 s earlier than today; the microphone is
    //   not touched. Ignored under audio routing v2.
    bool earlyCallAudio = false,
    // </candidate:earlyCallAudio>
    // [publishInBackground] opt-in (2026-09-29). connect() returns once the peer
    //   connection is up; the mic (and camera) publication, the music-mixer
    //   install and the audio route run behind it. Field logs (Android, Kuwait ->
    //   doh1, ~50 ms RTT): ~0.5 s between pcConnected and connect() returning,
    //   spent publishing the mic (track create + capture start + AddTrack round
    //   trip + publisher renegotiation) and, in a video room, opening and
    //   publishing the camera. Nothing the user hears depends on it: remote audio
    //   plays from the subscriber side. The timeline's `micPublished` mark says
    //   when the mic went live; setMicEnabled / setCameraEnabled / disconnect wait
    //   for the initial publication. Off = exactly the old order.
    bool publishInBackground = false,
    // [red] RED (redundant audio) for the microphone: on (default, as 0.4.3), off,
    //   or auto = plain Opus until the uplink loses >= [redLossThresholdPct] % for
    //   ~20 s (not with an RTT above 1.5 s), then the mic is republished with RED
    //   once. RED roughly doubles the
    //   audio upload (field 2026-09-30: ~125 vs ~50 kbps) and recovers lost
    //   packets instead of concealing them; see gravix_red_mode.dart.
    GravixRedMode red = GravixRedMode.on,
    double redLossThresholdPct = kGravixRedLossThresholdPct,
    // [earlyMicTrack] opt-in (2026-09-30). With [publishMic]: the microphone track
    //   (capture start, the slow part of the mic step: 140-490 ms in the field) is
    //   created right after the audio session, IN PARALLEL with the signalling, and
    //   the join's mic step only publishes it. Field Android joins: micPublished
    //   came 145-494 ms after pcConnected. Pass it only when the microphone
    //   permission is already granted (otherwise the OS dialog would come up in
    //   the middle of the join). Not before the tap: a capture running on the
    //   room-code screen lights the OS privacy indicator and takes the audio mode
    //   from other apps while the user has not joined anything.
    bool earlyMicTrack = false,
    // [publishMicOnJoin] opt-in (2026-10-12, fast publish). With [publishMic]: the
    //   microphone is part of the join instead of a step after it. Its capture
    //   starts in parallel with the signalling (as [earlyMicTrack]), and at the
    //   JoinResponse its AddTrack and audio transceiver go into the publisher
    //   connection's FIRST offer, so the mic is live when the publisher connection
    //   connects (Room.connect's GravixJoinMicrophone). Without it the mic is
    //   published after connect() and needs a second offer/answer: real Android
    //   phone 6 ms from its SFU, mic live 0.93 s after the room connected. Join
    //   retries keep working (each attempt captures and publishes again; a failed
    //   attempt's capture is stopped); a join that fails or is left stops the
    //   capture before connect() returns. A mute tapped during the join is
    //   honoured (not published, or muted right after). Pass it only when the
    //   microphone permission is already granted. Takes precedence over
    //   [earlyMicTrack]. Off = exactly the old order.
    bool publishMicOnJoin = false,
    // [dtx] Opus DTX for the microphone (on by default since 2026-10-21, owner:
    //   no audio -> send almost nothing): during silence the encoder sends a
    //   comfort-noise frame every ~400 ms instead of 50 frames/s. Field: a seated
    //   speaker sent ~118-128 kbps continuously (64 kbps Opus x RED), silence
    //   included. The room music mixer turns DTX off while music plays
    //   (disableDtxWhileMusic); pass false to keep transmitting always. Kept
    //   across RED auto republishes.
    bool dtx = true,
    // [foregroundService] the Android call foreground service for THIS connect
    //   (2026-10-06): keeps the mic, the room playback and room music alive in
    //   the background. Null = GravixForegroundService.defaults (disabled unless
    //   the app enabled it). When enabled, the service also forwards app
    //   background/foreground to [setAppBackgrounded].
    GravixForegroundServiceOptions? foregroundService,
  }) {
    // GRAVIX (2026-10-12): a retired Gravix host fails here, before the session
    // bookkeeping, the audio session or any probe. A failed Future rather than
    // `false`: _connectOnce turns every error into `false`, and this one must
    // reach the app typed (RetiredServerException says what to do).
    final retired = url == null ? null : RetiredServerException.retiredHostOf(url);
    if (retired != null) return Future<bool>.error(RetiredServerException(retired));
    // GRAVIX(one-session, 2026-10-05): one session per room + identity. Field: a
    // second join for the same identity raced the first one's resume on another
    // node, moved the room's origin and cost ~2.5 min of instability.
    //  * the same room + identity + token while a connect is in flight: that
    //    connect's result (a double tap / re-entry is not a second session);
    //  * the same room + identity + token while connected or reconnecting: the
    //    current session is kept (true). disconnect() first forces a new one;
    //    reconnectWithToken (another token) reconnects as before;
    //  * anything else waits for a connect in flight to settle, then tears the
    //    previous session down (leave first) before joining: never two at once.
    final key = gravixSessionKey(token);
    final inFlight = _connectInFlight;
    if (inFlight != null && key != null && inFlight.key == key && inFlight.token == token) {
      gravixDebugPrint('Gravix connect: the same room/identity is already joining; not starting a second session');
      return inFlight.done.future;
    }
    final room = _room;
    if (inFlight == null &&
        gravixKeepSession(
          key: key,
          token: token,
          sessionKey: _sessionKey,
          sessionToken: _sessionToken,
          state: room?.connectionState,
        )) {
      gravixDebugPrint(
        'Gravix connect: already in this room as this identity (${room?.connectionState.name}); session kept',
      );
      return Future<bool>.value(true);
    }
    // 0.4.13: a connect for another session supersedes the one still joining:
    // that join stops retrying, so this wait lasts one attempt at most (a join
    // can now take several attempts).
    if (inFlight != null) _abandonJoining();
    final mine = _ConnectInFlight(key, token);
    _connectInFlight = mine;
    if (!_disposed) isJoining.value = true;
    () async {
      try {
        if (inFlight != null) await inFlight.done.future.then((_) {}, onError: (Object _) {});
        final ok = await _connectOnce(
          givenUrl: url,
          token: token,
          publishMic: publishMic,
          enableVideo: enableVideo,
          lowDataMode: lowDataMode,
          regionUrls: regionUrls,
          regionEntries: regionEntries,
          homeRegion: homeRegion,
          media: media,
          regionProbe: regionProbe,
          regionDecisionCache: regionDecisionCache,
          regionReprobeOnRestart: regionReprobeOnRestart,
          joinTimeline: joinTimeline,
          parallelAudioSession: parallelAudioSession,
          analyticsUrl: analyticsUrl,
          fastAnswer: fastAnswer,
          earlyCallAudio: earlyCallAudio,
          publishInBackground: publishInBackground,
          red: red,
          redLossThresholdPct: redLossThresholdPct,
          earlyMicTrack: earlyMicTrack,
          publishMicOnJoin: publishMicOnJoin,
          dtx: dtx,
          foregroundService: foregroundService,
        );
        if (ok) {
          _sessionKey = key;
          _sessionToken = token;
        }
        mine.done.complete(ok);
      } catch (e, st) {
        mine.done.completeError(e, st);
      } finally {
        if (identical(_connectInFlight, mine)) {
          _connectInFlight = null;
          if (!_disposed) {
            isJoining.value = false;
            joinRetry.value = null;
          }
        }
      }
    }();
    return mine.done.future;
  }

  /// Whether a connect() for [key] / [token] keeps the current session (same
  /// room, identity and token, and that session is connected or reconnecting).
  @visibleForTesting
  static bool gravixKeepSession({
    required String? key,
    required String token,
    required String? sessionKey,
    required String? sessionToken,
    required ConnectionState? state,
  }) =>
      key != null &&
      key == sessionKey &&
      token == sessionToken &&
      (state == ConnectionState.connected || state == ConnectionState.reconnecting);

  _ConnectInFlight? _connectInFlight;
  String? _sessionKey;
  String? _sessionToken;

  /// `room \u0000 identity` of a join token; null when it cannot be read (then no
  /// dedupe applies and connect() behaves as before).
  @visibleForTesting
  static String? gravixSessionKey(String token) {
    try {
      final p = GravixRtcJwtPayload.fromToken(token);
      final room = p?.video?.room;
      final identity = p?.identity;
      if (room == null || room.isEmpty || identity == null || identity.isEmpty) return null;
      return '$room\u0000$identity';
    } catch (_) {
      return null;
    }
  }

  Future<bool> _connectOnce({
    // null / empty: a URL-free join (0.15.0)
    String? givenUrl,
    required String token,
    bool publishMic = false,
    bool enableVideo = false,
    bool lowDataMode = false,
    List<String> regionUrls = const <String>[],
    List<GravixRegionUrl> regionEntries = const <GravixRegionUrl>[],
    // The room's home region (a viewer / guest in someone else's room; the
    // token's `home_region`): the start-up measurement's pick moves to it when it
    // is within max(25 ms, 30 %) of the fastest region, so the join skips the
    // relay hop to the host's region. Hosts pass none. See gravixPickMeasuredRegion.
    String? homeRegion,
    GravixRoomMedia? media,
    bool regionProbe = false,
    bool regionDecisionCache = true,
    bool regionReprobeOnRestart = false,
    GravixJoinTimelineInput? joinTimeline,
    bool parallelAudioSession = false,
    // [analyticsUrl] the analytics collector's base url for THIS join's report
    //   (overrides the service's [analytics]); see [GravixAnalytics].
    String? analyticsUrl,
    // <candidate:fastAnswer>
    // [fastAnswer] null = GravixViewerFastStart.fastAnswer (on since 0.13.1). Send the subscriber answer as soon as it
    //   is created instead of after `setLocalDescription` returns. On a phone the
    //   first audio offer's `setLocalDescription` takes ~350 ms (audio playout
    //   starts inside it) and the SFU forwards nothing until it has the answer.
    //   Risk: media can arrive before the local description is applied - see
    //   `gravixAnswerSubscriberOffer` and doc/FAST_CONNECT_INTEGRATION.md.
    bool? fastAnswer,
    // </candidate:fastAnswer>
    // <candidate:earlyCallAudio>
    // [earlyCallAudio] EXPERIMENTAL, opt-in, Android only. Activate call audio
    //   (focus, communication mode, route) at the WebSocket dial instead of when the
    //   first remote audio track arrives - see [GravixEarlyCallAudio]. The user
    //   hears other apps' audio pause ~0.5 s earlier than today; the microphone is
    //   not touched. Ignored under audio routing v2.
    bool earlyCallAudio = false,
    // </candidate:earlyCallAudio>
    // [publishInBackground] opt-in (2026-09-29). connect() returns once the peer
    //   connection is up; the mic (and camera) publication, the music-mixer
    //   install and the audio route run behind it. Field logs (Android, Kuwait ->
    //   doh1, ~50 ms RTT): ~0.5 s between pcConnected and connect() returning,
    //   spent publishing the mic (track create + capture start + AddTrack round
    //   trip + publisher renegotiation) and, in a video room, opening and
    //   publishing the camera. Nothing the user hears depends on it: remote audio
    //   plays from the subscriber side. The timeline's `micPublished` mark says
    //   when the mic went live; setMicEnabled / setCameraEnabled / disconnect wait
    //   for the initial publication. Off = exactly the old order.
    bool publishInBackground = false,
    // [red] RED (redundant audio) for the microphone: on (default, as 0.4.3), off,
    //   or auto = plain Opus until the uplink loses >= [redLossThresholdPct] % for
    //   ~20 s (not with an RTT above 1.5 s), then the mic is republished with RED
    //   once. RED roughly doubles the
    //   audio upload (field 2026-09-30: ~125 vs ~50 kbps) and recovers lost
    //   packets instead of concealing them; see gravix_red_mode.dart.
    GravixRedMode red = GravixRedMode.on,
    double redLossThresholdPct = kGravixRedLossThresholdPct,
    // [earlyMicTrack] opt-in (2026-09-30). With [publishMic]: the microphone track
    //   (capture start, the slow part of the mic step: 140-490 ms in the field) is
    //   created right after the audio session, IN PARALLEL with the signalling, and
    //   the join's mic step only publishes it. Field Android joins: micPublished
    //   came 145-494 ms after pcConnected. Pass it only when the microphone
    //   permission is already granted (otherwise the OS dialog would come up in
    //   the middle of the join). Not before the tap: a capture running on the
    //   room-code screen lights the OS privacy indicator and takes the audio mode
    //   from other apps while the user has not joined anything.
    bool earlyMicTrack = false,
    // [publishMicOnJoin] opt-in (2026-10-12, fast publish). With [publishMic]: the
    //   microphone is part of the join instead of a step after it. Its capture
    //   starts in parallel with the signalling (as [earlyMicTrack]), and at the
    //   JoinResponse its AddTrack and audio transceiver go into the publisher
    //   connection's FIRST offer, so the mic is live when the publisher connection
    //   connects (Room.connect's GravixJoinMicrophone). Without it the mic is
    //   published after connect() and needs a second offer/answer: real Android
    //   phone 6 ms from its SFU, mic live 0.93 s after the room connected. Join
    //   retries keep working (each attempt captures and publishes again; a failed
    //   attempt's capture is stopped); a join that fails or is left stops the
    //   capture before connect() returns. A mute tapped during the join is
    //   honoured (not published, or muted right after). Pass it only when the
    //   microphone permission is already granted. Takes precedence over
    //   [earlyMicTrack]. Off = exactly the old order.
    bool publishMicOnJoin = false,
    // [dtx] Opus DTX for the microphone (on by default since 2026-10-21, owner:
    //   no audio -> send almost nothing): during silence the encoder sends a
    //   comfort-noise frame every ~400 ms instead of 50 frames/s. Field: a seated
    //   speaker sent ~118-128 kbps continuously (64 kbps Opus x RED), silence
    //   included. The room music mixer turns DTX off while music plays
    //   (disableDtxWhileMusic); pass false to keep transmitting always. Kept
    //   across RED auto republishes.
    bool dtx = true,
    GravixForegroundServiceOptions? foregroundService,
  }) async {
    _dtx = dtx;
    _foregroundService = foregroundService;
    final joinWatch = Stopwatch()..start();
    // latched for this join: flipping the switch mid-join changes nothing
    final fastJoin = GravixFastJoin.enabled;
    final analyticsSink = analyticsUrl != null ? GravixAnalytics(url: analyticsUrl) : analytics;
    lastConnectError = null;
    // 0.15.0, URL-free join: no url from the app. The pick chain below works on a pinned
    // url, so the time-zone pick (or the first built-in region) stands in for it: a
    // production fleet url, which every pick source already treats as a mere fallback.
    // It is never added as a separate "app url" rung.
    final urlFree = givenUrl == null || givenUrl.trim().isEmpty;
    gravixLoadDeviceTimeZone();
    final url = urlFree
        ? gravixAutoRegionStartUrl(
            regionEntries.isNotEmpty
                ? regionEntries
                : [for (final u in regionUrls) GravixRegionUrl(region: kGravixUnknownRegion, url: u)],
            media: gravixJoinMedia(declared: media, enableVideo: enableVideo, token: token, log: false),
          )
        : givenUrl;
    if (urlFree) {
      GravixRegionLog.step(
        'urlFree',
        'no app url -> start=${gravixRegionOfUrl(url, known: kGravixRegionSnapshot) ?? Uri.tryParse(url)?.host ?? '?'}',
      );
    }
    var attemptedUrl = url;
    // a new room: nothing applied to its mic yet, and the join's mic step is ahead
    // (a tap from here on is a wish the initial publication honours)
    _wantedMic = null;
    _micApplied = null;
    final micGate = Completer<void>();
    _initialMicGate = micGate;
    // Taken (and cleared) up front, whichever path this connect then follows: an
    // early race left behind by a join that ended up not racing (remembered
    // decision, probe off, token error) must never be picked up, minutes stale,
    // by some later connect().
    final earlyRace = _earlyRace;
    _earlyRace = null;
    // Region slugs, when the caller passed them. `gravixRegionEntriesFrom`
    // pulls them straight out of the token response and keeps the slug that
    // `gravixRegionUrlsFrom` throws away; without them the cross-SDK report
    // still emits, with `unknown` slugs.
    _regionEntries = [
      for (final e
          in regionEntries.isNotEmpty
              ? regionEntries
              : [for (final u in regionUrls) GravixRegionUrl(region: kGravixUnknownRegion, url: u)])
        // 2026-10-12: a region on a retired Gravix host is never probed nor
        // dialled (Room.connect would refuse it anyway, failing the ladder rung).
        if (RetiredServerException.retiredHostOf(e.url) == null) e,
    ];
    // 2026-10-21 (per-region media): the join's media, and only the regions
    // that take it as candidates -- the race, the remembered decision and the
    // fallback ladder alike. None does: every region (the join must have one).
    _declaredMedia = media;
    final joinMedia = gravixJoinMedia(declared: media, enableVideo: enableVideo, token: token);
    final allowedEntries = [
      for (final e in _regionEntries)
        if (e.region == kGravixUnknownRegion || gravixRegionAllowsMedia(e, joinMedia)) e,
    ];
    if (allowedEntries.length != _regionEntries.length) {
      final skipped = [
        for (final e in _regionEntries)
          if (!allowedEntries.contains(e)) '${e.region}(${gravixMediaSkipWhy(e, joinMedia)})',
      ];
      if (allowedEntries.isEmpty) {
        GravixRegionLog.step(
          'candidates',
          'media=${joinMedia.name} mediaIgnored(no region allows ${joinMedia.name}) keep=all',
        );
      } else {
        GravixRegionLog.step(
          'candidates',
          'media=${joinMedia.name} skip=${skipped.join(',')} keep=${allowedEntries.map((e) => e.region).join(',')}',
        );
        _regionEntries = allowedEntries;
      }
    }
    final effectiveRegionUrls = [for (final e in _regionEntries) e.url];
    _connectionId = _newConnectionId();
    _connectStartedAt = DateTime.now();
    final timeline = joinTimeline == null
        ? null
        : (GravixJoinTimelineRecorder(connectionId: _connectionId!, input: joinTimeline)
            ..mark(GravixJoinStep.connectStart)
            ..regionProbeEnabled = regionProbe);
    _probeStartedAt = null;
    _connectedAt = null;
    _firstAudioEmitted = false;
    _ignoreJoinFailureEvents = false;
    _firstAudioTimeout?.cancel();
    _firstAudioTimeout = null;
    regionReport.value = null;
    firstAudioReport.value = null;
    var report = GravixConnectionReport(
      startedAt: DateTime.now(),
      pinnedUrl: url,
      connectedUrl: url,
      regionProbeEnabled: regionProbe,
      candidateUrls: List<String>.unmodifiable(effectiveRegionUrls),
      probeResults: const [],
      fallbackReason: !regionProbe
          ? GravixRegionFallbackReason.disabled
          : effectiveRegionUrls.isEmpty
          ? GravixRegionFallbackReason.noRegionUrls
          : GravixRegionFallbackReason.none,
    );
    try {
      await disconnect(); // tear down any prior room (re-entry / minimize safety)
      _joinLeaveRequested = false;
      if (!_disposed) joinRetry.value = null;
      // Latched for the whole connect/disconnect cycle: flipping the flag
      // mid-room must not leave v2 started and torn down on the v1 path.
      _v2Active = GravixAudioRouting.v2;
      // Assigned only now: disconnect() above ends the PREVIOUS join's timeline
      // (emitting it, if it never got its first audio) and must not see this one.
      _stopTimeline();
      _timelineEmitted = false;
      _timeline = timeline;
      // <candidate:earlyCallAudio>
      earlyCallAudioStarted = false;
      // </candidate:earlyCallAudio>
      timeline?.mark(GravixJoinStep.audioSessionStart);
      // recordableAudio (0.14.0): the first playout profile, before the room's
      // session start applies it (a listener joins on the media profile)
      if (recordableAudio) await _recordable.enterRoom(seat: publishMic);
      // Until 2026-09-19 this was awaited HERE, before any network work: every
      // join paid the audio-session bring-up (a platform round trip or several,
      // more on a cold start) before it sent its first byte, although nothing
      // on the network path needs the session. With [parallelAudioSession] it
      // runs alongside instead. Off = exactly the old order.
      final audioReady = (_v2Active ? _configureAudioSessionV2() : _configureAudioSession()).then(
        (_) => timeline?.mark(GravixJoinStep.audioSessionEnd),
      );
      if (parallelAudioSession) {
        // Awaited further down; if the join fails first, the rethrow below must
        // not leave this future's own error unhandled.
        audioReady.ignore();
      } else {
        await audioReady;
      }

      // The mic track, created while the signalling runs (earlyMicTrack). After
      // the audio session (the capture must open in call mode) and the mixer
      // install (its callback must be in before recording starts); the join's mic
      // step publishes it, or disposes it when the mic is not wanted by then.
      // a leftover of an earlier connect is stopped, never just dropped (it would
      // keep capturing, with the OS privacy indicator on)
      final leftover = _earlyMic;
      _earlyMic = null;
      if (leftover != null) unawaited(_disposeEarlyMic(leftover));
      final leftoverJoinMic = _joinMicCapture;
      _joinMicCapture = null;
      if (leftoverJoinMic != null) unawaited(_disposeEarlyMic(leftoverJoinMic));
      Future<LocalAudioTrack> createMicTrack() => audioReady.then((_) async {
        try {
          await music.install();
        } catch (_) {}
        timeline?.notePath('svc:earlyMicStart');
        await GravixEngineMicMute.release();
        // noise suppression first: it decides WebRTC's NS/AGC of this capture.
        // Like Room.connect: no option (or the same one) leaves the controller
        // alone, so a runtime setMode survives the join (review #11).
        final ns = noiseSuppression;
        if (GravixNoiseSuppression.instance.joinShouldConfigure(ns)) {
          await GravixNoiseSuppression.instance.configure(ns);
        }
        final seam = _createMicTrackSeam;
        final t = await (seam != null
            ? seam(GravixNoiseSuppression.instance.adjustCapture(_audioCaptureOptions))
            : LocalAudioTrack.create(_audioCaptureOptions));
        timeline?.notePath('svc:earlyMicReady');
        return t;
      });
      // publishMicOnJoin (2026-10-12, fast publish): the capture starts now, in
      // parallel with the probe race and the signalling, and the room takes it
      // at its first join attempt (Room.connect's GravixJoinMicrophone puts it
      // into the publisher's first offer). A retry, or the next url of the
      // ladder, captures afresh (the room stopped the failed attempt's). Not
      // through _earlyMic: the room owns the capture once it took it, and the
      // mic step then finds the publication.
      if (publishMicOnJoin && publishMic && _applyMic == null) {
        // started here too (the recorder start, ~0.15 s on a phone, was the
        // first part of the old mic step): it then overlaps the probe race and
        // the dial; the room's own start is a no-op
        final capture = createMicTrack().then((t) async {
          try {
            await t.start();
          } catch (e) {
            await _disposeEarlyMic(Future<LocalAudioTrack>.value(t));
            rethrow;
          }
          return t;
        });
        capture.ignore();
        _joinMicCapture = capture;
        _attemptJoinMic = GravixJoinMicrophone(
          createTrack: () {
            final c = _joinMicCapture;
            _joinMicCapture = null;
            return c ?? createMicTrack();
          },
          // a mute tapped during the join (setMicEnabled(false)) wins, as it does
          // over publishMic on the old path
          wanted: () => _wantedMic != false && !_joinLeaveRequested,
        );
      } else if (earlyMicTrack && publishMic && _applyMic == null) {
        final early = createMicTrack();
        early.ignore();
        _earlyMic = early;
      }

      // The race runs only when explicitly enabled AND the gateway actually
      // sent regions. Either condition absent and we never touch the network:
      // same URL, same call sequence, no added latency.
      var connectUrl = url;
      var connectLadder = const <String>[];
      GravixRegionRaceOutcome? raceOutcome;
      // 0.13.0: the report's reason for a pick no probe of this connect made
      var unprobedReason = GravixRegionChoiceReason.token;
      var fromCache = false;
      var remembered = regionProbe && regionDecisionCache && effectiveRegionUrls.isNotEmpty
          ? _regionCache.read(url, effectiveRegionUrls)
          : null;
      // 2026-10-21: a remembered region that does not take this join's media is
      // not kept (e.g. doh1, audio-only, remembered from a voice room).
      if (remembered != null && !gravixUrlAllowsMedia(remembered.url, joinMedia, known: _regionEntries)) {
        GravixRegionLog.step(
          'cacheSkip',
          'media=${joinMedia.name} remembered=${Uri.tryParse(remembered.url)?.host ?? '?'} cause=media-not-allowed',
        );
        remembered = null;
      }
      // Start-up measurement first (parity with React 0.4.0/0.5.0, 2026-09-27):
      // when the app ran gravixStartRegionMeasurement and it is fresh, the join
      // goes to the fastest measured region -- a lookup, nothing sent. A token
      // minted by the app's own backend carries no region list: the measured
      // regions are the list then (only when [url] is one of them).
      //
      // 0.9.0 (2026-11-08): nothing fresh measured for this network -> wait for the run in flight
      // (or start one), at most [regionWait]. Field, Tuki: a Doha viewer of a dac1 room joined
      // dac1 (~320 ms) while the start-up run that would have said doh1 (~20 ms) was still out.
      final regionWaited = await gravixAwaitRegionForJoin(
        bound: regionWait,
        url: url,
        candidates: _regionEntries,
        earlySignal: true,
        earlySignalOwner: this,
        // 0.13.0: a warm, fast home ends the wait (cause=home-fast)
        homeFast: true,
        homeRegion: homeRegion,
        media: joinMedia,
      );
      if (regionWaited.waited > Duration.zero) {
        timeline?.notePath('svc:regionWait', detail: regionWaited.waited.inMilliseconds);
      }
      final measuredList = _regionEntries.isNotEmpty
          ? _regionEntries
          : gravixMeasuredCandidates(url, media: joinMedia, homeRegion: homeRegion);
      final measuredPick = gravixPickMeasuredRegion(url, measuredList, homeRegion: homeRegion, media: joinMedia);
      // still nothing measured: the gateway's est_rtt_ms between home and the best estimate
      final estPick = measuredPick != null || (gravixRegionMeasurement()?.best?.ok ?? false)
          ? null
          : gravixEstJoinRegion(url, _regionEntries, homeRegion: homeRegion, media: joinMedia);
      // 0.12.5: no room home and the wait ran out with the run still sampling: home (the
      // gateway's nearest) when it already answered warm in that run. Not the pinned url itself.
      // 0.13.0: after the FULL wait (not a home-fast end), this network's stored anchor on
      // another region than home beats the warm home and the nearest region
      final anchorHit = measuredPick != null || estPick != null || regionWaited.homeFast != null
          ? null
          : gravixAnchorJoinRegion(url, _regionEntries, homeRegion: homeRegion, media: joinMedia);
      final homeWarmHit = measuredPick != null || estPick != null || anchorHit != null
          ? null
          : gravixHomeWarmJoinRegion(url, _regionEntries, homeRegion: homeRegion, media: joinMedia);
      // 0.13.0: the wait ended on a warm, fast home: home is the pick, before the decision
      // cache and the probe race (regionProbe) get a say
      final homeFastHit = regionWaited.homeFast != null ? homeWarmHit : null;
      final homeWarmPick =
          homeWarmHit != null && gravixNormalizeRegionUrl(homeWarmHit.entry.url) != gravixNormalizeRegionUrl(url)
          ? homeWarmHit
          : null;
      // 0.12.5 (GravixRegionHomeGuard.fleetUrlIsFallback): none of them decided and [url] is
      // a fleet url without a room home: the gateway's nearest region, [url] the last rung
      final nearestHit = measuredPick != null || estPick != null || homeWarmHit != null || anchorHit != null
          ? null
          : gravixNearestJoinRegion(url, _regionEntries, homeRegion: homeRegion, media: joinMedia);
      final nearestPick =
          nearestHit != null && gravixNormalizeRegionUrl(nearestHit.entry.url) != gravixNormalizeRegionUrl(url)
          ? nearestHit
          : null;
      // 0.15.0 (GravixAutoRegion.timeZonePick): nothing above decided (nothing measured, no
      // directory held: a cold start) and the url is the app's fleet url or the URL-free
      // stand-in: the built-in regions ranked by the device time zone (the token's list
      // ranked the same way when it has one). Field: a Dhaka app passing blr1 joined
      // blr1 on every cold start. Not for a viewer with a room home region: the home
      // rule keeps it on the host's region.
      final tzHit =
          measuredPick != null ||
              homeFastHit != null ||
              remembered != null ||
              (regionProbe && effectiveRegionUrls.isNotEmpty) ||
              anchorHit != null ||
              homeWarmHit != null ||
              estPick != null ||
              nearestHit != null ||
              (homeRegion != null && homeRegion.isNotEmpty) ||
              !(urlFree || gravixIsAutoRegionHint(url))
          ? null
          : gravixTimeZoneJoinRegion(_regionEntries, media: joinMedia);
      var joinSource = 'token';
      if (measuredPick != null) {
        if (_regionEntries.isEmpty) _regionEntries = measuredList;
        _probeStartedAt = DateTime.now();
        timeline
          ?..regionFromCache = true
          ..mark(GravixJoinStep.regionProbeStart)
          ..mark(GravixJoinStep.regionProbeEnd);
        raceOutcome = GravixRegionRaceOutcome(
          results: const [],
          elapsed: Duration.zero,
          winner: measuredPick.url,
          fallbackReason: GravixRegionFallbackReason.none,
        );
        connectUrl = measuredPick.url;
        joinSource = 'measured';
        connectLadder = gravixRegionFallbackLadder(
          outcome: raceOutcome,
          candidates: [for (final e in measuredList) e.url],
          pinnedUrl: url,
        );
        report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: measuredPick.url);
        connectionReport.value = report;
        gravixDebugPrint('🌍 region: ${measuredPick.url} measured at start-up');
      } else if (homeFastHit != null) {
        connectUrl = homeFastHit.entry.url;
        joinSource = 'home-warm';
        unprobedReason = GravixRegionChoiceReason.homeFast;
        if (gravixNormalizeRegionUrl(connectUrl) != gravixNormalizeRegionUrl(url)) connectLadder = [url];
        report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: connectUrl);
        connectionReport.value = report;
      } else if (remembered != null) {
        // Repeat join: go now, and let the race run behind it. The background
        // race is never awaited and cannot fail this connect; it only decides
        // what the NEXT join remembers.
        _probeStartedAt = DateTime.now();
        fromCache = true;
        timeline?.regionFromCache = true;
        final entries = _regionEntries;
        unawaited(
          _regionProber
              .raceEntries(entries, pinnedUrl: gravixRacePinnedUrl(url))
              .then((fresh) => _regionCache.record(url, fresh, candidates: entries), onError: (Object _) {}),
        );
        raceOutcome = GravixRegionRaceOutcome(
          results: const [],
          elapsed: Duration.zero,
          winner: remembered.url,
          fallbackReason: GravixRegionFallbackReason.none,
        );
        connectUrl = remembered.url;
        joinSource = 'cache';
        // Nothing probed, nothing failed: the other candidates in gateway
        // order, then the pinned url.
        connectLadder = gravixRegionFallbackLadder(
          outcome: raceOutcome,
          candidates: effectiveRegionUrls,
          pinnedUrl: url,
        );
        report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: remembered.url);
        connectionReport.value = report;
        gravixDebugPrint('🌍 region: ${remembered.url} from memory (${remembered.rtt.inMilliseconds}ms last race)');
      } else if (regionProbe && effectiveRegionUrls.isNotEmpty) {
        _probeStartedAt = DateTime.now();
        // raceEntries, not race: an entry carrying the gateway's probe_url is
        // probed at that endpoint and region-verified. With no probe_url on any
        // entry it is exactly race(). The pinned url gets the 15ms tie-break
        // (JS parity): it keeps the join unless another region is clearly faster.
        timeline
          ?..regionFromCache = false
          ..mark(GravixJoinStep.regionProbeStart);
        // With parallelTokenAndProbe the race may already be running (or done):
        // what is awaited here is then only what is LEFT of it, and that
        // remainder is what `ms.regionProbe` reports - the tap-path cost.
        final outcome =
            await (_matchingEarlyRace(earlyRace, url, _regionEntries) ??
                _regionProber.raceEntries(_regionEntries, pinnedUrl: gravixRacePinnedUrl(url)));
        timeline?.mark(GravixJoinStep.regionProbeEnd);
        raceOutcome = outcome;
        if (regionDecisionCache) _regionCache.record(url, outcome, candidates: _regionEntries);
        connectUrl = outcome.winner ?? url;
        joinSource = outcome.winner == null ? 'token' : 'race';
        // What to try if the winner's WebSocket refuses: the remaining
        // candidates, then the pinned url. Empty when there is nothing else.
        connectLadder = gravixRegionFallbackLadder(outcome: outcome, candidates: effectiveRegionUrls, pinnedUrl: url);
        report = report.copyWith(
          connectedUrl: connectUrl,
          winningRegionUrl: outcome.winner,
          probeResults: outcome.results,
          regionSelection: outcome.elapsed,
          fallbackReason: outcome.fallbackReason,
        );
        connectionReport.value = report;
        gravixDebugPrint(
          outcome.winner == null
              ? '🌍 region probe: no responder (${outcome.fallbackReason.name}), using pinned $url'
              : '🌍 region probe: ${outcome.winner} won in ${outcome.elapsed.inMilliseconds}ms',
        );
      } else if (anchorHit != null) {
        // 0.13.0: the stored anchor first, the pinned url as the last rung
        connectUrl = anchorHit.entry.url;
        joinSource = 'anchor';
        unprobedReason = GravixRegionChoiceReason.anchor;
        if (gravixNormalizeRegionUrl(connectUrl) != gravixNormalizeRegionUrl(url)) connectLadder = [url];
        report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: connectUrl);
        connectionReport.value = report;
      } else if (homeWarmPick != null) {
        // 0.12.5: the run still sampling, home already answered warm: home first, the pinned
        // url as the last rung
        connectUrl = homeWarmPick.entry.url;
        joinSource = 'home-warm';
        unprobedReason = GravixRegionChoiceReason.homeWarm;
        connectLadder = [url];
        report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: connectUrl);
        connectionReport.value = report;
      } else if (estPick != null && gravixNormalizeRegionUrl(estPick.entry.url) != gravixNormalizeRegionUrl(url)) {
        // 0.9.0: the estimate's region first, the pinned url as the last rung
        connectUrl = estPick.entry.url;
        joinSource = 'est';
        unprobedReason = GravixRegionChoiceReason.est;
        connectLadder = [url];
        report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: connectUrl);
        connectionReport.value = report;
      } else if (estPick != null) {
        joinSource = 'est';
        unprobedReason = GravixRegionChoiceReason.est;
      } else if (nearestPick != null) {
        connectUrl = nearestPick.entry.url;
        joinSource = 'nearest';
        unprobedReason = GravixRegionChoiceReason.nearest;
        connectLadder = [url];
        report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: connectUrl);
        connectionReport.value = report;
      } else if (nearestHit != null) {
        joinSource = 'nearest';
        unprobedReason = GravixRegionChoiceReason.nearest;
      } else if (homeWarmHit != null) {
        joinSource = 'home-warm'; // the given url IS the warm home
        unprobedReason = GravixRegionChoiceReason.homeWarm;
      } else if (tzHit != null) {
        joinSource = 'timezone';
        unprobedReason = GravixRegionChoiceReason.nearest;
        if (gravixNormalizeRegionUrl(tzHit.url) != gravixNormalizeRegionUrl(url)) {
          connectUrl = tzHit.url;
          if (!urlFree) connectLadder = [url];
          report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: connectUrl);
          connectionReport.value = report;
        }
      }
      // 0.15.0 (GravixAutoRegion.autoFailover): the ladder. Before, every pick but the
      // measured one and the race had `[the app's url]` behind it, and nothing at all when
      // the pick WAS that url or there was no url: a drained node (500 for a new room) then
      // ended the join. Now the token's regions, the server-ranked directory and the
      // time-zone ranked built-in list fill it, a region that refused in the last 60 s goes
      // last (it is not the first pick either), the app's fleet url is the last rung, and
      // one connect dials at most GravixAutoRegion.maxRungs regions. A url outside the
      // fleet (the app's own server) keeps its old ladder: it is dialled as given.
      if (GravixAutoRegion.failoverOn && (urlFree || gravixIsAutoRegionHint(url))) {
        final planned = gravixAutoRegionLadder(
          first: connectUrl,
          sourceLadder: connectLadder,
          hintUrl: urlFree ? null : url,
          tokenEntries: _regionEntries,
          media: joinMedia,
        );
        if (gravixNormalizeRegionUrl(planned.first) != gravixNormalizeRegionUrl(connectUrl)) {
          GravixRegionLog.step(
            'avoid',
            'pick=${gravixRegionOfUrl(connectUrl, known: [..._regionEntries, ...kGravixRegionSnapshot]) ?? '?'} refused lately'
                ' -> ${gravixRegionOfUrl(planned.first, known: [..._regionEntries, ...gravixLastRegionDirectory(), ...kGravixRegionSnapshot]) ?? '?'}',
          );
          connectUrl = planned.first;
          report = report.copyWith(connectedUrl: connectUrl, winningRegionUrl: connectUrl);
          connectionReport.value = report;
        }
        connectLadder = planned.sublist(1);
      }
      GravixRegionLog.step(
        'pick',
        'join -> ${gravixRegionOfUrl(connectUrl, known: [..._regionEntries, ...gravixLastRegionDirectory()]) ?? Uri.tryParse(connectUrl)?.host ?? '?'}'
            ' source=$joinSource media=${joinMedia.name}${homeRegion == null ? '' : ' home=$homeRegion'}'
            ' ${regionWaited.cause}'
            '${anchorHit == null || joinSource != 'anchor' ? '' : ' anchor(stored ${anchorHit.entry.region}, run in flight)'}'
            '${nearestHit != null && joinSource == 'nearest' ? ' nearest(${nearestHit.cause}) token-url=fallback' : ''}'
            '${estPick == null ? (measuredPick == null && homeRegion != null && joinSource == 'token' ? ' est-fallback(none)' : '') : ' est-fallback(${estPick.pick.reason.wire} home=$homeRegion:${estPick.pick.homeEstMs}ms best=${estPick.pick.bestRegion}:${estPick.pick.bestEstMs}ms)'}',
      );
      // 0.12.5: the connection opened to home during the wait: kept for a pick on home
      GravixEarlySignal.settle(connectUrl, owner: this);

      _url = url;
      _joinWatch = joinWatch;
      _firstAudioSeen = false;

      // v2 routing must own the session BEFORE a Room exists: it captures its
      // foreign-call baseline before anything of ours writes AudioManager, and
      // takes the session off Room lifecycle (see _configureAudioSessionV2). So
      // under v2 the overlap is limited to the pure-HTTP step above (the probe
      // race); only v1 also overlaps the WebSocket/ICE/DTLS below.
      if (parallelAudioSession && _v2Active) await audioReady;

      final options = RoomOptions(
        adaptiveStream: enableVideo, // only meaningful for video
        dynacast: true, // server stops forwarding unsubscribed tracks → CPU saver
        defaultAudioCaptureOptions: _audioCaptureOptions,
        defaultAudioPublishOptions: _audioPublishOptions(red: red == GravixRedMode.on),
        defaultVideoPublishOptions: _videoPublishOptions(lowDataMode),
        // Skips the explicit track.stop() on unpublish ONLY. It does not keep
        // an unpublished track reusable: removePublishedTrack always ends in
        // pub.dispose(), which disposes the track (the 0.4.14 data saver's
        // republish failed on exactly that - iOS field 2026-10-11). The data
        // saver now changes the encodings in place (GravixDataSaver).
        stopLocalTrackOnUnpublish: false,
        reconnectPolicy: reconnectPolicy,
        foregroundService: foregroundService,
        recovery: recovery,
        noiseSuppression: noiseSuppression,
        gravixMutedMusicNotSpeaking: mutedMusicNotSpeaking,
        // (RoomOptions.fastPublish used to be set here. Nothing reads it - not
        // in this fork and not upstream; publisher negotiation is started early
        // by the SERVER's JoinResponse.fastPublish, in engine.dart. Setting it
        // only suggested a join-time optimisation that was not happening.)
      );
      final room = _createRoomSeam?.call(options) ?? Room(roomOptions: options);

      // GRAVIX (0.4.15): the region entries name Room.connectedRegion
      room.gravixRegionHints = [
        for (final e in _regionEntries) e,
        // 0.9.0: an estimate's region outside the token's list still names Room.connectedRegion
        if (estPick != null && !_regionEntries.any((e) => e.region == estPick.entry.region)) estPick.entry,
        if (nearestPick != null && !_regionEntries.any((e) => e.region == nearestPick.entry.region)) nearestPick.entry,
        // 0.12.5: and a warm home's
        if (homeWarmPick != null && !_regionEntries.any((e) => e.region == homeWarmPick.entry.region))
          homeWarmPick.entry,
        if (anchorHit != null && !_regionEntries.any((e) => e.region == anchorHit.entry.region)) anchorHit.entry,
        if (homeFastHit != null && !_regionEntries.any((e) => e.region == homeFastHit.entry.region)) homeFastHit.entry,
        // 0.15.0: the built-in regions name Room.connectedRegion for a time-zone pick / rung
        if (GravixAutoRegion.enabled)
          for (final e in kGravixRegionSnapshot)
            if (!_regionEntries.any((x) => x.region == e.region)) e,
      ];
      // GRAVIX (2026-10-21): a failover tries regions taking this join's media first
      room.gravixJoinMedia = joinMedia;
      // GRAVIX (0.9.0): the latency move keeps a viewer whose home is close enough
      room.gravixHomeRegion = homeRegion;
      // a video refusal raises the session's media: a later rejoin keeps it
      room.gravixOnJoinMediaRaised = (m) => _declaredMedia = m;
      // <candidate:fastAnswer>
      // 0.13.1: on by default (GravixViewerFastStart.fastAnswer); false here or there = the upstream order
      room.engine.gravixFastAnswer = fastAnswer ?? GravixViewerFastStart.fastAnswer;
      // </candidate:fastAnswer>
      // <candidate:earlyCallAudio>
      // WHEN matters as much as whether. The activation occupies Android's main
      // thread (Flutter's platform thread) for ~200 ms wherever it is put, and
      // every platform-channel call made meanwhile waits behind it. Started at the
      // top of connect() it simply moved the wait: the audio-session step went from
      // 18 to 230 ms (phone, LAN, 2026-09-20). The one stretch of a join that needs
      // no platform call is the WebSocket dial (DNS + TCP + TLS + upgrade, in
      // dart:io) - so it starts when the signal client says it is about to dial,
      // once per connect() even if the connect ladder dials again. Not under
      // routing v2, which owns session activation itself.
      if (earlyCallAudio && !_v2Active) {
        var fired = false;
        final cancel = room.engine.signalClient.events.on<SignalConnectingEvent>((_) {
          if (fired) return;
          fired = true;
          timeline?.notePath('svc:earlyCallAudioStart');
          unawaited(
            GravixEarlyCallAudio.start().then((started) {
              earlyCallAudioStarted = started;
              timeline?.notePath('svc:earlyCallAudioDone', detail: started);
            }),
          );
        });
        _earlyCallAudioCancel = cancel;
      }
      // </candidate:earlyCallAudio>
      final phaseSink = onJoinPhase;
      if (phaseSink != null) {
        unawaited(_joinPhases?.dispose());
        _joinPhases = room.watchJoinPhases(startedAt: joinTimeline?.tapAt ?? _connectStartedAt, onPhase: phaseSink);
      }
      _joiningRoom = room;
      _listener = room.createListener();
      _bindEvents(room, _listener!);
      if (timeline != null) _attachTimeline(room, timeline);

      // The winner first, then down the ladder. A probe answers over HTTPS and
      // the join goes over a WebSocket, so the winner can pass one and refuse the
      // other; this used to log the error and return false with every other
      // region - and the pinned url - untried. Re-connecting the same Room after
      // a failed attempt is what the core's own region retry does.
      final winnerUrl = connectUrl;
      attemptedUrl = connectUrl;
      _ignoreJoinFailureEvents = connectLadder.isNotEmpty;
      final ladderUrls = [connectUrl, ...connectLadder];
      var rungIsLast = true;
      try {
        final base = connectOptions ?? const ConnectOptions();
        connectUrl = await gravixConnectWithLadder(
          urls: ladderUrls,
          // round 2: the ladder says which rung is the last (a 503 retry hint can reorder it).
          // Round 3 (R5): the bound is null (the platform's hedged dial) until a rung timed out,
          // then GravixAutoRegion.afterTimeoutRung
          onRung: ({required bool last, Duration? bound}) {
            rungIsLast = last;
            room.engine.gravixJoinDialTimeout = bound;
          },
          attempt: (candidate) {
            if (_joinLeaveRequested) throw StateError('left (disconnect) while joining');
            attemptedUrl = candidate;
            timeline?.beginAttempt();
            // 0.4.13: only the last url retries its join (ConnectOptions.joinRetries);
            // a failure on an earlier one moves down the ladder at once
            _attemptConnectOptions = rungIsLast ? base : base.copyWith(joinRetries: 0);
            return _connectRoom(room, candidate, token);
          },
          dialTimeout: base.timeouts.connection,
          known: () => [..._regionEntries, ...gravixLastRegionDirectory(), ...kGravixRegionSnapshot],
          media: joinMedia,
          isRetryable: (e) => !_joinLeaveRequested && gravixIsRegionRetryable(e),
          // 0.15.0: the log names regions; a failed region is remembered as refused
          regionOf: (u) => gravixRegionOfUrl(
            u,
            known: [..._regionEntries, ...gravixLastRegionDirectory(), ...kGravixRegionSnapshot],
          ),
          budget: GravixAutoRegion.connectBudget,
          // 0.12.5: the SDK's pick answered 401: the app's own url once (another fleet's keys)
          // (only where the SDK replaced a fleet url: a pick from the app's own region list
          // that answers 401 is a real refusal)
          appUrl: !urlFree && GravixRegionHomeGuard.fleetUrlIsFallback && connectUrl != url && gravixIsFleetJoinUrl(url)
              ? url
              : null,
        );
      } catch (_) {
        // Whatever was remembered for this pin just refused; keep the refuser
        // out of the memory for a while (it will still pass its probe).
        if (regionDecisionCache) _regionCache.forget(url, refusedUrl: winnerUrl);
        rethrow;
      } finally {
        // 0.13.0: a connection kept for this join that its dial did not take is closed
        GravixEarlySignal.release(this);
      }
      if (connectUrl != winnerUrl) {
        report = report.copyWith(connectedUrl: connectUrl);
        if (regionDecisionCache && raceOutcome != null) {
          // The winner refused and the ladder rescued the join. Penalise the
          // refuser, and remember where the join LANDED: a WebSocket that
          // connected beats any probe.
          _regionCache.forget(url, refusedUrl: winnerUrl);
          final landed = connectUrl;
          _regionCache.recordLanded(
            url,
            url: landed,
            region: _regionEntries
                .firstWhere(
                  (e) => e.url == landed,
                  orElse: () => GravixRegionUrl(region: kGravixUnknownRegion, url: landed),
                )
                .region,
            rtt: raceOutcome.results.where((r) => r.url == landed && r.ok).firstOrNull?.elapsed,
          );
        }
      }

      // 0.4.13: disconnect() came while this join was in flight (a retry made
      // that window longer): the join is not used. Nothing is published yet.
      if (_joinLeaveRequested) {
        try {
          await room.disconnect();
        } catch (_) {}
        try {
          await room.dispose();
        } catch (_) {}
        throw StateError('left (disconnect) while joining');
      }

      // GRAVIX (0.9.0): landed on a url no fresh measurement chose: a refresh now, so the room's
      // latency move can act after the confirm delay instead of the next 5-minute refresh
      if (joinSource != 'measured' && joinSource != 'race' || gravixJoinMeasureState() != 'fresh') {
        gravixRefreshAfter('join-source=$joinSource');
      }

      // Everything after this point (mic, routing) needs the session. Normally it
      // finished long ago: the transport above took hundreds of ms.
      if (parallelAudioSession) await audioReady;

      report = report.copyWith(connected: true, joinToConnected: joinWatch.elapsed);
      connectionReport.value = report;
      timeline?.connectedUrl = connectUrl;
      final joinMs = joinWatch.elapsedMilliseconds;

      // The region decision, the moment it is final. No await on audio, no
      // timeout, no session-length condition — a join that dies two seconds
      // later still reports which edge it landed on. This is the whole reason
      // the report is split in two.
      _connectedAt = DateTime.now();
      if (raceOutcome != null) {
        _emitRegionReport(pinnedUrl: url, chosenUrl: connectUrl, outcome: raceOutcome, cached: fromCache);
        _armFirstAudioTimeout();
      } else {
        // 0.13.0 (JS parity): a report for every pick source. The pick refused and a
        // later rung of the ladder carried the join: `connect-ladder`.
        _emitRegionReport(
          pinnedUrl: url,
          chosenUrl: connectUrl,
          outcome: null,
          unprobedReason: connectUrl != winnerUrl ? GravixRegionChoiceReason.connectLadder : unprobedReason,
        );
        _armFirstAudioTimeout();
      }

      _room = room;
      _joiningRoom = null;
      _attemptConnectOptions = null;
      _endJoinMic();
      roomMusic.attach(room);
      _startAwayRttWatch(room);
      if (regionProbe && regionReprobeOnRestart && effectiveRegionUrls.isNotEmpty) {
        room.engine.restartRegionStrategy = GravixProbeRestartStrategy(
          pinnedUrl: url,
          entries: _regionEntries,
          prober: _regionProber,
          cache: regionDecisionCache ? _regionCache : null,
          // the session's media now: video after a refusal (review #7)
          media: () => room.gravixJoinMedia,
        );
      }
      _seedRemoteFacing();
      isConnected.value = true;
      if (GravixForegroundService.effective(_foregroundService).enabled) {
        // the SDK's own lifecycle observer, only while the service is enabled
        GravixForegroundService.addBackgroundSink(this, setAppBackgrounded);
      }

      // Debug: periodic video stats so quality problems are diagnosable from
      // logcat (which layer viewers get, and what limits the publisher).
      // No-op in release builds — dumpVideoStats returns immediately.
      if (kDebugMode && enableVideo) {
        _statsTimer?.cancel();
        _statsTimer = Timer.periodic(const Duration(seconds: 5), (_) => dumpVideoStats());
      }
      // Auto data-saver: hosts only (video publish), runs in release too.
      if (enableVideo) {
        lowDataActive.value = lowDataMode;
        _dataSaver.start();
      }

      // Replicate legacy onUserJoined firing for everyone already present.
      for (final p in room.remoteParticipants.values) {
        final uid = p.identity;
        onUserJoined?.call(uid);
        // Surface any video tracks already published.
        for (final pub in p.videoTrackPublications) {
          final t = pub.track;
          if (t != null) onRemoteVideoTrack?.call(uid, t);
        }
      }

      timeline?.publishInBackground = publishInBackground;
      Future<void> publishInitial() async {
        // Music mixing: install the native mixer callback before the mic may
        // start recording (cheap no-op when the feature is unused).
        // The service's own post-connect platform calls go into the subscriber-path
        // log: they share the platform thread with the core's offer/answer handling
        // for the offer that carries the first audio track, and a serialised await is
        // one of the things that path log exists to find.
        timeline?.notePath('svc:musicInstallStart');
        try {
          await music.install();
        } catch (e) {
          gravixDebugPrint('Music mixer install skipped: $e');
        }
        timeline?.notePath('svc:musicInstallEnd');

        // Only a publisher pays this step: enabling the mic is where the OS
        // permission prompt (first run) and the capture start are paid.
        if (publishMic) timeline?.mark(GravixJoinStep.micPermissionStart);
        // Through the same serializer as every toggle (0.4.4 left this one
        // outside it: a toggle that came in while this step was blocked on the
        // permission dialog ran a second transition beside it, and a
        // setMicEnabled(false) then never returned). A tap during the join set
        // _wantedMic already and wins over [publishMic].
        _wantedMic ??= publishMic;
        if (!micGate.isCompleted) micGate.complete();
        Future<void> micStep() async {
          await (_micWorker ??= _runMicWorker());
          if (publishMic) timeline?.mark(GravixJoinStep.micPermissionEnd);
          if (publishMic) timeline?.mark(GravixJoinStep.micPublished);
          timeline?.notePath('svc:setMicDone');
        }

        // The RTC core opens the camera; the video effect (if any) is attached
        // to the new track inside setCameraEnabled.
        if (enableVideo && fastJoin) {
          // 0.4.8 (GravixFastJoin): mic and camera side by side. They are
          // independent captures, and the core no longer serialises a camera
          // publish behind a microphone one. Up to 0.4.7 the camera waited for
          // the whole mic step (capture start + AddTrack round trip), 0.2-0.55 s
          // on a phone. eagerError false: both steps finish before an error of
          // either one surfaces (the camera step reports its own errors).
          await Future.wait([micStep(), _setCameraEnabledNow(true)]);
        } else {
          await micStep();
          if (enableVideo) await _setCameraEnabledNow(true);
        }

        if (_v2Active) {
          // AFTER the track is live, and on BOTH paths. WebRTC reprograms
          // AudioManager when playout starts, so a single apply gets overwritten;
          // the ladder re-asserts once the ADM has settled. v1 applied once and
          // skipped video rooms entirely.
          GravixAudioRouting.foreignCall.ourSessionActive = true;
          GravixAudioRouting.foreignCall.start();
          GravixAudioRouting.routeManager.applyAfterTrackStart(reason: 'connect');
        } else if (!enableVideo) {
          await _routeAudioPreferringExternal();
        }
        timeline?.notePath('svc:audioRouteDone');
      }

      if (publishInBackground) {
        final publishing = publishInitial()
            .whenComplete(() {
              // a publication that failed before its mic step must not hold toggles
              if (!micGate.isCompleted) micGate.complete();
            })
            .catchError((Object e) {
              gravixDebugPrint('Gravix background publish failed: $e');
            });
        _initialPublish = publishing;
        unawaited(
          publishing.whenComplete(() {
            if (identical(_initialPublish, publishing)) _initialPublish = null;
          }),
        );
      } else {
        await publishInitial();
      }

      _redMode = red;
      if (red == GravixRedMode.auto && publishMic) _startRedAuto(redLossThresholdPct);

      gravixDebugPrint('✅ Gravix connected room="${room.name}" id="${localParticipant?.identity}"');

      if (timeline != null) {
        timeline.mark(GravixJoinStep.connectReturned);
        _armTimelineTimeout();
      }
      _queueJoinAnalytics(
        analyticsSink,
        token,
        GravixJoinAnalyticsReport(
          connectionId: _connectionId!,
          url: connectUrl,
          region: _regionOf(connectUrl),
          participantSid: room.localParticipant?.sid,
          joinMs: joinMs,
          success: true,
          regionsMeasured: _regionsMeasuredForReport(),
        ),
      );
      return true;
    } catch (e) {
      gravixDebugPrint('❌ Gravix connect error: $e');
      lastConnectError = e;
      _joiningRoom = null;
      _attemptConnectOptions = null;
      // publishMicOnJoin: a capture the room never took (the join failed before
      // its first attempt) is stopped; the room stopped the ones it took
      _endJoinMic();
      // earlyMicTrack: a join that failed before its mic step must not leave the
      // capture running (the app may not call disconnect() after a failed join)
      final early = _earlyMic;
      _earlyMic = null;
      if (early != null) unawaited(_disposeEarlyMic(early));
      // <candidate:earlyCallAudio>
      // A join that died before a peer connection existed leaves nothing whose
      // disposal would make flutter_webrtc give call audio back.
      if (earlyCallAudioStarted) unawaited(GravixEarlyCallAudio.stop());
      unawaited(_earlyCallAudioCancel?.call());
      _earlyCallAudioCancel = null;
      // </candidate:earlyCallAudio>
      // recordableAudio (0.14.0): a failed or abandoned join gives the engine-wide
      // playout profile back (voice), like a leave; a next attempt enters again
      if (recordableAudio) await _recordable.leaveRoom();
      // A join that failed still reports how far it got.
      _queueJoinAnalytics(
        analyticsSink,
        token,
        GravixJoinAnalyticsReport(
          connectionId: _connectionId!,
          url: attemptedUrl,
          region: _regionOf(attemptedUrl),
          joinMs: joinWatch.elapsedMilliseconds,
          success: false,
          error: gravixRedactError(e.toString(), token: token),
          regionsMeasured: _regionsMeasuredForReport(),
        ),
      );
      _emitTimeline(GravixJoinTimelineEnd.disconnect);
      connectionReport.value = report;
      isConnected.value = false;
      if (_ignoreJoinFailureEvents && !_joinLeaveRequested) {
        // Every url on the ladder refused (a join the app left is not reported). The per-attempt joinFailure events were
        // swallowed so the app was not told "disconnected" mid-retry; tell it now,
        // ONCE - which is what a single failed attempt always did.
        onDisconnected?.call();
      }
      return false;
    }
  }

  // ══ STANDBY (pre-connect the signalling host) ══════════════════════════════
  /// Opens the signalling connection's TCP + TLS for a later [connect] to [url]
  /// with [token], ahead of the user's tap; the join's WebSocket upgrade then
  /// goes over it (one round trip instead of TCP + TLS + upgrade). Resolves true
  /// when one is open; never throws. Same contract as the JS SDK's
  /// `room.standby(url, token)`: the exact url + token of the join, used for at
  /// most 110 s, a call on one older than 45 s opens a replacement, at most 4
  /// kept, a join waits up to 1.5 s for one still opening, idempotent (call it
  /// every 15-20 s from the lobby as a liveness tick). Unlike the JS SDK it is
  /// NOT a protocol-level standby socket (that one is a single-peer-connection
  /// join on the server, which this SDK does not speak): see
  /// lib/src/rtc_core/src/support/websocket/standby_io.dart. No-op on web.
  ///
  /// Also reads the device info the join's URL carries, so the tap does not.
  ///
  /// [rttMs]: the round trip to that host if the app knows it (its region probe).
  /// The join's upgrade over the standby connection gets 3 x RTT (0.4-1.5 s;
  /// 0.8 s under 30 ms; 1.5 s unknown) before a fresh dial races it, and the
  /// connection that did not answer is closed (timeline `standby.outcome:
  /// stalled_redialed`, with `freshUpMs` / `freshConnects`).
  ///
  /// Same as [GravixStandby.open] (0.4.8), which needs no service.
  ///
  /// Not while this service is already joining or in that room as that identity
  /// (2026-10-05): nothing to warm then; resolves false.
  Future<bool> standby(String url, String token, {int? rttMs}) {
    final key = gravixSessionKey(token);
    if (key != null &&
        (_connectInFlight?.key == key ||
            gravixKeepSession(
              key: key,
              token: token,
              sessionKey: _sessionKey,
              sessionToken: _sessionToken,
              state: _room?.connectionState,
            ))) {
      return Future<bool>.value(false);
    }
    return GravixStandby.open(url, token, rttMs: rttMs);
  }

  /// Call when the app comes back to the foreground: every standby connection is
  /// closed and opened again. One opened while the app was paused (behind a
  /// permission dialog) is not trusted -- the join's upgrade
  /// over such a connection went unanswered. Never throws.
  Future<void> reopenStandby() => GravixStandby.reopenAll();

  /// Closes every standby connection (the app goes to the background; reopen by
  /// calling [standby] again, or [reopenStandby]).
  Future<void> closeStandby() => GravixStandby.closeAll();

  /// The standby connection for (url, token): `open` (with its age), `opening`,
  /// `dead` or `none`.
  GravixStandbyState standbyState(String url, String token) => GravixStandby.state(url, token);

  // ══ CALL STATS ═════════════════════════════════════════════════════════════
  /// Round-trip time of the selected ICE candidate pair of each peer connection,
  /// ms (see [gravixSelectedPairRttMs]); null for a PC that is missing or has no
  /// measurement yet. Never throws.
  Future<({double? publisherMs, double? subscriberMs})> selectedPairRtt() async {
    final room = _room;
    if (room == null) return (publisherMs: null, subscriberMs: null);
    Future<double?> read(RTCPeerConnection? pc) async {
      if (pc == null) return null;
      try {
        final reports = await pc.getStats();
        return gravixSelectedPairRttMs([
          for (final r in reports) (id: r.id, type: r.type, timestampUs: r.timestamp, values: r.values),
        ]);
      } catch (_) {
        return null;
      }
    }

    final engine = room.engine;
    final pub = await read(engine.publisher?.pc);
    final sub = await read(engine.subscriber?.pc);
    return (publisherMs: pub, subscriberMs: sub);
  }

  /// One [ping] measurement: the selected ICE pair's round trip on the primary
  /// peer connection, else on whichever one has a measurement. Never throws.
  @visibleForTesting
  Future<double?> readPingMs() async {
    final room = _room;
    if (room == null) return null;
    final seam = debugPingStats;
    if (seam != null) {
      try {
        return gravixSelectedPairRttMs(await seam(room));
      } catch (_) {
        return null;
      }
    }
    final engine = room.engine;
    final seen = <RTCPeerConnection>{};
    for (final pc in [engine.primary?.pc, engine.subscriber?.pc, engine.publisher?.pc]) {
      if (pc == null || !seen.add(pc)) continue;
      try {
        final reports = await pc.getStats();
        final ms = gravixSelectedPairRttMs([
          for (final r in reports) (id: r.id, type: r.type, timestampUs: r.timestamp, values: r.values),
        ]);
        if (ms != null) return ms;
      } catch (_) {}
    }
    return null;
  }

  /// Test seam for [readPingMs].
  @visibleForTesting
  Future<List<GravixStat>> Function(Room room)? debugPingStats;

  // ══ PREWARM (call when the room list opens) ════════════════════════════════

  final Future<void> Function(String httpUrl) _prepareConnection;
  final Future<bool> Function() _requestMicPermission;

  /// The core's `Room.prepareConnection`, minus the Room: one HEAD to the
  /// signalling host. A Room cannot be used for this here because [connect]
  /// tears down and rebuilds its Room on every join, which would throw the
  /// warmed object away.
  ///
  /// What this is KNOWN to buy on a phone: the DNS answer is in the OS resolver
  /// cache when the WebSocket dials a moment later. What it is NOT known to
  /// buy: a TLS session resumption — the HEAD and the WebSocket use different
  /// dart:io clients, and whether the session ticket survives between them is
  /// unverified. Measure it (`ms.wsOpen` with and without); do not assume it.
  static Future<void> _defaultPrepareConnection(String httpUrl) async {
    await sdkHttpHead(Uri.parse(httpUrl)).timeout(const Duration(seconds: 3));
  }

  /// Asks for the microphone the only way available without adding a
  /// permissions plugin to every app that depends on this SDK: open an audio
  /// capture and close it at once. First run = the OS prompt, away from the tap;
  /// later runs = a few ms. It DOES light the mic indicator briefly, which is
  /// why it is off unless asked for. Apps with their own permission flow should
  /// use that and leave this off.
  static Future<bool> _defaultRequestMicPermission() async {
    final track = await LocalAudioTrack.create();
    await track.stop();
    await track.dispose();
    return true;
  }

  /// Does, BEFORE the tap, everything a join can do before the tap — so the tap
  /// itself pays only for WebSocket + ICE + DTLS.
  ///
  /// Call it when the room list opens (or a room row becomes visible):
  ///
  /// ```dart
  /// unawaited(room.prewarm(tokenProvider: provider, request: request, regionProbe: true));
  /// // … user taps …
  /// await room.connectWithTokenProvider(tokenProvider: provider, request: request, regionProbe: true);
  /// ```
  ///
  ///  1. **token** — fetched into [tokenProvider]'s cache; the join then issues
  ///     no token request.
  ///  2. **region** — with [regionProbe]: the probe race runs now and its winner
  ///     goes into the region decision cache, so the join takes the "from
  ///     memory" path and awaits no probe. (Needs `regionDecisionCache: true` on
  ///     the join, which is the default.)
  ///  3. **prepareConnection** — a HEAD to the chosen signalling host (DNS, and
  ///     whatever TLS state the platform keeps; see [_defaultPrepareConnection]).
  ///  4. **audio** — [warmAudioSession] instantiates the audio-session plugin
  ///     (its first call is the slow one) without changing any audio state.
  ///     [configureAudioSession] additionally APPLIES the call category now; on
  ///     iOS that interrupts other apps' audio the moment the list opens, so it
  ///     is off unless asked for. Ignored under audio routing v2, whose session
  ///     bring-up is tied to a room.
  ///  5. **mic** — [requestMicPermission], see [_defaultRequestMicPermission].
  ///
  /// Steps 1→2→3 run in order (each needs the previous one's answer); 4 and 5
  /// run alongside them. Never throws. Pass the SAME [regionProbe] the join will
  /// use. Safe to call repeatedly: a second call within the token's and the
  /// decision's lifetime costs one HEAD and nothing else.
  ///
  /// Nothing here touches a connected room; audio steps are skipped while one is
  /// connected.
  Future<GravixPrewarmReport> prewarm({
    required GravixTokenProvider tokenProvider,
    required GravixTokenRequest request,
    bool regionProbe = false,
    bool prepareConnection = true,
    bool warmAudioSession = true,
    bool configureAudioSession = false,
    bool requestMicPermission = false,
  }) async {
    final total = Stopwatch()..start();
    final errors = <String>[];
    Duration? tokenTook, regionTook, prepareTook, audioTook;
    bool? tokenFromCache, regionFromCache, micGranted;
    String? chosenUrl;

    Future<void> network() async {
      final GravixJoinCredentials credentials;
      final watch = Stopwatch()..start();
      try {
        credentials = await tokenProvider.getCredentials(request);
      } catch (e) {
        errors.add('token: ${e is GravixTokenException ? e.reason.name : e.runtimeType}');
        return;
      }
      tokenTook = watch.elapsed;
      tokenFromCache = credentials.fromCache;
      chosenUrl = credentials.url;

      final entries = credentials.regionEntries;
      if (regionProbe && entries.isNotEmpty) {
        watch
          ..reset()
          ..start();
        try {
          final remembered = _regionCache.read(credentials.url, credentials.regionUrls);
          if (remembered != null) {
            regionFromCache = true;
            chosenUrl = remembered.url;
          } else {
            regionFromCache = false;
            final outcome = await _regionProber.raceEntries(entries, pinnedUrl: gravixRacePinnedUrl(credentials.url));
            _regionCache.record(credentials.url, outcome, candidates: entries);
            chosenUrl = outcome.winner ?? credentials.url;
          }
          regionTook = watch.elapsed;
        } catch (e) {
          errors.add('region: ${e.runtimeType}');
        }
      }

      if (prepareConnection) {
        watch
          ..reset()
          ..start();
        try {
          await _prepareConnection(toHttpUrl(chosenUrl!));
          prepareTook = watch.elapsed;
        } catch (e) {
          errors.add('prepareConnection: ${e.runtimeType}');
        }
      }
    }

    Future<void> audio() async {
      if (isConnected.value) return;
      if (warmAudioSession || configureAudioSession) {
        final watch = Stopwatch()..start();
        try {
          final session = await AudioSession.instance;
          if (configureAudioSession && !GravixAudioRouting.v2) await session.configure(_v1AudioSessionConfiguration);
          audioTook = watch.elapsed;
        } catch (e) {
          errors.add('audioSession: ${e.runtimeType}');
        }
      }
      if (requestMicPermission) {
        try {
          micGranted = await _requestMicPermission();
        } catch (e) {
          micGranted = false;
          errors.add('micPermission: ${e.runtimeType}');
        }
      }
    }

    await Future.wait<void>([network(), audio()]);
    final report = GravixPrewarmReport(
      total: total.elapsed,
      token: tokenTook,
      tokenFromCache: tokenFromCache,
      region: regionTook,
      regionFromCache: regionFromCache,
      chosenUrl: chosenUrl,
      prepareConnection: prepareTook,
      audioSession: audioTook,
      micPermissionGranted: micGranted,
      errors: List<String>.unmodifiable(errors),
    );
    gravixDebugPrint('🔥 Gravix prewarm: ${report.toJson()}');
    return report;
  }

  /// [connect], with the token coming from a [GravixTokenProvider] instead of
  /// the app. The url, the token and the `region_urls` (slug + `probe_url`
  /// included) all come out of the provider's credentials, so the probe race
  /// and the connect ladder get exactly what the gateway sent — nothing for the
  /// app to thread through by hand, and nothing to drop on the way.
  ///
  /// No added round trip: when the provider already holds a usable token
  /// for [request] — because the app called `getCredentials` or [prewarm] when
  /// the room list opened — this issues no token request at all and goes
  /// straight to [connect]. Only a cold provider pays for the token here, which
  /// is the same one request a key+secret client always paid.
  ///
  /// Returns false (and does not throw) when the token cannot be obtained, to
  /// match [connect]'s contract; the reason is in [lastTokenError].
  Future<bool> connectWithTokenProvider({
    required GravixTokenProvider tokenProvider,
    required GravixTokenRequest request,
    bool publishMic = false,
    bool enableVideo = false,
    bool lowDataMode = false,
    bool regionProbe = false,
    bool regionDecisionCache = true,
    bool regionReprobeOnRestart = false,
    bool parallelTokenAndProbe = false,
    GravixJoinTimelineInput? joinTimeline,
    bool parallelAudioSession = false,
    String? analyticsUrl,
    // <candidate:fastAnswer>
    bool? fastAnswer,
    // </candidate:fastAnswer>
    // <candidate:earlyCallAudio>
    bool earlyCallAudio = false,
    // </candidate:earlyCallAudio>
    // see connect's `dtx` (on by default)
    bool dtx = true,
    // see connect's `red` / `redLossThresholdPct` (RED on by default)
    GravixRedMode red = GravixRedMode.on,
    double redLossThresholdPct = kGravixRedLossThresholdPct,
    // see connect's `foregroundService`
    GravixForegroundServiceOptions? foregroundService,
    // see connect's `publishMicOnJoin`
    bool publishMicOnJoin = false,
  }) async {
    lastTokenError = null;
    final GravixJoinCredentials credentials;
    final tokenStart = DateTime.now();
    _earlyRace = null;
    if (parallelTokenAndProbe && regionProbe) _startEarlyRace(tokenProvider, request, regionDecisionCache);
    try {
      credentials = await tokenProvider.getCredentials(request);
    } on GravixTokenException catch (e) {
      _earlyRace = null;
      gravixDebugPrint('❌ Gravix token error: $e');
      lastTokenError = e;
      return false;
    }
    return connect(
      // 0.15.0: a token server that sends no url (or an empty one) gets a URL-free join
      url: credentials.url.isEmpty ? null : credentials.url,
      token: credentials.token,
      publishMic: publishMic,
      enableVideo: enableVideo,
      lowDataMode: lowDataMode,
      regionEntries: credentials.regionEntries,
      homeRegion: credentials.homeRegion,
      regionProbe: regionProbe,
      regionDecisionCache: regionDecisionCache,
      regionReprobeOnRestart: regionReprobeOnRestart,
      // The token step belongs to the same timeline as the join it was for. On a
      // cache hit it is ~0 ms and `tokenFromCache` says why.
      joinTimeline: joinTimeline?.copyWith(
        tokenRequestStart: tokenStart,
        tokenRequestEnd: DateTime.now(),
        tokenFromCache: credentials.fromCache,
      ),
      parallelAudioSession: parallelAudioSession,
      analyticsUrl: analyticsUrl,
      // <candidate:fastAnswer>
      fastAnswer: fastAnswer,
      // </candidate:fastAnswer>
      // <candidate:earlyCallAudio>
      earlyCallAudio: earlyCallAudio,
      // </candidate:earlyCallAudio>
      dtx: dtx,
      red: red,
      redLossThresholdPct: redLossThresholdPct,
      foregroundService: foregroundService,
      publishMicOnJoin: publishMicOnJoin,
    );
  }

  /// Why the last [connectWithTokenProvider] could not get a token; null when
  /// it could (or has not run).
  GravixTokenException? lastTokenError;

  /// 0.15.0: the error that ended the last failed [connect] (after its region ladder: the
  /// last region's error); null after a connect that joined. [connect] itself returns
  /// false, as before.
  Object? lastConnectError;

  // ══ TOKEN AND PROBE IN PARALLEL (parallelTokenAndProbe) ════════════════════
  //
  // The probe race needs the region list, and the region list arrives IN the
  // token response — so on a cold start the two are inherently sequential and
  // nothing here changes that. But the list changes on the scale of deployments
  // while a token lives for minutes: when this provider has ALREADY seen a
  // response for this request (now expired), the race can start on that list
  // while the fresh token is fetched. The result is used only if the fresh
  // response names the same pinned url and the same region entries; otherwise it
  // is dropped and the join races normally, as if the flag were off.
  ({String pinnedUrl, List<GravixRegionUrl> entries, Future<GravixRegionRaceOutcome> outcome})? _earlyRace;

  void _startEarlyRace(GravixTokenProvider provider, GravixTokenRequest request, bool decisionCache) {
    // A usable token means no token wait to overlap with.
    if (provider.peek(request) != null) return;
    final stale = provider.lastKnown(request);
    if (stale == null || stale.regionEntries.isEmpty) return; // cold start
    // A remembered decision means the join will not race at all.
    if (decisionCache && _regionCache.read(stale.url, stale.regionUrls) != null) return;
    final outcome = _regionProber.raceEntries(stale.regionEntries, pinnedUrl: gravixRacePinnedUrl(stale.url));
    // The join may never collect it (token error, list changed).
    outcome.ignore();
    _earlyRace = (pinnedUrl: stale.url, entries: stale.regionEntries, outcome: outcome);
  }

  /// The early race, if it was run on exactly what this join would race on.
  static Future<GravixRegionRaceOutcome>? _matchingEarlyRace(
    ({String pinnedUrl, List<GravixRegionUrl> entries, Future<GravixRegionRaceOutcome> outcome})? early,
    String pinnedUrl,
    List<GravixRegionUrl> entries,
  ) {
    if (early == null || early.pinnedUrl != pinnedUrl || early.entries.length != entries.length) return null;
    for (var i = 0; i < entries.length; i++) {
      final a = early.entries[i], b = entries[i];
      if (a.url != b.url || a.region != b.region || a.probeUrl != b.probeUrl) return null;
    }
    return early.outcome;
  }

  /// v2 session bring-up. See the internal audio-routing design notes for why each
  /// step is ordered the way it is.
  Future<void> _configureAudioSessionV2() async {
    // The guard needs a room to guard; without one it does nothing.
    GravixAudioRouting.sessionGuard.host = this;

    // BEFORE anything in our stack writes AudioManager, and only while no room
    // is connected — inside a room the communication profile legitimately holds
    // MODE_IN_COMMUNICATION, and recording that as the baseline would make the
    // foreign-call detector's signal B fire forever.
    await GravixAudioRouting.foreignCall.captureBaseline();
    GravixAudioRouting.foreignCall.noteConnectStarted();

    // Take the session off Room lifecycle. `disconnect()` above is exactly the
    // stale-Room teardown that kills a live session in automatic mode.
    await GravixAudioRouting.sessionOwner.claim();
    await GravixAudioRouting.sessionOwner.start('connect');

    // The route manager owns becomingNoisy and device changes from here, so the
    // v1 becomingNoisy listener is deliberately not installed on this path.
    await GravixAudioRouting.routeManager.start();

    // Interruptions are still ours: the detector treats one as a corroborator,
    // never a verdict, and the mic-restore behaviour is unchanged from v1.
    final session = await AudioSession.instance;
    await _interruptionSub?.cancel();
    _interruptionSub = session.interruptionEventStream.listen((event) {
      GravixAudioRouting.foreignCall.onInterruptionSeen();
      _onInterruption(event);
    });
  }

  /// One definition, so a prewarm that configures the session early applies
  /// exactly what [connect] applies a moment later (values unchanged).
  static final AudioSessionConfiguration _v1AudioSessionConfiguration = AudioSessionConfiguration(
    avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
    avAudioSessionCategoryOptions:
        AVAudioSessionCategoryOptions.allowBluetooth | AVAudioSessionCategoryOptions.allowBluetoothA2dp,
    avAudioSessionMode: AVAudioSessionMode.videoChat,
    avAudioSessionRouteSharingPolicy: AVAudioSessionRouteSharingPolicy.defaultPolicy,
    androidAudioAttributes: const AndroidAudioAttributes(
      contentType: AndroidAudioContentType.speech,
      usage: AndroidAudioUsage.voiceCommunication,
    ),
    androidAudioFocusGainType: AndroidAudioFocusGainType.gainTransientMayDuck,
    androidWillPauseWhenDucked: false,
  );

  Future<void> _configureAudioSession() async {
    final session = await AudioSession.instance;
    await session.configure(_v1AudioSessionConfiguration);

    await _interruptionSub?.cancel();
    _interruptionSub = session.interruptionEventStream.listen(_onInterruption);

    await _becomingNoisySub?.cancel();
    _becomingNoisySub = session.becomingNoisyEventStream.listen((_) {
      // Headphones unplugged mid-call — not a call interruption, just route
      // change. The OS / RTC core usually fall back to speaker on their own;
      // log it so it's visible if users report sudden loud audio.
      gravixDebugPrint('🔌 Audio route becoming noisy (headphones unplugged?)');
    });
  }

  void _onInterruption(AudioInterruptionEvent event) {
    // Pulling the status bar / notification shade or briefly minimizing fires a
    // TRANSIENT or DUCK focus loss — NOT a real interruption. Recovering from
    // those toggles the mic off and is the cause of the auto-mute. Ignore them;
    // only handle a genuine interruption (incoming phone call = unknown/pause).
    if (event.type == AudioInterruptionType.duck) {
      gravixDebugPrint('🔉 Transient duck — ignoring, keeping mic as-is');
      return;
    }

    if (event.begin) {
      gravixDebugPrint('☎️ Audio interruption STARTED (type=${event.type})');
      _wasMicEnabledBeforeInterruption = !isMicMuted.value;
    } else {
      gravixDebugPrint('✅ Audio interruption ENDED — restoring mic/session');
      _recoverAfterInterruption();
    }
  }

  @visibleForTesting
  Future<void> debugRecoverAfterInterruption({required bool micWasEnabled}) {
    _wasMicEnabledBeforeInterruption = micWasEnabled;
    return _recoverAfterInterruption();
  }

  Future<void> _recoverAfterInterruption() async {
    if (!isConnected.value) return;
    try {
      final session = await AudioSession.instance;
      await session.setActive(true); // reclaim the session from the OS

      // Force the RTC core to recreate the native audio track rather than
      // trust a track object that was bound to a now-dead session. Through the
      // mic serializer (field review 2026-09-30: this path called the core
      // directly, beside the toggle worker): off, 250 ms, then the wanted state
      // -- the state before the interruption, unless the user toggled since.
      _micRecycle = true;
      _wantedMic ??= _wasMicEnabledBeforeInterruption;
      isMicMuted.value = !_wantedMic!;
      await (_micWorker ??= _runMicWorker());
      if (_v2Active) {
        // The mic was just re-enabled, which reprograms AudioManager — this is
        // a track start like any other, so it gets the ladder, not one shot.
        GravixAudioRouting.routeManager.applyAfterTrackStart(reason: 'interruptionEnd');
      } else {
        await _routeAudioPreferringExternal(); // re-assert route post-call
      }

      gravixDebugPrint(
        '🎤 Mic state restored after interruption: '
        'enabled=$_wasMicEnabledBeforeInterruption',
      );
    } catch (e) {
      gravixDebugPrint('Error recovering audio after interruption: $e');
    }
  }

  Future<void> _disposeAudioSession() async {
    await _interruptionSub?.cancel();
    _interruptionSub = null;
    await _becomingNoisySub?.cancel();
    _becomingNoisySub = null;
    if (!_v2Active) return;
    _v2Active = false;
    final foreignCall = GravixAudioRouting.foreignCall;
    foreignCall.ourSessionActive = false;
    // Drops the baseline with it: it describes a moment that has passed, and
    // keeping it across a teardown is what let one bad reading confirm a
    // foreign call on every later join for the rest of the app's life.
    foreignCall.stop();
    await GravixAudioRouting.routeManager.dispose();
    await GravixAudioRouting.sessionOwner.stop('leave');
    GravixAudioRouting.sessionGuard.host = null;
  }

  /// Reconnect with a fresh token. Use for:
  ///  • role promotion (viewer→cohost: pass a token with canPublish=true)
  ///  • token expiry refresh
  /// There's a brief (~sub-second) audio gap. For seamless promotion, use the
  /// server-side participant update instead and skip this.
  Future<bool> reconnectWithToken(
    String newToken, {
    bool publishMic = false,
    bool enableVideo = false,
    bool lowDataMode = false,
    List<String> regionUrls = const <String>[],
    List<GravixRegionUrl> regionEntries = const <GravixRegionUrl>[],
    String? homeRegion,
    // null = the current call's (connect's `media`)
    GravixRoomMedia? media,
    bool regionProbe = false,
    bool regionDecisionCache = true,
    bool regionReprobeOnRestart = false,
    // null = the current call's (connect's `dtx`)
    bool? dtx,
    // null = the current call's (connect's `foregroundService`)
    GravixForegroundServiceOptions? foregroundService,
  }) async {
    if (_url == null) return false;
    // regionEntries is forwarded too. Until 2026-09-19 only the bare url strings
    // were, so a reconnect lost the region slugs (the report said "unknown") and
    // every probe_url (the race fell back to HEAD on the signalling origin).
    return connect(
      url: _url!,
      token: newToken,
      publishMic: publishMic,
      enableVideo: enableVideo,
      lowDataMode: lowDataMode,
      regionUrls: regionUrls,
      regionEntries: regionEntries,
      homeRegion: homeRegion,
      media: media ?? _declaredMedia,
      regionProbe: regionProbe,
      regionDecisionCache: regionDecisionCache,
      regionReprobeOnRestart: regionReprobeOnRestart,
      dtx: dtx ?? _dtx,
      foregroundService: foregroundService ?? _foregroundService,
    );
  }

  Future<bool> _hasExternalAudioRoute() async {
    final session = await AudioSession.instance;
    final devices = await session.getDevices();
    return devices.any(
      (d) =>
          d.type == AudioDeviceType.bluetoothA2dp ||
          d.type == AudioDeviceType.bluetoothSco ||
          d.type == AudioDeviceType.bluetoothLe ||
          d.type == AudioDeviceType.wiredHeadset ||
          d.type == AudioDeviceType.wiredHeadphones,
    );
  }

  Future<void> _routeAudioPreferringExternal() async {
    if (await _hasExternalAudioRoute()) {
      await Hardware.instance.setSpeakerphoneOn(false); // let BT/wired take it
    } else {
      await Hardware.instance.setSpeakerphoneOn(true);
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  EVENTS  — replaces registerEventHandler(RtcEngineEventHandler(...))
  // ═══════════════════════════════════════════════════════════════════════════
  /// Identities the core dropped during the full restart in progress that have
  /// not come back yet (null: no full restart in progress).
  Set<String>? _restartDropped;

  void _flushRestartDropped() {
    final gone = _restartDropped;
    _restartDropped = null;
    if (gone == null) return;
    for (final uid in gone) {
      gravixDebugPrint('Remote user $uid left (during the reconnect)');
      onUserOffline?.call(uid);
    }
  }

  void _bindEvents(Room room, EventsListener<RoomEvent> listener) {
    _restartDropped = null; // a new room never inherits a restart in progress
    listener
      ..on<RoomJoinRetryEvent>((e) {
        gravixDebugPrint('Gravix join: attempt failed (${e.error}); joining again, retry ${e.retry}/${e.maxRetries}');
        _timeline?.notePath('svc:joinRetry', detail: e.retry);
        if (!_disposed) joinRetry.value = e;
        onJoinRetry?.call(e);
      })
      ..on<LocalTrackPublishedEvent>((e) {
        // singer mode: a new microphone track (join, reconnect, republish)
        // gets its processing and bitrate again
        if (_singer.active && e.publication.source == TrackSource.microphone) unawaited(_singer.onMicPublished());
      })
      ..on<ParticipantConnectedEvent>((e) {
        final uid = e.participant.identity;
        // re-announced after a full restart and never really gone: no callback
        if (_restartDropped?.remove(uid) ?? false) return;
        gravixDebugPrint('Remote user $uid joined');
        onUserJoined?.call(uid);
      })
      ..on<ParticipantDisconnectedEvent>((e) {
        final uid = e.participant.identity;
        activeSpeakers.value = {...activeSpeakers.value}..remove(uid);
        final dropped = _restartDropped;
        if (dropped != null) {
          // a full restart drops everyone; who really left is known at the end
          dropped.add(uid);
          return;
        }
        gravixDebugPrint('Remote user $uid left');
        onUserOffline?.call(uid);
      })
      // ActiveSpeakers gives the full speaking set each change → replace
      // wholesale.
      ..on<ActiveSpeakersChangedEvent>((e) {
        final speaking = <String>{};
        for (final p in e.speakers) {
          final uid = p.identity;
          speaking.add(uid);
        }
        // ✅ Also include local participant if they're in the speakers list
        // (the SFU sometimes excludes local from e.speakers).
        final local = _room?.localParticipant;
        if (local != null) {
          final localSpeaking = e.speakers.any((p) => p.identity == local.identity);
          if (localSpeaking) speaking.add(local.identity);
        }
        activeSpeakers.value = speaking;
      })
      // Track muted/unmuted by the remote — ≈ onUserMuteAudio.
      ..on<TrackMutedEvent>((e) {
        final uid = e.participant.identity;
        if (e.publication.kind == TrackType.AUDIO) {
          activeSpeakers.value = {...activeSpeakers.value}..remove(uid);
          onUserMuteAudio?.call(uid, true);
        }
      })
      ..on<TrackUnmutedEvent>((e) {
        final uid = e.participant.identity;
        if (e.publication.kind == TrackType.AUDIO) {
          onUserMuteAudio?.call(uid, false);
        }
      })
      // Video track ready (video rooms).
      //   ..on<TrackSubscribedEvent>((e) {
      //     final track = e.track;
      //     final uid = e.participant.identity;
      //     if (track is VideoTrack) {
      //       onRemoteVideoTrack?.call(uid, track);
      //     }
      //   })
      ..on<TrackUnsubscribedEvent>((e) {
        final uid = e.participant.identity;
        if (e.track is VideoTrack) {
          onRemoteVideoTrackRemoved?.call(uid);
        }
      })
      ..on<RoomDisconnectedEvent>((e) {
        if (_ignoreJoinFailureEvents && e.reason == DisconnectReason.joinFailure) {
          gravixDebugPrint('🌍 a region refused the join; the connect ladder is handling it');
          return;
        }
        gravixDebugPrint('⚠️ Gravix disconnected: ${e.reason}');
        diagnostics.reportError('disconnected (${e.reason})');
        _flushRestartDropped();
        isConnected.value = false;
        onDisconnected?.call();
      })
      // RoomReconnectingEvent = a FULL restart (a resume is RoomResumingEvent): the
      // core drops every remote participant and re-creates the ones still in the
      // room, announcing them again before RoomReconnectedEvent (room.dart). The
      // identity callbacks report only the real changes: onUserOffline for who
      // left during the outage, onUserJoined for who joined, nothing for the rest
      // (0.4.6; before, everyone got onUserOffline and nobody onUserJoined).
      // GRAVIX (0.8.4): a track a reconnect could not bring back: the app shows the truth
      ..on<LocalTrackRepublishFailedEvent>((e) {
        if (_disposed) return;
        diagnostics.reportError('${e.publication.source.name} could not be republished after a reconnect');
        if (e.publication.source == TrackSource.microphone) {
          _micApplied = false;
          isMicMuted.value = true;
          if (recordableAudio) _recordable.toListenerSoon();
        } else if (e.publication.source == TrackSource.camera) {
          isCameraEnabled.value = false;
          unawaited(
            _effect.onCameraStopped().whenComplete(() {
              // not the mark of a camera a reopen is opening or has published meanwhile
              final live = localParticipant?.getTrackPublicationBySource(TrackSource.camera)?.track;
              final reopened = _ownerCameraPublished() && !identical(live, e.publication.track);
              if (!_effectCameraOnInFlight && !reopened) _markEffectCamera(false);
            }),
          );
        }
      })
      ..on<RoomReconnectingEvent>((_) {
        gravixDebugPrint('Gravix reconnecting…');
        _restartDropped ??= <String>{};
      })
      ..on<RoomReconnectedEvent>((_) {
        gravixDebugPrint('Gravix reconnected');
        _flushRestartDropped();
      })
      ..on<ParticipantAttributesChanged>((e) {
        final uid = e.participant.identity;
        final facing = e.participant.attributes['cameraFacing'];
        if (facing != null) {
          remoteFacing.value = {...remoteFacing.value, uid: facing};
        }
      })
      ..on<TrackSubscribedEvent>((e) {
        final uid = e.participant.identity;
        final track = e.track;
        if (track is AudioTrack) {
          _timeline?.mark(GravixJoinStep.firstAudioSubscribed);
          _noteFirstRemoteAudio();
        }
        if (track is VideoTrack) {
          final facing = e.participant.attributes['cameraFacing'];
          if (facing != null) {
            remoteFacing.value = {...remoteFacing.value, uid: facing};
          }
          onRemoteVideoTrack?.call(uid, track);
        }
      });
  }

  /// Stamps join-to-first-audio the first time a remote audio track is
  /// subscribed — the first moment the user could actually hear someone else.
  /// Only the first one counts; later subscriptions are not a new join.
  void _noteFirstRemoteAudio() {
    _emitFirstAudioReport(DateTime.now());
    if (_firstAudioSeen) return;
    final watch = _joinWatch;
    final report = connectionReport.value;
    if (watch == null || report == null) return;
    _firstAudioSeen = true;
    connectionReport.value = report.copyWith(joinToFirstAudio: watch.elapsed);
  }

  // ══ SPLIT PROBE TELEMETRY ══════════════════════════════════════════════════

  // ══ JOIN TIMELINE ══════════════════════════════════════════════════════════

  /// Subscribes to the events the engine ALREADY emits; nothing under rtc_core/
  /// is edited for this. The one step with no usable event is ICE-connected:
  /// the `onIceConnectionState` callback looks like it, and the first real phone
  /// join showed it firing AFTER the peer connection was connected (see
  /// [GravixJoinStep.iceConnected] for why). It is read from getStats() instead,
  /// by [_startIcePoll].
  void _attachTimeline(Room room, GravixJoinTimelineRecorder timeline) {
    final engine = room.engine;
    // The one observation point that needed a line in the vendored core: the
    // offer/answer steps emit no event. See Engine.gravixTimelineHook.
    engine.gravixTimelineHook = (step, detail) {
      if (!identical(_timeline, timeline)) return;
      switch (step) {
        case 'offerReceived':
          timeline.notePath('offerHandlerStart', detail: gravixOfferAudioSummary(detail as String?));
        default:
          timeline.notePath(step, detail: detail);
      }
    };
    _timelineCancels
      ..add(engine.signalClient.events.on<SignalConnectingEvent>((_) => timeline.mark(GravixJoinStep.wsConnectStart)))
      // publishMicOnJoin: the mic is published by the join itself (the mic step
      // after connect() then only finds it; mark keeps this first time)
      ..add(
        engine.events.on<EngineJoinMicPublishedEvent>((e) {
          timeline.notePath('svc:micPublishedInJoin', detail: e.inFirstOffer);
          timeline.mark(GravixJoinStep.micPublished);
        }),
      )
      ..add(
        engine.signalClient.events.on<SignalConnectedEvent>((_) {
          timeline
            ..mark(GravixJoinStep.wsOpen)
            ..standby = engine.signalClient.gravixStandby;
        }),
      )
      // The signal client's event, not the engine's: the engine re-emits its own
      // only after it has built the peer connections, which is tens of ms of
      // phone CPU that would otherwise be booked as server time.
      ..add(engine.signalClient.events.on<SignalJoinResponseEvent>((_) => timeline.mark(GravixJoinStep.joinResponse)))
      ..add(
        engine.signalClient.events.on<SignalOfferEvent>((_) {
          timeline
            ..noteOffer()
            ..notePath('offerArrived');
        }),
      )
      ..add(engine.signalClient.events.on<SignalParticipantUpdateEvent>((_) => timeline.notePath('participantUpdate')))
      ..add(engine.events.on<EngineTrackAddedEvent>((e) => timeline.notePath('trackAdded', detail: e.track.kind)))
      ..add(
        room.events.on<TrackPublishedEvent>(
          (e) => timeline.notePath('trackPublished', detail: e.publication.kind.name),
        ),
      )
      ..add(
        room.events.on<TrackSubscribedEvent>(
          (e) => timeline.notePath('trackSubscribed', detail: e.publication.kind.name),
        ),
      )
      ..add(
        engine.events.on<EngineJoinResponseEvent>((_) {
          timeline.mark(GravixJoinStep.pcSetupDone);
          // The peer connections exist from here on, so there is something to poll.
          _startIcePoll(room, timeline);
        }),
      )
      ..add(
        engine.events.on<EnginePeerStateUpdatedEvent>((event) {
          if (!event.isPrimary ||
              event.state != RTCPeerConnectionState.RTCPeerConnectionStateConnected ||
              timeline.has(GravixJoinStep.pcConnected)) {
            return;
          }
          timeline
            ..mark(GravixJoinStep.pcConnected)
            ..notePath('pcConnected');
          // If the ICE mark is missing here it STAYS missing and `ms.dtls` is
          // null. Back-filling it with this timestamp would report a 0 ms DTLS
          // handshake, which is a fabricated number.
          _timelineIcePoll?.cancel();
          _timelineIcePoll = null;
          _timelinePairRead = _readSelectedPair(room, timeline);
          _startFirstAudioPoll(room, timeline);
        }),
      );
  }

  /// libwebrtc serves getStats() from a cache for 50 ms, so polling faster than
  /// this returns the same snapshot again and resolves nothing.
  static const Duration _icePollInterval = Duration(milliseconds: 50);

  /// Finds the moment ICE is up and DTLS is not yet, between the JoinResponse and
  /// the peer connection reporting connected. Runs only for that window (a few
  /// hundred ms) and only while a timeline is recording.
  void _startIcePoll(Room room, GravixJoinTimelineRecorder timeline) {
    _timelineIcePoll?.cancel();
    Future<void> tick() async {
      if (_timelineIcePolling || !identical(_timeline, timeline) || timeline.dtlsFirstSeenUp != null) return;
      _timelineIcePolling = true;
      try {
        _noteConnectivity(timeline, await _timelineStats(room, timeline, inbound: false));
      } catch (_) {
        // A metric. The PC may be mid-teardown on a failed attempt.
      } finally {
        _timelineIcePolling = false;
      }
    }

    _timelineIcePoll = Timer.periodic(_icePollInterval, (_) => tick());
    unawaited(tick());
  }

  void _noteConnectivity(GravixJoinTimelineRecorder timeline, List<GravixStat> stats, {bool fromPoll = true}) {
    final iceDone = timeline.iceFirstSeenUp != null;
    if (iceDone && (!fromPoll || timeline.dtlsFirstSeenUp != null)) return;
    final seen = gravixConnectivityFrom(stats);
    timeline.icePolls++;
    if (!seen.known) return;
    final now = DateTime.now();
    final staleBy = gravixStatsStaleness(stats, now);
    final takenAt = now.subtract(staleBy);
    if (fromPoll && timeline.nominatedFirstSeen == null) {
      final nominated = stats.any((st) => st.type == 'candidate-pair' && st.values['nominated'] == true);
      if (nominated) {
        timeline.nominatedFirstSeen = takenAt;
      } else {
        timeline.nominatedLastUnseen = takenAt;
      }
    }
    for (final st in stats) {
      if (st.type != 'transport') continue;
      final role = st.values['dtlsRole'];
      if (role is String) timeline.dtlsRole = role;
      final changes = st.values['selectedCandidatePairChanges'];
      if (changes is num) timeline.pairChanges = changes.toInt();
    }
    if (!iceDone) {
      if (!seen.iceUp) {
        timeline.iceLastSeenDown = takenAt;
        return;
      }
      timeline
        ..iceFirstSeenUp = takenAt
        ..dtlsUpWhenIceFirstSeenUp = seen.dtlsUp;
      // Only a snapshot of the in-between state pins the boundary. One that shows
      // DTLS up as well only says "both happened since the last snapshot".
      if (!seen.dtlsUp) timeline.mark(GravixJoinStep.iceConnected, staleBy: staleBy);
    }
    // Field review 2026-09-30 (Android ICE -> pcConnected 540-935 ms at 10 ms
    // RTT): the poll runs on until the STATS show DTLS connected, so the handshake
    // is told apart from the `connected` callback's trip to Dart. Only from the
    // poll that runs BEFORE pcConnected: a read after it proves nothing.
    if (!fromPoll) return;
    if (seen.dtlsUp) {
      timeline
        ..dtlsFirstSeenUp = takenAt
        ..notePath('stats:dtlsConnected');
      _timelineIcePoll?.cancel();
      _timelineIcePoll = null;
    } else {
      timeline.dtlsLastSeenDown = takenAt;
    }
  }

  Future<List<GravixStat>> _timelineStats(
    Room room,
    GravixJoinTimelineRecorder timeline, {
    required bool inbound,
  }) async {
    final watch = Stopwatch()..start();
    try {
      return await _readStats(room, inbound: inbound);
    } finally {
      timeline.statsCallMs.add(watch.elapsedMilliseconds);
    }
  }

  Future<List<GravixStat>> _readStats(Room room, {required bool inbound}) async {
    final seam = debugTimelineStats;
    if (seam != null) return seam(room, inbound: inbound);
    final engine = room.engine;
    // Inbound media arrives on the subscriber PC; the pair that gated the join is
    // the primary's. They are the same PC for a subscriber-primary session.
    final transport = inbound ? (engine.subscriber ?? engine.publisher) : engine.primary;
    final pc = transport?.pc;
    if (pc == null) return const <GravixStat>[];
    final reports = await pc.getStats();
    return [for (final r in reports) (id: r.id, type: r.type, timestampUs: r.timestamp, values: r.values)];
  }

  Future<void> _readSelectedPair(Room room, GravixJoinTimelineRecorder timeline) async {
    try {
      // libwebrtc answers getStats() from a cache for 50 ms. This read comes right
      // after the PC connected, so it can be handed the ICE poll's snapshot from
      // BEFORE it connected - seen on the phone as `pair: null, dtlsState: "new"`
      // on a join that was plainly connected. Read again until the snapshot has
      // caught up with the event; give up after ~300 ms and report what was seen.
      var stats = await _timelineStats(room, timeline, inbound: false);
      for (var i = 0; i < 5 && identical(_timeline, timeline); i++) {
        final seen = gravixConnectivityFrom(stats);
        if (seen.dtlsUp && gravixSelectedPairFrom(stats).pair != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 60));
        stats = await _timelineStats(room, timeline, inbound: false);
      }
      if (!identical(_timeline, timeline)) return;
      // Also the last chance to learn that ICE came up (unresolved, by then).
      _noteConnectivity(timeline, stats, fromPoll: false);
      final found = gravixSelectedPairFrom(stats);
      timeline
        ..pair = found.pair
        ..dtlsState = found.dtlsState;
      if (found.pair?.isFallback ?? false) {
        // Loud, because nothing else in the SDK says it: this join did not get
        // direct UDP to the SFU. It will have been slower, and media quality on
        // TCP/TURN is worse under loss.
        gravixDebugPrint('⚠️ Gravix join fell back to ${found.pair!.transport} (no direct UDP path to the SFU)');
      }
    } catch (e) {
      gravixDebugPrint('join timeline: could not read the selected pair: $e');
    }
  }

  void _startFirstAudioPoll(Room room, GravixJoinTimelineRecorder timeline) {
    _timelinePoll?.cancel();
    _timelinePoll = Timer.periodic(timeline.input.firstAudioPoll, (_) async {
      // getStats() on a busy phone can take longer than the interval; never
      // stack a second call on top of one that has not come back.
      if (_timelinePolling || !identical(_timeline, timeline)) return;
      _timelinePolling = true;
      try {
        final stats = await _timelineStats(room, timeline, inbound: true);
        if (!identical(_timeline, timeline)) return;
        final staleBy = gravixStatsStaleness(stats, DateTime.now());
        if (gravixHasInboundAudioPacket(stats)) {
          timeline
            ..mark(GravixJoinStep.firstAudioPacket, staleBy: staleBy)
            ..noteFirstPacket(stats);
        }
        if (gravixHasPlayedAudio(stats)) {
          timeline.mark(GravixJoinStep.firstAudioPlayoutProxy, staleBy: staleBy);
          // A packet must have arrived for a sample to be played; if the two
          // were first seen in the same tick they share its timestamp.
          timeline.mark(GravixJoinStep.firstAudioPacket, staleBy: staleBy);
          timeline.firstAudioEvidence = gravixInboundAudioEvidence(stats, staleBy);
          // The marks above are already taken, so waiting here moves no number.
          await _timelinePairRead?.timeout(const Duration(milliseconds: 500), onTimeout: () {});
          // publishInBackground: first audio can come before the mic is live; wait
          // (bounded) so the report carries `micPublished` too
          await _initialPublish?.timeout(const Duration(seconds: 3), onTimeout: () {});
          if (!identical(_timeline, timeline)) return;
          _emitTimeline(GravixJoinTimelineEnd.firstAudio);
        }
      } catch (_) {
        // Stats can throw while the PC is closing. It is a metric: keep going
        // until the timeout rather than break anything.
      } finally {
        _timelinePolling = false;
      }
    });
  }

  void _armTimelineTimeout() {
    _timelineTimeout?.cancel();
    _timelineTimeout = Timer(kGravixFirstAudioTimeout, () => _emitTimeline(GravixJoinTimelineEnd.timeout));
  }

  /// Exactly once per join, whichever comes first: the playout proxy, the
  /// timeout, the disconnect. An empty room or a failed join still reports.
  void _emitTimeline(GravixJoinTimelineEnd end) {
    final timeline = _timeline;
    if (timeline == null || _timelineEmitted) return;
    _timelineEmitted = true;
    final report = timeline.build(end, sdkVersion: kGravixSdkVersion);
    _stopTimeline();
    _flushJoinAnalytics(report);
    if (_disposed) return;
    joinTimeline.value = report;
    if (logJoinTimelines) unawaited(gravixLogJoinTimeline(report));
    onJoinTimeline?.call(report);
  }

  void _stopTimeline() {
    _timelinePoll?.cancel();
    _timelinePoll = null;
    _timelineIcePoll?.cancel();
    _timelineIcePoll = null;
    _timelineTimeout?.cancel();
    _timelineTimeout = null;
    _timelinePairRead = null;
    for (final cancel in _timelineCancels) {
      unawaited(cancel());
    }
    _timelineCancels.clear();
    _timeline = null;
  }

  /// Opaque per-connect correlation id. `connect()`-scoped and never reused,
  /// so the two events of one join can be joined and two joins cannot be
  /// confused for one.
  String _newConnectionId() => const Uuid().v4();

  /// Builds and emits the region event. Called exactly once per probed
  /// connect, at the moment the transport reports connected. The building
  /// itself is [buildGravixRegionReport] — a pure function, because that half
  /// is the cross-SDK contract and has to be testable on its own.
  void _emitRegionReport({
    required String pinnedUrl,
    required String chosenUrl,
    required GravixRegionRaceOutcome? outcome,
    bool cached = false,
    GravixRegionChoiceReason? unprobedReason,
  }) {
    final id = _connectionId;
    final startedAt = _connectStartedAt;
    final connectedAt = _connectedAt;
    if (id == null || startedAt == null || connectedAt == null) return;

    final report = buildGravixRegionReport(
      connectionId: id,
      candidates: _regionEntries,
      pinnedUrl: pinnedUrl,
      chosenUrl: chosenUrl,
      anyResponder: outcome?.winner != null,
      results: {
        if (outcome != null)
          for (final r in outcome.results) r.url: (ok: r.ok, elapsed: r.elapsed),
      },
      unprobedReason: outcome == null ? (unprobedReason ?? GravixRegionChoiceReason.token) : null,
      known: gravixLastRegionDirectory(),
      probeStartedAt: _probeStartedAt ?? startedAt,
      connectStartedAt: startedAt,
      connectedAt: connectedAt,
      cached: cached,
      regionsMeasured: _regionsMeasuredForReport(),
    );
    regionReport.value = report;
    onRegionReport?.call(report);
  }

  /// Guarantees the first-audio event fires even in a silent room, so a
  /// consumer joining the two events never waits forever for a row that is
  /// never coming.
  void _armFirstAudioTimeout() {
    _firstAudioTimeout?.cancel();
    _firstAudioTimeout = Timer(kGravixFirstAudioTimeout, () => _emitFirstAudioReport(null));
  }

  /// Emits the first-audio event exactly once per probed connect: on the first
  /// remote audio track, on the timeout, or on disconnect — whichever is
  /// first. [at] is null when no audio was ever heard.
  void _emitFirstAudioReport(DateTime? at) {
    if (_firstAudioEmitted) return;
    final id = _connectionId;
    final connectedAt = _connectedAt;
    // No region event was emitted (an unprobed connect), so there is nothing
    // to correlate with and nothing to report.
    if (id == null || connectedAt == null || regionReport.value?.connectionId != id) return;
    _firstAudioEmitted = true;
    _firstAudioTimeout?.cancel();
    _firstAudioTimeout = null;

    final report = buildGravixFirstAudioReport(connectionId: id, connectedAt: connectedAt, firstAudioAt: at);
    firstAudioReport.value = report;
    onFirstAudioReport?.call(report);
  }

  Future<void> _seedRemoteFacing() async {
    final participants = _room?.remoteParticipants.values ?? [];
    gravixDebugPrint("got remote users ${participants.map((e) => e.attributes)}");
    for (final p in participants) {
      final uid = p.identity;
      final facing = p.attributes['cameraFacing'];
      if (facing != null) {
        gravixDebugPrint("got user cameraFacing ${uid} ${facing}");
        remoteFacing.value = {...remoteFacing.value, uid: facing};
      }
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  RED (redundant audio)  — gravix_red_mode.dart
  // ═══════════════════════════════════════════════════════════════════════════
  AudioCaptureOptions get _audioCaptureOptions => AudioCaptureOptions(
    echoCancellation: true,
    noiseSuppression: true,
    autoGainControl: true,
    highPassFilter: true, // cuts low-frequency room rumble
    typingNoiseDetection: false,
    stopAudioCaptureOnMute: muteReleasesMic,
  );

  /// The mic track created during the join (connect's earlyMicTrack), until the
  /// join's mic step takes it.
  Future<LocalAudioTrack>? _earlyMic;

  /// The microphone's publish options. [dtx] on (the default) makes silence
  /// cost ~1-2 kbps instead of the full rate; off keeps transmitting during
  /// silence (connect's `dtx: false`).
  @visibleForTesting
  static AudioPublishOptions audioPublishOptionsFor({
    required bool red,
    bool dtx = true,
    int maxBitrate = _micBaseBitrate,
  }) => AudioPublishOptions(
    encoding: AudioEncoding(maxBitrate: maxBitrate),
    dtx: dtx,
    red: red,
  );

  static const int _micBaseBitrate = 64000;

  // singer mode on: its DTX and bitrate for every (re)publish of the microphone
  AudioPublishOptions _audioPublishOptions({required bool red}) =>
      audioPublishOptionsFor(red: red, dtx: _dtx && !_singer.dtxOff, maxBitrate: _singer.maxBitrate ?? _micBaseBitrate);

  /// DTX for this call's microphone (connect's `dtx`); kept by every republish.
  bool _dtx = true;

  /// connect's `foregroundService` (null = GravixForegroundService.defaults),
  /// kept for reconnectWithToken.
  GravixForegroundServiceOptions? _foregroundService;
  bool get dtx => _dtx;

  GravixRedMode _redMode = GravixRedMode.on;
  Timer? _redAutoTimer;

  /// 0.12.4 (R4c, GravixRegionHomeGuard.clearAwayAnchorOnHighRtt): while the call is on a
  /// region other than home (the last `/v1/regions` shortlist[0]), the media round trip
  /// (the subscriber's selected candidate pair, else the publisher's) every 5 s. Above
  /// [GravixRegionHomeGuard.inCallRttLimit] for [GravixRegionHomeGuard.inCallRttFor]: that
  /// region's anchor, the held answer and the remembered race decisions are dropped, so the
  /// NEXT join re-decides. The call is never moved by this. Once per call.
  Timer? _awayRttTimer;

  void _startAwayRttWatch(Room room) {
    _awayRttTimer?.cancel();
    _awayRttTimer = null;
    if (!GravixRegionHomeGuard.enabled || !GravixRegionHomeGuard.clearAwayAnchorOnHighRtt) return;
    final limit = GravixRegionHomeGuard.inCallRttLimit.inMilliseconds;
    final watch = GravixAwayRttWatch(limitMs: limit, forMs: GravixRegionHomeGuard.inCallRttFor.inMilliseconds);
    String? watched;
    var busy = false;
    _awayRttTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      if (busy || !identical(_room, room)) return;
      final home = gravixLastRegionShortlist().firstOrNull;
      final region = room.connectedRegion;
      if (region != watched) {
        watch.reset(); // a new region (a move, a reconnect elsewhere): its own 30 s
        watched = region;
      }
      if (home == null || region == null || region == home) return;
      busy = true;
      try {
        final pc = room.engine.subscriber?.pc ?? room.engine.publisher?.pc;
        if (pc == null) return;
        final stats = await pc.getStats();
        final rtt = audioFirstSampleFromStats([
          for (final r in stats) {...r.values.map((k, v) => MapEntry(k.toString(), v)), 'type': r.type},
        ]).rttMs;
        if (!watch.feed(rtt, DateTime.now().millisecondsSinceEpoch)) return;
        GravixRegionLog.step(
          'guard',
          'in-call region=$region home=$home rtt=${rtt?.round()} above=$limit for>=${GravixRegionHomeGuard.inCallRttFor.inSeconds}s'
              ' -> clear anchor (no move)',
        );
        gravixClearAwayAnchor(region);
        _regionCache.clear();
        _awayRttTimer?.cancel();
        _awayRttTimer = null;
      } catch (e) {
        GravixRegionLog.step('guard', 'in-call rtt read failed reason=${e.runtimeType}');
      } finally {
        busy = false;
      }
    });
  }

  /// The RED mode of the current call, and whether auto mode switched RED on.
  GravixRedMode get redMode => _redMode;
  bool get redAutoEnabled => _redAuto?.fired ?? false;
  GravixRedAuto? _redAuto;

  void _startRedAuto(double thresholdPct) {
    final auto = GravixRedAuto(thresholdPct: thresholdPct);
    _redAuto = auto;
    _redAutoTimer?.cancel();
    var busy = false;
    _redAutoTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
      if (busy || !identical(_redAuto, auto) || auto.fired) return;
      busy = true;
      try {
        final pub = localParticipant?.getTrackPublicationBySource(TrackSource.microphone);
        final track = pub?.track;
        if (track is! LocalAudioTrack) return;
        final st = await track.getSenderStats();
        final rtt = st?.roundTripTime;
        if (!auto.feed(st?.packetsSent, st?.packetsLost, rttMs: rtt == null ? null : rtt * 1000.0)) return;
        gravixDebugPrint(
          '🔁 uplink loss ${auto.lastLossPct?.toStringAsFixed(1)} % >= $thresholdPct %: republishing the mic with RED',
        );
        await _republishMicWithRed(track);
        _redAutoTimer?.cancel();
        _redAutoTimer = null;
      } catch (e) {
        gravixDebugPrint('RED auto: $e');
      } finally {
        busy = false;
      }
    });
  }

  /// The mic again with RED, on a NEW track on the same capture: the old one
  /// is disposed by its unpublish, so republishing it lost the microphone
  /// (0.4.10 fix, same as the room-music DTX swap). Waits for a mic transition
  /// in flight; the mute state is kept; a refused publish is retried without
  /// RED, so the host keeps a microphone.
  Future<void> _republishMicWithRed(LocalAudioTrack track) async {
    final w = _micWorker;
    if (w != null) await w;
    final local = localParticipant;
    if (local == null) return;
    final room = _room;
    final (fresh, ok) = await gravixRepublishMic(
      local,
      track,
      wanted: _audioPublishOptions(red: true),
      fallback: track.lastPublishOptions ?? _audioPublishOptions(red: false),
      // still this room, connected and not leaving (0.4.12)
      stillWanted: () => identical(_room, room) && (room?.gravixCanRepublish ?? false),
    );
    gravixDebugPrint('RED auto: microphone republished=${fresh != null} red=$ok');
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  MIC / ROLE  — replaces setClientRole + enableLocalAudio + muteLocalAudio
  // ═══════════════════════════════════════════════════════════════════════════

  /// Become a speaker (true) or listener (false).
  /// Requires token canPublish=true to actually publish.
  ///
  /// Toggles coalesce (e.g. ~30 taps in 30 s): the LAST requested
  /// state wins, at most one mic transition runs at a time, and calls made
  /// while one runs only update the wanted state. [isMicMuted] follows the
  /// request at once (what the user tapped) and is corrected if it fails.
  /// Every caller's future completes once the wanted state is applied.
  ///
  /// A mute while nothing is live yet (the join's first enable still blocked,
  /// e.g. on a permission dialog that ends in a denial) returns at once: there is
  /// nothing to stop, and the wanted state is applied when the pending step
  /// returns. 0.4.3 had this call wait behind the blocked enable, i.e. never
  /// return.
  Future<void> setMicEnabled(bool enabled) {
    _wantedMic = enabled;
    isMicMuted.value = !enabled;
    // at once: a publish a reconnect interrupted must not go out after this tap
    localParticipant?.gravixMicWanted = enabled;
    final worker = _micWorker ??= _runMicWorker();
    if (!enabled && _micApplied != true) return Future<void>.value();
    return worker;
  }

  bool? _wantedMic;
  Future<void>? _micWorker;

  /// The mic state last applied successfully in this room (null: none yet).
  bool? _micApplied;

  /// Completed when the join's publication reaches its mic step (or ends): a
  /// toggle waits for that instead of racing the initial publish.
  Completer<void>? _initialMicGate;

  /// Audio interruption ended: re-create the native track (off, a pause, then
  /// the wanted state) as ONE step of the serializer, so a user toggle can
  /// neither interleave with it nor be undone by it.
  bool _micRecycle = false;

  Future<void> _runMicWorker() async {
    try {
      // once per burst, not per tap
      final gate = _initialMicGate;
      if (gate != null && !gate.isCompleted) {
        await gate.future.timeout(const Duration(seconds: 3), onTimeout: () {});
      }
      bool? done;
      while (true) {
        if (_micRecycle) {
          _micRecycle = false;
          try {
            await localParticipant?.setMicrophoneEnabled(false);
          } catch (e) {
            gravixDebugPrint('Error recycling the mic: $e');
          }
          await Future<void>.delayed(_micRecyclePause);
          _micApplied = false;
          done = null; // whatever was applied before, apply the wanted state again
          continue;
        }
        final want = _wantedMic;
        if (want == null || want == done) break;
        await _setMicEnabledNow(want);
        done = want;
      }
    } finally {
      // no await between the last check above and here: a tap cannot slip in
      _micWorker = null;
    }
  }

  static const Duration _micRecyclePause = Duration(milliseconds: 250);

  final Future<void> Function(bool enabled)? _applyMic;

  Future<void> _awaitInitialPublish() async {
    final p = _initialPublish;
    if (p != null) await p.timeout(const Duration(seconds: 3), onTimeout: () {});
  }

  Future<void> _setMicEnabledNow(bool enabled) async {
    // recordableAudio (0.14.0): the voice profile (MODE_IN_COMMUNICATION) before
    // the capture opens; media again once the mic stays off
    if (recordableAudio && enabled) await _recordable.toSeat();
    try {
      final apply = _applyMic;
      final early = _earlyMic;
      _earlyMic = null;
      final local = localParticipant;
      if (apply != null) {
        await apply(enabled);
      } else if (early != null && local != null && local.getTrackPublicationBySource(TrackSource.microphone) == null) {
        // earlyMicTrack: the capture is already running (or starting); publish it
        LocalAudioTrack? track;
        try {
          track = await early;
        } catch (e) {
          gravixDebugPrint('early mic track failed ($e), creating it now');
        }
        if (track == null) {
          await local.setMicrophoneEnabled(enabled);
        } else if (enabled && _wantedMic == false) {
          // GRAVIX (0.8.4): tapped off while the capture opened: the newest call decides
          await track.stop();
          await track.dispose();
          // turned on again during the close: that call decides, and the capture is gone
          if (_wantedMic == true) await _setMicEnabledNow(true);
          return;
        } else if (enabled) {
          await local.publishAudioTrack(track);
        } else {
          await track.stop();
          await track.dispose();
        }
      } else {
        if (early != null) unawaited(_disposeEarlyMic(early));
        await local?.setMicrophoneEnabled(enabled);
      }
      isMicMuted.value = !enabled;
      _micApplied = enabled;
      if (recordableAudio && !enabled) _recordable.toListenerSoon();
      // Enabling the mic opens a new AudioTrack, which reprograms AudioManager
      // and wipes the speakerphone flag. Re-assert on the ladder.
      if (_v2Active && enabled) {
        GravixAudioRouting.routeManager.applyAfterTrackStart(reason: 'micEnable');
      }
    } catch (e) {
      gravixDebugPrint('Error setMicEnabled($enabled): $e');
      // show what is actually published, not the request that failed
      final pub = localParticipant?.getTrackPublicationBySource(TrackSource.microphone);
      isMicMuted.value = pub == null || pub.muted;
      if (recordableAudio && isMicMuted.value) _recordable.toListenerSoon();
    }
  }

  /// publishMicOnJoin: the capture started with the join, until the room takes
  /// it (GravixJoinMicrophone.createTrack).
  Future<LocalAudioTrack>? _joinMicCapture;

  /// The join is over (connected or failed): no attempt takes a capture any
  /// more; one that was never taken is stopped.
  void _endJoinMic() {
    _attemptJoinMic = null;
    final c = _joinMicCapture;
    _joinMicCapture = null;
    if (c != null) unawaited(_disposeEarlyMic(c));
  }

  static Future<void> _disposeEarlyMic(Future<LocalAudioTrack> early) async {
    try {
      final t = await early;
      await t.stop();
      await t.dispose();
    } catch (_) {}
  }

  /// Direct analogue of muteLocalAudioStream(mute) — note the inverted arg.
  Future<void> muteLocalAudio(bool mute) => setMicEnabled(!mute);

  // ═══════════════════════════════════════════════════════════════════════════
  //  CAMERA  — video rooms only (audio room never calls these)
  // ═══════════════════════════════════════════════════════════════════════════
  /// True when the camera ended up as asked. Turning it on from a region that carries no video
  /// moves the session first (the call waits for that); false when no region can take it.
  Future<bool> setCameraEnabled(bool enabled) async {
    _cameraCalls++;
    final swap = _effectSwap;
    if (swap != null) await swap;
    await _awaitInitialPublish();
    return _setCameraEnabledNow(enabled);
  }

  /// GRAVIX (0.13.0): camera off stops the capture (the camera closes, as in the React Native
  /// SDK), and camera on opens it again on the same publication: a fresh capture starts the
  /// top layer at once, where an unmute of a camera that kept running (sending black frames)
  /// left viewers on the low layer for several seconds. A video effect is attached to the new
  /// capture and the `cameraFacing` attribute is written again. Cost: one camera open per
  /// camera on. False is the behaviour up to 0.12.5 and the rollback: off only disables the
  /// track and the camera stays open.
  static bool stopCameraCaptureOnMute = true;

  Future<bool> _setCameraEnabledNow(bool enabled) async {
    final wasReleased = enabled && _effectReleased;
    if (await _setOwnedCameraEnabled(enabled)) return isCameraEnabled.value == enabled;
    final local = localParticipant;
    try {
      // GRAVIX (camera guard): a refusal of this call is reported to this room's diagnostics
      final published = await GravixCameraGuard.runAsCaller(
        _reportCameraGuardBlock,
        () async => local?.setCameraEnabled(
          enabled,
          cameraCaptureOptions: CameraCaptureOptions(
            cameraPosition: cameraPosition,
            // Capture at ~540p, not 720p. 720p is ~2x the pixels and was
            // overloading the encoder on weak links.
            params: VideoParametersPresets.h540_169,
            // 24, or the video effect's minFps hint when that is higher.
            maxFrameRate: _effect.captureFps(24),
            processor: null,
            stopCameraCaptureOnMute: stopCameraCaptureOnMute,
          ),
        ),
      );
      // turned off while the session moved: that call has the last word
      if (enabled && local != null && published == null) return false;
      // GRAVIX (0.8.4): a newer call came while this one waited: that one has the last word
      if (local != null && local.gravixCameraWanted != enabled) return false;
      // before the facing, whose write may wait 5 s for an answer: the camera is up now
      isCameraEnabled.value = enabled;
      await _publishFacing();

      if (enabled) {
        final pub = localParticipant?.getTrackPublicationBySource(TrackSource.camera);
        final videoTrack = pub?.track;
        if (videoTrack is LocalVideoTrack && videoTrack.mediaStreamTrack.id != null) {
          await _effect.onCameraTrack(GravixVideoEffectTarget.fromTrack(videoTrack));
        }
        // GRAVIX (0.12.3): opened as the normal camera because the effect was released, and the
        // effect was enabled meanwhile: its camera in place of this one (once; not when it declines)
        if (wasReleased && !_effectReleased && _effect.enabled && !_ownerCameraPublished()) {
          unawaited(_serialEffectSwap(_putOwnerCameraBackNow));
        }
      } else {
        await _effect.onCameraStopped();
      }
      return true;
    } catch (e) {
      gravixDebugPrint('Error setCameraEnabled($enabled): $e');
      return false;
    }
  }

  /// The camera through a [GravixCameraEffect] (e.g. `GravixBeautyEffect`):
  /// the effect opens the camera and the service publishes its track; off =
  /// unpublish + the effect closes the camera. Returns false when no such
  /// effect wants the camera now (the normal path runs instead).
  Future<bool> _setOwnedCameraEnabled(bool enabled) async {
    final owner = _effect.cameraOwner;
    final local = localParticipant;
    if (owner == null || local == null) return false;
    // GRAVIX (0.8.4): one call number for this path: the newest call decides, and a stale one does
    // nothing further. An on waits for the calls before it, so no two touch the camera at once.
    final call = ++_ownedCameraCall;
    if (!enabled) _ownedCameraOffs++;
    final offs = _ownedCameraOffs;
    if (enabled) local.gravixCameraWanted = true;
    final busy = _ownedCameraBusy;
    final done = Completer<void>();
    _ownedCameraBusy = busy == null ? done.future : Future.wait([busy, done.future]).then((_) {});
    try {
      if (enabled && busy != null) {
        await busy;
        if (call != _ownedCameraCall) return true;
      }
      _ownedCameraInFlight++;
      try {
        return await _setOwnedCameraEnabledNow(enabled, owner, local, call, offs);
      } finally {
        _ownedCameraInFlight--;
      }
    } finally {
      done.complete();
    }
  }

  int _ownedCameraCall = 0;
  int _ownedCameraOffs = 0;
  Future<void>? _ownedCameraBusy;
  int _ownedCameraInFlight = 0; // owner-path camera calls running now (the idle release waits)

  // GRAVIX (camera guard, RN 0.6.2): this service's effect camera is open or opening. Marked BEFORE
  // the effect's openCamera (a second camera open during it evicts it too); unmarked on every close.
  // An off call while an on runs leaves the unmark to that on (it closes the camera it opened).
  bool _effectCameraOnInFlight = false;

  void _markEffectCamera(bool open) =>
      GravixCameraGuard.mark(this, open, onBlocked: open ? _reportCameraGuardBlock : null);

  /// The effect's track ended or the server unpublished it (no call of ours): the effect camera
  /// closes and the mark goes; the data saver may open the camera again.
  Future<void> _onEffectTrackLost(LocalVideoTrack track) async {
    if (_disposed || track.mediaStreamTrack.id != _ownerTrackId) return;
    _ownerTrackId = null;
    gravixDebugPrint('video effect camera track lost (ended or unpublished): the effect camera closes');
    final owner = _effect.cameraOwner;
    final hadTarget = _effect.target != null;
    try {
      await _effect.onCameraStopped();
      if (!hadTarget) await owner?.detach();
    } catch (e) {
      gravixDebugPrint('video effect camera loss: detach failed: $e');
    } finally {
      if (!_effectCameraOnInFlight) _markEffectCamera(false);
    }
  }

  void _reportCameraGuardBlock(String message) {
    if (!_disposed) diagnostics.reportError(message);
  }

  Future<bool> _setOwnedCameraEnabledNow(
    bool enabled,
    GravixCameraEffect owner,
    LocalParticipant local,
    int call,
    int offs,
  ) async {
    // GRAVIX (0.8.4): a camera between two sessions: its publication comes back, no second one opens
    if (enabled && local.gravixRepublishPending(TrackSource.camera)) {
      final back = await local.gravixAfterHeldTrack(TrackSource.camera);
      if (!back || offs != _ownedCameraOffs) return true; // left, or turned off again: that call has the last word
    }
    final pub = local.getTrackPublicationBySource(TrackSource.camera);
    final ownsTrack = pub?.track is LocalVideoTrack && _effect.target?.trackId == pub!.track!.mediaStreamTrack.id;
    if (!enabled && pub != null && !ownsTrack) return false; // a normal-camera track: the normal path turns it off
    // GRAVIX (0.12.3): released after videoEffectIdleRelease: the normal camera until re-enabled
    if (enabled && !ownsTrack && (_effectReleased || !await owner.canOwnCamera())) return false;
    try {
      if (!enabled) local.gravixCameraWanted = false;
      if (enabled) {
        if (ownsTrack) return true;
        _effectCameraOnInFlight = true;
        try {
          return await _openOwnedCamera(owner, local, offs);
        } finally {
          _effectCameraOnInFlight = false;
        }
      } else {
        // GRAVIX (0.8.4): off from here on, whatever the effect's close takes
        isCameraEnabled.value = false;
        _ownerTrackId = null;
        if (pub?.sid != null) await local.removePublishedTrack(pub!.sid);
        // GRAVIX (0.8.4): a full rejoin may hold the camera to publish again
        await local.gravixDropPendingRepublish(TrackSource.camera);
        await _effect.onCameraStopped();
        // an on still running closes the camera it opens, and unmarks then
        if (!_effectCameraOnInFlight) _markEffectCamera(false);
        isCameraEnabled.value = false;
      }
    } catch (e) {
      gravixDebugPrint('Error setCameraEnabled($enabled) via "${owner.name}": $e');
      // GRAVIX (0.8.4): a later move must not open it; a newer call answers for itself
      if (enabled && call == _ownedCameraCall) local.gravixCameraEnableFailed();
    }
    return true;
  }

  /// The on step of [_setOwnedCameraEnabledNow]: the effect opens its camera and the track is published.
  Future<bool> _openOwnedCamera(GravixCameraEffect owner, LocalParticipant local, int offs) async {
    _markEffectCamera(true); // before the open: a second camera open during it evicts it too
    final LocalVideoTrack track;
    try {
      // the effect's own camera open (an app-written owner may use createCameraTrack) is not refused
      track = await GravixCameraGuard.runAsEffectOwner(
        () => owner.openCamera(
          CameraCaptureOptions(
            cameraPosition: cameraPosition,
            params: VideoParametersPresets.h540_169,
            maxFrameRate: _effect.captureFps(24),
            stopCameraCaptureOnMute: stopCameraCaptureOnMute,
          ),
        ),
      );
    } catch (_) {
      _markEffectCamera(false);
      rethrow;
    }
    // GRAVIX (camera guard): the core's restartTrack / setCameraPosition / switchCamera on this
    // track would stop it and open a plain camera: no-ops (switchCamera() flips the effect)
    track.gravixEffectCamera = true;
    track.gravixOnEffectLost = () => unawaited(_onEffectTrackLost(track));
    _ownerTrackId = track.mediaStreamTrack.id;
    // GRAVIX (0.8.4): after every wait the newest call decides: an off during it closes this camera
    bool turnedOff() => offs != _ownedCameraOffs;
    Future<void> undoIfTurnedOff() async {
      if (!turnedOff()) return;
      final up = local.getTrackPublicationBySource(TrackSource.camera);
      if (up != null && identical(up.track, track)) await local.removePublishedTrack(up.sid);
      try {
        await _effect.onCameraStopped();
        await owner.detach();
      } finally {
        _markEffectCamera(false);
      }
      if (!local.gravixCameraWanted) isCameraEnabled.value = false;
    }

    if (turnedOff()) {
      await undoIfTurnedOff();
      return true;
    }
    try {
      await local.publishVideoTrack(track);
    } catch (_) {
      try {
        await owner.detach();
      } finally {
        _markEffectCamera(false);
      }
      rethrow;
    }
    if (turnedOff()) {
      await undoIfTurnedOff();
      return true;
    }
    await _publishFacing();
    if (turnedOff()) {
      await undoIfTurnedOff();
      return true;
    }
    isCameraEnabled.value = true;
    await _effect.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
    await undoIfTurnedOff();
    // GRAVIX (0.12.3): the effect camera opened while the effect is off: the idle release counts
    if (!_effect.enabled && _effectIdleTimer == null) _scheduleEffectIdleRelease(false);
    return true;
  }

  /// Flips the camera front ↔ back. Never throws, and does not say whether the
  /// flip happened: use [switchCameraWithResult] for that.
  Future<void> switchCamera() async {
    await switchCameraWithResult();
  }

  /// Flips the camera front ↔ back and says how it went (0.12.3). Never throws:
  /// [GravixCameraSwitchResult.ok] when it flipped, else `noCamera`
  /// (`E_NO_CAMERA` from a camera-owner effect such as `GravixBeautyEffect`: no
  /// camera on the other side; the current camera keeps running),
  /// `noCameraTrack` (no camera published) or `failed` (the other camera did
  /// not open; the previous one is opened again). On the normal camera a flip
  /// that ends on the same device (flutter_webrtc's fallback on a one-camera
  /// phone) is `noCamera` too. Calls run one after the other, so two quick taps
  /// flip twice.
  Future<GravixCameraSwitchResult> switchCameraWithResult() {
    final prev = _switching;
    final f = () async {
      if (prev != null) await prev;
      // an effect camera swap in flight goes first: no flip of a track being unpublished
      final swap = _effectSwap;
      if (swap != null) await swap;
      return _switchCameraNow();
    }();
    _switching = f;
    unawaited(
      f.whenComplete(() {
        if (identical(_switching, f)) _switching = null;
      }),
    );
    return f;
  }

  Future<GravixCameraSwitchResult>? _switching;

  /// GRAVIX (0.12.3): a normal-camera flip that ends on the SAME device (flutter_webrtc opens
  /// the remaining camera when the asked side has none) reports `noCamera` and keeps the
  /// position and the facing attribute as they were. False is the 0.12.2 behaviour and the
  /// rollback: such a flip reports success and the position says the other side.
  static bool flipDetectsSameCamera = true;

  Future<GravixCameraSwitchResult> _switchCameraNow() async {
    var flipped = false;
    LocalVideoTrack? flipping;
    String? idBefore;
    try {
      final pub = _room?.localParticipant?.videoTrackPublications.firstOrNull;
      final track = pub?.track;
      if (track is! LocalVideoTrack) {
        return GravixCameraSwitchResult(GravixCameraSwitchStatus.noCameraTrack, cameraPosition);
      }

      final owner = _effect.cameraOwner;
      // attached, not active: a disabled (bypassed) effect still owns the camera. GRAVIX (camera
      // guard): so does its track before the attach answered (the core cannot flip that track)
      if (owner != null &&
          (track.gravixEffectCamera ||
              (_effect.attached.value && _effect.target?.trackId == track.mediaStreamTrack.id))) {
        // The effect owns the camera: it flips its own lens; the track stays.
        cameraPosition = await owner.switchCamera();
        flipped = true;
        await _publishFacing();
        return GravixCameraSwitchResult(GravixCameraSwitchStatus.switched, cameraPosition);
      }

      final next = cameraPosition == CameraPosition.front ? CameraPosition.back : CameraPosition.front;
      final optionsBefore = track.currentOptions;
      final deviceBefore = '${track.mediaStreamTrack.getSettings()['deviceId'] ?? ''}';
      flipping = track;
      idBefore = track.mediaStreamTrack.id;

      // setCameraPosition keeps the SAME VideoSource, so the processor
      // we already attached survives. Do NOT disable() — that just sets
      // bypass=true and forces a racy re-enable.
      await GravixCameraGuard.runAsCaller(_reportCameraGuardBlock, () => track.setCameraPosition(next));
      final deviceAfter = '${track.mediaStreamTrack.getSettings()['deviceId'] ?? ''}';
      if (flipDetectsSameCamera && deviceBefore.isNotEmpty && deviceBefore == deviceAfter) {
        // the plugin opened the same camera again: there is none on that side
        track.currentOptions = optionsBefore;
        track.events.emit(LocalTrackOptionsUpdatedEvent(track: track, options: optionsBefore)); // mirror back
        await _reattachEffectIfNew(track, idBefore);
        gravixDebugPrint('switchCamera: no camera on the ${next.name} side (same device $deviceAfter)');
        return GravixCameraSwitchResult(GravixCameraSwitchStatus.noCamera, cameraPosition, code: 'E_NO_CAMERA');
      }
      cameraPosition = next;
      flipped = true;
      await _publishFacing();

      // Safety re-attach in case this device tore down the capturer. A video
      // effect's attach is idempotent for the same track id.
      if (_effect.effect != null && track.mediaStreamTrack.id != null) {
        await Future.delayed(const Duration(milliseconds: 250));
        await _effect.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
      }

      gravixDebugPrint('switch camera done');
      return GravixCameraSwitchResult(GravixCameraSwitchStatus.switched, cameraPosition);
    } catch (e) {
      gravixDebugPrint('Error switchCamera: $e');
      // the flip itself worked; a later step (facing write, effect re-attach) failed
      if (flipped) return GravixCameraSwitchResult(GravixCameraSwitchStatus.switched, cameraPosition, error: e);
      // a failed flip may have reopened the previous camera as a new track: the effect follows it
      final t = flipping;
      if (t != null) await _reattachEffectIfNew(t, idBefore);
      // cameraPosition is written only after a flip worked: still the side the camera is on
      final code = switch (e) {
        final GravixCameraSwitchException x => x.code,
        final PlatformException x => x.code,
        _ => null,
      };
      return GravixCameraSwitchResult(
        code == 'E_NO_CAMERA' ? GravixCameraSwitchStatus.noCamera : GravixCameraSwitchStatus.failed,
        cameraPosition,
        code: code,
        error: e,
      );
    }
  }

  Future<void> _reattachEffectIfNew(LocalVideoTrack track, String? idBefore) async {
    final id = track.mediaStreamTrack.id;
    if (_effect.effect == null || id == null || id == idBefore) return;
    try {
      await _effect.onCameraTrack(GravixVideoEffectTarget.fromTrack(track));
    } catch (e) {
      gravixDebugPrint('switchCamera: effect re-attach failed: $e');
    }
  }

  /// Local renderer for your own camera preview (video room).
  LocalVideoTrack? get localVideoTrack {
    final t = localParticipant?.videoTrackPublications.firstOrNull?.track;
    return t is LocalVideoTrack ? t : null;
  }

  // Best effort: the facing only mirrors remote tiles. A token without
  // canUpdateOwnMetadata refuses the write, and that must not turn a camera that
  // is already publishing into "camera off" (2026-09-27: setCameraEnabled threw
  // after the track was up, and isCameraEnabled stayed false).
  Future<void> _publishFacing() async {
    final isFront = cameraPosition == CameraPosition.front;
    try {
      await _room?.localParticipant?.setAttributes({'cameraFacing': isFront ? 'front' : 'back'});
    } catch (e) {
      gravixDebugPrint('cameraFacing attribute not published: $e');
    }
  }

  /// Fetch a remote user's current video track (video room) to build a
  /// renderer.
  VideoTrack? remoteVideoTrack(String uid) {
    final p = _remoteByUid(uid);
    final t = p?.videoTrackPublications.firstOrNull?.track;
    return t is VideoTrack ? t : null;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  REMOTE MUTE  — replaces muteRemoteAudioStream / muteAllRemoteAudioStreams
  // ═══════════════════════════════════════════════════════════════════════════
  /// Locally stop/start hearing one remote user (client-side, like Agora).
  /// For server-enforced mute-for-everyone, keep using the server ToggleMic
  /// flow.
  Future<void> muteRemoteAudio(String uid, bool mute) async {
    final p = _remoteByUid(uid);
    if (p == null) return;
    for (final pub in p.audioTrackPublications) {
      try {
        if (mute) {
          await pub.unsubscribe();
        } else {
          await pub.subscribe();
        }
      } catch (e) {
        gravixDebugPrint('Error muteRemoteAudio($uid,$mute): $e');
      }
    }
    if (mute) {
      activeSpeakers.value = {...activeSpeakers.value}..remove(uid);
    }
  }

  void requestHighQuality(String uid) {
    // ⚠️ Forcing HIGH pins the viewer to the top simulcast layer and DEFEATS
    // adaptiveStream — on a weak downlink that layer can't arrive and the
    // video freezes. Only call this for users you know are on strong wifi, or
    // drop it and let adaptiveStream pick the layer automatically.
    final p = _remoteByUid(uid);
    final pub = p?.videoTrackPublications.firstOrNull;
    if (pub is RemoteTrackPublication) {
      pub?.setVideoQuality(VideoQuality.HIGH);
    }
  }

  Future<void> dumpVideoStats() async {
    if (!kDebugMode) return; // release: do nothing, allocate nothing

    final room = _room;
    if (room == null) return;
    await dumpVideoStatsFor(room);
  }

  /// The body of [dumpVideoStats] for [room] (debug builds only, by the caller).
  @visibleForTesting
  static Future<void> dumpVideoStatsFor(Room room) async {
    // Every stats read is caught (EMU-OLD n10, 2026-10-11): during a full rejoin
    // the old sender's native peer connection is already gone and flutter_webrtc
    // throws "peerConnectionGetStats(): peerConnection is null"; from this
    // Timer.periodic that was an unhandled exception. A debug metric never throws.
    // Outbound (your own publish) — one entry per simulcast layer.
    final localPub = room.localParticipant?.getTrackPublicationBySource(TrackSource.camera);
    final localTrack = localPub?.track;
    if (localTrack is LocalVideoTrack) {
      try {
        final stats = await localTrack.getSenderStats();
        for (final s in stats) {
          gravixDebugPrint(
            '📤 OUT layer=${s.rid ?? "-"} '
            '${s.frameWidth}x${s.frameHeight} @${s.framesPerSecond}fps  '
            'limit=${s.qualityLimitationReason}',
          );
        }
      } catch (e) {
        gravixDebugPrint('📤 OUT stats unavailable ($e)');
      }
    }

    // Inbound (remote hosts you're watching).
    for (final p in room.remoteParticipants.values.toList()) {
      for (final pub in p.videoTrackPublications.toList()) {
        final t = pub.track;
        if (t is RemoteVideoTrack) {
          try {
            final s = await t.getReceiverStats();
            gravixDebugPrint(
              '📥 IN ${p.identity} '
              '${s?.frameWidth}x${s?.frameHeight} @${s?.framesPerSecond}fps',
            );
          } catch (e) {
            gravixDebugPrint('📥 IN ${p.identity} stats unavailable ($e)');
          }
        }
      }
    }
  }

  /// The receiver's own counters for inbound audio, straight from getStats():
  /// packets received / lost / discarded, samples played, concealed, inserted or
  /// removed by the jitter buffer. Null when not connected or nothing is inbound.
  ///
  /// For a measurement harness: a change that gets audio out sooner by starting
  /// it with a burst of concealment or discarded packets has not improved the
  /// join, and this is where that shows.
  Future<Map<String, Object?>?> inboundAudioCounters() async {
    final room = _room;
    if (room == null) return null;
    try {
      final pc = (room.engine.subscriber ?? room.engine.publisher)?.pc;
      if (pc == null) return null;
      for (final r in await pc.getStats()) {
        if (r.type != 'inbound-rtp' || (r.values['kind'] != 'audio' && r.values['mediaType'] != 'audio')) continue;
        return <String, Object?>{
          for (final k in const [
            'packetsReceived', 'packetsLost', 'packetsDiscarded', 'totalSamplesReceived', 'concealedSamples', //
            'silentConcealedSamples', 'concealmentEvents', 'removedSamplesForAcceleration',
            'insertedSamplesForDeceleration', 'jitterBufferEmittedCount', 'jitterBufferDelay',
          ])
            k: r.values[k],
        };
      }
    } catch (_) {
      // A metric; the room may be going away.
    }
    return null;
  }

  Future<void> muteAllRemoteAudio(bool mute) async {
    final room = _room;
    if (room == null) return;
    for (final p in room.remoteParticipants.values) {
      await muteRemoteAudio(p.identity, mute);
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  //  LEAVE  — replaces leaveChannel + release
  // ═══════════════════════════════════════════════════════════════════════════

  /// The leave for an app going away (lifecycle `detached`, a terminating
  /// process, a foreground service's task removed): the signal leave is written
  /// FIRST, then the normal [disconnect] runs, bounded by [timeout]. Best-effort,
  /// never throws. No-op when not in a room.
  ///
  /// Field 2026-09-30: the tester app restarted mid-call six times without a
  /// leave; each left a ghost participant the others saw for 10-20 s (the SFU's
  /// ping timeout). [disconnect] sends its leave only after the publication, the
  /// audio session and the unpublish steps; a process being torn down does not
  /// live that long.
  Future<void> leaveNow({Duration timeout = const Duration(milliseconds: 1500)}) async {
    final room = _room;
    if (room == null) return;
    try {
      room.engine.gravixLeaveBestEffort();
    } catch (_) {}
    try {
      await disconnect().timeout(timeout);
    } catch (_) {}
  }

  Future<void> disconnect() async {
    GravixEarlySignal.release(this, why: 'leave'); // 0.13.0: no speculative socket outlives the leave
    _effectIdleTimer?.cancel();
    _effectIdleTimer = null;
    // GRAVIX(0.4.12, field 2026-10-06): the leave is marked before anything
    // else, so a room-music stop or a RED auto tick racing it does not
    // republish the microphone into the disconnect (a failed republish left
    // the microphone open after the leave). RED auto stops here, not at the end.
    _room?.gravixMarkLeaving();
    // 0.4.13: a connect() still joining stops retrying and is not used
    _abandonJoining();
    // GRAVIX (0.12.3): an effect camera swap in flight stops at its next step (the room is leaving);
    // wait for it briefly so it cannot set camera state after the teardown below
    final swap = _effectSwap;
    if (swap != null) {
      try {
        await swap.timeout(const Duration(milliseconds: 500)); // within leaveNow's budget
      } catch (_) {}
      _effectIdleTimer?.cancel(); // a step that ended meanwhile may have armed it
      _effectIdleTimer = null;
    }
    _redAutoTimer?.cancel();
    _redAutoTimer = null;
    _awayRttTimer?.cancel();
    _awayRttTimer = null;
    // the data saver first: its camera restore must not reopen the camera the
    // teardown below unpublishes
    _dataSaver.stop();
    // a publication still running behind connect() finishes first: tearing the
    // tracks down under it could leave a camera capturing after the leave
    await _awaitInitialPublish();
    try {
      // room music: the mixer stops; the microphone is left to the steps below
      // (no DTX republish while leaving)
      if (_room != null && identical(roomMusic.room, _room)) {
        try {
          await roomMusic.stopForLeave();
        } catch (e) {
          gravixDebugPrint('room music stop on leave: $e');
        }
      }
      // A session that ends before audio arrives still gets the event, with
      // null audio fields — otherwise the short sessions this split exists to
      // catch would be exactly the ones missing a first-audio row.
      _emitFirstAudioReport(null);
      _emitTimeline(GravixJoinTimelineEnd.disconnect);
      await _effect.onCameraStopped();
      _markEffectCamera(false);
      await _disposeAudioSession();
      await _listener?.dispose();
      _listener = null;
      final local = _room?.localParticipant;
      if (local != null) {
        // Disable mic first — stops the encoder and releases audio focus
        if (local.room.roomOptions.recovery.republishHonorsOffCalls) {
          await local.gravixAllOffForLeave(); // GRAVIX (0.8.4): not behind a slow publish
        } else {
          await local.setMicrophoneEnabled(false);
          await local.setCameraEnabled(false);
        }
        await local.unpublishAllTracks(notify: true);
      }
      await _room?.disconnect();
      await _room?.dispose();
    } catch (e) {
      gravixDebugPrint('Error during Gravix disconnect: $e');
    } finally {
      _statsTimer?.cancel();
      _statsTimer = null;
      _awayRttTimer?.cancel();
      _awayRttTimer = null;
      _dataSaver.stop();
      _redAutoTimer?.cancel();
      _redAutoTimer = null;
      if (!_disposed) {
        lowDataActive.value = false;
        isConnected.value = false;
        isCameraEnabled.value = false; // GRAVIX (0.8.4)
        activeSpeakers.value = <String>{};
        remoteFacing.value = <String, String>{};
      }
      final early = _earlyMic;
      _earlyMic = null;
      if (early != null) await _disposeEarlyMic(early);
      final joinMic = _joinMicCapture;
      _joinMicCapture = null;
      if (joinMic != null) await _disposeEarlyMic(joinMic);
      _room = null;
      _joinWatch = null;
      _markEffectCamera(false); // GRAVIX (camera guard): no open mark outlives the leave
      GravixForegroundService.removeBackgroundSink(this);
      cameraPosition = CameraPosition.front;
      // the mic may have been muted in the audio device module (engine-wide);
      // the next room's microphone must not start silent
      await GravixEngineMicMute.release();
      // recordableAudio (0.14.0): the voice profile again, the default of every
      // other room (the playout attributes are engine-wide)
      if (recordableAudio) await _recordable.leaveRoom();
    }
  }

  /// Tears the service down. Disconnects, stops the music bridge, and releases
  /// every [ValueNotifier]. Call once when the app/service lifecycle ends.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    GravixEarlySignal.release(this, why: 'dispose');
    // the leave first: the teardown below awaits a publication still running and
    // the audio session, and an app being disposed may not live that long
    _room?.engine.gravixLeaveBestEffort();
    await disconnect();
    await _joinPhases?.dispose();
    _effectIdleTimer?.cancel();
    _effectIdleTimer = null;
    await _effect.dispose();
    _markEffectCamera(false);
    music.dispose();
    await roomMusic.dispose();
    lowDataActive.dispose();
    dataSaverEvent.dispose();
    activeSpeakers.dispose();
    ping.dispose();
    diagnostics.dispose();
    isConnected.dispose();
    isJoining.dispose();
    joinRetry.dispose();
    isMicMuted.dispose();
    isCameraEnabled.dispose();
    remoteFacing.dispose();
    connectionReport.dispose();
    _firstAudioTimeout?.cancel();
    _firstAudioTimeout = null;
    regionReport.dispose();
    firstAudioReport.dispose();
    _stopTimeline();
    joinTimeline.dispose();
  }

  /// Region slug of [u] from the current join's region list; '' when unknown.
  String _regionOf(String u) {
    String norm(String x) => x.replaceAll(RegExp(r'/+$'), '');
    for (final e in _regionEntries) {
      if (norm(e.url) == norm(u) && e.region != kGravixUnknownRegion) return e.region;
    }
    return '';
  }

  RemoteParticipant? _remoteByUid(String uid) {
    final room = _room;
    if (room == null) return null;
    final id = uid.toString();
    for (final p in room.remoteParticipants.values) {
      if (p.identity == id) return p;
    }
    return null;
  }
}

/// The fresh start-up region measurement for a report; a broken metric must not
/// break a join.
Map<String, Object?>? _regionsMeasuredForReport() {
  try {
    return gravixRegionsMeasuredReport();
  } catch (_) {
    return null;
  }
}

class _ConnectInFlight {
  _ConnectInFlight(this.key, this.token);
  final String? key;
  final String token;
  final Completer<bool> done = Completer<bool>();
}

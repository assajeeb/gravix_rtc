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
import 'dart:math';

import 'package:flutter/widgets.dart';

import 'package:logging/logging.dart' show Level;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:meta/meta.dart';

import '../core/signal_client.dart';
import '../events.dart';
import '../extensions.dart';
import '../logger.dart';
import '../participant/remote.dart';
import '../proto/gravixcloud_models.pb.dart' as lk_models;
import '../proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import '../track/local/local.dart';
import '../track/remote/remote.dart';
import '../track/remote/video.dart';
import '../types/other.dart';
import '../types/video_dimensions.dart';
import '../utils.dart';
import 'track_publication.dart';
import 'track_settings.dart';
import '../support/gravix_native_gate.dart'; // GRAVIX
import '../../../connect/gravix_viewer_fast_start.dart'; // GRAVIX

/// Represents a track publication from a RemoteParticipant. Provides methods to
/// control if we should subscribe to the track, and its quality (for video).
class RemoteTrackPublication<T extends RemoteTrack> extends TrackPublication<T> {
  /// The [RemoteParticipant] this [RemoteTrackPublication] belongs to.
  @override
  final RemoteParticipant participant;

  bool get enabled => !resolveDisabled(
    enabledPreference: _enabledPreference,
    adaptiveStreamActive: _adaptiveStreamActive,
    adaptiveStreamVisible: _adaptiveStreamVisible,
  );

  /// The user's explicit enable/disable request via [enable] / [disable].
  /// [TrackEnabledPreference.unset] means no explicit request, in which case
  /// adaptive-stream visibility decides. An explicit request takes precedence
  /// over visibility.
  TrackEnabledPreference _enabledPreference = TrackEnabledPreference.unset;

  /// The current desired FPS of the track. This is only available for video tracks that support SVC.
  int? _fps;
  int get fps => _fps ?? 0;

  // Manual settings (set by user via setVideoQuality / setVideoDimensions)
  VideoSettings? _userPreference;

  // Adaptive stream state (set automatically by visibility observer)
  VideoDimensions? _adaptiveStreamDimensions;
  // Whether adaptive stream is active for this publication (room option on +
  // remote video track). When false, view visibility never gates `disabled`.
  bool _adaptiveStreamActive = false;
  // Whether at least one view of this track is currently visible/sized.
  bool _adaptiveStreamVisible = true;

  VideoQuality get videoQuality => _userPreference?.quality ?? VideoQuality.HIGH;
  VideoDimensions? get videoDimensions => _userPreference?.dimensions;

  /// The server may pause the track when they are bandwidth limitations and resume
  /// when there is more capacity. This property will be updated when the track is
  /// paused / resumed by the server. See [TrackStreamStateUpdatedEvent] for the
  /// relevant event.
  StreamState get streamState => _streamState;
  StreamState _streamState = StreamState.paused;

  // latest TrackInfo
  bool _metadataMuted = false;

  // allowed to subscribe
  bool _subscriptionAllowed = true;
  bool get subscriptionAllowed => _subscriptionAllowed;

  @override
  bool get subscribed {
    // always return false when subscription is not allowed
    if (!_subscriptionAllowed) return false;
    return super.subscribed;
  }

  TrackSubscriptionState get subscriptionState {
    if (!_subscriptionAllowed) return TrackSubscriptionState.notAllowed;
    return super.subscribed ? TrackSubscriptionState.subscribed : TrackSubscriptionState.unsubscribed;
  }

  /// GRAVIX (0.4.15): whether the server reported a stream state for this
  /// publication (the default `paused` is not a report).
  bool _streamStateReported = false;

  /// GRAVIX (0.4.15, R1/S4): the server said it paused this stream (a paused
  /// stream legitimately sends nothing). False while nothing was reported.
  @internal
  bool get gravixServerPaused => _streamStateReported && _streamState == StreamState.paused;

  /// GRAVIX (0.4.15, S5): a kept publication's new subscription starts with no
  /// report, as a new publication would.
  @internal
  void gravixResetStreamState() {
    _streamStateReported = false;
    _streamState = StreamState.paused;
    if (participant.room.roomOptions.recovery.resendTrackSettingsOnRejoin) {
      _lastSentTrackSettings = null;
      _gravixResendSettings = true;
    }
    _gravixTrackRefused = false;
  }

  /// GRAVIX (0.8.4): this session delivered a track [gravixRefusesTrack] refused.
  bool _gravixTrackRefused = false;

  /// Media arrived on this session: the participant is in the room, whatever its lists say.
  @internal
  bool get gravixMediaArrived => track != null || _gravixTrackRefused;

  /// GRAVIX (0.8.4): a full rejoin's new session knows none of this publication's settings: its next
  /// track sends them.
  bool _gravixResendSettings = false;

  /// GRAVIX (0.8.4): what the app last asked with [subscribe] / [unsubscribe]; null: nothing, the
  /// session's `autoSubscribe` decides.
  bool? _gravixSubscribeAsked;

  bool get _gravixKeepsSubscribeAsked => participant.room.roomOptions.recovery.restoreSubscriptionsOnRejoin;

  /// GRAVIX (0.8.4): a new session starts from `autoSubscribe`: it hears what the app asked otherwise.
  @internal
  void gravixRestoreSubscription() {
    final asked = _gravixSubscribeAsked;
    if (!_gravixKeepsSubscribeAsked || asked == null) return;
    if (asked == participant.room.connectOptions.autoSubscribe) return;
    _sendUpdateSubscription(subscribed: asked);
  }

  /// GRAVIX (0.8.4): a track delivered against the app's unsubscribe (the server hadn't heard yet, or
  /// a relayed track it didn't know of then). Not adopted, silenced, and refused again: native audio
  /// plays a receiver with or without a [RemoteTrack].
  @internal
  bool gravixRefusesTrack(rtc.MediaStreamTrack mediaTrack) {
    if (!_gravixKeepsSubscribeAsked || _gravixSubscribeAsked != false) return false;
    // a write that runs getTransceivers() natively: through the gate, and not if a newer subscribe()
    // took this track
    unawaited(() async {
      await GravixNativeGate.afterRemoteSet(what: 'refuseTrack');
      if (_gravixSubscribeAsked != false) return;
      try {
        mediaTrack.enabled = false;
      } catch (e) {
        logger.warning('silencing a refused track: ${e.runtimeType}');
      }
    }());
    _gravixTrackRefused = true;
    _sendUpdateSubscription(subscribed: false);
    return true;
  }

  /// GRAVIX (0.8.4): what a resume's SyncState reports: what the app wants, not what happens to be
  /// delivered yet.
  @internal
  bool get gravixSyncSubscribed => _gravixKeepsSubscribeAsked ? gravixWantsTrack : subscribed;

  /// GRAVIX (0.8.4): whether a pull of a track this side lost may ask for it.
  @internal
  bool get gravixWantsTrack =>
      !_gravixKeepsSubscribeAsked || (_gravixSubscribeAsked ?? participant.room.connectOptions.autoSubscribe);

  @internal
  Future<void> updateStreamState(StreamState streamState) async {
    _streamStateReported = true;
    // return if no change
    if (_streamState == streamState) return;
    _streamState = streamState;
    [
      participant.events,
    ].emit(TrackStreamStateUpdatedEvent(participant: participant, publication: this, streamState: streamState));
  }

  // used to report renderer visibility to the server
  // and optimize
  lk_rtc.UpdateTrackSettings? _lastSentTrackSettings;
  Timer? _visibilityTimer;

  Function(lk_rtc.UpdateTrackSettings)? _setPendingTrackSettingsUpdateRequest;
  Function? _cancelPendingTrackSettingsUpdateRequest;

  RemoteTrackPublication({required this.participant, required lk_models.TrackInfo info, T? track})
    : super(info: info, track: track) {
    logger.fine('RemoteTrackPublication.init track: $track, info: $info');

    // register dispose func
    onDispose(() async {
      _cancelPendingTrackSettingsUpdateRequest?.call();
      _visibilityTimer?.cancel();
      // this object is responsible for disposing track
      await this.track?.dispose();
    });

    _setPendingTrackSettingsUpdateRequest = Utils.createDebounceFunc(
      _sendPendingTrackSettingsUpdateRequest,
      cancelFunc: (func) => _cancelPendingTrackSettingsUpdateRequest = func,
      wait: const Duration(milliseconds: 1500),
    );
  }

  @internal
  @override
  void updateFromInfo(lk_models.TrackInfo info) {
    logger.fine('RemoteTrackPublication.updateFromInfo sid: ${info.sid} muted: ${info.muted}');
    super.updateFromInfo(info);
    track?.updateMuted(info.muted);
    _metadataMuted = info.muted;
  }

  void _computeVideoViewVisibility({bool quick = false}) {
    //
    Size maxOfSizes(Size s1, Size s2) => Size(max(s1.width, s2.width), max(s1.height, s2.height));

    final videoTrack = track as VideoTrack;

    // Filter visible build contexts and scale each view's logical size by its
    // own pixel density, so the server is asked for physical-pixel dimensions
    // (retina-aware). Each view's density is configured on its VideoTrackRenderer
    // and resolved per-view; with AdaptiveStreamPixelDensity.auto the actual
    // device pixel ratio is read from that view via MediaQuery. The largest
    // resulting size across all of the track's views is requested.
    final viewSizes = videoTrack.viewRegistrations
        .map((registration) {
          final context = registration.key.currentContext;
          if (context == null) return null;
          final renderBox = context.findRenderObject() as RenderBox?;
          if (renderBox == null || !renderBox.hasSize) return null;
          final density = registration.pixelDensity.resolve(MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0);
          return renderBox.size * density;
        })
        .nonNulls
        .toList();

    // GRAVIX (2026-10-11, perf): guarded; this runs every 300 ms per remote video.
    if (logger.isLoggable(Level.FINER)) {
      logger.finer('[Visibility] ${track?.sid} watching ${viewSizes.length} views...');
    }

    if (viewSizes.isNotEmpty) {
      final largestSize = viewSizes.reduce(maxOfSizes);
      _adaptiveStreamDimensions = VideoDimensions(largestSize.width.ceil(), largestSize.height.ceil());
      _adaptiveStreamVisible = true;
    } else {
      _adaptiveStreamDimensions = null;
      _adaptiveStreamVisible = false;
    }

    final settings = _buildTrackSettings();

    // Only send new settings to server if it changed
    if (settings != _lastSentTrackSettings) {
      _lastSentTrackSettings = settings;
      logger.fine('[Visibility] Change detected, quick: $quick');
      if (quick) {
        _sendPendingTrackSettingsUpdateRequest(settings);
      } else {
        _setPendingTrackSettingsUpdateRequest?.call(settings);
      }
    }
  }

  void _sendPendingTrackSettingsUpdateRequest(lk_rtc.UpdateTrackSettings _) {
    // Re-build from the current state at fire time instead of replaying the
    // snapshot captured when the debounce was scheduled. Otherwise a stale
    // snapshot could be sent after newer state (e.g. a manual setVideoQuality)
    // has already been applied, clobbering it.
    final settings = _buildTrackSettings();
    _lastSentTrackSettings = settings;
    if (_gravixHoldForKeyframe()) return; // GRAVIX (0.15.0 round 4): the re-enable sends it
    logger.fine('[Visibility] Sending... ${settings.toProto3Json()}');
    participant.room.engine.signalClient.sendUpdateTrackSettings(settings);
  }

  @internal
  @override
  Future<bool> updateTrack(covariant T? newValue) async {
    logger.fine('RemoteTrackPublication.updateTrack track: $newValue');
    final didUpdate = await super.updateTrack(newValue);

    if (didUpdate) {
      // Stop current visibility timer (if exists)
      _cancelPendingTrackSettingsUpdateRequest?.call();
      _visibilityTimer?.cancel();

      // The track changed, so any adaptive-stream visibility computed for the
      // previous track is stale. Reset to the construction defaults so it can't
      // leak into a later _buildTrackSettings (e.g. via enable() / disable(),
      // which emit regardless of visibility). Repopulated by the visibility
      // observer below while adaptive stream is active.
      _adaptiveStreamDimensions = null;
      _adaptiveStreamVisible = true;

      final roomOptions = participant.room.roomOptions;
      if (roomOptions.adaptiveStream && newValue is RemoteVideoTrack) {
        _adaptiveStreamActive = true;
        // Start monitoring visibility
        _visibilityTimer = Timer.periodic(const Duration(milliseconds: 300), (_) => _computeVideoViewVisibility());

        newValue.onVideoViewBuild = () {
          logger.finer('[Visibility] VideoView did build');
          // GRAVIX(viewer-fast-start): also when nothing was sent yet (the
          // subscription skipped its report, below), so the view's size reaches
          // the server now instead of after the periodic check's debounce. Only
          // with the switch on: off is the 0.4.8 path exactly.
          if ((GravixViewerFastStart.noDisableBeforeFirstView && _lastSentTrackSettings == null) ||
              _lastSentTrackSettings?.disabled == true) {
            // quick enable
            _cancelPendingTrackSettingsUpdateRequest?.call();
            _computeVideoViewVisibility(quick: true);
          }
        };

        // GRAVIX(viewer-fast-start): no view yet at the subscription (the app
        // builds it a frame later) -> report nothing now rather than
        // `disabled: true`; the periodic check reports a track that stays
        // unviewed. See GravixViewerFastStart.noDisableBeforeFirstView.
        if (!gravixSkipFirstVisibilityReport(
          enabled: GravixViewerFastStart.noDisableBeforeFirstView,
          viewCount: newValue.viewRegistrations.length,
        )) {
          _computeVideoViewVisibility(quick: true);
        }
      } else {
        _adaptiveStreamActive = false;
      }

      // GRAVIX (0.8.4): after a rejoin's reset, what the app set; the adaptive path above sends the rest
      if (newValue != null && _gravixResendSettings) {
        _gravixResendSettings = false;
        if (_enabledPreference != TrackEnabledPreference.unset || _userPreference != null || _fps != null) {
          _emitTrackUpdate();
        }
      }

      if (newValue != null) {
        // if new Track has been set to this RemoteTrackPublication,
        // update the Track's muted state from the latest info.
        newValue.updateMuted(
          _metadataMuted,
          shouldNotify: false, // don't emit event since this is initial state
        );
      }
    }

    return didUpdate;
  }

  bool _isManualOperationAllowed() {
    if (kind != TrackType.VIDEO) {
      logger.warning('Manual video setting updates are only supported for video tracks');
      return false;
    }

    if (!subscribed) {
      logger.warning('Manual video setting update ignored because the publication is not subscribed');
      return false;
    }

    return true;
  }

  /// For tracks that support simulcasting, adjust subscribed quality.
  ///
  /// This indicates the highest quality the client can accept. If network
  /// bandwidth does not allow, the server will automatically reduce quality to
  /// optimize for uninterrupted video.
  ///
  /// When adaptive stream is active, this preference is merged client-side with
  /// the dimensions computed from the visible views, and the smaller (more
  /// conservative) of the two is sent to the server.
  Future<void> setVideoQuality(VideoQuality newValue) async {
    if (newValue == _userPreference?.quality) return;
    if (!_isManualOperationAllowed()) return;
    _userPreference = VideoSettings.quality(newValue);
    _emitTrackUpdate();
  }

  /// Set preferred video dimensions for this track.
  ///
  /// Server will choose the appropriate layer based on these dimensions.
  /// Will override previous calls to [setVideoQuality].
  ///
  /// When adaptive stream is active, this preference is merged client-side with
  /// the dimensions computed from the visible views, and the smaller (more
  /// conservative) of the two is sent to the server.
  Future<void> setVideoDimensions(VideoDimensions newValue) async {
    if (newValue == _userPreference?.dimensions) return;
    if (!_isManualOperationAllowed()) return;
    _userPreference = VideoSettings.dimensions(newValue);
    _emitTrackUpdate();
  }

  /// Set desired FPS, server will do its best to return FPS close to this.
  /// It's only supported for video codecs that support SVC currently.
  Future<void> setVideoFPS(int newValue) async {
    if (newValue == _fps) return;
    if (!_isManualOperationAllowed()) return;
    _fps = newValue;
    _emitTrackUpdate();
  }

  Future<void> enable() async {
    if (_enabledPreference == TrackEnabledPreference.enabled) return;
    _enabledPreference = TrackEnabledPreference.enabled;
    _emitTrackUpdate();
  }

  Future<void> disable() async {
    if (_enabledPreference == TrackEnabledPreference.disabled) return;
    _enabledPreference = TrackEnabledPreference.disabled;
    _emitTrackUpdate();
  }

  Future<void> subscribe() async {
    _gravixSubscribeAsked = true;
    _gravixResubscribing = null; // GRAVIX (0.15.0): the app's own wins over the receive watcher's
    if (super.subscribed || !_subscriptionAllowed) {
      logger.fine('ignoring subscribe() request...');
      return;
    }
    _sendUpdateSubscription(subscribed: true);
  }

  Future<void> unsubscribe() async {
    _gravixSubscribeAsked = false;
    _gravixResubscribing = null; // GRAVIX (0.15.0): the app's own wins over the receive watcher's
    if (!super.subscribed || !_subscriptionAllowed) {
      logger.fine('ignoring unsubscribe() request...');
      return;
    }
    _sendUpdateSubscription(subscribed: false);
    if (track != null) {
      // Ideally, we should wait for WebRTC's onRemoveTrack event
      // but it does not work reliably across platforms.
      // So for now we will assume remove track succeeded.
      [
        participant.events,
        participant.room.events,
      ].emit(TrackUnsubscribedEvent(participant: participant, track: track!, publication: this));
      // Simply set to null for now
      await updateTrack(null);
    }
  }

  /// GRAVIX (2026-11-04, Gulf test): the server thinks this track is delivered, this side lost it:
  /// unsubscribes, then subscribes a moment later, so the server sends the track anew.
  @internal
  void gravixPullAgain({Duration gap = const Duration(milliseconds: 500)}) {
    if (!_subscriptionAllowed) return;
    _sendUpdateSubscription(subscribed: false);
    Timer(gap, () {
      if (participant.room.isDisposed || !identical(participant.trackPublications[sid], this)) return;
      if (track == null) _sendUpdateSubscription(subscribed: true);
    });
  }

  void _sendUpdateSubscription({required bool subscribed}) {
    logger.fine('Sending update subscription... ${sid} ${subscribed}');
    final participantTrack = lk_models.ParticipantTracks(participantSid: participant.sid, trackSids: [sid]);
    final subscription = lk_rtc.UpdateSubscription(
      participantTracks: [participantTrack],
      trackSids: [sid],
      subscribe: subscribed,
    );
    participant.room.engine.signalClient.sendUpdateSubscription(subscription);
  }

  /// GRAVIX (0.15.0, the receive watcher's step 1; core `gravixRequestKeyframe`): asks the SFU
  /// for a keyframe. The client has no PLI API for a receiver; the SFU sends one when a
  /// disabled downtrack is enabled again, and a relay forwards it to the origin (field
  /// 2026-12-09: a dead fra1 -> dac1 relay leg healed only on a keyframe request). So this
  /// track's settings go out disabled, then as they are. Nothing for a track that is not wanted
  /// now (hidden, disabled, unsubscribed).
  ///
  /// Round 3 (SPEC section 8 R6, REVIEW H1): the re-enable goes out [gap] (>= 300 ms) after the
  /// disable. Round 2 sent both back to back; the SFU debounces a disable for 100 ms
  /// (pkg/rtc/subscribedtrack.go:317-335) and applies an enable at once, so the enable replaced
  /// the never-applied disable, Forwarder.Mute(false) changed nothing and no PLI was sent. While
  /// the gap runs the dedupe keeps the app's (enabled) settings, so the 300 ms visibility poll and
  /// a VideoView rebuild do not send an early enable that would cancel the disable again. The
  /// re-enable is built when it fires (the app's settings then: a disable the app made in the gap
  /// stays) and always sent: the server holds the disable. Returns the cancel of the pending
  /// re-enable (the receive watcher's stop: the session ended); null when nothing was sent.
  @internal
  void Function()? gravixRequestKeyframe(Duration gap) {
    if (kind != TrackType.VIDEO || !subscribed) return null;
    final settings = _buildTrackSettings();
    if (settings.disabled) return null;
    _cancelPendingTrackSettingsUpdateRequest?.call();
    final signal = participant.room.engine.signalClient;
    signal.sendUpdateTrackSettings(settings.deepCopy()..disabled = true);
    _lastSentTrackSettings = settings;
    final pending = Object();
    _gravixKeyframePending = pending;
    _gravixKeyframeHeld = false;
    final timer = Timer(gap, () {
      if (!identical(_gravixKeyframePending, pending)) return;
      _gravixKeyframePending = null;
      // (round 4: a send held in the gap goes out as this re-enable, built from the settings now)
      _gravixKeyframeHeld = false;
      if (participant.room.isDisposed || !identical(participant.trackPublications[sid], this)) return;
      final now = _buildTrackSettings();
      participant.room.engine.signalClient.sendUpdateTrackSettings(now);
      _lastSentTrackSettings = now;
    });
    return () {
      timer.cancel();
      if (!identical(_gravixKeyframePending, pending)) return;
      _gravixKeyframePending = null;
      // round 4: the step ended before its re-enable; an app change held in the gap still goes out
      if (!_gravixKeyframeHeld) return;
      _gravixKeyframeHeld = false;
      if (participant.room.isDisposed || !identical(participant.trackPublications[sid], this)) return;
      final now = _buildTrackSettings();
      participant.room.engine.signalClient.sendUpdateTrackSettings(now);
      _lastSentTrackSettings = now;
    };
  }

  /// GRAVIX (0.15.0 round 3): the pending re-enable of [gravixRequestKeyframe].
  Object? _gravixKeyframePending;

  /// GRAVIX (0.15.0 round 4, REVIEW2 item 5): a settings send (the app's setVideoQuality /
  /// setVideoDimensions / setVideoFPS / enable / disable, an adaptive-stream size change) came
  /// inside the keyframe gap and was held.
  bool _gravixKeyframeHeld = false;

  /// GRAVIX (0.15.0 round 4, REVIEW2 item 5): whether a settings send must wait for the pending
  /// keyframe re-enable. Sent inside the gap, an enabled settings message reaches the SFU within
  /// its 100 ms subscription debounce of our disable and cancels it (pkg/rtc/subscribedtrack.go
  /// :317-335, read, not run): no PLI, the keyframe step is lost. Held instead: the re-enable
  /// (built from the settings when it fires) carries the app's change, an app disable included.
  bool _gravixHoldForKeyframe() {
    if (_gravixKeyframePending == null) return false;
    _gravixKeyframeHeld = true;
    return true;
  }

  /// GRAVIX (0.15.0): the app wants this track now (its subscribe() / unsubscribe(), else the
  /// session's autoSubscribe) and the publisher allows it. The receive watcher acts only then.
  @internal
  bool get gravixDesired =>
      _subscriptionAllowed && (_gravixSubscribeAsked ?? participant.room.connectOptions.autoSubscribe);

  /// GRAVIX (0.15.0): the pending re-subscribe of [gravixResubscribe]; an app's own
  /// subscribe() / unsubscribe() in the gap clears it (the app's wins).
  Object? _gravixResubscribing;

  /// GRAVIX (0.15.0, the receive watcher's step 2; core `gravixResubscribe`): unsubscribe, then
  /// subscribe again after [gap], for a NEW receive stream (a decoder that rejected a keyframe
  /// never decodes again until it is rebuilt; a track the server holds that never bound comes
  /// anew). Unlike [gravixPullAgain] the subscribe goes out whether or not the old track is
  /// still attached here (the server dropped it at the unsubscribe: a still-attached track
  /// must not leave the video unsubscribed for good).
  @internal
  void Function()? gravixResubscribe(Duration gap) {
    if (!gravixDesired) return null;
    _sendUpdateSubscription(subscribed: false);
    final pull = Object();
    _gravixResubscribing = pull;
    // round 3 (R9): the watcher's stop (the session ended) cancels the subscribe
    final timer = Timer(gap, () {
      if (!identical(_gravixResubscribing, pull)) return;
      _gravixResubscribing = null;
      if (participant.room.isDisposed || !identical(participant.trackPublications[sid], this)) return;
      if (!gravixDesired) return;
      _sendUpdateSubscription(subscribed: true);
    });
    return () {
      timer.cancel();
      if (identical(_gravixResubscribing, pull)) _gravixResubscribing = null;
    };
  }

  lk_rtc.UpdateTrackSettings _buildTrackSettings() {
    final isDisabled = resolveDisabled(
      enabledPreference: _enabledPreference,
      adaptiveStreamActive: _adaptiveStreamActive,
      adaptiveStreamVisible: _adaptiveStreamVisible,
    );

    if (kind != TrackType.VIDEO) {
      return buildUpdateTrackSettings(sid: sid, disabled: isDisabled);
    }

    final resolved = resolveVideoSettings(
      adaptiveStreamDimensions: _adaptiveStreamDimensions,
      userPreference: _userPreference,
      layerDimensionsForQuality: (quality) {
        final pbQuality = quality.toPBType();
        final layer = latestInfo?.layers.where((l) => l.quality == pbQuality).firstOrNull;
        if (layer == null) return null;
        return VideoDimensions(layer.width, layer.height);
      },
    );

    return buildUpdateTrackSettings(
      sid: sid,
      disabled: isDisabled,
      dimensions: resolved.dimensions,
      quality: resolved.quality?.toPBType(),
      fps: _fps,
    );
  }

  void _emitTrackUpdate() {
    // Cancel any pending debounced visibility update so its (now potentially
    // stale) snapshot cannot fire after — and clobber — this immediate update.
    _cancelPendingTrackSettingsUpdateRequest?.call();
    final settings = _buildTrackSettings();
    _lastSentTrackSettings = settings;
    if (_gravixHoldForKeyframe()) return; // GRAVIX (0.15.0 round 4): the re-enable sends it
    participant.room.engine.signalClient.sendUpdateTrackSettings(settings);
  }

  @internal
  void sendUpdateTrackSettings() => _emitTrackUpdate();

  @internal
  // Update internal var and return true if changed
  Future<bool> updateSubscriptionAllowed(bool allowed) async {
    if (_subscriptionAllowed == allowed) return false;
    _subscriptionAllowed = allowed;

    logger.fine('updateSubscriptionAllowed allowed: ${allowed}');
    // emit events
    [participant.events].emit(
      TrackSubscriptionPermissionChangedEvent(participant: participant, publication: this, state: subscriptionState),
    );

    if (!_subscriptionAllowed && super.subscribed /* track != null */ ) {
      // Ideally, we should wait for WebRTC's onRemoveTrack event
      // but it does not work reliably across platforms.
      // So for now we will assume remove track succeeded.
      [
        participant.events,
        participant.room.events,
      ].emit(TrackUnsubscribedEvent(participant: participant, track: track!, publication: this));
      // Simply set to null for now
      await updateTrack(null);
    }

    return true;
  }
}

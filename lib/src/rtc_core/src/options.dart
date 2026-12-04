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

import 'package:flutter/services.dart' show AssetBundle, rootBundle;
import 'package:meta/meta.dart' show internal;

import '../../noise/gravix_noise_options.dart';
import 'constants.dart';
import 'core/reconnect_policy.dart';
import 'e2ee/options.dart';
import 'gravix_recovery_options.dart';
import 'managers/gravix_foreground_service.dart';
import 'track/local/audio.dart';
import 'track/local/video.dart';
import 'track/options.dart';
import 'types/audio_encoding.dart';
import 'types/other.dart';
import 'types/video_encoding.dart';
import 'types/video_parameters.dart';
import 'utils.dart';

export 'gravix_recovery_options.dart';

class TrackOption<E extends Object, T extends Object> {
  final E? enabled;
  final T? track;
  const TrackOption({this.enabled, this.track});
}

/// This will enable the local participant to publish tracks on connect,
/// instead of having to explicitly publish them.
/// Defaults to false for all three tracks: microphone, camera, and screen.
/// You can also create LocalAudio/VideoTrack on your `PreJoin` page
/// (preview camera or select audio device), Automatically publish these
/// tracks after the room is connected.
class FastConnectOptions {
  FastConnectOptions({
    this.microphone = const TrackOption(enabled: false),
    this.camera = const TrackOption(enabled: false),
    this.screen = const TrackOption(enabled: false),
  });
  final TrackOption<bool, LocalAudioTrack> microphone;
  final TrackOption<bool, LocalVideoTrack> camera;
  final TrackOption<bool, LocalVideoTrack> screen;
}

/// Options for SDK-owned network requests.
///
/// These options apply to GravixRtc signaling and internal HTTPS requests made
/// by the SDK. They do not apply to WebRTC media, TURN, or user-provided token
/// endpoints.
class NetworkOptions {
  /// Certificate pinning options for native platforms.
  ///
  /// Certificate pinning is not supported on Flutter web because browsers do
  /// not expose certificate material to application code.
  final CertificatePinningOptions? certificatePinning;

  const NetworkOptions({this.certificatePinning});
}

/// Certificate pinning configuration for SDK-owned native TLS connections.
///
/// Validation runs during TLS connection setup after the peer certificate is
/// available and before the SDK writes HTTP or WSS request bytes.
class CertificatePinningOptions {
  /// Pinning rules selected by connection host.
  ///
  /// Every rule whose [CertificatePinningRule.hosts] match the connection host
  /// is applied. Within a check type, any matching value is accepted. This
  /// means SPKI pins are matched as one set and exact leaf certificates are
  /// matched as one set. Different check types are combined, so when a host has
  /// SPKI pins and exact leaf certificates configured, both checks must pass.
  final List<CertificatePinningRule> rules;

  const CertificatePinningOptions({this.rules = const []});

  bool get isEnabled => rules.any((rule) => rule.isEnabled);
}

/// Encoding for certificate bytes used by certificate pinning rules.
enum CertificateBytesEncoding { pem, der }

/// Certificate bytes with an explicit PEM or DER encoding.
class CertificateBytes {
  final List<int> bytes;

  final CertificateBytesEncoding encoding;

  const CertificateBytes.pem(this.bytes) : encoding = CertificateBytesEncoding.pem;

  const CertificateBytes.der(this.bytes) : encoding = CertificateBytesEncoding.der;

  /// Loads certificate bytes from a Flutter asset bundle.
  ///
  /// PEM is the default because certificate assets are commonly stored as
  /// `.pem` files. Pass [CertificateBytesEncoding.der] for DER encoded assets.
  static Future<CertificateBytes> fromAsset(
    String key, {
    AssetBundle? bundle,
    CertificateBytesEncoding encoding = CertificateBytesEncoding.pem,
  }) async {
    final data = await (bundle ?? rootBundle).load(key);
    final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    return switch (encoding) {
      CertificateBytesEncoding.pem => CertificateBytes.pem(bytes),
      CertificateBytesEncoding.der => CertificateBytes.der(bytes),
    };
  }
}

/// A set of accepted certificate checks for one or more host patterns.
///
/// Empty [hosts] applies the rule to every SDK-owned TLS connection. Multiple
/// rules may match the same host. Matching rules are merged by check type, so
/// rules are additive instead of first-match-wins.
class CertificatePinningRule {
  /// Host patterns this rule applies to.
  ///
  /// Use exact hosts like `example.gravix.cloud`, single-label wildcard hosts
  /// like `*.gravix.cloud`, multi-label wildcard hosts like
  /// `**.gravix.cloud`, or leave this empty to apply the rule to all
  /// SDK-owned TLS connections. `*.gravix.cloud` matches
  /// `project.gravix.cloud`, but not `a.b.gravix.cloud`.
  /// `**.gravix.cloud` matches both.
  ///
  /// Hosts that match no rule are connected with platform trust only and a
  /// warning is logged. Keep in mind the SDK also connects to hosts you did
  /// not write yourself: GravixRtc Cloud region failover uses server-provided
  /// regional hostnames like `project.region.production.gravix.cloud`,
  /// which carry more labels than your project URL. Use a multi-label
  /// wildcard like `**.gravix.cloud` so pinning also covers those hosts.
  final List<String> hosts;

  /// Primary SHA-256 SPKI pins, formatted as `sha256/<base64>`.
  ///
  /// Pins are matched against the leaf certificate's SubjectPublicKeyInfo
  /// only. Dart does not expose the rest of the chain, so pinning an
  /// intermediate or root CA key never matches and fails every connection.
  final List<String> primaryPins;

  /// Backup SHA-256 SPKI pins, formatted as `sha256/<base64>`.
  ///
  /// Backup pins are accepted the same way as primary pins and are intended
  /// for certificate rotation. Like [primaryPins], they are matched against
  /// the leaf certificate only, so a backup pin must be the key of a future
  /// leaf certificate you control, not an intermediate CA.
  final List<String> backupPins;

  /// PEM or DER encoded leaf certificates that may exactly match the peer leaf
  /// certificate for matching hosts.
  ///
  /// This is an additional identity check after TLS trust validation succeeds.
  /// It does not trust private or self-signed certificates by itself. Configure
  /// [trustedCertificates] as well when the connection should use a custom leaf,
  /// intermediate, or root certificate trust store.
  final List<CertificateBytes> pinnedLeafCertificates;

  /// PEM or DER encoded certificates to use as the TLS trust store for
  /// matching hosts.
  ///
  /// These are loaded into a per-connection SecurityContext without platform
  /// trusted roots. This supports leaf, intermediate, or root certificate trust
  /// in the same style as Dart's `SecurityContext.setTrustedCertificatesBytes`.
  /// If this is configured with SPKI pins or exact leaf certificates, the custom
  /// trust store and the other configured checks must all pass.
  final List<CertificateBytes> trustedCertificates;

  const CertificatePinningRule({
    this.hosts = const [],
    this.primaryPins = const [],
    this.backupPins = const [],
    this.pinnedLeafCertificates = const [],
    this.trustedCertificates = const [],
  });

  List<String> get allPins => [...primaryPins, ...backupPins];

  bool get hasSpkiPins => allPins.isNotEmpty;

  bool get hasPinnedLeafCertificates => pinnedLeafCertificates.isNotEmpty;

  bool get hasTrustedCertificates => trustedCertificates.isNotEmpty;

  bool get isEnabled => hasSpkiPins || hasPinnedLeafCertificates || hasTrustedCertificates;
}

/// Options used when connecting to the server.
class ConnectOptions {
  /// Auto-subscribe to existing and new [RemoteTrackPublication]s after
  /// successfully connecting to the [Room].
  /// Defaults to true.
  final bool autoSubscribe;

  /// The default [RTCConfiguration] to be used.
  final RTCConfiguration rtcConfiguration;

  /// The protocol version to be used. Usually this doesn't need to be modified.
  final ProtocolVersion protocolVersion;

  /// The client-to-client protocol version to advertise, used for peer feature
  /// negotiation (e.g. RPC v2 data streams). Usually this doesn't need to be modified;
  /// pinning to [ClientProtocolVersion.v0] forces all peer RPCs to the legacy v1 path.
  final ClientProtocolVersion clientProtocolVersion;

  final Timeouts timeouts;

  /// GRAVIX(0.4.13): how many times `Room.connect` joins again when the server
  /// accepted the join (JoinResponse) but the peer connection did not connect
  /// (`MediaConnectException`). See `gravixIsJoinRetryable`. Each retry is a
  /// complete new join with the same url and token, after the failed attempt
  /// has sent its leave and closed its socket and peer connections. Never on any
  /// other error (a refusal, room full, an expired token, the JoinResponse
  /// timeout, no connectivity, certificate pinning); never after the server
  /// ended the attempt with a Leave; never after `disconnect()`/`dispose()`;
  /// never for a connect with `fastConnectOptions` or a recording pre-connect
  /// audio buffer (those publish a microphone during the join: that join gives
  /// up as before). A `RoomJoinRetryEvent` is emitted before each retry, and a
  /// failed connect still emits exactly one `RoomDisconnectedEvent(joinFailure)`.
  ///
  /// Default 2. `0` = the 0.4.12 behaviour (one attempt), the rollback.
  final int joinRetries;

  /// The wait before each retry (the last entry repeats). Default 0.5 s, 1.5 s.
  final List<Duration> joinRetryDelays;

  /// The [joinRetries] default.
  static const int defaultJoinRetries = 2;

  /// The [joinRetryDelays] default.
  static const List<Duration> defaultJoinRetryDelays = [Duration(milliseconds: 500), Duration(milliseconds: 1500)];

  const ConnectOptions({
    this.autoSubscribe = true,
    this.rtcConfiguration = const RTCConfiguration(),
    this.protocolVersion = ProtocolVersion.v16,
    this.clientProtocolVersion = ClientProtocolVersion.current,
    this.timeouts = Timeouts.defaultTimeouts,
    this.joinRetries = defaultJoinRetries,
    this.joinRetryDelays = defaultJoinRetryDelays,
  });

  /// The wait before retry number [retry] (1-based).
  Duration joinRetryDelay(int retry) {
    if (joinRetryDelays.isEmpty) return Duration.zero;
    final i = retry - 1;
    return joinRetryDelays[i < 0 ? 0 : (i >= joinRetryDelays.length ? joinRetryDelays.length - 1 : i)];
  }

  ConnectOptions copyWith({
    bool? autoSubscribe,
    RTCConfiguration? rtcConfiguration,
    ProtocolVersion? protocolVersion,
    ClientProtocolVersion? clientProtocolVersion,
    Timeouts? timeouts,
    int? joinRetries,
    List<Duration>? joinRetryDelays,
  }) => ConnectOptions(
    autoSubscribe: autoSubscribe ?? this.autoSubscribe,
    rtcConfiguration: rtcConfiguration ?? this.rtcConfiguration,
    protocolVersion: protocolVersion ?? this.protocolVersion,
    clientProtocolVersion: clientProtocolVersion ?? this.clientProtocolVersion,
    timeouts: timeouts ?? this.timeouts,
    joinRetries: joinRetries ?? this.joinRetries,
    joinRetryDelays: joinRetryDelays ?? this.joinRetryDelays,
  );
}

/// Options used to modify the behavior of the [Room].
/// {@category Room}
class RoomOptions {
  /// Default options used for [LocalVideoTrack.createCameraTrack].
  final CameraCaptureOptions defaultCameraCaptureOptions;

  /// Default options used for [LocalVideoTrack.createScreenShareTrack].
  final ScreenShareCaptureOptions defaultScreenShareCaptureOptions;

  /// Default options used when capturing video for a [LocalAudioTrack].
  final AudioCaptureOptions defaultAudioCaptureOptions;

  /// Default options used when publishing a [LocalVideoTrack].
  final VideoPublishOptions defaultVideoPublishOptions;

  /// Default options used when publishing a [LocalAudioTrack].
  final AudioPublishOptions defaultAudioPublishOptions;

  final AudioOutputOptions defaultAudioOutputOptions;

  /// AdaptiveStream lets GravixRtc automatically manage quality of subscribed
  /// video tracks to optimize for bandwidth and CPU.
  /// When attached video elements are visible, it'll choose an appropriate
  /// resolution based on the size of largest video element it's attached to.
  ///
  /// When none of the video elements are visible, it'll temporarily pause
  /// the data flow until they are visible again.
  final bool adaptiveStream;

  /// enable Dynacast, off by default. With Dynacast dynamically pauses
  /// video layers that are not being consumed by any subscribers, significantly
  /// reducing publishing CPU and bandwidth usage.
  /// Dynacast will be enabled if SVC codecs (VP9/AV1) are used. Multi-codec
  /// simulcast requires dynacast
  final bool dynacast;

  /// Set this to false in case you would like to stop the track yourself.
  /// If you set this to false, make sure you call [Track.stop].
  /// Defaults to true.
  final bool stopLocalTrackOnUnpublish;

  /// Options for end-to-end encryption.
  @Deprecated('Use encryption instead')
  final E2EEOptions? e2eeOptions;

  /// @experimental
  /// Options for end-to-end encryption.
  final E2EEOptions? encryption;

  /// fast track publication
  final bool fastPublish;

  /// Options for SDK-owned network requests.
  final NetworkOptions networkOptions;

  /// deprecated, use [createVisualizer] instead
  /// please refer to example/lib/widgets/sound_waveform.dart
  @Deprecated('Use createVisualizer instead')
  final bool? enableVisualizer;

  /// GRAVIX: the back-off between reconnect attempts after the connection is
  /// lost, and when to give up. Null = [DefaultReconnectPolicy] (0, 300, 1200,
  /// 2700, 4800, then 7000 ms × 5, jittered). React SDK parity.
  final ReconnectPolicy? reconnectPolicy;

  /// GRAVIX (2026-10-06): the Android call foreground service for this room.
  /// Null = [GravixForegroundService.defaults] (disabled unless the app turned
  /// it on). See [GravixForegroundService].
  final GravixForegroundServiceOptions? foregroundService;

  /// GRAVIX (0.4.15, 2026-10-10): region failover, resume and rejoin
  /// behaviour. Every switch's off value is the 0.4.14 behaviour;
  /// [GravixRecoveryOptions.legacy] turns all of them off. See
  /// [GravixRecoveryOptions].
  final GravixRecoveryOptions recovery;

  /// GRAVIX (2026-10-21): on-device noise suppression for the microphone
  /// (RNNoise / DeepFilterNet3). Applied by [Room.connect] before the
  /// microphone is created. ON by default: `GravixNoiseSuppressionOptions()`
  /// (mode auto). Turn it off with [GravixNoiseSuppressionOptions.off]
  /// (WebRTC's own NS, the pre-2026-10-21 sound). An explicit `null` leaves
  /// the noise suppression as it is (off when never configured).
  final GravixNoiseSuppressionOptions? noiseSuppression;

  /// GRAVIX (0.12.3): a participant whose microphone is muted while room music keeps its audio
  /// live (Android voice-only mute) is not reported speaking: the SFU's speaker levels come from
  /// that audio, which is the song. The muted host says so in the participant attribute
  /// `kGravixVoiceMutedAttribute`; this room leaves such participants (and itself, from its own
  /// track) out of [Room.activeSpeakers] / [Participant.isSpeaking]. A listener on an older SDK
  /// still sees the host speaking. False (the rollback): no attribute is sent and the speakers
  /// are what the server reports (0.12.2).
  final bool gravixMutedMusicNotSpeaking;

  const RoomOptions({
    this.defaultCameraCaptureOptions = const CameraCaptureOptions(),
    this.defaultScreenShareCaptureOptions = const ScreenShareCaptureOptions(),
    this.defaultAudioCaptureOptions = const AudioCaptureOptions(),
    this.defaultVideoPublishOptions = const VideoPublishOptions(),
    this.defaultAudioPublishOptions = const AudioPublishOptions(),
    this.defaultAudioOutputOptions = const AudioOutputOptions(),
    this.adaptiveStream = false,
    this.dynacast = false,
    this.stopLocalTrackOnUnpublish = true,
    this.e2eeOptions,
    this.encryption,
    this.enableVisualizer = false,
    this.reconnectPolicy,
    this.fastPublish = true,
    this.networkOptions = const NetworkOptions(),
    this.foregroundService,
    this.recovery = const GravixRecoveryOptions(),
    this.noiseSuppression = const GravixNoiseSuppressionOptions(),
    this.gravixMutedMusicNotSpeaking = true,
  });

  RoomOptions copyWith({
    CameraCaptureOptions? defaultCameraCaptureOptions,
    ScreenShareCaptureOptions? defaultScreenShareCaptureOptions,
    AudioCaptureOptions? defaultAudioCaptureOptions,
    VideoPublishOptions? defaultVideoPublishOptions,
    AudioPublishOptions? defaultAudioPublishOptions,
    AudioOutputOptions? defaultAudioOutputOptions,
    bool? adaptiveStream,
    bool? dynacast,
    bool? stopLocalTrackOnUnpublish,
    E2EEOptions? e2eeOptions,
    E2EEOptions? encryption,
    bool? fastPublish,
    NetworkOptions? networkOptions,
    ReconnectPolicy? reconnectPolicy,
    GravixForegroundServiceOptions? foregroundService,
    GravixRecoveryOptions? recovery,
    GravixNoiseSuppressionOptions? noiseSuppression,
    bool? gravixMutedMusicNotSpeaking,
  }) {
    return RoomOptions(
      defaultCameraCaptureOptions: defaultCameraCaptureOptions ?? this.defaultCameraCaptureOptions,
      defaultScreenShareCaptureOptions: defaultScreenShareCaptureOptions ?? this.defaultScreenShareCaptureOptions,
      defaultAudioCaptureOptions: defaultAudioCaptureOptions ?? this.defaultAudioCaptureOptions,
      defaultVideoPublishOptions: defaultVideoPublishOptions ?? this.defaultVideoPublishOptions,
      defaultAudioPublishOptions: defaultAudioPublishOptions ?? this.defaultAudioPublishOptions,
      defaultAudioOutputOptions: defaultAudioOutputOptions ?? this.defaultAudioOutputOptions,
      adaptiveStream: adaptiveStream ?? this.adaptiveStream,
      dynacast: dynacast ?? this.dynacast,
      stopLocalTrackOnUnpublish: stopLocalTrackOnUnpublish ?? this.stopLocalTrackOnUnpublish,
      // ignore: deprecated_member_use_from_same_package
      e2eeOptions: e2eeOptions ?? this.e2eeOptions,
      encryption: encryption ?? this.encryption,
      fastPublish: fastPublish ?? this.fastPublish,
      networkOptions: networkOptions ?? this.networkOptions,
      reconnectPolicy: reconnectPolicy ?? this.reconnectPolicy,
      foregroundService: foregroundService ?? this.foregroundService,
      recovery: recovery ?? this.recovery,
      noiseSuppression: noiseSuppression ?? this.noiseSuppression,
      gravixMutedMusicNotSpeaking: gravixMutedMusicNotSpeaking ?? this.gravixMutedMusicNotSpeaking,
    );
  }
}

enum DegradationPreference {
  @Deprecated('Use maintainFramerateAndResolution instead, WebRTC defines disabled as an alias for it')
  disabled,
  maintainFramerate,
  maintainResolution,
  balanced,
  maintainFramerateAndResolution,
}

/// Returns the degradation preference to use for a video track published under
/// [source], when the application did not set one explicitly.
///
/// - Camera: [DegradationPreference.maintainFramerate] (smoother video for
///   real-time communication)
/// - Screen share: [DegradationPreference.maintainResolution] (clarity is
///   critical for reading text/UI)
/// - Other/unknown: [DegradationPreference.balanced]
///
/// Any other source means the application declined to declare a
/// motion-vs-detail intent, so this falls back to balanced, the preference the
/// WebRTC spec mandates as the default.
DegradationPreference getDefaultDegradationPreference(TrackSource source) {
  switch (source) {
    case TrackSource.camera:
      return DegradationPreference.maintainFramerate;
    case TrackSource.screenShareVideo:
      return DegradationPreference.maintainResolution;
    default:
      return DegradationPreference.balanced;
  }
}

class BackupVideoCodec {
  const BackupVideoCodec({this.enabled = true, this.codec = defaultVideoCodec, this.encoding, this.simulcast = true});
  final bool enabled;
  final String codec;
  // optional, when unset, it'll be computed based on dimensions and codec
  final VideoEncoding? encoding;
  final bool simulcast;
  BackupVideoCodec copyWith({bool? enabled, String? codec, VideoEncoding? encoding, bool? simulcast}) {
    return BackupVideoCodec(
      enabled: enabled ?? this.enabled,
      codec: codec ?? this.codec,
      encoding: encoding ?? this.encoding,
      simulcast: simulcast ?? this.simulcast,
    );
  }
}

class PublishOptions {
  /// Name of the track.
  final String? name;

  ///  Set stream name for the track. Audio and video tracks with the same stream name
  ///  will be placed in the same `MediaStream` and offer better synchronization.
  ///  By default, camera and microphone will be placed in a stream; as would screen_share and screen_share_audio
  final String? stream;

  const PublishOptions({this.name, this.stream});
}

/// Options used when publishing video.
class VideoPublishOptions extends PublishOptions {
  static const defaultCameraName = 'camera';
  static const defaultScreenShareName = 'screenshare';
  static const defualtBackupVideoCodec = BackupVideoCodec(enabled: true, codec: defaultVideoCodec, simulcast: true);

  /// The video codec to use.
  final String videoCodec;

  /// If provided, this will be used instead of the SDK's suggested encodings.
  /// Usually you don't need to provide this.
  /// Defaults to null.
  final VideoEncoding? videoEncoding;

  final VideoEncoding? screenShareEncoding;

  /// Whether to enable simulcast or not.
  /// https://blog.gravix.io/an-introduction-to-webrtc-simulcast-6c5f1f6402eb
  /// Defaults to true.
  final bool simulcast;

  /// Controls how the encoder trades off between resolution and framerate when
  /// bandwidth is constrained.
  ///
  /// When null, the SDK picks a default based on the track's source, see
  /// [getDefaultDegradationPreference]. A preference is always applied to video
  /// senders, so leaving this null selects that default rather than deferring to
  /// WebRTC's own implicit choice.
  final DegradationPreference? degradationPreference;

  final List<VideoParameters> videoSimulcastLayers;

  final List<VideoParameters> screenShareSimulcastLayers;

  final String? scalabilityMode;

  final BackupVideoCodec backupVideoCodec;

  const VideoPublishOptions({
    super.name,
    super.stream,
    this.videoCodec = defaultVideoCodec,
    this.videoEncoding,
    this.screenShareEncoding,
    this.simulcast = true,
    this.videoSimulcastLayers = const [],
    this.screenShareSimulcastLayers = const [],
    this.backupVideoCodec = defualtBackupVideoCodec,
    this.scalabilityMode,
    this.degradationPreference,
  });

  VideoPublishOptions copyWith({
    VideoEncoding? videoEncoding,
    VideoEncoding? screenShareEncoding,
    bool? simulcast,
    List<VideoParameters>? videoSimulcastLayers,
    List<VideoParameters>? screenShareSimulcastLayers,
    String? videoCodec,
    BackupVideoCodec? backupVideoCodec,
    DegradationPreference? degradationPreference,
    String? scalabilityMode,
    String? name,
    String? stream,
  }) => VideoPublishOptions(
    videoEncoding: videoEncoding ?? this.videoEncoding,
    screenShareEncoding: screenShareEncoding ?? this.screenShareEncoding,
    simulcast: simulcast ?? this.simulcast,
    videoSimulcastLayers: videoSimulcastLayers ?? this.videoSimulcastLayers,
    screenShareSimulcastLayers: screenShareSimulcastLayers ?? this.screenShareSimulcastLayers,
    videoCodec: videoCodec ?? this.videoCodec,
    backupVideoCodec: backupVideoCodec ?? this.backupVideoCodec,
    degradationPreference: degradationPreference ?? this.degradationPreference,
    scalabilityMode: scalabilityMode ?? this.scalabilityMode,
    name: name ?? this.name,
    stream: stream ?? this.stream,
  );

  @override
  String toString() => '${runtimeType}(videoEncoding: ${videoEncoding}, simulcast: ${simulcast})';
}

/// Options used when publishing audio.
class AudioPublishOptions extends PublishOptions {
  static const defaultMicrophoneName = 'microphone';

  /// Preferred encoding parameters.
  /// Defaults to [AudioEncoding.presetMusic] when not set.
  final AudioEncoding? encoding;

  /// Whether to enable DTX (Discontinuous Transmission) or not.
  /// https://en.wikipedia.org/wiki/Discontinuous_transmission
  /// Defaults to true.
  final bool dtx;

  /// red (Redundant Audio Data)
  final bool? red;

  /// Mark this audio as originating from a pre-connect buffer.
  /// Used to populate protobuf audioFeatures (TF_PRECONNECT_BUFFER).
  final bool preConnect;

  /// GRAVIX: publish this audio as stereo (opus stereo=1, no DTX), e.g. music
  /// captured in stereo. Default false: mono, with [dtx]. Explicit, because a
  /// bitrate cannot tell a stereo preset from a 64 kbps mono microphone.
  final bool stereo;

  const AudioPublishOptions({
    super.name,
    super.stream,
    this.encoding,
    this.dtx = true,
    this.red = true,
    this.preConnect = false,
    this.stereo = false,
  });

  AudioPublishOptions copyWith({
    AudioEncoding? encoding,
    bool? dtx,
    String? name,
    String? stream,
    bool? red,
    bool? preConnect,
    bool? stereo,
  }) => AudioPublishOptions(
    encoding: encoding ?? this.encoding,
    dtx: dtx ?? this.dtx,
    name: name ?? this.name,
    stream: stream ?? this.stream,
    red: red ?? this.red,
    preConnect: preConnect ?? this.preConnect,
    stereo: stereo ?? this.stereo,
  );

  @override
  String toString() =>
      '${runtimeType}(encoding: ${encoding}, dtx: ${dtx}, red: ${red}, preConnect: ${preConnect}, stereo: ${stereo})';
}

/// GRAVIX (2026-10-21, DTX): what an audio publication sends, for the AddTrack
/// request and the publisher's answer pin. [AudioPublishOptions.stereo] publishes
/// stereo and without DTX (the JS SDK's rule for stereo); everything else is mono
/// with the [AudioPublishOptions.dtx] option. Not by bitrate: the room service's
/// 64 kbps mono microphone has the bitrate of [AudioEncoding.presetMusicStereo].
@internal
({bool stereo, bool dtx}) gravixOpusPublishShape(AudioPublishOptions options) =>
    (stereo: options.stereo, dtx: options.stereo ? false : options.dtx);

final backupCodecs = ['vp8', 'h264'];

final videoCodecs = ['vp8', 'h264', 'h265', 'vp9', 'av1'];

bool isBackupCodec(String codec) {
  return backupCodecs.contains(codec.toLowerCase());
}

/// Gravix Cloud — Gravity Compile's white-label real-time video/audio SDK.
///
/// Single import for consuming apps:
///
/// ```dart
/// import 'package:gravix_rtc/gravix_rtc.dart';
/// ```
///
/// Exposes:
/// - the vendored RTC core surface (`Room`, `RoomOptions`, `VideoTrack`,
///   `VideoTrackRenderer`, `CameraPosition`, events, ...),
/// - [GravixRoomService] — the one-stop room/call controller with mic/camera
///   control, remote mute, active-speaker tracking, connection-quality
///   auto data-saver, camera-facing sync and audio-session handling,
/// - [GravixRoomMusic] — room music: a local file mixed into the published
///   microphone (Android and iOS); [GravixMusicController] is its low-level
///   channel bridge,
/// - [GravixVideoEffect] — the hook an effect package (beauty, blur, …) plugs
///   into to process the local camera track (none by default),
/// - [GravixTokenProvider] — how the app hands the SDK a join token (literal,
///   callback, or your own backend's url) without holding the gateway secret,
///   (the deprecated key+secret-on-the-device client is not part of
///   gravix_rtc; see `doc/MIGRATION_TOKEN_PROVIDER.md`),
///   or `GravixTokenProvider.local`, which signs on the device,
/// - [GravixTokenBuilder] — signs a join token locally (the npm
///   `gravix-rtc-token` twin); it needs the App Certificate on the device,
/// - [GravixAudioRouting] — opt-in v2 audio routing (`v2 = true`).
///
/// No state-management framework is required: observable fields are
/// [ValueNotifier]s, and the services are plain classes you instantiate with
/// your own DI and dispose explicitly.
library;

export 'src/audio/audio.dart';
export 'src/backend/gravix_token_builder.dart';
export 'src/backend/gravix_token_provider.dart';
export 'src/connect/gravix_analytics.dart';
// 0.15.0: the URL-free join's switches (GravixAutoRegion) and the shared time-zone table
export 'src/connect/gravix_auto_region.dart'
    show
        GravixAutoRegion,
        GravixDeviceTimeZone,
        gravixDeviceTimeZoneName,
        gravixIsAutoRegionHint,
        gravixTimeZoneRegionOrder,
        kGravixTimeZoneRegionOrder;
export 'src/connect/gravix_connection_report.dart';
export 'src/connect/gravix_init_measure.dart' hide gravixClearRegionMeasurement, gravixResetDefaultRegionListStore;
export 'src/connect/gravix_fast_join.dart';
export 'src/connect/gravix_viewer_fast_start.dart';
export 'src/connect/gravix_join_phases.dart';
export 'src/connect/gravix_join_timeline.dart';
export 'src/connect/gravix_join_timeline_log.dart';
export 'src/connect/gravix_prewarm.dart';
export 'src/connect/gravix_region_cache.dart';
export 'src/connect/gravix_region_join_wait.dart';
export 'src/connect/gravix_region_media.dart' hide gravixClearRegionMedia;
export 'src/connect/gravix_region_probe_client.dart';
export 'src/connect/gravix_region_sampler_isolate.dart' show GravixRegionMeasureIsolate;
export 'src/connect/gravix_region_prober.dart';
export 'src/connect/gravix_region_report.dart';
export 'src/connect/gravix_region_selection.dart';
export 'src/connect/gravix_region_shortlist.dart';
export 'src/connect/gravix_standby.dart';
export 'src/connect/gravix_signal_isolate.dart';
export 'src/connect/gravix_restart_strategy.dart';
export 'src/beauty/default_gravix_beauty_filter.dart';
export 'src/beauty/gravix_beauty_filter.dart';
export 'src/beauty/gravix_video_effect.dart' hide GravixVideoEffectBinding, GravixVideoEffectChain, GravixParamsMemory;
export 'src/beauty/gravix_beauty_effect.dart';
export 'package:gravix_effects_webrtc/gravix_effects_webrtc.dart'
    show
        GravixCamera,
        GravixPreview,
        GravixLook,
        GravixLooks,
        GravixLens,
        GravixEffects,
        GravixPackAvailability,
        GravixPackState;
export 'src/join/gravix_join.dart';
export 'src/join/gravix_join_event.dart';
export 'src/join/gravix_join_hooks.dart';
export 'src/join/gravix_join_log.dart';
export 'src/join/gravix_join_url.dart';
export 'src/join/gravix_prejoin.dart';
export 'src/join/gravix_rejoin_policy.dart';
export 'src/join/gravix_room_refused.dart';
export 'src/join/gravix_standby_pool.dart';
export 'src/large_room/large_room.dart';
export 'src/music/gravix_music_controller.dart';
export 'src/music/gravix_music_channel.dart' show kGravixMusicChannel;
export 'src/music/gravix_room_music.dart';
export 'src/noise/noise.dart';
export 'src/voice_fx/gravix_voice_effects.dart';
export 'src/rtc_core/src/audio/gravix_audio_scenario.dart';
export 'src/room/gravix_audio_first.dart';
export 'src/room/gravix_effective_quality.dart';
export 'src/room/gravix_data_saver.dart' show GravixDataSaverEvent, GravixDataSaverEventKind;
export 'src/gravix_log.dart';
export 'src/room/gravix_diagnostics.dart';
export 'src/room/gravix_ping.dart';
export 'src/room/gravix_red_mode.dart';
export 'src/room/gravix_singer_mode.dart' show GravixSingerCaptureSource, GravixSingerOptions, GravixSingerModeState;
export 'src/room/gravix_room_service.dart';
export 'src/rtc_core/gravix_client.dart';
// 0.15.0: the stuck remote video refresh's switches
export 'src/rtc_core/src/core/gravix_receive_watch.dart' show GravixStuckVideoRefresh;
export 'src/rtc_core/src/core/gravix_video_encoding.dart' show GravixVideoEncoding;
export 'src/rtc_core/src/support/websocket/standby_types.dart'
    show GravixStandbyState, kGravixStandbyJoinWait, kGravixStandbyLowRttUpgradeFloorDefault;

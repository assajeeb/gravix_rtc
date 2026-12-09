# gravix_rtc

Real-time video and audio rooms for Flutter on **Gravix Cloud**, Gravity
Compile's white-label RTC platform. One package, one import: the RTC client is
vendored in-tree, with an app-facing room service on top.

## Install

```sh
flutter pub add gravix_rtc
```

Platforms: **Android** and **iOS**. Room music is complete on Android; on iOS it
plays (mic volume and ducking are Android-only) and is not yet verified on a device.

## Features

- **`GravixRoomService`** — the one-stop room/call controller: connect /
  disconnect / reconnect-with-token, mic & camera, remote mute, active speakers,
  camera-facing sync, audio-session and interruption handling, and an automatic
  data-saver for hosts on weak uplinks. Observables are `ValueNotifier`s.
- **Tokens without a secret on the device** — `GravixTokenProvider`: a ready
  token, a callback, or the URL of *your* backend; cached (expiry-aware) and
  timed out. See `doc/MIGRATION_TOKEN_PROVIDER.md`.
- **Automatic region** (0.15.0) — a join needs only the token: the SDK picks the
  nearest region (its measurement, the server's ranking for this device, else the
  device time zone) and moves on to another region when one refuses (a draining
  node, a dead path). No server url in your app. See [Regions](#regions).
- **Reconnect policy** — `GravixRoomService(reconnectPolicy: …)` /
  `RoomOptions(reconnectPolicy: …)`: your own back-off and give-up rule
  (`DefaultReconnectPolicy` is the SDK table).
- **Join retry** (0.4.13) — a join whose peer connection did not connect is
  joined again, up to 2 times (`ConnectOptions(joinRetries: …)`, on
  `GravixRoomService(connectOptions: …)` or `room.connect`); never on a refusal
  (token, room full) or after a leave. `isJoining`, `joinRetry` / `onJoinRetry` (`RoomJoinRetryEvent`) for the
  UI. `joinRetries: 0` is the single attempt of 0.4.12.
- **Recovery** (0.4.15) — `RoomOptions(recovery: GravixRecoveryOptions(...))` /
  `GravixRoomService(recovery: ...)`: nearest-region failover, a resume that does
  not wait on an idle publisher, early stall detection, a no-video backstop,
  participants kept across a rejoin. `room.connectedUrl` / `connectedRegion` /
  `RoomConnectedUrlChangedEvent` say where the session really is. See
  [Recovery after a network drop](#recovery-after-a-network-drop).
- **Join diagnostics** — `lastConnectionReport`, split region / first-audio
  reports, and an opt-in step-by-step join timeline
  (`connect(joinTimeline: …)`, `doc/JOIN_TIMELINE.md`).
- **Join analytics (opt-in)** — `GravixRoomService(analytics:
  GravixAnalytics(url: …))` or `connect(analyticsUrl: …)` uploads one report
  per join to a Gravix analytics collector; fire-and-forget, never delays or
  fails a join.
- **Beauty effects** (0.6.0, Android) — `GravixBeautyEffect`: looks, face
  reshape, makeup, stickers and 3D effects on the camera, built in. Removable
  (~13 MB); third-party beauty SDKs plug into the same hook. See
  [Video effects](#video-effects).
- **Fast join** (0.4.19) — `GravixJoin`: `warm()` a room on screen (token +
  the server's pre-connect), `prepare()` at the tap (the connect starts now),
  `attach()` from the room screen (the same connect), `switchTo()` from room to
  room (never two sessions), with the "app left before the room opened" and
  "screen never shown" cases handled. For apps that drive `Room` directly. See
  [Fast join](#fast-join) and `doc/FAST_JOIN.md`.
- **Prewarm** — `prewarm()` fetches the token, picks the region and warms DNS/TLS
  and the audio session while the room list is on screen.
- **Audio** — opt-in v2 routing (`GravixAudioRouting.v2`), audio-first mode for
  2G/EDGE (`GravixAudioFirst`), room music mixed into the mic (`GravixRoomMusic`,
  Android and iOS; see [Music mixer](#music-mixer)).
- **Large rooms** — `GravixRoomView`, `GravixAudioOnlyFallback`,
  `GravixPublishPresets`.
- The deprecated key+secret client (`GravixCloudBackend`, which posts the API
  secret from the device) is **not part of gravix_rtc**; use
  `GravixTokenProvider` — see `doc/MIGRATION_TOKEN_PROVIDER.md`.

## Quick start

Full guides: [Gravix Cloud docs](https://www.gravixcloud.com/docs) ·
[Live streaming quick start](https://www.gravixcloud.com/docs/live-streaming).

1. Add the package: `flutter pub add gravix_rtc`.
2. Your server mints the join token (the API secret stays on your server). The
   SDK POSTs `{room, identity, name, can_publish}` as JSON to your token
   endpoint, which answers `{token}`.
3. Connect with the token: `GravixTokenProvider.endpoint` +
   `GravixRoomService.connectWithTokenProvider` do the request and the connect.
   The SDK picks the region.

```dart
import 'package:gravix_rtc/gravix_rtc.dart';

final room = GravixRoomService();
final tokens = GravixTokenProvider.endpoint(
  Uri.parse('https://api.example.com/rtc/token'), // your server
  headers: {'Authorization': 'Bearer $session'},
);

final ok = await room.connectWithTokenProvider(
  tokenProvider: tokens,
  request: GravixTokenRequest(
    room: roomId,
    identity: uid,
    name: name,
    canPublish: isHost,
  ),
  publishMic: isHost,
  enableVideo: isVideoRoom,
);
if (!ok) return;

room.activeSpeakers.addListener(() { /* seat glow */ });
room.onRemoteVideoTrack = (uid, track) { /* VideoTrackRenderer(track) */ };

// Leave / tear down.
await room.disconnect();
await room.dispose();
```

**Signing tokens on the device (no token request per join).** `GravixTokenProvider.local`
signs each token in the app with your App Certificate (the same token the npm
`gravix-rtc-token` package makes): no round trip to your server on any join. The
certificate is then on the device, so anyone who extracts it can sign tokens for any
user, room and grant of your app until you rotate it in the console. Deliver it only to
signed-in users from your own server, and never commit it to source control.

```dart
final tokens = GravixTokenProvider.local(
  appId: config.appId,
  appCertificate: config.appCertificate, // from your server, after sign-in
);
```

`GravixTokenBuilder.create(appId, appCertificate, GravixTokenOptions(...))` signs one
token directly.

A token you already hold works too: `room.connect(token: token)` (on a raw `Room`:
`room.connectToken(token)`).

## Regions

The SDK chooses the region; the app passes no url.

- **Pick.** A fresh measurement of the regions (the SDK starts it by itself and
  refreshes it in the background), else the warm home region, else the server's
  `est_rtt_ms`, else the nearest region in the directory our server ranked for this
  device (kept on the device; reused up to 48 h in the same time zone), else the
  built-in region list ranked by the device time zone (Dhaka -> dac1, India -> blr1,
  Gulf -> doh1, Europe / Africa -> fra1, Americas -> nyc1, South-East Asia -> sgp1).
  A video join never lands on an audio-only region.
- **Failover.** A join that fails with a draining server's HTTP 500/503, a closed
  socket, DNS or a timeout tries the next region. A refused token (401/403), a room
  that does not exist (404) or your own `disconnect()` stops the join; another 4xx
  (400, 429) allows one more region. At most 3 regions per join; a new one starts only
  within 15 s. Each dial keeps the slow-network bounds (hedged, up to 30 s / 45 s) until
  a region timed out; regions after a timeout get 5 s. A draining server's suggested
  region is tried next. A region whose server answered 5xx is not the first pick for
  the next 60 s. A reconnect during the call fails over the same way, and a server that
  drains (`MIGRATION`) moves the call to another region by itself and does not go back to
  the draining region until a reconnect lands elsewhere. Log lines:
  `[GravixRegion] failover from=dac1 cause=http-500 -> blr1`, `restartFailover`,
  `drainMove`, `drainFailover`.
- **Frozen or black remote video** recovers without a rejoin: a keyframe request, then
  a resubscribe; at most 3 times per track (now, after 30 s, after 2 more minutes),
  then it waits until something changes: 30 s of steady video, the server resuming a stream
  it paused for 5 s or more, a mute, a new track, the app back in the foreground
  (`[GravixVideo]` log lines). Off: `GravixStuckVideoRefresh.enabled = false`.
- **Older apps.** A url passed to `connect` still works but is deprecated. A Gravix url
  (`*.gravixcloud.com`) is only a hint, tried last. Any other url (your own server,
  a test fleet, localhost) is dialled exactly as given. A token server may still send
  `url` and `region_urls`; neither is needed.
- **Rollback.** One call at app start, before the first join:
  `GravixAutoRegion.rollbackTo0140()`. It turns every 0.15.0 switch off (auto region,
  failover, time-zone pick, retry hint, drain move, reconnect ladder, video watcher, even
  H.264 layers on Android), so
  the SDK behaves as 0.14.0. A join with no url still dials the SDK's start region (0.14.0
  needed a url).

Optional, once at app start: `gravixEnsureRegionMeasurement()` starts the measurement
early, so the first join does not wait for it.

Since 0.9.0, a join made while that measurement is still running (or with only a stale or
failed answer) waits for it, at most 800 ms (`kGravixJoinMeasureWait`; `regionWait:` on
`GravixJoin` / `GravixRoomService`, `Duration.zero` = no wait). Still nothing measured, a
viewer whose token names the room's home region goes by the console's `est_rtt_ms`: the home
region when it is within max(25 ms, 30 %) of the best estimate, else that region. Without a
measurement started by the app nothing waits, as before.

A listener (nothing published) who joined a clearly slower region than the one the measurement
then holds for its network moves once, mid-call, by a full reconnect (a second or two of silence):
the gain must be at least max(50 ms, 30 %), the region must take the session's media, and a
home region within the home margin keeps the viewer there. Publishers never move this way.
`GravixRecoveryOptions(latencyRegionMove: false)` turns it off. Log lines:
`[GravixRegion] pick join ...` and `[GravixRegion] latencyMove ...`.

### Fast join

For an app that drives the core `Room` (0.4.19, opt-in):

```dart
final join = GravixJoin(
  tokenProvider: GravixTokenProvider.callback(myTokenCall, reuse: GravixTokenReuse.fastJoin),
);
final request = GravixTokenRequest(room: roomId, identity: uid);

join.warm(request, role: GravixStandbyRole.visible, rank: i); // a room on screen
join.prepare(request, createRoom: () => Room(roomOptions: myOptions)); // the tap
final room = await join.attach(request); // the room screen: the same connect
join.switchTo(nextRequest); // from room to room
await join.leave(); // the real exit
```

A join is abandoned (its room left) when the app goes to the background before
the room screen took it, or before that screen was ever shown, and after 20 s
without a screen. Details and the per-piece APIs: `doc/FAST_JOIN.md`.

## Audio-only regions

Some regions carry audio only. You don't need to do anything for this:

- A join goes to the fastest region, without any extra request, so joins are not slower.
- If the room has video, at join or later, the session moves once to the nearest region that
  carries video. Remote participants return after the reconnect, and a mic or camera you asked for
  during the move is published on the new region.
- When the video ends the session stays where it is. Rejoining a room with no video goes to the
  fastest region again; rejoining one that still had video when you left, within 10 minutes, goes
  straight to a region that carries video.

If you already know the room type, declaring it skips that first landing and its reconnect:

```dart
media: GravixRoomMedia.video, // never lands on an audio-only region
media: GravixRoomMedia.audio, // a voice room with no video at all
```

Declaring only decides where the join lands first. A session declared `audio` still moves once
if video appears.

Turning on the camera or a screen share on an audio-only region moves the session first, then
publishes, and the call returns once the camera is up. It fails at once with `media_not_allowed`
if no region with video can take the session. All of this needs a region list that carries `media`
(the console's `/v1/regions`): a list without it means no moves.

A video room's first viewer on an audio-only region has picture slightly later because of the
move. Set `gravixMediaAutoDetect = false` before the first join to treat every undeclared room
as video instead.

## Video effects

### Built-in beauty effects (Android)

```dart
final room = GravixRoomService(videoEffect: GravixBeautyEffect(licenseToken: effectsToken));
await room.setVideoEffectParams({'look': 'glow'});                  // a built-in look
await room.setVideoEffectParams({'lookBytes': gfxBytes});           // a Gravix Studio .gfx
await room.setVideoEffectParams({'reshape': {'faceSlim': 0.3}});    // tone / region / reshape
```

The effect opens the camera itself and the room publishes its picture as the
camera track; `setCameraEnabled`, `switchCamera` and disconnect work as before.
`effectsToken` comes from your server (the Gravix console issues it for App IDs
with effects enabled); without a valid token the effects run with a watermark.
For the preview widget and overlays use
`(room.videoEffect as GravixBeautyEffect).camera` with `GravixPreview`. On iOS
and web the room uses its normal camera.

- **Params add up.** Each `setVideoEffectParams` call changes only what it names:
  a look replaces the look, and `tone` / `region` / `reshape` values merge by name
  (`null` removes one). After a camera off/on or a rejoin, the effect brings back
  the whole result, look first (0.12.3; `GravixBeautyEffect(mergeParams: false)` is
  the rollback). LUTs and overlays set on `.camera` directly are not brought back.
- **On/off.** `setVideoEffectEnabled(false)` is an instant bypass: the plain picture
  at once, and on again within about one frame. The effect engine keeps running, so
  off saves no CPU. `videoEffectActive` is false while off; `videoEffectAttached`
  stays true (use it for an on/off control). To free the engine when beauty stays
  off, pass `GravixRoomService(videoEffectIdleRelease: Duration(seconds: 30))`
  (opt-in). After that long off, the room switches to the normal camera, and on
  again switches back. Each switch republishes the camera (a short gap for viewers).
- **Frame rate.** In a room the camera runs at 24 fps. `GravixBeautyEffect(fps:)`
  applies only to a camera opened without a frame rate.
- **Flip.** `switchCameraWithResult()` says whether the flip happened
  (`GravixCameraSwitchStatus.noCamera` on a phone with no camera on the other
  side). `switchCamera()` stays fire-and-forget.

#### Removing them (about 13 MB)

An app that does not use beauty effects can strip the native SDK, in
`android/app/build.gradle.kts`:

```kotlin
configurations.all {
    exclude(group = "com.gravix", module = "gravix-effects")
    exclude(group = "com.google.mediapipe", module = "tasks-vision")
    exclude(group = "com.google.ai.edge.litert", module = "litert")
}
```

and in the app's R8 rules (`android/app/proguard-rules.pro`):

```
-dontwarn com.gravix.effects.**
-dontwarn com.google.mediapipe.**
```

Do not pass a `GravixBeautyEffect` then; if one is passed anyway,
`canOwnCamera()` finds the SDK missing and the room opens its normal camera.

#### Smaller app: download the face-tracking pack on first use (0.7.3)

By default the effects pack (face models, LiteRT, MediaPipe) is built into the
app and nothing needs to change. To ship a smaller Android app, add one line to
`android/gradle.properties`:

```properties
gravixEffectsPack=models
```

The app keeps the small LiteRT library and downloads only the face models
(about 5 MB) when needed, which is fine on Google Play. Do not use
`gravixEffectsPack=false` for Play Store apps: it also leaves the native library
out, and a Play install then cannot load it, so beauty effects stay off.

Download the pack when the user opens beauty:

```dart
if (!(await GravixEffects.availability()).isReady) {
  await GravixEffects.download(onProgress: (p) => print('pack $p'));
}
```

`GravixEffects` also has `cancelDownload()`, `remove()` and
`availabilityChanges`; the state is a `GravixPackState` (`notInstalled`,
`downloading`, `ready`, `failed`). Until the pack is ready the camera, preview,
streaming and licence work as usual and only the face effects are off.

### Third-party effects (Banuba, Tencent, FaceUnity …)

`GravixVideoEffect` is the contract an effect package implements. The service
calls `attach(target)` when the camera track starts (and after a flip),
`detach()` when it stops, and replays the app's `setVideoEffectEnabled` /
`setVideoEffectParams` after every attach (the LAST params map: an effect whose
maps are partial updates keeps its own merged copy). `attach` must return `true`
only when frames really go through the effect. `room.videoEffectAttached`
reports it, and `room.videoEffectActive` is that AND enabled.

Natively, an effect registers a frame processor on flutter_webrtc's local track,
looked up by `target.trackId`:

- Android: `FlutterWebRTCPlugin.sharedSingleton.getLocalTrack(trackId)` →
  `LocalVideoTrack.addProcessor(ExternalVideoFrameProcessing)`.
- iOS: `FlutterWebRTCPlugin.sharedSingleton.localTracks[trackId]` →
  `-[LocalVideoTrack addProcessing:]` with an `ExternalVideoProcessingDelegate`.

Several effects: `GravixRoomService(videoEffects: [a, b])` attaches them in
order. A frame processor runs on the SDK's own camera; it does not stack on
`GravixBeautyEffect`'s camera (that picture is not a flutter_webrtc capturer
track), so with both, the processor reports itself not attached. To own the
camera like the built-in effect, implement `GravixCameraEffect`.

The full contract is in the `GravixVideoEffect` API docs. The old
`beauty:` / `GravixBeautyFilter` / `DefaultGravixBeautyFilter` still work and are
deprecated (removal no earlier than 2027-09).

## Network ping, diagnostics and log level

0.14.0. All three work with no server address in your app.

### Network ping

`GravixRoomService.ping` is a `ValueListenable<int?>`: the round trip of the live
media path in ms (`null` before the first measurement). It measures every 2 s,
and only while something listens to it and the room is connected.

```dart
GravixPingChip(ping: roomService.ping) // "42 ms", green / yellow / red
```

`GravixPingChip` takes `ping` and optional `thresholds` (`GravixPingThresholds`,
good below 100 ms, fair below 250 ms), `goodColor`, `fairColor`, `poorColor`,
`unknownColor`, `textStyle`, `decoration`, `padding`, `placeholder` (default
`'-- ms'`) and `builder` to draw your own chip.

### Diagnostics

`GravixRoomService.diagnostics` is a `ValueListenable` of a snapshot of what the
call really does. It samples every 2 s while listened to and connected.
`sample()` takes one on demand, `reportError(message)` adds an app-side error
(redacted), and `toJsonString()` returns the last snapshot as JSON for a bug report.

```dart
GravixDiagnosticsOverlay(
  diagnostics: roomService.diagnostics,
  maxHeight: 260,
  enabledInRelease: false, // default: renders nothing in a release build
)
```

A snapshot holds the round trip, transport and uplink estimate; the camera and
beauty fps; for each sent layer size, fps, kbps, hardware or software encoder,
loss, NACK, PLI and quality-limit reason; for each received video fps, loss,
freezes and dropped frames; for received audio loss, concealed share and jitter;
the recent errors; and plain-language warnings. Received video warns when it
froze since the last check or when 10% or more of its frames were dropped before
display. No server address, IP or host name is included, and errors are redacted.

### SDK log level

```dart
GravixLog.level = GravixLogLevel.debug; // once, at app start
// or
GravixRoomService(logLevel: GravixLogLevel.debug)
```

Levels: `off`, `error`, `warn`, `info`, `debug`. The default is `off` in a release
build (the SDK writes nothing to the device log) and `info` in debug and profile
builds.

The native Android and iOS logs follow the same level and stay off until Dart sets it
(so native lines before Dart's first log check are dropped, even in debug). The only
line that is not gated is the opt-in join-timeline log (`logJoinTimelines`).

### Camera guard

While a camera effect (for example `GravixBeautyEffect`) owns the camera, a second
camera open makes Android evict it and the live video stops for about a second. So
camera opens through the SDK are refused with `GravixCameraGuardException` and added
to `diagnostics` errors; use `GravixRoomService.setCameraEnabled` / `switchCamera`
instead. `GravixCameraGuard.enabled = false` turns the guard off.

An app that calls flutter_webrtc's `getUserMedia` itself cannot be intercepted, so it
should check before opening a camera:

```dart
if (GravixCameraGuard.effectCameraOpen) return; // or GravixCameraGuard.blocks(constraints)
```

## Architecture

```
lib/
  gravix_rtc.dart          # the single public import
  src/
    rtc_core/              # vendored RTC client (in-tree, not a pub dependency)
    room/                  # GravixRoomService, audio-first
    connect/               # region measurement/probe, reports, timeline, analytics
    backend/               # token provider
    beauty/                # GravixVideoEffect hook (+ deprecated beauty filter)
    audio/ music/ large_room/
android/, ios/             # native plugins (music mixer, fast-connect channel)
proto/                     # .proto sources for the regenerated protobuf
doc/                       # integration guides
```

The protobuf package is renamed to `gravixcloud` before regeneration; see
`proto/`.

## Native platform setup

The package ships a native plugin on both platforms (`gravix_client`,
`com.gravitycompile.gravix_rtc/music`). Nothing to register by hand; the sections below are
what the **app** has to declare.

### Audio routing: speaker, earpiece, Bluetooth

The SDK owns the platform audio session on both platforms (flutter_webrtc's own
session management is switched off when the plugin registers).

```dart
// Prefer the loudspeaker (a connected headset still wins unless force: true).
await AudioManager.instance.setSpeakerOutputPreferred(true);
await AudioManager.instance.setSpeakerOutputPreferred(false); // earpiece / receiver

// Or name the device explicitly with the v2 routing stack; returns false when
// the phone cannot do it (e.g. no earpiece, or a wired headset on iOS).
GravixAudioRouting.v2 = true; // before connect()
final ok = await GravixAudioRouting.setAudioOutput(GravixAudioOutput.earpiece);
```

- **Android**: audio mode `MODE_IN_COMMUNICATION` + audio focus while in a room;
  routing through `AudioManager.setCommunicationDevice` on API 31+ and
  `setSpeakerphoneOn`/Bluetooth SCO below. Bluetooth headsets take priority
  over the speaker unless forced. The plugin manifest adds
  `MODIFY_AUDIO_SETTINGS`; the app must declare and request
  `BLUETOOTH_CONNECT` (API 31+) or Bluetooth headsets are not detected.
- **iOS**: `AVAudioSession` `playAndRecord` with `voiceChat` (receiver) or
  `videoChat` (speaker), `allowBluetooth`/`allowBluetoothA2DP`/`allowAirPlay`,
  applied when the WebRTC audio engine starts and released when it stops. An
  explicit speaker uses `overrideOutputAudioPort(.speaker)` (re-applied after
  route changes); an explicit earpiece switches to `voiceChat` and the
  receiver. iOS cannot force the receiver over a wired headset, so that
  request returns false.

A 3.5 mm headset plugged in mid-call stays the output on Android, including API 31+
(0.14.0; no app change).

#### One API for the speaker and the routes (0.4.15)

```dart
await GravixAudioDevice.setEnableSpeakerphone(true);  // loudspeaker, even with a headset
await GravixAudioDevice.setEnableSpeakerphone(false); // headset if connected, else the earpiece
final info = await GravixAudioDevice.getAudioRoutes(); // info.available, info.current
await GravixAudioDevice.setAudioRoute(GravixAudioRoute.bluetooth);
await GravixAudioDevice.clearAudioRoute();             // back to automatic
GravixAudioDevice.onAudioRouteChanged.listen((r) => showRoute(r.current));
```

Routes: `speaker`, `earpiece`, `wiredHeadset`, `bluetooth`, `usb`. An explicit
route stays until it is changed or cleared, or until its device goes away (a
Bluetooth selection ends when the headset disconnects). On Android it wins
over `setSpeakerOutputPreferred` while it is set. The older calls above keep
working.

**Android media mode.** An app that initializes WebRTC with
`AndroidAudioConfiguration.media` (MODE_NORMAL / USAGE_MEDIA, e.g. for
recordable room audio) gets its output routed by Android itself: speaker,
wired, or Bluetooth A2DP. There the earpiece and a loudspeaker forced over a
headset are not reachable, and `setAudioRoute` answers false
(`reason: mediaMode`). `getAudioRoutes` still reports where media plays.

#### Microphone state (0.4.15)

```dart
GravixAudioDevice.micStateChanges.listen((e) {
  switch (e.state) {
    case GravixMicState.interrupted:          // a call, another app, a stopped recorder
    case GravixMicState.blockedInBackground:  // Android: no microphone service type
      showBanner('Microphone paused (${e.reason.name})');
    case GravixMicState.active:
    case GravixMicState.idle:
      hideBanner();
  }
});
```

- **Android:** the SDK watches its own recording (silenced by the system or
  not running), the audio mode (a cellular call) and the session's audio focus
  (VoIP apps take it first). **iOS:** `AVAudioSession` interruptions.
- When an interruption ends, the SDK re-applies the audio session and route
  (the other call changed them) and, if the recorder did not come back by
  itself within ~1.5 s, restarts the capture (at most once per 10 s). Turn
  this off with
  `GravixAudioDevice.options = const GravixAudioDeviceOptions(recoverMicAfterInterruption: false)`;
  the state is still reported.
- `GravixAudioDeviceOptions(silentCaptureDetection: true)` (off by default)
  also reports a capture that runs but delivers digital silence for >= 3 s
  (`reason: silentCapture`; a real microphone always has a noise floor) and
  restarts it once per 30 s at most.
- `GravixAudioDeviceOptions(micStateMonitoring: false)` turns the whole
  monitor off (0.4.14 behaviour: no state events, no recovery, no chatroom).
- iOS: the session is re-activated only when WebRTC did not do it within
  ~1 s, and never while CallKit owns activation
  (`AudioSessionManagementMode.externalCallSystem`).

#### Bluetooth headsets (Android, media mode) (0.4.15)

In media mode a Bluetooth headset is an output only (A2DP): its microphone
needs the call profile (HFP/SCO), which Android opens only in communication
mode. So the phone's own microphone records, which for a phone in a pocket
reads as "the microphone does not work".

`GravixAudioDeviceOptions(bluetoothChatroom: true)` (off by default) switches
per microphone state, as other voice-room engines do:

- microphone published and unmuted + a Bluetooth headset connected →
  `MODE_IN_COMMUNICATION`, the headset selected as the communication device
  (SCO), and WebRTC's recorder pointed at the headset microphone;
- microphone off, a listener, or no headset → back to the configured media
  mode and A2DP.

Connecting or disconnecting the headset mid-room re-applies the decision.

Limits, and why: WebRTC fixes the playout audio attributes (USAGE_MEDIA) when
its audio device module is created, once per process, and the SDK cannot
rebuild it under a live room. While the microphone is on, the room therefore
plays through the headset's call channel (SCO: mono, 8/16 kHz, "phone call"
sound) in communication mode, and goes back to A2DP sound when the
microphone turns off. Apps that run the communication configuration need
none of this: their headset microphone already works.

#### Android app freezers (Transsion: Infinix, Tecno, itel) (0.4.15)

Some OEM systems freeze background apps despite a foreground service. On an
Infinix (Android 15) the "Hiber" freezer froze a silent background listener a
few seconds after Home, released its wake lock and closed its sockets; it
dropped from the room ~45 s later. Hiber leaves an app alone while it plays or
records audio.

```dart
GravixAudioDevice.options = const GravixAudioDeviceOptions(
  backgroundKeepAlive: GravixBackgroundKeepAlive.transsionOnly, // or .on; default .off
  detectProcessFreeze: true,                                    // default false
);
GravixAudioDevice.processFreezes.listen((e) => log('frozen ${e.frozenFor}'));
if (await GravixAudioDevice.isAggressiveFreezer()) showBackgroundSettingsHint();
```

- The keep-alive plays silence only while the app is in the background in a
  room and nothing else plays (no subscribed remote audio). It requests no
  audio focus and changes no route.
- `isAggressiveFreezer()` only detects; ask the user to allow "background
  running" / auto-start for your app in the phone's own settings (Phone
  Master). The SDK does not request a battery-optimization exemption.

#### Other apps' audio (Android, media mode) (0.4.15)

In the media configuration (`AndroidAudioConfiguration.media`,
`bypassVoiceProcessing` on the WebRTC initialize: MIC capture source, software
echo cancellation) the echo canceller removes only what WebRTC itself plays:
its reference is the room's playout. Another app's audio played on the
loudspeaker (YouTube, a game, music) reaches the microphone through the air
and is not in that reference, so the room hears it. The communication
configuration (VOICE_COMMUNICATION source, the phone's own voice processing)
is a different trade-off that the app picks at initialize.

`GravixAudioDeviceOptions(otherAppAudio: ...)` (Android, off by default)
watches other apps' playback while a room is connected (Android's playback
activity, API 26+, no permission and no audio content; reported after ~1 s of
continuous playback, cleared after ~2 s without):

```dart
GravixAudioDevice.options = const GravixAudioDeviceOptions(
  otherAppAudio: GravixOtherAppAudioMode.detect,
);
GravixAudioDevice.otherAppAudioPlayingChanged.listen((playing) {
  if (playing) showBanner('Audio from another app can be heard in the room');
});
```

| Mode | While another app plays and the microphone is on |
|---|---|
| `off` (default) | nothing is watched (the earlier behaviour) |
| `detect` | report only (`otherAppAudioPlaying`, `otherAppAudioPlayingChanged`) |
| `platformEffects` | the phone's echo canceller + noise suppressor attached to the running capture |
| `voiceCommunicationCapture` | the capture re-opened with the VOICE_COMMUNICATION source (+ the effects); back to the original source afterwards. Each switch restarts the recorder |
| `muteMicInBackground` | the microphone muted in the engine while our app is in the background (the user's own mute is kept apart) |

What each one achieves depends on the phone (whether its echo canceller hears
other apps' output). A headset-routed player (API 31+) does not count, nor
does the SDK's own silent keep-alive (`backgroundKeepAlive`).

Measured 2026-10-10 (media profile = Pakhi's settings; other app's music on
the loudspeaker; level at the far side relative to the user's own voice):

| | Infinix X6728 (Android 15) | Xiaomi 2201117TG (Android 13) |
|---|---|---|
| `off` (media profile) | +5 to +6 dB (YouTube at max: +2.4 dB) | 0 dB |
| `platformEffects` | removed (< -53 dB; YouTube -48 to -64 dB) | not removed (-1 to -3 dB) |
| `voiceCommunicationCapture` | removed (< -36 dB), 0.25-0.3 s capture gap per switch | removed in 2 of 4 runs only; 0.3-2.5 s gap |
| `muteMicInBackground` | removed, the user is muted too | |

Recommended for media-profile apps: `platformEffects` (no capture restart,
removes the leak where the phone's echo canceller hears other apps) plus a
hint on `otherAppAudioPlayingChanged(true)` for phones where it cannot help.
Its cost to the user's voice while the other app plays was 1-2 dB with the
tonal test music; under real, dense music (YouTube) it was not measured and
may be larger (an echo canceller treats the music as echo). The
first 1-3 s of the other app's audio pass before detection. Browsers keep
their audio stream open while a media page is paused and for about 8 s after
the media ends, so the watcher reports them longer than they play;
`muteMicInBackground` therefore also mutes the user for that time.

Also measured (open): in the media profile the echo of the room's OWN
playout came back nearly uncancelled on both phones (Infinix +4 to +5 dB vs
the voice, no processing +9 dB; Xiaomi -2 to -9 dB, no processing -1 dB),
while the communication profile cancelled it (-58 dB). Not investigated yet.

### Noise suppression

On by default (2026-10-21): `RoomOptions.noiseSuppression` and
`GravixRoomService(noiseSuppression:)` default to
`GravixNoiseSuppressionOptions()` (mode `auto`: the device decides standard or
studio, with thermal / battery / kill-switch fallbacks). To keep WebRTC's own
noise suppression (the sound before 2026-10-21), pass
`noiseSuppression: GravixNoiseSuppressionOptions.off`. At runtime:
`GravixNoiseSuppression.instance.setMode(...)`.

Not offered, and why (checked 2026-10-10 against flutter_webrtc 1.6.2 /
libwebrtc 150.7871):

- **Stronger noise suppression** is offered since 2026-10-21 by the SDK's own
  on-device noise suppression (RNNoise, DeepFilterNet3 "studio"), not by
  libwebrtc: see "Noise suppression" below.
- **Other apps' audio as the echo reference (`AudioPlaybackCapture`, API
  29+).** Needs a MediaProjection consent dialog ("start recording or
  casting?") every session and a mediaProjection foreground service; it
  cannot capture apps that opt out (`allowAudioPlaybackCapture=false` or a
  capture policy) and only covers media/game/unknown usages; and the
  captured mix would have to be fed to the echo canceller as a second
  reference, which libwebrtc's Android audio device module does not accept
  without native changes. Not acceptable as a default UX.

#### Echo in Android media mode (0.4.15, experimental)

An app that initializes WebRTC itself with `AndroidAudioConfiguration.media`
and `bypassVoiceProcessing: true` (MIC capture, so other apps can still
record) gets libwebrtc's software echo canceller (AEC3), not the phone's. Its
playout goes through Android's media "deep buffer" output (~200-300 ms
measured). On a phone whose loudspeaker reaches the microphone loudly, AEC3
cancels that path unreliably.

`GravixMediaEcho.apply` changes WebRTC's audio module before the first room
(after `WebRTC.initialize()`, before any `connect`). The default tuning
changes nothing and makes no platform call:

```dart
await rtc.WebRTC.initialize(options: {
  'androidAudioConfiguration': rtc.AndroidAudioConfiguration.media.toMap(),
  'androidUseHardwareAudioProcessing': false,
  'bypassVoiceProcessing': true,
});
await GravixMediaEcho.apply(const GravixMediaEchoTuning(lowLatencyPlayout: true));
```

- `lowLatencyPlayout`: WebRTC's AudioTrack in low-latency mode (a fast
  output track, ~20-30 ms instead of ~200-300 ms). Still USAGE_MEDIA: media
  volume, recordable room audio and media routing are unchanged.
- `captureSource`: `mic` / `voiceCommunication` for WebRTC's recorder.
- `aec3FieldTrials`: libwebrtc field trials for AEC3. They replace the whole
  process-wide field-trial string; set `keepWarpTrial` if the app turned
  WARP on.

Measured on 2026-10-10 (Infinix X6728 Android 15, Xiaomi 2201117TG Android 13,
media volume 10/15, run 1, run 2). The numbers are the room's own playout
coming back, in dB relative to the user's voice; "<" means not detected
(an upper bound set by the room's noise):

| setting | Infinix speech / music | Xiaomi speech / music | user's voice while the far end plays |
|---|---|---|---|
| no processing (reference) | 0, 0 / +4, +4 | -13, <-4 / -10, -11 | - |
| media + MIC + AEC3 (bypass) | <-10, <-16 / <-5, -42 | <-32, <-30 / -44, <-27 | removed (Infinix: fit >= 57 dB, floor-limited; 2nd run not measurable), cut 8-13 dB (Xiaomi) |
| same + `lowLatencyPlayout` | <-35, <-31 / -46, <-29 | <-44, -48 / <-38, -51 | cut 15-24 dB (Infinix), 10-14 dB (Xiaomi) |
| media without bypass (VOICE_COMMUNICATION capture, platform AEC) | <-37, <-55 / <-30, -62 | <-9, <-16 / <-9, <-10 (noisy room) | removed (Infinix: fit 45-52 dB, floor-limited), none measurable (Xiaomi) |
| communication profile (SDK default) | -62, <-19 / -62, -63 | -45, <-28 / <-20, -47 | removed (Infinix: fit 56-60 dB, floor-limited), none measurable (Xiaomi) |

Mono MIC capture (`captureSource: mic` on a non-bypass module) was not
better. The voice column uses a dense far-end probe (the worst case), so
expect smaller cuts with ordinary speech. "Removed" means the voice fell
into the noise floor while the far end played: the half-duplex behaviour of
that echo canceller on that phone. Part of the low-latency gain may come from
a quieter echo path on the fast output: the raw echo level of that path was
not measured.

### Audio scenario: chatRoom (Android)

Gift and entrance effects (SVGA, MP4) usually play outside WebRTC, so WebRTC's echo canceller
never sees them and listeners hear them through the microphone. `GravixAudioScenario.chatRoom`
works like Agora's ChatRoom scenario: call mode, the platform echo canceller (which cancels
everything the phone plays), a 16 kHz voice capture and no AGC. Users can keep talking while an
effect plays; the effect is not sent.

```dart
await GravixRtcClient.initialize(audioScenario: GravixAudioScenario.chatRoom);
// or, when the app calls WebRTC.initialize itself (before anything else):
await WebRTC.initialize(options: {...yourOptions, ...gravixUseAudioScenario(GravixAudioScenario.chatRoom)});
```

Trade-offs (as on Agora ChatRoom): call volume, voice-band capture, other apps cannot record
while the microphone runs, screen recordings do not capture the room. Latched at the first
initialize; Android only.

### Screen recording with room audio (Android)

By default, screen recordings on Android do not capture the room audio. To allow it, pass
`recordableAudio: true` (opt-in, default `false`):

```dart
final service = GravixRoomService(recordableAudio: true /* ...your other options */);
```

Listeners (microphone off) hear the room as media, so recorders with internal audio capture it.
Audio heard while on a seat (microphone live) is not captured, because that uses the voice-call
profile for echo cancellation. Each switch has a short playout gap and moves the volume keys
between call volume and media volume. Room music is not switched to media while it plays.
Do not set `android:allowAudioPlaybackCapture="false"` in your manifest. iOS is unchanged.

### Background audio (iOS)

Keep the call audible with the screen locked or the app in the background.
Runner `Info.plist`:

```xml
<key>UIBackgroundModes</key>
<array>
  <string>audio</string>
  <string>voip</string>   <!-- only if you use CallKit / PushKit -->
</array>
<key>NSMicrophoneUsageDescription</key>
<string>Talk in calls</string>
<key>NSCameraUsageDescription</key>
<string>Video in calls</string>
```

### Android background (foreground service)

On Android 11 and later, an app that is not on screen loses its microphone. About
5 s after the user presses Home, the capture goes silent
(`App op 27 missing, silencing record`) unless a foreground service of type
`microphone` is running. Room music goes silent with it, because the music is
mixed into the microphone. Playback for listeners needs a `mediaPlayback`
service.

The SDK ships that service. It is **off by default**. Turn it on once, before
the first connect:

```dart
GravixForegroundService.defaults = const GravixForegroundServiceOptions(
  enabled: true,
  notificationTitle: 'Live room',
  notificationText: 'Tap to return',
  showLeaveAction: true, // adds a "Leave" button to the notification
);
GravixForegroundService.leaveRequests.listen((_) => leaveTheRoom());
```

From then on:

- `Room.connect` (and `GravixRoomService.connect`) starts the service as
  `mediaPlayback` + `microphone`, for every role (0.4.15; the `microphone`
  type only when `RECORD_AUDIO` is granted). Android 14 refuses to add the
  `microphone` type while the app is in the background, so a listener who left
  the screen and then took a seat used to lose the microphone ~5 s later.
  `claimMicrophoneAtStart: false` restores the old start (`mediaPlayback`
  only, `microphone` added on the first microphone publish).
- A `microphone` type that is missing (the permission came later) is claimed
  again on every return to the foreground.
- The `microphone` type records nothing by itself and shows no microphone
  indicator; only an actual capture does.
- Publishing the camera adds `camera`, only with `includeCamera: true`.
- When the room disconnects or is disposed, the service stops.

You can also control it per room or by hand:

- one room: `RoomOptions(foregroundService: ...)` or
  `GravixRoomService.connect(foregroundService: ...)`;
- by hand: `GravixForegroundService.start(micPublished: ...)`, `update(...)`
  and `stop()`.

`isRunning` and `activeTypes` report the state. On iOS and the web every call
is a no-op (`isSupported` is false). On iOS, the `audio` background mode above
already keeps both directions alive.

Android 14 rules the SDK follows:

- **Start while visible.** Android refuses to start a foreground service from
  the background. The SDK starts it at connect, while the user is in the app.
- **`microphone` needs `RECORD_AUDIO` already granted.** Without it the service
  runs as `mediaPlayback` only, so playback works and the microphone does not
  in the background.
  - Ask for the permission before the user takes a seat.
  - A mic published while the app is in the background gets its `microphone`
    type when the app comes back.
- **`POST_NOTIFICATIONS` (Android 13+) only affects visibility.** Without it the
  service still runs, but the notification is hidden (and so is its Leave
  button). The SDK does not ask for it; request it in your app if you want the
  notification shown.
- **Swiping the app away from Recents stops the service.** It does not restart.

The notification uses channel `gravix_call` with low importance. Its small icon
is the app icon. To use another drawable, add this inside `<application>`:

```xml
<meta-data
  android:name="com.gravitycompile.gravix_rtc.call_notification_icon"
  android:resource="@drawable/ic_call_notification" />
```

The SDK's manifest declares the service, a non-exported receiver for the Leave
action, and these permissions: `FOREGROUND_SERVICE_MICROPHONE`,
`FOREGROUND_SERVICE_MEDIA_PLAYBACK`, `FOREGROUND_SERVICE_CAMERA`, `WAKE_LOCK`
and `POST_NOTIFICATIONS`. They do nothing while the service is disabled.

Google Play asks every app that declares foreground-service types to explain
them in the Play Console. If your app does not use the service, remove the
entries in your app's `AndroidManifest.xml`:

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:tools="http://schemas.android.com/tools">
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE_MICROPHONE" tools:node="remove" />
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE_MEDIA_PLAYBACK" tools:node="remove" />
  <uses-permission android:name="android.permission.FOREGROUND_SERVICE_CAMERA" tools:node="remove" />
  <application>
    <service android:name="com.gravitycompile.gravix_cloud.rtc.GravixCallService" tools:node="remove" />
    <receiver android:name="com.gravitycompile.gravix_cloud.rtc.GravixCallLeaveReceiver" tools:node="remove" />
  </application>
</manifest>
```

If you already run your own foreground service for calls, keep the SDK's
disabled. Two call notifications would confuse users.

### CallKit (iOS): activation and mute

With CallKit the system activates the audio session. Hand activation to it and
gate the audio engine on CallKit's callbacks:

```dart
// Before connecting:
await AudioManager.instance
    .setAudioSessionManagementMode(AudioSessionManagementMode.externalCallSystem);
await AudioManager.instance.setEngineAvailability(AudioEngineAvailability.none);

// CXProviderDelegate.provider(_:didActivate:)  -> from Dart:
await AudioManager.instance.setEngineAvailability(AudioEngineAvailability.defaultAvailability);
// provider(_:didDeactivate:):
await AudioManager.instance.setEngineAvailability(AudioEngineAvailability.none);

// CXSetMutedCallAction -> mute the published microphone:
await room.localParticipant?.setMicrophoneEnabled(!action.isMuted);
// Optional: silent mute without the system mute chime.
await AudioManager.instance.setMicrophoneMuteMode(MicrophoneMuteMode.inputMixer);
```

For a CallKit wake from a killed state (before Flutter runs), gate the engine
from the AppDelegate: `GravixCloudPlugin.setEngineAvailability(isInputAvailable:
false, isOutputAvailable: false)`; the plugin applies it when it registers.

### Screen share

`await room.localParticipant?.setScreenShareEnabled(true);` on both platforms.

- **Android**: the SDK asks for MediaProjection consent, starts the plugin's
  foreground service (type `mediaProjection`, declared in the plugin manifest
  with `FOREGROUND_SERVICE_MEDIA_PROJECTION`) and only then captures, which
  Android 14+ requires. Customise the ongoing notification with
  `AndroidScreenCapture.notificationTitle` / `notificationText`. If your app
  already runs its own foreground service for this, set
  `AndroidScreenCapture.enabled = false`. On Android 13+ request
  `POST_NOTIFICATIONS` if you want the notification visible in the shade.
- **iOS**: needs a Broadcast Upload Extension target and an App Group. A ready
  extension and step-by-step setup are in
  [`ios/BroadcastExtension/`](ios/BroadcastExtension/README.md). Runner
  `Info.plist` needs `RTCAppGroupIdentifier` and `RTCScreenSharingExtension`;
  without the latter `setScreenShareEnabled(true)` throws
  `PlatformException(broadcastExtensionNotConfigured)`.

### Recovery after a network drop

0.4.15 (field event 2026-10-09). Every switch's off value is the 0.4.14
behaviour; `GravixRecoveryOptions.legacy` turns all of them off.

```dart
final room = Room(roomOptions: const RoomOptions(recovery: GravixRecoveryOptions()));
room.events.on<RoomConnectedUrlChangedEvent>((e) => showServer(e.region ?? e.url));
// or read room.connectedUrl / room.connectedRegion
```

| `GravixRecoveryOptions` field | default | what it does |
|---|---|---|
| `measuredRegionFailover` | `true` | region failover dials the regions in the start-up measurement's order (near-only cap max(2 x best, best + 100 ms)); without a fresh measurement, the server's order |
| `retrySameUrlFirst` / `sameUrlRetryDialTimeout` | `true` / 2.5 s | a failed full reconnect retries its url once with a short WebSocket open timeout before another region |
| `publisherRestartRetryAfter` | 2.5 s (`null` = off) | resume: subscriber back, publisher not -> one fresh publisher ICE restart |
| `subscriberSufficientWhenIdle` | `true` | resume: nothing unmuted published -> the subscriber connection is enough |
| `earlyStallDetection` / `stallNoPacketsFor` / `stallMinInterval` | `true` / 2 s / 10 s | subscribed camera and audio silent -> resume at once |
| `noVideoWatchdog` / `noVideoFor` / `noVideoWindow` / `noVideoMinInterval` | `true` / 4 s / 15 s / 60 s | after a resume, a camera decoding nothing -> full rejoin |
| `keepParticipantsOnRejoin` | `true` | a full rejoin keeps the participant objects; only real leaves / joins are reported |
| `republishStoppedTracksMuted` | `true` | a muted track whose capture was stopped is republished muted without a capture |
| `resumePrimaryDeadline` | 3 s (`null` = off) | resume: the primary not back 3 s after the ReconnectResponse -> full rejoin now |
| `leaveAbortsResumeWait` | `true` | resume: a Leave or a closed socket ends the wait for the primary at once |
| `networkWaitProbeInterval` | 2 s (`null` = off) | a reconnect waiting for connectivity re-checks it and probes the server every 2 s |
| `failoverNeedsEvidence` | `true` | leave the session's url only when the region failed (steady device network, the url does not answer, another region does) |
| `rejoinAbsentGrace` | 5 s | a kept participant missing from the rejoin's JoinResponse may reappear (relay) before it is reported gone |
| `boundedSignalConnect` | `true` | (2026-10-11) each step of a signal connect -- the WebSocket dial, the validate request, the failover's region list, the reachability probes -- gives up at its timeout and closes its socket, so a blackholed path does not hold a reconnect until the OS gives up (~30-130 s) |
| `signalDialCap` | 30 s (`null` = off) | (2026-10-11) a fresh join's signal dial may take up to this: a connection not up after `Timeouts.connection` is raced by another one (again every `Timeouts.connection`), the first one up carries the join; a resume keeps `Timeouts.connection` |
| `silentHostFailFast` | `true` | (2026-10-11) after a signal dial that got no connection at all, the next fresh dial to that host is not raced to the cap (it must connect within `Timeouts.connection`; a connection that comes up keeps the cap) and is not followed by `/rtc/validate`: a dead region is left sooner |
| `signalUpgradeWindow` / `signalDialCeiling` | 20 s / 45 s (`null` window = off) | (2026-10-11) once a raced dial's connection is up, its upgrade may take until 20 s after that, never past 45 s from the dial's start, never less than `signalDialCap` |
| `fullReconnectMediaConnect` / `slowPathPeerConnectWait` | `true` / 30 s | (2026-10-11) a full reconnect waits `Timeouts.mediaConnect` for its peer connection; on a measurably slow signal path (setup >= `slowSignalSetup` 5 s or ping RTT >= `slowSignalRtt` 1 s) the wait goes on up to 30 s |
| `resumeSatisfiesPeerFailure` | `true` | (2026-10-11) a peer connection reported Failed (the old ICE session, as the network returns) while a resume runs that then brings both connections back: no full rejoin after the resume (the far side saw a fake leave + join) |
| `resumePeerRestartWait` | 3 s (`Duration.zero` = off) | (2026-10-11) with `resumeSatisfiesPeerFailure`: a connection still restarting when the resume succeeds gets this long to come back before the full rejoin (it failing rejoins at once) |
| `lastGoodRegionList` | `true` | (2026-10-11) the failover's region list is fetched from the url the app connected to -- usually the region that just died; when that fetch fails, the list fetched at connect is used (any age) instead of ending the attempt, and a host that just failed is not asked at all. A 401/403 still ends it; no list at all: as before |
| `latencyRegionMove` | `true` | (0.9.0) a listener (no track published) moves once per session to the region the start-up measurement holds for its network, when it is at least max(50 ms, 30 %) faster than the connected one, takes the session's media, and the room's home region is not within the home margin of it; never during a media move or a reconnect, never after a media move |
| `restartAbortsOnSignalLoss` | `true` | (2026-10-11) a full reconnect whose signal socket closes fails at once instead of waiting 10 s for connections that can no longer be negotiated; such a failure during a network change does not count against the reconnect attempts |
| `uplinkFeedbackStallFor` | 5 s (`Duration.zero` = off) | (2026-10-11) a published, unmuted track that keeps sending with no receiver report from the server for this long (the server's RTCP stuck on a dead path after the connection moved to ICE-TCP) -> a resume |
| `upstreamReconnectFixes` | `true` | upstream 2.13.0/2.13.1 reconnect fixes (Leave{RESUME} resumes, no dropped requests, severed resume retried, negotiation errors reconnect) |
| `startBitrateBySetupTime` | `true` | upstream 2.13.1 connection-level video start bitrate, scaled by setup time |

New: `Room.connectedUrl`, `Room.connectedRegion`, `RoomConnectedUrlChangedEvent`,
`LocalTrackRepublishFailedEvent`, `ClientDisconnectReason.mediaStalled`.

### Audio redundancy (RED)

`connect(red: GravixRedMode.on | off | auto, redLossThresholdPct: 3.0)` sets RED
(RFC 2198 redundant audio) for the published microphone. With RED each packet also
carries the previous frame, so a lost packet is recovered instead of concealed:
speech stays intelligible on a lossy uplink. It roughly doubles the audio upload
(field 2026-09-30: ~125 kbps with RED vs ~50 kbps without at the 64 kbps cap), which
is wasted on a clean uplink and competes with video on a constrained one.

- `on` (default, unchanged): RED from the first packet.
- `off`: plain Opus.
- `auto`: plain Opus until the mic's uplink loss stays at or above
  `redLossThresholdPct` for 20 s (not while the RTT is above 1.5 s: that loss is the
  link's own queue, RED would add to it); then the mic is republished with RED once
  for the rest of the call (listeners see the track leave and come back).

E2EE always turns RED off. Same options and policy as the JS SDK (`red`,
`redLossThresholdPct`).

### Microphone DTX

Opus DTX is ON by default for the published microphone (2026-10-21): during
silence the encoder sends a comfort-noise frame every ~400 ms instead of 50 frames a
second. Measured on an Android phone (64 kbps cap): a silent room drops from
~110 kbps (RED) / ~55 kbps (plain Opus) to 2-10 kbps, a muted mic from ~7 to
~0.2 kbps, speech is unchanged; audible room noise counts as activity for Opus, so
the saving there is small (the SDK's noise suppression keeps pauses quiet). RED roughly
doubles the audio rate (see above). The music mixer turns DTX off while music plays
(Opus can treat quiet music as silence). Opt out with `connect(dtx: false)` (also
`connectWithTokenProvider` / `reconnectWithToken`); the choice is kept across RED
republishes.

### Singer mode (sound cards, live singing)

The voice chain is built for talk. For singers, and for live-stream sound cards
(V8-type cards, a mixer, a line input), it pulls loud and high notes down and drops
some notes: our noise suppression (RNNoise) erases sung fundamentals over ~520 Hz
and much of a backing track, our AGC lowers loud singing by up to 10 dB, and WebRTC's
voice processing and the phone's call path (VOICE_COMMUNICATION) do the same again.
Singer mode is an explicit opt-in, switched on and off at runtime, in the room:

```dart
// e.g. together with the app's karaoke preset
await room.setSingerMode(true); // GravixSingerOptions() defaults
await room.roomMusic.start(source);
...
await room.setSingerMode(false);
```

On: our noise suppression, AGC and pause expander are off (only the limiter near
clip, -1 dBFS, stays); WebRTC's NS, AGC and high-pass are off, and echo cancellation
unless `GravixSingerOptions(echoCancellation: true)`; the phone's platform effects
are off; on Android the recorder records from `captureSource` (`mic` by default;
`voiceRecognition`, `unprocessed`, or `keep`) instead of the call path; the sender
goes to `maxBitrate` (96 kbps mono); Opus DTX is off (`disableDtx`).

- **Mid-room cost:** no audio device module rebuild. Only the DTX change republishes
  the microphone (a ~100-300 ms gap, a new track for the listeners; skip it with
  `disableDtx: false`); the capture source change restarts the Android recorder
  (tens to a few hundred ms). Everything else applies live. It stays on across
  rooms until `setSingerMode(false)`, and room music sessions leave the microphone
  to it while it is on (at the end of singer mode a running session takes it back).
- **Echo:** with echo cancellation off, what the loudspeaker plays reaches the
  microphone and the room hears itself. Singer mode is for headphones or a sound
  card's monitor; on the loudspeaker pass `echoCancellation: true`. The SDK never
  switches singer mode on by itself (not on a wired route either).
- **Not changed:** the capture rate (fixed when WebRTC initialises: the device rate,
  48 kHz on phones, in the standard scenario; `GravixAudioScenario.chatRoom` stays at
  16 kHz, so use the standard scenario for singers) and the audio mode, which stays
  the audio session's (`AudioManager.setAudioSessionOptions` switches it at runtime;
  the playout's usage is fixed when WebRTC initialises, and Bluetooth headsets use the
  communication mode). Media volume + MODE_NORMAL with singer mode is untested.
- **iOS:** WebRTC processing, bitrate and DTX only (no capture source; our chain's
  bypass is Android's).

Without singer mode (all users): a held sung note no longer counts as a pause, so
the pause expander no longer cuts it by 15 dB after ~1 s.

### Music mixer

Room music: a local file is decoded on the phone and mixed into the **published
microphone** (Android: in WebRTC's capture callback; iOS: into the audio engine's
input mixer). One audio stream, no second track, no server bot, no upload.

```dart
final music = GravixRoomMusic(room);   // or roomService.roomMusic
await music.start(GravixMusicSource.file(path));   // .contentUri(uri) / .asset('assets/a.mp3')
await music.pause(); await music.resume(); await music.seek(const Duration(seconds: 30));
await music.setMusicVolume(0.6);       // 0..1
await music.setMicVolume(1.0);         // voice level in the mix (Android)
await music.setDucking(true);          // music dips while the host talks (Android)
await music.setLoop(true);
music.state;                           // ValueListenable<GravixMusicState>: status, position, duration
music.completed.listen((_) => playNext());
await music.stop();
```

- **Needs** a connected room with the microphone published. Errors are
  `GravixMusicException` with a stable `code` (`noMicrophone`, `openFailed`,
  `captureNotReady`, ...); a bad file fails at `start()`, never silently.
- **Mute while music plays (Android):** a voice-only mute. The voice is zeroed in
  the audio device module, the music keeps going out, and the publication stays
  live on the wire (the SFU stops forwarding a track signalled muted): the app
  sees `muted`, **remote participants see the mic as on** while music plays. When
  the music stops the mute becomes a normal one. `start()` while muted plays the
  music with the voice still muted. `GravixMusicOptions(continueWhileMicMuted:
  false)` keeps the old behaviour (a mute silences voice and music). iOS: a mute
  also silences the music.
- **Publish settings:** while music plays the mic sender's maxBitrate is raised to
  `musicMaxBitrate` (96 kbps) through RTP sender parameters (no republish) and
  restored after. RED is left as published (switching it needs a republish, an
  audible gap) and doubles the rate on the wire. A mic published with DTX on is
  republished once with DTX off for the music and back after (DTX treats quiet
  music as silence); nothing happens for the default DTX-off mic.
- **Interruptions (Android):** a phone call (audio mode RINGTONE / IN_CALL) or a
  transient audio-focus loss pauses the music (`state.interrupted`) and resumes it
  after; a user pause is never auto-resumed.
- **Lifecycle:** a room disconnect, `stop()` or `dispose()` releases the decoder
  and the monitor. The music runs on the capture thread, so it keeps playing in
  the background as long as the app keeps the room and its mic alive.
- **Host monitor:** `GravixMusicOptions(monitor: true)` (default) plays the same
  samples locally on the room's stream type; the phone's echo canceller removes
  it from the mic.
- `GravixMusicController` (`roomService.music`) is the low-level channel bridge
  under it; apps should use `GravixRoomMusic`.

## Licensing

MIT (`LICENSE`), Copyright (c) Gravity Compile. The vendored RTC client, its
protocol definitions and the ported native plugin code are third-party components
under the Apache License 2.0 (`LICENSES/Apache-2.0.txt`); see `NOTICE`.

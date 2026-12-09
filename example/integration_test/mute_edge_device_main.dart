// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// Device check app (2026-11-30, open items): one scenario per app launch, so every run is a
// fresh process (the Android record-thread abort is a first-native-init race: a loop of joins
// inside one process would test only the first). A plain entrypoint, not a testWidgets test:
// it is built once and relaunched with `am start`, the scenario read from a config file the
// runner writes with `run-as` (no rebuild per arm):
//
//   flutter build apk --debug -t integration_test/mute_edge_device_main.dart
//   adb shell run-as com.gravitycompile.gravix_cloud_example sh -c 'cat > files/gxcfg.json' < cfg.json
//   adb shell am start -n com.gravitycompile.gravix_cloud_example/.MainActivity
//
// cfg.json: {"url","token","scen","startThread","closeRecent","mmns","rep"}
// Scenarios (pass/fail is decided by the runner from the OS recorder evidence, `dumpsys audio`
// RecordActivityMonitor + AudioRecord logcat, correlated with the MTEST wall times):
//   early     mute right after the join's mic publish returned (within the ~300 ms before WebRTC
//             starts recording): recorder must end closed; unmute reopens it
//   inflight  mic turned on (first publish) and off while that publish is out
//   rejoin    forced full rejoin (sendSimulateScenario fullReconnect), mute during it
//   closerace mute 1 s after the publish, unmute while the close waits: the unmute wins (open),
//             then a clean mute closes and an unmute reopens
//   earlyrace mute right after the publish, unmute while that close waits for WebRTC's start
//   join      join, music, mute, unmute, leave (the abort count run, startThreadAtCapture arms)
//   host      host for the muted-host-not-speaking check: song, then a mute under the song
//
// Every line is `MTEST +<ms> wall=<epoch ms> ...`; the last is `MTEST done ...`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:gravix_rtc/gravix_rtc.dart';
// ignore: implementation_imports
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart' show Native;

const _pkg = 'com.gravitycompile.gravix_cloud_example';
final _t0 = DateTime.now();
void _log(String s) => debugPrint(
  'MTEST +${DateTime.now().difference(_t0).inMilliseconds}ms wall=${DateTime.now().millisecondsSinceEpoch} $s',
);

Future<String> _toneWav(int secs) async {
  const rate = 48000;
  final n = rate * secs;
  final b = ByteData(44 + n * 2);
  void s(int o, String t) {
    for (var i = 0; i < 4; i++) {
      b.setUint8(o + i, t.codeUnitAt(i));
    }
  }

  s(0, 'RIFF');
  b.setUint32(4, 36 + n * 2, Endian.little);
  s(8, 'WAVE');
  s(12, 'fmt ');
  b.setUint32(16, 16, Endian.little);
  b.setUint16(20, 1, Endian.little);
  b.setUint16(22, 1, Endian.little);
  b.setUint32(24, rate, Endian.little);
  b.setUint32(28, rate * 2, Endian.little);
  b.setUint16(32, 2, Endian.little);
  b.setUint16(34, 16, Endian.little);
  s(36, 'data');
  b.setUint32(40, n * 2, Endian.little);
  for (var i = 0; i < n; i++) {
    b.setInt16(44 + i * 2, (8200 * math.sin(2 * math.pi * 440 * i / rate)).round(), Endian.little);
  }
  final f = File('${Directory.systemTemp.path}/mute_tone_$secs.wav');
  await f.writeAsBytes(b.buffer.asUint8List());
  return f.path;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const Directionality(
      textDirection: TextDirection.ltr,
      child: Center(child: Text('gravix device check')),
    ),
  );
  Map<String, dynamic> cfg;
  try {
    cfg = jsonDecode(await File('/data/user/0/$_pkg/files/gxcfg.json').readAsString()) as Map<String, dynamic>;
  } catch (e) {
    _log('done result=nocfg error=$e');
    return;
  }
  final scen = cfg['scen'] as String;
  final rep = (cfg['rep'] as num?)?.toInt() ?? 0;
  GravixAndroidRecorder.startThreadAtCapture = cfg['startThread'] as bool? ?? true;
  LocalAudioTrack.gravixCloseAfterRecentPublish = cfg['closeRecent'] as bool? ?? true;
  final mmns = cfg['mmns'] as bool? ?? true;
  _log(
    'start scen=$scen rep=$rep startThreadAtCapture=${GravixAndroidRecorder.startThreadAtCapture} '
    'closeAfterRecentPublish=${LocalAudioTrack.gravixCloseAfterRecentPublish} mutedMusicNotSpeaking=$mmns',
  );
  final svc = GravixRoomService(
    muteReleasesMic: true,
    mutedMusicNotSpeaking: mmns,
    roomMusic: GravixRoomMusic(null, options: const GravixMusicOptions(monitor: false, continueWhileMicReleased: true)),
  );

  Future<String> rec() async {
    // ignore: invalid_use_of_internal_member
    final r = await Native.recorderNativeState();
    return r == null ? '?' : r.entries.where((e) => e.value).map((e) => e.key).join('+');
  }

  LocalTrackPublication? micPub() => svc.room?.localParticipant?.getTrackPublicationBySource(TrackSource.microphone);

  Future<void> phase(String name, Duration d) async {
    _log('phase $name');
    final end = DateTime.now().add(d);
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final t = micPub()?.track;
      _log(
        '$name muted=${svc.isMicMuted.value} capture=${t?.isActive} trackMuted=${t?.muted} rec=${await rec()} '
        'speaking=${svc.room?.localParticipant?.isSpeaking} state=${svc.room?.connectionState.name} roomId=${identityHashCode(svc.room)}',
      );
    }
  }

  Future<Object?> guarded(Future<void> f) => f.then<Object?>((_) => 'ok', onError: (Object e) => e);

  Future<bool> join({required bool publishMic}) async {
    final c0 = DateTime.now();
    final ok = await svc.connect(
      // ignore: deprecated_member_use (test-fleet tooling: a test fleet url is dialled as given)
      url: cfg['url'] as String,
      token: cfg['token'] as String,
      publishMic: publishMic,
      media: GravixRoomMedia.audio,
    );
    _log('connect ok=$ok took=${DateTime.now().difference(c0).inMilliseconds}ms region=${svc.room?.connectedRegion}');
    return ok;
  }

  // waits (10 ms polls: the 250 ms poll would eat the ~300 ms window) for the mic publication
  Future<DateTime?> waitMic() async {
    for (var i = 0; i < 1500; i++) {
      if (micPub()?.track != null) return DateTime.now();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return null;
  }

  var result = 'ok';
  try {
    switch (scen) {
      case 'early':
        final c0 = DateTime.now();
        if (!await join(publishMic: true)) throw 'join failed';
        final pubAt = await waitMic();
        final m0 = DateTime.now();
        _log(
          'mute call sinceConnectReturn=0 sinceMicPub=${pubAt == null ? '?' : m0.difference(pubAt).inMilliseconds}ms '
          'sinceConnectStart=${m0.difference(c0).inMilliseconds}ms rec=${await rec()}',
        );
        await svc.setMicEnabled(false);
        _log('mute returned took=${DateTime.now().difference(m0).inMilliseconds}ms');
        await phase('E1_muted', const Duration(seconds: 6));
        await svc.setMicEnabled(true);
        await phase('E2_unmuted', const Duration(seconds: 5));
        await svc.setMicEnabled(false);
        await phase('E3_muted', const Duration(seconds: 3));
      case 'inflight':
        if (!await join(publishMic: false)) throw 'join failed';
        await phase('I0_nomic', const Duration(seconds: 2));
        final delay = const [0, 50, 150][rep % 3];
        final on0 = DateTime.now();
        _log('on call (first publish) offDelay=${delay}ms');
        final on = guarded(svc.setMicEnabled(true));
        await Future<void>.delayed(Duration(milliseconds: delay));
        _log(
          'off call sinceOn=${DateTime.now().difference(on0).inMilliseconds}ms micPub=${micPub()?.track != null} rec=${await rec()}',
        );
        final off = guarded(svc.setMicEnabled(false));
        _log('on=${await on} off=${await off} took=${DateTime.now().difference(on0).inMilliseconds}ms');
        await phase('I1_muted', const Duration(seconds: 6));
        await svc.setMicEnabled(true);
        await phase('I2_unmuted', const Duration(seconds: 5));
        await svc.setMicEnabled(false);
        await phase('I3_muted', const Duration(seconds: 3));
      case 'rejoin':
        if (!await join(publishMic: true)) throw 'join failed';
        await waitMic();
        await phase('R0_unmuted', const Duration(seconds: 3));
        final room = svc.room!;
        final l = room.createListener()
          ..on<RoomReconnectingEvent>((_) => _log('event reconnecting'))
          ..on<RoomAttemptReconnectEvent>((_) => _log('event attemptReconnect'))
          ..on<RoomReconnectedEvent>((_) => _log('event reconnected'))
          ..on<LocalTrackPublishedEvent>((e) => _log('event localTrackPublished ${e.publication.source}'));
        final delay = const [300, 800, 1500][rep % 3];
        _log('rejoin trigger how=${cfg['rejoinHow'] ?? 'nodeFailure'} muteDelay=${delay}ms');
        final r0 = DateTime.now();
        // nodeFailure (default): the server ends the session, the client does a full rejoin.
        // `fullReconnect` left the room disconnected before the SDK fix of 2026-11-30 (the simulate
        // hook closed the socket without starting the reconnect; runs a-rejoin-r0..r2).
        final how = cfg['rejoinHow'] as String? ?? 'nodeFailure';
        if (how == 'fullReconnect') {
          await room.sendSimulateScenario(fullReconnect: true);
        } else if (how == 'serverLeave') {
          await room.sendSimulateScenario(serverLeave: true);
        } else {
          await room.sendSimulateScenario(nodeFailure: true);
        }
        await Future<void>.delayed(Duration(milliseconds: delay));
        _log(
          'mute call sinceTrigger=${DateTime.now().difference(r0).inMilliseconds}ms state=${room.connectionState.name} '
          'rec=${await rec()}',
        );
        final off = await guarded(svc.setMicEnabled(false));
        _log(
          'mute returned=$off took=${DateTime.now().difference(r0).inMilliseconds}ms state=${svc.room?.connectionState.name}',
        );
        await phase('R1_muted', const Duration(seconds: 10));
        await svc.setMicEnabled(true);
        await phase('R2_unmuted', const Duration(seconds: 5));
        await svc.setMicEnabled(false);
        await phase('R3_muted', const Duration(seconds: 3));
        await l.dispose();
      case 'closerace':
        if (!await join(publishMic: true)) throw 'join failed';
        final pubAt = await waitMic();
        final wait = const Duration(seconds: 1) - DateTime.now().difference(pubAt ?? DateTime.now());
        if (!wait.isNegative) await Future<void>.delayed(wait);
        final delay = const [30, 100, 250][rep % 3];
        final m0 = DateTime.now();
        _log(
          'mute call sinceMicPub=${pubAt == null ? '?' : m0.difference(pubAt).inMilliseconds}ms unmuteDelay=${delay}ms rec=${await rec()}',
        );
        final off = guarded(svc.setMicEnabled(false));
        await Future<void>.delayed(Duration(milliseconds: delay));
        _log('unmute call sinceMute=${DateTime.now().difference(m0).inMilliseconds}ms rec=${await rec()}');
        final on = guarded(svc.setMicEnabled(true));
        _log('off=${await off} on=${await on} took=${DateTime.now().difference(m0).inMilliseconds}ms');
        await phase('C1_unmuted_after_race', const Duration(seconds: 5));
        await svc.setMicEnabled(false);
        await phase('C2_muted', const Duration(seconds: 5));
        await svc.setMicEnabled(true);
        await phase('C3_unmuted', const Duration(seconds: 4));
        await svc.setMicEnabled(false);
        await phase('C4_muted', const Duration(seconds: 2));
      case 'earlyrace':
        // f130e42 (M1f) on a phone: mute right after the publish (before WebRTC's recorder start,
        // so the close waits for it) and unmute while that close waits: the unmute wins
        if (!await join(publishMic: true)) throw 'join failed';
        final pubAt = await waitMic();
        final delay = const [30, 100, 200][rep % 3];
        final m0 = DateTime.now();
        _log(
          'mute call sinceMicPub=${pubAt == null ? '?' : m0.difference(pubAt).inMilliseconds}ms unmuteDelay=${delay}ms rec=${await rec()}',
        );
        final off = guarded(svc.setMicEnabled(false));
        await Future<void>.delayed(Duration(milliseconds: delay));
        _log('unmute call sinceMute=${DateTime.now().difference(m0).inMilliseconds}ms rec=${await rec()}');
        final on = guarded(svc.setMicEnabled(true));
        _log('off=${await off} on=${await on} took=${DateTime.now().difference(m0).inMilliseconds}ms');
        await phase('C1_unmuted_after_race', const Duration(seconds: 5));
        await svc.setMicEnabled(false);
        await phase('C2_muted', const Duration(seconds: 5));
        await svc.setMicEnabled(true);
        await phase('C3_unmuted', const Duration(seconds: 4));
        await svc.setMicEnabled(false);
        await phase('C4_muted', const Duration(seconds: 2));
      case 'join':
        if (!await join(publishMic: true)) throw 'join failed';
        await waitMic();
        await phase('J1_unmuted', const Duration(seconds: 4));
        final music = svc.roomMusic;
        await music.start(GravixMusicSource.file(await _toneWav(30)), trackId: 'tone');
        await phase('J2_music', const Duration(seconds: 3));
        await svc.setMicEnabled(false);
        await phase('J3_muted_music', const Duration(seconds: 2));
        await music.stop();
        await svc.setMicEnabled(true);
        await phase('J4_unmuted', const Duration(seconds: 2));
        await svc.setMicEnabled(false);
        await phase('J5_muted', const Duration(seconds: 1));
      case 'host':
        if (!await join(publishMic: true)) throw 'join failed';
        await waitMic();
        await svc.setMicEnabled(false); // the mic muted until the song: no room noise in the baseline
        await phase('H0_muted_nosong', const Duration(seconds: 4));
        final music = svc.roomMusic;
        await music.start(GravixMusicSource.file(await _toneWav(90)), trackId: 'tone');
        await svc.setMicEnabled(true);
        await phase('H1_unmuted_song', const Duration(seconds: 12));
        await svc.setMicEnabled(false);
        _log(
          'voiceOnlyMuted=${svc.room?.localParticipant?.gravixVoiceOnlyMuted} '
          'attr=${svc.room?.localParticipant?.attributes[kGravixVoiceMutedAttribute]}',
        );
        await phase('H2_muted_song', const Duration(seconds: 20));
        _log('attr=${svc.room?.localParticipant?.attributes[kGravixVoiceMutedAttribute]}');
        await svc.setMicEnabled(true);
        await phase('H3_unmuted_song', const Duration(seconds: 10));
        await music.stop();
        await svc.setMicEnabled(false);
        await phase('H4_muted_nosong', const Duration(seconds: 4));
      default:
        result = 'unknown-scen';
    }
  } catch (e, st) {
    result = 'error';
    _log('error $e ${st.toString().split('\n').take(3).join(' | ')}');
  }
  try {
    if (!svc.isMicMuted.value) await svc.setMicEnabled(false); // the phone mic muted again (owner rule)
    await svc.disconnect();
  } catch (e) {
    _log('leave error $e');
  }
  await Future<void>.delayed(const Duration(milliseconds: 500));
  _log('done result=$result scen=$scen rep=$rep rec=${await rec()}');
}

// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// Room music (0.4.10). Field 2026-10-05: room music fell back to the server bot
// in two apps after the migration, because gravix_rtc <= 0.4.9 registered the
// apps' own channel name (`gravity.music_mixer`) and swallowed their kit's
// calls. These tests pin GravixRoomMusic: the channel contract with the native
// mixer, the state machine, the errors, the voice-only mute while music plays
// (the publication must stay live: the SFU stops forwarding a muted track), the
// music bitrate and the room lifecycle.
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:gravix_rtc/gravix_rtc.dart'
    show
        GravixMusicErrorCode,
        GravixMusicException,
        GravixMusicOptions,
        GravixMusicPosition,
        GravixMusicSource,
        GravixMusicState,
        GravixMusicStatus,
        GravixRemoteMusicPosition,
        GravixRoomMusic,
        kGravixMusicChannel,
        kGravixMusicSyncTopic;
import 'package:gravix_rtc/src/music/gravix_music_channel.dart';
import 'package:gravix_rtc/src/music/gravix_music_sync.dart' show GravixMusicSyncMessage;
import 'package:gravix_rtc/src/rtc_core/src/participant/remote.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/engine.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/signal_client.dart';
import 'package:gravix_rtc/src/rtc_core/src/events.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/participant/local.dart';
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_models.pb.dart' as lk_models;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import 'package:gravix_rtc/src/rtc_core/src/publication/local.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/platform.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/websocket.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/audio.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/engine_mic_mute.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/music_voice_mute.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';

class _FakeWs extends GravixRtcWebSocket {
  final sent = <lk_rtc.SignalRequest>[];

  @override
  void send(List<int> data) => sent.add(lk_rtc.SignalRequest.fromBuffer(data));
}

class _FakeTrack implements rtc.MediaStreamTrack {
  @override
  bool enabled = true;
  @override
  String? get id => 'mic-1';
  @override
  String? get kind => 'audio';
  @override
  Future<void> stop() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => invocation.isSetter ? null : super.noSuchMethod(invocation);
}

class _FakeStream implements rtc.MediaStream {
  @override
  Future<void> dispose() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final log = <String>[];

class _FakeSender implements rtc.RTCRtpSender {
  _FakeSender({int? maxBitrate = 64000})
    : _parameters = rtc.RTCRtpParameters(encodings: [rtc.RTCRtpEncoding(maxBitrate: maxBitrate)]);
  rtc.RTCRtpParameters _parameters;
  int? nativeMaxBitrate = 64000;

  @override
  rtc.RTCRtpParameters get parameters => _parameters;

  @override
  Future<bool> setParameters(rtc.RTCRtpParameters parameters) async {
    _parameters = parameters;
    nativeMaxBitrate = parameters.encodings!.first.maxBitrate;
    log.add('setParameters($nativeMaxBitrate)');
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeTransceiver implements rtc.RTCRtpTransceiver {
  _FakeTransceiver(this.sender);
  @override
  final rtc.RTCRtpSender sender;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The native mixer, as the Android plugin answers.
class _Native {
  final calls = <MethodCall>[];
  bool installOk = true;
  bool captureLive = true;
  String? startError; // a PlatformException code for `start`
  bool active = false;
  bool paused = false;
  int positionMs = 0;
  int? positionAgeUs; // null: an older plugin without the field
  int? outputDelayMs;

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'install':
        return installOk;
      case 'getState':
        return {
          'active': active,
          'paused': paused,
          'interrupted': null,
          'positionMs': active ? positionMs : -1,
          if (positionAgeUs != null) 'positionAgeUs': positionAgeUs,
          if (outputDelayMs != null) 'outputDelayMs': outputDelayMs,
          'durationMs': active ? 180000 : -1,
          'captureReady': captureLive,
          'captureLive': captureLive,
          'captureSampleRate': 48000,
          'captureChannels': 1,
          'installed': installOk,
        };
      case 'start':
        if (startError != null) throw PlatformException(code: startError!, message: 'nope');
        active = true;
        paused = false;
        return {'durationMs': 180000};
      case 'pause':
        paused = true;
        return null;
      case 'resume':
        paused = false;
        return null;
      case 'stop':
        active = false;
        paused = false;
        return null;
      default:
        return null;
    }
  }

  List<String> get methods => [for (final c in calls) c.method];

  /// Everything but the position polls.
  List<String> get control => [
    for (final c in calls)
      if (c.method != 'getState') c.method,
  ];
  MethodCall last(String method) => calls.lastWhere((c) => c.method == method);
}

const _channel = MethodChannel(kGravixMusicChannel);

Future<void> _fromNative(String method, [Object? args]) async {
  final data = const StandardMethodCodec().encodeMethodCall(MethodCall(method, args));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
    kGravixMusicChannel,
    data,
    (_) {},
  );
}

Future<void> _settle([int ms = 0]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Native native;
  late _FakeWs ws;
  late List<bool> engineMutes;

  setUp(() {
    log.clear();
    native = _Native();
    engineMutes = <bool>[];
    final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final ch in const ['dev.fluttercommunity.plus/device_info', 'dev.fluttercommunity.plus/package_info']) {
      m.setMockMethodCallHandler(MethodChannel(ch), (call) async => <String, dynamic>{});
    }
    m.setMockMethodCallHandler(_channel, native.handle);
    GravixEngineMicMute.debugReset(
      supported: () => true,
      setNative: (mute) async {
        engineMutes.add(mute);
        log.add('native.mute($mute)');
        return true;
      },
    );
    GravixRoomMusic.debugPlatform = PlatformType.android;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
    GravixEngineMicMute.debugReset();
    GravixMusicVoiceMute.debugReset();
    GravixMusicEventHub.debugReset();
    GravixRoomMusic.debugPlatform = null;
  });

  /// A room whose signalling is a fake socket, with a published microphone.
  Future<(Room, LocalParticipant, LocalAudioTrack, _FakeTrack, _FakeSender)> roomWithMic({
    bool stopAudioCaptureOnMute = false,
    bool publishMic = true,
  }) async {
    final sc = SignalClient((uri, {options, headers, networkOptions, preconnected}) async => ws = _FakeWs());
    await sc.connect(
      'wss://sfu.example',
      'tok',
      connectOptions: const ConnectOptions(),
      roomOptions: const RoomOptions(),
    );
    final room = Room(
      engine: Engine(connectOptions: const ConnectOptions(), roomOptions: const RoomOptions(), signalClient: sc),
    );
    final lp = await LocalParticipant.createFromInfo(
      room: room,
      info: lk_models.ParticipantInfo(sid: 'PA_me', identity: 'me'),
    );
    room.debugLocalParticipant = lp;
    final media = _FakeTrack();
    final track = LocalAudioTrack(
      TrackSource.microphone,
      _FakeStream(),
      media,
      AudioCaptureOptions(stopAudioCaptureOnMute: stopAudioCaptureOnMute),
    );
    await track.start();
    final sender = _FakeSender();
    track.transceiver = _FakeTransceiver(sender);
    if (publishMic) {
      lp.addTrackPublication(
        LocalTrackPublication<LocalAudioTrack>(
          participant: lp,
          info: lk_models.TrackInfo(
            sid: 'TR_mic',
            type: lk_models.TrackType.AUDIO,
            source: lk_models.TrackSource.MICROPHONE,
          ),
          track: track,
        ),
      );
    }
    ws.sent.clear();
    return (room, lp, track, media, sender);
  }

  List<(String, bool)> muteSignals() => [for (final r in ws.sent.where((r) => r.hasMute())) (r.mute.sid, r.mute.muted)];

  GravixRoomMusic music(Room? room, {GravixMusicOptions options = const GravixMusicOptions()}) {
    final m = GravixRoomMusic(
      room,
      options: options,
      pollInterval: const Duration(milliseconds: 10),
      captureTimeout: const Duration(milliseconds: 150),
      fileExists: (_) async => true,
    );
    addTearDown(m.dispose); // a failed test must not leave its poll running
    return m;
  }

  group('channel', () {
    test('the SDK never uses the apps\' kit channel name again (the 0.4.9 hijack)', () {
      expect(kGravixMusicChannel, 'com.gravitycompile.gravix_rtc/music');
      final hits = <String>[];
      for (final dir in ['lib', 'android/src', 'ios/gravix_rtc/Sources']) {
        for (final f in Directory(dir).listSync(recursive: true).whereType<File>()) {
          if (!RegExp(r'\.(dart|kt|java|swift|m|h)$').hasMatch(f.path)) continue;
          final text = f.readAsStringSync();
          // code that REGISTERS or calls the old name; docs mentioning it are fine
          if (RegExp(r'''(MethodChannel|FlutterMethodChannel)\((name: )?["']gravity\.music_mixer''').hasMatch(text)) {
            hits.add(f.path);
          }
        }
      }
      expect(hits, isEmpty);
    });
  });

  group('lyric sync (0.12.0)', () {
    test('singer: readings on start, at once on seek / pause, one stop; trackId travels', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final sent = <GravixMusicSyncMessage>[];
      final m = GravixRoomMusic(
        room,
        pollInterval: const Duration(milliseconds: 10),
        captureTimeout: const Duration(milliseconds: 150),
        fileExists: (_) async => true,
        syncSend: (d) async => sent.add(GravixMusicSyncMessage.decode(d)!),
      );
      addTearDown(m.dispose);
      native.positionMs = 3000;
      await m.start(const GravixMusicSource.file('/a.mp3'), trackId: 'song-9', title: 'Nine');
      expect(m.trackId, 'song-9');
      expect(sent, isNotEmpty);
      expect(sent.first.playing, isTrue);
      expect(sent.first.trackId, 'song-9');
      expect(sent.first.title, 'Nine');
      final n = sent.length;
      await m.seek(const Duration(seconds: 42));
      expect(sent.length, greaterThan(n));
      expect(sent.last.positionMs, greaterThanOrEqualTo(42000));
      await m.pause();
      expect(sent.last.playing, isFalse);
      await m.stop();
      expect(sent.last.stopped, isTrue);
    });

    test('syncPosition: false sends nothing', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final sent = <List<int>>[];
      final m = GravixRoomMusic(
        room,
        options: const GravixMusicOptions(syncPosition: false),
        pollInterval: const Duration(milliseconds: 10),
        captureTimeout: const Duration(milliseconds: 150),
        fileExists: (_) async => true,
        syncSend: (d) async => sent.add(d),
      );
      addTearDown(m.dispose);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await m.stop();
      expect(sent, isEmpty);
    });

    test('listener: room data from a remote singer -> remotePositionNow; leave -> null', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      final singer = (await RemoteParticipant.createFromInfo(
        room: room,
        info: lk_models.ParticipantInfo(sid: 'PA_s', identity: 'singer'),
      )).participant;
      final events = <GravixRemoteMusicPosition>[];
      m.remotePositions.listen(events.add);
      room.events.emit(
        DataReceivedEvent(
          participant: singer,
          topic: kGravixMusicSyncTopic,
          data: const GravixMusicSyncMessage(seq: 1, positionMs: 20000, playing: true, trackId: 'x').encode(),
        ),
      );
      // another topic is not ours
      room.events.emit(DataReceivedEvent(participant: singer, topic: 'chat', data: 'hi'.codeUnits));
      await _settle(3);
      expect(m.remoteSingers, ['singer']);
      expect(events.single.trackId, 'x');
      final p = m.remotePositionNow('singer')!;
      expect(p, lessThanOrEqualTo(const Duration(milliseconds: 20000)));
      expect(p, greaterThan(const Duration(milliseconds: 19000)));
      room.events.emit(ParticipantDisconnectedEvent(participant: singer));
      await _settle(3);
      expect(m.remotePositionNow('singer'), isNull);
      expect(events.last.stopped, isTrue);
    });
  });

  group('prepare (0.12.0)', () {
    test('an asset is resolved once: prepare copies it, start uses that path', () async {
      final (room, _, _, _, _) = await roomWithMic();
      var resolved = 0;
      final m = GravixRoomMusic(
        room,
        pollInterval: const Duration(milliseconds: 10),
        captureTimeout: const Duration(milliseconds: 150),
        fileExists: (_) async => true,
        assetResolver: (s) async {
          resolved++;
          return '/cache/${s.value}';
        },
      );
      addTearDown(m.dispose);
      await m.prepare(const GravixMusicSource.asset('songs/next.mp3'));
      expect(resolved, 1);
      expect(native.methods, isNot(contains('start')), reason: 'prepare does not start anything');
      await m.start(const GravixMusicSource.asset('songs/next.mp3'));
      expect(resolved, 1);
      expect((native.last('start').arguments as Map)['source'], '/cache/songs/next.mp3');
      await m.stop();
      // used once: a second start resolves again
      await m.start(const GravixMusicSource.asset('songs/next.mp3'));
      expect(resolved, 2);
    });

    test('a missing file fails in prepare, not later', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = GravixRoomMusic(room, fileExists: (_) async => false);
      addTearDown(m.dispose);
      await expectLater(
        m.prepare(const GravixMusicSource.file('/nope.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.openFailed)),
      );
      expect(m.state.value.status, GravixMusicStatus.idle);
    });
  });

  group('position (0.12.0)', () {
    test('a poll re-anchors at the native age; positionNow extrapolates while playing', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      native.positionMs = 10000;
      native.positionAgeUs = 40000; // read 40 ms before the reply
      final got = <GravixMusicPosition>[];
      m.positions.listen(got.add);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(got, isNotEmpty);
      final p = m.lastPosition;
      expect(p.playing, isTrue);
      expect(p.position, const Duration(seconds: 10));
      // the reading is stamped 40 ms in the past, so "now" is at least 10.04 s
      expect(m.positionNow(), greaterThanOrEqualTo(const Duration(milliseconds: 10040)));
      expect(m.positionNow(), lessThan(const Duration(milliseconds: 10000) + GravixRoomMusic.maxExtrapolation));
    });

    test('paused: positionNow holds; an old plugin without the age still anchors', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      native.positionMs = 5000;
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await m.pause();
      native.paused = true;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(m.lastPosition.playing, isFalse);
      final a = m.positionNow();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(m.positionNow(), a);
      expect(a, const Duration(seconds: 5));
    });

    test('a stale native reading (stall, hold on mute) holds instead of running ahead', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      native.positionMs = 1000;
      native.positionAgeUs = 1000000; // nothing consumed for a second
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(m.positionNow(), const Duration(milliseconds: 1000));
    });

    test('Android effect route: the delay line is subtracted (what listeners hear)', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      native.positionMs = 8000;
      native.outputDelayMs = 45;
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(m.lastPosition.position, const Duration(milliseconds: 7955));
    });

    test('looping: positionNow wraps at the duration; not looping: holds at the end', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      native.positionMs = 179900; // duration 180000
      native.positionAgeUs = 150000;
      await m.start(const GravixMusicSource.file('/a.mp3'), loop: true);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final p = m.positionNow();
      expect(p, lessThan(const Duration(seconds: 1)), reason: 'wrapped: $p');
      await m.setLoop(false);
      // setLoop does not re-anchor; the next poll does
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(m.positionNow(), const Duration(milliseconds: 180000));
    });
  });

  group('start', () {
    test('installs, waits for the live capture, starts with every setting; state -> playing', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room, options: const GravixMusicOptions(monitor: false, ducking: true, duckLevel: 0.2));
      final seen = <GravixMusicStatus>[];
      m.states.listen((s) => seen.add(s.status));
      await m.start(const GravixMusicSource.file('/sdcard/Music/a.mp3'), loop: true, volume: 0.6);
      expect(native.methods.first, 'install', reason: 'attach installs early');
      expect(native.methods.skip(1).take(3), ['install', 'getState', 'start']);
      final start = native.last('start').arguments as Map;
      expect(start['source'], '/sdcard/Music/a.mp3');
      expect(start['contentUri'], false);
      expect(start['loop'], true);
      expect(start['monitor'], false);
      expect(start['musicVolume'], 0.6);
      expect(start['micVolume'], 1.0);
      expect(start['ducking'], true);
      expect(start['duckLevel'], 0.2);
      expect(start['holdOnMute'], false);
      expect(start['pauseOnInterruption'], true);
      expect(m.state.value.status, GravixMusicStatus.playing);
      expect(m.state.value.duration, const Duration(minutes: 3));
      expect(m.state.value.loop, isTrue);
      await _settle();
      expect(seen.take(2), [GravixMusicStatus.loading, GravixMusicStatus.playing]);

      native.positionMs = 4200;
      await _settle(40);
      expect(m.state.value.position, const Duration(milliseconds: 4200));
      await m.dispose();
    });

    test('content URI and asset sources', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = GravixRoomMusic(
        room,
        fileExists: (_) async => true,
        captureTimeout: const Duration(milliseconds: 100),
        assetResolver: (s) async => '/cache/${s.value}',
      );
      await m.start(const GravixMusicSource.contentUri('content://media/external/audio/media/7'));
      expect((native.last('start').arguments as Map)['contentUri'], true);
      await m.start(const GravixMusicSource.asset('song.m4a'));
      expect((native.last('start').arguments as Map)['source'], '/cache/song.m4a');
      await m.dispose();
    });

    test('not connected / no microphone / unsupported platform: typed errors, nothing native', () async {
      final idle = music(null);
      await expectLater(
        idle.start(const GravixMusicSource.file('/a.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.notConnected)),
      );
      final (room, _, _, _, _) = await roomWithMic(publishMic: false);
      final m = music(room);
      final errors = <GravixMusicException>[];
      m.errors.listen(errors.add);
      await expectLater(
        m.start(const GravixMusicSource.file('/a.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.noMicrophone)),
      );
      expect(m.state.value.status, GravixMusicStatus.error);
      await _settle();
      expect(errors.single.code, GravixMusicErrorCode.noMicrophone);

      GravixRoomMusic.debugPlatform = PlatformType.web;
      native.calls.clear(); // attach's early install
      await expectLater(
        m.start(const GravixMusicSource.file('/a.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.unsupported)),
      );
      expect(native.calls, isEmpty);
      await idle.dispose();
      await m.dispose();
    });

    test('a bad file is reported at once (openFailed), the microphone is given back', () async {
      native.startError = 'OPEN_FAILED';
      final (room, _, _, _, sender) = await roomWithMic();
      final m = music(room);
      await expectLater(
        m.start(const GravixMusicSource.file('/missing.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.openFailed)),
      );
      expect(m.state.value.status, GravixMusicStatus.error);
      expect(m.state.value.error?.code, GravixMusicErrorCode.openFailed);
      expect(sender.nativeMaxBitrate, 64000, reason: 'the music bitrate is undone');
      expect(GravixMusicVoiceMute.predicate, isNull);
      await m.dispose();
    });

    test('a missing file fails before the microphone is touched (no install, no bitrate, no republish)', () async {
      final (room, _, _, _, sender) = await roomWithMic();
      final m = GravixRoomMusic(room, fileExists: (_) async => false);
      addTearDown(m.dispose);
      native.calls.clear();
      await expectLater(
        m.start(const GravixMusicSource.file('/nope.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.openFailed)),
      );
      expect(native.control, isNot(contains('start')));
      expect(sender.nativeMaxBitrate, 64000);
    });

    test('capture never comes up: captureNotReady (no guessed format)', () async {
      native.captureLive = false;
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await expectLater(
        m.start(const GravixMusicSource.file('/a.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.captureNotReady)),
      );
      expect(native.methods, isNot(contains('start')));
      await m.dispose();
    });

    test('the hook cannot be installed: installFailed', () async {
      native.installOk = false;
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await expectLater(
        m.start(const GravixMusicSource.file('/a.mp3')),
        throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.installFailed)),
      );
      await m.dispose();
    });
  });

  group('transport', () {
    test('pause / resume / seek / volumes / loop / stop forward to the mixer and update the state', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await m.pause();
      expect(m.state.value.status, GravixMusicStatus.paused);
      await m.resume();
      expect(m.state.value.status, GravixMusicStatus.playing);
      await m.seek(const Duration(seconds: 30));
      expect((native.last('seek').arguments as Map)['positionMs'], 30000);
      await m.setMusicVolume(1.7);
      expect((native.last('setMusicVolume').arguments as Map)['volume'], 1.0, reason: 'clamped to 0..1');
      await m.setMicVolume(0.4);
      expect((native.last('setMicVolume').arguments as Map)['volume'], 0.4);
      await m.setDucking(true);
      expect((native.last('setDucking').arguments as Map)['on'], true);
      await m.setLoop(true);
      expect((native.last('setLoop').arguments as Map)['on'], true);
      await m.stop();
      expect(native.control.last, 'stop');
      final s = m.state.value;
      expect(s.status, GravixMusicStatus.idle);
      expect((s.musicVolume, s.micVolume, s.ducking, s.loop), (1.0, 0.4, true, true));
      await m.dispose();
    });

    test('idle: settings are kept for the next track, nothing native', () async {
      final m = music(null);
      await m.setMusicVolume(0.3);
      await m.pause();
      await m.seek(const Duration(seconds: 1));
      expect(native.calls, isEmpty);
      expect(m.state.value.musicVolume, 0.3);
      await m.dispose();
    });

    test('iOS post-effect mix (0.12.0 default): mic volume / ducking reach native; postMix sent', () async {
      GravixRoomMusic.debugPlatform = PlatformType.iOS;
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      expect((native.last('start').arguments as Map)['postMix'], true);
      await m.setMicVolume(0.5);
      await m.setDucking(true);
      expect(native.last('setMicVolume').arguments, {'volume': 0.5});
      expect((native.last('setDucking').arguments as Map)['on'], true);
      expect(m.state.value.micVolume, 0.5);
      expect(m.state.value.ducking, true);
      await m.dispose();
    });

    test(
      'iOS 0.11 path (postEffectMix: false): mic volume / ducking are unsupported and leave the state alone',
      () async {
        GravixRoomMusic.debugPlatform = PlatformType.iOS;
        final (room, _, _, _, _) = await roomWithMic();
        final m = music(room, options: const GravixMusicOptions(postEffectMix: false));
        await m.start(const GravixMusicSource.file('/a.mp3'));
        expect((native.last('start').arguments as Map)['postMix'], false);
        expect(native.methods, isNot(contains('getState')), reason: 'iOS starts once the engine runs');
        await expectLater(
          m.setMicVolume(0.5),
          throwsA(isA<GravixMusicException>().having((e) => e.code, 'code', GravixMusicErrorCode.unsupported)),
        );
        expect(m.state.value.status, GravixMusicStatus.playing);
        await m.dispose();
      },
    );
  });

  group('native events', () {
    test('completed: native released, idle, completed fires once', () async {
      final (room, _, _, _, sender) = await roomWithMic();
      final m = music(room);
      var done = 0;
      m.completed.listen((_) => done++);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      expect(sender.nativeMaxBitrate, 96000);
      await _fromNative('onCompleted');
      await _settle(5);
      expect(done, 1);
      expect(m.state.value.status, GravixMusicStatus.idle);
      expect(native.control.last, 'stop');
      expect(sender.nativeMaxBitrate, 64000);
      await m.dispose();
    });

    test('decoder error: error state + errors stream', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      final errors = <GravixMusicException>[];
      m.errors.listen(errors.add);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await _fromNative('onError', {'code': 'DECODE_FAILED', 'message': 'codec died'});
      await _settle(5);
      expect(m.state.value.status, GravixMusicStatus.error);
      expect(errors.single.code, GravixMusicErrorCode.decodeFailed);
      await m.dispose();
    });

    test('phone call: paused + interrupted, then playing again', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await _fromNative('onInterruption', {'active': true, 'reason': 'call', 'resumed': false});
      expect(m.state.value.status, GravixMusicStatus.paused);
      expect(m.state.value.interrupted, isTrue);
      await _fromNative('onInterruption', {'active': false, 'reason': 'call', 'resumed': true});
      expect(m.state.value.status, GravixMusicStatus.playing);
      expect(m.state.value.interrupted, isFalse);
      await m.dispose();
    });
  });

  group('microphone', () {
    test('music bitrate on start, restored on stop; a cap someone else set is theirs', () async {
      final (room, _, _, _, sender) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      expect(sender.nativeMaxBitrate, 96000);
      await m.stop();
      expect(sender.nativeMaxBitrate, 64000);

      await m.start(const GravixMusicSource.file('/a.mp3'));
      // the audio-first policy caps the mic meanwhile
      sender.parameters.encodings!.first.maxBitrate = 24000;
      await sender.setParameters(sender.parameters);
      await m.stop();
      expect(sender.nativeMaxBitrate, 24000);
      await m.dispose();
    });

    test('mute while music plays: voice-only, no mute signal, no uplink cap; stop turns it into a real mute', () async {
      final (room, lp, track, media, sender) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      log.clear();

      await lp.setMicrophoneEnabled(
        false,
        audioCaptureOptions: const AudioCaptureOptions(stopAudioCaptureOnMute: false),
      );
      await _settle();
      expect(track.muted, isTrue, reason: 'the app sees its mute');
      expect(track.voiceOnlyMuted, isTrue);
      expect(track.wireMuted, isFalse, reason: 'the SFU must keep forwarding the music');
      expect(engineMutes, [true], reason: 'the voice is zeroed in the audio device module');
      expect(media.enabled, isTrue);
      expect(muteSignals(), isEmpty);
      expect(sender.nativeMaxBitrate, 96000, reason: 'no 6 kbps cap under the music');

      await m.stop();
      await _settle();
      expect(log, ['native.mute(true)', 'setParameters(64000)', 'setParameters(6000)']);
      expect(muteSignals(), [('TR_mic', true)]);
      expect(track.muted, isTrue);
      expect(track.voiceOnlyMuted, isFalse);
      expect(track.wireMuted, isTrue);

      // and the unmute after it is a normal one
      await lp.setMicrophoneEnabled(
        true,
        audioCaptureOptions: const AudioCaptureOptions(stopAudioCaptureOnMute: false),
      );
      await _settle();
      expect(muteSignals(), [('TR_mic', true), ('TR_mic', false)]);
      expect(sender.nativeMaxBitrate, 64000);
      await m.dispose();
    });

    test('a mic track replaced during the session (app republish) still gets the voice-only mute', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      final other = LocalAudioTrack(
        TrackSource.microphone,
        _FakeStream(),
        _FakeTrack(),
        const AudioCaptureOptions(stopAudioCaptureOnMute: false),
      );
      await other.start();
      expect(await other.mute(stopOnMute: false), isTrue);
      expect(other.voiceOnlyMuted, isTrue);
      expect(other.wireMuted, isFalse);
      await other.unmute(stopOnMute: false);
      // 0.12.1: a mute that releases the mic is a normal mute, music or not
      final releasing = LocalAudioTrack(
        TrackSource.microphone,
        _FakeStream(),
        _FakeTrack(),
        const AudioCaptureOptions(stopAudioCaptureOnMute: true),
      );
      await releasing.start();
      expect(await releasing.mute(stopOnMute: true), isTrue);
      expect(releasing.voiceOnlyMuted, isFalse);
      expect(releasing.wireMuted, isTrue);
      expect(releasing.isActive, isFalse, reason: 'the capture is released');
      await m.stop();
      final after = LocalAudioTrack(TrackSource.microphone, _FakeStream(), _FakeTrack(), const AudioCaptureOptions());
      await after.start();
      await after.mute(stopOnMute: false);
      expect(after.voiceOnlyMuted, isFalse, reason: 'no music: a normal mute');
    });

    test('0.12.1 rollback (continueWhileMicReleased: false): a mute releases the mic, music or not', () async {
      final (room, lp, track, media, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      final m = music(room, options: const GravixMusicOptions(continueWhileMicReleased: false));
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await lp.setMicrophoneEnabled(false, audioCaptureOptions: const AudioCaptureOptions());
      await _settle();
      expect(track.muted, isTrue);
      expect(track.voiceOnlyMuted, isFalse, reason: 'no capture is kept for the music');
      expect(track.isActive, isFalse, reason: 'the capture is released');
      expect(media.enabled, isFalse);
      expect(engineMutes, isEmpty, reason: 'nothing to zero: there is no capture');
      expect(muteSignals(), [('TR_mic', true)]);
      // (the unmute reopens the capture: test/room, with the getUserMedia fakes)
      await m.dispose();
    });

    test('start while muted: the voice stays muted, the music goes out (unmute signal, cap lifted)', () async {
      final (room, lp, track, _, sender) = await roomWithMic();
      await lp.setMicrophoneEnabled(
        false,
        audioCaptureOptions: const AudioCaptureOptions(stopAudioCaptureOnMute: false),
      );
      await _settle();
      expect(sender.nativeMaxBitrate, 6000);
      ws.sent.clear();

      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await _settle();
      expect(track.muted, isTrue);
      expect(track.voiceOnlyMuted, isTrue);
      expect(muteSignals(), [('TR_mic', false)]);
      expect(sender.nativeMaxBitrate, 96000);
      expect(GravixEngineMicMute.engaged, isTrue);
      await m.dispose();
      await _settle();
      expect(muteSignals(), [('TR_mic', false), ('TR_mic', true)]);
    });

    test('continueWhileMicMuted: false keeps the old mute (signalled; the mixer holds the music)', () async {
      final (room, lp, track, _, _) = await roomWithMic();
      final m = music(room, options: const GravixMusicOptions(continueWhileMicMuted: false));
      await m.start(const GravixMusicSource.file('/a.mp3'));
      expect((native.last('start').arguments as Map)['holdOnMute'], true);
      await lp.setMicrophoneEnabled(
        false,
        audioCaptureOptions: const AudioCaptureOptions(stopAudioCaptureOnMute: false),
      );
      await _settle();
      expect(track.voiceOnlyMuted, isFalse);
      expect(muteSignals(), [('TR_mic', true)]);
      await m.dispose();
    });
  });

  group('music under a released mic (0.12.2)', () {
    late List<String> order;
    late _FakeTrack? watched;
    late bool recorderOk;
    late bool reopenOk;

    setUp(() {
      order = <String>[];
      watched = null;
      recorderOk = true;
      reopenOk = true;
      GravixEngineMicMute.debugReset(
        supported: () => true,
        setNative: (mute) async {
          order.add('mute($mute)');
          return true;
        },
        setRecorder: (released, {bool waitOpen = false}) async {
          order.add(
            released
                ? 'recorder(release, enabled=${watched?.enabled})'
                : 'recorder(restore, waitOpen=$waitOpen, enabled=${watched?.enabled})',
          );
          return released ? recorderOk : (!waitOpen || reopenOk);
        },
      );
    });

    Future<void> setMic(LocalParticipant lp, bool on) async {
      await lp.setMicrophoneEnabled(on, audioCaptureOptions: const AudioCaptureOptions());
      await _settle();
    }

    test('mute: PCM zeroed first, then the recorder released; live publication, no signal, no cap', () async {
      final (room, lp, track, media, sender) = await roomWithMic(stopAudioCaptureOnMute: true);
      watched = media;
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await setMic(lp, false);
      expect(order, ['mute(true)', 'recorder(release, enabled=true)'], reason: 'never a recorder out without the mute');
      expect(track.muted, isTrue);
      expect(track.voiceOnlyMuted, isTrue);
      expect(track.wireMuted, isFalse, reason: 'the SFU must keep forwarding the music');
      expect(track.isActive, isTrue);
      expect(media.enabled, isTrue, reason: 'WebRTC keeps recording (silence + music)');
      expect(GravixEngineMicMute.recorderReleased, isTrue);
      expect(muteSignals(), isEmpty);
      expect(sender.nativeMaxBitrate, 96000);
      expect(track.uplinkCapped, isFalse);
      await m.dispose();
    });

    test('unmute: the recorder reopens (waited for) before the module mute lifts; no signal', () async {
      final (room, lp, track, media, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      watched = media;
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await setMic(lp, false);
      order.clear();
      await setMic(lp, true);
      expect(order, ['recorder(restore, waitOpen=true, enabled=true)', 'mute(false)']);
      expect(track.muted, isFalse);
      expect(track.voiceOnlyMuted, isFalse);
      expect(media.enabled, isTrue);
      expect(GravixEngineMicMute.recorderReleased, isFalse);
      expect(GravixEngineMicMute.engaged, isFalse);
      expect(muteSignals(), isEmpty, reason: 'the wire never saw the mute');
      // and again: each mute during the music releases again
      order.clear();
      await setMic(lp, false);
      expect(order, ['mute(true)', 'recorder(release, enabled=true)']);
      await m.dispose();
    });

    test('a failed reopen on unmute: disabled, recorder reclaimed after the thread stops, enabled again', () async {
      final (room, lp, track, media, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      watched = media;
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await setMic(lp, false);
      order.clear();
      reopenOk = false;
      await setMic(lp, true);
      expect(order, [
        'recorder(restore, waitOpen=true, enabled=true)',
        'recorder(restore, waitOpen=false, enabled=false)',
        'mute(false)',
      ]);
      expect(media.enabled, isTrue, reason: 'enabled again: WebRTC starts a fresh recorder');
      expect(track.muted, isFalse);
      expect(GravixEngineMicMute.recorderReleased, isFalse);
      expect(GravixEngineMicMute.engaged, isFalse);
      expect(muteSignals(), isEmpty);
      await m.dispose();
    });

    test(
      'music ends under the mute: disabled first, recorder back after the thread stops, then a normal mute',
      () async {
        final (room, lp, track, media, sender) = await roomWithMic(stopAudioCaptureOnMute: true);
        watched = media;
        final m = music(room);
        await m.start(const GravixMusicSource.file('/a.mp3'));
        await setMic(lp, false);
        order.clear();
        await m.stop();
        await _settle();
        // then the leftover capture closes (its stream mute toggle under the module mute)
        expect(order, ['recorder(restore, waitOpen=false, enabled=false)', 'mute(false)', 'mute(true)', 'mute(false)']);
        expect(GravixEngineMicMute.recorderReleased, isFalse);
        expect(GravixEngineMicMute.engaged, isFalse);
        expect(media.enabled, isFalse);
        expect(track.isActive, isFalse, reason: 'the started capture would keep the recorder thread');
        expect(track.muted, isTrue);
        expect(track.voiceOnlyMuted, isFalse);
        expect(track.wireMuted, isTrue);
        expect(track.gravixMuteKeepsCapture, isFalse);
        expect(muteSignals(), [('TR_mic', true)]);
        expect(sender.nativeMaxBitrate, 6000, reason: 'the muted cap, as for any mute');
        await m.dispose();
      },
    );

    test('a refused release is the 0.12.1 mute: track disabled BEFORE the module mute lifts', () async {
      final (room, lp, track, media, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      watched = media;
      recorderOk = false;
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await setMic(lp, false);
      expect(order, ['mute(true)', 'recorder(release, enabled=true)', 'mute(false)']);
      expect(media.enabled, isFalse);
      expect(track.isActive, isFalse, reason: 'the capture is released');
      expect(track.voiceOnlyMuted, isFalse);
      expect(track.wireMuted, isTrue);
      expect(GravixEngineMicMute.recorderReleased, isFalse);
      expect(GravixEngineMicMute.engaged, isFalse);
      expect(muteSignals(), [('TR_mic', true)]);
      await m.dispose();
    });

    // the capture restart of a released mic: flutter_webrtc's getUserMedia, faked
    void micCaptureMocks() {
      final mm = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const ch = MethodChannel('FlutterWebRTC.Method');
      mm.setMockMethodCallHandler(ch, (call) async {
        if (call.method == 'getUserMedia') {
          return <String, dynamic>{
            'streamId': 'mic-stream-2',
            'audioTracks': <dynamic>[
              <String, dynamic>{'id': 'mic-2', 'label': 'mic', 'kind': 'audio', 'enabled': true},
            ],
            'videoTracks': <dynamic>[],
          };
        }
        return null;
      });
      addTearDown(() => mm.setMockMethodCallHandler(ch, null));
    }

    test('music started while muted: capture back under the module mute, recorder released, wire unmuted', () async {
      micCaptureMocks();
      final (room, lp, track, _, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      await setMic(lp, false);
      expect(track.isActive, isFalse, reason: 'released by the mute');
      order.clear();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await _settle();
      expect(order.first, 'mute(true)', reason: 'the PCM is zeroed before the capture comes back');
      expect(order.where((o) => o.startsWith('recorder(release')), hasLength(1));
      expect(track.muted, isTrue);
      expect(track.voiceOnlyMuted, isTrue);
      expect(GravixEngineMicMute.recorderReleased, isTrue);
      expect(muteSignals().last, ('TR_mic', false), reason: 'the SFU must forward the music');
      expect((native.last('start').arguments as Map)['holdOnMute'], false);
      order.clear();
      await m.stop();
      await _settle();
      expect(order.take(2), ['recorder(restore, waitOpen=false, enabled=null)', 'mute(false)']);
      expect(track.muted, isTrue);
      expect(GravixEngineMicMute.engaged, isFalse);
      expect(GravixEngineMicMute.recorderReleased, isFalse);
      expect(muteSignals().last.$2, isTrue);
      final live = lp.getTrackPublicationBySource(TrackSource.microphone)?.track;
      expect(live?.isActive, isFalse, reason: 'no capture after the music under the mute');
      await m.dispose();
    });

    test('rollback: music started while muted is held; the wire stays muted; its end closes the capture', () async {
      micCaptureMocks();
      final (room, lp, track, _, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      await setMic(lp, false);
      order.clear();
      final signals = muteSignals().length;
      final m = music(room, options: const GravixMusicOptions(continueWhileMicReleased: false));
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await _settle();
      expect(order, ['mute(true)'], reason: 'voice zeroed, no recorder release');
      expect(track.isActive, isTrue, reason: 'the mixer needs a capture');
      expect(track.voiceOnlyMuted, isFalse);
      expect(track.wireMuted, isTrue);
      expect(muteSignals(), hasLength(signals), reason: 'the room still sees the mute');
      expect((native.last('start').arguments as Map)['holdOnMute'], true, reason: 'the mute silences the music');
      order.clear();
      await m.stop();
      await _settle();
      // then the DTX republish's fresh muted mic is closed under its own module mute toggle
      expect(order.first, 'mute(false)');
      expect(track.isActive, isFalse, reason: 'the capture is released again');
      final live = lp.getTrackPublicationBySource(TrackSource.microphone)?.track;
      expect(live?.isActive, isFalse);
      expect(track.muted, isTrue);
      expect(GravixEngineMicMute.engaged, isFalse);
      await m.dispose();
    });

    test('no music: a normal released mute, the recorder is never touched', () async {
      final (_, lp, track, media, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      watched = media;
      await setMic(lp, false);
      expect(order, isEmpty);
      expect(track.isActive, isFalse);
      expect(muteSignals(), [('TR_mic', true)]);
    });

    test('room disconnect under the released mute gives the recorder back', () async {
      final (room, lp, _, media, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      watched = media;
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await setMic(lp, false);
      room.events.emit(RoomDisconnectedEvent());
      await _settle(5);
      expect(m.state.value.status, GravixMusicStatus.idle);
      expect(GravixEngineMicMute.recorderReleased, isFalse, reason: 'the next room must not start without a mic');
      expect(order.last, 'mute(false)');
      expect(order, contains('recorder(restore, waitOpen=false, enabled=false)'));
      expect(GravixMusicVoiceMute.releasedMic, isFalse);
      await m.dispose();
    });

    test('a stopped track (leave) releases the module mute and the recorder with it', () async {
      final (room, lp, track, media, _) = await roomWithMic(stopAudioCaptureOnMute: true);
      watched = media;
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await setMic(lp, false);
      order.clear();
      await track.stop();
      expect(order, ['recorder(restore, waitOpen=false, enabled=false)', 'mute(false)']);
      expect(GravixEngineMicMute.recorderReleased, isFalse);
      await m.dispose();
    });
  });

  group('lifecycle', () {
    test('room disconnect stops and releases the music', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      room.events.emit(RoomDisconnectedEvent());
      await _settle(5);
      expect(m.state.value.status, GravixMusicStatus.idle);
      expect(native.control.last, 'stop');
      expect(GravixMusicVoiceMute.predicate, isNull);
      await m.dispose();
    });

    test('dispose stops the music; the object is unusable after', () async {
      final (room, _, _, _, _) = await roomWithMic();
      final m = music(room);
      await m.start(const GravixMusicSource.file('/a.mp3'));
      await m.dispose();
      expect(native.control.last, 'stop');
      expect(() => m.start(const GravixMusicSource.file('/a.mp3')), throwsStateError);
    });

    test('state value object', () {
      const s = GravixMusicState(status: GravixMusicStatus.paused);
      expect(s.isActive, isTrue);
      expect(s.copyWith(status: GravixMusicStatus.idle).isActive, isFalse);
      expect(const GravixMusicSource.file('/a') == const GravixMusicSource.file('/a'), isTrue);
      expect(const GravixMusicSource.file('/a') == const GravixMusicSource.contentUri('/a'), isFalse);
    });
  });

  // 0.4.12, field 2026-10-06: leaving a room while music played. The music stop
  // gave DTX back by republishing the mic during the disconnect; the publishes
  // failed and a capture started by the republish stayed open after the leave.
  group('leave while music plays (0.4.12)', () {
    late List<String> rec;
    late List<String> clientNative;
    late List<_RecTrack> media;

    setUp(() {
      rec = [];
      clientNative = [];
      media = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('gravix_client'),
        (call) async {
          clientNative.add(call.method);
          return null;
        },
      );
      gravixExplicitRecordingDebugPlatform = PlatformType.android;
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('gravix_client'),
        null,
      );
      gravixExplicitRecordingDebugPlatform = null;
    });

    /// Music on a DTX mic: the session republishes it with DTX off. After
    /// that, [failRestore] refuses every publish (the one giving DTX back and
    /// its fallbacks) and [onRestorePublish] runs on each.
    Future<(Room, LocalParticipant, GravixRoomMusic)> musicOnDtxMic({
      bool failRestore = false,
      void Function()? onRestorePublish,
      bool Function()? held,
    }) async {
      var started = false;
      final (room, lp, track, _, _) = await roomWithMic();
      track.lastPublishOptions = const AudioPublishOptions(dtx: true);
      var sid = 0;
      final m = GravixRoomMusic(
        room,
        pollInterval: const Duration(milliseconds: 10),
        captureTimeout: const Duration(milliseconds: 150),
        fileExists: (_) async => true,
        republishRetryDelay: Duration.zero,
        createMicTrack: (o) async {
          final t = _RecTrack('new-${media.length + 1}');
          media.add(t);
          rec.add('create');
          return LocalAudioTrack(TrackSource.microphone, _FakeStream(), t, o);
        },
        unpublishMicTrack: (s) async {
          rec.add('unpublish $s');
          lp.trackPublications.remove(s);
        },
        publishMicTrack: (t, o) async {
          rec.add('publish dtx=${o.dtx}');
          if (started) {
            onRestorePublish?.call();
            if (failRestore) throw Exception('Failed to publish track');
          }
          t.lastPublishOptions = o;
          lp.addTrackPublication(
            LocalTrackPublication<LocalAudioTrack>(
              participant: lp,
              info: lk_models.TrackInfo(
                sid: 'TR_r${++sid}',
                type: lk_models.TrackType.AUDIO,
                source: lk_models.TrackSource.MICROPHONE,
              ),
              track: t,
            ),
          );
        },
      );
      addTearDown(m.dispose);
      m.gravixMicProfileHeld = held;
      await m.start(const GravixMusicSource.file('/a.mp3'));
      expect(rec, held == null ? ['create', 'unpublish TR_mic', 'publish dtx=false'] : isEmpty);
      started = true;
      rec.clear();
      clientNative.clear();
      return (room, lp, m);
    }

    test('connected: stop gives DTX back (the republish still runs)', () async {
      final (_, lp, m) = await musicOnDtxMic();
      await m.stop();
      expect(rec, ['create', 'unpublish TR_r1', 'publish dtx=true']);
      expect(
        (lp.getTrackPublicationBySource(TrackSource.microphone)?.track as LocalAudioTrack?)?.lastPublishOptions?.dtx,
        isTrue,
      );
    });

    test('stop while the room is leaving: the mixer stops, no republish, no new track', () async {
      final (room, lp, m) = await musicOnDtxMic();
      final sessionMic = lp.getTrackPublicationBySource(TrackSource.microphone)?.track;
      room.gravixMarkLeaving();
      await m.stop();
      expect(native.control.last, 'stop');
      expect(m.state.value.status, GravixMusicStatus.idle);
      expect(rec, isEmpty);
      expect(media.skip(1), isEmpty);
      expect(clientNative.where((c) => c == 'startLocalRecording'), isEmpty);
      // the leave unpublishes and stops it, not the music
      expect(identical(lp.getTrackPublicationBySource(TrackSource.microphone)?.track, sessionMic), isTrue);
    });

    test('stopForLeave (GravixRoomService.disconnect): no republish even while still connected', () async {
      final (_, _, m) = await musicOnDtxMic();
      await m.stopForLeave();
      expect(native.control.last, 'stop');
      expect(rec, isEmpty);
    });

    test('room disconnected event: no republish', () async {
      final (room, _, m) = await musicOnDtxMic();
      room.gravixMarkLeaving();
      room.events.emit(RoomDisconnectedEvent());
      await _settle(5);
      expect(m.state.value.status, GravixMusicStatus.idle);
      expect(rec, isEmpty);
    });

    test('dispose of a leaving room: no republish', () async {
      final (room, _, m) = await musicOnDtxMic();
      room.gravixMarkLeaving();
      await m.dispose();
      expect(rec, isEmpty);
    });

    test('the leave starts during the DTX republish: retries stop, every created track is stopped', () async {
      late Room r;
      final (room, _, m) = await musicOnDtxMic(failRestore: true, onRestorePublish: () => r.gravixMarkLeaving());
      r = room;
      await m.stop();
      expect(rec, ['create', 'unpublish TR_r1', 'publish dtx=true']);
      expect(media, hasLength(2));
      expect(media[1].stopped, isTrue); // the unpublished new track
      expect(clientNative, ['startLocalRecording', 'stopLocalRecording']);
    });

    // singer mode (GravixRoomService.setSingerMode, 2026-11-20) and a session
    test('singer mode on first: the session leaves DTX alone; singer off mid-session hands DTX back to it', () async {
      var singer = true;
      final (_, lp, m) = await musicOnDtxMic(held: () => singer);
      expect(m.gravixSessionActive, isTrue);
      // singer mode turned DTX off itself (its own republish)
      (lp.getTrackPublicationBySource(TrackSource.microphone)!.track as LocalAudioTrack).lastPublishOptions =
          const AudioPublishOptions(dtx: false);
      singer = false;
      final keeps = await m.gravixRetakeMicProfile(
        processingBefore: const AudioProcessingOptions.communication(),
        dtxBefore: true,
        bitrateBefore: 64000,
      );
      expect(keeps, isTrue);
      expect(rec, isEmpty);
      await m.stop();
      expect(rec, ['create', 'unpublish TR_mic', 'publish dtx=true']);
    });

    test('a session first, then singer mode: the hand-over leaves the session nothing to restore', () async {
      final (_, _, m) = await musicOnDtxMic();
      final h = m.gravixHandOverMicProfile();
      expect(h.dtxSwapped, isTrue);
      m.gravixMicProfileHeld = () => true;
      await m.stop();
      expect(rec, isEmpty); // DTX stays off: singer mode owns it now
    });

    test('a republish refused three times (connected): the new track is stopped and released', () async {
      final (_, _, m) = await musicOnDtxMic(failRestore: true);
      await m.stop();
      // wanted (dtx on), then twice the fallback (the session's options)
      expect(rec, ['create', 'unpublish TR_r1', 'publish dtx=true', 'publish dtx=false', 'publish dtx=false']);
      expect(media[1].stopped, isTrue);
      expect(clientNative.where((c) => c == 'startLocalRecording'), hasLength(1));
      expect(clientNative.last, 'stopLocalRecording');
    });
  });
}

class _RecTrack implements rtc.MediaStreamTrack {
  _RecTrack(this.id);
  @override
  final String? id;
  @override
  bool enabled = true;
  bool stopped = false;
  @override
  String? get kind => 'audio';
  @override
  Future<void> stop() async => stopped = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => invocation.isSetter ? null : super.noSuchMethod(invocation);
}

// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// 0.14.0 recordable room audio: a listener plays the room as media (captured
// by screen recorders), a seat goes back to the voice-communication profile
// before its capture opens. Opt-in: the default sends nothing new. The native
// side reports what it really applied; anything else stays on voice.
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/audio/gravix_android_audio_session_owner.dart';
import 'package:gravix_rtc/src/audio/gravix_audio_routing.dart';
import 'package:gravix_rtc/src/audio/gravix_recordable_playout.dart';
import 'package:gravix_rtc/src/room/gravix_room_service.dart';
import 'package:gravix_rtc/src/rtc_core/src/audio/audio_manager.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart';
import 'package:gravix_rtc/src/rtc_core/src/support/platform.dart';

import 'fake_audio_platform.dart';

Map<String, Object?> _ok(bool media) => <String, Object?>{'applied': media ? 'media' : 'voice', 'playout': 'swapped'};

/// The native switch as Dart sees it: what `setAndroidPlayoutProfile` replies.
typedef _Native = Future<Object?> Function(MethodCall call);

void _mockNative(List<MethodCall> calls, {_Native? profile}) {
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(Native.channel, (
    call,
  ) async {
    calls.add(call);
    if (call.method == 'setAndroidPlayoutProfile') {
      if (profile != null) return profile(call);
      return _ok((call.arguments as Map)['media'] == true);
    }
    return null;
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugLkPlatformOverride = null;
    AudioManager.instance.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(Native.channel, null);
  });

  group('GravixRecordablePlayout', () {
    late List<bool> applied;
    late GravixRecordablePlayout p;

    GravixRecordablePlayout make({Map<String, Object?>? Function(bool media)? reply}) => GravixRecordablePlayout(
      apply: (media, owner) async {
        applied.add(media);
        return reply != null ? reply(media) : _ok(media);
      },
      listenerDelay: const Duration(milliseconds: 20),
      musicRetry: const Duration(milliseconds: 20),
      isAndroid: () => true,
    );

    setUp(() {
      applied = <bool>[];
      p = make();
    });

    test('a listener joins on media, a seat on voice', () async {
      await p.enterRoom(seat: false);
      expect(applied, [true]);
      expect(p.mediaNow, isTrue);

      final seat = make();
      await seat.enterRoom(seat: true);
      expect(applied, [true, false]);
      expect(seat.mediaNow, isFalse);
    });

    test('take a seat: voice at once; leave it: media after the delay', () async {
      await p.enterRoom(seat: false);
      await p.toSeat();
      expect(applied, [true, false]);
      p.toListenerSoon();
      expect(applied, [true, false], reason: 'not before the delay');
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(applied, [true, false, true]);
      expect(p.mediaNow, isTrue);
    });

    test('a quick mute / unmute restarts nothing', () async {
      await p.enterRoom(seat: true);
      p.toListenerSoon();
      await p.toSeat();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(applied, [false]);
    });

    test('leave: voice again, and nothing after it', () async {
      await p.enterRoom(seat: false);
      await p.leaveRoom();
      p.toListenerSoon();
      await p.toSeat();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(applied, [true, false]);
      expect(p.inRoom, isFalse);
    });

    test('the newest wish wins while a switch runs', () async {
      final gate = Completer<void>();
      final slow = GravixRecordablePlayout(
        apply: (media, owner) async {
          applied.add(media);
          await gate.future;
          return _ok(media);
        },
        isAndroid: () => true,
      );
      final a = slow.enterRoom(seat: false); // media, in flight
      final b = slow.toSeat(); // voice
      final c = slow.enterRoom(seat: false); // media again: same as the first
      gate.complete();
      await Future.wait([a, b, c]);
      expect(applied, [true]);
      expect(slow.mediaNow, isTrue);
    });

    test('a deferred / failed / unanswered switch is reported as voice', () async {
      for (final reply in <Map<String, Object?>?>[
        {'applied': 'voice', 'playout': 'deferred', 'mediaPlaying': false}, // a local recording's interceptor
        {'applied': 'voice', 'playout': 'failed: IllegalStateException'},
        {'applied': 'voice', 'playout': 'noAudioDeviceModule'},
        null, // no answer / timeout
      ]) {
        final q = make(reply: (_) => reply);
        await q.enterRoom(seat: false);
        expect(q.mediaNow, isFalse, reason: '$reply');
      }
    });

    test('a deferred listener switch is tried again at the next mic off', () async {
      var deferred = true;
      final q = make(reply: (media) => media && deferred ? {'applied': 'voice', 'playout': 'deferred'} : _ok(media));
      await q.enterRoom(seat: false);
      expect(q.mediaNow, isFalse);
      deferred = false; // the local recording ended
      await q.toSeat();
      q.toListenerSoon();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(q.mediaNow, isTrue);
    });

    test('room music refuses media; tried again once the music stopped', () async {
      var music = true;
      final q = make(
        reply: (media) => media && music ? {'applied': 'voice', 'playout': 'refused: music'} : _ok(media),
      );
      await q.enterRoom(seat: false);
      expect(q.mediaNow, isFalse, reason: 'the monitor picked its usage for the voice mode');
      music = false;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(q.mediaNow, isTrue);
      expect(applied.where((m) => m).length, greaterThanOrEqualTo(2));
    });

    test('not Android: nothing', () async {
      final ios = GravixRecordablePlayout(
        apply: (media, owner) async {
          applied.add(media);
          return null;
        },
        isAndroid: () => false,
      );
      await ios.enterRoom(seat: false);
      await ios.toSeat();
      ios.toListenerSoon();
      await ios.leaveRoom();
      expect(applied, isEmpty);
    });
  });

  group('AudioManager media playout (Android)', () {
    late List<MethodCall> calls;
    final owner = Object();

    setUp(() {
      calls = <MethodCall>[];
      debugLkPlatformOverride = PlatformType.android;
      AudioManager.instance.resetForTest();
    });

    test('listener: media usage and MODE_NORMAL, also for the connect apply', () async {
      _mockNative(calls);
      final report = await AudioManager.instance.setAndroidMediaPlayout(true, owner: owner);
      expect(report?['applied'], 'media');
      final args = calls.single.arguments as Map;
      expect(args['media'], isTrue);
      final config = args['configuration'] as Map;
      expect(config['androidAudioMode'], 'normal');
      expect(config['androidAudioAttributesUsageType'], 'media');
      expect(config['androidAudioAttributesContentType'], 'music');
      expect(config['androidAudioStreamType'], 'music');
      expect(AudioManager.instance.androidMediaPlayout, isTrue);

      calls.clear();
      await AudioManager.instance.applyOptionsForConnect();
      final session = calls.firstWhere((c) => c.method == 'configureAndroidAudioSession');
      expect((session.arguments as Map)['androidAudioMode'], 'normal');
      expect((session.arguments as Map)['androidAudioAttributesUsageType'], 'media');
    });

    test('a deferred swap (interceptor during a switch) keeps the session on voice', () async {
      _mockNative(calls, profile: (_) async => {'applied': 'voice', 'playout': 'deferred', 'mediaPlaying': false});
      final report = await AudioManager.instance.setAndroidMediaPlayout(true, owner: owner);
      expect(report?['playout'], 'deferred');
      expect(AudioManager.instance.androidMediaPlayout, isFalse);
      calls.clear();
      await AudioManager.instance.applyOptionsForConnect();
      final session = calls.firstWhere((c) => c.method == 'configureAndroidAudioSession');
      expect((session.arguments as Map)['androidAudioMode'], 'inCommunication');
    });

    test('seat: the voice-communication profile', () async {
      _mockNative(calls);
      await AudioManager.instance.setAndroidMediaPlayout(true, owner: owner);
      calls.clear();
      await AudioManager.instance.setAndroidMediaPlayout(false, owner: owner);
      final args = calls.single.arguments as Map;
      expect(args['media'], isFalse);
      final config = args['configuration'] as Map;
      expect(config['androidAudioMode'], 'inCommunication');
      expect(config['androidAudioAttributesUsageType'], 'voiceCommunication');
      expect(AudioManager.instance.androidMediaPlayout, isFalse);
    });

    test('a native side that never answers (disposed session thread): voice after the timeout', () async {
      _mockNative(calls, profile: (_) => Completer<Object?>().future);
      await AudioManager.instance.setAndroidMediaPlayout(true, owner: owner, timeout: const Duration(milliseconds: 30));
      expect(AudioManager.instance.androidMediaPlayout, isFalse);
      final sw = Stopwatch()..start();
      final report = await AudioManager.instance.setAndroidMediaPlayout(
        false,
        owner: owner,
        timeout: const Duration(milliseconds: 30),
      );
      expect(report, isNull);
      expect(sw.elapsedMilliseconds, lessThan(1000));
    });

    test('two services: one service leaving does not flip the other one', () async {
      _mockNative(calls);
      final a = GravixRecordablePlayout(isAndroid: () => true);
      final b = GravixRecordablePlayout(isAndroid: () => true);
      await a.enterRoom(seat: false);
      await b.enterRoom(seat: false); // b's room now owns the media profile
      calls.clear();
      await a.leaveRoom();
      expect(calls, isEmpty, reason: "a's leave must not switch b's room to voice");
      expect(AudioManager.instance.androidMediaPlayout, isTrue);
      await b.leaveRoom();
      expect((calls.single.arguments as Map)['media'], isFalse);
      expect(AudioManager.instance.androidMediaPlayout, isFalse);
    });

    test('default: the connect apply is the communication profile, as before', () async {
      _mockNative(calls);
      await AudioManager.instance.applyOptionsForConnect();
      expect(calls.where((c) => c.method == 'setAndroidPlayoutProfile'), isEmpty);
      final session = calls.firstWhere((c) => c.method == 'configureAndroidAudioSession');
      expect((session.arguments as Map)['androidAudioMode'], 'inCommunication');
      expect((session.arguments as Map)['androidAudioAttributesUsageType'], 'voiceCommunication');
    });
  });

  group('GravixRoomService(recordableAudio)', () {
    late List<String> log;

    GravixRecordablePlayout recorder() => GravixRecordablePlayout(
      apply: (media, owner) async {
        log.add(media ? 'media' : 'voice');
        return _ok(media);
      },
      listenerDelay: const Duration(milliseconds: 20),
      isAndroid: () => true,
    );

    setUp(() => log = <String>[]);

    test('default off: no profile switch on mic toggles', () async {
      final calls = <MethodCall>[];
      debugLkPlatformOverride = PlatformType.android;
      _mockNative(calls);
      final s = GravixRoomService(applyMic: (enabled) async => log.add('mic $enabled'));
      expect(s.recordableAudio, isFalse);
      await s.setMicEnabled(true);
      await s.setMicEnabled(false);
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(log, ['mic true', 'mic false']);
      expect(calls.where((c) => c.method == 'setAndroidPlayoutProfile'), isEmpty);
      expect(s.recordableRoomAudio, isFalse);
    });

    test('seat: voice before the mic opens; leave the seat: media after the delay', () async {
      final s = GravixRoomService(
        recordableAudio: true,
        recordablePlayout: recorder(),
        applyMic: (enabled) async => log.add('mic $enabled'),
      );
      await s.debugRecordablePlayout.enterRoom(seat: false);
      expect(s.recordableRoomAudio, isTrue, reason: 'a listener plays as media; the session guard stands down');

      await s.setMicEnabled(true);
      expect(log, ['media', 'voice', 'mic true']);
      expect(s.recordableRoomAudio, isFalse, reason: 'on the mic the guard checks MODE_IN_COMMUNICATION again');

      await s.setMicEnabled(false);
      expect(log, ['media', 'voice', 'mic true', 'mic false']);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(log, ['media', 'voice', 'mic true', 'mic false', 'media']);
      expect(s.recordableRoomAudio, isTrue);
    });

    test('a deferred listener switch keeps recordableRoomAudio false (the guard stays on)', () async {
      final s = GravixRoomService(
        recordableAudio: true,
        recordablePlayout: GravixRecordablePlayout(
          apply: (media, owner) async => {'applied': 'voice', 'playout': 'deferred'},
          isAndroid: () => true,
        ),
        applyMic: (enabled) async {},
      );
      await s.debugRecordablePlayout.enterRoom(seat: false);
      expect(s.recordableRoomAudio, isFalse);
    });

    test('a failed mic enable goes back to media', () async {
      final s = GravixRoomService(
        recordableAudio: true,
        recordablePlayout: recorder(),
        applyMic: (enabled) async {
          log.add('mic $enabled');
          if (enabled) throw StateError('permission denied');
        },
      );
      await s.debugRecordablePlayout.enterRoom(seat: false);
      await s.setMicEnabled(true);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(log, ['media', 'voice', 'mic true', 'media']);
      expect(s.isMicMuted.value, isTrue);
    });

    test('the mic still opens when the native switch never answers', () async {
      final calls = <MethodCall>[];
      debugLkPlatformOverride = PlatformType.android;
      _mockNative(calls, profile: (_) => Completer<Object?>().future);
      final s = GravixRoomService(recordableAudio: true, applyMic: (enabled) async => log.add('mic $enabled'));
      unawaited(s.debugRecordablePlayout.enterRoom(seat: false));
      final sw = Stopwatch()..start();
      await s.setMicEnabled(true).timeout(const Duration(seconds: 6));
      expect(log, ['mic true']);
      expect(sw.elapsedMilliseconds, lessThan(5000));
      expect(s.recordableRoomAudio, isFalse);
    });

    group('a failed join', () {
      setUp(() {
        GravixAudioRouting.v2 = false;
        final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        m.setMockMethodCallHandler(const MethodChannel('com.gravitycompile.gravix_rtc/music'), (call) async => true);
        m.setMockMethodCallHandler(const MethodChannel('com.ryanheise.audio_session'), (call) async => null);
        for (final name in const ['com.ryanheise.android_audio_manager', 'com.ryanheise.av_audio_session']) {
          m.setMockMethodCallHandler(
            MethodChannel(name),
            (call) async => switch (call.method) {
              'getDevices' => <dynamic>[],
              'getMode' => 0,
              'isBluetoothScoOn' => false,
              _ => null,
            },
          );
        }
        m.setMockMethodCallHandler(
          const MethodChannel('FlutterWebRTC.Method'),
          (call) async => call.method == 'getSources' ? <String, dynamic>{'sources': <dynamic>[]} : null,
        );
      });

      test('gives the media profile back; a later non-recordable room joins on voice', () async {
        final calls = <MethodCall>[];
        debugLkPlatformOverride = PlatformType.android;
        _mockNative(calls);
        final s = GravixRoomService(
          recordableAudio: true,
          connectRoom: (room, url, token) async => throw StateError('refused'),
          applyMic: (enabled) async {},
        );
        expect(await s.connect(url: 'wss://a.example', token: 't'), isFalse);
        final profiles = calls
            .where((c) => c.method == 'setAndroidPlayoutProfile')
            .map((c) => (c.arguments as Map)['media'])
            .toList();
        expect(profiles.first, isTrue, reason: 'the listener joined on media');
        expect(profiles.last, isFalse, reason: 'the failed join switched back to voice');
        expect(AudioManager.instance.androidMediaPlayout, isFalse);
        expect(s.recordableRoomAudio, isFalse);

        // the next room, without recordableAudio: the connect apply is the voice profile
        calls.clear();
        await AudioManager.instance.applyOptionsForConnect();
        final session = calls.firstWhere((c) => c.method == 'configureAndroidAudioSession');
        expect((session.arguments as Map)['androidAudioMode'], 'inCommunication');
      });
    });
  });

  group('v2 session owner', () {
    Future<int> startMs({required bool media}) async {
      // a session that stays in MODE_NORMAL (the media profile)
      final platform = _NormalModePlatform();
      final owner = GravixAndroidAudioSessionOwner(
        platform: platform,
        modePollInterval: const Duration(milliseconds: 100),
        mediaProfile: () => media,
      );
      final sw = Stopwatch()..start();
      await owner.start('connect');
      return sw.elapsedMilliseconds;
    }

    test('a media listener start does not wait ~500 ms for IN_COMMUNICATION', () async {
      expect(await startMs(media: true), lessThan(200));
      expect(await startMs(media: false), greaterThanOrEqualTo(400), reason: 'the voice profile still waits, as before');
    });
  });
}

class _NormalModePlatform extends FakeAudioPlatform {
  @override
  Future<void> startCommunicationSession() async {
    sessionCalls.add('start');
  }
}

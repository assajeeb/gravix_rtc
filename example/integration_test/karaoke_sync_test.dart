// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// Two-phone karaoke check (gravix_rtc 0.12.0): listener lyric sync accuracy,
// the voice effect staying on while music plays, and the singer's seat
// ripple (server speaking level) during instrumental parts.
//
// Singer phone (ROLE=singer): joins, turns a voice effect on, plays a click
// track (a 120 ms 2 kHz burst at every whole second, silence between) with
// the voice muted in the mix (micVolume 0), logs the effect state and the mix
// route every second.
//
// Listener phone (ROLE=listener): joins, finds the singer, runs an audio
// visualizer on the singer's microphone track (taps the audio this phone
// plays), and at every burst onset logs remotePositionNow(singer): the error
// is that position minus the burst's true position (the nearest whole second).
// Also logs the singer's isSpeaking / audioLevel (the seat ripple).
//
//   flutter test integration_test/karaoke_sync_test.dart -d <device> \
//     --dart-define-from-file=<dir-outside-the-repo>/<role>.json
//   # GX_URL, GX_TOKEN, ROLE (singer|listener), KSECONDS (default 70),
//   # KEFFECT (default ktv), KPOSTMIX (iOS, default true)
//
// Every line is `KTEST ...`; the listener ends with `KTEST summary ...`.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/gravix_rtc.dart';
import 'package:integration_test/integration_test.dart';

const _url = String.fromEnvironment('GX_URL');
const _token = String.fromEnvironment('GX_TOKEN');
const _role = String.fromEnvironment('ROLE', defaultValue: 'singer');
const _seconds = int.fromEnvironment('KSECONDS', defaultValue: 70);
const _effect = String.fromEnvironment('KEFFECT', defaultValue: 'ktv');
const _postMix = bool.fromEnvironment('KPOSTMIX', defaultValue: true);
// a continuous 220 Hz bed under the clicks (-20 dBFS): a song's level for the
// seat-ripple check; the listener then checks speaking, not click onsets
const _bed = bool.fromEnvironment('KBED');

const _music = MethodChannel('com.gravitycompile.gravix_rtc/music');

/// [secs] s, 48 kHz mono: a 120 ms 2 kHz burst (-6 dBFS, 5 ms ramps) at every whole second.
Future<String> _clickWav(int secs) async {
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
  const burst = rate * 120 ~/ 1000, ramp = rate * 5 ~/ 1000;
  for (var i = 0; i < n; i++) {
    final inSec = i % rate;
    var v = 0.0;
    if (inSec < burst) {
      final env = math.min(1.0, math.min(inSec / ramp, (burst - inSec) / ramp));
      v = 16000 * env * math.sin(2 * math.pi * 2000 * i / rate);
    }
    if (_bed) v += 3277 * math.sin(2 * math.pi * 220 * i / rate);
    b.setInt16(44 + i * 2, v.round(), Endian.little);
  }
  final f = File('${Directory.systemTemp.path}/karaoke_clicks_$secs.wav');
  await f.writeAsBytes(b.buffer.asUint8List());
  return f.path;
}

GravixVoiceEffect _fx(String name) =>
    GravixVoiceEffect.values.firstWhere((e) => e.name == name, orElse: () => GravixVoiceEffect.ktv);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('karaoke $_role', (tester) async {
    if (_token.isEmpty) {
      markTestSkipped('GX_TOKEN not set');
      return;
    }
    final t0 = DateTime.now();
    void log(String s) => debugPrint('KTEST +${DateTime.now().difference(t0).inMilliseconds}ms $s');
    await Future<void>.delayed(const Duration(seconds: 3)); // permission grant

    final singer = _role == 'singer';
    final svc = GravixRoomService(
      roomMusic: GravixRoomMusic(null, options: GravixMusicOptions(postEffectMix: _postMix, monitor: false)),
    );
    // ignore: deprecated_member_use (test-fleet tooling: a test fleet url is dialled as given)
    final ok = await svc.connect(url: _url, token: _token, publishMic: singer, media: GravixRoomMedia.audio);
    expect(ok, isTrue, reason: 'join failed');
    final room = svc.room!;
    log('joined role=$_role region=${room.connectedRegion} platform=${Platform.operatingSystem} postMix=$_postMix');
    final music = svc.roomMusic;

    if (singer) {
      final path = await _clickWav(_seconds + 10);
      for (var i = 0; i < 240; i++) {
        if (room.localParticipant?.getTrackPublicationBySource(TrackSource.microphone)?.track != null) break;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      log('mic published=${room.localParticipant?.getTrackPublicationBySource(TrackSource.microphone)?.track != null}');
      final fxOk = await GravixVoiceEffects.instance.set(_fx(_effect));
      log('effect set=$fxOk ${GravixVoiceEffects.instance.state.value}');
      // wait for a listener so the readings have someone to reach
      for (var i = 0; i < 1200 && room.remoteParticipants.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      log('listeners=${room.remoteParticipants.length}');
      await music.start(GravixMusicSource.file(path), trackId: 'clicks', title: 'Click track');
      await music.setMicVolume(0); // the clicks alone reach the room
      final end = DateTime.now().add(const Duration(seconds: _seconds));
      var bypassSeen = 0, samples = 0;
      while (DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(seconds: 1));
        final st = await _music.invokeMethod<Map<Object?, Object?>>('getState');
        final fx = GravixVoiceEffects.instance.state.value;
        samples++;
        if (fx.musicBypass) bypassSeen++;
        log(
          'singer pos=${music.positionNow().inMilliseconds} route=${st?['mixRoute']} delay=${st?['delayFrames'] ?? st?['mixDelay']} '
          'fx=${fx.active.name} bypass=${fx.musicBypass} fxLatency=${fx.latencyMs}',
        );
      }
      log(
        'summary role=singer fxActive=${GravixVoiceEffects.instance.state.value.active.name} bypassSamples=$bypassSeen/$samples',
      );
      await music.stop();
      await GravixVoiceEffects.instance.set(GravixVoiceEffect.none);
      await Future<void>.delayed(const Duration(seconds: 2));
      await svc.disconnect();
      return;
    }

    // ---- listener ----
    room.events
      ..on<TrackSubscribedEvent>((e) => log('event subscribed ${e.participant.identity} ${e.publication.sid}'))
      ..on<TrackSubscriptionExceptionEvent>((e) => log('event subscribeFailed ${e.sid} ${e.reason}'))
      ..on<TrackPublishedEvent>((e) => log('event published ${e.participant.identity} ${e.publication.sid}'))
      ..on<TrackUnpublishedEvent>((e) => log('event unpublished ${e.participant.identity} ${e.publication.sid}'));
    var dataSeen = 0;
    room.events.on<DataReceivedEvent>((e) {
      if (dataSeen++ < 3) log('data topic=${e.topic} from=${e.participant?.identity} body=${String.fromCharCodes(e.data)}');
    });
    RemoteParticipant? sp;
    RemoteAudioTrack? track;
    for (var i = 0; i < 1200; i++) {
      for (final p in room.remoteParticipants.values) {
        final t = p.trackPublications.values
            .where((e) => e.source == TrackSource.microphone)
            .map((e) => e.track)
            .whereType<RemoteAudioTrack>()
            .lastOrNull;
        if (t != null) {
          sp = p;
          track = t;
        }
      }
      if (track != null && music.remoteSingers.isNotEmpty) break;
      if (i % 20 == 0) {
        log(
          'wait remotes=${room.remoteParticipants.values.map((p) => '${p.identity}:${p.trackPublications.values.map((e) => '${e.source.name}/${e.subscribed}/${e.track?.runtimeType}').join(',')}').join(' ')} '
          'track=${track != null} singers=${music.remoteSingers.toList()}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    expect(track, isNotNull, reason: 'no singer track');
    // the singer may republish its mic right after starting (RED / DTX swap):
    // let it settle, then take the live track
    await Future<void>.delayed(const Duration(seconds: 3));
    track =
        sp!.trackPublications.values
            .where((e) => e.source == TrackSource.microphone)
            .map((e) => e.track)
            .whereType<RemoteAudioTrack>()
            .lastOrNull ??
        track;
    log('singer=${sp.identity} singers=${music.remoteSingers.toList()}');
    final viz = createVisualizer(track!, options: const AudioVisualizerOptions(barCount: 7, smoothTransition: false));
    final errors = <int>[];
    var lastOnset = Duration.zero;
    var quietSince = Duration.zero;
    var quiet = true;
    final sw = Stopwatch()..start();
    viz.events.on<AudioVisualizerEvent>((e) {
      final bands = e.event.whereType<num>().map((v) => v.toDouble()).toList();
      if (bands.isEmpty) return;
      final level = bands.reduce(math.max);
      final now = sw.elapsed;
      if (level < 0.05) {
        if (!quiet) quietSince = now;
        quiet = true;
        return;
      }
      if (!quiet ||
          now - quietSince < const Duration(milliseconds: 400) ||
          now - lastOnset < const Duration(milliseconds: 600)) {
        quiet = false;
        return;
      }
      quiet = false;
      lastOnset = now;
      final pos = music.remotePositionNow(sp!.identity);
      if (pos == null) return;
      final truth = (pos.inMilliseconds / 1000).round() * 1000;
      final err = pos.inMilliseconds - truth;
      errors.add(err);
      log(
        'onset pos=${pos.inMilliseconds} truth=$truth err=${err}ms delay=${music.remotePlayoutDelay(sp.identity)?.inMilliseconds}',
      );
    });
    await viz.start();
    final end = DateTime.now().add(const Duration(seconds: _seconds));
    var speakingSamples = 0, samples = 0;
    while (DateTime.now().isBefore(end) && music.remoteSingers.isNotEmpty) {
      await Future<void>.delayed(const Duration(seconds: 1));
      samples++;
      if (sp.isSpeaking) speakingSamples++;
      log('listener speaking=${sp.isSpeaking} level=${sp.audioLevel.toStringAsFixed(3)}');
    }
    await viz.stop();
    errors.sort();
    final n = errors.length;
    String pct(double q) => n == 0 ? '-' : '${errors[math.min(n - 1, (q * n).floor())]}';
    final mean = n == 0 ? 0 : errors.reduce((a, b) => a + b) / n;
    final absMax = n == 0 ? 0 : errors.map((e) => e.abs()).reduce(math.max);
    log(
      'summary role=listener onsets=$n mean=${mean.toStringAsFixed(1)}ms p10=${pct(0.1)} p50=${pct(0.5)} p90=${pct(0.9)} '
      'absMax=$absMax speaking=$speakingSamples/$samples bed=$_bed',
    );
    await svc.disconnect();
    if (_bed) {
      expect(speakingSamples, greaterThan(samples ~/ 2), reason: 'the seat ripple stays off under music');
    } else {
      expect(n, greaterThan(10), reason: 'too few onsets detected');
    }
  });
}

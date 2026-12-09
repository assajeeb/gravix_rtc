// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// One-phone mute check (gravix_rtc 0.12.1): a mute releases the microphone
// and nothing reaches the room while muted.
//
// Someone (or the host machine's speaker) talks next to the phone the whole
// run. The phone joins, publishes its mic and logs every 500 ms the SERVER's
// view of it (LocalParticipant.isSpeaking / audioLevel come from the SFU's
// speaker updates, i.e. what the room receives) and whether the capture runs.
// Phases: unmuted, muted, rapid toggles ending muted, room music started while
// muted, unmute during music, mute during music, music stopped, unmute.
//
//   flutter test integration_test/mute_release_test.dart -d <android> \
//     --dart-define-from-file=<dir-outside-the-repo>/<file>.json   # GX_URL, GX_TOKEN
//
// Every line is `MTEST ...`; it ends with `MTEST summary ...`.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/gravix_rtc.dart';
// ignore: implementation_imports
import 'package:gravix_rtc/src/rtc_core/src/support/native.dart' show Native;
import 'package:integration_test/integration_test.dart';

const _url = String.fromEnvironment('GX_URL');
const _token = String.fromEnvironment('GX_TOKEN');
const _releases = bool.fromEnvironment('MRELEASE', defaultValue: true);
// 0.12.2: a mute during music keeps the music for the room, recorder closed
// (GravixMusicOptions.continueWhileMicReleased); false = the 0.12.1 run
const _musicReleased = bool.fromEnvironment('MMUSICREL', defaultValue: true);

/// [secs] s of a 440 Hz tone at -12 dBFS, 48 kHz mono.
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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('mute releases the mic', (tester) async {
    if (_token.isEmpty) {
      markTestSkipped('GX_TOKEN not set');
      return;
    }
    final t0 = DateTime.now();
    void log(String s) => debugPrint(
      'MTEST +${DateTime.now().difference(t0).inMilliseconds}ms wall=${DateTime.now().millisecondsSinceEpoch} $s',
    );
    await Future<void>.delayed(const Duration(seconds: 3)); // permission grant

    final svc = GravixRoomService(
      muteReleasesMic: _releases,
      roomMusic: GravixRoomMusic(
        null,
        options: const GravixMusicOptions(monitor: false, continueWhileMicReleased: _musicReleased),
      ),
    );
    // ignore: deprecated_member_use (test-fleet tooling: a test fleet url is dialled as given)
    final ok = await svc.connect(url: _url, token: _token, publishMic: true, media: GravixRoomMedia.audio);
    expect(ok, isTrue, reason: 'join failed');
    final room = svc.room!;
    final lp = room.localParticipant!;
    for (var i = 0; i < 120 && lp.getTrackPublicationBySource(TrackSource.microphone)?.track == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    log('joined region=${room.connectedRegion} release=$_releases');

    final results = <String, ({int speaking, int samples, int captureOn})>{};
    Future<void> phase(String name, Duration d) async {
      log('phase $name');
      var speaking = 0, samples = 0, captureOn = 0;
      final end = DateTime.now().add(d);
      while (DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        final t = lp.getTrackPublicationBySource(TrackSource.microphone)?.track;
        samples++;
        // the SFU's speaker update lags up to ~1 s (longer with music): skip 2 samples
        if (lp.isSpeaking && samples > 2) speaking++;
        if (t?.isActive ?? false) captureOn++;
        // ignore: invalid_use_of_internal_member
        final rec = await Native.recorderNativeState();
        log(
          '$name speaking=${lp.isSpeaking} level=${lp.audioLevel.toStringAsFixed(3)} '
          'muted=${svc.isMicMuted.value} capture=${t?.isActive} trackMuted=${t?.muted} '
          'rec=${rec == null ? '?' : rec.entries.where((e) => e.value).map((e) => e.key).join('+')}',
        );
      }
      results[name] = (speaking: speaking, samples: samples, captureOn: captureOn);
    }

    await phase('A_unmuted', const Duration(seconds: 10));
    await svc.setMicEnabled(false);
    await phase('B_muted', const Duration(seconds: 10));
    for (var i = 0; i < 5; i++) {
      await svc.setMicEnabled(true);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await svc.setMicEnabled(false);
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    await phase('C_after_toggles_muted', const Duration(seconds: 10));
    final music = svc.roomMusic;
    await music.start(GravixMusicSource.file(await _toneWav(120)), trackId: 'tone');
    await phase('D_music_started_while_muted', const Duration(seconds: 10));
    final unmuteAt = DateTime.now();
    await svc.setMicEnabled(true);
    log('unmute took ${DateTime.now().difference(unmuteAt).inMilliseconds}ms');
    await phase('E_unmuted_music', const Duration(seconds: 8));
    await svc.setMicEnabled(false);
    await phase('F_muted_during_music', const Duration(seconds: 10));
    await music.stop();
    await phase('G_music_stopped_muted', const Duration(seconds: 6));
    final unmute2 = DateTime.now();
    await svc.setMicEnabled(true);
    log('unmute took ${DateTime.now().difference(unmute2).inMilliseconds}ms');
    await phase('H_unmuted', const Duration(seconds: 8));
    await svc.setMicEnabled(false);
    await Future<void>.delayed(const Duration(seconds: 1));
    await svc.disconnect();

    String r(String k) => '${results[k]!.speaking}/${results[k]!.samples} cap=${results[k]!.captureOn}';
    log('summary release=$_releases ${results.keys.map((k) => '$k=${r(k)}').join(' ')}');
    // what the room received while muted: the speaking flag is the server's
    // (the first 1 s of each phase is not counted, see phase())
    // 0.12.2: with the music kept under the mute (D, F) the room hears the song (the SFU's
    // speaker flag is the music then); the recorder being closed is the OS check of
    // run_redmi.sh (dumpsys inputs / appops), the voice-silence proof
    // (Android only: iOS has no voice-only mute, a mute silences the music there)
    final musicKept = _releases && _musicReleased && Platform.isAndroid;
    for (final k in [
      'B_muted',
      'C_after_toggles_muted',
      if (!musicKept) 'D_music_started_while_muted',
      if (!musicKept) 'F_muted_during_music',
      'G_music_stopped_muted',
    ]) {
      expect(results[k]!.speaking, lessThanOrEqualTo(1), reason: '$k: the room heard the muted mic');
      // (rollback: music started while muted keeps a capture under the module mute, voice zeroed and
      // the music held, as 0.12.1 did; the room hears nothing, checked above)
      final heldForMusic = !_musicReleased && Platform.isAndroid && k == 'D_music_started_while_muted';
      if (_releases && !heldForMusic) expect(results[k]!.captureOn, 0, reason: '$k: the capture runs while muted');
    }
    if (musicKept) {
      for (final k in ['D_music_started_while_muted', 'F_muted_during_music']) {
        expect(results[k]!.speaking, greaterThan(3), reason: '$k: the room did not get the music under the mute');
      }
    }
    expect(results['A_unmuted']!.speaking, greaterThan(5), reason: 'nobody talked: the run proves nothing');
    expect(results['H_unmuted']!.speaking, greaterThan(3), reason: 'the unmute was not heard');
  });
}

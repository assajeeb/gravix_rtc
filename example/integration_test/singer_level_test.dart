// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// On-device singer level check (0.11.4): the real microphone through Gravix NS
// (RNNoise, as the field runs), optionally in singer mode (our chain bypassed,
// WebRTC voice processing off, MIC source), Opus with DTX on to a loopback
// peer. Play the stimulus from a speaker after `SLTEST ready`; with
// `adb shell setprop debug.gravix.capdump 1` the pre/post capture is dumped too.
//
//   flutter test integration_test/singer_level_test.dart -d <device> \
//     --dart-define=SINGER=true|false [--dart-define=SLSECONDS=60]
//
// Lines: `SLTEST t=<s> lv=<received dB x10 per 100 ms> ns=<nsStats>` each second.
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:gravix_rtc/gravix_rtc.dart';
import 'package:integration_test/integration_test.dart';

const _singer = bool.fromEnvironment('SINGER');
const _seconds = int.fromEnvironment('SLSECONDS', defaultValue: 60);

Future<double?> _inLevel(rtc.RTCPeerConnection pc) async {
  for (final r in await pc.getStats()) {
    if (r.type == 'inbound-rtp' && r.values['kind'] == 'audio') {
      return (r.values['audioLevel'] as num?)?.toDouble();
    }
  }
  return null;
}

rtc.RTCSessionDescription _dtx(rtc.RTCSessionDescription d) =>
    rtc.RTCSessionDescription(d.sdp!.replaceAll('useinbandfec=1', 'useinbandfec=1;usedtx=1'), d.type);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('singer level (received + native levels)', (tester) async {
    await Future<void>.delayed(const Duration(seconds: 4)); // permission grant
    final ns = GravixNoiseSuppression.instance;
    final st = await ns.configure(
      const GravixNoiseSuppressionOptions().copyWith(mode: GravixNoiseSuppressionMode.standard),
    );
    debugPrint('SLTEST ns=$st singer=$_singer');
    final track = await LocalAudioTrack.create();
    await track.start();
    final a = await rtc.createPeerConnection(<String, dynamic>{});
    final b = await rtc.createPeerConnection(<String, dynamic>{});
    a.onIceCandidate = (c) => b.addCandidate(c);
    b.onIceCandidate = (c) => a.addCandidate(c);
    await a.addTrack(track.mediaStreamTrack, track.mediaStream);
    final offer = await a.createOffer(<String, dynamic>{});
    await a.setLocalDescription(offer);
    await b.setRemoteDescription(_dtx(offer));
    final answer = await b.createAnswer(<String, dynamic>{});
    await b.setLocalDescription(answer);
    await a.setRemoteDescription(_dtx(answer));
    for (var i = 0; i < 40 && a.connectionState != rtc.RTCPeerConnectionState.RTCPeerConnectionStateConnected; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    if (_singer) {
      const o = GravixSingerOptions();
      // ignore: experimental_member_use
      await track.setAudioProcessingOptions(o.processing);
      final r = await GravixNoiseNative.setSingerMode(true, o.captureSource.name);
      debugPrint('SLTEST singerMode=$r');
    }
    await Future<void>.delayed(const Duration(seconds: 3)); // the recorder restart (MIC source)
    debugPrint('SLTEST ready peers=${a.connectionState}');
    final sw = Stopwatch()..start();
    final lv = <int>[];
    while (sw.elapsed.inSeconds < _seconds) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final l = await _inLevel(b);
      lv.add(l == null || l <= 0 ? -900 : (200 * math.log(l) / math.ln10).round()); // dB x10
      if (lv.length == 10) {
        final s = await GravixNoiseNative.getState(); // 0.11.4: Android answers (flat nsStats map)
        debugPrint('SLTEST t=${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)} lv=${lv.join(',')} ns=$s');
        lv.clear();
      }
    }
    if (_singer) await GravixNoiseNative.setSingerMode(false, 'keep');
    await a.close();
    await b.close();
    await track.stop();
    await track.dispose();
    debugPrint('SLTEST done');
    await Future<void>.delayed(const Duration(seconds: 20)); // run.sh pulls the capdump
  });
}

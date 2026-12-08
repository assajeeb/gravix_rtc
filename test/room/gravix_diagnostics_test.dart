import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_join_timeline.dart' show GravixStat;
import 'package:gravix_rtc/src/room/gravix_diagnostics.dart';

GravixStat st(String id, String type, Map<String, Object?> v) =>
    (id: id, type: type, timestampUs: null, values: Map<dynamic, dynamic>.from(v));

List<GravixStat> pubStats(int bytesF) => [
  st('T', 'transport', {'selectedCandidatePairId': 'CP'}),
  st('CP', 'candidate-pair', {
    'localCandidateId': 'L',
    'currentRoundTripTime': 0.045,
    'availableOutgoingBitrate': 1800000,
  }),
  st('L', 'local-candidate', {'protocol': 'udp', 'candidateType': 'host', 'address': '10.0.0.2'}),
  st('C1', 'codec', {'mimeType': 'video/H264'}),
  st('MS', 'media-source', {'kind': 'video', 'width': 960, 'height': 540, 'framesPerSecond': 29}),
  st('OF', 'outbound-rtp', {
    'kind': 'video',
    'rid': 'f',
    'codecId': 'C1',
    'frameWidth': 960,
    'frameHeight': 540,
    'framesPerSecond': 28,
    'bytesSent': bytesF,
    'encoderImplementation': 'MediaCodec',
    'powerEfficientEncoder': true,
    'qualityLimitationReason': 'none',
    'nackCount': 3,
    'pliCount': 1,
  }),
  st('OQ', 'outbound-rtp', {
    'kind': 'video',
    'rid': 'q',
    'codecId': 'C1',
    'frameWidth': 320,
    'frameHeight': 180,
    'framesPerSecond': 28,
  }),
  st('RF', 'remote-inbound-rtp', {'kind': 'video', 'localId': 'OF', 'fractionLost': 0.02}),
  st('OA', 'outbound-rtp', {'kind': 'audio', 'bytesSent': 1000}),
  st('RA', 'remote-inbound-rtp', {'kind': 'audio', 'localId': 'OA', 'fractionLost': 0}),
];

// Android flutter_webrtc hands some values over as strings: parse them too.
final subStats = [
  st('IV', 'inbound-rtp', {
    'kind': 'video',
    'trackIdentifier': 'trk-v',
    'frameWidth': '640',
    'frameHeight': '360',
    'framesPerSecond': '24',
    'packetsLost': '1',
    'packetsReceived': '99',
    'framesDropped': 2,
    'freezeCount': 0,
  }),
  st('IA', 'inbound-rtp', {
    'kind': 'audio',
    'trackIdentifier': 'trk-a',
    'packetsLost': 0,
    'packetsReceived': 100,
    'concealedSamples': 960,
    'totalSamplesReceived': 9600,
    'jitter': 0.012,
  }),
];

void main() {
  test('reads path, camera, layers, codec, encoder, loss and viewers; no address', () {
    final mem = <String, ({double bytes, int atMs})>{};
    gravixDiagnosticsFrom(pubStats(0), subStats, mem, DateTime.fromMillisecondsSinceEpoch(1000));
    final s = gravixDiagnosticsFrom(
      pubStats(250000),
      subStats,
      mem,
      DateTime.fromMillisecondsSinceEpoch(3000),
      trackOwners: {'trk-v': 'host1', 'trk-a': 'host1'},
    );
    expect(s.rttMs, 45);
    expect(s.transport, 'udp');
    expect(s.availableUplinkKbps, 1800);
    expect([s.cameraWidth, s.cameraHeight, s.cameraFps], [960, 540, 29]);
    expect(s.videoCodec, 'video/H264');
    final f = s.videoLayers.first;
    expect([f.rid, f.width, f.fps, f.kbps, f.hardware, f.lossPct, f.nacks], ['f', 960, 28, 1000, true, 2, 3]);
    expect(s.videoLayers[1].rid, 'q');
    expect(s.audioOutLossPct, 0);
    expect(s.inboundVideo.first.participant, 'host1');
    expect(s.inboundVideo.first.fps, 24);
    expect(s.inboundVideo.first.lossPct, 1);
    expect(s.inboundAudio.first.concealedPct, 10);
    expect(s.inboundAudio.first.jitterMs, 12);
    expect(s.warnings, hasLength(1));
    expect(s.warnings.first, contains('concealed'));
    expect(jsonEncode(s.toJson()) + s.toLine(), isNot(contains('10.0.0.2')));
  });

  test('flags CPU limit, software VP8, slow camera, frame drop, loss, TCP (same text as RN)', () {
    final s = gravixDiagnosticsFrom(
      [
        st('CP', 'candidate-pair', {
          'nominated': 'true',
          'state': 'succeeded',
          'localCandidateId': 'L',
          'currentRoundTripTime': 0.4,
        }),
        st('L', 'local-candidate', {'protocol': 'tcp', 'candidateType': 'host'}),
        st('C', 'codec', {'mimeType': 'video/VP8'}),
        st('MS', 'media-source', {'kind': 'video', 'width': 720, 'height': 405, 'framesPerSecond': 12}),
        st('O', 'outbound-rtp', {
          'kind': 'video',
          'codecId': 'C',
          'frameWidth': 720,
          'frameHeight': 405,
          'framesPerSecond': 6,
          'encoderImplementation': 'libvpx',
          'qualityLimitationReason': 'cpu',
        }),
        st('R', 'remote-inbound-rtp', {'kind': 'video', 'localId': 'O', 'fractionLost': 0.08}),
      ],
      const [],
      {},
      DateTime(2026),
    );
    final all = s.warnings.join('\n');
    expect(s.videoLayers.first.hardware, isFalse);
    for (final t in ['CPU-limited', 'software', 'only 12 fps', 'sends 6 fps', '8%', '400 ms', 'TCP']) {
      expect(all, contains(t));
    }
  });

  test('single peer connection: received media on the publisher connection is read', () {
    final s = gravixDiagnosticsFrom(subStats, const [], {}, DateTime(2026));
    expect(s.inboundVideo, hasLength(1));
    expect(s.inboundAudio, hasLength(1));
  });

  test('gravixRedact removes URLs, IPs and host names', () {
    final out = gravixRedact(
      'could not connect to wss://media.example.net/rtc?x=1 (203.0.113.9:7881), turn sgp1-node1.example.com, [2001:db8::1]',
    );
    expect(out, isNot(matches(RegExp(r'example\.net|203\.0|example\.com|2001'))));
    expect(out, allOf(contains('<url>'), contains('<ip>'), contains('<host>')));
  });

  testWidgets('samples only while listened to and connected; errors kept redacted', (tester) async {
    final connected = ValueNotifier<bool>(true);
    var reads = 0;
    final d = GravixDiagnostics(() async {
      reads++;
      return (publisher: pubStats(reads * 1000), subscriber: <GravixStat>[], owners: <String, String>{});
    }, connected: connected);
    await tester.pump(const Duration(seconds: 10));
    expect(reads, 0);
    void l() {}
    d.addListener(l);
    await tester.pump();
    expect(reads, 1);
    d.reportError('signal failed: https://signal.example.net/rtc');
    await tester.pump(const Duration(seconds: 2));
    expect(reads, 2);
    expect(d.value!.errors.single.message, isNot(contains('example.net')));
    connected.value = false;
    await tester.pump(const Duration(seconds: 10));
    expect(reads, 2);
    connected.value = true;
    await tester.pump();
    expect(reads, 3);
    d.removeListener(l);
    await tester.pump(const Duration(seconds: 10));
    expect(reads, 3);
    d.dispose();
    connected.dispose();
  });

  testWidgets('overlay renders the snapshot (debug build)', (tester) async {
    final connected = ValueNotifier<bool>(true);
    final d = GravixDiagnostics(
      () async => (publisher: pubStats(1), subscriber: <GravixStat>[], owners: <String, String>{}),
      connected: connected,
    );
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: GravixDiagnosticsOverlay(diagnostics: d),
      ),
    );
    await tester.pump();
    expect(find.textContaining('rtt 45 ms'), findsOneWidget);
    expect(find.textContaining('camera/beauty 960x540'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    d.dispose();
    connected.dispose();
  });

  group('received video freeze / dropped deltas', () {
    List<GravixStat> inv(Map<String, Object?> v) =>
        [st('IV', 'inbound-rtp', {'kind': 'video', 'trackIdentifier': 'trk-v', ...v})];
    GravixDiagnosticsSnapshot at(Map<String, ({double bytes, int atMs})> mem, int sec, Map<String, Object?> v) =>
        gravixDiagnosticsFrom(const [], inv(v), mem, DateTime.fromMillisecondsSinceEpoch(sec * 1000));
    String joined(GravixDiagnosticsSnapshot s) => s.warnings.join('\n');

    test('first sample never warns, even with freezeCount already 5', () {
      final s = at({}, 1, {'freezeCount': 5, 'framesDropped': 90, 'framesReceived': 100});
      expect(s.inboundVideo.single.freezesNew, isNull);
      expect(s.inboundVideo.single.droppedPct, isNull);
      expect(joined(s), isNot(contains('froze')));
      expect(joined(s), isNot(contains('dropped before display')));
    });

    test('freeze increase warns, singular and plural', () {
      final mem = <String, ({double bytes, int atMs})>{};
      at(mem, 1, {'freezeCount': 5});
      final a = at(mem, 3, {'freezeCount': 7});
      expect(a.inboundVideo.single.freezesNew, 2);
      expect(joined(a), contains('Received video froze 2 times since the last check (lost packets or a slow decoder).'));
      final b = at(mem, 5, {'freezeCount': 8});
      expect(joined(b), contains('Received video froze 1 time since the last check'));
      expect(joined(b), isNot(contains('1 times')));
      expect(joined(at(mem, 7, {'freezeCount': 8})), isNot(contains('froze')));
    });

    test('dropped percentage needs >=30 frames and >=10%', () {
      final mem = <String, ({double bytes, int atMs})>{};
      at(mem, 1, {'framesDropped': 0, 'framesReceived': 0});
      final a = at(mem, 3, {'framesDropped': 6, 'framesReceived': 50});
      expect(a.inboundVideo.single.droppedPct, 12);
      expect(joined(a), contains('Received video: 12% of frames were dropped before display (the decoder or rendering is too slow).'));
      final b = at(mem, 5, {'framesDropped': 7, 'framesReceived': 150});
      expect(b.inboundVideo.single.droppedPct, 1);
      expect(joined(b), isNot(contains('dropped before display')));
      final c = at(mem, 7, {'framesDropped': 17, 'framesReceived': 170}); // 10 of 20 frames
      expect(c.inboundVideo.single.droppedPct, isNull);
      expect(joined(c), isNot(contains('dropped before display')));
    });

    test('Android string values are parsed', () {
      final mem = <String, ({double bytes, int atMs})>{};
      at(mem, 1, {'freezeCount': '1', 'framesDropped': '0', 'framesReceived': '0'});
      final s = at(mem, 3, {'freezeCount': '3', 'framesDropped': '10', 'framesReceived': '60'});
      expect(s.inboundVideo.single.freezesNew, 2);
      expect(s.inboundVideo.single.droppedPct, 17);
    });
  });
}

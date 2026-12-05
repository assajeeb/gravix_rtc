// Copyright Gravity Compile, Inc. Apache 2.0.
//
// connect() after a start-up measurement (parity with React 0.5.0, 2026-09-27):
// a token minted by the app's own backend carries no region list, and the join
// still goes to the measured nearest region -- with no probe on the join path.

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/gravix_rtc.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart';

const sgp = GravixRegionUrl(region: 'sgp1', url: 'wss://rtc-sgp1.example.com');
const blr = GravixRegionUrl(region: 'blr1', url: 'wss://rtc-blr1.example.com');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> probes;

  setUp(() {
    gravixClearRegionMeasurement();
    probes = <String>[];
    for (final name in const [
      'com.ryanheise.audio_session',
      'com.ryanheise.android_audio_manager',
      'com.ryanheise.av_audio_session',
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        MethodChannel(name),
        (call) async => switch (call.method) {
          'getDevices' => <dynamic>[],
          'getMode' => 0,
          'isBluetoothScoOn' => false,
          _ => null,
        },
      );
    }
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('FlutterWebRTC.Method'),
      (call) async => call.method == 'getSources' ? <String, dynamic>{'sources': <dynamic>[]} : null,
    );
  });

  GravixRoomService service(List<String> connected) => GravixRoomService(
    regionProber: GravixRegionProber(probe: (url) async => probes.add(url)),
    regionDecisionCache: GravixRegionDecisionCache(),
    connectRoom: (room, url, token) async => connected.add(url),
  );

  Future<void> measureBlrFastest() => gravixMeasureRegions(
    regionUrls: const [sgp, blr],
    sampler: (r) async => Duration(milliseconds: r.region == 'blr1' ? 30 : 90),
  );

  test('a token with no region list joins the measured region, no probe', () async {
    await measureBlrFastest();
    final connected = <String>[];
    expect(await service(connected).connect(url: sgp.url, token: 'opaque'), isTrue);
    expect(connected, [blr.url]);
    expect(probes, isEmpty);
  });

  test('a url outside the measured regions is never redirected', () async {
    await measureBlrFastest();
    final connected = <String>[];
    const other = 'wss://my-own-server.example.org';
    expect(await service(connected).connect(url: other, token: 'opaque'), isTrue);
    expect(connected, [other]);
  });

  test('without a measurement the connect is unchanged', () async {
    final connected = <String>[];
    expect(await service(connected).connect(url: sgp.url, token: 'opaque'), isTrue);
    expect(connected, [sgp.url]);
  });

  // Field 2026-10-27: token url doh1 (audio-only), not in the shortlist so never
  // measured, no region list: a video join must not dial doh1.
  test('a video join with an unmeasured audio-only token url joins the measured video region', () async {
    const doh = GravixRegionUrl(region: 'doh1', url: 'wss://rtc-doh1.example.com', media: ['audio']);
    // 0.12.4: blr1 beats home sgp1 with no anchor yet: the first run holds sgp1 (a vote), the
    // confirm run moves (GravixRegionHomeGuard.confirmWithoutAnchor)
    final store = GravixMemoryRegionListStore();
    for (var i = 0; i < 2; i++) {
      await gravixMeasureRegions(
        regionsUrl: 'https://gw.example.com/v1/regions',
        fetchDirectory: (_) async => const GravixRegionDirectory(regions: [doh, sgp, blr], shortlist: ['sgp1', 'blr1']),
        sampler: (r) async => Duration(milliseconds: r.region == 'blr1' ? 30 : 90),
        store: store,
        networkType: () async => 'unknown',
      );
    }
    final video = <String>[];
    expect(await service(video).connect(url: doh.url, token: 'opaque', media: GravixRoomMedia.video), isTrue);
    expect(video, [blr.url]);
    // 0.12.5 (owner 2026-12-06): the SDK chooses for the audio join too; an unmeasured
    // fleet url does not keep it. Rollback: it stays on the token url.
    addTearDown(GravixRegionHomeGuard.restoreDefaults);
    final audio = <String>[];
    expect(await service(audio).connect(url: doh.url, token: 'opaque', media: GravixRoomMedia.audio), isTrue);
    expect(audio, [blr.url]);
    GravixRegionHomeGuard.fleetUrlIsFallback = false;
    final audioBefore = <String>[];
    expect(await service(audioBefore).connect(url: doh.url, token: 'opaque', media: GravixRoomMedia.audio), isTrue);
    expect(audioBefore, [doh.url]);
    final videoBefore = <String>[];
    expect(await service(videoBefore).connect(url: doh.url, token: 'opaque', media: GravixRoomMedia.video), isTrue);
    expect(videoBefore, [blr.url]);
    expect(probes, isEmpty);
  });

  // 0.9.0 (2026-11-08), field, Tuki: a Doha viewer of a dac1 room joined dac1 (~320 ms): the
  // start-up run that would have said doh1 (~20 ms) was still in flight.
  group('0.9.0: the connect waits for the start-up measurement', () {
    const doh = GravixRegionUrl(region: 'doh1', url: 'wss://rtc-doh1.example.com');
    const dac = GravixRegionUrl(region: 'dac1', url: 'wss://rtc-dac1.example.com');
    GravixRegionMeasurementHandle? handle;
    tearDown(() => handle?.stop());

    GravixRegionMeasurementHandle start(Completer<void> gate) => handle = gravixStartRegionMeasurement(
      regionsUrl: 'https://gw.example.com/v1/regions',
      fetchDirectory: (_) async => GravixRegionDirectory.fromJson({
        'regions': [
          {'region': 'doh1', 'url': doh.url, 'est_rtt_ms': 20},
          {'region': 'dac1', 'url': dac.url, 'est_rtt_ms': 320},
        ],
        'shortlist': ['doh1', 'dac1'],
      }),
      sampler: (r) async {
        await gate.future;
        return Duration(milliseconds: r.region == 'doh1' ? 20 : 320);
      },
      store: GravixMemoryRegionListStore(),
      watchNetwork: false,
      refresh: Duration.zero,
      budget: const Duration(seconds: 5),
      networkType: () async => 'wifi',
      networkKey: () async => 'wifi',
    );

    GravixRoomService waiting(List<String> connected, Duration wait) => GravixRoomService(
      regionProber: GravixRegionProber(probe: (url) async => probes.add(url)),
      regionDecisionCache: GravixRegionDecisionCache(),
      connectRoom: (room, url, token) async => connected.add(url),
      regionWait: wait,
    );

    test('a run in flight is waited for: the viewer joins doh1, not its home dac1', () async {
      final gate = Completer<void>();
      start(gate);
      Timer(const Duration(milliseconds: 100), gate.complete);
      final connected = <String>[];
      expect(
        await waiting(connected, const Duration(seconds: 2)).connect(url: dac.url, token: 'opaque', homeRegion: 'dac1'),
        isTrue,
      );
      expect(connected, [doh.url]);
    });

    test('past the bound: the est_rtt_ms fallback dials doh1', () async {
      final gate = Completer<void>();
      start(gate);
      final connected = <String>[];
      expect(
        await waiting(
          connected,
          const Duration(milliseconds: 150),
        ).connect(url: dac.url, token: 'opaque', homeRegion: 'dac1'),
        isTrue,
      );
      expect(connected, [doh.url]);
      gate.complete();
    });

    test('a fresh measurement that never probed the home region (not in the shortlist): the measured best', () async {
      await gravixMeasureRegions(
        regionsUrl: 'https://gw.example.com/v1/regions',
        fetchDirectory: (_) async => const GravixRegionDirectory(regions: [doh, dac], shortlist: ['doh1']),
        sampler: (r) async => const Duration(milliseconds: 20),
        store: GravixMemoryRegionListStore(),
        networkType: () async => 'wifi',
      );
      expect(gravixRegionMeasurement()?.regions.map((r) => r.region), ['doh1']);
      final viewer = <String>[];
      expect(await waiting(viewer, Duration.zero).connect(url: dac.url, token: 'opaque', homeRegion: 'dac1'), isTrue);
      expect(viewer, [doh.url]);
      // 0.12.5 (owner 2026-12-06): a host too; its fleet url is only the last fallback
      addTearDown(GravixRegionHomeGuard.restoreDefaults);
      final host = <String>[];
      expect(await waiting(host, Duration.zero).connect(url: dac.url, token: 'opaque'), isTrue);
      expect(host, [doh.url], reason: 'the measured best');
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      final hostBefore = <String>[];
      expect(await waiting(hostBefore, Duration.zero).connect(url: dac.url, token: 'opaque'), isTrue);
      expect(hostBefore, [dac.url], reason: 'rollback: a host keeps its own url');
    });

    test('a host (no home region) with nothing measured: the nearest region (0.12.5); rollback: its url', () async {
      addTearDown(GravixRegionHomeGuard.restoreDefaults);
      final gate = Completer<void>();
      start(gate);
      final connected = <String>[];
      expect(
        await waiting(connected, const Duration(milliseconds: 150)).connect(url: dac.url, token: 'opaque'),
        isTrue,
      );
      expect(connected, [doh.url]);
      GravixRegionHomeGuard.fleetUrlIsFallback = false;
      final before = <String>[];
      expect(await waiting(before, const Duration(milliseconds: 150)).connect(url: dac.url, token: 'opaque'), isTrue);
      expect(before, [dac.url]);
      gate.complete();
    });
  });
}

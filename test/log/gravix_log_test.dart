import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/gravix_log.dart';

void main() {
  final printed = <String?>[];
  late DebugPrintCallback saved;
  setUp(() {
    saved = debugPrint;
    printed.clear();
    debugPrint = (String? m, {int? wrapWidth}) => printed.add(m);
  });
  tearDown(() {
    debugPrint = saved;
    GravixLog.reset();
  });

  test('a test (non-release) build defaults to info', () {
    GravixLog.reset();
    expect(GravixLog.level, GravixLogLevel.info);
    gravixDebugPrint('a');
    gravixDebugPrint('b', at: GravixLogLevel.debug);
    expect(printed, ['a']);
  });

  test('off prints nothing; debug prints everything; levels order', () {
    GravixLog.level = GravixLogLevel.off;
    gravixDebugPrint('x');
    gravixDebugPrint('y', at: GravixLogLevel.error);
    expect(printed, isEmpty);
    GravixLog.level = GravixLogLevel.warn;
    gravixDebugPrint('info-no');
    gravixDebugPrint('warn-yes', at: GravixLogLevel.warn);
    gravixDebugPrint('err-yes', at: GravixLogLevel.error);
    expect(printed, ['warn-yes', 'err-yes']);
    GravixLog.level = GravixLogLevel.debug;
    gravixDebugPrint('d', at: GravixLogLevel.debug);
    expect(printed.last, 'd');
    expect(GravixLog.allows(GravixLogLevel.off), isFalse);
  });

  group('native log gate (Android)', () {
    const channel = MethodChannel('gravix.cloud/fast_connect');
    final calls = <MethodCall>[];
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      calls.clear();
      GravixLog.reset();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return null;
      });
    });
    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    });

    test('setting the level sends its index once per change', () async {
      GravixLog.level = GravixLogLevel.debug;
      GravixLog.level = GravixLogLevel.debug;
      GravixLog.level = GravixLogLevel.off;
      await Future<void>.delayed(Duration.zero);
      expect(calls.map((c) => c.method), ['setLogLevel', 'setLogLevel']);
      expect(calls.map((c) => c.arguments), [GravixLogLevel.debug.index, GravixLogLevel.off.index]);
    });

    test('the first log decision sends the default level', () async {
      gravixDebugPrint('a');
      gravixDebugPrint('b');
      await Future<void>.delayed(Duration.zero);
      expect(calls, hasLength(1));
      // The build default: native ignores it once any isolate set a level.
      expect(calls.single.method, 'setDefaultLogLevel');
      expect(calls.single.arguments, GravixLogLevel.info.index);
    });

    test('an explicit level equal to the default is still sent as explicit', () async {
      gravixDebugPrint('a'); // default info sent
      GravixLog.level = GravixLogLevel.info;
      GravixLog.level = GravixLogLevel.info;
      gravixDebugPrint('b');
      await Future<void>.delayed(Duration.zero);
      expect(calls.map((c) => c.method), ['setDefaultLogLevel', 'setLogLevel']);
    });

    test('no plugin: setting the level does not throw', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      GravixLog.level = GravixLogLevel.warn;
      await Future<void>.delayed(Duration.zero);
      expect(GravixLog.level, GravixLogLevel.warn);
    });

    test('iOS: the level is sent', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        GravixLog.level = GravixLogLevel.debug;
        await Future<void>.delayed(Duration.zero);
        expect(calls.map((c) => c.method), ['setLogLevel']);
        expect(calls.single.arguments, GravixLogLevel.debug.index);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    test('applyEngineLogGate: the level goes first, then the engine gate', () async {
      expect(await GravixLog.applyEngineLogGate(), 'null'); // the mock replies null
      expect(calls.map((c) => c.method), ['setDefaultLogLevel', 'applyWebrtcLogLevel']);
      await GravixLog.applyEngineLogGate();
      expect(calls.map((c) => c.method).last, 'applyWebrtcLogLevel');
      expect(calls, hasLength(3));
    });

    test('applyEngineLogGate without a plugin does not throw', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      expect(await GravixLog.applyEngineLogGate(), 'noPlugin');
    });

    test('desktop: nothing is sent', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        GravixLog.level = GravixLogLevel.debug;
        await Future<void>.delayed(Duration.zero);
        expect(calls, isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('effects package log gate', () {
    const native = MethodChannel('gravix.cloud/fast_connect');
    const effects = MethodChannel('gravix_effects');
    final effectsCalls = <MethodCall>[];
    bool? nativeReply;
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      effectsCalls.clear();
      nativeReply = true;
      GravixLog.reset();
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(native, (call) async => nativeReply);
      m.setMockMethodCallHandler(effects, (call) async {
        effectsCalls.add(call);
        return true;
      });
    });
    tearDown(() {
      final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      m.setMockMethodCallHandler(native, null);
      m.setMockMethodCallHandler(effects, null);
    });

    test('an explicit level goes to the effects package', () async {
      GravixLog.level = GravixLogLevel.debug;
      GravixLog.level = GravixLogLevel.off;
      await Future<void>.delayed(Duration.zero);
      expect(effectsCalls.map((c) => c.method), ['setLogLevel', 'setLogLevel']);
      expect(effectsCalls.map((c) => (c.arguments as Map)['level']), ['debug', 'off']);
    });

    test('a default goes only when the native gate applied it', () async {
      nativeReply = false; // an explicit level from another isolate is in force
      gravixDebugPrint('a');
      await Future<void>.delayed(Duration.zero);
      expect(effectsCalls, isEmpty);

      GravixLog.reset();
      nativeReply = true;
      gravixDebugPrint('b');
      await Future<void>.delayed(Duration.zero);
      expect(effectsCalls.single.arguments, {'level': 'info'});
    });

    test('no effects plugin: setting the level does not throw', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(effects, null);
      GravixLog.level = GravixLogLevel.warn;
      await Future<void>.delayed(Duration.zero);
      expect(GravixLog.level, GravixLogLevel.warn);
    });
  });
}

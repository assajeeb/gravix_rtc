// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/gravix_log.dart';

// Its own file: the binding must NOT be initialised when the first test starts.
void main() {
  test('a level set before ensureInitialized reaches native once the binding exists', () async {
    // No binding yet: must not throw, and must not count as sent.
    GravixLog.level = GravixLogLevel.debug;
    await Future<void>.delayed(Duration.zero);

    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('gravix.cloud/fast_connect');
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      GravixLog.reset();
    });

    gravixDebugPrint('first line after the binding');
    gravixDebugPrint('second');
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((c) => c.method), ['setLogLevel']);
    expect(calls.single.arguments, GravixLogLevel.debug.index);
  });
}

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/room/gravix_ping.dart';

void main() {
  group('GravixPing', () {
    late int reads;
    late double? next;
    late ValueNotifier<bool> connected;
    late GravixPing ping;

    setUp(() {
      reads = 0;
      next = 42.4;
      connected = ValueNotifier<bool>(true);
      ping = GravixPing(() async {
        reads++;
        return next;
      }, connected: connected);
    });

    tearDown(() {
      ping.dispose();
      connected.dispose();
    });

    testWidgets('does nothing without a listener', (tester) async {
      await tester.pump(const Duration(seconds: 10));
      expect(reads, 0);
      expect(ping.value, isNull);
    });

    testWidgets('measures at once and every 2 s while listened to and connected', (tester) async {
      void l() {}
      ping.addListener(l);
      await tester.pump();
      expect(reads, 1);
      expect(ping.value, 42);
      next = 120;
      await tester.pump(const Duration(seconds: 2));
      expect(reads, 2);
      expect(ping.value, 120);
      ping.removeListener(l);
      await tester.pump(const Duration(seconds: 10));
      expect(reads, 2, reason: 'the last listener left: polling stops');
    });

    testWidgets('a missing sample keeps the last value', (tester) async {
      void l() {}
      ping.addListener(l);
      await tester.pump();
      next = null;
      await tester.pump(const Duration(seconds: 2));
      expect(ping.value, 42);
      ping.removeListener(l);
    });

    testWidgets('disconnect clears the value and stops; reconnect resumes', (tester) async {
      void l() {}
      ping.addListener(l);
      await tester.pump();
      expect(ping.value, 42);
      connected.value = false;
      expect(ping.value, isNull);
      final before = reads;
      await tester.pump(const Duration(seconds: 10));
      expect(reads, before);
      next = 15;
      connected.value = true;
      await tester.pump();
      expect(ping.value, 15);
      ping.removeListener(l);
    });

    testWidgets('a listener while disconnected does not read', (tester) async {
      connected.value = false;
      void l() {}
      ping.addListener(l);
      await tester.pump(const Duration(seconds: 6));
      expect(reads, 0);
      expect(ping.value, isNull);
      ping.removeListener(l);
    });
  });

  test('thresholds', () {
    const t = GravixPingThresholds();
    expect(t.levelOf(10), GravixPingLevel.good);
    expect(t.levelOf(100), GravixPingLevel.fair);
    expect(t.levelOf(249), GravixPingLevel.fair);
    expect(t.levelOf(250), GravixPingLevel.poor);
    const custom = GravixPingThresholds(goodBelowMs: 50, fairBelowMs: 150);
    expect(custom.levelOf(60), GravixPingLevel.fair);
  });

  testWidgets('GravixPingChip shows the placeholder, then the ms; builder overrides', (tester) async {
    final v = ValueNotifier<int?>(null);
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Center(child: GravixPingChip(ping: v)),
    ));
    expect(find.text('-- ms'), findsOneWidget);
    v.value = 37;
    await tester.pump();
    expect(find.text('37 ms'), findsOneWidget);

    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: GravixPingChip(ping: v, builder: (_, ms, level) => Text('$ms/${level?.name}')),
    ));
    expect(find.text('37/good'), findsOneWidget);
    v.dispose();
  });
}

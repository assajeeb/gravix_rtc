// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// The network ping of a room: the round trip, in ms, of the live media path
// between this device and the Gravix server it is connected to, read from the
// peer connection's selected ICE candidate pair. The app never needs (or sees)
// the server's address.
//
// Cost: getStats() is polled only while something listens (a GravixPingChip on
// screen, or an app listener) AND the room is connected, every [interval]
// (2 s by default). An app that never shows the ping pays nothing.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// How good a ping is, by [GravixPingThresholds].
enum GravixPingLevel { good, fair, poor }

/// The cut-offs between [GravixPingLevel]s.
@immutable
class GravixPingThresholds {
  const GravixPingThresholds({this.goodBelowMs = 100, this.fairBelowMs = 250}) : assert(goodBelowMs <= fairBelowMs);

  /// Below this the ping is [GravixPingLevel.good].
  final int goodBelowMs;

  /// Below this (and at or above [goodBelowMs]) it is [GravixPingLevel.fair];
  /// at or above it, [GravixPingLevel.poor].
  final int fairBelowMs;

  GravixPingLevel levelOf(int ms) =>
      ms < goodBelowMs ? GravixPingLevel.good : (ms < fairBelowMs ? GravixPingLevel.fair : GravixPingLevel.poor);
}

/// The room's network ping in ms; null while not connected or before the first
/// measurement. Listen to it (or put a [GravixPingChip] on screen) and it
/// measures; with no listener it does nothing.
class GravixPing extends ChangeNotifier implements ValueListenable<int?> {
  GravixPing(this._read, {required ValueListenable<bool> connected, this.interval = const Duration(seconds: 2)})
    : _connected = connected;

  /// One measurement in ms, or null when there is none. Must not throw.
  final Future<double?> Function() _read;
  final ValueListenable<bool> _connected;

  /// How often the ping is measured while it is listened to.
  final Duration interval;

  int? _value;
  Timer? _timer;
  bool _reading = false;
  bool _watchingConnected = false;
  bool _disposed = false;

  @override
  int? get value => _value;

  void _set(int? v) {
    if (_disposed || v == _value) return;
    _value = v;
    notifyListeners();
  }

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (!_watchingConnected) {
      _watchingConnected = true;
      _connected.addListener(_sync);
    }
    _sync();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      if (_watchingConnected) {
        _watchingConnected = false;
        _connected.removeListener(_sync);
      }
      _sync();
    }
  }

  /// Starts or stops the poll to match (listened to) && (connected).
  void _sync() {
    if (_disposed) return;
    final on = hasListeners && _connected.value;
    if (on && _timer == null) {
      _timer = Timer.periodic(interval, (_) => _tick());
      unawaited(_tick());
    } else if (!on && _timer != null) {
      _timer!.cancel();
      _timer = null;
    }
    if (!_connected.value) _set(null);
  }

  Future<void> _tick() async {
    if (_reading || _disposed) return;
    _reading = true;
    try {
      final ms = await _read();
      // A read that finished after a disconnect or the last listener left
      // must not show a stale number.
      if (_timer == null || !_connected.value) return;
      if (ms != null && ms.isFinite && ms >= 0) _set(ms.round());
    } catch (_) {
      // The reader is documented not to throw; a missed sample is harmless.
    } finally {
      _reading = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    if (_watchingConnected) _connected.removeListener(_sync);
    _watchingConnected = false;
    super.dispose();
  }
}

/// A small "● 42 ms" chip for a room's [GravixPing].
///
/// ```dart
/// GravixPingChip(ping: roomService.ping)
/// ```
///
/// Style it with the colours / [textStyle] / [decoration], or draw your own
/// with [builder] (it gets the ms and level; both null before a measurement).
class GravixPingChip extends StatelessWidget {
  const GravixPingChip({
    super.key,
    required this.ping,
    this.thresholds = const GravixPingThresholds(),
    this.goodColor = const Color(0xFF2ECC71),
    this.fairColor = const Color(0xFFF1C40F),
    this.poorColor = const Color(0xFFE74C3C),
    this.unknownColor = const Color(0xFF9E9E9E),
    this.textStyle,
    this.decoration,
    this.padding = const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    this.placeholder = '-- ms',
    this.builder,
  });

  final ValueListenable<int?> ping;
  final GravixPingThresholds thresholds;
  final Color goodColor;
  final Color fairColor;
  final Color poorColor;
  final Color unknownColor;
  final TextStyle? textStyle;
  final BoxDecoration? decoration;
  final EdgeInsetsGeometry padding;

  /// Shown before the first measurement and while not connected.
  final String placeholder;

  /// Replaces the default look.
  final Widget Function(BuildContext context, int? ms, GravixPingLevel? level)? builder;

  Color colorOf(GravixPingLevel? level) => switch (level) {
    GravixPingLevel.good => goodColor,
    GravixPingLevel.fair => fairColor,
    GravixPingLevel.poor => poorColor,
    null => unknownColor,
  };

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int?>(
      valueListenable: ping,
      builder: (context, ms, _) {
        final level = ms == null ? null : thresholds.levelOf(ms);
        final custom = builder;
        if (custom != null) return custom(context, ms, level);
        return Container(
          padding: padding,
          decoration:
              decoration ??
              const BoxDecoration(color: Color(0x88000000), borderRadius: BorderRadius.all(Radius.circular(10))),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: colorOf(level), shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              Text(
                ms == null ? placeholder : '$ms ms',
                style: textStyle ?? const TextStyle(color: Color(0xFFFFFFFF), fontSize: 12),
              ),
            ],
          ),
        );
      },
    );
  }
}

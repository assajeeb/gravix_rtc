// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// The SDK's log level (2026-12-07; RN `gravixSetLogLevel`). Every line the SDK
// prints goes through [gravixDebugPrint], so one setting decides what reaches
// the device log. Default: off in a release build (nothing from the SDK in
// logcat / the console: no server address, room or user), info in a debug or
// profile build. (The core's `logging` logger stays as it is: off, and it has
// no printer unless the app attaches one.)
//
// 2026-12-08: the level also gates the Android plugin's own logcat lines
// (Kotlin `GxLog`, off until Dart sends a level) and the iOS plugin's (Swift `GxLog`). It is sent over
// `gravix.cloud/fast_connect` (the level's index) at the first log decision and
// on every change: `setLogLevel` for an app-set level, `setDefaultLogLevel` for
// the build default (ignored natively once any isolate set one, see
// [GravixLog._pushNative]). iOS: Swift `GxLog` (same levels, off by default).

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:gravix_effects_webrtc/gravix_effects_webrtc.dart' as fx show GravixEffects, GravixLogLevel;

/// off < error < warn < info < debug.
enum GravixLogLevel { off, error, warn, info, debug }

/// The SDK's log level. Set it once at app start, e.g.
/// `GravixLog.level = GravixLogLevel.debug` for a field test of a release build,
/// or pass `logLevel:` to `GravixRoomService`.
abstract final class GravixLog {
  static GravixLogLevel? _level;

  /// The level the native side was last sent (null: not yet), and whether it
  /// was sent as the app's explicit choice.
  static GravixLogLevel? _sent;
  static bool _sentExplicit = false;

  static const MethodChannel _native = MethodChannel('gravix.cloud/fast_connect');

  static GravixLogLevel get _effective => _level ?? (kReleaseMode ? GravixLogLevel.off : GravixLogLevel.info);

  /// The level now: the app's choice, else off in release and info otherwise.
  static GravixLogLevel get level {
    final value = _effective;
    if (_sent != value) _pushNative(value, explicit: _level != null);
    return value;
  }

  static set level(GravixLogLevel value) {
    _level = value;
    _pushNative(value, explicit: true);
  }

  /// Sends [value] to the Android/iOS plugin's log gate. Never throws: no plugin
  /// (tests, web, desktop) is fine, and no binding yet (a level set before
  /// `WidgetsFlutterBinding.ensureInitialized`) is retried at the next log
  /// decision.
  ///
  /// The native gate is one per PROCESS, while this state is per isolate (a
  /// second FlutterEngine or a background isolate has its own copy, at the
  /// build default). So: an explicit level goes as `setLogLevel` and always
  /// wins; the build default goes as `setDefaultLogLevel`, which the native side
  /// ignores once any isolate has sent an explicit level. A secondary isolate
  /// therefore never turns off (or on) what the app chose in the main one.
  ///
  /// The beauty effects package (gravix_effects, Android) gets the same level
  /// through `GravixEffects.setLogLevel`, under the same rule: an explicit level
  /// at once; a default only when the native gate applied it (replied true, i.e.
  /// no isolate has set a level), so a secondary isolate's default never
  /// overrides the app's choice there either.
  static void _pushNative(GravixLogLevel value, {required bool explicit}) {
    if (kIsWeb) return;
    if (defaultTargetPlatform != TargetPlatform.android && defaultTargetPlatform != TargetPlatform.iOS) return;
    if (_sent == value && (_sentExplicit || !explicit)) return;
    _sent = value;
    _sentExplicit = explicit;
    void retryLater(Object error) {
      // No plugin / the plugin refused: do not retry (it would on every line).
      if (error is MissingPluginException || error is PlatformException) return;
      // Anything else (no binding yet): send again at the next log decision.
      if (_sent == value && _sentExplicit == explicit) _sent = null;
    }

    if (explicit) _pushEffects(value);
    try {
      _native.invokeMethod<bool>(explicit ? 'setLogLevel' : 'setDefaultLogLevel', value.index).then((applied) {
        // A default the native gate ignored (an explicit level is in force) is
        // not sent to the effects package either. null: an older native side.
        if (!explicit && applied != false) _pushEffects(value);
      }, onError: (Object e) => retryLater(e));
    } catch (e) {
      retryLater(e);
    }
  }

  /// The effects package's log gate: fire and forget, never throws (it is
  /// Android-only and absent when an app strips it).
  static void _pushEffects(GravixLogLevel value) {
    try {
      fx.GravixEffects.setLogLevel(fx.GravixLogLevel.values.byName(value.name)).catchError((Object _) => false);
    } catch (_) {
      // effects package unavailable: nothing to gate
    }
  }

  /// The WebRTC engine's own native log output vs the SDK level, and a
  /// diagnostic of what happened. iOS: sets `RTCSetMinDebugLogLevel` and returns
  /// `applied:<severity>`. Android: libwebrtc's logcat lines (ICE/TURN, with
  /// server host names and IPs) are gated natively whenever the level changes
  /// (with the level off, flutter_webrtc initializes without its log sink, which
  /// is what turns those lines on); that applies from the NEXT WebRTC initialize,
  /// so set the level before the first room. Returns the native result, e.g.
  /// `sinkNulled;julOff;loaded`, or `error:<class>:<message>`. Elsewhere,
  /// or without the plugin: `unsupported` / `noPlugin` / `error:...`. The RTC
  /// core calls it after creating each peer connection. Never throws.
  static Future<String> applyEngineLogGate() async {
    if (kIsWeb) return 'unsupported';
    if (defaultTargetPlatform != TargetPlatform.android && defaultTargetPlatform != TargetPlatform.iOS) {
      return 'unsupported';
    }
    // The gate gets its level first (same channel, so that message lands first).
    if (_sent != _effective) _pushNative(_effective, explicit: _level != null);
    try {
      final r = await _native.invokeMethod<Object?>('applyWebrtcLogLevel');
      return r?.toString() ?? 'null';
    } on MissingPluginException {
      return 'noPlugin';
    } catch (e) {
      return 'error:${e.runtimeType}:${'$e'.split('\n').first}';
    }
  }

  /// Whether a line at [at] is printed now.
  static bool allows(GravixLogLevel at) => at != GravixLogLevel.off && level.index >= at.index;

  /// Back to the build's default (tests).
  @visibleForTesting
  static void reset() {
    _level = null;
    _sent = null;
    _sentExplicit = false;
  }
}

/// The SDK's `debugPrint`: prints only when [GravixLog.level] allows [at]
/// (info by default).
void gravixDebugPrint(String? message, {int? wrapWidth, GravixLogLevel at = GravixLogLevel.info}) {
  if (!GravixLog.allows(at)) return;
  debugPrint(message, wrapWidth: wrapWidth);
}

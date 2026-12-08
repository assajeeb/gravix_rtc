// Copyright Gravity Compile, Inc. Apache 2.0.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'gravix_join_timeline.dart';
import '../gravix_log.dart' show GravixLog;

/// logcat tag of the one-line-per-join timeline; a log-scraping script greps
/// for exactly this.
const String kGravixJoinTimelineLogTag = 'GRAVIX_JOIN_TIMELINE';

/// logcat cuts an entry at ~4 KB. A timeline with its subscriber path is about
/// that size, so anything longer than this is written as `PART i/n <chunk>`
/// lines, which the driver script puts back together.
const int _maxLogLine = 3500;

/// iOS: NSLog / the unified log cut a dynamic string at ~1 KB.
const int _maxLogLineIos = 900;

const MethodChannel _channel = MethodChannel('gravix.cloud/fast_connect');

/// Writes [timeline] to the device log as one line of JSON under the fixed tag
/// [kGravixJoinTimelineLogTag] — in RELEASE builds too.
///
/// This is the one call a production app adds to be measurable:
///
/// ```dart
/// room.onJoinTimeline = gravixLogJoinTimeline;   // or: room.logJoinTimelines = true;
/// ```
///
/// Why not `print`: on Android everything Dart prints lands under the tag
/// `flutter`, truncated at the same ~4 KB, interleaved with the engine's own
/// output; a script cannot reliably take a join's timeline out of that. This goes
/// through the package's own Android plugin to `Log.i(tag, line)`. Where there is
/// no such plugin (iOS, desktop, tests) it falls back to `print`, prefixed with
/// the tag.
///
/// What is in the line is exactly `timeline.toJson()`: step times, deltas, the
/// selected-pair TYPE, the signalling url without its query string, and the
/// `context` map the app itself supplied. No token, no header, no SDP, no ICE
/// address. Do not put a secret in `context`.
Future<void> gravixLogJoinTimeline(GravixJoinTimeline timeline) =>
    gravixLogLine(kGravixJoinTimelineLogTag, timeline.toJsonLine());

/// [gravixLogJoinTimeline]'s transport, for a harness that logs its own state
/// lines under its own tag.
///
/// The caller opted in, so these lines are NOT behind [GravixLog.level]: they
/// print in a release build on Android (plugin `Log.i`), iOS (plugin `NSLog`)
/// and, without the plugin, through `print`.
Future<void> gravixLogLine(String tag, String line) async {
  final max = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS ? _maxLogLineIos : _maxLogLine;
  final chunks = <String>[];
  if (line.length <= max) {
    chunks.add(line);
  } else {
    final parts = (line.length / max).ceil();
    for (var i = 0; i < parts; i++) {
      final end = (i + 1) * max;
      chunks.add('PART ${i + 1}/$parts ${line.substring(i * max, end > line.length ? line.length : end)}');
    }
  }
  for (final chunk in chunks) {
    try {
      await _channel.invokeMethod<void>('log', <String, String>{'tag': tag, 'line': chunk});
    } on MissingPluginException {
      // ignore: avoid_print
      print('$tag: $chunk');
    } catch (e) {
      // A log line must never be able to break a join.
      // ignore: avoid_print
      print('$tag (log channel failed: ${e.runtimeType}): $chunk');
    }
  }
}

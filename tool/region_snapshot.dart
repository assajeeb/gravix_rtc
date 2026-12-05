// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// Keeps the compiled-in regions snapshot (lib/src/connect/gravix_region_snapshot.dart)
// honest. Run from the package root, at every release:
//
//   dart run tool/region_snapshot.dart --fetch [regionsUrl]
//       GETs the live directory (default https://console.gravixcloud.com/v1/regions) and
//       rewrites test/fixtures/regions_directory_live.json (region, url, probe_url, media only).
//   dart run tool/region_snapshot.dart --check
//       Compares the snapshot in the Dart file to that fixture and lists what differs;
//       exit code 1 on any difference. Then edit kGravixRegionSnapshot by hand.
//
// `flutter test test/connect/region_snapshot_test.dart` fails on the same drift.
import 'dart:convert';
import 'dart:io';

const fixturePath = 'test/fixtures/regions_directory_live.json';
const snapshotPath = 'lib/src/connect/gravix_region_snapshot.dart';
const defaultUrl = 'https://console.gravixcloud.com/v1/regions';

/// The `GravixRegionUrl(...)` entries of the snapshot file: region -> (url, media).
Map<String, ({String url, String? probeUrl, List<String>? media})> readSnapshot(String source) {
  final out = <String, ({String url, String? probeUrl, List<String>? media})>{};
  final entry = RegExp(
    r"GravixRegionUrl\(\s*region:\s*'([^']+)',\s*url:\s*'([^']+)',?(?:\s*probeUrl:\s*'([^']+)',?)?(?:\s*media:\s*\[([^\]]*)\])?",
  );
  for (final m in entry.allMatches(source)) {
    final media = m.group(4);
    out[m.group(1)!] = (
      url: m.group(2)!,
      probeUrl: m.group(3),
      media: media == null ? null : [for (final x in RegExp(r"'([^']+)'").allMatches(media)) x.group(1)!],
    );
  }
  return out;
}

/// The fixture's regions: region -> (url, media).
Map<String, ({String url, String? probeUrl, List<String>? media})> readFixture(String source) {
  final body = json.decode(source) as Map<String, dynamic>;
  return {
    for (final r in (body['regions'] as List).cast<Map<String, dynamic>>())
      r['region'] as String: (
        url: r['url'] as String,
        probeUrl: r['probe_url'] as String?,
        media: r['media'] == null ? null : List<String>.from(r['media'] as List),
      ),
  };
}

/// What differs, one line each (empty: in step).
List<String> diff(
  Map<String, ({String url, String? probeUrl, List<String>? media})> snapshot,
  Map<String, ({String url, String? probeUrl, List<String>? media})> live,
) {
  final out = <String>[];
  for (final e in snapshot.entries) {
    final l = live[e.key];
    if (l == null) {
      out.add('${e.key}: in the snapshot, not in the live directory (remove it)');
    } else {
      if (l.url != e.value.url) out.add('${e.key}: url ${e.value.url} -> ${l.url}');
      if (l.probeUrl != e.value.probeUrl) out.add('${e.key}: probe_url ${e.value.probeUrl} -> ${l.probeUrl}');
      if ('${l.media}' != '${e.value.media}') out.add('${e.key}: media ${e.value.media} -> ${l.media}');
    }
  }
  for (final e in live.entries) {
    if (!snapshot.containsKey(e.key)) out.add('${e.key}: live, not in the snapshot (add it: ${e.value.url})');
  }
  return out;
}

Future<void> main(List<String> args) async {
  if (args.contains('--fetch')) {
    final rest = args.where((a) => !a.startsWith('--')).toList();
    final url = rest.isEmpty ? defaultUrl : rest.first;
    final client = HttpClient();
    try {
      final resp = await (await client.getUrl(Uri.parse(url))).close();
      if (resp.statusCode != 200) {
        stderr.writeln('GET $url -> ${resp.statusCode}');
        exit(2);
      }
      final body = json.decode(await utf8.decodeStream(resp)) as Map<String, dynamic>;
      final regions = [
        for (final r in (body['regions'] as List).cast<Map<String, dynamic>>())
          {
            'region': r['region'],
            'url': r['url'],
            if (r['probe_url'] != null) 'probe_url': r['probe_url'],
            if (r['media'] != null) 'media': r['media'],
          },
      ];
      final out = {
        '_about':
            'The fleet\'s regions as GET $defaultUrl lists them: region, url, probe_url, media only (shortlist and est_rtt_ms are per caller). Written by `dart run tool/region_snapshot.dart --fetch`. test/connect/region_snapshot_test.dart compares lib/src/connect/gravix_region_snapshot.dart to it.',
        '_source': '${DateTime.now().toUtc().toIso8601String().substring(0, 10)}: live capture of $url',
        'regions': regions,
      };
      File(fixturePath).writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(out)}\n');
      stdout.writeln('wrote $fixturePath (${regions.length} regions)');
    } finally {
      client.close();
    }
  }
  if (args.contains('--check') || args.contains('--fetch')) {
    final d = diff(
      readSnapshot(File(snapshotPath).readAsStringSync()),
      readFixture(File(fixturePath).readAsStringSync()),
    );
    if (d.isEmpty) {
      stdout.writeln('snapshot in step with $fixturePath');
      return;
    }
    d.forEach(stdout.writeln);
    exitCode = 1;
    return;
  }
  stdout.writeln('usage: dart run tool/region_snapshot.dart --fetch [regionsUrl] | --check');
}

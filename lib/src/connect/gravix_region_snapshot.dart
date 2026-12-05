// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.
//
// 0.12.5: a compiled-in copy of the Gravix regions directory (region, signalling url,
// media limits). The FIRST measurement run of an install has nothing persisted, so it
// used to wait for `GET /v1/regions` (425 ms on LTE, field 2026-12-05) before its first
// sample. With the snapshot the samples start at t=0, in parallel with that fetch
// (gravix_init_measure.dart, `_EarlySampling`).
//
// The snapshot only says WHERE to send early samples. It is never the directory:
//  - the live answer always wins: the run plans, selects and anchors from it alone, and
//    only it is persisted. A snapshot region the live answer does not list (removed,
//    renamed, another url) contributes nothing;
//  - it is used only while neither a persisted nor a live directory exists;
//  - no pick, fallback or media rule reads it; it carries no shortlist and no estimate.
//    The join path reads it for one thing only: a url of one of these servers is a
//    production url (gravixIsFleetUrl), so the SDK's pick replaces it;
//  - the live fetch failing with nothing persisted ends the run as before (no directory).
//
// REFRESH AT EVERY RELEASE (the fleet changes rarely, but a stale entry only costs the
// head start, a missing one too):
//   1. dart run tool/region_snapshot.dart --fetch     (GET the live /v1/regions, rewrites
//      test/fixtures/regions_directory_live.json)
//   2. dart run tool/region_snapshot.dart --check     (lists what differs)
//   3. edit [kGravixRegionSnapshot] below to match, then `flutter test
//      test/connect/region_snapshot_test.dart` (fails on drift from the fixture).
import 'package:flutter/foundation.dart';

import 'gravix_region_report.dart';

/// When [kGravixRegionSnapshot] was last checked against the live directory.
const kGravixRegionSnapshotDate = '2026-12-06';

/// The regions of the live directory: signalling url, the region's probe endpoint
/// (`probe_url`: the early samples are timed on it and the region it names is checked, as
/// for a live entry) and media limits. A live entry whose url or probe url differs from
/// its entry here is sampled after the directory arrives, as before.
const List<GravixRegionUrl> kGravixRegionSnapshot = [
  GravixRegionUrl(
    region: 'dac1',
    url: 'wss://dac1.gravixcloud.com',
    probeUrl: 'https://dac1.gravixcloud.com/v1/region-probe',
  ),
  GravixRegionUrl(
    region: 'blr1',
    url: 'wss://blr1.gravixcloud.com',
    probeUrl: 'https://blr1.gravixcloud.com/v1/region-probe',
  ),
  GravixRegionUrl(
    region: 'sgp1',
    url: 'wss://scratch-sgp1.gravixcloud.com',
    probeUrl: 'https://scratch-sgp1.gravixcloud.com/v1/region-probe',
  ),
  GravixRegionUrl(
    region: 'fra1',
    url: 'wss://fra1.gravixcloud.com',
    probeUrl: 'https://fra1.gravixcloud.com/v1/region-probe',
  ),
  GravixRegionUrl(
    region: 'nyc1',
    url: 'wss://nyc1.gravixcloud.com',
    probeUrl: 'https://nyc1.gravixcloud.com/v1/region-probe',
  ),
  // audio only, as the live directory says (a video join never picks it)
  GravixRegionUrl(
    region: 'doh1',
    url: 'wss://scratch-doh1.gravixcloud.com',
    probeUrl: 'https://scratch-doh1.gravixcloud.com/v1/region-probe',
    media: ['audio'],
  ),
];

/// The Gravix domain (the console and the production fleet live under it).
const kGravixDomain = 'gravixcloud.com';

/// The Gravix test domain.
const kGravixTestDomain = 'gravixcloud.run';

/// [regionsUrl] is the Gravix console's directory (a host under [kGravixDomain]): its regions
/// are the production fleet. An app's own directory never is.
bool gravixIsConsoleRegionsUrl(String regionsUrl) {
  final host = (Uri.tryParse(regionsUrl.trim())?.host ?? '').toLowerCase();
  return host == kGravixDomain ||
      host.endsWith('.$kGravixDomain') ||
      host == kGravixTestDomain ||
      host.endsWith('.$kGravixTestDomain');
}

/// Tests only: a server under one of these host suffixes that the last directory or the
/// held measurement lists counts as a fleet region (the suites' fake fleet lives on
/// reserved example hosts). Empty in an app.
@visibleForTesting
Set<String> gravixTestFleetHostSuffixes = <String>{};

/// Replaces the snapshot lookup (tests).
@visibleForTesting
List<GravixRegionUrl>? Function(String regionsUrl)? gravixRegionSnapshotOverride;

/// The snapshot for a measurement that fetches [regionsUrl]: [kGravixRegionSnapshot] when
/// that is the Gravix console (a host under [kGravixDomain]), else null (an app's own
/// directory has no snapshot).
List<GravixRegionUrl>? gravixRegionSnapshotFor(String regionsUrl) {
  final o = gravixRegionSnapshotOverride;
  if (o != null) return o(regionsUrl);
  final host = (Uri.tryParse(regionsUrl.trim())?.host ?? '').toLowerCase();
  if (host == kGravixDomain || host.endsWith('.$kGravixDomain')) return kGravixRegionSnapshot;
  return null;
}

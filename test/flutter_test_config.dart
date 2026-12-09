// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/connect/gravix_auto_region.dart';
import 'package:gravix_rtc/src/connect/gravix_init_measure.dart' show gravixAutoRegionMeasurement;
import 'package:gravix_rtc/src/connect/gravix_region_snapshot.dart' show gravixTestFleetHostSuffixes;

/// Runs around every test file. The SDK's own region measurement start (0.12.5,
/// gravixEnsureRegionMeasurement: a connect with a fleet url and no handle fetches
/// the console's directory) is off, so no test reaches the network by accident. A test of
/// that start turns it on with the gravixAutoRegionMeasurementStart seam
/// (test/connect/fleet_url_fallback_test.dart).
///
/// 0.13.0: only the production list and the Gravix console's directory make a url a
/// fleet url. The suites' fake fleet lives on `*.example.test` / `*.example.com`: a region
/// there that the test's directory or measurement lists counts as fleet. An app's own
/// servers in a test use another host (`my-app.example`).
///
/// 0.15.0: the device time zone is unknown in a test (this Mac may be anywhere; a Dhaka
/// clock would send every fleet-url test to dac1), so the time-zone pick stays out of
/// suites that do not set gravixTimeZoneOverride themselves
/// (test/connect/auto_region_vectors_test.dart does). The refused-region memory (60 s)
/// is cleared before every test, so one test's failed dial is not the next one's.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  gravixAutoRegionMeasurement = false;
  gravixTimeZoneOverride = () => null;
  setUp(() {
    gravixForgetRefusedRegions();
    gravixAutoRegionClock = null;
  });
  gravixTestFleetHostSuffixes = {'.example.test', '.example.com'};
  await testMain();
}

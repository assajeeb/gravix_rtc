// Copyright (c) 2026 Gravix Cloud. MIT License; see LICENSE.

// 0.15.0 round 6 (phones2 fl-stall, 2026-12-09 23:23:32): at the receive watcher's resubscribe
// the server's first offer removed the old receiver (native onRemoveTrack disposed its
// MediaStream) while the old track was still the publication's track and the widget's track. A
// rebuild in that window ran VideoTrackRenderer's FutureBuilder future again
// (`_initializeRenderer()` -> `_attach()` on EVERY build), which waited for the remote
// description (`[GravixGate] rendererAttach waited for remoteSet ms=111`) and then set
// `srcObject` to the old, now disposed, stream:
//   E MethodChannel#FlutterWebRTC.Method: java.lang.IllegalStateException: MediaStream has been disposed.
//   I flutter : Got exception for RTCVideoRenderer::setSrcObject: MediaStream has been disposed.
// Now the renderer binds a stream once (by object identity: a new track's stream may carry the
// SAME stream id), never re-binds on a plain rebuild, and an attach that waited at the gate
// binds only if its track is still the widget's track and no newer attach started.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:gravix_rtc/src/rtc_core/src/support/gravix_native_gate.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/remote/video.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';
import 'package:gravix_rtc/src/rtc_core/src/widgets/video_track_renderer.dart';

import '../support/fake_rtc.dart';

/// A remote stream as flutter_webrtc's onTrack makes it (a new object per track).
/// [tag] rides in the owner tag only so the mock channel can tell A's object from B's (the
/// renderer never reads it for identity; both carry the same stream id).
class _Stream implements rtc.MediaStream {
  _Stream(this.id, this.video, this.tag);
  @override
  final String id;
  final FakeMediaTrack video;
  final String tag;
  @override
  String get ownerTag => 'pc_sub#$tag';
  @override
  List<rtc.MediaStreamTrack> getTracks() => [video];
  @override
  List<rtc.MediaStreamTrack> getVideoTracks() => [video];
  @override
  List<rtc.MediaStreamTrack> getAudioTracks() => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const method = MethodChannel('FlutterWebRTC.Method');
  const texture = MethodChannel('FlutterWebRTC/Texture7');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// Every videoRendererSetSrcObject that names a stream, in order: the stream object's tag.
  late List<String> binds;

  /// Streams (tags) the native side has disposed (onRemoveTrack of the old receiver).
  late Set<String> disposedNative;

  /// Binds the native side refused ("MediaStream has been disposed").
  late List<String> failedBinds;

  setUp(() {
    binds = [];
    disposedNative = {};
    failedBinds = [];
    GravixNativeGate.reset();
    GravixNativeGate.log = (_) {};
    messenger.setMockMethodCallHandler(method, (call) async {
      switch (call.method) {
        case 'createVideoRenderer':
          return {'textureId': 7};
        case 'videoRendererSetSrcObject':
          final args = call.arguments as Map;
          final streamId = args['streamId'] as String;
          // (a release's srcObject = null, maybe from the previous test's tree, is not a bind)
          if (streamId.isEmpty) return null;
          final tag = (args['ownerTag'] as String).split('#').last;
          binds.add(tag);
          if (disposedNative.contains(tag)) {
            failedBinds.add(tag);
            throw PlatformException(code: 'error', message: 'MediaStream has been disposed.');
          }
          return null;
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(texture, (call) async => null);
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(method, null);
    messenger.setMockMethodCallHandler(texture, null);
    GravixNativeGate.reset();
  });

  RemoteVideoTrack trackOf(String tag, {String trackId = 'TR_media'}) {
    final media = FakeMediaTrack(trackId, kind: 'video');
    // the SFU's stream id is the same for a resubscribed track (participant | track sid)
    final stream = _Stream('PA_peer|TR_VCPVJ3bFjR4uSp', media, tag);
    return RemoteVideoTrack(TrackSource.camera, stream, media);
  }

  /// The tile, rebuilt by [rebuild] with the current [track] (an app's setState).
  late StateSetter rebuild;
  late RemoteVideoTrack current;
  Widget tile() => MaterialApp(
    home: StatefulBuilder(
      builder: (context, setState) {
        rebuild = setState;
        return SizedBox(
          width: 200,
          height: 200,
          child: VideoTrackRenderer(current, fit: VideoViewFit.cover),
        );
      },
    ),
  );

  void track(RemoteVideoTrack t) => current = t;

  testWidgets('a plain rebuild does not bind the same stream again', (tester) async {
    final a = trackOf('A');
    track(a);
    await tester.pumpWidget(tile());
    await tester.pumpAndSettle();
    expect(binds, ['A']);
    for (var i = 0; i < 3; i++) {
      rebuild(() {});
      await tester.pumpAndSettle();
    }
    expect(binds, ['A'], reason: 'every build re-bound the stream');
  });

  testWidgets('the phone race: a rebuild while the old receiver is being removed binds nothing dead', (tester) async {
    final a = trackOf('A');
    track(a);
    await tester.pumpWidget(tile());
    await tester.pumpAndSettle();
    expect(binds, ['A']);

    // the server's offer that removes the old receiver is being applied (watcher resubscribe)
    final remoteSet = Completer<void>();
    final applying = GravixNativeGate.remoteDescription(() => remoteSet.future, pc: 'sub');
    // an app rebuild in that window (A is still the publication's and the widget's track)
    rebuild(() {});
    await tester.pump();
    // native onRemoveTrack disposes A's stream; then the remote description is done
    disposedNative.add('A');
    remoteSet.complete();
    await applying;
    await tester.pumpAndSettle();
    expect(binds, ['A'], reason: 'A\'s disposed stream was bound again');

    // the resubscribe's new track lands with the SAME stream id: it is bound, once
    final b = trackOf('B', trackId: 'TR_media_2');
    track(b);
    rebuild(() {});
    await tester.pumpAndSettle();
    rebuild(() {});
    await tester.pumpAndSettle();
    expect(binds, ['A', 'B']);
    expect(failedBinds, isEmpty, reason: 'a bind hit "MediaStream has been disposed"');
  });

  testWidgets('an attach that waited at the gate for an old track never binds after the new track', (tester) async {
    final a = trackOf('A');
    track(a);
    final remoteSet = Completer<void>();
    // the first attach of A waits for a remote description
    final applying = GravixNativeGate.remoteDescription(() => remoteSet.future, pc: 'sub');
    await tester.pumpWidget(tile());
    await tester.pump();
    // the track is replaced while A's attach still waits
    final b = trackOf('B', trackId: 'TR_media_2');
    track(b);
    rebuild(() {});
    await tester.pump();
    remoteSet.complete();
    await applying;
    await tester.pumpAndSettle();
    expect(binds, isNotEmpty);
    expect(binds.last, 'B', reason: 'binds: $binds');
    expect(binds, isNot(contains('A')), reason: 'a stale attach bound the old track: $binds');
  });

  testWidgets('switching to a new track binds it once, switching back binds the first again', (tester) async {
    final a = trackOf('A');
    final b = trackOf('B', trackId: 'TR_media_2');
    track(a);
    await tester.pumpWidget(tile());
    await tester.pumpAndSettle();
    track(b);
    rebuild(() {});
    await tester.pumpAndSettle();
    track(a);
    rebuild(() {});
    await tester.pumpAndSettle();
    expect(binds, ['A', 'B', 'A']);
  });
}

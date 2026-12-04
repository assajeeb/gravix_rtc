import 'dart:async';
// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

// Tuki 2026-11-28 (0.12.2): a host who mutes while the song plays (Android voice-only mute: the
// voice is zeroed, the publication stays live so the room keeps the music) showed as "speaking" to
// every listener and to the host: the SFU's active-speaker levels come from the published audio,
// and that audio is the song. The host now says so in a participant attribute
// (kGravixVoiceMutedAttribute) and every SDK leaves such a participant out of the speakers; the
// host's own view reads its track. Rollback: RoomOptions(gravixMutedMusicNotSpeaking: false).
import 'package:flutter_test/flutter_test.dart';
import 'package:gravix_rtc/src/rtc_core/src/core/room.dart';
import 'package:gravix_rtc/src/rtc_core/src/events.dart';
import 'package:gravix_rtc/src/rtc_core/src/internal/events.dart';
import 'package:gravix_rtc/src/rtc_core/src/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/participant/local.dart';
import 'package:gravix_rtc/src/rtc_core/src/participant/participant.dart';
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_models.pb.dart' as lk_models;
import 'package:gravix_rtc/src/rtc_core/src/proto/gravixcloud_rtc.pb.dart' as lk_rtc;
import 'package:gravix_rtc/src/rtc_core/src/publication/local.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/audio.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/engine_mic_mute.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/local/music_voice_mute.dart';
import 'package:gravix_rtc/src/rtc_core/src/track/options.dart';
import 'package:gravix_rtc/src/rtc_core/src/types/other.dart';

import '../support/fake_rtc.dart';

lk_models.ParticipantInfo host({Map<String, String> attributes = const {}, int version = 1}) =>
    lk_models.ParticipantInfo(
      sid: 'PA_host',
      identity: 'host',
      state: lk_models.ParticipantInfo_State.ACTIVE,
      version: version,
      attributes: attributes.entries,
    );

lk_models.SpeakerInfo speaker(String sid, double level, {bool active = true}) =>
    lk_models.SpeakerInfo(sid: sid, level: level, active: active);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(installRecoveryChannelMocks);
  tearDown(() {
    GravixEngineMicMute.debugReset();
    GravixMusicVoiceMute.debugReset();
  });

  late FakeSignalServer server;
  Room? room;
  tearDown(() async => room?.dispose());

  Future<(Room, List<List<String>>)> joined({RoomOptions roomOptions = const RoomOptions()}) async {
    server = FakeSignalServer()..joinResponse = ((_) => fakeJoinResponse(others: [host()]));
    final r = room = await connectedFakeRoom(server, FakePcFactory(), roomOptions: roomOptions);
    final seen = <List<String>>[];
    final l = r.createListener()
      ..on<ActiveSpeakersChangedEvent>((e) => seen.add([for (final p in e.speakers) p.identity]));
    addTearDown(l.dispose);
    return (r, seen);
  }

  void speakers(Room r, List<lk_models.SpeakerInfo> s) =>
      r.engine.signalClient.events.emit(SignalSpeakersChangedEvent(speakers: s));
  void hostUpdate(Room r, Map<String, String> attributes, int version) => r.engine.signalClient.events.emit(
    SignalParticipantUpdateEvent(
      participants: [host(attributes: attributes, version: version)],
    ),
  );
  Participant hostOf(Room r) => r.remoteParticipants['host']!;

  group('listener', () {
    test('a host whose voice is muted is not speaking while the song keeps the level up', () async {
      final (r, seen) = await joined();
      speakers(r, [speaker('PA_host', 0.8)]);
      await settle(5);
      expect(hostOf(r).isSpeaking, isTrue);
      expect(seen.last, ['host']);

      // the host mutes mid-song: at once, without waiting for the next speaker update
      hostUpdate(r, {kGravixVoiceMutedAttribute: '1'}, 2);
      await settle(5);
      expect(hostOf(r).isSpeaking, isFalse);
      expect(hostOf(r).audioLevel, 0);
      expect(r.activeSpeakers, isEmpty);
      expect(seen.last, isEmpty);

      // the SFU keeps reporting the song's level
      speakers(r, [speaker('PA_host', 0.9)]);
      await settle(5);
      expect(hostOf(r).isSpeaking, isFalse);
      expect(r.activeSpeakers, isEmpty);

      // unmute: back at once, with the server's last level
      hostUpdate(r, {}, 3);
      await settle(5);
      expect(hostOf(r).isSpeaking, isTrue);
      expect(hostOf(r).audioLevel, closeTo(0.9, 1e-6));
      expect(seen.last, ['host']);
    });

    test('the data channel speaker updates are filtered the same way', () async {
      final (r, _) = await joined();
      hostUpdate(r, {kGravixVoiceMutedAttribute: '1'}, 2);
      await settle(5);
      r.engine.events.emit(EngineActiveSpeakersUpdateEvent(speakers: [speaker('PA_host', 0.7)]));
      await settle(5);
      expect(hostOf(r).isSpeaking, isFalse);
      expect(r.activeSpeakers, isEmpty);
      hostUpdate(r, {}, 3);
      await settle(5);
      expect(hostOf(r).isSpeaking, isTrue);
      expect(r.activeSpeakers.map((p) => p.identity), ['host']);
    });

    test('rollback (gravixMutedMusicNotSpeaking: false): speaking as the server says', () async {
      final (r, _) = await joined(roomOptions: const RoomOptions(gravixMutedMusicNotSpeaking: false));
      hostUpdate(r, {kGravixVoiceMutedAttribute: '1'}, 2);
      speakers(r, [speaker('PA_host', 0.8)]);
      await settle(5);
      expect(hostOf(r).isSpeaking, isTrue);
      expect(r.activeSpeakers.map((p) => p.identity), ['host']);
    });
  });

  group('host', () {
    Future<(LocalParticipant, LocalAudioTrack)> withMic(Room r) async {
      GravixEngineMicMute.debugReset(supported: () => true, setNative: (_) async => true);
      final lp = r.localParticipant!;
      final track = LocalAudioTrack(
        TrackSource.microphone,
        FakeMediaStream([FakeMediaTrack('mic')], id: 'mic'),
        FakeMediaTrack('mic'),
        const AudioCaptureOptions(stopAudioCaptureOnMute: false),
      );
      await track.start();
      lp.addTrackPublication(
        LocalTrackPublication<LocalAudioTrack>(
          participant: lp,
          info: lk_models.TrackInfo(
            sid: 'TR_mic',
            type: lk_models.TrackType.AUDIO,
            source: lk_models.TrackSource.MICROPHONE,
          ),
          track: track,
        ),
      );
      return (lp, track);
    }

    // room music running: the mic mute is the voice-only one (GravixRoomMusic sets this)
    void musicPlaying() =>
        GravixMusicVoiceMute.predicate = (t) => t is LocalAudioTrack && t.source == TrackSource.microphone;

    List<String?> voiceMutedSent() => [
      for (final s in server.sockets)
        for (final q in s.sent.where((q) => q.hasUpdateMetadata()))
          for (final a in q.updateMetadata.attributes.entries)
            if (a.key == kGravixVoiceMutedAttribute) a.value,
    ];

    test('a voice-only mute says so in an attribute and the host does not see itself speaking', () async {
      final (r, seen) = await joined();
      final (lp, track) = await withMic(r);
      musicPlaying();
      speakers(r, [speaker('PA_me', 0.8)]);
      await settle(5);
      expect(lp.isSpeaking, isTrue);

      expect(await track.mute(stopOnMute: false), isTrue);
      expect(track.voiceOnlyMuted, isTrue);
      await settle(5);
      expect(voiceMutedSent(), ['1']);
      expect(lp.isSpeaking, isFalse);
      expect(r.activeSpeakers, isEmpty);
      expect(seen.last, isEmpty);
      speakers(r, [speaker('PA_me', 0.9)]);
      await settle(5);
      expect(lp.isSpeaking, isFalse);

      await track.unmute(stopOnMute: false);
      await settle(5);
      expect(voiceMutedSent(), ['1', '']);
      expect(lp.isSpeaking, isTrue);
    });

    test('the music ends under the mute (a normal mute now): the attribute goes', () async {
      final (r, _) = await joined();
      final (_, track) = await withMic(r);
      musicPlaying();
      await track.mute(stopOnMute: false);
      await settle(5);
      GravixMusicVoiceMute.predicate = null;
      expect(await track.leaveMusicVoiceMute(), isTrue);
      await settle(5);
      expect(track.muted, isTrue);
      expect(voiceMutedSent(), ['1', '']);
    });

    test('a normal mute (no music) sends no attribute', () async {
      final (r, _) = await joined();
      final (_, track) = await withMic(r);
      await track.mute(stopOnMute: false);
      await track.unmute(stopOnMute: false);
      await settle(5);
      expect(voiceMutedSent(), isEmpty);
    });

    test('the mic unpublished while voice-only muted: the attribute goes', () async {
      final (r, _) = await joined();
      final (lp, track) = await withMic(r);
      musicPlaying();
      await track.mute(stopOnMute: false);
      await settle(5);
      await lp.removePublishedTrack('TR_mic');
      await settle(5);
      expect(voiceMutedSent(), ['1', '']);
    });

    // device 2026-11-30 (Infinix, 5/5): the unmute cleared the voice-only flag first and lifted the
    // track's mute only after its awaits (recorder reopen, module mute); the attribute write's echo
    // (this participant's info, the mic live on the server) landed in between, the reconcile saw
    // the track "muted on the wire" and signalled a mute, and the unmute sent none: the SFU kept
    // the mic muted for the whole unmuted song.
    for (final rollback in [false, true]) {
      test(
        'the unmute under the song: a participant update during its awaits signals no mute${rollback ? ' (rollback: it does)' : ''}',
        () async {
          LocalAudioTrack.gravixVoiceUnmuteKeepsWire = !rollback;
          addTearDown(() => LocalAudioTrack.gravixVoiceUnmuteKeepsWire = true);
          final (r, _) = await joined();
          final (lp, track) = await withMic(r);
          final gate = Completer<void>();
          var slow = false;
          GravixEngineMicMute.debugReset(
            supported: () => true,
            setNative: (mute) async {
              if (!mute && slow) await gate.future; // the module mute lifts slowly, as on the device
              return true;
            },
          );
          musicPlaying();
          expect(await track.mute(stopOnMute: false), isTrue);
          expect(track.voiceOnlyMuted, isTrue);
          await settle(5);
          final ws = server.sockets.last;
          slow = true;
          ws.sent.clear();
          final unmuting = track.unmute(stopOnMute: false);
          await settle(5);
          // the echo of the attribute clear: the server has the mic live (never signalled muted)
          await lp.updateFromInfo(
            lk_models.ParticipantInfo(
              sid: 'PA_me',
              identity: 'me',
              version: 7,
              tracks: [
                lk_models.TrackInfo(
                  sid: 'TR_mic',
                  type: lk_models.TrackType.AUDIO,
                  source: lk_models.TrackSource.MICROPHONE,
                  muted: false,
                ),
              ],
            ),
          );
          gate.complete();
          expect(await unmuting, isTrue);
          await settle(5);
          expect(track.muted, isFalse);
          final mutes = [for (final q in ws.sent.where((q) => q.hasMute())) (q.mute.sid, q.mute.muted)];
          expect(
            mutes.where((m) => m.$2),
            rollback ? isNotEmpty : isEmpty,
            reason: 'the SFU was told the unmuting mic is muted',
          );
        },
      );
    }

    test('a full rejoin drops the attribute on the server: it is set again', () async {
      final (r, _) = await joined();
      final (lp, track) = await withMic(r);
      musicPlaying();
      await track.mute(stopOnMute: false);
      await settle(5);
      // the server echoes it, then a rejoin's participant info comes without it
      await lp.updateFromInfo(
        lk_models.ParticipantInfo(
          sid: 'PA_me',
          identity: 'me',
          version: 5,
          attributes: {kGravixVoiceMutedAttribute: '1'}.entries,
        ),
      );
      await settle(5);
      expect(voiceMutedSent(), ['1']);
      await lp.updateFromInfo(lk_models.ParticipantInfo(sid: 'PA_me', identity: 'me', version: 6));
      await settle(5);
      expect(voiceMutedSent(), ['1', '1']);
    });

    test('rollback: no attribute, the server decides', () async {
      final (r, _) = await joined(roomOptions: const RoomOptions(gravixMutedMusicNotSpeaking: false));
      final (lp, track) = await withMic(r);
      musicPlaying();
      await track.mute(stopOnMute: false);
      speakers(r, [speaker('PA_me', 0.8)]);
      await settle(5);
      expect(voiceMutedSent(), isEmpty);
      expect(lp.isSpeaking, isTrue);
    });

    test('only the attribute goes out: no cached name or metadata that could undo the app\'s own', () async {
      final (r, _) = await joined();
      final (_, track) = await withMic(r);
      musicPlaying();
      await track.mute(stopOnMute: false);
      await settle(5);
      final q = server.sockets.last.sent.lastWhere((q) => q.hasUpdateMetadata()).updateMetadata;
      expect(q.name, isEmpty);
      expect(q.metadata, isEmpty);
      expect({for (final a in q.attributes.entries) a.key: a.value}, {kGravixVoiceMutedAttribute: '1'});
    });

    test('a refused write is tried again, a bounded number of times', () async {
      LocalParticipant.gravixVoiceMutedRetryDelay = const Duration(milliseconds: 20);
      addTearDown(() => LocalParticipant.gravixVoiceMutedRetryDelay = const Duration(seconds: 2));
      final (r, _) = await joined();
      final (_, track) = await withMic(r);
      musicPlaying();
      // the server refuses every write (e.g. no canUpdateOwnMetadata)
      final ws = server.sockets.last;
      var answered = 0;
      Future<void> refuseAll() async {
        for (var i = 0; i < 40; i++) {
          final ids = [for (final q in ws.sent.where((q) => q.hasUpdateMetadata())) q.updateMetadata.requestId];
          for (final id in ids.skip(answered)) {
            ws.deliver(
              lk_rtc.SignalResponse(
                requestResponse: lk_rtc.RequestResponse(
                  requestId: id,
                  reason: lk_rtc.RequestResponse_Reason.NOT_ALLOWED,
                ),
              ),
            );
          }
          answered = ids.length;
          await settle(10);
        }
      }

      await track.mute(stopOnMute: false);
      await refuseAll();
      expect(voiceMutedSent(), ['1', '1', '1', '1'], reason: 'retried, at most 4 writes for one mute');
      // the server never took '1': the unmute has nothing to clear
      await track.unmute(stopOnMute: false);
      await settle(5);
      expect(voiceMutedSent().length, 4);
      // a new mute gets its own attempts
      await track.mute(stopOnMute: false);
      await settle(5);
      expect(voiceMutedSent().length, 5);
    });

    test('a server that never keeps the value: no write per participant update', () async {
      final (r, _) = await joined();
      final (lp, track) = await withMic(r);
      musicPlaying();
      await track.mute(stopOnMute: false);
      await settle(5);
      for (var v = 10; v < 30; v++) {
        await lp.updateFromInfo(lk_models.ParticipantInfo(sid: 'PA_me', identity: 'me', version: v));
      }
      await settle(5);
      expect(voiceMutedSent().length, 4);
    });
  });

  group('flag on, no music: as upstream', () {
    test('a delta naming a participant inactive clears it; one event per server update', () async {
      final (r, seen) = await joined();
      speakers(r, [speaker('PA_host', 0.8)]);
      await settle(5);
      speakers(r, [speaker('PA_host', 0.8)]);
      await settle(5);
      expect(seen, [
        ['host'],
        ['host'],
      ]);
      speakers(r, [speaker('PA_host', 0, active: false)]);
      await settle(5);
      expect(hostOf(r).isSpeaking, isFalse);
      expect(r.activeSpeakers, isEmpty);
      expect(seen.last, isEmpty);
    });

    test('the data channel list: server order kept, everyone else cleared', () async {
      final (r, _) = await joined();
      final lp = r.localParticipant!;
      lp.isSpeaking = true; // stale
      r.engine.events.emit(EngineActiveSpeakersUpdateEvent(speakers: [speaker('PA_host', 0.2), speaker('PA_me', 0.9)]));
      await settle(5);
      expect(r.activeSpeakers.map((p) => p.identity), ['host', 'me']);
      r.engine.events.emit(EngineActiveSpeakersUpdateEvent(speakers: [speaker('PA_host', 0.2)]));
      await settle(5);
      expect(lp.isSpeaking, isFalse);
      expect(lp.audioLevel, 0);
    });
  });
}

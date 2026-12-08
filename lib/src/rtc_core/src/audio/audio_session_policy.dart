// Copyright 2024 LiveKit, Inc.
// Modifications Copyright 2024-2026 Gravity Compile
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import 'package:meta/meta.dart';

import '../support/native_audio.dart';
import 'audio_session.dart';

@internal
class ResolvedAudioSessionPolicy {
  const ResolvedAudioSessionPolicy({
    required this.options,
    required this.preferSpeakerOutput,
    required this.forceSpeakerOutput,
    required this.automatic,
    this.androidMediaPlayout = false,
  });

  final AudioSessionOptions options;
  final bool preferSpeakerOutput;
  final bool forceSpeakerOutput;
  final bool automatic;

  /// GRAVIX 0.14.0 (recordable room audio): the room plays as media right now
  /// (a listener of `GravixRoomService(recordableAudio: true)`).
  final bool androidMediaPlayout;

  NativeAudioConfiguration get appleConfiguration {
    if (automatic) {
      return NativeAudioConfiguration(
        appleAudioCategory: AppleAudioCategory.playAndRecord,
        appleAudioCategoryOptions: {
          AppleAudioCategoryOption.allowBluetooth,
          AppleAudioCategoryOption.allowBluetoothA2DP,
          AppleAudioCategoryOption.allowAirPlay,
        },
        appleAudioMode: preferSpeakerOutput ? AppleAudioMode.videoChat : AppleAudioMode.voiceChat,
      );
    }

    final apple = options.apple;
    return NativeAudioConfiguration(
      appleAudioCategory: apple.category,
      appleAudioCategoryOptions: apple.categoryOptions,
      appleAudioMode: apple.mode,
    );
  }

  AndroidAudioSessionConfiguration get androidConfiguration {
    // In automatic mode GravixRtc still owns activation timing, focus/routing
    // lifecycle, and speaker preference. The Android session intent itself is
    // the current AudioSessionOptions value, seeded by GravixRtcClient.initialize
    // or replaced explicitly by AudioManager.setAudioSessionOptions.
    // GRAVIX 0.14.0: a recordable-audio listener runs the media profile in
    // place of it, whichever path (connect, v2 owner, guard) applies it.
    if (androidMediaPlayout) return gravixRecordableListenerAndroidConfiguration(options.android);
    return options.android;
  }
}

/// GRAVIX 0.14.0 (recordable room audio): the listener profile. Media usage
/// and `MODE_NORMAL`, so Android's playback capture (a screen recorder's
/// internal audio) records the room; focus handling stays the app's.
@internal
AndroidAudioSessionConfiguration gravixRecordableListenerAndroidConfiguration(AndroidAudioSessionConfiguration base) =>
    base.copyWith(
      audioMode: const ValueOrAbsent.value(AndroidAudioMode.normal),
      streamType: const ValueOrAbsent.value(AndroidAudioStreamType.music),
      usageType: const ValueOrAbsent.value(AndroidAudioAttributesUsageType.media),
      contentType: const ValueOrAbsent.value(AndroidAudioAttributesContentType.music),
    );

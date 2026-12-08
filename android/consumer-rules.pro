# gravix_rtc: GxAudioSwitchManager reaches these AudioSwitch internals by
# reflection (wired-headset guard, 0.13.2). Without them the guard only logs
# and the delayed recheck repairs the route.
-keepclassmembers class com.twilio.audioswitch.AbstractAudioSwitch {
    *** getDeviceScanner$audioswitch_release();
}
-keepclassmembers class com.twilio.audioswitch.scanners.** {
    *** getListener$audioswitch_release();
    *** setListener$audioswitch_release(...);
}
-keepclassmembers class com.twilio.audioswitch.AudioDevice$WiredHeadset {
    <init>();
}

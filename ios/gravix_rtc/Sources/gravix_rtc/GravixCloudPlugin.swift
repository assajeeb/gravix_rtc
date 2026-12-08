import Flutter
import UIKit
import WebRTC

/// The package's registered iOS plugin class (pubspec `pluginClass`).
///
/// Registers every native channel the Dart side uses:
///  - `gravix_client`: RTC core (audio session, routing, CallKit engine gating,
///    audio processing, visualizer/renderer, screen-share broadcast), see
///    `GravixClientPlugin`.
///  - `com.gravitycompile.gravix_rtc/music`: room music mixed into the microphone, see
///    `GravixMusicMixer`.
///  - `gravix.cloud/fast_connect`: `setLogLevel` / `setDefaultLogLevel` (log
///    gate, `GxLog`) and `log` (the opt-in join timeline line).
///  - `gravix_cloud`: `getPlatformVersion` (kept for compatibility).
public class GravixCloudPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(name: "gravix_cloud", binaryMessenger: registrar.messenger())
    let instance = GravixCloudPlugin()
    registrar.addMethodCallDelegate(instance, channel: channel)

    // `gravix.cloud/fast_connect` on iOS: the SDK log gate (`GxLog`) and the
    // opt-in `log` line; every other method is not implemented on iOS.
    let logChannel = FlutterMethodChannel(name: "gravix.cloud/fast_connect", binaryMessenger: registrar.messenger())
    logChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "setLogLevel", "setDefaultLogLevel":
        // setLogLevel: the app set GravixLog.level; setDefaultLogLevel: an
        // isolate's build default, ignored once an explicit level arrived.
        var applied = false
        if let level = (call.arguments as? NSNumber)?.intValue {
          applied = GxLog.setFromDart(level, explicit: call.method == "setLogLevel")
          GravixCloudPlugin.applyWebrtcLogLevel()
        }
        result(applied)
      case "applyWebrtcLogLevel":
        result("applied:" + GravixCloudPlugin.applyWebrtcLogLevel())
      case "log":
        // The app opted in (logJoinTimelines / gravixLogLine): NOT behind
        // GxLog, it must reach a release build's device log.
        let args = call.arguments as? [String: Any]
        let tag = args?["tag"] as? String ?? "GRAVIX"
        let line = args?["line"] as? String ?? ""
        NSLog("%@: %@", tag, line)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    GravixClientPlugin.register(with: registrar)
    GravixMusicMixer.register(with: registrar)
    // Off until Dart sends a level (the GxLog default).
    applyWebrtcLogLevel()
  }

  /// libwebrtc's own debug output follows `GxLog` (2026-12-08): none when off,
  /// error, warning for warn/info, info for debug (the Android mapping).
  @discardableResult
  static func applyWebrtcLogLevel() -> String {
    let severity: RTCLoggingSeverity
    let name: String
    switch GxLog.level {
    case ...0: severity = RTCLoggingSeverity.none; name = "none"
    case 1: severity = RTCLoggingSeverity.error; name = "error"
    case 4...: severity = RTCLoggingSeverity.info; name = "info"
    default: severity = RTCLoggingSeverity.warning; name = "warning"
    }
    RTCSetMinDebugLogLevel(severity)
    return name
  }

  /// Gate the WebRTC audio engine from native code before (or without) the
  /// Flutter engine, e.g. in a CallKit killed-state wake from the AppDelegate.
  /// Forwards to `GravixClientPlugin.setEngineAvailability`. Returns true when
  /// applied to a live audio device module, false when stored and applied at
  /// plugin registration.
  @objc @discardableResult
  public static func setEngineAvailability(isInputAvailable: Bool, isOutputAvailable: Bool) -> Bool {
    GravixClientPlugin.setEngineAvailability(isInputAvailable: isInputAvailable,
                                             isOutputAvailable: isOutputAvailable)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "getPlatformVersion":
      result("iOS " + UIDevice.current.systemVersion)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

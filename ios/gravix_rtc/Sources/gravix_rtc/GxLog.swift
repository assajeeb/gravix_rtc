import Foundation

/// The plugin's log gate (2026-12-08). Level 0 off, 1 error, 2 warn, 3 info,
/// 4 debug; default OFF until Dart sends `setLogLevel` over the
/// `gravix.cloud/fast_connect` channel (see `GravixLog` in lib/src/gravix_log.dart).
/// Messages are autoclosures: nothing is built while the level is below the call.
enum GxLog {
    private static let lock = NSLock()
    private static var _level = 0

    static var level: Int {
        get { lock.lock(); defer { lock.unlock() }; return _level }
        set { lock.lock(); _level = max(0, min(4, newValue)); lock.unlock() }
    }

    private static var explicitFromDart = false

    /// A level from Dart. `explicit`: the app set it, it always applies; else it
    /// is an isolate's build default, applied only while no isolate sent an
    /// explicit level (the gate is per process, Dart's level per isolate).
    @discardableResult
    static func setFromDart(_ value: Int, explicit: Bool) -> Bool {
        lock.lock()
        if explicit {
            explicitFromDart = true
        } else if explicitFromDart {
            lock.unlock()
            return false
        }
        _level = max(0, min(4, value))
        lock.unlock()
        return true
    }

    static func e(_ message: @autoclosure () -> String) { emit(1, message) }
    static func w(_ message: @autoclosure () -> String) { emit(2, message) }
    static func i(_ message: @autoclosure () -> String) { emit(3, message) }
    static func d(_ message: @autoclosure () -> String) { emit(4, message) }

    private static func emit(_ at: Int, _ message: () -> String) {
        guard level >= at else { return }
        NSLog("%@", message())
    }
}

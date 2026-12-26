import Foundation
import IcliPrivate
import IcliSystem

/// What Settings stores for Never, in seconds.
private let never = Int(Int32.max)
/// profiled's merged settings, which it rewrites after every change.
private let effectiveSettings = "/var/mobile/Library/UserConfigurationProfiles/EffectiveUserSettings.plist"
private let springBoard = "com.apple.springboard"
/// SpringBoard turns the Lock Screen off after six seconds whatever Auto-Lock
/// says, unless this key holds another time.
private let lockScreenMinimum = "SBMinimumLockscreenIdleTime"

private func autoLockSeconds() -> Int? {
    let settings = NSDictionary(contentsOfFile: effectiveSettings)?["restrictedValue"] as? [String: Any]
    return ((settings?["maxInactivity"] as? [String: Any])?["value"] as? NSNumber)?.intValue
}
private func lockScreenMinimumSeconds() throws -> Int? {
    let stored = try readPreference(domain: springBoard, key: lockScreenMinimum)["value"]
    return (stored as? NSNumber)?.intValue
}

/// Settings › Display & Brightness › Auto-Lock. `auto_lock_seconds` is null
/// until profiled has written its settings.
///
/// Ported from vphone.
public func autoLock() throws -> [String: Any] {
    #if os(tvOS)
    throw IcliError.unavailable("tvOS has no Auto-Lock.")
    #else
    let seconds = autoLockSeconds(), minimum = try lockScreenMinimumSeconds()
    return ["auto_lock_seconds": seconds.map { $0 as Any } ?? NSNull(), "never": seconds.map { $0 >= never } ?? false,
            "lock_screen_minimum_seconds": minimum.map { $0 as Any } ?? NSNull()]
    #endif
}

/// Sets Auto-Lock in seconds, 0 for Never, and has the Lock Screen follow it.
public func setAutoLock(seconds: Int) throws -> [String: Any] {
    #if os(tvOS)
    throw IcliError.unavailable("tvOS has no Auto-Lock.")
    #else
    try ensure((0 ... never).contains(seconds), "Auto-Lock must be 0 (never) to \(never) seconds")
    let target = seconds == 0 ? never : seconds
    if let error = deviceJSONObject(icli_auto_lock_request_json(Int32(target)))?["error"] as? String { throw IcliError.unavailable(error) }
    try requireDeviceAvailable(pollDeviceCondition(timeout: 10, interval: 0.1) { autoLockSeconds() == target },
                               "profiled did not apply the Auto-Lock change")
    return try matchLockScreenToAutoLock()
    #endif
}

/// Keeps the Lock Screen lit while Auto-Lock is Never, and gives it back its
/// own timeout otherwise. A time that something else stored gives way only to
/// Never. SpringBoard reads the key when it starts, so a new Never holds there
/// from its next start.
/// A host that runs from boot calls this at its start, and whenever
/// `com.apple.managedconfiguration.effectivesettingschanged` is posted.
public func matchLockScreenToAutoLock() throws -> [String: Any] {
    if let seconds = autoLockSeconds() {
        let minimum = try lockScreenMinimumSeconds()
        if seconds >= never, minimum != never { _ = try writePreference(domain: springBoard, key: lockScreenMinimum, value: .int(Int64(never))) }
        if seconds < never, minimum == never { _ = try deletePreference(domain: springBoard, key: lockScreenMinimum) }
    }
    return try autoLock()
}

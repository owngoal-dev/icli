import Foundation
import IcliPrivate
import IcliSystem

private func amfiDeveloperMode(arm: Bool) throws -> [String: Any] {
    guard let reply = deviceJSONObject(icli_amfi_developer_mode_json(arm)) else { throw IcliError.unavailable("amfid sent an unreadable Developer Mode reply.") }
    if let error = reply["error"] as? String { throw IcliError.unavailable(error) }
    try requireDeviceAvailable(reply["success"] as? Bool == true, "amfid refused the Developer Mode request.\(geteuid() == 0 ? "" : " Try again as root.")")
    return reply
}

/// `{enabled, armed, writable}`. amfid on iOS 16.0 leaves `writable` out of its
/// reply, so only an explicit false says that the setting cannot be changed.
public func developerModeStatus() throws -> [String: Any] {
    // Before iOS 16 there is no Developer Mode, so its features are always enabled.
    if ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 16 { return ["enabled": true, "armed": false, "writable": false] }
    let reply = try amfiDeveloperMode(arm: false)
    return ["enabled": reply["status"] as? Bool ?? false, "armed": reply["armed"] as? Bool ?? false, "writable": reply["writable"] as? Bool ?? true]
}

public func enableDeveloperMode() throws -> [String: Any] {
    var status = try developerModeStatus()
    if status["enabled"] as? Bool == true || status["armed"] as? Bool == true {
        status["already_enabled"] = status["enabled"]; status["restart_required"] = status["enabled"] as? Bool != true; return status
    }
    try requireDeviceAvailable(status["writable"] as? Bool == true, "This device does not allow Developer Mode to be changed.")
    _ = try amfiDeveloperMode(arm: true); status = try developerModeStatus()
    try requireDeviceAvailable(status["armed"] as? Bool == true, "amfid accepted the request, but Developer Mode is not armed.")
    status["already_enabled"] = false; status["restart_required"] = true; return status
}

public func lowPowerMode() throws -> [String: Any] {
    try requireDeviceAvailable(icli_low_power_mode_get() >= 0, "powerd's Low Power Mode service is unavailable on this device.")
    return ["enabled": ProcessInfo.processInfo.isLowPowerModeEnabled, "method": "powerd"]
}

public func setLowPowerMode(_ enabled: Bool) throws -> [String: Any] {
    let before = try lowPowerMode()["enabled"] as? Bool ?? false
    switch icli_low_power_mode_set(enabled) {
    case 0: break
    case -1: throw IcliError.unavailable("powerd's Low Power Mode setter is unavailable on this device.")
    case -2: throw IcliError.unavailable("powerd did not answer the Low Power Mode request within 8 seconds.")
    default: throw IcliError.unavailable("powerd refused the Low Power Mode change. The process needs the com.apple.powerd.lowpowermode.allow entitlement.")
    }
    try requireDeviceAvailable(pollDeviceCondition(timeout: 5) {
        ProcessInfo.processInfo.isLowPowerModeEnabled == enabled && icli_low_power_mode_get() == (enabled ? 1 : 0)
    }, "The device did not apply the Low Power Mode change.")
    return ["enabled": enabled, "changed": before != enabled, "method": "powerd"]
}

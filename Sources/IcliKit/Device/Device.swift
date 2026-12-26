import Darwin
import Foundation
import IcliPrivate
import IcliSystem

private let rotationNames: [Int32: String] = [0: "portrait", 90: "landscape-left", 180: "upside-down", 270: "landscape-right"]
private let rotationSpecs = [
    "0": 0, "portrait": 0, "90": 90, "landscape-left": 90, "left": 90,
    "180": 180, "upside-down": 180, "portrait-upside-down": 180, "270": 270, "landscape-right": 270, "right": 270,
]

func deviceLockStatusDict(_ lock: IcliLockStatus = icli_lock_status()) -> [String: Any] { ["locked": lock.locked, "screen_off": lock.screen_off] }
func deviceJSONObject(_ ptr: UnsafeMutablePointer<CChar>?) -> [String: Any]? { takeCString(ptr).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } }
func requireDeviceAvailable(_ ok: Bool, _ message: @autoclosure () -> String) throws { guard ok else { throw IcliError.unavailable(message()) } }
func pollDeviceCondition(timeout: TimeInterval, interval: TimeInterval = 0.05, _ check: () throws -> Bool) throws -> Bool {
    try poll(timeout: timeout, interval: interval) { try check() ? true : nil } != nil
}
private func requireUnit(_ value: Double, _ name: String) throws { try ensure(value.isFinite && (0 ... 1).contains(value), "\(name) must be between 0 and 1") }

public func collectDeviceSnapshot() throws -> [String: Any] {
    icli_private_init()
    var snapshot = try deviceSnapshot()
    snapshot["battery"] = ["fraction": icli_battery_fraction(), "state": icli_battery_state()] as [String: Any]
    snapshot["lock"] = deviceLockStatusDict().merging(["passcode_enabled": icli_passcode_set()]) { $1 }
    return snapshot
}
public func screenInfo() -> [String: Any] {
    icli_private_init()
    let m = icli_screen_metrics(), lock = icli_lock_status()
    return ["width": m.width, "height": m.height, "scale": m.scale, "orientation": m.orientation,
            "locked": lock.locked, "screen_off": lock.screen_off]
}

public func brightness() -> Double { icli_brightness_get() }
public func autoBrightness() -> Bool? { let a = icli_auto_brightness(); return a < 0 ? nil : a == 1 }
public func setBrightness(_ value: Double) throws {
    try requireUnit(value, "brightness")
    if icli_lock_status().screen_off {
        throw IcliError.unavailable("The display is off; wake the screen before changing brightness.")
    }
    let before = icli_brightness_get()
    try ensure(icli_brightness_set(value), "could not set brightness")
    // A real panel can take a moment to report the new level; a virtual display stays fixed with no CoreBrightness state.
    var level = before
    let applied = try pollDeviceCondition(timeout: 2.0) { level = icli_brightness_get(); return abs(level - value) <= 0.02 }
    try requireDeviceAvailable(applied, abs(level - before) < 0.001 && icli_auto_brightness() < 0
        ? "This display has no adjustable backlight." : "The device did not apply the requested brightness.")
}

public func volume(_ category: String = "Audio/Video") -> Double { icli_volume_get(category) }
public func audioState() throws -> [String: Any] { try bridgeJSON(icli_active_audio_json(), "audio state") }
public func setVolume(_ value: Double, category: String = "Audio/Video") throws -> [String: Any] {
    try requireUnit(value, "volume"); try ensure(icli_volume_set(value, category), "could not set volume")
    return ["volume": icli_volume_get(category), "category": category]
}

public func rotationInfo() -> [String: Any] {
    icli_private_init()
    let r = icli_rotation_get()
    return ["degrees": r.degrees, "name": rotationNames[r.degrees] ?? "unknown",
            "locked": r.locked, "device_orientation": r.device_orientation]
}
public func interfaceRotationDegrees() -> Int? { let d = Int(icli_interface_degrees()); return d >= 0 ? d : nil }
private func applyRotation(fail: String, timeout: TimeInterval, unapplied: String,
                           _ set: () -> Bool, _ check: ([String: Any]) -> Bool) throws -> [String: Any] {
    #if os(tvOS)
    throw IcliError.unavailable("tvOS does not rotate its interface.")
    #else
    try ensure(set(), fail)
    var info = rotationInfo()
    let applied = try pollDeviceCondition(timeout: timeout, interval: 0.05) {
        info = rotationInfo()
        return check(info)
    }
    try requireDeviceAvailable(applied, unapplied)
    return info
    #endif
}
public func setRotation(_ spec: String) throws -> [String: Any] {
    guard let degrees = rotationSpecs[spec.lowercased()] else { throw IcliError.failed("unknown rotation: \(spec)") }
    var info = try applyRotation(fail: "could not set rotation to \(degrees)", timeout: 2.0, unapplied: "The device did not apply the requested rotation.",
                                 { icli_rotation_set(Int32(degrees)) }, { $0["degrees"] as? Int32 == Int32(degrees) })
    info["requested"] = degrees; return info
}
public func setRotationLock(_ locked: Bool) throws -> [String: Any] {
    try applyRotation(fail: "could not set rotation lock", timeout: 2.0, unapplied: "The device did not apply the orientation lock change.",
                      { icli_rotation_lock_set(locked) }, { $0["locked"] as? Bool == locked })
}

public func parseOnOff(_ spec: String) throws -> Bool {
    guard let value = ["on": true, "true": true, "1": true, "off": false, "false": false, "0": false][spec.lowercased()] else { throw IcliError.failed("expected on or off: \(spec)") }
    return value
}
public func networkInfo() -> [String: Any] {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return ["addresses": []] }
    defer { freeifaddrs(ifaddr) }
    var addresses: [String] = []
    for iface in sequence(first: first, next: { $0.pointee.ifa_next }) {
        guard let addr = iface.pointee.ifa_addr, [UInt8(AF_INET), UInt8(AF_INET6)].contains(addr.pointee.sa_family) else { continue }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
        addresses.append("\(String(cString: iface.pointee.ifa_name)) \(String(cString: host))")
    }
    return ["addresses": addresses]
}
public func ioregistry(plane: String) throws -> [String: Any] {
    guard let obj = deviceJSONObject(icli_ioreg_json(plane)) else { throw IcliError.failed("ioreg dump failed") }; return obj
}

import Foundation
import IcliPrivate
import IcliSystem

// Ported from vphone. A failure here means that this system or this process
// cannot answer, never that the arguments were wrong.
private func displayReport(_ ptr: UnsafeMutablePointer<CChar>?, _ what: String) throws -> [String: Any] {
    do { return try bridgeJSON(ptr, what) }
    catch let IcliError.failed(message) { throw IcliError.unavailable(message) }
}

/// CoreAnimation's displays, each with its current and available modes, under
/// CADisplay's own property names.
public func displayModes() throws -> [String: Any] { try displayReport(icli_display_modes_json(), "display modes") }

/// FrontBoard's main display (`monitors`) beside CoreAnimation's inventory
/// (`cadisplays`). A monitor's `elements` are what it shows now: applications by
/// their bundle identifier, and `com.apple.lock-screen` or
/// `com.apple.springboard.passcode` while SpringBoard shows those.
/// `missing_methods` names the private getters this system lacks.
/// The process has to run its main run loop, unless this is called on the main
/// thread, which then runs it here. FrontBoard has `timeout` seconds to answer: it
/// says nothing while the display is dark or SpringBoard is still starting.
public func displayLayout(timeout: Double = 20) throws -> [String: Any] {
    try ensure(timeout.isFinite && (0.1 ... 60).contains(timeout), "timeout must be between 0.1 and 60 seconds")
    return try displayReport(icli_display_layout_json(timeout), "display layout")
}

/// Size and scale of the main display as FrontBoard configures it, in points.
/// Needs what `displayLayout` needs.
public func displayMetrics() throws -> [String: Any] {
    guard let monitor = (try displayLayout()["monitors"] as? [[String: Any]])?.first else { throw IcliError.unavailable("FrontBoard reported no main display") }
    var metrics: [String: Any] = ["source": "frontboard_default_main"]
    for key in ["display_id", "bounds", "reference_bounds", "point_scale"] {
        guard let value = monitor[key] else { throw IcliError.unavailable("FrontBoard reported a display without \(key)") }
        metrics[key] = value
    }
    return metrics
}

/// A PNG of the main display at its native pixels, not rotated or resized, and
/// `source`, the display it shows. Needs what `displayLayout` needs; a device
/// with one display gets the same picture from `takeScreenshot`.
public func captureDisplay(path requestedPath: String? = nil, base64: Bool = false) throws -> [String: Any] {
    let path = requestedPath ?? "\(JailbreakRoot.current.scratchDirectory())/icli-display-\(UUID().uuidString).png"
    // As takeScreenshot: a file icli chose stays only when the result names it.
    var reported = false
    defer { if requestedPath == nil, !reported { try? FileManager.default.removeItem(atPath: path) } }
    var result = try displayReport(icli_display_capture_json(path), "display capture")
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    result["bytes"] = data.count; result["mime_type"] = "image/png"
    if base64 { result["data"] = data.base64EncodedString() }
    if !base64 || requestedPath != nil { result["path"] = path; reported = true }
    return result
}

/// The display and GPU objects in the I/O Registry, with their numbers, short strings and small blobs.
public func displayHardware() throws -> [String: Any] { try displayReport(icli_display_hardware_json(), "display hardware") }

/// The HID event services: touch screen, buttons, keyboards, sensors. `count`
/// is all of them, `devices` the first 64, `properties` under IOKit's names.
public func inputDevices() throws -> [String: Any] { try displayReport(icli_input_devices_json(), "input device list") }

import Foundation
import IcliLaunch
import IcliPrivate
import IcliSystem
import Metal
import UIKit
import Vision

public func takeScreenshot(
    path requestedPath: String? = nil, base64: Bool = false, nativeResolution: Bool = false) throws -> [String: Any] {
    try requireCaptureCoordinateSpace()
    icli_private_init()
    let path = requestedPath ?? scratchJPEG("icli")
    // Remove self-chosen scratch files unless reported back; leave caller-chosen paths alone.
    var reported = false
    defer { if requestedPath == nil, !reported { try? FileManager.default.removeItem(atPath: path) } }
    try ensure(icli_screenshot_jpeg(path, 0.8, 800_000, nativeResolution), "screenshot failed")
    let data = try Data(contentsOf: URL(fileURLWithPath: path))
    guard let image = UIImage(data: data)?.cgImage else { throw IcliError.failed("screenshot is not a valid image") }
    var result: [String: Any] = ["bytes": data.count, "mime_type": "image/jpeg", "width": image.width,
                                 "height": image.height, "coordinate_scale": Double(image.width) / icli_screen_metrics().width]
    if base64 { result["data"] = data.base64EncodedString() }
    if !base64 || requestedPath != nil { result["path"] = path; reported = true }
    return result
}

func requirePointInput() throws {
    #if os(tvOS)
    throw IcliError.unavailable("tvOS has no touch screen or pointer; move focus with `input hid 12 66`…`69` (up, down, left, right) and select with `input hid 12 65`.")
    #endif
}

private func requirePoint(_ x: Double, _ y: Double) throws { try requirePointInput(); try validatePoint(x, y) }

public func tap(x: Double, y: Double) throws -> [String: Any] {
    try requirePoint(x, y); try ensure(icli_hid_tap(x, y), "hid tap unavailable"); return ["x": x, "y": y]
}
public func doubleTap(x: Double, y: Double, interval: Double = 0.1) throws -> [String: Any] {
    try requirePoint(x, y); try validateDuration(interval, name: "interval", maximum: 1)
    try ensure(icli_hid_double_tap(x, y, interval), "hid double-tap unavailable"); return ["x": x, "y": y]
}
public func longPress(x: Double, y: Double, seconds: Double) throws -> [String: Any] {
    try requirePoint(x, y); try validateDuration(seconds, name: "seconds")
    try ensure(icli_hid_long_press(x, y, seconds), "hid long-press unavailable"); return ["x": x, "y": y, "seconds": seconds]
}
public func swipe(
    x1: Double, y1: Double, x2: Double, y2: Double, seconds: Double, steps: Int = 20) throws -> [String: Any] {
    try requirePoint(x1, y1); try validatePoint(x2, y2); try validateDuration(seconds, name: "seconds")
    try ensure((1 ... 2000).contains(steps), "steps must be 1–2000")
    try ensure(icli_hid_swipe(x1, y1, x2, y2, seconds, Int32(steps)), "hid swipe unavailable")
    return ["from": [x1, y1], "to": [x2, y2]]
}
public func drag(
    points: [(Double, Double)], seconds: Double, hold: Double = 0.5, steps: Int = 20) throws -> [String: Any] {
    try requirePointInput()
    try ensure((2 ... 1000).contains(points.count) && (points.count - 1 ... 2000).contains(steps), "drag needs 2–1000 points and steps >= segments, up to 2000")
    for (x, y) in points { try validatePoint(x, y) }
    try validateDuration(seconds, name: "seconds"); try validateDuration(hold, name: "hold", allowZero: true)
    try ensure(icli_hid_drag(points.map(\.0), points.map(\.1), Int32(points.count), hold, seconds, Int32(steps)), "hid drag unavailable")
    return ["points": points.count]
}

public func pressButton(_ name: String) throws -> [String: Any] {
    if ["volume-up", "volume-down", "mute"].contains(name) { return try bridgeJSON(icli_audio_button_json(name), "audio button response") }
    if name == "wake" {
        try ensure(icli_wake(), "wake failed")
        #if os(tvOS)
        try dismissScreenSaver()
        #endif
        return deviceLockStatusDict().merging(["button": name]) { $1 }
    }
    #if !os(tvOS)
    if name == "power" { return try pressSideButton() }
    #endif
    try ensure(icli_hid_button(name), "unknown or failed button: \(name)"); return ["button": name]
}

#if !os(tvOS)
/// SpringBoard acts on the side button a moment later. Until then everything still reads
/// the old state, so wait for the change; a call or an alarm may take the press instead.
private func pressSideButton() throws -> [String: Any] {
    let wasOff = icli_lock_status().screen_off
    try ensure(icli_hid_button("power"), "the side button failed")
    _ = try pollDeviceCondition(timeout: 3, interval: 0.02) { icli_lock_status().screen_off != wasOff }
    return deviceLockStatusDict().merging(["button": "power"]) { $1 }
}
#endif

#if os(tvOS)
// Wake leaves the tvOS screen saver up; ask PineBoard first, and only press Select if it stays.
private func dismissScreenSaver() throws {
    func gone(_ s: Double) throws -> Bool { try pollDeviceCondition(timeout: s, interval: 0.1) { frontmostApp()["bundle_id"] as? String != "com.apple.IdleScreen" } }
    if try gone(0) || (icli_deactivate_screen_saver() && gone(1.5)) { return }
    _ = try hidPress(page: 0x0C, usage: 0x41)
    try ensure(gone(5), "wake failed: the screen saver stayed on screen")
}
#endif

/// `stopped` is asked before each character; the answer then says how many were sent.
public func typeText(_ text: String, delayMS: Double = 30, stopped: () -> Bool = { false }) throws -> [String: Any] {
    try ensure(!text.isEmpty && text.utf8.count <= 64 * 1024 && delayMS.isFinite && (0 ... 1000).contains(delayMS), "text must contain 1–65536 bytes and delay-ms must be 0–1000")
    var sent = 0
    for ch in text {
        if stopped() { return ["sent": sent, "method": "unicode_hid", "stopped": true] }
        try ensure(icli_hid_text(String(ch)), "Unicode HID input unavailable"); sent += 1; Thread.sleep(forTimeInterval: delayMS / 1000)
    }
    return ["sent": sent, "method": "unicode_hid"]
}
public func pasteText(_ text: String) throws -> [String: Any] {
    try ensure(!text.isEmpty && text.utf8.count <= 64 * 1024, "text must contain 1–65536 bytes"); try ensure(icli_hid_text(text), "Unicode HID input unavailable")
    return ["sent": text.count, "method": "unicode_hid"]
}
public func openURL(_ url: String) throws -> [String: Any] {
    try ensure(icli_open_url(url), "open url failed"); return ["url": url]
}

public func pressKey(_ name: String) throws -> [String: Any] {
    let keys: [String: UInt16] = ["return": 0x28, "enter": 0x28, "delete": 0x2A, "backspace": 0x2A, "tab": 0x2B,
                                  "escape": 0x29, "space": 0x2C, "up": 0x52, "down": 0x51, "left": 0x50,
                                  "right": 0x4F, "home": 0x4A, "end": 0x4D, "pageup": 0x4B, "pagedown": 0x4E]
    let modKeys: [String: UInt16] = ["cmd": 0xE3, "command": 0xE3, "ctrl": 0xE0, "control": 0xE0,
                                     "shift": 0xE1, "alt": 0xE2, "option": 0xE2]
    let parts = name.lowercased().split(separator: "+").map(String.init)
    let modifiers = try parts.dropLast().map { p -> UInt16 in guard let k = modKeys[p] else { throw IcliError.failed("unknown modifier: \(p)") }; return k }
    let key = parts.last ?? "", letter = key.utf8.count == 1 ? key.utf8.first : nil
    guard let usage = keys[key] ?? letter.flatMap({ (97 ... 122).contains($0) ? UInt16($0 - 97 + 4) : nil }) else { throw IcliError.failed("unknown key: \(name)") }
    defer { for m in modifiers.reversed() { _ = icli_hid_key(0x07, m, false) } }
    for code in modifiers + [usage] { try ensure(icli_hid_key(0x07, code, true), "HID keyboard unavailable") }
    usleep(20000); try ensure(icli_hid_key(0x07, usage, false), "HID key release failed")
    return ["key": name, "dispatched": true]
}

public func recognizeScreen(languages: [String], minConfidence: Float) throws -> [String: Any] {
    try requireCaptureCoordinateSpace()
    try ensure(!languages.isEmpty && minConfidence.isFinite && (0 ... 1).contains(minConfidence), "provide languages and confidence between 0 and 1")
    return try withTempCapture("icli-ocr", "OCR screenshot failed") { try recognizeImage(path: $0, languages: languages, minConfidence: minConfidence) }
}

private func recognizeImage(path: String, languages: [String], minConfidence: Float) throws -> [String: Any] {
    guard let src = UIImage(contentsOfFile: path)?.cgImage else { throw IcliError.failed("OCR image missing") }
    // Without Metal (e.g. iOS 15 over SSH), Vision's CoreImage context falls back to OpenGL ES and crashes.
    func unavailable(_ reason: String) -> IcliError { .unavailable("System text recognition is unavailable on this device: \(reason)") }
    guard MTLCreateSystemDefaultDevice() != nil else { throw unavailable("it has no Metal device") }
    let pointSize = pointSizeMatching(image: src), longEdge = CGFloat(max(src.width, src.height))
    let scale = 1600 / longEdge
    let scaled = longEdge > 1600 ? (renderImage(UIImage(cgImage: src, scale: 1, orientation: .up), size: CGSize(width: max(Int(CGFloat(src.width) * scale), 1), height: max(Int(CGFloat(src.height) * scale), 1))).cgImage ?? src) : src
    do {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate; request.usesLanguageCorrection = false; request.recognitionLanguages = languages
        try VNImageRequestHandler(cgImage: scaled, options: [:]).perform([request])
        let blocks: [[String: Any]] = (request.results ?? []).compactMap { obs in
            guard let top = obs.topCandidates(1).first, top.confidence >= minConfidence else { return nil }
            let box = obs.boundingBox
            return ["text": top.string, "confidence": top.confidence, "x": box.midX * pointSize.width,
                    "y": (1 - box.midY) * pointSize.height, "width": box.width * pointSize.width, "height": box.height * pointSize.height]
        }
        return ["blocks": blocks, "count": blocks.count, "engine": "vision"]
    } catch { throw unavailable(error.localizedDescription) }
}

public func uiElements(
    maxElements: Int = 250, visibleOnly: Bool = true, clickableOnly: Bool = false, limit: Int? = nil) throws -> [String: Any] {
    try ensure((1 ... 2000).contains(maxElements) && (limit.map { (1 ... 2000).contains($0) } ?? true), "element limits must be between 1 and 2000")
    let shown = try frontmostPIDs()
    var result = try bridgeJSON(icli_ax_elements_json(shown.app, shown.shell, Int32(maxElements)), "AX response")
    var elements = appDicts(result, "elements")
    if visibleOnly { elements = elements.filter { $0["visible"] as? Bool == true } }
    if clickableOnly { elements = elements.filter { $0["clickable"] as? Bool == true } }
    if let limit { elements = Array(elements.prefix(limit)) }
    result["elements"] = elements; result["count"] = elements.count
    result["app_elements"] = elements.filter { $0["system"] == nil }.count; return result
}

public func describeScreen() throws -> [String: Any] {
    try requireCaptureCoordinateSpace(); let frontmost = frontmostApp()
    return try withTempCapture("icli-describe", "screen capture failed") { path in
        guard let image = UIImage(contentsOfFile: path), let original = image.cgImage else { throw IcliError.failed("screen capture failed") }
        let pointSize = pointSizeMatching(image: original)
        guard let jpeg = renderImage(image, size: pointSize).jpegData(compressionQuality: 0.8) else { throw IcliError.failed("snapshot JPEG encoding failed") }
        func capture(_ body: () throws -> Any) -> Any {
            do { return try body() } catch let e as IcliError { return e.payload } catch { return ["error": "failed", "message": error.localizedDescription] }
        }
        let screen = screenInfo()
        let elements = capture { try uiElements() }
        let ocr = capture { try recognizeImage(path: path, languages: ["zh-Hans", "en-US"], minConfidence: 0.3) }
        let after = frontmostApp()
        return [
            "frontmost": frontmost, "screen": screen, "elements": elements, "ocr": ocr,
            "screenshot": ["data": jpeg.base64EncodedString(), "mime_type": "image/jpeg", "width": pointSize.width, "height": pointSize.height, "coordinate_scale": 1, "bytes": jpeg.count],
            "context_changed": frontmost["verified"] as? Bool != true || after["verified"] as? Bool != true || after["bundle_id"] as? String != frontmost["bundle_id"] as? String,
        ]
    }
}

public func elementAt(x: Double, y: Double) throws -> [String: Any] {
    try validatePoint(x, y); let shown = try frontmostPIDs()
    return try bridgeJSON(icli_ax_element_at_json(shown.app, shown.shell, x, y), "AX response")
}
public func restoreAccessibilitySwitches() { icli_ax_restore_switches() }

public struct ElementSelector {
    public let text: String?
    public let identifier: String?
    public let role: String?
    public let match: String
    public let index: Int

    public init(
        text: String?, identifier: String? = nil, role: String? = nil, match: String = "contains", index: Int = 0) throws {
        try ensure((text?.isEmpty == false || identifier?.isEmpty == false) && ["contains", "exact"].contains(match) && index >= 0, "provide text or identifier, match contains/exact, and a nonnegative index")
        self.text = text; self.identifier = identifier; self.role = role; self.match = match; self.index = index
    }

    /// Tests one accessibility element without querying the screen.
    /// Apply `index` to the filtered collection of matches.
    public func matches(_ element: [String: Any]) -> Bool {
        if let role, (role == "control" ? element["clickable"] as? Bool != true
            : (role != "element" && element["role"] as? String != role)) { return false }
        if let identifier { return element["identifier"] as? String == identifier || element["label"] as? String == identifier }
        guard let text else { return false }
        return ["label", "identifier", "value"].contains {
            let value = element[$0] as? String ?? ""
            return match == "exact" ? value.compare(text, options: .caseInsensitive) == .orderedSame
                : value.localizedCaseInsensitiveContains(text)
        }
    }
}

private func selectedElements(_ selector: ElementSelector) throws -> [[String: Any]] {
    let result = try uiElements(maxElements: 2000)
    try ensure(result["truncated"] as? Bool != true, "AX query was truncated; narrow the screen before selecting an element")
    let hits = appDicts(result, "elements").filter(selector.matches)
    // Only the system answered, with an alert over the app, so a miss says nothing about the app.
    if hits.isEmpty, let problem = result["app_error"] as? String { throw IcliError.failed(problem) }
    return hits
}

public func tapElement(_ selector: ElementSelector) throws -> [String: Any] {
    try requirePointInput()
    let hits = try selectedElements(selector)
    guard hits.indices.contains(selector.index) else { throw IcliError.failed("element not found") }
    let hit = hits[selector.index]
    guard let x = hit["x"] as? Double, let y = hit["y"] as? Double else { throw IcliError.failed("element has no tap point") }
    _ = try tap(x: x, y: y); return ["tapped": true, "element": hit]
}

public func waitForElement(
    _ selector: ElementSelector, appear: Bool, timeout: TimeInterval, interval: TimeInterval = 0.3) throws -> [String: Any] {
    try ensure(timeout.isFinite && (0 ... 60).contains(timeout) && interval.isFinite && (0.1 ... 5).contains(interval), "timeout must be 0–60 seconds and interval 0.1–5 seconds")
    let start = ProcessInfo.processInfo.systemUptime
    var problem: Error?
    let hit: [String: Any]? = try poll(timeout: timeout, interval: interval) {
        // An app that is still starting does not answer. That says nothing about the element, so ask again.
        let hits: [[String: Any]]
        do { hits = try selectedElements(selector); problem = nil } catch { problem = error; return nil }
        let present = hits.indices.contains(selector.index)
        guard present == appear else { return nil }
        return ["found": present, "disappeared": !present, "waited_ms": Int((ProcessInfo.processInfo.systemUptime - start) * 1000), "element": present ? hits[selector.index] : [:]]
    }
    guard let hit else { throw problem ?? IcliError.failed("element wait timed out") }; return hit
}

func validatePoint(_ x: Double, _ y: Double) throws {
    let m = icli_screen_metrics()
    try ensure(x.isFinite && y.isFinite && x >= 0 && y >= 0 && x < m.width && y < m.height, "coordinates must be finite points inside the screen")
}
func resolveInputPoint(_ x: Double, _ y: Double, normalized: Bool, _ convert: (Double, Double) -> (Double, Double)) throws -> (Double, Double) {
    if normalized { try ensure(x.isFinite && y.isFinite && (0 ... 1).contains(x) && (0 ... 1).contains(y), "normalized coordinates must be between 0 and 1"); return (x, y) }
    try validatePoint(x, y); return convert(x, y)
}
func validateDuration(_ value: Double, name: String, maximum: Double = 60, allowZero: Bool = false) throws {
    try ensure(value.isFinite && value <= maximum && (allowZero ? value >= 0 : value > 0), "\(name) must be \(allowZero ? "nonnegative" : "positive") and at most \(maximum) seconds")
}

private func scratchJPEG(_ prefix: String) -> String { "\(JailbreakRoot.current.scratchDirectory())/\(prefix)-\(UUID().uuidString).jpg" }
private func withTempCapture<T>(_ prefix: String, _ failure: String, _ body: (String) throws -> T) throws -> T {
    let path = scratchJPEG(prefix); defer { try? FileManager.default.removeItem(atPath: path) }
    try ensure(icli_screenshot_jpeg(path, 0.9, 0, true), failure); return try body(path)
}
private func renderImage(_ image: UIImage, size: CGSize) -> UIImage {
    let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
}
private func pointSizeMatching(image: CGImage) -> CGSize {
    let m = icli_screen_metrics()
    return (image.width > image.height) == (m.width > m.height)
        ? CGSize(width: m.width, height: m.height) : CGSize(width: m.height, height: m.width)
}

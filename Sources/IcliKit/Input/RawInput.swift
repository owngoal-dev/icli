import Foundation
import IcliPrivate

public enum TouchPhase: String, CaseIterable {
    case down, move, up
    var bridgeValue: Int32 { switch self { case .down: return 0; case .move: return 1; case .up: return 3 } }
}

public struct TouchEvent {
    public let phase: TouchPhase
    public let x: Double
    public let y: Double
    public let delayMS: Double

    public init(phase: TouchPhase, x: Double, y: Double, delayMS: Double = 0) { self.phase = phase; self.x = x; self.y = y; self.delayMS = delayMS }

    public static func list(fromJSON json: String) throws -> [TouchEvent] {
        guard let rows = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] else { throw IcliError.failed("events must be a JSON array of {phase,x,y,delay_ms}") }
        return try rows.map { row in
            guard let phase = (row["phase"] as? String).flatMap(TouchPhase.init(rawValue:)) else { throw IcliError.failed("each event needs a phase: down, move or up") }
            guard let x = (row["x"] as? NSNumber)?.doubleValue, let y = (row["y"] as? NSNumber)?.doubleValue else { throw IcliError.failed("each event needs numeric x and y") }
            guard let delayMS = ((row["delay_ms"] ?? 0) as? NSNumber)?.doubleValue else { throw IcliError.failed("delay_ms must be a number") }
            return TouchEvent(phase: phase, x: x, y: y, delayMS: delayMS)
        }
    }
}

public func touch(_ phase: TouchPhase, x: Double, y: Double, normalized: Bool = false) throws -> [String: Any] {
    try requirePointInput()
    let (nx, ny) = try digitizerPoint(x, y, normalized: normalized)
    guard icli_hid_touch(phase.bridgeValue, nx, ny) else { throw hidUnavailable }
    return ["phase": phase.rawValue, "x": x, "y": y, "normalized": normalized, "digitizer_x": nx, "digitizer_y": ny]
}

/// Both fingers go down, move or lift together, as in a pinch or a rotation.
///
/// Ported from vphone.
public func twoFingerTouch(
    _ phase: TouchPhase, first: (x: Double, y: Double), second: (x: Double, y: Double), normalized: Bool = false) throws -> [String: Any] {
    try requirePointInput()
    let a = try digitizerPoint(first.x, first.y, normalized: normalized), b = try digitizerPoint(second.x, second.y, normalized: normalized)
    guard icli_hid_touch2(phase.bridgeValue, a.0, a.1, b.0, b.1) else { throw hidUnavailable }
    let fingers = [(first, a), (second, b)].map { ["x": $0.0.x, "y": $0.0.y, "digitizer_x": $0.1.0, "digitizer_y": $0.1.1] }
    return ["phase": phase.rawValue, "normalized": normalized, "fingers": fingers]
}

public func touchSequence(_ events: [TouchEvent], normalized: Bool = false) throws -> [String: Any] {
    try requirePointInput()
    try ensure((1 ... 10000).contains(events.count), "a sequence needs 1–10000 events")
    try ensure(events.allSatisfy { $0.delayMS.isFinite && (0 ... 60000).contains($0.delayMS) }
        && events.reduce(0) { $0 + $1.delayMS } <= 300_000,
        "delay_ms must be 0–60000 per event and at most 300000 in total")
    let points = try events.map { try digitizerPoint($0.x, $0.y, normalized: normalized) }
    let start = ProcessInfo.processInfo.systemUptime
    var down = false
    for (event, point) in zip(events, points) {
        guard icli_hid_touch(event.phase.bridgeValue, point.0, point.1) else {
            if down { _ = icli_hid_touch(TouchPhase.up.bridgeValue, point.0, point.1) }; throw hidUnavailable
        }
        down = event.phase != .up
        if event.delayMS > 0 { Thread.sleep(forTimeInterval: event.delayMS / 1000) }
    }
    return ["events": events.count, "normalized": normalized, "finger_down": down,
            "duration_ms": Int((ProcessInfo.processInfo.systemUptime - start) * 1000)]
}

public func hidEvent(page: Int, usage: Int, down: Bool) throws -> [String: Any] {
    try ensure((1 ... 0xFFFF).contains(page) && (1 ... 0xFFFF).contains(usage), "page and usage must be 1–0xFFFF")
    guard icli_hid_key(UInt16(page), UInt16(usage), down) else { throw hidUnavailable }
    return ["page": page, "usage": usage, "action": down ? "down" : "up"]
}
public func hidPress(page: Int, usage: Int) throws -> [String: Any] {
    _ = try hidEvent(page: page, usage: usage, down: true); usleep(100_000)
    try ensure(icli_hid_key(UInt16(page), UInt16(usage), false), "HID key release failed")
    return ["page": page, "usage": usage, "action": "press"]
}

private let hidUnavailable = IcliError.unavailable("HID event injection is unavailable on this device.")
private func digitizerPoint(_ x: Double, _ y: Double, normalized: Bool) throws -> (Double, Double) {
    try resolveInputPoint(x, y, normalized: normalized) { var nx = 0.0, ny = 0.0; icli_screen_point_to_digitizer($0, $1, &nx, &ny); return (nx, ny) }
}

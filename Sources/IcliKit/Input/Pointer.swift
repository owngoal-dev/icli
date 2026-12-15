import Foundation
import IcliPrivate

public struct PointerButtons: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let primary = PointerButtons(rawValue: 1)
    public static let secondary = PointerButtons(rawValue: 2)
    public static let middle = PointerButtons(rawValue: 4)
    public static let all: PointerButtons = [.primary, .secondary, .middle]

    public init(name: String) throws {
        let map: [String: Self] = ["primary": .primary, "secondary": .secondary, "middle": .middle]
        guard let button = map[name] else { throw IcliError.failed("button must be primary, secondary or middle") }
        self = button
    }
}

public enum ScrollPhase: String, CaseIterable, Sendable {
    case began, changed, ended, cancelled
    public var bits: Int32 {
        switch self { case .began: return 1; case .changed: return 2; case .ended: return 4; case .cancelled: return 8 }
    }
}

public let maximumScrollDelta = 10000.0

public func pointerMove(x: Double, y: Double, normalized: Bool = false, buttons: PointerButtons? = nil) throws -> [String: Any] {
    try requirePointInput()
    let (nx, ny) = try resolveInputPoint(x, y, normalized: normalized) { let m = icli_screen_metrics(); return ($0 / m.width, $1 / m.height) }
    if let buttons { try validateButtons(buttons) }
    try checkPointer(icli_pointer_move(nx, ny, Int32(buttons?.rawValue ?? -1)))
    var result: [String: Any] = ["x": x, "y": y, "normalized": normalized, "pointer_x": nx, "pointer_y": ny]
    if let buttons { result["buttons"] = buttons.rawValue }
    return result
}
public func pointerButtons(_ buttons: PointerButtons) throws -> [String: Any] {
    try requirePointInput(); try validateButtons(buttons)
    try checkPointer(icli_pointer_buttons(Int32(buttons.rawValue)))
    return ["buttons": buttons.rawValue]
}
public func pointerScroll(_ phase: ScrollPhase, dx: Double = 0, dy: Double = 0) throws -> [String: Any] {
    try requirePointInput(); try validateDeltas(dx, dy); try sendScroll(phase, dx, dy)
    return ["phase": phase.rawValue, "dx": dx, "dy": dy]
}

public func pointerClick(
    x: Double, y: Double, normalized: Bool = false, button: PointerButtons = .primary,
    count: Int = 1, hold: Double = 0.05, hover: Double = 0) throws -> [String: Any] {
    try requirePointInput(); try validateButtons(button)
    try ensure(button.rawValue.nonzeroBitCount == 1, "click one button at a time")
    try ensure((1 ... 3).contains(count), "count must be 1–3")
    try validateDuration(hold, name: "hold", maximum: 10, allowZero: true); try validateDuration(hover, name: "hover", maximum: 10, allowZero: true)
    var result = try pointerMove(x: x, y: y, normalized: normalized, buttons: [])
    if hover > 0 { Thread.sleep(forTimeInterval: hover) }
    for index in 0 ..< count {
        if index > 0 { Thread.sleep(forTimeInterval: 0.08) }
        try checkPointer(icli_pointer_buttons(Int32(button.rawValue)))
        if hold > 0 { Thread.sleep(forTimeInterval: hold) }
        try checkPointer(icli_pointer_buttons(0))
    }
    result["button"] = button.rawValue; result["count"] = count
    return result
}

public func pointerScrollGesture(
    x: Double, y: Double, normalized: Bool = false, dx: Double, dy: Double,
    seconds: Double = 0.3, steps: Int = 15) throws -> [String: Any] {
    try requirePointInput()
    try ensure((1 ... 2000).contains(steps), "steps must be 1–2000")
    try validateDuration(seconds, name: "seconds", allowZero: true)
    try validateDeltas(dx, dy, steps: Double(steps), suffix: " per step")
    var result = try pointerMove(x: x, y: y, normalized: normalized)
    try sendScroll(.began)
    let count = Double(steps), pause = seconds / count
    do {
        for _ in 0 ..< steps {
            try sendScroll(.changed, dx / count, dy / count)
            if pause > 0 { Thread.sleep(forTimeInterval: pause) }
        }
    } catch { _ = icli_pointer_scroll(ScrollPhase.cancelled.bits, 0, 0); throw error }
    try sendScroll(.ended)
    result["dx"] = dx; result["dy"] = dy; result["steps"] = steps
    return result
}

private func sendScroll(_ phase: ScrollPhase, _ dx: Double = 0, _ dy: Double = 0) throws { try checkPointer(icli_pointer_scroll(phase.bits, dx, dy)) }
private func validateDeltas(_ dx: Double, _ dy: Double, steps: Double = 1, suffix: String = "") throws {
    for (name, delta) in [("dx", dx), ("dy", dy)] {
        try ensure(delta.isFinite && abs(delta) / steps <= maximumScrollDelta, "\(name)\(suffix) must be a number within ±\(Int(maximumScrollDelta))")
    }
}
private func validateButtons(_ buttons: PointerButtons) throws { try ensure(PointerButtons.all.isSuperset(of: buttons), "buttons must be a whole number within 0…7") }
private func checkPointer(_ status: Int32) throws {
    switch Int(status) {
    case ICLI_POINTER_OK: return
    case ICLI_POINTER_UNAVAILABLE: throw IcliError.unavailable("The virtual pointer is unavailable on this device.")
    case ICLI_POINTER_REFUSED: throw IcliError.unavailable("iOS refused to create the virtual pointing device.")
    case ICLI_POINTER_NOT_READY: throw IcliError.failed("The virtual pointing device is not ready yet; try again.")
    default: throw IcliError.failed("The pointer event could not be delivered.")
    }
}

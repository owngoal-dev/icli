import Foundation
import IcliPrivate
import IcliSystem

/// The settings of Settings › Accessibility that are on or off.
public enum AccessibilityFeature: String, CaseIterable {
    case voiceOver = "voiceover", assistiveTouch = "assistive_touch", switchControl = "switch_control"
    case reduceMotion = "reduce_motion", fullKeyboardAccess = "full_keyboard_access"

    /// What the alert at the first use stores once the user agrees. Without
    /// it the alert waits on the device and the setting goes off again.
    fileprivate var confirmation: (domain: String, key: String, value: PreferenceValue)? {
        switch self {
        case .switchControl: ("com.apple.AssistiveTouch", "AXSAssistiveTouchSwitchUsageConfirmedPreference", .bool(true))
        case .voiceOver: ("com.apple.Accessibility", "VoiceOverTouchUsageConfirmed", .int(1))
        case .assistiveTouch, .reduceMotion, .fullKeyboardAccess: nil
        }
    }
}

public enum TextSize: String, CaseIterable { case xs, s, m, l, xl, xxl, xxxl, ax1, ax2, ax3, ax4, ax5 }

private let textSizeKey = "text_size"
private func storedValue(_ key: String) throws -> Any? { (try accessibilitySettings()["features"] as? [String: Any])?[key] }

/// `features` by name, and in `unavailable` the ones this system does not have.
///
/// Ported from vphone.
public func accessibilitySettings() throws -> [String: Any] { try bridgeJSON(icli_ax_settings_json(), "accessibility settings") }

public func setAccessibility(_ feature: AccessibilityFeature, enabled: Bool) throws -> [String: Any] {
    try apply(feature.rawValue, enabled) {
        if enabled, let first = feature.confirmation { _ = try writePreference(domain: first.domain, key: first.key, value: first.value) }
        return icli_ax_setting_set(feature.rawValue, enabled)
    }
}
public func setTextSize(_ size: TextSize) throws -> [String: Any] {
    try apply(textSizeKey, size.rawValue) { icli_ax_text_size_set(size.rawValue) }
}

private func apply<T: Equatable>(_ key: String, _ value: T, _ set: () throws -> Bool) throws -> [String: Any] {
    let missing = IcliError.unavailable("\(key) is not available on this system")
    guard try storedValue(key) != nil, try set() else { throw missing }
    // The system can take a setting back a moment after it was stored, so only the later reading counts.
    Thread.sleep(forTimeInterval: 2)
    let settled = try storedValue(key) as? T
    guard settled == value else {
        throw IcliError.unavailable("the system changed \(key) back to \(settled.map { "\($0)" } ?? "an unknown value") after it was set to \(value)")
    }
    return ["feature": key, "value": value]
}

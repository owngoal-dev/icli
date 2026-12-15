import Foundation
import IcliPrivate
import IcliSystem

private func runNotify(_ name: String, _ call: (String) -> UInt32) throws {
    try ensure(!name.isEmpty && !name.contains("\0"), "pass a notification name, such as com.apple.springboard.lockcomplete")
    switch call(name) {
    case 0: return
    case 1: throw IcliError.failed("notifyd rejected the notification name '\(name)'")
    case 7: throw IcliError.unavailable("notifyd did not allow this process to post or change '\(name)'; it may be reserved for root")
    case 9: throw IcliError.unavailable("notifyd is not reachable")
    case let status: throw IcliError.unavailable("notifyd failed with status \(status) for '\(name)'")
    }
}

public func postDarwinNotification(_ name: String, state: UInt64? = nil) throws -> [String: Any] {
    var delivered = false
    try runNotify(name) { icli_notify_post($0, state != nil, state ?? 0, &delivered) }
    var result: [String: Any] = ["name": name, "posted": true, "delivered": delivered]
    if let state { result["state"] = state }
    return result
}

public func darwinNotificationState(_ name: String) throws -> [String: Any] {
    var state: UInt64 = 0
    try runNotify(name) { icli_notify_get_state($0, &state) }
    return ["name": name, "state": state]
}

import Foundation
import IcliLaunchPrivate
@_exported import IcliSystem // launchApp throws IcliError; expose IcliSystem without a second import.

public func lockState() -> [String: Any] {
    let lock = icli_lock_status()
    return ["locked": lock.locked, "screen_off": lock.screen_off]
}

public func frontmostApp() -> [String: Any] {
    (try? decodeBridgeJSON(takeCString(icli_frontmost_app_json()), "frontmost application"))
        ?? ["bundle_id": SystemShell.bundleID, "verified": false, "source": "unavailable"]
}

public func launchApp(_ bundleID: String) throws -> [String: Any] {
    let apps = try listApps()["apps"] as? [[String: Any]] ?? []
    guard !bundleID.isEmpty, apps.contains(where: { $0["bundle_id"] as? String == bundleID }) else {
        throw IcliError.failed("app not found: \(bundleID)")
    }
    var refusal: UnsafeMutablePointer<CChar>?
    let result = icli_launch_app(bundleID, &refusal)
    let reason = takeCString(refusal)
    if result == IcliLaunchLocked { throw IcliError.locked }
    if result != IcliLaunchAccepted {
        throw IcliError.failed("launch refused: \(bundleID)" + (reason.map { ": \($0)" } ?? ""))
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    repeat {
        if frontmostApp()["bundle_id"] as? String == bundleID { return ["launched": bundleID, "frontmost": true] }
        Thread.sleep(forTimeInterval: 0.1)
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw IcliError.failed("app did not become frontmost: \(bundleID)")
}

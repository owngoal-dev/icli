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
    guard waitUntilFrontmost(bundleID) else { throw IcliError.failed("app did not become frontmost: \(bundleID)") }
    return ["launched": bundleID, "frontmost": true]
}

/// Whether the app comes to the front within `timeout` seconds. While the app before it is still leaving the screen, both
/// are focal and `frontmostApp` cannot verify its answer; one that stays unverified counts after two seconds.
public func waitUntilFrontmost(_ bundleID: String, timeout: TimeInterval = 5) -> Bool {
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    let deadline = now() + timeout
    var unverifiedSince: TimeInterval?
    // Warm activations often settle within one or two frames; start short and back off for cold launches.
    var interval: TimeInterval = 0.03
    while true {
        let front = frontmostApp(), isFront = front["bundle_id"] as? String == bundleID
        if isFront, front["verified"] as? Bool == true { return true }
        unverifiedSince = isFront ? unverifiedSince ?? now() : nil
        if let since = unverifiedSince, now() - since >= 2 { return true }
        let remaining = deadline - now()
        if remaining <= 0 { return isFront }
        Thread.sleep(forTimeInterval: min(interval, remaining))
        interval = min(0.1, interval * 2)
    }
}

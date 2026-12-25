import Foundation
import IcliPrivate
import IcliSystem

// The fourth wrong passcode makes iOS wait a minute (Apple Platform Security; older systems wait after the fifth). Never make that attempt.
public let passcodeFailureCeiling = 3
public let defaultPasscodeFailureLimit = 3

public enum PasscodeUnlockStatus: Int {
    case unlocked = 0, rejected = 3, rejectedCached = 4, refused = 5, systemError = 6
    public var name: String {
        switch self {
        case .unlocked: return "unlocked"; case .rejected: return "rejected"; case .rejectedCached: return "rejected_cached"
        case .refused: return "refused"; case .systemError: return "system_error"
        }
    }
}

public func passcodeStatus(ledger: PasscodeLedger = PasscodeLedger()) throws -> [String: Any] {
    var report = try keybagInfo()
    let failures = try ledger.withLock { state -> Int in
        state.startOver(lockState: report["lock_state"] as? Int, failedAttempts: report["failed_attempts"] as? Int)
        return state.failures
    }
    report.merge(["ledger_failures": failures, "ledger_path": ledger.path,
                  "attempts_remaining": attemptsRemaining(report, failures, defaultPasscodeFailureLimit),
                  "lock_screen": deviceLockStatusDict()]) { $1 }
    return report
}
public func forgetPasscodeAttempts(ledger: PasscodeLedger = PasscodeLedger()) throws -> [String: Any] {
    let cleared = try ledger.clear()
    return ["cleared": cleared ?? 0, "was_unreadable": cleared == nil, "ledger_path": ledger.path]
}

public func unlockDevice(
    passcode: inout [UInt8], limit: Int = defaultPasscodeFailureLimit,
    checkOnly: Bool = false, ledger: PasscodeLedger = PasscodeLedger()) throws -> [String: Any] {
    defer { wipe(&passcode) }
    try ensure((1 ... 128).contains(passcode.count) && !passcode.contains(0), "the passcode must be 1-128 bytes without NUL")
    try ensure((1 ... passcodeFailureCeiling).contains(limit), "--max-failures must be between 1 and \(passcodeFailureCeiling)")
    return try ledger.withLock { state in
        let before = try keybagInfo(), lockState = before["lock_state"] as? Int
        state.startOver(lockState: lockState, failedAttempts: before["failed_attempts"] as? Int)
        let remaining = attemptsRemaining(before, state.failures, limit)
        var report: [String: Any] = ["attempted": false, "ledger_path": ledger.path, "attempts_remaining": remaining]
        report["lock_state"] = before["lock_state"]
        func answer(_ status: PasscodeUnlockStatus, _ hint: String, result: String? = nil) -> [String: Any] {
            report.merging(["status": status.rawValue, "result": result ?? status.name, "hint": hint,
                            "ledger_failures": state.failures, "lock_screen": deviceLockStatusDict()]) { $1 }
        }
        if lockState == 0 || lockState == 3 {
            report["already_unlocked"] = true
            return answer(.unlocked, lockState == 3 ? "The device has no passcode; nothing to unlock."
                : "The keybag is already unlocked; nothing was attempted.")
        }
        let digest = PasscodeLedger.digest(passcode, salt: state.salt)
        if state.contains(digest) {
            return answer(.rejectedCached, "This passcode was already rejected and is not tried again. Supply the correct passcode; after changing the device passcode, run `icli device passcode forget --force`.")
        }
        if let backoff = before["backoff_seconds"] as? Int, backoff > 0 {
            report["backoff_seconds"] = backoff
            return answer(.refused, "The keybag is delaying passcode attempts for \(backoff) s; icli does not attempt during a back-off.")
        }
        if before["permanently_blocked"] as? Bool == true {
            return answer(.refused, "The keybag has blocked passcode entry; the device needs recovery by a person.")
        }
        if remaining <= 0 {
            return answer(.refused, "\(max(state.failures, before["failed_attempts"] as? Int ?? 0)) failed attempts reached the limit of \(limit); icli makes no further attempt. A person must unlock the device, which resets the count.")
        }
        if checkOnly {
            return answer(.unlocked, "Every guard passed; --check made no attempt. \(remaining) attempt(s) remain.", result: "check_passed")
        }
        var available = false
        let code = passcode.withUnsafeBufferPointer { icli_keybag_unlock($0.baseAddress, $0.count, &available) }
        try requireDeviceAvailable(available, "MobileKeyBag does not offer MKBUnlockDevice on this system")
        let after = try keybagInfo()
        report["attempted"] = true; report["keybag_result"] = Int(code); report["lock_state"] = after["lock_state"]
        if code == 0 {
            state.rejected.removeAll()
            report["attempts_remaining"] = attemptsRemaining(after, 0, limit)
            return answer(.unlocked, "The keybag is unlocked.")
        }
        // MobileKeyBag answers -3 for a wrong passcode, -2 to a caller without the entitlement and -1 for the rest.
        // Some devices don't count a wrong one. Without the counter, assume that it was wrong, so that it isn't retried.
        let rejected = code == -3 || code != -2
            && (before["failed_attempts"] as? Int).flatMap { w in (after["failed_attempts"] as? Int).map { $0 > w } } ?? true
        report["attempts_remaining"] = attemptsRemaining(after, state.failures + (rejected ? 1 : 0), limit)
        guard rejected else {
            return answer(.systemError, "The keybag did not try the passcode (\(code)"
                + (code == -2 ? ": com.apple.keystore.device is missing in the signature" : "") + "). It was not recorded.")
        }
        state.recordRejected(digest)
        state.counted = (after["failed_attempts"] as? Int ?? 0) > 0
        return answer(.rejected, "The keybag rejected the passcode. It is recorded and will not be tried again.")
    }
}

func keybagInfo() throws -> [String: Any] { try bridgeJSON(icli_keybag_info_json(), "keybag state") }
private func attemptsRemaining(_ keybag: [String: Any], _ ledgerFailures: Int, _ limit: Int) -> Int {
    max(0, limit - max(ledgerFailures, keybag["failed_attempts"] as? Int ?? 0))
}
private func wipe(_ bytes: inout [UInt8]) {
    bytes.withUnsafeMutableBytes { if let base = $0.baseAddress { memset_s(base, $0.count, 0, $0.count) } }
    bytes.removeAll()
}

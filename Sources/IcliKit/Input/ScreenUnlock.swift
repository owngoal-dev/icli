import Darwin
import Foundation
import IcliLaunch
import IcliPrivate
import IcliSystem

/// Two unlocks at once would press Home over each other.
private let unlocking = NSLock()

/// Lights the display and dismisses the Lock Screen, doing only what the
/// present state needs. Throws `IcliError.locked` while a passcode is asked
/// for; none is ever tried.
///
/// Ported from vphone.
public func unlockScreen(timeout: Double = 10) throws -> [String: Any] {
    #if os(tvOS)
    throw IcliError.unavailable("tvOS has no Lock Screen; wake it with `button wake`.")
    #else
    try ensure(timeout.isFinite && (1 ... 60).contains(timeout), "timeout must be between 1 and 60 seconds")
    unlocking.lock()
    defer { unlocking.unlock() }
    icli_private_init()
    // Uptime, not the wall clock: a clock set in the meantime must not end the wait.
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    func remaining() -> TimeInterval { max(0, deadline - ProcessInfo.processInfo.systemUptime) }

    let before = try startingLockStatus(timeout: timeout)
    if before.locked, passcodeNeeded() { throw IcliError.locked }
    if before.screen_off {
        _ = icli_undim_screen()
        let lit = try pollLockStatus(timeout: min(0.5, remaining())) { !$0.screen_off }
        // iOS 27.1 refuses that call. On a dark display the side button only wakes it.
        if !lit { _ = try pressButton("power") }
    }
    // The press that arrives while the display is still coming up is lost, so repeat it.
    while icli_lock_status().locked {
        // A display that has just gone dark can lock only now.
        if passcodeNeeded() || (remaining() <= 0 && icli_passcode_set()) { throw IcliError.locked }
        try ensure(remaining() > 0, "the Lock Screen did not dismiss in time")
        _ = try pressButton("home")
        _ = try pollLockStatus(timeout: min(0.6, remaining())) { !$0.locked }
    }
    try ensure(pollLockStatus(timeout: remaining()) { !$0.screen_off }, "the display did not turn on in time")
    return deviceLockStatusDict().merging(["was_locked": before.locked, "was_screen_off": before.screen_off]) { $1 }
    #endif
}

#if !os(tvOS)
/// A passcode is asked for only while the keybag is locked. After `device passcode
/// unlock` the Lock Screen goes away as on a device without one.
private func passcodeNeeded() -> Bool {
    guard icli_passcode_set() else { return false }
    return (try? keybagInfo())?["lock_state"] as? Int != 0
}

private func pollLockStatus(timeout: TimeInterval, _ check: (IcliLockStatus) -> Bool) throws -> Bool {
    try pollDeviceCondition(timeout: timeout, interval: 0.1) { check(icli_lock_status()) }
}

/// A SpringBoard that is still starting reads "unlocked, lit" until it raises
/// the Lock Screen, for a moment even after it says it has started. So that one
/// reading counts only after the start and when the next one agrees.
private func startingLockStatus(timeout: TimeInterval) throws -> IcliLockStatus {
    func busy(_ status: IcliLockStatus) -> Bool { status.locked || status.screen_off }
    let settled = try poll(timeout: timeout) { () -> IcliLockStatus? in
        let status = icli_lock_status()
        if status.starting { return nil }
        if busy(status) { return status }
        guard springBoardStarted() else { return nil }
        usleep(100_000)
        return busy(icli_lock_status()) ? nil : status
    }
    if let settled { return settled }
    let status = icli_lock_status()
    guard busy(status), !status.starting else { throw IcliError.unavailable("SpringBoard has not finished starting; try again in a moment.") }
    return status
}

/// A SpringBoard that has run for a minute has started, whether or not this
/// system keeps the state of the notification.
private func springBoardStarted() -> Bool {
    if icli_springboard_started() { return true }
    let rows = (try? processDicts(filter: "SpringBoard")) ?? []
    return rows.contains { $0["name"] as? String == "SpringBoard" && ($0["age_seconds"] as? Double ?? 0) > 60 }
}
#endif

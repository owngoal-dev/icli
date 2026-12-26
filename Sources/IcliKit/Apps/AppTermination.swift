import Foundation

// Standalone (no IcliPrivate/Internal): compiled directly by scripts/test-app-termination.sh.

/// Waits for FrontBoard to drop an exited application's process record after
/// its BSD process has already disappeared, so an immediate relaunch or URL
/// open does not race SpringBoard's scene teardown.
enum AppTermination {
    static let frontBoardSettleTimeout: TimeInterval = 5
    static let frontBoardPollInterval: TimeInterval = 0.05

    /// Best-effort wait until FrontBoard no longer associates the bundle with
    /// any of the just-killed PIDs. Returns immediately when FrontBoard is
    /// unavailable (`<= 0`) or already tracks a newly relaunched PID.
    @discardableResult
    static func waitForFrontBoardExit(
        killedPIDs: [Int],
        timeout: TimeInterval = frontBoardSettleTimeout,
        interval: TimeInterval = frontBoardPollInterval,
        frontBoardPID: () -> Int32,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> Bool {
        let killed = Set(killedPIDs.filter { $0 > 0 })
        guard !killed.isEmpty else { return true }
        let limit = timeout.isFinite ? max(0, timeout) : 0
        let deadline = now() + limit
        guard deadline.isFinite else { return !killed.contains(Int(frontBoardPID())) }
        let step = interval.isFinite && interval > 0 ? interval : frontBoardPollInterval
        while true {
            if !killed.contains(Int(frontBoardPID())) { return true }
            let remaining = deadline - now()
            guard remaining > 0 else { return false }
            sleep(min(step, remaining))
        }
    }
}

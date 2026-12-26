import Foundation

// Standalone (no IcliPrivate/Internal): compiled directly by scripts/test-service-ending.sh.

/// How far launchd is with ending a job, as its description of the service
/// (`svc print`, `launchctl print`) says.
struct ServiceEnding: Equatable {
    /// launchd has sent the job SIGTERM or SIGKILL.
    var isSignalled = false
    /// The time launchd leaves the job between the two. A job with
    /// `ExitTimeOut` 0 has no limit in launchd; here it gets the default.
    var exitTimeout = Self.defaultExitTimeout

    static let defaultExitTimeout: TimeInterval = 20

    init(description: String?) {
        let lines = (description ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        // The first of each is the service's own; its endpoints and sockets have a state too.
        func value(_ name: String) -> Substring? { lines.first { $0.hasPrefix(name + " = ") }?.dropFirst(name.count + 3) }
        if let state = value("state") { isSignalled = state.hasPrefix("SIGTERMed") || state.hasPrefix("SIGKILLed") }
        if let seconds = value("exit timeout").flatMap({ UInt32($0) }), seconds > 0 { exitTimeout = TimeInterval(seconds) }
    }

    /// A process identifier safe to pass to `kill(2)`: fits in `pid_t`, above
    /// init (PID 1), and not the caller's own process.
    static func signalTarget(_ raw: Any?, selfPID: pid_t = getpid()) -> pid_t? {
        guard let pid = raw as? Int, let target = pid_t(exactly: pid), target > 1, target != selfPID else { return nil }
        return target
    }
}

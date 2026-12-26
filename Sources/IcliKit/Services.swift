import Darwin
import Foundation
import IcliPrivate
import IcliSystem

private func decode(_ ptr: UnsafeMutablePointer<CChar>?, action: String, benign: Set<Int> = []) throws -> [String: Any] {
    let result = try bridgeJSON(ptr, "launchd response")
    if !benign.contains(result["status"] as? Int ?? 0), let error = launchdStatusError(result, action) { throw error }
    return result
}

private func serviceAction(
    _ label: String, _ action: String, benign: Set<Int> = [], _ call: () -> UnsafeMutablePointer<CChar>?
) throws -> [String: Any] {
    try validateServiceLabel(label)
    let result = try decode(call(), action: action, benign: benign), status = result["status"] as? Int ?? 0
    var payload: [String: Any] = [
        "action": action, "label": label, "accepted": true,
        "unchanged": benign.contains(status), "launchd_status": status,
        "message": status == 0 ? "" : result["message"] as? String ?? "",
    ]
    if let pid = result["pid"] as? Int, pid > 0 { payload["pid"] = pid }
    if let domain = result["domain"] as? String, !domain.isEmpty { payload["domain"] = domain }
    return payload
}

public func loadServices(_ paths: [String], load: Bool, override: Bool) throws -> [String: Any] {
    let absolute = try absoluteServicePaths(paths), rootHide = load && JailbreakRoot.current.layout == .roothide
    let patched = rootHide ? try patchRootHidePlists(absolute) : []
    var cStrings = absolute.map { UnsafePointer<CChar>(strdup($0)) }
    defer { cStrings.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
    let raw = cStrings.withUnsafeMutableBufferPointer { icli_launchd_load_json($0.baseAddress, Int32($0.count), load, override) }
    var errors = try decode(raw, action: load ? "load" : "unload", benign: load ? [] : [Int(EINPROGRESS)])["errors"] as? [String: Any] ?? [:]
    let targets: [(path: String, label: String)] = absolute.flatMap(launchdPlists(at:)).compactMap { plist in
        guard let label = NSDictionary(contentsOfFile: plist)?["Label"] as? String else { return nil }
        return (plist, label)
    }
    func resolved(_ path: String) -> String { (path as NSString).resolvingSymlinksInPath }
    func code(_ error: Any?) -> Int? { (error as? [String: Any])?["code"] as? Int }
    var unknown: Set<String> = []
    // launchd looks only in the domain icli was started from; a shell and an app are in the user's, not the system's.
    // It does not have a service loaded elsewhere (113), nor take one whose LimitLoadToSessionType is another's (134).
    for (key, error) in errors where code(error) == (load ? 134 : 113) {
        guard let target = targets.first(where: { resolved($0.path) == resolved(key) }),
              try load || serviceStatus(target.label)["loaded"] as? Bool == true else { continue }
        let answer = try decode(
            icli_launchd_load_elsewhere_json(target.path, load, override), action: load ? "load" : "unload", benign: load ? [] : [Int(EINPROGRESS)])
        errors[key] = (answer["errors"] as? [String: Any])?.values.first
        if !load, code(errors[key]) == 113 { unknown.insert(target.path) }
    }
    var unchanged = false
    if !errors.isEmpty {
        // launchd returns EEXIST/EALREADY (load), 113 ENOSERVICE (unload), or EINPROGRESS (async unload teardown).
        let codes = errors.values.map { ($0 as? [String: Any])?["code"] as? Int }
        let benign = codes.allSatisfy { code in
            code.map { load ? ($0 == EEXIST || $0 == EALREADY) : ($0 == 113 || $0 == Int(EINPROGRESS)) } ?? false
        }
        try ensure(benign, "launchd rejected \(errors.count) path(s): \(errors)")
        unchanged = codes.allSatisfy { code in code.map { load ? ($0 == EEXIST || $0 == EALREADY) : ($0 == 113) } ?? false }
        // Every successful unload of a running job reports EINPROGRESS. waitForUnload settles it below, so it is not an error to the caller.
        if !load { errors = errors.filter { ($0.value as? [String: Any])?["code"] as? Int != Int(EINPROGRESS) } }
    }
    let services = load ? try readServiceRows(targets) : try waitForUnload(targets, unknown: unknown)
    var payload: [String: Any] = ["paths": absolute, "loaded": load, "services": services, "errors": errors, "verified": true]
    if rootHide { payload["patched"] = patched }
    if unchanged { payload["unchanged"] = true }
    let unexpected = services.filter { ($0["loaded"] as? Bool) != load }
    try ensure(unexpected.isEmpty, "\(unexpected.count) service(s) did not reach the requested state: \(unexpected.compactMap { $0["label"] })")
    return payload
}

private func readServiceRows(_ targets: [(path: String, label: String)]) throws -> [[String: Any]] {
    try targets.map { target in
        var row = try serviceStatus(target.label); row["path"] = target.path; return row
    }
}

// launchd answers while the job is still ending: it has sent SIGTERM and gives the job its ExitTimeOut before SIGKILL.
// Where launchd cannot end a job (ENOTSUP on iDroid) icli sends both signals itself, and leaves the job the same time.
// A service that no domain was willing to unload keeps its process.
private func waitForUnload(_ targets: [(path: String, label: String)], unknown: Set<String>) throws -> [[String: Any]] {
    var rows = try readServiceRows(targets)
    func remaining() -> [[String: Any]] {
        rows.filter { $0["loaded"] as? Bool == true && !unknown.contains($0["path"] as? String ?? "") }
    }
    func pollUnloaded(timeout: TimeInterval) throws -> Bool {
        try poll(timeout: timeout, interval: 0.1) { () -> Bool? in
            rows = try readServiceRows(targets)
            return remaining().isEmpty ? true : nil
        } == true
    }
    func signal(_ row: [String: Any], _ number: Int32) {
        if let target = ServiceEnding.signalTarget(row["pid"]) { _ = Darwin.kill(target, number) }
    }
    if try remaining().isEmpty || pollUnloaded(timeout: 2) { return rows }
    var limit: TimeInterval = 0
    for row in remaining() {
        let ending = ServiceEnding(description: (row["label"] as? String).flatMap { try? printService($0)["description"] as? String })
        limit = max(limit, ending.exitTimeout)
        if !ending.isSignalled { signal(row, SIGTERM) }
    }
    if try pollUnloaded(timeout: limit) { return rows }
    remaining().forEach { signal($0, SIGKILL) }
    _ = try pollUnloaded(timeout: 5)
    return rows
}

// RootHide's launchctl rewrites plist paths before bootstrapping; unparseable plists are left for launchd.
private func patchRootHidePlists(_ paths: [String]) throws -> [String] {
    let root = JailbreakRoot.current.jbroot
    return try paths.flatMap(launchdPlists(at:)).compactMap { plist in
        guard let (job, format) = readLaunchdJob(plist),
              let prepared = LaunchdPlistPaths.prepared(job, plistPath: plist, root: root) else { return nil }
        let data: Data
        do { data = try PropertyListSerialization.data(fromPropertyList: prepared, format: format, options: 0) }
        catch { throw IcliError.failed("cannot encode the RootHide paths of \(plist): \(error.localizedDescription)") }
        try replaceKeepingOwnership(plist, with: data)
        return plist
    }
}

// Atomic temp-file replace preserving owner/mode; launchd rejects non-root or group/world-writable plists.
private func replaceKeepingOwnership(_ path: String, with data: Data) throws {
    let target = (path as NSString).resolvingSymlinksInPath
    var original = stat()
    guard stat(target, &original) == 0 else { throw IcliError.failed("cannot read \(target): \(errnoMessage())") }
    var template = Array(((target as NSString).deletingLastPathComponent + "/.icli-plist.XXXXXX").utf8CString)
    let fd = mkstemp(&template)
    guard fd >= 0 else { throw IcliError.failed("cannot write beside \(target): \(errnoMessage())") }
    let temporary = String(cString: template)
    var written = data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let n = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if n <= 0 { return false }; offset += n
        }
        return true
    }
    written = written && fchown(fd, original.st_uid, original.st_gid) == 0
        && fchmod(fd, original.st_mode & 0o7777) == 0 && fsync(fd) == 0
    let failure = errnoMessage(); close(fd)
    guard written, rename(temporary, target) == 0 else {
        let message = written ? errnoMessage() : failure; unlink(temporary)
        throw IcliError.failed("cannot rewrite \(target) for RootHide: \(message)")
    }
}

public func setServiceEnabled(_ label: String, enabled: Bool) throws -> [String: Any] {
    try validateServiceLabel(label)
    if try serviceStatus(label)["enabled"] as? Bool == enabled { return ["label": label, "enabled": enabled, "changed": false] }
    _ = try decode(icli_launchd_enable_json(label, enabled), action: enabled ? "enable" : "disable")
    try ensure(serviceStatus(label)["enabled"] as? Bool == enabled, "launchd accepted the request but the override did not change")
    return ["label": label, "enabled": enabled, "changed": true]
}

private let already: Set<Int> = [Int(EALREADY)]
public func startService(_ label: String) throws -> [String: Any] { try serviceAction(label, "start", benign: already) { icli_launchd_start_json(label) } }
public func stopService(_ label: String) throws -> [String: Any] { try serviceAction(label, "stop", benign: already) { icli_launchd_stop_json(label) } }
public func removeService(_ label: String) throws -> [String: Any] {
    // Each call clears one domain, the user's in front first. launchd answers a remove
    // with ESRCH, not 113, when it has no such service; then none may be left.
    let result = try serviceAction(label, "remove", benign: [113, Int(ESRCH)]) { icli_launchd_remove_json(label) }
    if result["unchanged"] as? Bool == true {
        try ensure(serviceStatus(label)["loaded"] as? Bool == false, "launchd did not find \(label) to remove, but it is still loaded")
    }
    return result
}

public func kickstartService(_ label: String, kill: Bool) throws -> [String: Any] {
    try validateServiceLabel(label)
    try ensure(geteuid() == 0, "kickstart requires root")
    let previousPID = kill ? nil : try serviceStatus(label)["pid"] as? Int
    var result = try serviceAction(label, "kickstart", benign: already) { icli_launchd_kickstart_json(label, kill) }
    // iOS 27 returns success and the existing pid instead of EALREADY for an already running job.
    if !kill, let previousPID, previousPID > 0, result["pid"] as? Int == previousPID { result["unchanged"] = true }
    result["kill"] = kill; return result
}
public func signalService(_ label: String, signal: String) throws -> [String: Any] {
    try validateServiceLabel(label)
    let number = try parseSignal(signal), refused = Int(EPERM)
    var result = try serviceAction(label, "kill", benign: geteuid() == 0 ? [refused] : []) { icli_launchd_kill_json(label, number) }
    result["method"] = "launchd"
    if result["launchd_status"] as? Int == refused {
        // From iOS 17 on launchd passes on no signal to the system's own services, not even root's; the kernel does.
        guard let pid = try serviceStatus(label)["pid"] as? Int, pid > 0 else { throw IcliError.failed("\(label) is not running") }
        guard let target = ServiceEnding.signalTarget(pid) else { throw IcliError.failed("cannot signal \(label): pid \(pid) cannot be signalled") }
        try ensure(Darwin.kill(target, number) == 0, "cannot signal \(label): \(errnoMessage())")
        result.merge(["pid": Int(target), "unchanged": false, "method": "kill", "message": "launchd does not signal this service; icli signalled its process"]) { $1 }
    }
    result["signal"] = number; return result
}

public func setLaunchdEnvironment(_ key: String, value: String?) throws -> [String: Any] {
    try validateEnvironmentKey(key)
    try ensure(value?.contains("\0") != true, "environment value contains a NUL byte")
    _ = try decode(icli_launchd_setenv_json(key, value ?? "", value == nil), action: value == nil ? "unsetenv" : "setenv")
    let after = try launchdEnvironment(key)
    let matches = value.map { after["value"] as? String == $0 } ?? (after["exists"] as? Bool == false)
    try ensure(matches, "launchd accepted the environment change but read-back did not match")
    return ["key": key, "exists": value != nil, "verified": true, "value": value ?? NSNull()]
}

private let signalNames = ("HUP INT QUIT ILL TRAP ABRT EMT FPE KILL BUS SEGV SYS PIPE ALRM TERM URG "
    + "STOP TSTP CONT CHLD TTIN TTOU IO XCPU XFSZ VTALRM PROF WINCH INFO USR1 USR2").split(separator: " ")

private func parseSignal(_ value: String) throws -> Int32 {
    if let number = Int32(value), (1 ..< 32).contains(number) { return number }
    let upper = value.uppercased(), name = upper.hasPrefix("SIG") ? upper.dropFirst(3) : upper[...]
    guard let index = signalNames.firstIndex(of: name) else { throw IcliError.failed("invalid signal: \(value)") }
    return Int32(index + 1)
}

// Tries FrontBoard relaunch (like sbreload), falling back to launchd stop so KeepAlive restarts the shell.
public func respring() throws -> [String: Any] {
    func shellPID() throws -> Int? {
        try processDicts(filter: SystemShell.processName).first { $0["name"] as? String == SystemShell.processName }?["pid"] as? Int
    }
    let before = try shellPID()
    func wait(_ seconds: Double) throws -> Int? { try poll(timeout: seconds, interval: 0.2) { try shellPID().flatMap { $0 == before ? nil : $0 } } }
    var method = "frontboard_relaunch", pid = icli_springboard_relaunch() ? try wait(5) : nil
    if pid == nil {
        method = "launchd_stop"
        let status = icli_launchd_stop(SystemShell.launchdLabel)
        guard status == 0 else {
            let reason = String(cString: icli_launchd_strerror(status))
            throw IcliError.failed("relaunch action ignored and launchd stop failed: \(status) \(reason)")
        }
        pid = try wait(15)
    }
    guard let pid else { throw IcliError.failed("\(SystemShell.processName) did not restart") }
    return ["restarted": true, "method": method, "previous_pid": before ?? 0, "pid": pid]
}

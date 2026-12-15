import Darwin
import Foundation
import IcliSystemPrivate

private func require(_ ok: Bool, _ msg: String) throws { if !ok { throw IcliError.failed(msg) } }

public func launchdStatusError(_ result: [String: Any], _ action: String) -> IcliError? {
    let s = result["status"] as? Int ?? 0
    if s == EPERM || s == EACCES { return .failed("\(action) requires root (launchd status \(s))") }
    if s == 144 { // Missing launchctl service-configure / service-attach privilege.
        return .failed("\(action) requires launchctl \(action == "kickstart" ? "service-attach" : "service-configure") privilege (launchd status \(s))")
    }
    return s != 0 ? .failed("\(action) failed: launchd status \(s) (\(result["message"] as? String ?? ""))") : nil
}

// Allows `:` and `[]` for UIKitApplication:<bundle id>[hash][role] labels.
public func validateServiceLabel(_ label: String) throws {
    try require(label.range(of: "^[A-Za-z0-9][A-Za-z0-9._:\\[\\]-]{0,200}$", options: .regularExpression) != nil, "invalid service label")
}
public func validateEnvironmentKey(_ key: String) throws {
    try require(!key.isEmpty && key.count <= 1024 && !key.contains("=") && !key.contains("\0"), "invalid environment variable name")
}

private func launchdChecked(_ ptr: UnsafeMutablePointer<CChar>?, _ action: String) throws -> [String: Any] {
    let r = try sysJSON(ptr, "launchd response")
    if let err = launchdStatusError(r, action) { throw err }
    return r
}

private func forEachDomain(in result: [String: Any], _ body: (String, [String: Any]) -> Void) throws {
    for domain in ["system", "user"] {
        guard let rec = result[domain] as? [String: Any] else { continue }
        let s = rec["status"] as? Int ?? 0
        if s == 113 { continue } // launchd ENOSERVICE
        try require(s == 0, "launchd list failed in the \(domain) domain: status \(s)")
        body(domain, rec)
    }
}

private func mergeService(_ svc: [String: Any], into row: inout [String: Any]) {
    let pid = (svc["PID"] ?? svc["pid"]) as? Int ?? 0
    if pid > 0 || row["pid"] == nil {
        (row["pid"], row["running"], row["last_exit_status"]) = (pid, pid > 0, svc["LastExitStatus"] ?? svc["status"] ?? 0)
    }
    if let program = svc["Program"] { row["program"] = program }
}

public func listServices() throws -> [String: Any] {
    var rows: [String: [String: Any]] = [:]
    try forEachDomain(in: sysJSON(icli_launchd_services_json(), "launchd response")) { domain, rec in
        for (label, svc) in rec["services"] as? [String: [String: Any]] ?? [:] {
            var row = rows[label] ?? ["label": label, "running": false]
            row["domains"] = (row["domains"] as? [String] ?? []) + [domain]
            mergeService(svc, into: &row)
            rows[label] = row
        }
    }
    let services = rows.sorted { $0.key < $1.key }.map(\.value)
    return ["count": services.count, "services": services]
}

public func disabledServiceOverrides() throws -> [String: Any] {
    let d = try launchdChecked(icli_launchd_disabled_json(), "print disabled services")["disabled"] as? [String: Bool] ?? [:]
    return ["count": d.count, "disabled": d]
}

public func printService(_ label: String) throws -> [String: Any] {
    try validateServiceLabel(label)
    let r = try launchdChecked(icli_launchd_print_json(label), "print")
    return ["label": label, "domain": r["domain"] as? String ?? "system", "description": r["description"] as? String ?? ""]
}

public func serviceStatus(_ label: String) throws -> [String: Any] {
    try validateServiceLabel(label)
    let disabled = try sysJSON(icli_launchd_disabled_json(), "launchd response")
    try require(disabled["status"] as? Int == 0, "launchd did not report disabled services: status \(disabled["status"] ?? 0)")
    let overrides = disabled["disabled"] as? [String: Bool] ?? [:]
    var payload: [String: Any] = ["label": label, "enabled": !(overrides[label] ?? false), "override": overrides[label] != nil, "loaded": false, "running": false]
    var domains: [String] = []
    try forEachDomain(in: sysJSON(icli_launchd_service_json(label), "launchd response")) { domain, rec in
        domains.append(domain)
        payload["loaded"] = true
        mergeService(rec["service"] as? [String: Any] ?? [:], into: &payload)
    }
    payload["domains"] = domains
    return payload
}

public func servicesDump() throws -> [String: Any] {
    var rows: [[String: Any]] = [], errors: [String: String] = [:]
    for var row in try listServices()["services"] as? [[String: Any]] ?? [] {
        guard let label = row["label"] as? String else { continue }
        do {
            let d = try printService(label)
            (row["domain"], row["description"]) = (d["domain"], d["description"])
        } catch { errors[label] = (error as? IcliError)?.message ?? error.localizedDescription }
        rows.append(row)
    }
    return ["count": rows.count, "services": rows, "errors": errors, "described": rows.count - errors.count]
}

public func launchdEnvironment(_ key: String) throws -> [String: Any] {
    try validateEnvironmentKey(key)
    let r = try sysJSON(icli_launchd_getenv_json(key), "launchd response")
    if r["status"] as? Int == Int(ESRCH) { return ["key": key, "exists": false] }
    if let err = launchdStatusError(r, "getenv") { throw err }
    var payload: [String: Any] = ["key": key, "exists": r["exists"] as? Bool ?? false]
    if let v = r["value"] as? String { payload["value"] = v }
    return payload
}

public func absoluteServicePaths(_ paths: [String]) throws -> [String] {
    try require(!paths.isEmpty, "at least one plist or directory path is required")
    let fm = FileManager.default
    let abs = paths.map { let p = ($0 as NSString).standardizingPath; return p.hasPrefix("/") ? p : "\(fm.currentDirectoryPath)/\(p)" }
    for p in abs { try require(fm.fileExists(atPath: p), "path not found: \(p)") }
    return abs
}

public func launchdPlists(at path: String) -> [String] {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return [] }
    return isDir.boolValue ? dirFiles(path, suffix: ".plist", sorted: true).map { (path as NSString).appendingPathComponent($0) } : [path]
}

public func readLaunchdJob(
    _ path: String
) -> (job: [String: Any], format: PropertyListSerialization.PropertyListFormat)? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    var fmt = PropertyListSerialization.PropertyListFormat.xml
    return ((try? PropertyListSerialization.propertyList(from: data, options: [], format: &fmt)) as? [String: Any]).map { ($0, fmt) }
}

public func servicePlistPaths(_ paths: [String]) throws -> [String: Any] {
    let abs = try absoluteServicePaths(paths), boot = JailbreakRoot.current, rootHide = boot.layout == .roothide
    var plists: [[String: Any]] = [], errors: [String: String] = [:]
    let exists: (String) -> Bool? = { var st = stat(); return stat($0, &st) == 0 ? true : (errno == ENOENT || errno == ENOTDIR ? false : nil) }
    for plist in abs.flatMap(launchdPlists(at:)) {
        guard let job = readLaunchdJob(plist)?.job else { errors[plist] = "not a readable property list dictionary"; continue }
        plists.append(LaunchdPlistPaths.report(job, plistPath: plist, root: boot.jbroot, rootHide: rootHide, exists: exists))
    }
    return ["layout": boot.layout?.rawValue ?? NSNull(), "jbroot": boot.jbroot, "plists": plists, "errors": errors]
}

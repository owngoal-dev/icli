import Darwin
import Foundation
import IcliLaunch
import IcliPrivate
import IcliSystem

public func searchApps(_ query: String) throws -> [String: Any] {
    let q = query.lowercased()
    return ["query": query, "apps": try appDicts(listApps()).filter { app in
        ["bundle_id", "name"].contains { (app[$0] as? String)?.lowercased().contains(q) == true }
    }]
}

public func runningApps() throws -> [String: Any] {
    let apps = try appDicts(listApps())
    if let rows = runningBoardApps() {
        let byID = indexAppDicts(apps, "bundle_id", keepFirst: true)
        let running = rows.map { row in byID[row["bundle_id"] as? String ?? "", default: [:]].merging(row) { $1 } }
        return ["apps": running, "count": running.count, "source": "runningboard"]
    }
    let processes = try processDicts()
    let running = apps.compactMap { app -> [String: Any]? in
        guard let proc = processes.first(where: { processMatchesApp($0, app) }) else { return nil }
        var result = app; result["pid"] = proc["pid"]; result["executable"] = proc["executable"]; return result
    }
    return ["apps": running, "count": running.count, "source": "processes"]
}

/// The rows `runningApps` starts from, `{bundle_id, pid, executable}`, without
/// asking LaunchServices about every installed app: for a caller that only
/// wants to know which process belongs to which app.
public func runningAppProcesses() throws -> [String: Any] {
    guard let rows = runningBoardApps() else { throw IcliError.unavailable("RunningBoard does not name the running apps on this system.") }
    return ["apps": rows, "count": rows.count, "source": "runningboard"]
}

private func runningBoardApps() -> [[String: Any]]? {
    (try? bridgeJSON(icli_runningboard_apps_json(), "RunningBoard applications"))?["apps"] as? [[String: Any]]
}
private func processMatchesApp(_ process: [String: Any], _ app: [String: Any]) -> Bool {
    guard let bundle = app["bundle_path"] as? String, let executable = Bundle(path: bundle)?.executablePath,
          let processPath = nonEmptyString(process["executable"]) else { return false }
    return URL(fileURLWithPath: executable).resolvingSymlinksInPath().path == URL(fileURLWithPath: processPath).resolvingSymlinksInPath().path
}
// Include RunningBoard-attributed PIDs so an app still running after bundle replacement is found.
private func appPIDs(_ app: [String: Any], in processes: [[String: Any]]) -> [Int] {
    var pids = processes.compactMap { processMatchesApp($0, app) ? $0["pid"] as? Int : nil }
    if let bundleID = app["bundle_id"] as? String, let rows = runningBoardApps() {
        let live = Set(processes.compactMap { $0["pid"] as? Int })
        for row in rows where row["bundle_id"] as? String == bundleID {
            if let pid = row["pid"] as? Int, live.contains(pid), !pids.contains(pid) { pids.append(pid) }
        }
    }
    return pids
}

/// The app in front, and the system's shell, which draws alerts over it (0 where none runs).
func frontmostPIDs() throws -> (app: Int32, shell: Int32) {
    let frontmost = frontmostApp()
    guard frontmost["verified"] as? Bool == true, let bundleID = frontmost["bundle_id"] as? String
    else { throw IcliError.failed("frontmost application could not be verified") }
    let processes = try processDicts()
    let shell = Int32(processes.first { $0["name"] as? String == SystemShell.processName }?["pid"] as? Int ?? 0)
    if bundleID == SystemShell.bundleID, shell > 0 { return (shell, shell) }
    if frontmost["source"] as? String == "runningboard",
       let number = frontmost["running_pid"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
       let running = Int(exactly: number.doubleValue), let app = Int32(exactly: running), app > 1,
       processes.contains(where: { ($0["pid"] as? Int) == running }) {
        return (app, shell)
    }
    guard let pid = try appPIDs(appInfo(bundleID), in: processes).first else { throw IcliError.failed("frontmost app process not found: \(bundleID)") }
    return (Int32(pid), shell)
}

public func appInfo(_ bundleID: String) throws -> [String: Any] {
    guard var info = try appDicts(listApps()).first(where: { $0["bundle_id"] as? String == bundleID })
    else { throw IcliError.failed("app not found: \(bundleID)") }
    if let bundle = info["bundle_path"] as? String {
        let executable = Bundle(path: bundle)?.executablePath ?? "", metadata = bundleInfoPlist(bundle)
        info["executable"] = executable
        info["minimum_os"] = metadata?["MinimumOSVersion"] as? String ?? ""
        info["sdk"] = metadata?["DTSDKName"] as? String ?? ""
        do {
            let signing = try machOInfo(at: executable)
            info["entitlements"] = signing["entitlements"]; info["encrypted"] = signing["encrypted"]
        } catch { info["signing_error"] = String(describing: error) }
    }
    return info
}

public func killApp(_ bundleID: String, force: Bool) throws -> [String: Any] {
    try requireForce(force, "kill \(bundleID)")
    let app = try appInfo(bundleID), pids = try appPIDs(app, in: processDicts())
    if pids.isEmpty { return ["killed": bundleID, "pids": pids, "already_stopped": true, "sigkill": false] }
    try signalApp(pids, SIGTERM)
    var remaining = try runningAppPIDs(app, within: 5)
    let escalated = !remaining.isEmpty
    var killedPIDs = pids
    if escalated {
        killedPIDs += remaining
        try signalApp(remaining, SIGKILL)
        remaining = try runningAppPIDs(app, within: 2)
    } // escalate past SIGTERM
    try ensure(remaining.isEmpty, "app is still running: \(bundleID)")
    AppTermination.waitForFrontBoardExit(killedPIDs: killedPIDs) { icli_frontboard_app_pid(bundleID) }
    return ["killed": bundleID, "pids": pids, "already_stopped": false, "sigkill": escalated]
}
private func signalApp(_ pids: [Int], _ signal: Int32) throws {
    for pid in pids where Darwin.kill(Int32(pid), signal) != 0 && errno != ESRCH { throw IcliError.failed("could not stop app: \(errnoMessage())") }
}
private func runningAppPIDs(_ app: [String: Any], within seconds: TimeInterval) throws -> [Int] {
    var remaining: [Int] = []
    _ = try poll(timeout: seconds) { () -> Bool? in remaining = try appPIDs(app, in: processDicts()); return remaining.isEmpty ? true : nil }
    return remaining
}

public func installPackage(
    _ path: String, container: Bool = false, registration: AppRegistrationType = .user) throws -> [String: Any] {
    try ensure(FileManager.default.fileExists(atPath: path), "package not found: \(path)")
    let lower = path.lowercased()
    if container {
        try ensure(lower.hasSuffix(".ipa"), "--container installs only .ipa files")
        return try installIPAInContainer(path, registration: registration)
    }
    if lower.hasSuffix(".deb") { return try installDebFile(path) }
    if path.hasSuffix(".app") || path.hasSuffix(".app/") { return try registerApp(path) }
    if lower.hasSuffix(".ipa") { return try installIPA(path) }
    throw IcliError.failed("unsupported package: \(path)")
}

public func uninstallApp(_ bundleID: String, force: Bool) throws -> [String: Any] {
    try requireForce(force, "uninstall \(bundleID)")
    if let result = try uninstallManagedApp(bundleID) ?? uninstallContainerApp(bundleID) { return result }
    try ensure(icli_uninstall_app(bundleID), "uninstall failed: \(bundleID)")
    return ["uninstalled": bundleID]
}

public func appRegistration(_ path: String) throws -> [String: Any] { try bridgeJSON(icli_app_registration_json(path), "application response") }

public func unregisterApp(_ path: String, force: Bool) throws -> [String: Any] {
    try requireForce(force, "unregister \(path)")
    let before = try appRegistration(path)
    guard before["registered"] as? Bool == true else {
        if IDroidInstalld.isPresent(), isBootstrapApplicationsApp(path) {
            try ensure(IDroidInstalld.wake(), "\(path) was not unregistered: \(IDroidInstalld.notListening)")
            return ["unregistered": true, "path": path, "delegated": "idroid-installd"]
        }
        return ["unregistered": false, "path": path, "message": "app is not registered"]
    }
    try ensure(icli_unregister_app(path), "unregister failed: \(path)")
    try ensure(appRegistration(path)["registered"] as? Bool == false, "LaunchServices still lists the app after unregistration: \(path)")
    return ["unregistered": true, "path": path, "bundle_id": before["bundle_id"] ?? ""]
}

public func unregisterAppsInDirectory(_ directory: String, force: Bool) throws -> [String: Any] {
    try requireForce(force, "unregister every app in \(directory)")
    let result = try bridgeJSON(icli_apps_unregister_directory_json(directory), "application response")
    let failed = result["failed"] as? [String] ?? [], unverified = result["unverified"] as? [String] ?? []
    guard failed.isEmpty, unverified.isEmpty else {
        throw IcliError.commandFailed(result.merging(["error": "unregister_incomplete", "message": "\(failed.count) failed, \(unverified.count) unverified"]) { $1 })
    }
    return result
}

public func appHandlers(_ urlOrScheme: String) throws -> [String: Any] {
    guard let raw = takeCString(icli_app_handlers_json(urlOrScheme)),
          let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { throw IcliError.failed("handlers lookup failed") }
    if let error = obj["error"] as? String { throw IcliError.failed(error) }
    return obj
}

public func openAppURL(_ url: String, bundleID: String?) throws -> [String: Any] {
    guard let bundleID, !bundleID.isEmpty else { return try openURL(url) }
    var refusal: UnsafeMutablePointer<CChar>?
    let opened = icli_open_url_in_app(url, bundleID, &refusal), reason = takeCString(refusal)
    try ensure(opened, "\(bundleID) did not open \(url)" + (reason.map { ": \($0)" } ?? ""))
    return ["url": url, "bundle_id": bundleID]
}

public func appURLSchemes() throws -> [String: Any] {
    var schemes: [String: [String]] = [:]
    for app in try appDicts(listApps()) {
        guard let bid = app["bundle_id"] as? String, let bundle = app["bundle_path"] as? String, let info = bundleInfoPlist(bundle) else { continue }
        let names = appDicts(info, "CFBundleURLTypes").flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        if !names.isEmpty { schemes[bid] = names }
    }
    return ["schemes": schemes]
}

public func appBinaryInfo(_ bundleID: String) throws -> [String: Any] {
    let executable = try appInfo(bundleID)["executable"] as? String ?? ""
    var result = try machOInfo(at: executable); result["bundle_id"] = bundleID; result["executable"] = executable; return result
}

public func appDataDir(_ bundleID: String) throws -> [String: Any] { ["bundle_id": bundleID, "data_path": try appInfo(bundleID)["data_path"] ?? ""] }

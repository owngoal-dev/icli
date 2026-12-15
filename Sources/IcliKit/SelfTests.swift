import Darwin
import Foundation
import IcliPrivate
import IcliSystem

public func runSelfTests(expectedLayout: String? = nil, registrationFixture: String? = nil) throws -> [String: Any] {
    let environment = try environmentReport(), layout = JailbreakRoot.current.layout?.rawValue
    if let expectedLayout { try ensure(expectedLayout == layout, "Expected \(expectedLayout), detected \(layout ?? "none"); no tests were run.") }
    let fm = FileManager.default
    var results: [[String: Any]] = []
    func record(_ name: String, _ status: String, _ start: TimeInterval? = nil, message: String? = nil, details: Any? = nil) {
        var entry: [String: Any] = ["name": name, "result": status]
        if let message { entry["message"] = message }; if let details { entry["details"] = details }
        if let start { entry["seconds"] = ProcessInfo.processInfo.systemUptime - start }
        results.append(entry)
    }
    func check(_ name: String, skipWhenUnavailable: Bool = false, _ body: () throws -> [String: Any]) {
        let start = ProcessInfo.processInfo.systemUptime
        do { record(name, "passed", start, details: try body()) }
        catch let IcliError.unavailable(message) where skipWhenUnavailable { record(name, "skipped", start, message: message) }
        catch { record(name, "failed", start, message: errorMessage(error), details: (error as? IcliError)?.payload) }
    }
    check("device") {
        let info = try collectDeviceSnapshot()
        try ensure(ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15, "Requires iOS 15 or later.")
        try ensure((info["memory_bytes"] as? UInt64 ?? 0) > 0, "Device memory was not reported.")
        return info
    }
    check("bootstrap") {
        let path = JailbreakRoot.current.jbrootPath("/Applications")
        var isDir: ObjCBool = false
        try ensure(fm.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue, "Bootstrap Applications directory is missing: \(path)")
        _ = try fm.contentsOfDirectory(atPath: path)
        return ["applications": path, "layout": JailbreakRoot.current.layout?.rawValue ?? NSNull()]
    }
    check("processes") {
        let pid = Int(getpid()), processes = try processDicts()
        try ensure(processes.contains { $0["pid"] as? Int == pid }, "Process list does not contain this process.")
        return ["count": processes.count, "self_pid": pid]
    }
    check("launch_services") {
        let apps = try selfTestRegisteredApps()
        try ensure(!apps.isEmpty, "LaunchServices returned no applications.")
        return ["count": apps.count]
    }
    check("filesystem") {
        try withSelfTestDirectory { dir in
            let path = dir + "/original.txt", moved = dir + "/moved.txt", offsetPath = dir + "/offset.txt", content = "icli self-test 中文 🌱\n"
            _ = try writeFile(path, content: content, encoding: "utf8")
            try ensure(readFile(path, binary: false, limit: nil)["content"] as? String == content, "File content did not round-trip.")
            _ = try copyPath(path, to: dir + "/copy.txt"); _ = try movePath(dir + "/copy.txt", to: moved)
            try ensure(readFile(moved, binary: false, limit: nil)["content"] as? String == content, "Copied and moved content differs.")
            try ensure(readFile(path, binary: false, limit: 4)["truncated"] as? Bool == true, "Read limit was not enforced.")
            _ = try writeFile(offsetPath, content: "0123456789", encoding: "utf8")
            let cases: [(Int?, Int?, String, Bool)] = [
                (nil, 4, "456789", false), (3, 2, "234", true), (3, 7, "789", false), (nil, 10, "", false), (nil, 99, "", false),
            ]
            var offsetOK = try cases.allSatisfy { limit, offset, expected, truncated in
                let result = try readFile(offsetPath, binary: true, limit: limit, offset: offset)
                let bytes = Data(base64Encoded: result["content"] as? String ?? "") ?? Data()
                return String(decoding: bytes, as: UTF8.self) == expected
                    && result["truncated"] as? Bool == truncated && (result["size"] as? UInt64) == 10
            }
            do { _ = try readFile(offsetPath, binary: true, limit: nil, offset: -1); offsetOK = false }
            catch IcliError.failed("offset must be 0 or greater") {} catch { offsetOK = false }
            try ensure(offsetOK, "Read offset was not honored.")
            return ["write_read_copy_move": true, "truncation": true, "offset": true]
        }
    }
    check("debian_versions") {
        let pairs = [("1.0~rc1", "1.0", -1), ("1:1.0", "2.0", 1), ("1.0", "1.0", 0)]
        for (l, r, order) in pairs {
            try ensure(compareDebianVersions(l, r)["comparison"] as? Int == order, "Unexpected Debian version ordering: \(l), \(r)")
        }
        return ["comparisons": pairs.count]
    }
    check("screenshot") {
        try withSelfTestDirectory { dir in
            func hasSize(_ s: [String: Any]) -> Bool { (s["width"] as? Int ?? 0) > 0 && (s["height"] as? Int ?? 0) > 0 }
            var capture = try takeScreenshot(path: dir + "/screen.jpg")
            try ensure(hasSize(capture), "Screenshot dimensions are invalid.")
            try ensure(hasSize(takeScreenshot(path: dir + "/screen-native.jpg", nativeResolution: true)),
                       "Native-resolution screenshot dimensions are invalid.")
            capture.removeValue(forKey: "path")
            return capture
        }
    }
    check("accessibility") {
        try requireSelfTestUnlocked()
        // A newly launched app can still be registering its AX endpoint.
        let empty = "No visible accessibility elements; open an accessible app and retry."
        var attempts = 0, lastError: Error = IcliError.failed(empty)
        let hit: [String: Any]? = try poll(timeout: 2) {
            attempts += 1
            do {
                let count = try uiElements()["count"] as? Int ?? 0
                try ensure(count > 0, empty)
                return ["count": count, "attempts": attempts]
            } catch { lastError = error; return nil }
        }
        guard let hit else { throw lastError }; return hit
    }
    check("ocr", skipWhenUnavailable: true) {
        try requireSelfTestUnlocked()
        let result = try recognizeScreen(languages: ["en-US"], minConfidence: 0.3)
        return ["count": result["count"] ?? 0, "engine": result["engine"] ?? "", "note": "An empty screen may contain no recognized text."]
    }
    check("keychain") { try selfTestKeychain() }
    if let registrationFixture { check("app_registration_refresh") { try selfTestRegistration(registrationFixture) } }
    else { record("app_registration_refresh", "skipped", message: "Supply --registration-fixture with the signed SelfTestFixture.app.") }
    let failed = results.filter { $0["result"] as? String == "failed" }.count, skipped = results.filter { $0["result"] as? String == "skipped" }.count
    return [
        "status": failed == 0 ? 0 : 1, "passed": results.count - failed - skipped,
        "failed": failed, "skipped": skipped, "complete": failed == 0 && skipped == 0,
        "environment": environment, "tests": results,
        "not_tested": [
            "touch and keyboard interaction", "clipboard and device setting changes",
            "package installation/removal", "launchd service changes", "network capture",
            "respring and reboot", "RootHide-specific container and plugin behavior",
        ],
    ]
}

private func errorMessage(_ error: Error) -> String { (error as? IcliError)?.message ?? error.localizedDescription }
private func requireSelfTestUnlocked() throws {
    let state = screenInfo()
    if state["locked"] as? Bool == true || state["screen_off"] as? Bool == true { throw IcliError.locked }
}
private func selfTestRegisteredApps() throws -> [[String: Any]] {
    guard let raw = takeCString(icli_apps_json()), let apps = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]] else {
        throw IcliError.failed("Invalid LaunchServices application list.")
    }
    return apps
}
private func withSelfTestDirectory(_ body: (String) throws -> [String: Any]) throws -> [String: Any] {
    let dir = JailbreakRoot.current.scratchDirectory() + "/icli-selftest-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: false)
    let result = Result { try body(dir) }
    do { try FileManager.default.removeItem(atPath: dir) } catch {
        throw IcliError.failed("Self-test cleanup failed at \(dir): \(error.localizedDescription); test result: \(result)")
    }
    return try result.get()
}

private func selfTestKeychain() throws -> [String: Any] {
    let account = UUID().uuidString, service = "icli.selftest", group = "icli.test"
    var failure: Error?
    do {
        _ = try addKeychain(className: "generic", service: service, account: account, server: nil, label: nil, group: group, data: account)
        let rows = appDicts(try getKeychain(className: "generic", service: service, account: account, server: nil, group: group), "items")
        try ensure(rows.count == 1 && rows.first?["data"] as? String == account, "Keychain content did not round-trip.")
    } catch { failure = error }
    _ = try deleteKeychain(className: "generic", service: service, account: account, server: nil, group: group)
    let remaining = try listKeychain(className: "generic", service: service, account: account, server: nil, group: group, includeData: false)
    try ensure(remaining["count"] as? Int == 0, "Self-test Keychain item was not removed: \(account)")
    if let failure { throw failure }
    return ["write_read_delete": true, "group": group]
}

private func selfTestRegistration(_ fixture: String) throws -> [String: Any] {
    let fm = FileManager.default, bundleID = "dev.owngoal.icli.SelfTestFixture"
    func isListed() throws -> Bool { try selfTestRegisteredApps().contains { $0["bundle_id"] as? String == bundleID } }
    func reg(_ path: String) throws -> Bool? { try appRegistration(path)["registered"] as? Bool }
    func unreg(_ path: String) throws -> Bool? { try unregisterApp(path, force: true)["unregistered"] as? Bool }
    func count(_ dict: [String: Any], _ key: String) -> Int? { (dict[key] as? [String])?.count }
    try ensure(NSDictionary(contentsOfFile: fixture + "/Info.plist")?["CFBundleIdentifier"] as? String == bundleID,
               "Use the dedicated dev.owngoal.icli.SelfTestFixture bundle.")
    try ensure(!isListed(), "SelfTestFixture is already registered; unregister it before testing.")
    return try withSelfTestDirectory { dir in
        let first = dir + "/first", second = dir + "/second", alias = dir + "/linked"
        let original = first + "/SelfTestFixture.app", moved = second + "/SelfTestFixture.app"
        for d in [first, second] { try fm.createDirectory(atPath: d, withIntermediateDirectories: false) }
        try fm.createSymbolicLink(atPath: alias, withDestinationPath: second); try fm.copyItem(atPath: fixture, toPath: original)
        var failure: Error?
        do {
            try ensure(count(refreshApps(directory: first), "registered") == 1, "New fixture was not registered.")
            let unchanged = try refreshApps(directory: first)
            try ensure(count(unchanged, "registered") == 0 && count(unchanged, "unchanged") == 1, "Refresh re-registered an unchanged app.")
            try ensure(unreg(original) == true && fm.fileExists(atPath: original), "Explicit unregister failed or removed the bundle from disk.")
            try ensure(reg(original) == false, "LaunchServices still lists the explicitly unregistered bundle.")
            try ensure(unreg(original) == false, "Repeated unregister was not a no-op.")
            _ = try refreshApps(directory: first); try fm.moveItem(atPath: original, toPath: moved)
            _ = try refreshApps(directory: second); _ = try refreshApps(directory: first)
            try ensure(reg(moved) == true && reg(original) == false, "Moved app registration was lost or still points at its old path.")
            try fm.removeItem(atPath: moved)
            try ensure(unreg(alias + "/SelfTestFixture.app") == true, "Could not explicitly unregister a deleted bundle through a symlinked parent.")
            try ensure(reg(moved) == false, "Deleted bundle remains registered after explicit unregister.")
            try fm.copyItem(atPath: fixture, toPath: moved); _ = try refreshApps(directory: second); try fm.removeItem(atPath: moved)
            try ensure(count(refreshApps(directory: second), "unregistered") == 1, "Missing app registration was not removed.")
            try ensure(!isListed(), "Fixture is still registered after removal.")
        } catch { failure = error }
        // Cleanup also runs after a failed assertion or API call.
        let cleanupErrors: [String] = [original, moved].compactMap { path in
            do { _ = try unreg(path); return nil } catch { return "\(path): \(errorMessage(error))" }
        }
        try ensure(cleanupErrors.isEmpty, "Fixture cleanup failed: \(cleanupErrors.joined(separator: "; "))")
        if let failure { throw failure }
        return [
            "new_registration": true, "unchanged_skipped": true, "unregister_existing": true,
            "unregister_missing": true, "unregister_idempotent": true, "missing_bundle_symlink_resolution": true,
            "relocation": true, "stale_removal": true, "cleanup": true,
        ]
    }
}

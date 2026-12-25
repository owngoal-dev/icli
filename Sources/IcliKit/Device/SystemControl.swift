import Darwin
import Foundation
import IcliPrivate
import IcliSystem

public func requestReboot(userspace: Bool, force: Bool) throws -> [String: Any] {
    try requireForce(force, userspace ? "restart userspace" : "reboot the device")
    try ensure(geteuid() == 0, "reboot requires root")
    let status = icli_reboot(userspace)
    guard status == 0 else { throw IcliError.failed("reboot request rejected: \(errnoMessage(status))") }
    return ["accepted": true, "kind": userspace ? "userspace" : "full", "completion": "verify by reconnecting"]
}
/// Halts the device; it stays off until someone turns it on.
public func requestShutdown(force: Bool) throws -> [String: Any] {
    try requireForce(force, "shut the device down")
    try ensure(geteuid() == 0, "shutdown requires root")
    let status = icli_shutdown()
    guard status == 0 else { throw IcliError.failed("shutdown request rejected: \(errnoMessage(status))") }
    return ["accepted": true, "kind": "shutdown", "completion": "verify by losing the connection"]
}
public func appNetworkPolicy(_ bundleID: String, repair: Bool) throws -> [String: Any] {
    try validateBundleID(bundleID)
    #if os(tvOS)
    throw IcliError.unavailable("tvOS has no per-app cellular network policy.")
    #else
    return try bridgeJSON(icli_app_network_policy_json(bundleID, repair), "response")
    #endif
}
public func systemAppsVisibility(set visible: Bool?) throws -> [String: Any] { try bridgeJSON(icli_system_apps_visible_json(visible.map { $0 ? 1 : 0 } ?? -1), "response") }
public func renderBootLogo(
    mark: String, output: String, dark: Bool, width: Int, height: Int, markPoints: Double) throws -> [String: Any] {
    try ensure(FileManager.default.fileExists(atPath: mark), "mark image not found: \(mark)")
    try ensure(width >= 0 && height >= 0 && markPoints >= 0, "sizes must not be negative")
    try ensure(width <= 16384 && height <= 16384, "width and height must be at most 16384")
    return try bridgeJSON(icli_bootlogo_render_json(mark, output, dark, Int32(width), Int32(height), markPoints), "response")
}
public func setAccountPassword(user: String, password: String) throws -> [String: Any] {
    try ensure(user.range(of: "^[a-z_][a-z0-9_-]{0,31}$", options: .regularExpression) != nil, "invalid account name")
    try ensure(!password.isEmpty && password.utf8.count <= 256 && !password.contains("\n") && !password.contains(":"),
               "password must be 1-256 bytes without newlines or colons")
    try ensure(geteuid() == 0, "changing an account password requires root")
    return try bridgeJSON(icli_account_set_password_json(JailbreakRoot.current.jbrootPath("/etc"), user, password), "response")
}

public func environmentReport() throws -> [String: Any] {
    icli_private_init()
    let root = JailbreakRoot.current, manager = FileManager.default
    var roothideRuntime = false
    if let hook = dlopen("systemhook.dylib", RTLD_NOLOAD) {
        defer { dlclose(hook) }
        if let sym = dlsym(hook, "get_jbroot"), let raw = unsafeBitCast(sym, to: (@convention(c) () -> UnsafePointer<CChar>?).self)() { roothideRuntime = raw.pointee != 0 }
    }
    let markers = [".installed_dopamine", ".installed_relaxin", ".installed_palera1n",
                   ".procursus_strapped", "basebin/.version", "basebin/.safe_mode"]
        .filter { manager.fileExists(atPath: root.jbrootPath($0)) }
    let tools = ["dpkg", "apt-get", "tcpdump", "sudo", "launchctl", "uicache", "sbreload", "jbctl"]
        .reduce(into: [String: Bool]()) { $0[$1] = manager.isExecutableFile(atPath: root.binary($1)) }
    let v = ProcessInfo.processInfo.operatingSystemVersion
    return [
        "layout": root.layout.map { $0.rawValue as Any } ?? NSNull(),
        "jbroot": root.layout == nil ? NSNull() : root.jbroot as Any,
        "jbroot_source": root.source, "rootfs_prefix": root.rootfsPath("/"),
        "ios_version": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
        "euid": Int(geteuid()), "platform_binary": icli_platform_binary(), "roothide_runtime_active": roothideRuntime,
        "markers": markers, "basebin_version": installedBaseBin().version ?? "", "bootstrap_tools_present": tools,
        "spawns_processes": false, "external_tools_used": [String: String](),
        "native": [
            "app registration and refresh", "launchd services", "respring", "reboot", "account password",
            "deb read/extract/install/remove with dpkg database", "package status and version comparison",
            "app network policy", "system app visibility", "boot logo", "packet capture", "filesystem maintenance",
            "location simulation", "low power mode", "developer mode", "preferences", "container app installation",
            "network settings", "static host names", "apfs snapshots", "trusted roots",
        ],
        "maintainer_scripts": "never executed; reported per transaction",
        "executable": Bundle.main.executablePath ?? "",
    ]
}

private func installedBaseBin() -> (path: String, version: String?) {
    let path = JailbreakRoot.current.jbrootPath("/basebin/.version")
    return (path, (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines))
}
public func compareBaseBin(bundled archive: String?) throws -> [String: Any] {
    let (installedPath, installed) = installedBaseBin()
    var payload: [String: Any] = ["installed_path": installedPath, "installed": installed ?? "", "installed_present": installed != nil]
    if let archive {
        try ensure(FileManager.default.fileExists(atPath: archive), "archive not found: \(archive)")
        let bundled = takeCString(icli_tar_entry_text(archive, "basebin/.version"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        payload.merge(["bundled": bundled ?? "", "bundled_present": bundled != nil,
                       "matches": installed != nil && bundled != nil && installed == bundled,
                       "update_available": bundled != nil && installed != bundled]) { $1 }
    }
    return payload
}

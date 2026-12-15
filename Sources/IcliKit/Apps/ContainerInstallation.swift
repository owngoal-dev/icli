import Darwin
import Foundation
import IcliPrivate
import IcliSystem

public enum AppRegistrationType: String, CaseIterable { case user, system }
extension AppRegistrationType {
    var lsType: String { self == .system ? "System" : "User" }
    init(lsType: String?) { self = lsType == "System" ? .system : .user }
}

private let containerMarker = "_icli"
// Containers bearing icli, vphoned, or TrollStore markers are managed; others are never replaced or removed.
private let managedMarkers = [containerMarker, "_VPhone", "_TrollStore", "_TrollStoreLite"]
private func destroyContainer(_ kind: String, _ id: String) throws -> [String: Any] { try bridgeJSON(icli_container_destroy_json(kind, id), "container response") }
func isManaged(_ bundleContainer: String) -> Bool { managedMarkers.contains { FileManager.default.fileExists(atPath: bundleContainer + "/" + $0) } }
private func appBundle(in bundleContainer: String) -> String? {
    sortedDirectoryEntries(bundleContainer).first { $0.hasSuffix(".app") && !$0.hasPrefix("._") }.map { bundleContainer + "/" + $0 }
}

private func appPlugInIDs(of app: String, owner: String) throws -> [String] {
    let dir = app + "/PlugIns"
    return try sortedDirectoryEntries(dir).compactMap { name in
        let path = dir + "/" + name
        guard let info = bundleInfoPlist(path), let bundleID = info["CFBundleIdentifier"] as? String,
              let exec = nonEmptyString(info["CFBundleExecutable"]), !exec.contains("/"),
              FileManager.default.fileExists(atPath: path + "/" + exec) else { return nil }
        try ensure(bundleID.hasPrefix(owner + "."), "plug-in \(bundleID) does not extend the app identifier \(owner)")
        return bundleID
    }
}

// installd ownership/modes: _installd (33:33), 0755 for directories and Mach-O files, 0644 otherwise.
private func fixPermissions(_ app: String) throws {
    let rels = FileManager.default.enumerator(atPath: app)?.compactMap { $0 as? String } ?? []
    for path in [app] + rels.map({ app + "/" + $0 }) {
        var status = stat()
        guard lstat(path, &status) == 0 else { throw IcliError.failed("could not read \(path): \(errnoMessage())") }
        guard lchown(path, 33, 33) == 0 else { throw IcliError.failed("could not change the owner of \(path): \(errnoMessage())") }
        let kind = status.st_mode & S_IFMT
        if kind == S_IFLNK { continue }
        guard chmod(path, (kind == S_IFDIR || isMachO(path)) ? 0o755 : 0o644) == 0 else { throw IcliError.failed("could not change the mode of \(path): \(errnoMessage())") }
    }
}

private func isMachO(_ path: String) -> Bool {
    guard let handle = FileHandle(forReadingAtPath: path) else { return false }
    defer { try? handle.close() }
    // Use throwing read(upToCount:); legacy readData(ofLength:) raises ObjC exceptions on I/O errors.
    guard let magic = try? handle.read(upToCount: 4), magic.count == 4 else { return false }
    return [0xFEED_FACF, 0xCFFA_EDFE, 0xCAFE_BABE, 0xBEBA_FECA].contains(magic.withUnsafeBytes { $0.load(as: UInt32.self) })
}

private func registerContainerApp(_ app: String, registration: AppRegistrationType, created: inout [CreatedContainer]) throws -> [String: Any] {
    let plan = try registrationPlan(app, jbroot: nil, type: registration, deletable: true)
    try ensure(registerPlan(plan, created: &created) != nil, "LaunchServices did not list the app after registration: \(app)")
    var registered = try appRegistration(app)
    registered["data_container"] = try container("data", plan.app.dataContainerID, create: false)["path"]
    registered["containerized"] = plan.app.containerized
    let listed = Set(registered["plugins"] as? [String] ?? []), plugIns = plan.plugIns.map(\.bundleID)
    registered["plugins"] = plugIns; registered["unregistered_plugins"] = plugIns.filter { !listed.contains($0) }
    return registered
}

public func installIPAInContainer(_ path: String, registration: AppRegistrationType = .user) throws -> [String: Any] {
    try installIPAInContainer(path, registration: registration, prepareApp: { _ in })
}
public func installIPAInContainer(
    _ path: String, registration: AppRegistrationType, prepareApp: (String) throws -> Void) throws -> [String: Any] {
    try ensure(geteuid() == 0, "container installation requires root; run sudo icli app install <file.ipa> --container")
    let fm = FileManager.default
    try ensure(fm.fileExists(atPath: path), "package not found: \(path)")
    let staged = try stageIPA(path)
    defer { try? fm.removeItem(atPath: staged.stage) }
    try prepareApp(staged.app)
    let bundleID = staged.bundleID
    _ = try appPlugInIDs(of: staged.app, owner: bundleID) // validate before mutating any container
    let existing = try container("app", bundleID, create: false)["path"] as? String, previous = existing.flatMap(appBundle(in:))
    if let existing, previous != nil, !isManaged(existing) { throw IcliError.failed("\(bundleID) is already installed and icli did not install it; remove it first") }
    let installedInfo = try? appInfo(bundleID)
    if let installed = installedInfo?["bundle_path"] as? String,
       existing.map({ !normalizedAppPath(installed).hasPrefix(normalizedAppPath($0) + "/") }) ?? true
    { throw IcliError.failed("\(bundleID) is already installed at \(installed); only an app icli installed in a container can be replaced") }
    var created: [CreatedContainer] = []
    let bundleContainer = try existing ?? makeContainer("app", bundleID, created: &created, missing: "no bundle container for \(bundleID)")
    let previousType = previous.flatMap { try? appRegistration($0)["type"] as? String }
    if previous != nil, installedInfo != nil { _ = try killApp(bundleID, force: true) }
    let target = bundleContainer + "/" + (staged.app as NSString).lastPathComponent
    let backup = bundleContainer + "/.icli-previous", marker = bundleContainer + "/" + containerMarker, markerExisted = fm.fileExists(atPath: marker)
    do {
        if let previous { try? fm.removeItem(atPath: backup); try fm.moveItem(atPath: previous, toPath: backup) }
        try fm.copyItem(atPath: staged.app, toPath: target)
        try ensure(markerExisted || fm.createFile(atPath: marker, contents: Data()), "could not mark the app container as installed by icli")
        try fixPermissions(target)
        let record = try registerContainerApp(target, registration: registration, created: &created)
        try? fm.removeItem(atPath: backup)
        return [
            "bundle_id": bundleID, "bundle_path": target, "bundle_container": bundleContainer,
            "data_container": record["data_container"] ?? "", "containerized": record["containerized"] ?? false,
            "registration": registration.rawValue, "plugins": record["plugins"] ?? [],
            "unregistered_plugins": record["unregistered_plugins"] ?? [], "method": "container", "upgraded": previous != nil,
        ]
    } catch {
        if (try? appRegistration(target)["registered"] as? Bool) == true { _ = icli_unregister_app(target) }
        try? fm.removeItem(atPath: target)
        if let previous, fm.fileExists(atPath: backup), (try? fm.moveItem(atPath: backup, toPath: previous)) != nil {
            var ignored: [CreatedContainer] = []
            _ = try? registerContainerApp(previous, registration: AppRegistrationType(lsType: previousType), created: &ignored)
        }
        if !markerExisted { try? fm.removeItem(atPath: marker) }
        for made in created.reversed() { _ = try? destroyContainer(made.kind, made.identifier) }
        throw error
    }
}

func uninstallContainerApp(_ bundleID: String) throws -> [String: Any]? {
    guard let bundleContainer = try container("app", bundleID, create: false)["path"] as? String, isManaged(bundleContainer) else { return nil }
    try ensure(geteuid() == 0, "removing an app icli installed in a container requires root")
    let app = appBundle(in: bundleContainer), plugIns = app.flatMap { try? appPlugInIDs(of: $0, owner: bundleID) } ?? []
    if (try? appInfo(bundleID)) != nil { _ = try killApp(bundleID, force: true) }
    if let app { _ = try unregisterApp(app, force: true) }
    let removed = try (plugIns.map { ("plugin", $0) } + [("data", bundleID), ("app", bundleID)]).compactMap { try destroyContainer($0.0, $0.1)["path"] as? String }
    return ["uninstalled": bundleID, "method": "container", "removed_containers": removed]
}

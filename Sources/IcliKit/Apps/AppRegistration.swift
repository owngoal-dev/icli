import Foundation
import IcliPrivate
import IcliSystem

func bundleInfoPlist(_ bundle: String) -> [String: Any]? { NSDictionary(contentsOfFile: bundle + "/Info.plist") as? [String: Any] }
func nonEmptyString(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
func sortedDirectoryEntries(_ path: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted() }
func indexAppDicts(_ rows: [[String: Any]], _ key: String, keepFirst: Bool = false) -> [String: [String: Any]] {
    Dictionary(rows.compactMap { row in (row[key] as? String).map { ($0, row) } }, uniquingKeysWith: { keepFirst ? $0 : $1 })
}

struct RegistrationPlan {
    struct Bundle {
        let path, bundleID, dataContainerID: String
        let entitlements: [String: Any]; let containerized: Bool
    }
    let app: Bundle; let plugIns: [Bundle]; let info: [String: Any]
    let type: AppRegistrationType; let deletable, hasSettingsBundle: Bool; let jbroot: String?
}

func registrationPlan(_ app: String, jbroot: String?, type: AppRegistrationType? = nil, deletable: Bool? = nil) throws -> RegistrationPlan {
    let fm = FileManager.default, roothide = jbroot != nil
    let path = ((app as NSString).resolvingSymlinksInPath as NSString).standardizingPath
    guard let info = bundleInfoPlist(path), let bundleID = nonEmptyString(info["CFBundleIdentifier"]) else { throw IcliError.failed("not an app bundle: \(app)") }
    let dir = path + "/PlugIns"
    // Only app extensions: LaunchServices records nothing else under PlugIns.
    let plugIns = sortedDirectoryEntries(dir).compactMap { name -> RegistrationPlan.Bundle? in
        let plugIn = dir + "/" + name
        guard name.hasSuffix(".appex"), let pInfo = bundleInfoPlist(plugIn),
              pInfo["NSExtension"] is [String: Any], let id = nonEmptyString(pInfo["CFBundleIdentifier"]) else { return nil }
        return plannedBundle(plugIn, bundleID: id, info: pInfo, plugIn: true, roothide: roothide)
    }
    let removable = fm.fileExists(atPath: "/System/Library/AppSignatures/" + bundleID), location = normalizedAppPath(path)
    let user = (jbroot.map { !location.hasPrefix($0 + "/") } ?? location.hasPrefix("/var/containers/")) && !removable
    #if os(tvOS)
    // PineBoard's EnforceProvisioningOnSystemApps disables unprovisioned system apps.
    let listedType: AppRegistrationType = .user
    #else
    let listedType: AppRegistrationType = user ? .user : .system
    #endif
    return RegistrationPlan(
        app: plannedBundle(path, bundleID: bundleID, info: info, plugIn: false, roothide: roothide), plugIns: plugIns, info: info,
        type: type ?? listedType, deletable: deletable ?? (user || removable),
        hasSettingsBundle: fm.fileExists(atPath: path + "/Settings.bundle/Root.plist"), jbroot: jbroot)
}

private func plannedBundle(_ path: String, bundleID: String, info: [String: Any], plugIn: Bool, roothide: Bool) -> RegistrationPlan.Bundle {
    let ent = (info["CFBundleExecutable"] as? String).flatMap { try? machOSigning(at: path + "/" + $0).entitlements } ?? [:]
    func flag(_ key: String) -> Bool? { (ent[key] as? NSNumber)?.boolValue }
    var containerized = true, dataContainerID = bundleID
    if roothide, (flag("uicache.data-container-required") ?? flag("uicache.app-data-container-required")) == true {
        // roothide keeps an unsandboxed app's data container when either key is set.
    } else if flag("com.apple.private.security.no-container") == true { containerized = false }
    else if let required = ent["com.apple.private.security.container-required"] {
        if (required as? NSNumber)?.boolValue == false { containerized = false }
        else if let id = required as? String { dataContainerID = id }
    }
    if containerized, roothide, flag("com.apple.private.security.no-sandbox") == true { containerized = false }
    if plugIn, roothide { containerized = true } // pkd requires containerized App PlugIns
    return .init(path: path, bundleID: bundleID, dataContainerID: dataContainerID, entitlements: ent, containerized: containerized)
}

private func groupIdentifiers(_ bundle: RegistrationPlan.Bundle) -> (app: [String], system: [String]) {
    (bundle.entitlements["com.apple.security.application-groups"] as? [String] ?? [],
     bundle.entitlements["com.apple.security.system-groups"] as? [String] ?? [])
}

typealias CreatedContainer = (kind: String, identifier: String)
func container(_ kind: String, _ id: String, create: Bool) throws -> [String: Any] { try bridgeJSON(icli_container_json(kind, id, create), "container response") }
func makeContainer(_ kind: String, _ id: String, created: inout [CreatedContainer], missing: String? = nil) throws -> String {
    let made = try container(kind, id, create: true)
    guard let path = made["path"] as? String else { throw IcliError.failed(missing ?? "no \(kind) container for \(id)") }
    if made["existed"] as? Bool == false { created.append((kind, id)) }
    return path
}

private func bundleDictionary(
    _ bundle: RegistrationPlan.Bundle, plan: RegistrationPlan, dataKind: String, created: inout [CreatedContainer]
) throws -> [String: Any] {
    var record: [String: Any] = [
        "CFBundleIdentifier": bundle.bundleID, "CodeInfoIdentifier": bundle.bundleID, "CompatibilityState": 0,
        "IsContainerized": bundle.containerized, "Path": bundle.path, "SignerOrganization": "Apple Inc.",
        "SignatureVersion": 132_352, "SignerIdentity": "Apple iPhone OS Application Signing",
    ]
    if !bundle.entitlements.isEmpty { record["Entitlements"] = bundle.entitlements }
    if let team = bundle.entitlements["com.apple.developer.team-identifier"] as? String { record["TeamIdentifier"] = team }
    let root = plan.jbroot ?? ""; var home = (home: root + "/var/mobile", tmp: root + "/var/tmp")
    if bundle.containerized || plan.jbroot == nil {
        let data = try makeContainer(dataKind, bundle.dataContainerID, created: &created)
        record["Container"] = data
        if bundle.containerized { home = (data, data + "/tmp") }
    }
    record["EnvironmentVariables"] = ["CFFIXED_USER_HOME": home.home, "HOME": home.home, "TMPDIR": home.tmp]
    let ids = groupIdentifiers(bundle)
    var groups: [String: String] = [:]
    for id in ids.app { groups[id] = try makeContainer("group", id, created: &created) }
    for id in ids.system {
        let path = try makeContainer("system-group", id, created: &created)
        if plan.jbroot == nil { groups[id] = path } // roothide creates system groups without registering them
    }
    if !groups.isEmpty {
        record["GroupContainers"] = groups
        if !ids.app.isEmpty { record["HasAppGroupContainers"] = true }
        if !ids.system.isEmpty { record["HasSystemGroupContainers"] = true }
    }
    return record
}

private func bridgePlist<T>(_ ptr: UnsafeMutablePointer<CChar>?, _ what: String) throws -> T {
    guard let xml = takeCString(ptr), let value = try PropertyListSerialization.propertyList(from: Data(xml.utf8), format: nil) as? T
    else { throw IcliError.failed("LaunchServices \(what) unavailable") }
    return value
}
private struct RegisteredApps {
    let byPath, byID: [String: [String: Any]]
    init() throws {
        let records: [[String: Any]] = try bridgePlist(icli_app_index_plist(), "application list")
        byPath = indexAppDicts(records, "path"); byID = indexAppDicts(records, "bundle_id")
    }
}
func normalizedAppPath(_ path: String) -> String { takeCString(icli_normalized_app_path(path)) ?? path }
private func registeredRecord(_ bundleID: String, at path: String) throws -> [String: Any]? {
    let record: [String: Any] = try bridgePlist(icli_app_record_plist(bundleID, path), "application record"); return record.isEmpty ? nil : record
}

private func registrationDifference(_ record: [String: Any], _ plan: RegistrationPlan) -> String? {
    if record["bundle_id"] as? String != plan.app.bundleID { return "bundle identifier" }
    for (key, field) in [("CFBundleVersion", "build"), ("CFBundleShortVersionString", "version")] {
        if let expected = plan.info[key] as? String, record[field] as? String != expected { return field }
    }
    if record["type"] as? String != plan.type.lsType { return "application type" }
    if record["settings"] as? Bool != plan.hasSettingsBundle { return "settings bundle" }
    if let diff = bundleDifference(record, plan.app, plan) { return diff }
    let plugIns = indexAppDicts(appDicts(record, "plugins"), "bundle_id")
    if Set(plugIns.keys) != Set(plan.plugIns.map(\.bundleID)) { return "plug-ins" }
    return plan.plugIns.lazy.compactMap { p in bundleDifference(plugIns[p.bundleID] ?? [:], p, plan).map { "plug-in \(p.bundleID) \($0)" } }.first
}

private func bundleDifference(_ record: [String: Any], _ bundle: RegistrationPlan.Bundle, _ plan: RegistrationPlan) -> String? {
    if record["path"] as? String != normalizedAppPath(bundle.path) { return "path" }
    if !NSDictionary(dictionary: record["entitlements"] as? [String: Any] ?? [:]).isEqual(to: bundle.entitlements) { return "entitlements" }
    if record["containerized"] as? Bool != bundle.containerized { return "containerization" }
    if bundle.containerized, record["data_container"] == nil { return "data container" }
    let ids = groupIdentifiers(bundle)
    return Set(record["groups"] as? [String] ?? []) == Set(ids.app + (plan.jbroot == nil ? ids.system : [])) ? nil : "group containers"
}

func registerPlan(_ plan: RegistrationPlan, created: inout [CreatedContainer]) throws -> [String: Any]? {
    var plist = try bundleDictionary(plan.app, plan: plan, dataKind: "data", created: &created)
    plist.merge([
        "ApplicationType": plan.type.lsType, "BundleNameIsLocalized": 1, "IsDeletable": plan.deletable,
        "IsAdHocSigned": true, "LSInstallType": 1, "HasMIDBasedSINF": 0, "MissingSINF": 0,
        "FamilyID": 0, "IsOnDemandInstallCapable": 0,
    ]) { $1 }
    if plan.hasSettingsBundle { plist["HasSettingsBundle"] = true } // needed so Settings shows the app's page
    var plugIns: [String: Any] = [:]
    for plugIn in plan.plugIns {
        var entry = try bundleDictionary(plugIn, plan: plan, dataKind: "plugin", created: &created)
        entry["ApplicationType"] = "PluginKitPlugin"; entry["PluginOwnerBundleID"] = plan.app.bundleID
        plugIns[plugIn.bundleID] = entry
    }
    plist["_LSBundlePlugins"] = plugIns
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    guard let xml = String(data: data, encoding: .utf8), icli_register_app_dictionary(xml) else {
        throw IcliError.failed("LaunchServices refused the registration of \(plan.app.path)")
    }
    var record: [String: Any]?
    for attempt in 0 ..< 10 {
        if attempt > 0 { Thread.sleep(forTimeInterval: 0.1) }
        record = try registeredRecord(plan.app.bundleID, at: plan.app.path)
        if let record, registrationDifference(record, plan) == nil { break }
    }
    return record
}

private let containersPrefix = "/var/containers/Bundle/Application/"

// The bootstraps whose Applications idroid-installd mirrors: a rootful one shares /Applications with Apple's apps.
private var idroidMirrorsBootstrap: Bool { [.rootless, .roothide].contains(JailbreakRoot.current.layout) }

func isBootstrapApplicationsApp(_ path: String) -> Bool {
    guard idroidMirrorsBootstrap else { return false }
    let appsDir = normalizedAppPath(JailbreakRoot.current.jbrootPath("/Applications"))
    let loc = normalizedAppPath(path), prefix = appsDir + "/"
    return appsDir != "/Applications" && loc.hasPrefix(prefix) && !loc.dropFirst(prefix.count).contains("/")
}

private func isIDroidContainer(_ bundleContainer: String) -> Bool {
    guard let meta = NSDictionary(contentsOfFile: bundleContainer + "/.com.apple.mobile_container_manager.metadata.plist"),
          let creator = meta["MCMMetadataCreator"] as? String else { return false }
    return creator.hasPrefix("idroid-installd")
}

private func iDroidForeignConflict(bundleID: String, path: String, apps: RegisteredApps) -> String? {
    guard let other = apps.byID[bundleID], let otherPath = other["path"] as? String,
          otherPath != normalizedAppPath(path) else { return nil }
    if otherPath.hasPrefix(containersPrefix) {
        let dir = containersPrefix + otherPath.dropFirst(containersPrefix.count).prefix { $0 != "/" }
        if isIDroidContainer(dir) { return nil }
    }
    if case let .foreign(owner) = bundleOwner(otherPath, record: other) {
        return "\(bundleID) is already installed at \(otherPath), \(owner)"
    }
    return nil
}

private enum BundleOwner { case bootstrap(jbroot: String?), container, foreign(String) }
private func bundleOwner(_ path: String, record: [String: Any]?) -> BundleOwner {
    let loc = normalizedAppPath(path), containers = containersPrefix
    if loc.hasPrefix(containers) {
        let dir = containers + loc.dropFirst(containers.count).prefix { $0 != "/" }
        if dir.hasPrefix(containers + ".jbroot-") { return .bootstrap(jbroot: dir) }
        return isManaged(dir) ? .container : .foreign("an app the App Store or another installer installed")
    }
    let current = JailbreakRoot.current
    let system = ["/Applications/", "/System/", "/var/staged_system_apps/", "/AppleInternal/", "/Developer/", "/private/preboot/Cryptexes/"]
    if system.contains(where: loc.hasPrefix) {
        // Rootful installs into /Applications beside Apple's apps, which have no signer in LaunchServices.
        let thirdParty = current.layout == .rootful && loc.hasPrefix("/Applications/") && (record.map { $0["signer"] != nil } ?? true)
        return thirdParty ? .bootstrap(jbroot: nil) : .foreign("a system app")
    }
    return .bootstrap(jbroot: current.layout == .roothide ? normalizedAppPath(current.jbroot) : nil)
}

private func ownedRegistrationPlan(_ path: String, apps: RegisteredApps) throws -> RegistrationPlan {
    let record = apps.byPath[normalizedAppPath(path)]; let plan: RegistrationPlan
    switch bundleOwner(path, record: record) {
    case let .foreign(owner): throw IcliError.failed("\(path) is \(owner); icli registers only bootstrap apps and apps it installed")
    case .container: plan = try registrationPlan(path, jbroot: nil, type: AppRegistrationType(lsType: record?["type"] as? String), deletable: true)
    case let .bootstrap(jbroot): plan = try registrationPlan(path, jbroot: jbroot)
    }
    if let other = apps.byID[plan.app.bundleID], let otherPath = other["path"] as? String,
       otherPath != normalizedAppPath(plan.app.path), case let .foreign(owner) = bundleOwner(otherPath, record: other)
    { throw IcliError.failed("\(plan.app.bundleID) is already installed at \(otherPath), \(owner)") }
    return plan
}

public func registerApp(_ path: String) throws -> [String: Any] {
    try ensure(FileManager.default.fileExists(atPath: path + "/Info.plist"), "not an app bundle: \(path)")
    let apps = try RegisteredApps()
    // On iDroid, idroid-installd mirrors the bootstrap's Applications bundles into /var/containers; wake it instead of fighting it.
    if IDroidInstalld.isPresent(), isBootstrapApplicationsApp(path) {
        guard let info = bundleInfoPlist(path), let bundleID = nonEmptyString(info["CFBundleIdentifier"]) else {
            throw IcliError.failed("not an app bundle: \(path)")
        }
        if let conflict = iDroidForeignConflict(bundleID: bundleID, path: path, apps: apps) { throw IcliError.failed(conflict) }
        try ensure(IDroidInstalld.wake(), "\(path) was not registered: \(IDroidInstalld.notListening)")
        var result: [String: Any] = ["registered": true, "bundle_id": bundleID, "path": path, "delegated": "idroid-installd"]
        if let mirrored = apps.byID[bundleID]?["path"] as? String { result["mirrored_path"] = mirrored }
        return result
    }
    let plan = try ownedRegistrationPlan(path, apps: apps)
    var created: [CreatedContainer] = []
    guard let record = try registerPlan(plan, created: &created) else {
        throw IcliError.failed("LaunchServices did not list the app after registration: \(path)")
    }
    if let diff = registrationDifference(record, plan) { throw IcliError.failed("LaunchServices did not record the \(diff) of \(path)") }
    var result = try appRegistration(path); result["path"] = path; return result
}

public func refreshApps(directory: String?) throws -> [String: Any] {
    let fm = FileManager.default, root = normalizedAppPath(directory ?? JailbreakRoot.current.jbrootPath("/Applications"))
    var isDir: ObjCBool = false
    try ensure(fm.fileExists(atPath: root, isDirectory: &isDir) && isDir.boolValue, "not a directory: \(root)")
    var installed: [String: String] = [:]
    for name in try fm.contentsOfDirectory(atPath: root).sorted() where name.hasSuffix(".app") {
        let path = root + "/" + name
        guard let info = bundleInfoPlist(path) else { continue }
        guard let id = nonEmptyString(info["CFBundleIdentifier"]) else { throw IcliError.failed("missing bundle identifier: \(path)") }
        try ensure(installed[id] == nil, "duplicate bundle identifier: \(id)")
        installed[id] = path
    }
    let before = try RegisteredApps()
    if IDroidInstalld.isPresent(), idroidMirrorsBootstrap,
       root == normalizedAppPath(JailbreakRoot.current.jbrootPath("/Applications"))
    {
        var delegated: [String] = [], skipped: [String] = []
        for (id, path) in installed.sorted(by: { $0.key < $1.key }) {
            if iDroidForeignConflict(bundleID: id, path: path, apps: before) != nil { skipped.append(path) }
            else { delegated.append(path) }
        }
        let woken = IDroidInstalld.wake()
        let result: [String: Any] = ["directory": root, "registered": woken ? delegated : [], "unchanged": [String](), "unregistered": [String](),
                                     "skipped": skipped, "failed": woken ? [] : delegated, "unverified": [String](), "delegated": "idroid-installd"]
        guard woken else {
            throw IcliError.commandFailed(result.merging(["error": "refresh_incomplete", "message": IDroidInstalld.notListening]) { $1 })
        }
        return result
    }
    func mismatch(_ path: String, _ plan: RegistrationPlan, in apps: RegisteredApps) throws -> String? {
        guard apps.byPath[normalizedAppPath(path)] != nil, let record = try registeredRecord(plan.app.bundleID, at: path)
        else { return "LaunchServices does not list \(path)" }
        return registrationDifference(record, plan).map { "LaunchServices did not record the \($0) of \(path)" }
    }
    var registered: [String] = [], unchanged: [String] = [], skipped: [String] = []
    var unregistered: [String] = [], failed: [String] = [], plans: [String: RegistrationPlan] = [:]
    for (_, path) in installed.sorted(by: { $0.key < $1.key }) {
        guard let plan = try? ownedRegistrationPlan(path, apps: before) else { skipped.append(path); continue }
        plans[path] = plan
        if try mismatch(path, plan, in: before) == nil { unchanged.append(path); continue }
        var created: [CreatedContainer] = []
        if (try? registerPlan(plan, created: &created)) != nil { registered.append(path) } else { failed.append(path) }
    }
    // Register moved apps first so shared bundle IDs stay registered before pruning gone paths.
    let prefix = root + "/"
    for (path, record) in try RegisteredApps().byPath.sorted(by: { $0.key < $1.key }) {
        guard path.hasPrefix(prefix), !path.dropFirst(prefix.count).contains("/"),
              !fm.fileExists(atPath: path), installed[record["bundle_id"] as? String ?? ""] == nil else { continue }
        if case .foreign = bundleOwner(path, record: record) { continue }
        if icli_unregister_app(path) { unregistered.append(path) } else { failed.append(path) }
    }
    let after = try RegisteredApps()
    var problems = failed.map { "\($0) could not be registered or unregistered" }, unverified: [String] = []
    for (path, plan) in plans.sorted(by: { $0.key < $1.key }) {
        if let issue = try mismatch(path, plan, in: after) { unverified.append(path); problems.append(issue) }
    }
    for path in unregistered where after.byPath[path] != nil { unverified.append(path); problems.append("LaunchServices still lists \(path)") }
    let result: [String: Any] = ["directory": root, "registered": registered, "unchanged": unchanged,
                                 "unregistered": unregistered, "skipped": skipped, "failed": failed, "unverified": unverified]
    guard failed.isEmpty, unverified.isEmpty else {
        throw IcliError.commandFailed(result.merging(["error": "refresh_incomplete", "message": problems.joined(separator: "; ")]) { $1 })
    }
    return result
}

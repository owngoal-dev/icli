import Darwin
import Foundation
import IcliPrivate
import IcliSystem

func validateBundleID(_ bundleID: String) throws {
    try ensure(bundleID.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]{1,200}$", options: .regularExpression) != nil, "invalid app bundle identifier")
}
private func managedAppPath(_ bundleID: String) throws -> String { try validateBundleID(bundleID); return JailbreakRoot.current.jbrootPath("/Applications/icli-" + bundleID + ".app") }
private func managedReceipt(_ bundleID: String) -> String { JailbreakRoot.current.jbrootPath("/var/lib/icli/apps/" + bundleID + ".json") }
struct StagedIPA { let stage, app, bundleID, executable: String }

func stageIPA(_ path: String) throws -> StagedIPA {
    let fm = FileManager.default, stage = JailbreakRoot.current.scratchDirectory() + "/icli-install-" + UUID().uuidString
    try fm.createDirectory(atPath: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    do {
        _ = try bridgeJSON(icli_extract_ipa_json(path, stage), "IPA extraction response")
        let payload = stage + "/Payload", bundles = try fm.contentsOfDirectory(atPath: payload).filter { $0.hasSuffix(".app") }
        try ensure(bundles.count == 1, "IPA must contain exactly one Payload/*.app")
        let source = payload + "/" + bundles[0], infoData = try Data(contentsOf: URL(fileURLWithPath: source + "/Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String, let executable = nonEmptyString(info["CFBundleExecutable"]),
              !executable.contains("/"), executable != ".", executable != ".." else { throw IcliError.failed("IPA has invalid bundle metadata") }
        _ = try machOInfo(at: source + "/" + executable)
        let bundleRoot = URL(fileURLWithPath: source).resolvingSymlinksInPath().path + "/"
        if let entries = fm.enumerator(at: URL(fileURLWithPath: source), includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for case let item as URL in entries {
                if try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true,
                   !item.resolvingSymlinksInPath().path.hasPrefix(bundleRoot)
                { throw IcliError.failed("IPA bundle contains a symlink outside the app") }
            }
        }
        return StagedIPA(stage: stage, app: source, bundleID: bundleID, executable: executable)
    } catch { try? fm.removeItem(atPath: stage); throw error }
}

func installIPA(_ path: String) throws -> [String: Any] {
    try ensure(geteuid() == 0, "IPA installation requires root; run sudo icli app install <file.ipa>")
    let fm = FileManager.default, staged = try stageIPA(path)
    var keepStage = false // kept when an upgraded app's previous copy cannot be moved back
    defer { if !keepStage { try? fm.removeItem(atPath: staged.stage) } }
    let (stage, source, bundleID, executable) = (staged.stage, staged.app, staged.bundleID, staged.executable)
    let target = try managedAppPath(bundleID), receipt = managedReceipt(bundleID), hasReceipt = fm.fileExists(atPath: receipt)
    try ensure((try? appInfo(bundleID)) == nil || hasReceipt, "an app with this identifier is already installed outside icli")
    let upgrading = fm.fileExists(atPath: target)
    try ensure(!upgrading || hasReceipt, "installation path already exists without an icli receipt")
    if upgrading { _ = try killApp(bundleID, force: true) }
    for file in [receipt, target] { try fm.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true) }
    let backup = stage + "/previous.app"
    if upgrading { try fm.moveItem(atPath: target, toPath: backup) }
    do {
        try fm.moveItem(atPath: source, toPath: target)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target + "/" + executable)
        _ = try registerApp(target)
        try JSONSerialization.data(withJSONObject: ["bundle_id": bundleID, "path": target]).write(to: URL(fileURLWithPath: receipt), options: .atomic)
    } catch {
        _ = icli_unregister_app(target); try? fm.removeItem(atPath: target)
        if upgrading {
            do { try fm.moveItem(atPath: backup, toPath: target); _ = try? registerApp(target) }
            catch let restoreError {
                keepStage = true
                throw IcliError.failed("\(error); the previous app could not be restored (\(restoreError)) and is kept at \(backup)")
            }
        }
        throw error
    }
    return ["installed": bundleID, "bundle_path": target, "method": "bootstrap_app_registration", "upgraded": upgrading]
}

func uninstallManagedApp(_ bundleID: String) throws -> [String: Any]? {
    let target = try managedAppPath(bundleID), receipt = managedReceipt(bundleID), fm = FileManager.default
    guard fm.fileExists(atPath: receipt) else { return nil }
    try ensure(geteuid() == 0, "removing an icli-installed IPA requires root")
    guard let data = fm.contents(atPath: receipt), let record = try JSONSerialization.jsonObject(with: data) as? [String: String],
          record["path"] == target, record["bundle_id"] == bundleID else { throw IcliError.failed("invalid installation receipt") }
    _ = try killApp(bundleID, force: true); _ = try unregisterApp(target, force: true)
    try fm.removeItem(atPath: target); try fm.removeItem(atPath: receipt)
    return ["uninstalled": bundleID, "method": "bootstrap_app_registration"]
}

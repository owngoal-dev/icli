import Darwin
import Foundation
import IcliPrivate
import IcliSystem

// In-process Debian package operations (libarchive + dpkg DB). Maintainer scripts are recorded, never run.
private var fm: FileManager { .default }
private let maintainerScripts = ["preinst", "postinst", "prerm", "postrm"]
private var installPrefix: String { let r = JailbreakRoot.current; return r.layout == .roothide ? r.jbroot : "" }

private func validPackageName(_ name: String) throws {
    try ensure(name.range(of: "^[a-z0-9][a-z0-9+.-]+$", options: .regularExpression) != nil, "invalid package identifier")
}

private func readDebJSON(_ path: String, to dest: String? = nil, stripTexts: Bool = false) throws -> [String: Any] {
    try ensure(fm.fileExists(atPath: path), "package file not found: \(path)")
    if let dest {
        try ensure(((try? fm.contentsOfDirectory(atPath: dest)) ?? []).isEmpty, "destination must be empty or absent: \(dest)")
        try fm.createDirectory(atPath: dest, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    }
    var result = try bridgeJSON(icli_deb_read_json(path, dest), "package response")
    if stripTexts { result.removeValue(forKey: "control_texts") }
    return result
}

private func compareVersions(_ left: String, _ right: String) -> Int32? {
    var cmp: Int32 = 0
    return icli_compare_debian_versions(left, right, &cmp) != 0 ? cmp : nil
}

public func readDeb(_ path: String) throws -> [String: Any] { try readDebJSON(path, stripTexts: true) }

public func extractDeb(_ path: String, to destination: String) throws -> [String: Any] {
    try readDebJSON(path, to: destination, stripTexts: true)
}

public func compareDebianVersions(_ left: String, _ right: String) throws -> [String: Any] {
    guard let cmp = compareVersions(left, right) else { throw IcliError.failed("invalid Debian version string") }
    return ["left": left, "right": right, "comparison": Int(cmp), "relation": cmp < 0 ? "lt" : cmp > 0 ? "gt" : "eq"]
}

// MARK: dpkg database

/// Keeps raw text verbatim so untouched stanzas are rewritten byte for byte.
private struct Stanza {
    var raw: String, fields: [String: String] = [:], order: [String] = []
    var package: String? { fields["Package"] }
    var installed: Bool { (fields["Status"] ?? "").hasSuffix(" installed") }

    init(raw: String) {
        self.raw = raw
        var current: String?
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let current { fields[current, default: ""] += "\n" + line.dropFirst() }
            } else if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon])
                fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                order.append(key)
                current = key
            }
        }
    }

    static let preferredOrder = [
        "Package", "Status", "Priority", "Section", "Installed-Size", "Maintainer", "Architecture", "Multi-Arch",
        "Source", "Version", "Replaces", "Provides", "Depends", "Pre-Depends", "Recommends", "Suggests", "Breaks",
        "Conflicts", "Conffiles", "Description",
    ]

    static func compose(_ fields: [String: String], order: [String]) -> Stanza {
        var keys = preferredOrder.filter { fields[$0] != nil }
        for k in order + fields.keys.sorted() where fields[k] != nil && !keys.contains(k) { keys.append(k) }
        return Stanza(raw: keys.map { "\($0): " + fields[$0]!.replacingOccurrences(of: "\n", with: "\n ") }.joined(separator: "\n"))
    }
}

// POSIX fcntl record locks are per-process, so serialize same-process transactions here.
private let dpkgTransaction = NSLock()

private struct DpkgDatabase {
    let directory: String
    var stanzas: [Stanza] = []
    private var lock: Int32 = -1

    init(locking: Bool = false) throws {
        let root = JailbreakRoot.current
        let linked = root.jbrootPath("/var/lib/dpkg"), admin = root.jbrootPath("/Library/dpkg")
        // Procursus uses Library/dpkg directly when the var/lib/dpkg symlink is absent.
        directory = !fm.fileExists(atPath: linked) && fm.fileExists(atPath: admin) ? admin : linked
        if locking { try acquireLock() }
        let path = directory + "/status"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { releaseLock(); throw IcliError.missing(path) }
        stanzas = text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }.map(Stanza.init(raw:))
    }

    func stanza(_ name: String) -> Stanza? { stanzas.first { $0.package == name } }
    func infoPath(_ name: String, _ suffix: String) -> String { "\(directory)/info/\(name).\(suffix)" }
    func readInfo(_ name: String, _ suffix: String) -> String { (try? String(contentsOfFile: infoPath(name, suffix), encoding: .utf8)) ?? "" }
    func fileList(_ name: String) -> [String] { readInfo(name, "list").split(separator: "\n").map(String.init) }

    func writeList(_ name: String, _ lines: [String]) throws {
        try (lines.joined(separator: "\n") + "\n").write(toFile: infoPath(name, "list"), atomically: true, encoding: .utf8)
    }

    mutating func setStanza(_ name: String, _ stanza: Stanza) {
        if let i = stanzas.firstIndex(where: { $0.package == name }) { stanzas[i] = stanza } else { stanzas.append(stanza) }
    }

    func installedVersions() -> [String: [String]] {
        var versions: [String: [String]] = [:]
        for s in stanzas where s.installed {
            if let name = s.package { versions[name, default: []].append(s.fields["Version"] ?? "") }
            for provided in (s.fields["Provides"] ?? "").split(separator: ",") {
                let (name, constraint) = parseRelation(provided)
                versions[name, default: []].append(constraint?.version ?? "")
            }
        }
        return versions
    }

    private func unlockFail(_ message: String, fd: Int32 = -1) throws -> Never {
        if fd >= 0 { close(fd) }
        dpkgTransaction.unlock()
        throw IcliError.failed(message)
    }

    private mutating func acquireLock() throws {
        try ensure(geteuid() == 0, "package installation requires root")
        dpkgTransaction.lock()
        let fd = open(directory + "/lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o640)
        guard fd >= 0 else { let err = errno; try unlockFail("cannot open dpkg lock: \(errnoMessage(err))") }
        var req = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fcntl(fd, F_SETLK, &req) == 0 else { try unlockFail("dpkg database is locked by another process", fd: fd) }
        lock = fd
    }

    mutating func releaseLock() {
        guard lock >= 0 else { return }
        close(lock); lock = -1; dpkgTransaction.unlock()
    }

    func save() throws {
        let path = directory + "/status", temp = path + ".icli-\(UUID().uuidString)"
        do { try (stanzas.map(\.raw).joined(separator: "\n\n") + "\n\n").write(toFile: temp, atomically: false, encoding: .utf8) }
        catch { unlink(temp); throw error }
        try? fm.removeItem(atPath: directory + "/status-old")
        try? fm.copyItem(atPath: path, toPath: directory + "/status-old")
        guard rename(temp, path) == 0 else {
            let message = errnoMessage(errno); unlink(temp)
            throw IcliError.failed("could not replace dpkg status: \(message)")
        }
    }
}

private func matches(_ installed: String, _ op: String, _ version: String) -> Bool {
    guard let c = compareVersions(installed, version) else { return false }
    return (op == "<<" && c < 0) || (op == "<=" && c <= 0) || (op == "=" && c == 0) || (op == ">=" && c >= 0) || (op == ">>" && c > 0)
}

private func parseRelation(_ text: Substring) -> (String, (op: String, version: String)?) {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard let open = trimmed.firstIndex(of: "("), let close = trimmed.lastIndex(of: ")"), open < close else {
        return (trimmed.split(separator: ":").first.map(String.init) ?? trimmed, nil)
    }
    let name = trimmed[..<open].trimmingCharacters(in: .whitespaces)
    let parts = trimmed[trimmed.index(after: open) ..< close].split(separator: " ", omittingEmptySubsequences: true)
    return (name, parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil)
}

private func unmetDependencies(_ control: [String: String], _ db: DpkgDatabase) -> [String] {
    let installed = db.installedVersions()
    return ["Pre-Depends", "Depends"].flatMap { (control[$0] ?? "").split(separator: ",") }.compactMap { group in
        let ok = group.split(separator: "|").map(parseRelation).contains { name, c in
            (installed[name] ?? []).contains { v in c.map { matches(v, $0.op, $0.version) } ?? true }
        }
        return ok ? nil : group.trimmingCharacters(in: .whitespaces)
    }
}

private func conffileList(_ text: String) -> [String] {
    text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}

private func appBundles(in paths: [String]) -> [String] {
    let prefix = installPrefix
    return paths.filter { $0.hasSuffix(".app") }.map { prefix + $0 }
}

// Keep non-empty dirs and symlinks resolving to dirs (e.g. /var on iOS), matching dpkg.
private func deletePaths<S: Sequence>(_ paths: S) -> (removed: [String], failed: [String]) where S.Element == String {
    let prefix = installPrefix
    var removed: [String] = [], failed: [String] = []
    for path in paths.sorted(by: { $0.count > $1.count }) where path != "/." {
        let full = prefix + path
        var info = stat(), resolved = stat()
        guard lstat(full, &info) == 0 else { continue }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFDIR { if rmdir(full) == 0 { removed.append(path) } }
        else if kind == S_IFLNK, stat(full, &resolved) == 0, (resolved.st_mode & S_IFMT) == S_IFDIR { continue }
        else if unlink(full) == 0 { removed.append(path) }
        else { failed.append(path) }
    }
    return (removed, failed)
}

public func listPackages(filter: String?) throws -> [String: Any] {
    let rows: [[String: Any]] = try DpkgDatabase().stanzas.compactMap { s in
        guard s.installed else { return nil }
        let pkg = s.package ?? "", name = s.fields["Name"] ?? ""
        if let filter, !pkg.localizedCaseInsensitiveContains(filter), !name.localizedCaseInsensitiveContains(filter) { return nil }
        return [
            "package": pkg, "name": name, "version": s.fields["Version"] ?? "",
            "architecture": s.fields["Architecture"] ?? "", "section": s.fields["Section"] ?? "", "status": s.fields["Status"] ?? "",
        ]
    }
    return ["packages": rows, "count": rows.count]
}

public func packageStatus(_ name: String) throws -> [String: Any] {
    try validPackageName(name)
    let db = try DpkgDatabase()
    guard let s = db.stanza(name) else { return ["package": name, "known": false, "installed": false] }
    return [
        "package": name, "known": true, "installed": s.installed, "status": s.fields["Status"] ?? "",
        "version": s.fields["Version"] ?? "", "architecture": s.fields["Architecture"] ?? "",
        "fields": s.fields, "files": db.fileList(name),
    ]
}

public func installDebFile(_ path: String, ignoreDependencies: Bool = false) throws -> [String: Any] {
    let metadata = try readDebJSON(path)
    let control = metadata["control"] as? [String: String] ?? [:], arch = control["Architecture"] ?? ""
    var texts = metadata["control_texts"] as? [String: String] ?? [:]
    guard let name = control["Package"], let version = control["Version"] else { throw IcliError.failed("deb control lacks Package or Version") }
    try validPackageName(name)
    guard let layout = JailbreakRoot.current.layout else { throw IcliError.failed("no jailbreak bootstrap detected") }
    let allowed: [JailbreakRoot.Layout: String] = [.rootless: "iphoneos-arm64", .roothide: "iphoneos-arm64e", .rootful: "iphoneos-arm"]
    try ensure(arch == "all" || arch == allowed[layout], "package architecture \(arch) does not match the \(layout.rawValue) bootstrap")
    var db = try DpkgDatabase(locking: true); defer { db.releaseLock() }
    let unmet = unmetDependencies(control, db)
    if !unmet.isEmpty, !ignoreDependencies {
        throw IcliError.commandFailed([
            "package": name, "error": "unmet_dependencies",
            "message": "dependencies not installed: " + unmet.joined(separator: ", "), "unmet": unmet,
        ])
    }
    let prefix = installPrefix, previous = db.stanza(name)
    let previousVersion = previous?.installed == true ? previous?.fields["Version"] : nil
    let previousFiles = db.fileList(name), conffiles = conffileList(texts["conffiles"] ?? "")
    var keepPtrs = conffiles.filter { fm.fileExists(atPath: prefix + $0) }.map { UnsafePointer<CChar>(strdup($0)) }
    defer { keepPtrs.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
    let unpacked = try bridgeJSON(
        keepPtrs.withUnsafeMutableBufferPointer { icli_deb_unpack_json(path, prefix, $0.baseAddress, Int32($0.count)) },
        "package response"
    )
    let installed = unpacked["installed"] as? [String] ?? []
    let removedStale = deletePaths(Set(previousFiles).subtracting(installed)).removed
    try fm.createDirectory(atPath: db.directory + "/info", withIntermediateDirectories: true)
    try db.writeList(name, installed)
    if texts["md5sums"] == nil {
        texts["md5sums"] = installed.compactMap { item -> String? in
            var info = stat(); let full = prefix + item
            guard item != "/.", !conffiles.contains(item), lstat(full, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, let digest = takeCString(icli_file_md5(full)) else { return nil }
            return "\(digest)  \(item.dropFirst())"
        }.joined(separator: "\n") + "\n"
    }
    var scripts: [String] = []
    for (file, text) in texts where file != "control" {
        let target = db.infoPath(name, file), isScript = maintainerScripts.contains(file)
        try text.write(toFile: target, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: isScript ? 0o755 : 0o644], ofItemAtPath: target)
        if isScript { scripts.append(file) }
    }
    for file in maintainerScripts + ["conffiles", "md5sums", "triggers", "shlibs", "symbols"] where texts[file] == nil {
        try? fm.removeItem(atPath: db.infoPath(name, file))
    }
    var fields = control; fields["Status"] = "install ok installed"
    if !conffiles.isEmpty {
        fields["Conffiles"] = "\n" + conffiles.map { "\($0) \(takeCString(icli_file_md5(prefix + $0)) ?? "newconffile")" }.joined(separator: "\n")
    }
    db.setStanza(name, Stanza.compose(fields, order: (metadata["control_order"] as? [String]) ?? Array(control.keys)))
    try db.save()
    var registered: [String] = [], registrationFailed: [String] = []
    for bundle in appBundles(in: installed) {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: bundle + "/Info.plist"), fm.fileExists(atPath: bundle, isDirectory: &isDir), isDir.boolValue else { continue }
        if (try? registerApp(bundle)) != nil { registered.append(bundle) } else { registrationFailed.append(bundle) }
    }
    let verification = try packageStatus(name)
    try ensure(
        verification["installed"] as? Bool == true && verification["version"] as? String == version,
        "status database does not show \(name) \(version) installed after the transaction"
    )
    let result = previousVersion.flatMap { compareVersions($0, version) }
        .map { $0 == 0 ? "reinstalled" : $0 < 0 ? "upgraded" : "downgraded" } ?? "installed"
    var payload: [String: Any] = [
        "package": name, "version": version, "architecture": arch, "path": path, "result": result,
        "previous_version": previousVersion ?? "", "status": verification["status"] ?? "", "files": installed.count,
        "kept_conffiles": unpacked["kept"] ?? [], "removed_stale_files": removedStale,
        "scripts_not_run": scripts.sorted(), "registered_apps": registered, "unmet_dependencies": unmet,
        "completion": scripts.isEmpty && registrationFailed.isEmpty ? "complete" : "partial",
    ]
    if !registrationFailed.isEmpty { payload["registration_failed"] = registrationFailed }
    return payload
}

public func removeDeb(_ name: String, purge: Bool = false) throws -> [String: Any] {
    try validPackageName(name)
    let notInstalled: [String: Any] = ["package": name, "removed": false, "message": "package is not installed"]
    guard let current = try DpkgDatabase().stanza(name), current.installed || purge else { return notInstalled }
    var db = try DpkgDatabase(locking: true); defer { db.releaseLock() }
    guard let stanza = db.stanza(name), stanza.installed || purge else { return notInstalled }
    let files = db.fileList(name), conffiles = purge ? [] : conffileList(db.readInfo(name, "conffiles"))
    let scripts = ["prerm", "postrm"].filter { fm.fileExists(atPath: db.infoPath(name, $0)) }
    let unregistered = appBundles(in: files).filter { (try? appRegistration($0))?["registered"] as? Bool == true && icli_unregister_app($0) }
    let (removed, failed) = deletePaths(files.filter { !conffiles.contains($0) })
    if !failed.isEmpty {
        throw IcliError.commandFailed(["package": name, "error": "remove_failed", "message": "could not delete \(failed.count) file(s)", "failed": failed])
    }
    let infoDir = db.directory + "/info/", keepInfo: Set<String> = conffiles.isEmpty ? [] : ["list", "conffiles", "postrm", "md5sums"]
    for file in (try? fm.contentsOfDirectory(atPath: infoDir)) ?? []
        where file.hasPrefix(name + ".") && !keepInfo.contains(String(file.dropFirst(name.count + 1)))
    { try? fm.removeItem(atPath: infoDir + file) }
    if conffiles.isEmpty {
        db.stanzas.removeAll { $0.package == name }
    } else {
        try db.writeList(name, conffiles)
        var fields = stanza.fields; fields["Status"] = "deinstall ok config-files"
        db.setStanza(name, Stanza.compose(fields, order: stanza.order))
    }
    try db.save()
    let after = try packageStatus(name)
    try ensure(after["installed"] as? Bool == false, "status database still shows \(name) installed")
    return [
        "package": name, "removed": true, "previous_version": stanza.fields["Version"] ?? "",
        "status": after["status"] ?? "not-installed", "files_removed": removed.count,
        "kept_conffiles": conffiles, "unregistered_apps": unregistered,
        "scripts_not_run": scripts, "completion": scripts.isEmpty ? "complete" : "partial",
    ]
}

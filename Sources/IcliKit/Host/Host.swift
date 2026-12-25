import Foundation
import IcliPrivate
import IcliSystem
import Security

private var fm: FileManager { .default }
private var aptSourcesDir: String { JailbreakRoot.current.jbrootPath("/etc/apt/sources.list.d") }

public func listRepos() throws -> [String: Any] {
    let dir = aptSourcesDir
    return ["repos": ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).compactMap { try? String(contentsOfFile: dir + "/" + $0, encoding: .utf8) }]
}

public func addRepo(_ url: String) throws -> [String: Any] {
    guard let parsed = URL(string: url), ["https", "http"].contains(parsed.scheme), parsed.host != nil,
          !url.contains(where: \.isWhitespace), parsed.user == nil, parsed.password == nil
    else { throw IcliError.failed("Provide an HTTP or HTTPS repository URL without credentials or whitespace.") }
    let dir = aptSourcesDir, file = dir + "/icli.list", line = "deb \(url) ./"
    try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let existing = fm.fileExists(atPath: file) ? try String(contentsOfFile: file, encoding: .utf8) : ""
    if existing.split(separator: "\n").contains(Substring(line)) { return ["added": false, "url": url] }
    let sep = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
    try (existing + sep + line + "\n").write(toFile: file, atomically: true, encoding: .utf8)
    return ["added": true, "url": url]
}

public func crashLogs(bundleID: String?) throws -> [String: Any] {
    let dirs = ["CrashReporter", "DiagnosticReports", "CrashReporter/Retired"].map { "/var/mobile/Library/Logs/" + $0 }
    let appName = bundleID.flatMap { try? appInfo($0)["executable"] as? String }.map { ($0 as NSString).lastPathComponent }
    let needles = [bundleID, appName].compactMap(\.self)
    var files: [(String, Date)] = []
    for dir in dirs {
        // A report that is still being written has a name that begins with a dot, and gets another one.
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where !name.hasPrefix(".") && (name.hasSuffix(".ips") || name.hasSuffix(".crash")) {
            if bundleID != nil, !needles.contains(where: { name.localizedCaseInsensitiveContains($0) }) { continue }
            let path = dir + "/" + name
            files.append((path, (try? fm.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast))
        }
    }
    return ["crashes": files.sorted { $0.1 > $1.1 }.map(\.0), "count": files.count]
}

public let crashReadLimit: ClosedRange<Int> = 1 ... 64 * 1024 * 1024

public func readCrashLog(_ path: String, maxBytes: Int? = nil) throws -> [String: Any] {
    try ensure(maxBytes.map(crashReadLimit.contains) ?? true, "max-bytes must be 1–67108864")
    let prefix: FilePrefix
    do { prefix = try FilePrefix.read(path, limit: maxBytes) }
    catch let error as FilePrefixError { throw IcliError.failed("crash report: \(error.message)") }
    let data = prefix.truncated ? FilePrefix.utf8Prefix(prefix.data) : prefix.data
    guard let text = String(data: data, encoding: .utf8) else { throw IcliError.failed("crash report is not UTF-8 text") }
    return ["path": path, "content": text, "size": prefix.size, "bytes": data.count, "encoding": "utf8", "truncated": prefix.truncated]
}

public func dumpKeychain() throws -> [String: Any] {
    try listKeychain(className: nil, service: nil, account: nil, server: nil, group: nil, includeData: false)
}

public func listKeychain(
    className: String?, service: String?, account: String?, server: String?, group: String?, includeData: Bool) throws -> [String: Any] {
    var items: [[String: Any]] = []
    let classes = className.map { n in allKeychainClasses.filter { $0.name == n || $0.alias == n } } ?? allKeychainClasses
    for entry in classes {
        var query = try keychainQuery(entry.name, service, account, server, group)
        query[kSecMatchLimit as String] = kSecMatchLimitAll; query[kSecReturnAttributes as String] = true
        let withData = includeData && entry.passwords
        if withData { query[kSecReturnData as String] = true }
        var result: CFTypeRef?
        var status = SecItemCopyMatching(query as CFDictionary, &result)
        if status != errSecSuccess, withData {
            query.removeValue(forKey: kSecReturnData as String); result = nil
            status = SecItemCopyMatching(query as CFDictionary, &result)
        }
        if status == errSecItemNotFound { continue }
        try throwIfKeychain(status, "query")
        items += (result as? [[String: Any]] ?? []).map { encodeKeychainItem($0, entry.name, includeData: withData) }
    }
    return ["items": items, "count": items.count]
}

public func getKeychain(
    className: String, service: String?, account: String?, server: String?, group: String?) throws -> [String: Any] {
    let listed = try listKeychain(className: className, service: service, account: account, server: server, group: group, includeData: true)
    try ensure(!appDicts(listed, "items").isEmpty, "keychain item not found")
    return listed
}

public func addKeychain(
    className: String, service: String?, account: String, server: String?, label: String?, group: String?, data: String) throws -> [String: Any] {
    var item = try keychainQuery(className, service, account, server, group, label)
    item[kSecAttrAccount as String] = account; item[kSecValueData as String] = Data(data.utf8)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    item[kSecReturnAttributes as String] = true; item[kSecReturnPersistentRef as String] = true
    var result: CFTypeRef?
    try throwIfKeychain(SecItemAdd(item as CFDictionary, &result), "add")
    guard let result else { throw IcliError.failed("keychain add did not persist") }
    guard let dict = result as? [String: Any] else {
        return ["ok": true, "class": className, "account": account, "service": service ?? "", "data": data]
    }
    var encoded = encodeKeychainItem(dict, className, includeData: true)
    encoded["ok"] = true; encoded["data"] = data
    return encoded
}

public func updateKeychain(
    className: String, service: String?, account: String, server: String?, group: String?, data: String) throws -> [String: Any] {
    let query = try keychainQuery(className, service, account, server, group)
    try throwIfKeychain(SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(data.utf8)] as CFDictionary), "update")
    return try getKeychain(className: className, service: service, account: account, server: server, group: group)
}

public func deleteKeychain(
    className: String, service: String?, account: String?, server: String?, group: String?) throws -> [String: Any] {
    let status = try SecItemDelete(keychainQuery(className, service, account, server, group) as CFDictionary)
    if status == errSecItemNotFound { return ["deleted": false, "message": "keychain item not found"] }
    try throwIfKeychain(status, "delete")
    return ["deleted": true]
}

private var allKeychainClasses: [(name: String, alias: String?, secClass: CFString, passwords: Bool)] {[
    ("generic_password", "generic", kSecClassGenericPassword, true),
    ("internet_password", "internet", kSecClassInternetPassword, true),
    ("certificate", nil, kSecClassCertificate, false),
    ("key", nil, kSecClassKey, false),
    ("identity", nil, kSecClassIdentity, false),
]}

private func keychainQuery(
    _ className: String, _ service: String?, _ account: String?, _ server: String?, _ group: String?, _ label: String? = nil
) throws -> [String: Any] {
    guard let entry = allKeychainClasses.first(where: { $0.name == className || $0.alias == className }) else {
        throw IcliError.failed("unknown keychain class: \(className)")
    }
    var query: [String: Any] = [kSecClass as String: entry.secClass]
    for (key, value) in [
        (kSecAttrService, service), (kSecAttrAccount, account),
        (kSecAttrServer, server), (kSecAttrAccessGroup, group), (kSecAttrLabel, label),
    ] { if let value, !value.isEmpty { query[key as String] = value } }
    return query
}

private func encodeKeychainItem(_ item: [String: Any], _ className: String, includeData: Bool) -> [String: Any] {
    var copy: [String: Any] = ["class": className, "source": "security"]
    for (attr, out) in [
        (kSecAttrAccount, "account"), (kSecAttrService, "service"),
        (kSecAttrLabel, "label"), (kSecAttrServer, "server"), (kSecAttrAccessGroup, "group"),
    ] { if let value = item[attr as String] { copy[out] = "\(value)" } }
    if includeData, let data = item[kSecValueData as String] as? Data {
        copy["data"] = String(data: data, encoding: .utf8) ?? data.base64EncodedString()
    }
    return copy
}

private func throwIfKeychain(_ status: OSStatus, _ action: String) throws {
    guard status != errSecSuccess else { return }
    switch status {
    case errSecItemNotFound: throw IcliError.failed("keychain item not found")
    case errSecDuplicateItem: throw IcliError.failed("keychain item already exists")
    case errSecInteractionNotAllowed: throw IcliError.failed("keychain unavailable while device is locked")
    default: throw IcliError.failed("keychain \(action) status \(status)")
    }
}

public func sslKillswitchStatus() -> [String: Any] {
    let root = JailbreakRoot.current
    let paths = ["/Library/MobileSubstrate/DynamicLibraries", "/usr/lib/TweakInject"].map { root.jbrootPath("\($0)/SSLKillSwitch2.dylib") }
    return ["present": paths.contains(where: fm.fileExists)]
}

public func capturePackets(
    seconds: TimeInterval, interface: String = "en0", filter: String? = nil, output: String? = nil) throws -> [String: Any] {
    try ensure(seconds.isFinite && (1 ... 60).contains(seconds), "Capture duration must be between 1 and 60 seconds.")
    let valid = !interface.isEmpty && interface.utf8.count <= 15 && interface.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    try ensure(valid, "Provide a network interface name.")
    let out = output ?? JailbreakRoot.current.scratchDirectory() + "/icli-\(UUID().uuidString).pcap"
    var payload: [String: Any]
    do { payload = try bridgeJSON(icli_capture_packets_json(interface, filter, seconds, out), "capture response") }
    catch { try? fm.removeItem(atPath: out); throw error }
    payload["seconds"] = seconds
    payload["file_bytes"] = (try? fm.attributesOfItem(atPath: out)[.size] as? Int) ?? 0
    return payload
}

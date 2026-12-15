import Foundation
import IcliSystem

private var fm: FileManager { .default }

public func listDirectory(_ path: String) throws -> [String: Any] {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey, .contentModificationDateKey]
    let items = try fm.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: Array(keys)), iso = ISO8601DateFormatter()
    let entries: [[String: Any]] = items.sorted { $0.lastPathComponent < $1.lastPathComponent }.map { item in
        let v = try? item.resourceValues(forKeys: keys)
        return [
            "name": item.lastPathComponent, "path": item.path, "is_directory": v?.isDirectory ?? false,
            "size": v?.fileSize ?? 0, "is_symlink": v?.isSymbolicLink ?? false, "modified": v?.contentModificationDate.map(iso.string(from:)) ?? "",
        ]
    }
    return ["path": path, "entries": entries]
}

public func readFile(_ path: String, binary: Bool, limit: Int?, offset: Int? = nil) throws -> [String: Any] {
    let cap = limit ?? 512 * 1024, start = offset ?? 0
    try ensure((0 ... 64 * 1024 * 1024).contains(cap), "limit must be 0–67108864 bytes")
    try ensure(start >= 0, "offset must be 0 or greater")
    let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    let size = try handle.seekToEnd()
    try handle.seek(toOffset: min(UInt64(start), size))
    let data = try handle.read(upToCount: cap + 1) ?? Data()
    let truncated = data.count > cap, slice = truncated ? data.prefix(cap) : data
    let asBase64 = binary || (!slice.isEmpty && (slice.contains(0) || String(data: slice, encoding: .utf8) == nil))
    return [
        "path": path, "encoding": asBase64 ? "base64" : "utf8", "truncated": truncated, "size": size,
        "content": asBase64 ? Data(slice).base64EncodedString() : String(decoding: slice, as: UTF8.self),
    ]
}

public func writeFile(_ path: String, content: String, encoding: String) throws -> [String: Any] {
    let data: Data
    switch encoding {
    case "base64": guard let decoded = Data(base64Encoded: content) else { throw IcliError.failed("invalid base64") }; data = decoded
    case "utf8": data = Data(content.utf8)
    default: throw IcliError.failed("encoding must be utf8 or base64")
    }
    let url = URL(fileURLWithPath: path)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    return ["path": path, "bytes": data.count]
}

public func makeDirectory(_ path: String, mode: String?) throws -> [String: Any] {
    let existed = fm.fileExists(atPath: path)
    let attrs: [FileAttributeKey: Any] = try mode.map(parseMode).map { [.posixPermissions: $0] } ?? [:]
    try fm.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: attrs)
    if existed, !attrs.isEmpty { try fm.setAttributes(attrs, ofItemAtPath: path) }
    return ["path": path, "created": !existed]
}

public func removePath(_ path: String, recursive: Bool, force: Bool) throws -> [String: Any] {
    try requireForce(force, "remove \(path)")
    let std = (path as NSString).standardizingPath
    try ensure(std.count > 1 && !["/var", "/var/jb", "/private/var", JailbreakRoot.current.jbroot].contains(std), "refusing to remove \(std)")
    var info = stat()
    guard lstat(path, &info) == 0 else { return ["path": path, "removed": false, "message": "path does not exist"] }
    let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
    if isDirectory, !recursive {
        guard rmdir(path) == 0 else { throw IcliError.failed("directory not empty or not removable; pass --recursive: \(errnoMessage())") }
    } else { try fm.removeItem(atPath: path) }
    return ["path": path, "removed": true, "type": isDirectory ? "directory" : "file"]
}

public func createSymlink(target: String, link: String, replace: Bool) throws -> [String: Any] {
    var info = stat()
    if lstat(link, &info) == 0 {
        try ensure(replace && (info.st_mode & S_IFMT) == S_IFLNK, "link path exists; pass --replace to replace an existing symlink: \(link)")
        try fm.removeItem(atPath: link)
    }
    try fm.createSymbolicLink(atPath: link, withDestinationPath: target)
    return ["link": link, "target": target, "resolved": (try? fm.destinationOfSymbolicLink(atPath: link)) ?? ""]
}

public func changeMode(_ path: String, mode: String) throws -> [String: Any] {
    let value = try parseMode(mode)
    guard chmod(path, mode_t(value)) == 0 else { throw IcliError.failed("chmod \(path): \(errnoMessage())") }
    return ["path": path, "mode": String(value, radix: 8)]
}

public func changeOwner(_ path: String, owner: String) throws -> [String: Any] {
    let parts = owner.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    try ensure(parts.count == 2, "owner must be uid:gid")
    func resolve(_ text: String, group: Bool) throws -> UInt32 {
        if let id = UInt32(text) ?? (group ? getgrnam(text)?.pointee.gr_gid : getpwnam(text)?.pointee.pw_uid) { return id }
        throw IcliError.failed("unknown \(group ? "group" : "user"): \(text)")
    }
    let uid = try resolve(parts[0], group: false), gid = try resolve(parts[1], group: true)
    guard lchown(path, uid, gid) == 0 else { throw IcliError.failed("chown \(path): \(errnoMessage())") }
    return ["path": path, "uid": uid, "gid": gid]
}

public func copyPath(_ source: String, to destination: String) throws -> [String: Any] { try transferPath(source, destination, move: false) }
public func movePath(_ source: String, to destination: String) throws -> [String: Any] { try transferPath(source, destination, move: true) }
private func transferPath(_ source: String, _ destination: String, move: Bool) throws -> [String: Any] {
    try ensure(!fm.fileExists(atPath: destination), "destination exists: \(destination)")
    if move { try fm.moveItem(atPath: source, toPath: destination) } else { try fm.copyItem(atPath: source, toPath: destination) }
    return ["source": source, "destination": destination]
}

public func setPlistValue(_ path: String, key: String, json: String?) throws -> [String: Any] {
    var format: PropertyListSerialization.PropertyListFormat = .xml
    guard var plist = try loadPlist(path, format: &format) as? [String: Any] else { throw IcliError.failed("plist root is not a dictionary") }
    let previous = plist[key]
    if let json {
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: [.fragmentsAllowed]) else { throw IcliError.failed("value must be JSON") }
        plist[key] = value
    } else { plist.removeValue(forKey: key) }
    let output = try PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0)
    var info = stat(); let existed = stat(path, &info) == 0
    try output.write(to: URL(fileURLWithPath: path), options: .atomic)
    if existed { chmod(path, info.st_mode & 0o7777); if geteuid() == 0 { chown(path, info.st_uid, info.st_gid) } }
    return [
        "path": path, "key": key, "value": plist[key].map(jsonSafe) ?? NSNull(),
        "previous": previous.map(jsonSafe) ?? NSNull(), "format": format == .binary ? "binary" : "xml",
    ]
}

public func findFiles(root: String, pattern: String) throws -> [String: Any] {
    let enumerator = fm.enumerator(atPath: root), pred = pattern.lowercased()
    var matches: [String] = []
    while let rel = enumerator?.nextObject() as? String {
        if rel.lowercased().contains(pred) { matches.append((root as NSString).appendingPathComponent(rel)) }
        if matches.count >= 500 { break }
    }
    return ["root": root, "pattern": pattern, "matches": matches]
}

public func readPlist(_ path: String) throws -> [String: Any] { ["path": path, "plist": jsonSafe(try loadPlist(path))] }
private func loadPlist(_ path: String, format: UnsafeMutablePointer<PropertyListSerialization.PropertyListFormat>? = nil) throws -> Any {
    try PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: path)), options: [], format: format)
}
private func parseMode(_ text: String) throws -> Int {
    guard let value = Int(text, radix: 8), (0 ... 0o7777).contains(value) else { throw IcliError.failed("mode must be octal, e.g. 755") }
    return value
}

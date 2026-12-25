import Darwin
import Foundation
import IcliSystem

private let mobile: [FileAttributeKey: Any] = [.ownerAccountID: 501, .groupOwnerAccountID: 501]

/// The folder that the Files app shows as On My iPhone or On My iPad. It lies
/// in an app group's container, whose name differs on every device.
public func filesAppStorage() throws -> String {
    #if os(tvOS)
    throw IcliError.unavailable("tvOS has no Files app.")
    #else
    let groups = "/var/mobile/Containers/Shared/AppGroup"
    for name in (try? FileManager.default.contentsOfDirectory(atPath: groups)) ?? [] {
        let metadata = NSDictionary(contentsOfFile: "\(groups)/\(name)/.com.apple.mobile_container_manager.metadata.plist")
        if metadata?["MCMMetadataIdentifier"] as? String == "group.com.apple.FileProvider.LocalStorage" {
            return "\(groups)/\(name)/File Provider Storage"
        }
    }
    throw IcliError.unavailable("the Files app has no storage on this device yet; open Files once and try again")
    #endif
}

/// Copies a file to where the Files app shows it, in `folder` of On My iPhone
/// when one is named. A name already taken is kept, and the copy gets " 2",
/// " 3", … before its extension.
///
/// Files lists an item at once only when it looks like the ones it creates:
/// owned by mobile, folders 755 and files 644, no extended attributes. So the
/// copy is made ready under a hidden name and then renamed.
///
/// Ported from vphone.
public func saveToFilesApp(_ source: String, name: String? = nil, folder: String? = nil) throws -> [String: Any] {
    let manager = FileManager.default, root = try filesAppStorage()
    let file = URL(fileURLWithPath: source).resolvingSymlinksInPath().path
    let name = name ?? (source as NSString).lastPathComponent
    try requireFileName(name, "name")
    try ensure(manager.attributesOfItem(atPath: file)[.type] as? FileAttributeType == .typeRegular, "not a regular file: \(source)")

    var directory = root
    if let folder { try requireFileName(folder, "folder"); directory += "/" + folder }
    for path in directory == root ? [root] : [root, directory] where !manager.fileExists(atPath: path) {
        try manager.createDirectory(atPath: path, withIntermediateDirectories: false, attributes: mobile.merging([.posixPermissions: 0o755]) { $1 })
    }

    let staged = "\(directory)/.\(UUID().uuidString)"
    var saved = false
    defer { if !saved { try? manager.removeItem(atPath: staged) } }
    try manager.copyItem(atPath: file, toPath: staged)
    try manager.setAttributes(mobile.merging([.posixPermissions: 0o644]) { $1 }, ofItemAtPath: staged)
    try removeExtendedAttributes(staged)

    let stem = (name as NSString).deletingPathExtension, suffix = (name as NSString).pathExtension
    for number in 1 ... 10000 {
        let candidate = number == 1 ? name : suffix.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(suffix)"
        let destination = directory + "/" + candidate
        if renamex_np(staged, destination, UInt32(RENAME_EXCL)) == 0 {
            saved = true
            return ["path": destination, "name": candidate, "folder": folder ?? ""]
        }
        try ensure(errno == EEXIST, "cannot save \(candidate): \(errnoMessage())")
    }
    throw IcliError.failed("too many files are named \(name)")
}

private func requireFileName(_ value: String, _ what: String) throws {
    try ensure(!value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\0"), "\(what) must be a single file name")
}

private func removeExtendedAttributes(_ path: String) throws {
    let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard size > 0 else { return }
    var names = [CChar](repeating: 0, count: size)
    let length = listxattr(path, &names, size, XATTR_NOFOLLOW)
    guard length > 0 else { return }
    for name in names.prefix(length).split(separator: 0) {
        let attribute = String(decoding: name.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        try ensure(removexattr(path, attribute, XATTR_NOFOLLOW) == 0 || errno == ENOATTR, "cannot remove \(attribute): \(errnoMessage())")
    }
}

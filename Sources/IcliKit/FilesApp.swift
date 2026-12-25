import Darwin
import Foundation
import IcliSystem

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
/// mobile owns these folders and the caller is usually root, so no link in them
/// is followed, and everything goes through descriptors of what was opened.
///
/// Ported from vphone.
public func saveToFilesApp(_ source: String, name: String? = nil, folder: String? = nil) throws -> [String: Any] {
    let root = try filesAppStorage(), name = name ?? (source as NSString).lastPathComponent
    try requireFileName(name, "name")
    if let folder { try requireFileName(folder, "folder") }

    let input = open(source, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    try ensure(input >= 0, "cannot open \(source): \(errnoMessage())")
    defer { close(input) }
    var info = stat()
    try ensure(fstat(input, &info) == 0 && info.st_mode & S_IFMT == S_IFREG, "not a regular file: \(source)")

    // /var is a link of the system's own; below it none is expected.
    let container = (root as NSString).deletingLastPathComponent
    let parent = open(container.hasPrefix("/var/") ? "/private" + container : container, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    try ensure(parent >= 0, "cannot open \(container): \(errnoMessage())")
    defer { close(parent) }
    let storage = try openFolder((root as NSString).lastPathComponent, in: parent)
    defer { close(storage) }
    let directory = try folder.map { try openFolder($0, in: storage) } ?? dup(storage)
    try ensure(directory >= 0, "cannot open the folder: \(errnoMessage())")
    defer { close(directory) }

    let staged = ".\(UUID().uuidString)", output = openat(directory, staged, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    try ensure(output >= 0, "cannot create a file: \(errnoMessage())")
    var saved = false
    defer { close(output); if !saved { unlinkat(directory, staged, 0) } }
    // The data alone: attributes of the source would keep Files from listing the copy.
    try ensure(fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0, "cannot copy \(source): \(errnoMessage())")
    try giveToMobile(output, mode: 0o644)

    let stem = (name as NSString).deletingPathExtension, suffix = (name as NSString).pathExtension
    for number in 1 ... 10000 {
        let candidate = number == 1 ? name : suffix.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(suffix)"
        if renameatx_np(directory, staged, directory, candidate, UInt32(RENAME_EXCL)) == 0 {
            saved = true
            return ["path": ([root] + (folder.map { [$0] } ?? []) + [candidate]).joined(separator: "/"), "name": candidate, "folder": folder ?? ""]
        }
        try ensure(errno == EEXIST, "cannot save \(candidate): \(errnoMessage())")
    }
    throw IcliError.failed("too many files are named \(name)")
}

/// Opens the folder `name` of `parent`, made when it is missing. The caller closes it.
private func openFolder(_ name: String, in parent: Int32) throws -> Int32 {
    func open() -> Int32 { openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
    var folder = open()
    if folder < 0, errno == ENOENT {
        let made = mkdirat(parent, name, 0o755) == 0
        try ensure(made || errno == EEXIST, "cannot create the folder \(name): \(errnoMessage())")
        folder = open()
        if made, folder >= 0 { do { try giveToMobile(folder, mode: 0o755) } catch { close(folder); throw error } }
    }
    try ensure(folder >= 0, "cannot open the folder \(name): \(errnoMessage())")
    return folder
}

private func giveToMobile(_ file: Int32, mode: mode_t) throws {
    try ensure(fchown(file, 501, 501) == 0 && fchmod(file, mode) == 0, "cannot hand the copy to mobile: \(errnoMessage())")
}

private func requireFileName(_ value: String, _ what: String) throws {
    try ensure(!value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\0"), "\(what) must be a single file name")
}

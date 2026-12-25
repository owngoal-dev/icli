import Darwin
import Foundation

// Standalone (no IcliPrivate/Internal): compiled directly by scripts/test-system-settings.sh.
// Ported from vphone's GuestSnapshotPolicy.swift (MIT).
/// Which APFS snapshots may be deleted, and what the kernel's answers mean.
///
/// A jailbreak that boots the live file system renames the system volume's
/// update snapshot to `orig-fs.disabled.rn-<hash>`. It is then an ordinary
/// snapshot that keeps the blocks of every file deleted since. Any other one
/// may be what the volume starts from, and without it the device may not boot.
enum SnapshotPolicy {
    static let deletablePrefix = "orig-fs.disabled.rn-"

    enum Selection: Equatable {
        case name(String), prefix(String)

        /// `name` alone, all that start with `prefix`, or with neither every deletable one.
        init(name: String?, prefix: String?) throws {
            func deletable(_ text: String) throws {
                guard text.hasPrefix(deletablePrefix) else { throw IcliError.failed("refusing to delete \(text): only \(deletablePrefix)* snapshots may be deleted") }
            }
            switch (name, prefix) {
            case (.some, .some): throw IcliError.failed("pass a name or a prefix, not both")
            case let (name?, nil):
                try deletable(name)
                guard name.count > deletablePrefix.count, !name.contains("/") else { throw IcliError.failed("not a snapshot name: \(name)") }
                self = .name(name)
            case let (nil, prefix?): try deletable(prefix); self = .prefix(prefix)
            case (nil, nil): self = .prefix(deletablePrefix)
            }
        }

        func matches(_ snapshot: String) -> Bool {
            switch self {
            case let .name(name): snapshot == name
            case let .prefix(prefix): snapshot.hasPrefix(prefix)
            }
        }
        /// A name that is not listed is tried all the same: the kernel knows best.
        func targets(in snapshots: [String]) -> [String] { if case let .name(name) = self { [name] } else { snapshots.filter(matches) } }
    }

    static func isMountPoint(_ path: String) -> Bool { path.hasPrefix("/") && !path.split(separator: "/").contains { $0 == "." || $0 == ".." } }

    enum Failure: String {
        case notPermitted = "not_permitted", busy, invalidRequest = "invalid_request", failed
        init(_ code: Int32) {
            switch code {
            case EPERM, EACCES: self = .notPermitted
            case EBUSY: self = .busy
            case EINVAL, ENOTSUP: self = .invalidRequest
            default: self = .failed
            }
        }
        var explanation: String {
            switch self {
            case .notPermitted: "This needs root and the com.apple.private.vfs.snapshot entitlement."
            case .busy: "The snapshot is mounted, or APFS is still merging an earlier deletion; try again later."
            case .invalidRequest: "The volume is not APFS, or the kernel does not let this snapshot go."
            case .failed: ""
            }
        }
    }
}

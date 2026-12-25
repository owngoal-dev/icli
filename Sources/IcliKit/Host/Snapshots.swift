import Foundation
import IcliPrivate

/// The snapshots of the APFS volume mounted at `mount`: `{mount, snapshots}`.
public func apfsSnapshots(mount: String = "/") throws -> [String: Any] { try ["mount": mount, "snapshots": snapshotNames(mount)] }

/// Deletes snapshots that a jailbreak left behind on the system volume, whose
/// names start with `orig-fs.disabled.rn-`: the one called `name`, those that
/// start with `prefix`, or all of them. No other snapshot is ever deleted.
///
/// Answers `{mount, before, deleted, already_deleted, after, remaining}`. A
/// snapshot that is gone already is no failure. At the first one the kernel
/// refuses, throws `commandFailed` with `reason`, `retryable`, `errno`,
/// `detail`, and what was deleted before it.
public func deleteAPFSSnapshots(mount: String = "/", name: String? = nil, prefix: String? = nil) throws -> [String: Any] {
    let selection = try SnapshotPolicy.Selection(name: name, prefix: prefix), before = try snapshotNames(mount)
    var deleted: [String] = [], gone: [String] = []
    for snapshot in selection.targets(in: before) {
        // iOS 15 to 17 call a name that is not there an unsupported operation.
        guard before.contains(snapshot) else { gone.append(snapshot); continue }
        switch icli_apfs_snapshot_delete(mount, snapshot) {
        case 0: deleted.append(snapshot)
        case ENOENT: gone.append(snapshot)
        case let code:
            throw snapshotError(code, "deleting \(snapshot)", [
                "mount": mount, "snapshot": snapshot, "before": before, "deleted": deleted, "already_deleted": gone,
                "after": (try? snapshotNames(mount)) ?? NSNull(),
            ])
        }
    }
    let after = try snapshotNames(mount)
    return ["mount": mount, "before": before, "deleted": deleted, "already_deleted": gone, "after": after, "remaining": after.filter(selection.matches)]
}

private func snapshotNames(_ mount: String) throws -> [String] {
    try ensure(SnapshotPolicy.isMountPoint(mount), "the mount point must be an absolute path: \(mount)")
    var status: Int32 = 0
    guard let json = icli_apfs_snapshots_json(mount, &status) else { throw snapshotError(status, "listing the snapshots of \(mount)", ["mount": mount]) }
    return (try bridgeJSON(json, "snapshot list")["snapshots"] as? [String] ?? []).sorted()
}

private func snapshotError(_ code: Int32, _ action: String, _ details: [String: Any]) -> IcliError {
    let failure = SnapshotPolicy.Failure(code), detail = "\(action) failed: \(errnoMessage(code)). \(failure.explanation)".trimmingCharacters(in: .whitespaces)
    return .commandFailed(details.merging([
        "reason": failure.rawValue, "retryable": failure == .busy, "errno": Int(code), "detail": detail, "message": detail,
    ]) { $1 })
}

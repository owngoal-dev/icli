import Darwin
import Foundation
import IcliSystemPrivate

public struct JailbreakRoot: Equatable {
    public enum Layout: String { case rootful, rootless, roothide }
    public let layout: Layout?
    public let jbroot: String
    public let source: String

    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var root: JailbreakRoot?, checked: TimeInterval = 0
    }
    private static let cache = Cache()

    // Re-probe at most once per second if no bootstrap was found, jbroot disappeared, or /var/jb came later than a look at a writable /.
    public static var current: JailbreakRoot {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if let r = cache.root, (r.layout != nil && access(r.jbroot, F_OK) == 0 && !r.isOvertaken) || now - cache.checked < 1 { return r }
        let info = (try? sysJSON(icli_bootstrap_json(), "bootstrap")) ?? [:]
        let root = JailbreakRoot(layout: (info["layout"] as? String).flatMap(Layout.init(rawValue:)),
                                 jbroot: info["jbroot"] as? String ?? "/", source: info["source"] as? String ?? "unavailable")
        (cache.root, cache.checked) = (root, now)
        return root
    }

    private var isOvertaken: Bool { jbroot == "/" && source == "filesystem fallback" && access("/var/jb", F_OK) == 0 }

    public func jbrootPath(_ path: String) -> String { takeCString(icli_jbroot_path(path)) ?? path }
    public func rootfsPath(_ path: String) -> String { takeCString(icli_rootfs_path(path)) ?? path }

    public func scratchDirectory() -> String {
        let tmp = NSTemporaryDirectory()
        return [tmp, jbrootPath("/tmp")].first(where: FileManager.default.isWritableFile(atPath:)) ?? tmp
    }

    public func binary(_ name: String) -> String {
        let fm = FileManager.default
        if name.contains("/") { return fm.isExecutableFile(atPath: name) ? name : jbrootPath(name) }
        let dirs = ["/usr/bin", "/usr/sbin", "/bin", "/sbin"]
        return (dirs.map { jbrootPath("\($0)/\(name)") } + dirs.map { "\($0)/\(name)" })
            .first(where: fm.isExecutableFile(atPath:)) ?? jbrootPath("/usr/bin/\(name)")
    }
}

import Foundation

// Pure (no FS access; compiled standalone on macOS) RootHide launchd plist path rewriting & inspection.
public enum LaunchdPlistPaths {
    static let pathKeys = ["RootDirectory", "WorkingDirectory", "StandardInPath", "StandardOutPath", "StandardErrorPath"]
    static let pathListKeys = ["WatchPaths", "QueueDirectories"]
    static let environmentPathKeys = ["CFFIXED_USER_HOME", "HOME", "TMPDIR"]

    public struct Entry: Equatable {
        public let key: String
        public let written: String
        public let launchd: String
    }

    public static func prepared(_ job: [String: Any], plistPath: String, root: String) -> [String: Any]? {
        guard let move = rootHideMove(job, plistPath: plistPath, root: root) else { return nil }
        var plist = rewrite(job) { _, path in move(path) }
        plist["__Patched"] = true
        return NSDictionary(dictionary: plist).isEqual(to: job) ? nil : plist
    }

    public static func entries(_ job: [String: Any], plistPath: String, root: String, rootHide: Bool) -> [Entry] {
        let move = rootHide ? rootHideMove(job, plistPath: plistPath, root: root) : nil
        var out: [Entry] = []
        _ = rewrite(job) { k, p in out.append(Entry(key: k, written: p, launchd: move?(p) ?? p)); return p }
        return out
    }

    public static func isSystemJob(_ job: [String: Any], plistPath: String, root: String) -> Bool {
        rootHideMove(job, plistPath: plistPath, root: root) == nil
    }

    static func rootHideMove(_ job: [String: Any], plistPath: String, root: String) -> ((String) -> String)? {
        guard isUnder(plistPath, root: root) else { return nil }
        let patched = job["__Patched"] as? Bool == true
        let program = job["Program"] as? String ?? (job["ProgramArguments"] as? [Any])?.first as? String
        if !patched, program?.hasPrefix("/rootfs/") == true { return nil }
        return patched ? { rerooted($0, root: root, fallback: $0) } : { physical($0, root: root) }
    }

    // Follows RootHide plistpatch.m order; Program wins over ProgramArguments[0]; Sockets may also hold arrays.
    static func rewrite(_ job: [String: Any], _ move: (String, String) -> String) -> [String: Any] {
        var p = job
        if let v = job["Program"] as? String {
            p["Program"] = move("Program", v)
        } else if var args = job["ProgramArguments"] as? [Any], let first = args.first as? String {
            args[0] = move("ProgramArguments[0]", first)
            p["ProgramArguments"] = args
        }
        for k in pathKeys { if let v = p[k] as? String { p[k] = move(k, v) } }
        for k in pathListKeys {
            if let vs = p[k] as? [Any] { p[k] = vs.enumerated().map { i, v in (v as? String).map { move("\(k)[\(i)]", $0) } ?? v } }
        }
        mapDict(&p, "EnvironmentVariables") { env in
            for k in environmentPathKeys { if let v = env[k] as? String { env[k] = move("EnvironmentVariables.\(k)", v) } }
        }
        mapDict(&p, "KeepAlive") { ka in
            guard let states = ka["PathState"] as? [String: Any] else { return }
            var moved: [String: Any] = [:]
            for (path, v) in states.sorted(by: { $0.key < $1.key }) {
                let k = move("KeepAlive.PathState", path)
                if moved[k] == nil { moved[k] = v }
            }
            ka["PathState"] = moved
        }
        mapDict(&p, "Sockets") { socks in
            for (n, v) in socks.sorted(by: { $0.key < $1.key }) {
                socks[n] = (v as? [Any]).map {
                    $0.enumerated().map { moveField($1, "SockPathName", key: "Sockets.\(n)[\($0)].SockPathName", move) }
                } ?? moveField(v, "SockPathName", key: "Sockets.\(n).SockPathName", move)
            }
        }
        let fs = "com.apple.fsevents.matching"
        mapDict(&p, "LaunchEvents") { ev in
            mapDict(&ev, fs) { m in
                for (n, v) in m.sorted(by: { $0.key < $1.key }) { m[n] = moveField(v, "Path", key: "LaunchEvents.\(fs).\(n).Path", move) }
            }
        }
        return p
    }

    private static func mapDict(_ d: inout [String: Any], _ key: String, _ body: (inout [String: Any]) -> Void) {
        guard var sub = d[key] as? [String: Any] else { return }
        body(&sub)
        d[key] = sub
    }
    private static func moveField(_ value: Any, _ field: String, key: String, _ move: (String, String) -> String) -> Any {
        guard var d = value as? [String: Any], let s = d[field] as? String else { return value }
        d[field] = move(key, s)
        return d
    }
    private static func rerooted(_ value: String, root: String, fallback: String) -> String {
        isUnder(value, root: root) ? value : rootPrefix(of: value).map { root + value.dropFirst($0.count) } ?? fallback
    }
    static func physical(_ value: String, root: String) -> String {
        guard value.hasPrefix("/") else { return value }
        return value.hasPrefix("/rootfs/") ? String(value.dropFirst(7)) : rerooted(value, root: root, fallback: root + value)
    }
    public static func isUnder(_ value: String, root: String) -> Bool { relative(value, root: root) != nil }

    public static func relative(_ value: String, root: String) -> String? {
        guard root != "/" else { return value }
        let alt = root.hasPrefix("/private/var/") ? String(root.dropFirst(8)) : root.hasPrefix("/var/") ? "/private" + root : nil
        for s in [root] + (alt.map { [$0] } ?? []) {
            if value == s { return "/" }
            if value.hasPrefix(s + "/") { return String(value.dropFirst(s.count)) }
        }
        return nil
    }

    static func rootPrefix(of value: String) -> String? {
        var prefix = ""
        for c in value.split(separator: "/") {
            prefix += "/" + c
            let d = c.dropFirst(8)
            if c.hasPrefix(".jbroot-"), d.count == 16, d.allSatisfy(\.isHexDigit) { return prefix }
        }
        return nil
    }

    public static func report(
        _ job: [String: Any], plistPath: String, root: String, rootHide: Bool, exists: (String) -> Bool?) -> [String: Any] {
        let system = rootHide && isSystemJob(job, plistPath: plistPath, root: root), patched = job["__Patched"] as? Bool == true
        let rows: [[String: Any]] = entries(job, plistPath: plistPath, root: root, rootHide: rootHide).map { e in
            var row: [String: Any] = ["key": e.key, "written": e.written, "launchd": e.launchd, "exists": NSNull()]
            guard e.launchd.hasPrefix("/") else {
                row["hint"] = "relative path; launchd resolves it against its own working directory"
                return row
            }
            let found = exists(e.launchd)
            if let found { row["exists"] = found }
            if found == false, root != "/" {
                let other = relative(e.launchd, root: root) ?? root + e.launchd
                if exists(other) == true {
                    let sp = rootHide && !system && !patched ? (relative(other, root: root) ?? "/rootfs" + other) : other
                    row["hint"] = "\(e.launchd) does not exist; \(other) does. Write \(sp)."
                    row["suggested"] = sp
                }
            }
            return row
        }
        var result: [String: Any] = ["path": plistPath, "label": job["Label"] as? String ?? NSNull(), "patched": patched, "paths": rows]
        if rootHide { (result["system_job"], result["load_rewrites"]) = (system, prepared(job, plistPath: plistPath, root: root) != nil) }
        return result
    }
}

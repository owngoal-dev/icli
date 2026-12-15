import Foundation

typealias LP = LaunchdPlistPaths
struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ ok: @autoclosure () throws -> Bool, _ m: String) throws { guard try ok() else { throw Fail(description: m) } }
func chk<T: Equatable>(_ v: Any?, _ want: T, _ m: String) throws { try check(v as? T == want, "\(m): \(v ?? "nil")") }
func unwrap<T>(_ v: T?, _ m: String) throws -> T { guard let v else { throw Fail(description: m) }; return v }

let root = "/private/var/containers/Bundle/Application/.jbroot-0123456789ABCDEF"
let earlier = "/var/containers/Bundle/Application/.jbroot-FEDCBA9876543210"
let daemonPlist = root + "/Library/LaunchDaemons/com.example.daemon.plist"
func prepared(_ job: [String: Any], plist: String = daemonPlist) -> [String: Any]? { LP.prepared(job, plistPath: plist, root: root) }

func movesWhatLaunchdOpens() throws {
    let p = try unwrap(prepared([
        "Label": "com.example.daemon", "ProgramArguments": ["/usr/libexec/daemon", "--config", "/etc/daemon.conf"],
        "StandardErrorPath": "/var/log/daemon.log", "WorkingDirectory": "/var/mobile", "WatchPaths": ["/etc/daemon.conf", 7],
        "EnvironmentVariables": ["HOME": "/var/root", "PATH": "/usr/bin:/bin"],
        "KeepAlive": ["PathState": ["/var/run/daemon.flag": true]],
        "Sockets": ["Listener": ["SockPathName": "/var/run/daemon.sock"], "Pair": [["SockPathName": "/var/run/a.sock"], ["SockServiceName": "80"]]],
        "LaunchEvents": ["com.apple.fsevents.matching": ["conf": ["Path": "/etc/daemon.conf"]]],
    ]), "unpatched daemon not rewritten")
    try chk(p["__Patched"], true, "__Patched")
    try chk(p["ProgramArguments"], [root + "/usr/libexec/daemon", "--config", "/etc/daemon.conf"], "ProgramArguments")
    try chk(p["StandardErrorPath"], root + "/var/log/daemon.log", "StandardErrorPath")
    try chk(p["WorkingDirectory"], root + "/var/mobile", "WorkingDirectory")
    let watch = try unwrap(p["WatchPaths"] as? [Any], "WatchPaths")
    try check(watch.first as? String == root + "/etc/daemon.conf" && watch.last as? Int == 7, "WatchPaths: \(watch)")
    try chk(p["EnvironmentVariables"], ["HOME": root + "/var/root", "PATH": "/usr/bin:/bin"], "env")
    let ka = try unwrap(p["KeepAlive"] as? [String: Any], "KeepAlive")
    try check((ka["PathState"] as? [String: Bool])?.keys.first == root + "/var/run/daemon.flag", "PathState")
    let socks = try unwrap(p["Sockets"] as? [String: Any], "Sockets")
    try check((socks["Listener"] as? [String: String])?["SockPathName"] == root + "/var/run/daemon.sock", "Listener")
    try chk(socks["Pair"], [["SockPathName": root + "/var/run/a.sock"], ["SockServiceName": "80"]], "Pair")
    let ev = try unwrap(p["LaunchEvents"] as? [String: [String: [String: String]]], "LaunchEvents")
    try check(ev["com.apple.fsevents.matching"]?["conf"]?["Path"] == root + "/etc/daemon.conf", "fsevents")
    try check(prepared(p) == nil, "prepared plist rewritten again")
}

func leavesAloneAndMovesEarlier() throws {
    let unchanged: [([String: Any], String, String)] = [
        (["Label": "sys", "Program": "/rootfs/usr/libexec/sys"], daemonPlist, "/rootfs/ program"),
        (["Label": "sys", "ProgramArguments": ["/rootfs/usr/libexec/sys"], "WatchPaths": ["/var/x"]], daemonPlist, "/rootfs/ arg0"),
        (["Label": "done", "Program": root + "/usr/bin/done", "__Patched": true], daemonPlist, "current root"),
        (["Label": "sys", "Program": "/usr/libexec/sys", "__Patched": true], daemonPlist, "decided path"),
        (["Label": "tmp", "Program": "/usr/bin/sleep"], "/private/var/tmp/x.plist", "outside jbroot"),
        (["Label": "wiki.qaq.irisin", "ProgramArguments": [root + "/usr/libexec/irisind", "serve"], "MachServices": ["wiki.qaq.irisin": true], "__Patched": true], daemonPlist, "Irisin"),
    ]
    for (job, plist, label) in unchanged { try check(prepared(job, plist: plist) == nil, "\(label) rewritten") }
    let p = try unwrap(prepared(["Label": "moved", "Program": earlier + "/usr/libexec/moved", "StandardOutPath": "/dev/null",
                                 "WatchPaths": [earlier + "/var/mobile/Library/Logs/CrashReporter"], "__Patched": true]), "earlier root not moved")
    try chk(p["Program"], root + "/usr/libexec/moved", "Program"); try chk(p["StandardOutPath"], "/dev/null", "StandardOutPath")
    try chk(p["WatchPaths"], [root + "/var/mobile/Library/Logs/CrashReporter"], "WatchPaths")
}

func physicalAndReports() throws {
    let aliased = String(root.dropFirst("/private".count)) + "/bin/x"
    let crashes = "/private/var/mobile/Library/Logs/CrashReporter"
    for (i, o) in [("/rootfs/x", "/x"), ("/rootfs/usr/bin/x", "/usr/bin/x"), (crashes, root + crashes),
                   (root + "/bin/x", root + "/bin/x"), (aliased, aliased), (earlier + "/bin/x", root + "/bin/x"), ("relative", "relative")] {
        try check(LP.physical(i, root: root) == o, i)
    }
    try check(LP.rootPrefix(of: "/var/.jbroot-XYZ/bin") == nil, "short root name matched")
    for (path, exp) in [("/var/jb/usr", "/usr"), ("/private/var/jb/usr", "/usr"), ("/usr", nil as String?)] {
        try check(LP.relative(path, root: "/var/jb") == exp, "relative \(path)")
    }
    let existing: Set<String> = [crashes, root + "/usr/libexec/xrashd"], exists: (String) -> Bool? = { existing.contains($0) }
    let shipped: [String: Any] = ["Label": "wiki.qaq.xrashd", "ProgramArguments": ["/usr/libexec/xrashd"], "WatchPaths": ["/rootfs" + crashes]]
    let good = LP.report(shipped, plistPath: daemonPlist, root: root, rootHide: true, exists: exists)
    let goodRows = try unwrap(good["paths"] as? [[String: Any]], "no rows")
    try check(goodRows.count == 2 && good["load_rewrites"] as? Bool == true && good["system_job"] as? Bool == false, "good: \(good)")
    try check(goodRows[0]["key"] as? String == "ProgramArguments[0]" && goodRows[0]["exists"] as? Bool == true, "program row")
    try check(goodRows[1]["launchd"] as? String == crashes && goodRows[1]["exists"] as? Bool == true, "watch row")
    var bare = shipped; bare["WatchPaths"] = [crashes]
    let row = try unwrap((LP.report(bare, plistPath: daemonPlist, root: root, rootHide: true, exists: exists)["paths"] as? [[String: Any]])?.last, "no rows")
    try check(row["launchd"] as? String == root + crashes && row["exists"] as? Bool == false && row["suggested"] as? String == "/rootfs" + crashes, "bare: \(row)")
    let rootless = LP.report(["Label": "x", "Program": "/var/jb/usr/bin/x", "WatchPaths": ["/var/mobile/x"]],
                             plistPath: "/var/jb/Library/LaunchDaemons/x.plist", root: "/var/jb", rootHide: false, exists: { $0 == "/var/jb/var/mobile/x" })
    let rows = try unwrap(rootless["paths"] as? [[String: Any]], "no rows")
    try check(rows.allSatisfy { $0["written"] as? String == $0["launchd"] as? String } && rows[1]["suggested"] as? String == "/var/jb/var/mobile/x" && rootless["system_job"] == nil, "rootless")
}

do {
    try movesWhatLaunchdOpens(); try leavesAloneAndMovesEarlier(); try physicalAndReports()
    print("PASS: RootHide plist rewrite, system jobs and current roots left alone, earlier roots moved, path spellings, svc paths reports")
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

import Foundation

struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ ok: @autoclosure () throws -> Bool, _ m: String) throws { guard try ok() else { throw Fail(description: m) } }

func filterProblems() throws {
    try check(SyslogFilter().problem == nil, "empty filter invalid")
    for l in SyslogFilter.levels { try check(SyslogFilter(level: l).problem == nil, "level \(l) invalid") }
    for f in [SyslogFilter(level: "verbose"), SyslogFilter(pid: 0), SyslogFilter(subsystem: "a\0b"),
              SyslogFilter(messageContains: String(repeating: "x", count: 1025))] { try check(f.problem != nil, "invalid filter accepted") }
    try check(SyslogFilter(messageContains: String(repeating: "x", count: 1024)).problem == nil, "1024 bytes refused")
    let json = SyslogEntry(date: Date(timeIntervalSince1970: 1.25), process: "p", pid: 3, subsystem: "s", category: "c", level: "error", message: "m").jsonObject
    try check(JSONSerialization.isValidJSONObject(json) && (json["date"] as? String)?.contains(".250") == true, "entry JSON: \(json)")
    try check(SyslogEntry(date: nil, process: "", pid: 0, subsystem: "", category: "", level: "", message: "").jsonObject["date"] as? String == "", "nil date")
}

func utf8AndBoundedRead(_ dir: String) throws {
    let bytes = Data("ab中🌱".utf8)
    for len in 0 ... bytes.count {
        let cut = FilePrefix.utf8Prefix(bytes.prefix(len))
        try check(String(data: cut, encoding: .utf8) != nil && len - cut.count < 4, "bad cut at \(len)")
    }
    try check(FilePrefix.utf8Prefix(bytes.prefix(5)).count == 5 && FilePrefix.utf8Prefix(bytes.prefix(4)).count == 2, "char boundary cut")
    let path = dir + "/report.ips", text = String(repeating: "line 中\n", count: 1000), size = text.utf8.count
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    let whole = try FilePrefix.read(path, limit: nil), bounded = try FilePrefix.read(path, limit: 100), larger = try FilePrefix.read(path, limit: size * 2)
    try check(whole.data.count == size && whole.size == size && !whole.truncated, "unbounded read")
    try check(bounded.data.count == 100 && bounded.size == size && bounded.truncated, "bounded read")
    try check(larger.data.count == size && !larger.truncated, "larger limit")
    func refuse(_ p: String, _ lim: Int?, _ msg: String, _ ok: (FilePrefixError) -> Bool) throws {
        do { _ = try FilePrefix.read(p, limit: lim); try check(false, msg) } catch let e as FilePrefixError where ok(e) {}
    }
    let isNotReg: (FilePrefixError) -> Bool = { if case .notRegular = $0 { return true }; return false }
    try refuse(dir, 10, "directory accepted", isNotReg)
    let fifo = dir + "/fifo"; try check(mkfifo(fifo, 0o600) == 0, "mkfifo"); try refuse(fifo, 10, "FIFO accepted", isNotReg)
    try refuse(dir + "/missing.ips", nil, "missing file accepted") { if case .open = $0 { return true }; return false }
}

do {
    try filterProblems(); try utf8AndBoundedRead(CommandLine.arguments[1])
    print("syslog filter validation and crash report reads: all checks passed")
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

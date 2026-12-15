import Dispatch
import Foundation

// Archive names must survive the C locale a launchd daemon starts in (vphone-cli#530).
struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ ok: @autoclosure () throws -> Bool, _ m: String) throws { guard try ok() else { throw Fail(description: m) } }
func codeset() -> String { String(cString: nl_langinfo(CODESET)) }
func at(_ base: URL, _ sub: String) -> URL { base.appendingPathComponent(sub) }

extension Data {
    mutating func le<T: FixedWidthInteger>(_ vs: T...) {
        for v in vs { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    }
}

/// Synthetic stored UTF-8-flagged ZIP; direct records let fixtures carry invalid UTF-8 and CRCs.
struct ZIPEntry {
    var name: Data, contents: Data, mode: UInt32 = 0o100644, corruptCRC = false
    init(_ n: String, _ c: String, mode: UInt32 = 0o100644, corruptCRC: Bool = false) {
        name = Data(n.utf8); contents = Data(c.utf8); self.mode = mode; self.corruptCRC = corruptCRC
    }
}

func zip(_ entries: [ZIPEntry]) -> Data {
    var out = Data(), dir = Data()
    for e in entries {
        let off = UInt32(out.count), sz = UInt32(e.contents.count)
        let crc = e.contents.withUnsafeBytes { UInt32(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) } ^ (e.corruptCRC ? 1 : 0)
        var hdr = Data()
        hdr.le(UInt16(20), 0x0800, 0, 0, 0); hdr.le(crc, sz, sz); hdr.le(UInt16(e.name.count), 0)
        out.le(UInt32(0x0403_4B50)); out += hdr + e.name + e.contents
        dir.le(UInt32(0x0201_4B50)); dir.le(UInt16(0x0314)); dir += hdr; dir.le(UInt16(0), 0, 0); dir.le(e.mode << 16, off); dir += e.name
    }
    let off = UInt32(out.count), n = UInt16(entries.count)
    out += dir; out.le(UInt32(0x0605_4B50)); out.le(UInt16(0), 0, n, n); out.le(UInt32(dir.count), off); out.le(UInt16(0))
    return out
}

func json(_ ptr: UnsafeMutablePointer<CChar>?) throws -> [String: Any] {
    guard let ptr else { throw Fail(description: "bridge returned no result") }
    defer { free(ptr) }
    return try JSONSerialization.jsonObject(with: Data(String(cString: ptr).utf8)) as! [String: Any]
}

func withTemp(_ body: (URL) throws -> Void) throws {
    let fm = FileManager.default, root = at(fm.temporaryDirectory, UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    try body(root)
}

func zipExtract(_ root: URL, _ label: String, _ entries: [ZIPEntry]) throws -> (URL, URL, Data, [String: Any]) {
    let src = at(root, "\(label).ipa"), dst = at(root, label), data = zip(entries)
    try data.write(to: src)
    try FileManager.default.createDirectory(at: dst, withIntermediateDirectories: true)
    return (src, dst, data, try json(icli_extract_ipa_json(src.path, dst.path)))
}

final class Observation: @unchecked Sendable {
    private let lock = NSLock(); private var value = ""
    func store(_ s: String) { lock.lock(); value = s; lock.unlock() }
    func read() -> String { lock.lock(); defer { lock.unlock() }; return value }
}

func run(deb: URL) throws {
    let fm = FileManager.default
    setlocale(LC_ALL, "C")
    let original = uselocale(nil), originalCodeset = codeset()
    try check(originalCodeset == "US-ASCII", "the test needs the C codeset")
    func restored() -> Bool { uselocale(nil) == original && codeset() == originalCodeset }
    try withTemp { root in
        let name = "Payload/Test.app/What’s New 中文.html", content = "Synthetic Unicode resource\n"
        let res = "Payload/Test.app/_CodeSignature/CodeResources", resBytes = "Synthetic resource manifest\n"
        let (arc, dst, data, r) = try zipExtract(root, "unicode", [ZIPEntry(name, content), ZIPEntry(res, resBytes)])
        try check(r["error"] == nil && r["entries"] as? Int == 2, "Unicode IPA failed: \(r)")
        try check(Data(contentsOf: at(dst, name)) == Data(content.utf8) && Data(contentsOf: at(dst, res)) == Data(resBytes.utf8), "bytes changed")
        try check(Data(contentsOf: arc) == data && restored(), "archive modified or locale leaked")

        let (_, macDst, _, macR) = try zipExtract(root, "mac", [
            ZIPEntry("Payload/X.app/Info.plist", "plist"), ZIPEntry("Payload/._X.app", "appledouble"),
            ZIPEntry("Payload/X.app/._Info.plist", "appledouble"), ZIPEntry("Payload/X.app/._Link", "Info.plist", mode: 0o120777),
            ZIPEntry("__MACOSX/Payload/._X.app", "appledouble"),
        ])
        // contentsOfDirectory hides "._" names on macOS; iOS lists them.
        try check(macR["error"] == nil && fm.subpathsOfDirectory(atPath: macDst.path).sorted() == ["Payload", "Payload/X.app", "Payload/X.app/._Link", "Payload/X.app/Info.plist"], "Mac metadata")

        var invalid = ZIPEntry("Payload/Test.app/invalid.txt", "data")
        invalid.name = Data("Payload/Test.app/".utf8) + Data([0xFF]) + Data(".txt".utf8)
        for (label, entries, expected) in [
            ("invalid-utf8", [invalid], "current locale"), ("crc", [ZIPEntry(name, content, corruptCRC: true)], "CRC"),
            ("traversal", [ZIPEntry("../escape", "data")], "unsafe entry path"),
            ("symlink", [ZIPEntry("Payload/Test.app/link", "../../../../escape", mode: 0o120777)], "symlink escapes"),
        ] {
            let (_, _, _, fail) = try zipExtract(root, label, entries)
            try check((fail["error"] as? String)?.contains(expected) == true && restored(), "\(label): \(fail)")
        }
        try check(!fm.fileExists(atPath: at(root, "escape").path), "traversal escaped root")

        let debName = "/var/jb/usr/share/icli-locale-test/What’s New 中文.txt"
        let listing = try json(icli_deb_read_json(deb.path, nil))
        let files = (listing["files"] as? [[String: Any]])?.compactMap { $0["path"] as? String } ?? []
        try check(listing["error"] == nil && files.contains("." + debName), "Unicode deb listing: \(listing)")
        let prefix = at(root, "prefix"), unpacked = try json(icli_deb_unpack_json(deb.path, prefix.path, nil, 0))
        try check((unpacked["installed"] as? [String])?.contains(debName) == true && unpacked["error"] == nil, "deb unpack: \(unpacked)")
        try check(String(contentsOf: URL(fileURLWithPath: prefix.path + debName), encoding: .utf8) == "unicode deb\n", "deb bytes")
        guard let text = icli_tar_entry_text(at(deb.deletingLastPathComponent(), "data.tar.gz").path, String(debName.dropFirst())) else {
            throw Fail(description: "tar entry missing")
        }
        defer { free(text) }
        try check(String(cString: text) == "unicode deb\n" && restored(), "tar entry or locale")

        let observing = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0), observation = Observation()
        DispatchQueue.global().async { observing.wait(); observation.store(codeset()); finished.signal() }
        var inside = "", nested = "", other = "", afterNested = false
        _ = icli_archive_with_utf8_names {
            inside = codeset(); let outer = uselocale(nil)
            _ = icli_archive_with_utf8_names { nested = codeset(); return nil }
            afterNested = uselocale(nil) == outer; observing.signal()
            _ = finished.wait(timeout: .now() + 5); other = observation.read()
            return nil
        }
        try check(inside == "UTF-8" && nested == "UTF-8" && afterNested && other == originalCodeset && restored(), "locale scope")
    }
}

func arArchive(memberName: Data, contents: Data) -> Data {
    func pad(_ s: String, _ w: Int) -> Data { Data(s.utf8) + Data(repeating: 0x20, count: w - s.utf8.count) }
    var out = Data("!<arch>\n".utf8) + memberName + Data(repeating: 0x20, count: 16 - memberName.count)
    out += pad("0", 12) + pad("0", 6) + pad("0", 6) + pad("100644", 8)
    out += pad(String(contents.count), 10) + Data("`\n".utf8) + contents
    if contents.count % 2 == 1 { out.append(0x0A) }
    return out
}

func runDebSafety(links: URL, escape: URL, outside: URL) throws {
    let fm = FileManager.default
    try withTemp { root in
        let listing = try json(icli_deb_read_json(links.path, nil))
        let texts = listing["control_texts"] as? [String: Any] ?? [:]
        try check(listing["error"] == nil && Set(texts.keys) == ["control"] && (listing["scripts"] as? [String])?.isEmpty == true, "control members: \(listing)")
        let prefix = at(root, "prefix"), unpacked = try json(icli_deb_unpack_json(links.path, prefix.path, nil, 0))
        let tool = prefix.path + "/var/jb/usr/bin/tool", alias = prefix.path + "/var/jb/usr/bin/alias"
        try check(unpacked["error"] == nil && String(contentsOfFile: alias, encoding: .utf8) == "linked tool\n", "hard-link unpack")
        func inode(_ p: String) throws -> Int? { try fm.attributesOfItem(atPath: p)[.systemFileNumber] as? Int }
        let ti = try inode(tool)
        try check(ti != nil && ti == inode(alias), "alias is not a hard link")
        let staging = at(root, "staging")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let escaped = try json(icli_deb_read_json(escape.path, staging.path))
        try check((escaped["error"] as? String)?.contains("escapes") == true && !fm.fileExists(atPath: at(outside, "x").path), "symlink escape: \(escaped)")
        let invalid = at(root, "invalid.deb")
        try arArchive(memberName: Data("data".utf8) + Data([0xFF, 0xFE]) + Data(".tar/".utf8), contents: Data("x".utf8)).write(to: invalid)
        for r in try [json(icli_deb_read_json(invalid.path, nil)), json(icli_deb_unpack_json(invalid.path, prefix.path, nil, 0))] {
            try check(r["error"] is String, "non-UTF-8 member accepted: \(r)")
        }
    }
}

func runJSONGuards() throws {
    try check(icli_json(["x": Double.nan]) == nil && icli_system_json(["x": Double.infinity]) == nil, "serialized non-finite")
    guard let valid = icli_json(["x": 1]) else { throw Fail(description: "icli_json rejected valid object") }
    free(valid)
    let bytes: [CChar] = [0x61, -1, 0x62, 0]
    try check(icli_system_string(bytes, 4) == "a\u{FF}b" && icli_system_double(.nan) as? String == "nan", "system JSON helpers")
    let safe = jsonSafe(["nan": Double.nan, "nested": ["inf": -Double.infinity, "date": Date(timeIntervalSince1970: 0), "data": Data([1, 2])], "keys": NSDictionary(dictionary: [1: "one"])] as [String: Any])
    try check(JSONSerialization.isValidJSONObject(safe), "jsonSafe left invalid JSON: \(safe)")
}

do {
    let args = CommandLine.arguments
    guard args.count == 5 else { throw Fail(description: "usage: archive-locale-tests <deb> <hard-link deb> <escape deb> <outside dir>") }
    func u(_ i: Int) -> URL { URL(fileURLWithPath: args[i]) }
    try run(deb: u(1)); try runDebSafety(links: u(2), escape: u(3), outside: u(4)); try runJSONGuards()
    print("PASS: Unicode IPA and deb names in the C locale, byte preservation, Mac metadata skipped, rejection checks, thread-local restoration, deb hard links and control members, symlink escapes, non-UTF-8 member names, JSON guards")
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

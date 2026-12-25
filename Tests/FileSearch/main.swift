import Darwin
import Foundation

struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ ok: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String) throws { guard try ok() else { throw Fail(description: m()) } }

/// The most memory this process ever had, which is what a system under memory pressure acts on.
func peakFootprint() -> Int {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) } }
    return ok == 0 ? Int(info.ri_lifetime_max_phys_footprint) : .max
}

let work = CommandLine.arguments[1], folders = 200, filesPerFolder = 300, total = folders * (filesPerFolder + 1)

func makeTree(_ root: String) throws {
    for folder in 0 ..< folders {
        let path = "\(root)/Folder-with-a-longer-name-\(folder).bundle"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        for file in 0 ..< filesPerFolder {
            let fd = open("\(path)/Resource-with-a-longer-name-\(file).strings", O_CREAT | O_WRONLY | O_CLOEXEC, 0o644)
            try check(fd >= 0, "cannot create a file: \(String(cString: strerror(errno)))"); close(fd)
        }
    }
}

func results(_ root: String) throws {
    try "x".write(toFile: root + "/Folder-with-a-longer-name-7.bundle/Needle.TXT", atomically: true, encoding: .utf8)
    let one = FileSearch.run(root: root, pattern: "needle")
    try check(one.matches == [root + "/Folder-with-a-longer-name-7.bundle/Needle.TXT"] && !one.truncated, "one match: \(one)")
    let all = FileSearch.run(root: root, pattern: "resource", limit: total * 2)
    try check(all.matches.count == folders * filesPerFolder && Set(all.matches).count == all.matches.count && !all.truncated, "every match: \(all.matches.count)")
    let capped = FileSearch.run(root: root, pattern: "RESOURCE")
    try check(capped.matches.count == 500 && capped.truncated, "the default limit: \(capped.matches.count), truncated \(capped.truncated)")
    let small = root + "/small"
    for name in ["a.txt", "b.txt"] {
        try FileManager.default.createDirectory(atPath: small, withIntermediateDirectories: true)
        try "x".write(toFile: small + "/" + name, atomically: true, encoding: .utf8)
    }
    let exact = FileSearch.run(root: small, pattern: ".txt", limit: 2), cut = FileSearch.run(root: small, pattern: ".txt", limit: 1)
    try check(exact.matches.count == 2 && !exact.truncated, "a limit that the last entry reaches is not a cut: \(exact)")
    try check(cut.matches.count == 1 && cut.truncated, "a limit with an entry left: \(cut)")
    let missing = FileSearch.run(root: root + "/missing", pattern: "x")
    try check(missing.matches.isEmpty && !missing.truncated, "a missing folder: \(missing)")
}

do {
    let root = work + "/tree"
    try autoreleasepool { try makeTree(root) }
    // Before anything else walks the tree, so that the peak is this walk's own.
    let before = peakFootprint()
    try check(FileSearch.run(root: root, pattern: "no-such-name").matches.isEmpty, "unexpected match")
    let grown = peakFootprint() - before
    print("file search: \(total) entries grew the peak footprint by \(grown / 1024) KB")
    try check(grown < 16 << 20, "the walk kept its paths: \(grown >> 20) MB for \(total) entries")
    try results(root)
    print("file search: all checks passed")
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

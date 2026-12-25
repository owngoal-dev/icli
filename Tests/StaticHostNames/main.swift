import Foundation

/// The parts of IcliKit that StaticHostNames uses.
enum IcliError: Error {
    case failed(String), unavailable(String)
    var message: String { switch self { case let .failed(text), let .unavailable(text): text } }
}

struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ good: Bool, _ what: String) throws { if !good { throw Fail(description: what) } }

let saved = CommandLine.arguments[1] + "/names.plist"
let a: [[String: Any]] = [["address": "192.0.2.7", "names": ["a.local", "b.local"]]], b: [[String: Any]] = [["address": "192.0.2.8", "names": ["c.local"]]]
func same(_ x: Any?, _ y: [[String: Any]]) -> Bool { (x as? NSArray)?.isEqual(to: y) == true }
func registered(_ names: StaticHostNames) -> Bool { names.describe()["registered"] as? Bool == true }
func onDisk() -> Any? { NSArray(contentsOfFile: saved) }
func seconds(_ body: () throws -> Void) rethrows -> TimeInterval { let start = Date(); try body(); return -start.timeIntervalSinceNow }
func within(_ limit: TimeInterval, _ what: String, _ condition: () -> Bool) throws {
    let end = Date() + limit
    while !condition() { try check(Date() < end, "not within \(limit) s: \(what)"); usleep(20000) }
}
let absent = DNSServiceErrorType(kDNSServiceErr_ServiceNotRunning), refused = DNSServiceErrorType(kDNSServiceErr_BadParam)

let tests: [(String, () throws -> Void)] = [
    ("names that are confirmed at once", {
        stand_in_set(0, 0, 0)
        let names = StaticHostNames(savePath: saved)
        try check(names.set(a)["changed"] as? Bool == true && registered(names) && stand_in_records() == 2, "\(names.describe())")
        try check(names.set(a)["changed"] as? Bool == false && same(onDisk(), a), "the same names are a change")
        try check(names.set([])["changed"] as? Bool == true && registered(names) && stand_in_records() == 0 && onDisk() == nil, "not withdrawn")
    }),
    ("a confirmation that comes late", {
        stand_in_set(0, 0, 4)
        let names = StaticHostNames(savePath: saved), before = stand_in_connections()
        let took = try seconds { try check(names.set(a)["changed"] as? Bool == true, "no change") }
        try check(took < 3.8 && !registered(names) && same(names.describe()["entries"], a) && same(onDisk(), a), "after \(took) s: \(names.describe())")
        try check(names.set(a)["changed"] as? Bool == false, "the wait began again")
        try within(2, "the late confirmation") { registered(names) }
        try check(stand_in_records() == 2 && stand_in_connections() == before + 1, "it took more than one connection")
        try names.set([])
    }),
    ("mDNSResponder that is not running yet", {
        stand_in_set(absent, 0, 0)
        let names = StaticHostNames(savePath: saved)
        try check(names.set(a)["changed"] as? Bool == true && !registered(names) && same(onDisk(), a), "\(names.describe())")
        try check(names.set(b)["changed"] as? Bool == true && !registered(names) && same(names.describe()["entries"], b), "\(names.describe())")
        stand_in_set(0, 0, 0)
        try within(3, "registered once it runs") { registered(names) }
        sleep(3) // the attempts for the first names have ended
        try check(same(names.describe()["entries"], b) && stand_in_records() == 1 && same(onDisk(), b), "\(names.describe())")
        try names.set([])
    }),
    ("names that are withdrawn before it runs", {
        stand_in_set(absent, 0, 0)
        let names = StaticHostNames(savePath: saved)
        try names.set(a); try names.set([])
        stand_in_set(0, 0, 0); sleep(3)
        try check(stand_in_records() == 0 && onDisk() == nil && same(names.describe()["entries"], []), "\(names.describe())")
    }),
    ("a refusal", {
        stand_in_set(0, 0, 0)
        let names = StaticHostNames(savePath: saved)
        try names.set(a); stand_in_set(0, refused, 0)
        do { try names.set(b); throw Fail(description: "accepted") }
        catch let error as IcliError { try check(error.message.contains("end in .local"), error.message) }
        try check(same(onDisk(), a) && same(names.describe()["entries"], a), "\(names.describe())")
        stand_in_set(0, 0, 0)
        try within(3, "the names from before") { registered(names) && stand_in_records() == 2 }
        try names.set([])
    }),
    ("a crash of mDNSResponder, and a restart of the caller while it is away", {
        stand_in_set(0, 0, 0)
        let names = StaticHostNames(savePath: saved)
        try names.set(a); stand_in_set(absent, 0, 0); stand_in_crash()
        try within(1, "the loss") { !registered(names) }
        let restarted = StaticHostNames(savePath: saved); restarted.restore()
        try check(!registered(restarted) && same(restarted.describe()["entries"], a), "\(restarted.describe())")
        stand_in_set(0, 0, 0)
        try within(3, "both are back") { registered(names) && registered(restarted) && stand_in_records() == 4 }
        try names.set([]); try restarted.set([])
    }),
]

do {
    for (name, test) in tests { do { try test() } catch { throw Fail(description: "\(name): \((error as? IcliError)?.message ?? "\(error)")") } }
    print("static host names: \(tests.count) checks passed")
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

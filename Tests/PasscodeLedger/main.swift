import Foundation

enum IcliError: Error { case failed(String) }
struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ ok: @autoclosure () throws -> Bool, _ m: String) throws { guard try ok() else { throw Fail(description: m) } }

let work = URL(fileURLWithPath: CommandLine.arguments[1]), passcode = Array("123456".utf8)
func ledger(_ name: String) -> PasscodeLedger { PasscodeLedger(path: work.appendingPathComponent(name).appendingPathComponent("ledger.json").path) }
func dir(_ s: PasscodeLedger) -> String { (s.path as NSString).deletingLastPathComponent }
func digest(_ salt: Data, _ bytes: [UInt8] = passcode) -> Data { PasscodeLedger.digest(bytes, salt: salt) }
func perm(_ path: String) throws -> Int? { try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int }

let tests: [(String, () throws -> Void)] = [
    ("records and matches across runs", {
        let s = ledger("persist")
        try s.withLock {
            try check($0.failures == 0, "new ledger not empty")
            $0.recordRejected(digest($0.salt)); $0.recordRejected(digest($0.salt))
        }
        try s.withLock {
            try check($0.failures == 1, "repeated passcode recorded twice")
            try check($0.contains(digest($0.salt)) && !$0.contains(digest($0.salt, Array("123457".utf8))), "match mismatch")
        }
    }),
    ("stores no passcode and stays private", {
        let s = ledger("private")
        try s.withLock { $0.recordRejected(digest($0.salt)) }
        try check(!String(contentsOfFile: s.path, encoding: .utf8).contains("123456"), "ledger stores passcode")
        try check(perm(s.path) == 0o600 && perm(dir(s)) == 0o700, "unexpected permissions")
    }),
    ("salts differ", {
        var a = Data(), b = Data()
        try ledger("salt-a").withLock { a = digest($0.salt) }; try ledger("salt-b").withLock { b = digest($0.salt) }
        try check(a != b, "two ledgers produced the same digest")
    }),
    ("clear empties", {
        let s = ledger("clear")
        try s.withLock { $0.recordRejected(digest($0.salt)) }
        try check(s.clear() == 1, "clear did not report 1 removed")
        try s.withLock { try check($0.failures == 0, "cleared ledger not empty") }
    }),
    ("starts over after somebody unlocked", {
        let s = ledger("start-over")
        func reject(counted: Bool) throws { try s.withLock { $0.recordRejected(digest($0.salt)); $0.counted = counted } }
        func left(_ lockState: Int?, _ failedAttempts: Int?) throws -> Int {
            try s.withLock { $0.startOver(lockState: lockState, failedAttempts: failedAttempts); return $0.failures }
        }
        try reject(counted: true)
        try check(left(1, 1) == 1 && left(1, nil) == 1 && left(2, 1) == 1 && left(nil, nil) == 1, "forgot a rejection that still counts")
        try check(left(1, 0) == 0, "kept the count although the device starts at 0 again")
        try reject(counted: false)
        try check(left(1, 0) == 1, "a device that counts nothing says 0 also before an unlock")
        try check(left(0, 0) == 0, "kept the count although the keybag is open")
    }),
    ("reads a ledger without the counted field", {
        let s = ledger("older")
        try s.withLock { $0.recordRejected(digest($0.salt)); $0.counted = true }
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: s.path))) as! [String: Any]
        object["counted"] = nil
        try JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: s.path))
        try s.withLock { try check($0.failures == 1 && !$0.counted, "an older ledger was not read as it is") }
    }),
    ("corrupt fails closed", {
        let s = ledger("corrupt")
        try FileManager.default.createDirectory(atPath: dir(s), withIntermediateDirectories: true)
        try Data("{\"version\":1".utf8).write(to: URL(fileURLWithPath: s.path))
        var ran = false, refused = false
        do { try s.withLock { _ in ran = true } } catch IcliError.failed { refused = true }
        try check(refused && !ran && s.clear() == nil, "corrupt ledger did not fail closed")
        try s.withLock { try check($0.failures == 0, "cleared corrupt ledger not empty") }
    }),
]
var failed = false
for (name, test) in tests { do { try test(); print("PASS \(name)") } catch { failed = true; print("FAIL \(name): \(error)") } }
exit(failed ? 1 : 0)

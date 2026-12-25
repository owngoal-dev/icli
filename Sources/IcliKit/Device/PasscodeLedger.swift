import CommonCrypto
import Darwin
import Foundation
import Security

/// Salted PBKDF2 record of rejected passcodes, guarded by flock(2) and failing closed on corruption.
public struct PasscodeLedger {
    public static let defaultPath = "/var/mobile/Library/Caches/com.icli.icli/passcode-ledger.json"
    static let iterations: UInt32 = 200_000

    public struct State {
        public var salt: Data
        public var rejected: [(digest: Data, at: Date)]
        /// The device counted the last rejection too.
        public var counted = false
        public var failures: Int { rejected.count }
        public func contains(_ digest: Data) -> Bool { rejected.contains { $0.digest == digest } }
        public mutating func recordRejected(_ digest: Data, at date: Date = Date()) { if !contains(digest) { rejected.append((digest, date)) } }
        /// Starts over when somebody has unlocked the device since the last rejection. That is so while
        /// the keybag is open, and when the device counted the rejection and no longer does.
        public mutating func startOver(lockState: Int?, failedAttempts: Int?) {
            if lockState == 0 || (counted && failedAttempts == 0) { rejected.removeAll(); counted = false }
        }
    }

    public let path: String
    public init(path: String = PasscodeLedger.defaultPath) { self.path = path }

    public func withLock<T>(_ body: (inout State) throws -> T) throws -> T {
        try withLockedFile { var s = try $0.isEmpty ? Self.fresh() : Self.decode($0); let r = try body(&s); return (r, s) }
    }
    public func clear() throws -> Int? {
        try withLockedFile { ($0.isEmpty ? 0 : (try? Self.decode($0))?.failures, try Self.fresh()) }
    }

    private func withLockedFile<T>(_ body: (Data) throws -> (T, State)) throws -> T {
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw IcliError.failed("cannot open the passcode ledger \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw IcliError.failed("cannot lock the passcode ledger \(path)") }
        // Keep root-created ledgers readable by mobile so both share one budget.
        if geteuid() == 0 { chown(dir, 501, 501); fchown(fd, 501, 501) }
        fchmod(fd, 0o600)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let (result, state) = try body(handle.readToEnd() ?? Data())
        let encoded = try Self.encode(state)
        guard ftruncate(fd, 0) == 0, lseek(fd, 0, SEEK_SET) == 0 else { throw IcliError.failed("cannot rewrite the passcode ledger \(path)") }
        try handle.write(contentsOf: encoded); fsync(fd)
        return result
    }

    public static func digest(_ passcode: [UInt8], salt: Data) -> Data {
        var output = [UInt8](repeating: 0, count: 32)
        let status = passcode.withUnsafeBufferPointer { pass in
            salt.withUnsafeBytes { s in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                    pass.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }, pass.count,
                    s.bindMemory(to: UInt8.self).baseAddress, s.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &output, output.count)
            }
        }
        precondition(status == kCCSuccess, "PBKDF2 failed")
        return Data(output)
    }

    static func fresh() throws -> State {
        var salt = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else { throw IcliError.failed("no random bytes for the passcode ledger salt") }
        return State(salt: Data(salt), rejected: [])
    }

    static func decode(_ data: Data) throws -> State {
        let corrupt = IcliError.failed("the passcode ledger is unreadable; nothing was attempted. Clear it with `icli device passcode forget --force`.")
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["version"] as? Int == 1, obj["iterations"] as? Int == Int(iterations),
              let salt = (obj["salt"] as? String).flatMap({ Data(base64Encoded: $0) }), salt.count == 16,
              let entries = obj["rejected"] as? [[String: Any]] else { throw corrupt }
        let rejected: [(digest: Data, at: Date)] = try entries.map { e in
            guard let digest = (e["digest"] as? String).flatMap({ Data(base64Encoded: $0) }), digest.count == 32,
                  let at = e["at"] as? Double else { throw corrupt }
            return (digest, Date(timeIntervalSince1970: at))
        }
        return State(salt: salt, rejected: rejected, counted: obj["counted"] as? Bool ?? false)
    }

    static func encode(_ state: State) throws -> Data {
        let object: [String: Any] = [
            "version": 1, "iterations": Int(iterations), "salt": state.salt.base64EncodedString(), "counted": state.counted,
            "rejected": state.rejected.map { ["digest": $0.digest.base64EncodedString(), "at": $0.at.timeIntervalSince1970] },
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}

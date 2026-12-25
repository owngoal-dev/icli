import Darwin
import dnssd
import Foundation

// Standalone (no IcliPrivate/Internal): compiled directly by scripts/test-system-settings.sh.
// Ported from vphone's GuestStaticNames.swift (MIT).

/// Host names this device resolves to fixed IPv4 addresses, for as long as the
/// process that registered them runs.
///
/// Each name is a LocalOnly, known-unique A record with the system's own
/// mDNSResponder, which is what it makes of an `/etc/hosts` line: a lookup
/// returns that address alone, at once, without a query on the wire or a cached
/// answer. The hosts file itself is on the sealed, read-only system volume. The
/// records end with the process, so a daemon keeps one `StaticHostNames`, gives
/// it a path to save to and calls `restore` when it starts. mDNSResponder can be
/// slow or not there yet when the names are set, and when it goes away it takes
/// the records with it. They are registered as soon as it is ready, and
/// `describe` says `registered: false` until then.
///
/// Use names that end in `.local`. mDNSResponder of macOS 27 refuses every
/// other name (kDNSServiceErr_BadParam); other systems were not tried.
///
/// Every field is touched under `lock`; the connection's replies arrive on
/// `queue`, where the connection is also closed, as dns_sd.h asks.
public final class StaticHostNames: @unchecked Sendable {
    struct Entry: Equatable {
        let address: String, names: [String]
        var json: [String: Any] { ["address": address, "names": names] }
    }

    private let savePath: String?
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "icli.static-host-names")
    private var connection: DNSServiceRef?
    private var replies: Replies?
    private var entries: [Entry] = []
    private var configured = false
    /// Counts the changes, so that an older attempt to bring names back stops.
    private var generation = 0

    /// `savePath` is a property list that `set` writes and `restore` reads.
    public init(savePath: String? = nil) { self.savePath = savePath }
    deinit { withdraw() }

    /// `{entries: [{address, names}], registered}`
    public func describe() -> [String: Any] {
        lock.withLock { ["entries": entries.map(\.json), "registered": entries.isEmpty || replies?.isConfirmed == true] }
    }
    /// There are names, but no connection that asks mDNSResponder for them.
    private var isLost: Bool { connection == nil && !entries.isEmpty }

    /// Replaces every record with `list`, `[{address, names}]` with IPv4
    /// addresses. An empty list withdraws them all. Adds `changed`. Returns
    /// after three seconds when mDNSResponder has not confirmed the names by
    /// then. After an error the names from before stay.
    @discardableResult
    public func set(_ list: [[String: Any]]) throws -> [String: Any] {
        let wanted = try Self.parse(list)
        return try lock.withLock { configured = true; return try apply(wanted, save: true) }
    }

    /// Registers the saved names again. mDNSResponder can start after the
    /// caller, so a failure is tried again every two seconds, `attempts` times
    /// in all. Does nothing once `set` was called.
    public func restore(attempts: Int = 60) {
        guard attempts > 0, let savePath, let data = FileManager.default.contents(atPath: savePath),
              let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]],
              let wanted = try? Self.parse(list), !wanted.isEmpty else { return }
        let done = lock.withLock { configured || (try? apply(wanted, save: false)) != nil }
        if !done { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in self?.restore(attempts: attempts - 1) } }
    }

    static func parse(_ list: [[String: Any]]) throws -> [Entry] {
        try list.map { item in
            guard let address = item["address"] as? String, addressBytes(address) != nil,
                  let names = item["names"] as? [String], !names.isEmpty, names.allSatisfy(isHostName)
            else { throw IcliError.failed("entries must be [{address, names}] with an IPv4 address and plain host names") }
            return Entry(address: address, names: names)
        }
    }
    private static func isHostName(_ name: String) -> Bool {
        name.utf8.count <= 253 && name.range(of: "^[A-Za-z0-9-]{1,63}(\\.[A-Za-z0-9-]{1,63})*\\.?\\z", options: .regularExpression) != nil
    }
    private static func addressBytes(_ text: String) -> [UInt8]? {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1 ? withUnsafeBytes(of: address.s_addr) { Array($0) } : nil
    }

    // MARK: Records

    /// mDNSResponder did not take a record or a connection.
    private struct Refusal: Error {
        let code: DNSServiceErrorType, what: String
        /// It is not running or went away, so the same request can succeed later.
        var isAbsence: Bool { [kDNSServiceErr_ServiceNotRunning, kDNSServiceErr_DefunctConnection, kDNSServiceErr_Timeout].contains(Int(code)) }
        var error: IcliError {
            let hint = code == kDNSServiceErr_BadParam ? " Use names that end in .local." : ""
            return .unavailable("mDNSResponder did not take \(what) (DNSServiceError \(code)).\(hint)")
        }
    }

    /// What mDNSResponder said about each record: one reply for every record.
    private final class Replies: @unchecked Sendable {
        let arrived = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var missing: Int
        private var refusal: DNSServiceErrorType?, lost: (@Sendable () -> Void)?
        init(expected: Int) { missing = expected }
        var error: DNSServiceErrorType? { lock.withLock { refusal } }
        var isConfirmed: Bool { lock.withLock { refusal == nil && missing <= 0 } }
        func add(_ code: DNSServiceErrorType) {
            let notify = lock.withLock { () -> (@Sendable () -> Void)? in
                missing -= 1
                guard code != kDNSServiceErr_NoError else { return nil }
                refusal = refusal ?? code
                defer { lost = nil }
                return lost
            }
            arrived.signal(); notify?()
        }
        /// `action` runs once, at the first error from now on or at once when there was one.
        func onLoss(_ action: @escaping @Sendable () -> Void) {
            let already = lock.withLock { () -> Bool in if refusal == nil { lost = action }; return refusal != nil }
            if already { action() }
        }
    }

    private func apply(_ wanted: [Entry], save: Bool) throws -> [String: Any] {
        // An error after the names were in place means that mDNSResponder went
        // away and took the records with it.
        let changed = wanted != entries || replies?.error != nil || isLost
        if changed {
            let before = entries, waiting = isLost
            withdraw()
            do { if !wanted.isEmpty { try register(wanted) } }
            catch let refusal as Refusal where refusal.isAbsence {
                entries = wanted
                registerLater(wanted, generation: generation + 1, attempts: 60)
            } catch {
                if !before.isEmpty, waiting || (try? register(before)) == nil {
                    entries = before
                    if !waiting { registerLater(before, generation: generation, attempts: 60) }
                }
                throw (error as? Refusal)?.error ?? error
            }
            generation += 1
        }
        if save { try self.save(wanted) }
        return ["entries": entries.map(\.json), "changed": changed]
    }

    /// Closing the connection withdraws every record registered on it.
    private func withdraw() {
        if let connection { queue.sync { DNSServiceRefDeallocate(connection) } }
        connection = nil; replies = nil; entries = []
    }

    /// Throws only what mDNSResponder refuses. Records that it has not confirmed
    /// after three seconds stay on the connection, where it takes them later.
    private func register(_ wanted: [Entry]) throws {
        func check(_ error: DNSServiceErrorType, _ what: String) throws {
            if error != kDNSServiceErr_NoError { throw Refusal(code: error, what: what) }
        }
        var created: DNSServiceRef?
        try check(DNSServiceCreateConnection(&created), "a connection")
        guard let created else { throw Refusal(code: DNSServiceErrorType(kDNSServiceErr_Unknown), what: "a connection") }
        let records = wanted.flatMap { entry in entry.names.map { (name: $0, address: Self.addressBytes(entry.address) ?? []) } }
        let replies = Replies(expected: records.count)
        do {
            for (name, address) in records {
                var record: DNSRecordRef?
                try check(DNSServiceRegisterRecord(
                    created, &record, DNSServiceFlags(kDNSServiceFlagsKnownUnique), kDNSServiceInterfaceIndexLocalOnly,
                    name.hasSuffix(".") ? name : name + ".", UInt16(kDNSServiceType_A), UInt16(kDNSServiceClass_IN), UInt16(address.count), address, 120,
                    { _, _, _, error, context in
                        if let context { Unmanaged<Replies>.fromOpaque(context).takeUnretainedValue().add(error) }
                    }, Unmanaged.passUnretained(replies).toOpaque()), name)
            }
        } catch { DNSServiceRefDeallocate(created); throw error }
        // From here on the queue owns the connection, and `replies` lives as long as it.
        (connection, self.replies) = (created, replies)
        do {
            try check(DNSServiceSetDispatchQueue(created, queue), "the connection")
            let deadline = DispatchTime.now() + 3
            for _ in records where replies.arrived.wait(timeout: deadline) == .timedOut { break }
            try check(replies.error ?? DNSServiceErrorType(kDNSServiceErr_NoError), "the names")
        } catch { withdraw(); throw error }
        entries = wanted
        replies.onLoss { [weak self, weak replies] in
            guard let self, let replies else { return }
            // Not on `queue`: closing the connection waits for it.
            DispatchQueue.global(qos: .utility).async { self.registerAgain(wanted, after: replies) }
        }
    }

    private func registerAgain(_ wanted: [Entry], after lost: Replies) {
        let current = lock.withLock { () -> Int? in
            guard replies === lost else { return nil }
            withdraw(); entries = wanted; return generation
        }
        if let current { registerAgain(wanted, generation: current, attempts: 60) }
    }
    private func registerAgain(_ wanted: [Entry], generation expected: Int, attempts: Int) {
        let done = lock.withLock { () -> Bool in
            if generation != expected || (try? register(wanted)) != nil { return true }
            entries = wanted // a failed attempt clears them
            return false
        }
        if !done, attempts > 1 { registerLater(wanted, generation: expected, attempts: attempts - 1) }
    }
    private func registerLater(_ wanted: [Entry], generation: Int, attempts: Int) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in self?.registerAgain(wanted, generation: generation, attempts: attempts) }
    }

    private func save(_ entries: [Entry]) throws {
        guard let savePath else { return }
        do {
            if entries.isEmpty {
                if FileManager.default.fileExists(atPath: savePath) { try FileManager.default.removeItem(atPath: savePath) }
                return
            }
            let data = try PropertyListSerialization.data(fromPropertyList: entries.map(\.json), format: .binary, options: 0)
            try FileManager.default.createDirectory(atPath: (savePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: savePath), options: .atomic)
        } catch { throw IcliError.failed("the names are registered, but \(savePath) was not written: \(error.localizedDescription)") }
    }
}

/// Registers the names, looks each one up through the system resolver, and
/// keeps them for `seconds`. `resolved` has the IPv4 addresses each name gave.
public func holdStaticHostNames(_ entries: [[String: Any]], seconds: TimeInterval) throws -> [String: Any] {
    guard seconds.isFinite, (0 ... 86_400).contains(seconds) else { throw IcliError.failed("seconds must be between 0 and 86400") }
    let end = ProcessInfo.processInfo.systemUptime + seconds, names = StaticHostNames()
    var result = try names.set(entries)
    guard names.describe()["registered"] as? Bool == true else { throw IcliError.unavailable("mDNSResponder did not confirm the names within 3 seconds.") }
    let hosts = (result["entries"] as? [[String: Any]] ?? []).flatMap { $0["names"] as? [String] ?? [] }
    result["resolved"] = Dictionary(hosts.map { ($0, resolveIPv4($0, timeout: 5)) }, uniquingKeysWith: { $1 })
    result["seconds"] = seconds
    Thread.sleep(forTimeInterval: max(0, end - ProcessInfo.processInfo.systemUptime))
    _ = try names.set([])
    return result
}

/// getaddrinfo has no time limit of its own, so it runs on another thread.
private func resolveIPv4(_ host: String, timeout: TimeInterval) -> [String] {
    final class Answer: @unchecked Sendable { let lock = NSLock(), done = DispatchSemaphore(value: 0); var addresses: [String] = [] }
    let answer = Answer()
    DispatchQueue.global(qos: .userInitiated).async {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_INET; hints.ai_socktype = SOCK_STREAM
        if getaddrinfo(host, nil, &hints, &list) == 0, let first = list {
            let found = sequence(first: first, next: { $0.pointee.ai_next }).compactMap { info -> String? in
                var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard let address = info.pointee.ai_addr,
                      getnameinfo(address, info.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(cString: text)
            }
            freeaddrinfo(first)
            answer.lock.withLock { answer.addresses = found }
        }
        answer.done.signal()
    }
    _ = answer.done.wait(timeout: .now() + timeout)
    return answer.lock.withLock { answer.addresses }
}

import CryptoKit
import Foundation
import Security

// Standalone (no IcliPrivate/Internal): compiled directly by scripts/test-system-settings.sh.
// Ported from vphone's GuestTrustStore.swift (MIT).

/// The roots added to this device's trust store: `{anchors: [{sha256, subject}], count}`.
/// The roots that come with the system are not among them.
public func trustedRoots() throws -> [String: Any] {
    let anchors = try TrustStore.list(TrustStore.live()).map { ["sha256": $0.sha256, "subject": $0.subject] }
    return ["anchors": anchors, "count": anchors.count]
}

/// Makes one PEM certificate a trusted root for every app on the device.
/// Installing a root that is there already succeeds. trustd writes the user or
/// the admin domain; where one trustd serves both, they are the same store.
/// Needs the modify-anchor-certificates entitlement.
public func installTrustedRoot(pem: String, admin: Bool = false) throws -> [String: Any] {
    let domain = admin ? TrustStore.Domain.admin : .user, root = try TrustStore.install(pem: pem, domain: domain, TrustStore.live())
    return ["sha256": root.sha256, "subject": root.subject, "domain": domain.name]
}

/// Removes the added root whose certificate has this SHA-256, 64 hex digits as
/// `trustedRoots` lists it.
public func removeTrustedRoot(sha256: String) throws -> [String: Any] {
    try TrustStore.remove(sha256: sha256, TrustStore.live())
    return ["removed": true, "sha256": sha256.lowercased()]
}

/// Works through the trust store calls of Security.framework, which the iOS SDK
/// does not declare. trustd does the writing and keeps its caches right.
struct TrustStore {
    enum Domain: Int32, CaseIterable {
        case user = 2, admin = 3 // SecTrustStoreDomain
        var name: String { self == .user ? "user" : "admin" }
    }
    struct Root { let der: Data, certificate: SecCertificate, sha256: String, subject: String }

    static let maximumPEMBytes = 64 * 1024
    /// One change at a time: checking, writing, reading back and undoing belong together.
    private static let queue = DispatchQueue(label: "icli.trust-store")

    // Closures, so that the host test can stand in for trustd.
    let forDomain: (Int32) -> OpaquePointer?
    let set: (OpaquePointer, SecCertificate) -> OSStatus
    let remove: (OpaquePointer, SecCertificate) -> OSStatus
    let copyAll: (OpaquePointer) -> (status: OSStatus, contents: CFArray?)

    static func live() throws -> TrustStore {
        typealias ForDomain = @convention(c) (Int32) -> OpaquePointer?
        typealias SetSettings = @convention(c) (OpaquePointer?, SecCertificate, CFTypeRef?) -> OSStatus
        typealias Remove = @convention(c) (OpaquePointer?, SecCertificate) -> OSStatus
        typealias CopyAll = @convention(c) (OpaquePointer?, UnsafeMutablePointer<CFArray?>) -> OSStatus
        func symbol(_ name: String) throws -> UnsafeMutableRawPointer {
            guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { // RTLD_DEFAULT
                throw IcliError.unavailable("This system's Security framework has no \(name).")
            }
            return pointer
        }
        let forDomain = try unsafeBitCast(symbol("SecTrustStoreForDomain"), to: ForDomain.self)
        let set = try unsafeBitCast(symbol("SecTrustStoreSetTrustSettings"), to: SetSettings.self)
        let remove = try unsafeBitCast(symbol("SecTrustStoreRemoveCertificate"), to: Remove.self)
        let copyAll = try unsafeBitCast(symbol("SecTrustStoreCopyAll"), to: CopyAll.self)
        return TrustStore(
            forDomain: { forDomain($0) }, set: { set($0, $1, nil) }, remove: { remove($0, $1) },
            copyAll: { store in var out: CFArray?; let status = copyAll(store, &out); return (status, out) })
    }

    // MARK: Operations

    /// The roots of every domain this system has, each once.
    static func list(_ api: TrustStore) throws -> [Root] {
        try queue.sync { var seen = Set<String>(); return try api.stores().flatMap(\.roots).filter { seen.insert($0.sha256).inserted } }
    }

    /// All or nothing: the root is read back after the write, and one that this
    /// call added is taken out again when anything went wrong.
    static func install(pem: String, domain: Domain, _ api: TrustStore) throws -> Root {
        try queue.sync {
            let root = try root(pem: pem)
            guard let store = api.forDomain(domain.rawValue) else { throw IcliError.unavailable("The \(domain.name) trust store is unavailable.") }
            let before = try api.roots(in: store).contains { $0.sha256 == root.sha256 }
            let status = api.set(store, root.certificate)
            let reason: String
            do {
                let present = try api.roots(in: store).contains { $0.sha256 == root.sha256 }
                if status == errSecSuccess, present { return root }
                reason = status == errSecSuccess ? "trustd accepted the certificate, but the trust store does not list it" : "SecTrustStoreSetTrustSettings: \(text(status))"
            } catch let error as IcliError { reason = error.message }
            let undone = before ? errSecSuccess : api.remove(store, root.certificate)
            throw IcliError.failed("The certificate was not installed in the \(domain.name) trust store. \(reason)."
                + (undone == errSecSuccess ? "" : " Taking it out again failed as well (\(text(undone))), so it may still be there; check the list."))
        }
    }

    static func remove(sha256 text: String, _ api: TrustStore) throws {
        let sha256 = text.lowercased()
        guard sha256.range(of: "^[0-9a-f]{64}\\z", options: .regularExpression) != nil else { throw IcliError.failed("sha256 must be 64 hex digits: \(text)") }
        try queue.sync {
            let holding = try api.stores().compactMap { store in store.roots.first { $0.sha256 == sha256 }.map { (store.handle, $0.certificate) } }
            guard !holding.isEmpty else { throw IcliError.failed("no added root has the SHA-256 \(sha256)") }
            for (store, certificate) in holding {
                // Where the domains share one store, the first removal did it all.
                guard try api.roots(in: store).contains(where: { $0.sha256 == sha256 }) else { continue }
                let status = api.remove(store, certificate)
                guard status == errSecSuccess else { throw IcliError.failed("The certificate was not removed. SecTrustStoreRemoveCertificate: \(self.text(status)).") }
                guard try !api.roots(in: store).contains(where: { $0.sha256 == sha256 })
                else { throw IcliError.failed("trustd accepted the removal, but the trust store still lists the certificate.") }
            }
        }
    }

    // MARK: Reading

    /// Every domain this system has. One that is there but cannot be read is an error.
    private func stores() throws -> [(handle: OpaquePointer, roots: [Root])] {
        var found: [(OpaquePointer, [Root])] = [], failure: Error?
        for domain in Domain.allCases {
            guard let store = forDomain(domain.rawValue) else { continue }
            do { try found.append((store, roots(in: store))) } catch let error as IcliError {
                guard case .unavailable = error else { throw error }
                failure = failure ?? error
            }
        }
        if found.isEmpty { throw failure ?? IcliError.unavailable("The trust store is unavailable on this system.") }
        return found
    }

    private func roots(in store: OpaquePointer) throws -> [Root] {
        let (status, contents) = copyAll(store)
        if status == errSecParam { return [] } // trustd's answer for a store without certificates
        // iOS 15 gives a store for the admin domain, but none of its operations.
        if status == errSecUnimplemented { throw IcliError.unavailable("This system does not have this trust domain.") }
        guard status == errSecSuccess else { throw IcliError.failed("The trust store could not be read. SecTrustStoreCopyAll: \(Self.text(status))") }
        return try (contents as? [Any] ?? []).map { element in
            // Each element is [certificate DER, trust settings].
            guard let der = (element as? [Any])?.first as? Data, let root = Self.root(der: der)
            else { throw IcliError.failed("The trust store could not be read. SecTrustStoreCopyAll returned an entry without a certificate") }
            return root
        }
    }

    private static func root(der: Data) -> Root? {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
        // The subject is one line of a listing, so control characters become spaces.
        let subject = (SecCertificateCopySubjectSummary(certificate) as String? ?? "").unicodeScalars
            .map { $0.value <= 0x1F || $0.value == 0x7F ? " " : String($0) }.joined()
        return Root(der: der, certificate: certificate, sha256: SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined(), subject: subject)
    }

    static func root(pem: String) throws -> Root {
        let begin = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
        guard pem.utf8.count <= maximumPEMBytes else { throw IcliError.failed("the PEM text is larger than 64 KiB; pass one certificate") }
        let parts = pem.components(separatedBy: begin)
        guard parts.count == 2, let body = parts[1].range(of: end).map({ parts[1][..<$0.lowerBound] })
        else { throw IcliError.failed("pass exactly one PEM certificate, from \(begin) to \(end); got \(parts.count - 1)") }
        guard let der = Data(base64Encoded: String(body.filter { !$0.isWhitespace })), let root = root(der: der)
        else { throw IcliError.failed("the PEM text does not hold a valid X.509 certificate") }
        return root
    }

    private static func text(_ status: OSStatus) -> String { "\(SecCopyErrorMessageString(status, nil) as String? ?? "unknown error") (OSStatus \(status))" }
}

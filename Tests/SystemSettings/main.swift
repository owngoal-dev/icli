import Foundation
import Security

// Stands in for IcliSystem's IcliError.
enum IcliError: Error {
    case failed(String), unavailable(String)
    var message: String { switch self { case let .failed(text), let .unavailable(text): text } }
}
struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ ok: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String) throws { guard try ok() else { throw Fail(description: m()) } }
func refused(_ part: String, _ body: () throws -> Void) throws {
    do { try body() } catch let error as IcliError {
        return try check(error.message.contains(part), "expected a refusal with '\(part)', got '\(error.message)'")
    }
    throw Fail(description: "not refused: \(part)")
}
func same(_ left: [String: Any], _ right: [String: Any]) -> Bool { NSDictionary(dictionary: left).isEqual(to: right) }

let work = CommandLine.arguments[1]

// MARK: Network

let network = NetworkConfiguration(owner: "Icli")
let wifi: [String: Any] = ["Interface": ["DeviceName": "en0", "Type": "Ethernet"], "IPv4": ["ConfigMethod": "DHCP"], "DNS": [String: Any](), "Proxies": ["FTPPassive": 1]]
let fixed = NetworkConfiguration.Manual(address: "192.168.1.20", subnetMask: "255.255.255.0", router: "192.168.1.1", dns: ["1.1.1.1", "9.9.9.9"])

func ipv4Settings() throws {
    let services: [String: Any] = ["B": wifi, "A": ["Interface": ["DeviceName": "pdp_ip0"]], "C": "damaged", "D": ["Interface": "damaged"]]
    try check(NetworkConfiguration.serviceID(for: "en0", in: services) == "B" && NetworkConfiguration.serviceID(for: "en9", in: services) == nil, "service lookup")

    let manual = network.manual(fixed, in: wifi)
    try check(same(network.describe(manual), ["method": "manual", "managed": true, "address": "192.168.1.20", "subnet_mask": "255.255.255.0", "router": "192.168.1.1",
                                              "dns": ["1.1.1.1", "9.9.9.9"]]), "manual: \(network.describe(manual))")
    try check(same(manual["Proxies"] as? [String: Any] ?? [:], ["FTPPassive": 1]) && manual["Interface"] != nil, "manual dropped other settings of the service")
    try check(PropertyListSerialization.propertyList(manual, isValidFor: .binary), "manual is not a property list")
    try check(NetworkConfiguration.same(manual, network.manual(fixed, in: manual)), "the same settings again are a change")
    try check(NetworkConfiguration.same(network.dhcp(in: manual, force: false), wifi), "DHCP does not undo manual exactly")
    try check(same(network.describe(wifi), ["method": "dhcp", "managed": false, "dns": [String]()]), "DHCP: \(network.describe(wifi))")
    try check(NetworkConfiguration.same(network.dhcp(in: wifi, force: false), wifi) && NetworkConfiguration.same(network.dhcp(in: wifi, force: true), wifi), "DHCP on DHCP is a change")

    // An address and a DNS server that somebody typed into Settings.
    let typed: [String: Any] = ["IPv4": ["ConfigMethod": "Manual", "Addresses": ["10.0.0.5"], "SubnetMasks": ["255.0.0.0"]], "DNS": ["ServerAddresses": ["8.8.8.8"]]]
    try check(NetworkConfiguration.same(network.dhcp(in: typed, force: false), typed), "DHCP replaced settings that are not ours")
    try check(NetworkConfiguration.same(NetworkConfiguration(owner: "Other").dhcp(in: manual, force: false), manual), "DHCP undid another owner's settings")
    let forced = network.dhcp(in: typed, force: true)
    try check(same(network.describe(forced), ["method": "dhcp", "managed": false, "dns": ["8.8.8.8"]]), "forced: \(forced)")

    // The DNS settings somebody else made stay without new servers, and come back after them.
    try check(network.isForeignManual(typed) && !network.isForeignManual(manual) && !network.isForeignManual(wifi), "whose fixed address it is")
    var searching = wifi; searching["DNS"] = ["ServerAddresses": ["8.8.8.8"], "SearchDomains": ["lan"]]
    let own = network.manual(fixed, in: searching), without = NetworkConfiguration.Manual(address: "10.0.0.2", subnetMask: "255.0.0.0", router: "10.0.0.1", dns: [])
    try check(PropertyListSerialization.propertyList(own, isValidFor: .binary) && same(own["DNS"] as? [String: Any] ?? [:], ["ServerAddresses": fixed.dns, "IcliManaged": true]), "own DNS: \(own)")
    for changed in [own, network.manual(fixed, in: own), network.manual(without, in: searching), network.manual(without, in: own)] {
        try check(NetworkConfiguration.same(network.dhcp(in: changed, force: false), searching), "DHCP does not bring the DNS settings back: \(changed)")
    }
    for changed in [network.manual(without, in: searching), network.manual(without, in: own)] {
        try check(same(changed["DNS"] as? [String: Any] ?? [:], searching["DNS"] as? [String: Any] ?? [:]), "an address without DNS servers changed them: \(changed)")
    }

    // Without DNS servers there is no DNS entry to leave behind.
    var bare = wifi; bare["DNS"] = nil
    let quiet = NetworkConfiguration.Manual(address: "10.0.0.2", subnetMask: "255.255.255.252", router: "10.0.0.1", dns: [])
    try check(network.manual(quiet, in: bare)["DNS"] == nil && NetworkConfiguration.same(network.dhcp(in: network.manual(quiet, in: bare), force: false), bare), "an empty DNS entry appeared")
    // Values of the wrong type read as missing.
    try check(same(network.describe(["IPv4": ["ConfigMethod": 7, "Addresses": "x", "IcliManaged": "x"], "DNS": 3]), ["method": "", "managed": false, "dns": [String]()]), "damaged settings")

    try check(fixed.problem == nil && quiet.problem == nil, "good settings refused")
    for (address, mask, router, dns, part) in [
        ("192.168.1", "255.255.255.0", "192.168.1.1", "1.1.1.1", "address"), ("192.168.1.2", "255.0.255.0", "192.168.1.1", "1.1.1.1", "not a subnet mask"),
        ("192.168.1.2", "0.0.0.0", "192.168.1.1", "1.1.1.1", "not a subnet mask"), ("192.168.1.2", "255.255.255.0", "router", "1.1.1.1", "router"),
        ("192.168.1.2", "255.255.255.0", "192.168.1.1", "::1", "DNS server"), ("", "255.255.255.0", "192.168.1.1", "1.1.1.1", "address"),
    ] {
        let problem = NetworkConfiguration.Manual(address: address, subnetMask: mask, router: router, dns: [dns]).problem
        try check(problem?.contains(part) == true, "\(address) \(mask) \(router) \(dns): \(problem ?? "accepted")")
    }
}

func hostName() throws {
    let system: [String: Any] = ["System": ["ComputerName": "iPhone"], "Network": ["HostNames": ["LocalHostName": "iPhone"], "Other": 1]]
    let first = network.hostName("one", in: system), second = network.hostName("two", in: first)
    func report(_ system: [String: Any]) -> [String: Any] { network.describe(hostNames: NetworkConfiguration.hostNames(in: system)) }
    try check(same(report(system), ["local_host_name": "iPhone", "managed": false]), "before: \(report(system))")
    try check(same(report(second), ["local_host_name": "two", "managed": true]), "after two changes: \(report(second))")
    try check(NetworkConfiguration.same(network.hostName(nil, in: second), system), "restoring does not give the first name back")
    try check(NetworkConfiguration.same(network.hostName(nil, in: system), system), "restoring changed a name that is not ours")
    try check(NetworkConfiguration.same(NetworkConfiguration(owner: "Other").hostName(nil, in: first), first), "restoring undid another owner's name")
    // A name chosen in Settings after icli's stays, and is the one a later change comes back to.
    var renamed = second, part = renamed["Network"] as? [String: Any] ?? [:], names = part["HostNames"] as? [String: Any] ?? [:]
    names["LocalHostName"] = "chosen"; part["HostNames"] = names; renamed["Network"] = part
    let kept = network.hostName(nil, in: renamed)
    try check(same(report(renamed), ["local_host_name": "chosen", "managed": false]) && same(NetworkConfiguration.hostNames(in: kept), ["LocalHostName": "chosen"]), "restoring over a chosen name: \(kept)")
    try check(same(report(network.hostName(nil, in: network.hostName("three", in: renamed))), ["local_host_name": "chosen", "managed": false]), "a chosen name is not brought back")
    // The mark of vphone's older versions has no name beside it.
    names["IcliLocalHostName"] = nil; part["HostNames"] = names
    try check(same(report(network.hostName(nil, in: ["Network": part])), ["local_host_name": "iPhone", "managed": false]), "an older mark is not undone")
    let unnamed = network.hostName(nil, in: network.hostName("one", in: [:]))
    try check(NetworkConfiguration.hostNames(in: unnamed).isEmpty && report(unnamed)["local_host_name"] is NSNull, "a device without a name: \(unnamed)")
    for good in ["a", "iPhone-2", "0", String(repeating: "x", count: 63)] { try check(NetworkConfiguration.isHostLabel(good), "\(good) refused") }
    for bad in ["", "-a", "a-", "a.b", "a b", "a\n", "é", String(repeating: "x", count: 64)] { try check(!NetworkConfiguration.isHostLabel(bad), "\(bad.debugDescription) accepted") }
}

// MARK: Static names

func staticNames() throws {
    let good = try StaticHostNames.parse([["address": "192.0.2.7", "names": ["a.local", "B-2", "c.local."]]])
    try check(good == [.init(address: "192.0.2.7", names: ["a.local", "B-2", "c.local."])], "\(good)")
    let bad: [[String: Any]] = [[:], ["address": "192.0.2.7"], ["address": "192.0.2.7", "names": [String]()], ["address": "192.0.2.7", "names": ["a", ""]], ["address": "::1", "names": ["a"]],
                                ["address": "192.0.2", "names": ["a"]], ["address": "192.0.2.7", "names": ["a b"]], ["address": "192.0.2.7", "names": ["a..b"]],
                                ["address": "192.0.2.7", "names": [String(repeating: "x", count: 64)]], ["address": "192.0.2.7", "names": "a"]]
    for item in bad { try refused("entries must be") { _ = try StaticHostNames.parse([item]) } }
    let path = work + "/names/saved.plist", names = StaticHostNames(savePath: path)
    try check((try names.set([])["changed"] as? Bool) == false && !FileManager.default.fileExists(atPath: path), "an empty list left a file")
    names.restore(attempts: 1) // nothing saved
    try refused("seconds must be") { _ = try holdStaticHostNames([], seconds: .nan) }

    // Registers names with this Mac's mDNSResponder, for this Mac only, until the test ends.
    guard ProcessInfo.processInfo.environment["ICLI_TEST_LIVE_NAMES"] == "1" else { return }
    let host = "icli-test-\(getpid()).local", second = "icli-test-\(getpid())-b.local", entry: [String: Any] = ["address": "192.0.2.7", "names": [host, second]]
    let started = Date(), held = try holdStaticHostNames([entry], seconds: 0)
    try check((held["resolved"] as? [String: [String]]) == [host: ["192.0.2.7"], second: ["192.0.2.7"]], "resolved: \(held)")
    try check(try names.set([entry])["changed"] as? Bool == true && names.set([entry])["changed"] as? Bool == false, "the same names again are a change")
    try refused("end in .local") { try names.set([["address": "192.0.2.8", "names": ["a.local", "icli-test.example"]]]) }
    try check(same(names.describe(), ["entries": [entry], "registered": true]), "a refused change took the names away: \(names.describe())")
    let restored = StaticHostNames(savePath: path); restored.restore(attempts: 1)
    try check(same(restored.describe(), names.describe()) && same(names.describe(), ["entries": [entry], "registered": true]), "restored: \(restored.describe())")
    try check(try names.set([])["changed"] as? Bool == true && !FileManager.default.fileExists(atPath: path), "withdrawing left the file")
    print("static names: live registration checked in \(String(format: "%.2f", -started.timeIntervalSinceNow)) s")
}

// MARK: Snapshots

func snapshots() throws {
    let prefix = SnapshotPolicy.deletablePrefix, listed = ["com.apple.os.update-4EC2", prefix + "4EC2", prefix + "7A11", "com.apple.TimeMachine.2026-10-07.local"]
    try check(SnapshotPolicy.Selection(name: nil, prefix: nil).targets(in: listed) == [prefix + "4EC2", prefix + "7A11"], "every deletable one")
    try check(SnapshotPolicy.Selection(name: nil, prefix: prefix + "7").targets(in: listed) == [prefix + "7A11"], "by prefix")
    try check(SnapshotPolicy.Selection(name: prefix + "gone", prefix: nil).targets(in: listed) == [prefix + "gone"], "a name that is not listed")
    for name in ["com.apple.os.update-4EC2", "", "orig-fs"] { try refused("refusing to delete") { _ = try SnapshotPolicy.Selection(name: name, prefix: nil) } }
    for part in ["com.apple.", "", "orig-fs.disabled"] { try refused("refusing to delete") { _ = try SnapshotPolicy.Selection(name: nil, prefix: part) } }
    for name in [prefix, prefix + "a/b"] { try refused("not a snapshot name") { _ = try SnapshotPolicy.Selection(name: name, prefix: nil) } }
    try refused("not both") { _ = try SnapshotPolicy.Selection(name: prefix + "a", prefix: prefix) }
    for path in ["/", "/private/var"] { try check(SnapshotPolicy.isMountPoint(path), path) }
    for path in ["", "private/var", "/private/../System", "/./"] { try check(!SnapshotPolicy.isMountPoint(path), path) }
    for (code, reason) in [(EPERM, "not_permitted"), (EACCES, "not_permitted"), (EBUSY, "busy"), (EINVAL, "invalid_request"), (ENOTSUP, "invalid_request"), (EIO, "failed")] {
        try check(SnapshotPolicy.Failure(code).rawValue == reason, "errno \(code)")
    }
}

// MARK: Trusted roots

/// trustd as the calls see it: one store for both domains, or one for each.
final class FakeTrustd {
    var stores: [Int32: [Data]] = [:], shared = true, known: Set<Int32> = [2, 3]
    var setStatus = errSecSuccess, setApplies = true, removeStatus = errSecSuccess, removeApplies = true
    var failReads: ClosedRange<Int>?, contents: CFArray?, reads = 0, removals = 0, writes = 0

    private func key(_ handle: OpaquePointer) -> Int32 { shared ? 0 : Int32(Int(bitPattern: handle)) }
    var all: [Data] { stores.values.flatMap { $0 } }
    var api: TrustStore {
        TrustStore(
            forDomain: { self.known.contains($0) ? OpaquePointer(bitPattern: Int($0)) : nil },
            set: { store, certificate in
                self.writes += 1
                if self.setApplies { self.stores[self.key(store), default: []].append(SecCertificateCopyData(certificate) as Data) }
                return self.setStatus
            },
            remove: { store, certificate in
                self.removals += 1
                if self.removeApplies { self.stores[self.key(store)]?.removeAll { $0 == SecCertificateCopyData(certificate) as Data } }
                return self.removeStatus
            },
            copyAll: { store in
                self.reads += 1
                if self.failReads?.contains(self.reads) == true { return (errSecIO, nil) }
                if let contents = self.contents { return (errSecSuccess, contents) }
                let certificates = self.stores[self.key(store)] ?? []
                return certificates.isEmpty ? (errSecParam, nil) : (errSecSuccess, certificates.map { [$0, NSNull()] as [Any] } as CFArray)
            })
    }
}

func trustedRootStore() throws {
    let pem = try String(contentsOfFile: work + "/root.pem", encoding: .utf8), other = try String(contentsOfFile: work + "/other.pem", encoding: .utf8)
    let wanted = try String(contentsOfFile: work + "/root.sha256", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let root = try TrustStore.root(pem: pem)
    try check(root.sha256 == wanted && root.subject == "Test Root", "\(root.sha256) \(root.subject)")
    let subject = try TrustStore.root(pem: other).subject
    try check(subject == "Line Break", "control characters stay: \(subject.debugDescription)")

    for domain in TrustStore.Domain.allCases {
        for shared in [true, false] {
            let trustd = FakeTrustd(); trustd.shared = shared
            try check(TrustStore.list(trustd.api).isEmpty, "a new store is not empty")
            _ = try TrustStore.install(pem: other, domain: .admin, trustd.api)
            for _ in 0 ..< 2 { try check(TrustStore.install(pem: pem, domain: domain, trustd.api).sha256 == wanted, "installed another certificate") }
            trustd.stores = trustd.stores.mapValues { var seen = Set<Data>(); return $0.filter { seen.insert($0).inserted } }
            try check(Set(TrustStore.list(trustd.api).map(\.subject)) == ["Test Root", "Line Break"] && TrustStore.list(trustd.api).count == 2, "list, \(domain), shared \(shared)")
            try TrustStore.remove(sha256: wanted.uppercased(), trustd.api)
            try check(TrustStore.list(trustd.api).map(\.subject) == ["Line Break"], "remove, \(domain), shared \(shared)")
            try refused("no added root") { try TrustStore.remove(sha256: wanted, trustd.api) }
        }
    }
    // A write that fails or does nothing is undone, but never a root that was there before.
    var trustd = FakeTrustd(); trustd.setStatus = errSecIO
    try refused("SecTrustStoreSetTrustSettings") { _ = try TrustStore.install(pem: pem, domain: .user, trustd.api) }
    try check(trustd.all.isEmpty && trustd.removals == 1, "a failed write stayed")
    trustd = FakeTrustd(); trustd.stores[0] = [root.der]; trustd.setStatus = errSecIO; trustd.setApplies = false
    try refused("SecTrustStoreSetTrustSettings") { _ = try TrustStore.install(pem: pem, domain: .user, trustd.api) }
    try check(trustd.all == [root.der] && trustd.removals == 0, "a root from before was taken out")
    trustd = FakeTrustd(); trustd.setApplies = false
    try refused("does not list it") { _ = try TrustStore.install(pem: pem, domain: .user, trustd.api) }
    trustd = FakeTrustd(); trustd.failReads = 2 ... 2
    try refused("SecTrustStoreCopyAll") { _ = try TrustStore.install(pem: pem, domain: .user, trustd.api) }
    try check(trustd.all.isEmpty, "an unverified write stayed")
    trustd = FakeTrustd(); trustd.failReads = 2 ... 2; trustd.removeStatus = errSecIO; trustd.removeApplies = false
    try refused("may still be there") { _ = try TrustStore.install(pem: pem, domain: .user, trustd.api) }
    trustd = FakeTrustd(); trustd.failReads = 1 ... 1
    try refused("SecTrustStoreCopyAll") { _ = try TrustStore.install(pem: pem, domain: .user, trustd.api) }
    try check(trustd.writes == 0, "wrote to a store that could not be read")
    // Removal.
    trustd = FakeTrustd(); trustd.stores[0] = [root.der]; trustd.removeApplies = false
    try refused("still lists") { try TrustStore.remove(sha256: wanted, trustd.api) }
    trustd.removeStatus = errSecIO
    try refused("SecTrustStoreRemoveCertificate") { try TrustStore.remove(sha256: wanted, trustd.api) }
    // Systems that know one domain or none, and entries that are not certificates.
    trustd = FakeTrustd(); trustd.known = [2]; trustd.stores[0] = [root.der]
    try check(TrustStore.list(trustd.api).count == 1, "one domain is not enough")
    try refused("admin trust store is unavailable") { _ = try TrustStore.install(pem: pem, domain: .admin, trustd.api) }
    trustd.known = []
    try refused("unavailable") { _ = try TrustStore.list(trustd.api) }
    for contents in [[["x"]], [[Data([0, 1]), 0]], [[Any]()], ["x"]] as [[Any]] {
        trustd = FakeTrustd(); trustd.contents = contents as CFArray
        try refused("without a certificate") { _ = try TrustStore.list(trustd.api) }
    }
    // Input.
    for (text, part) in [(pem + other, "got 2"), ("", "got 0"), ("-----BEGIN CERTIFICATE-----\nQQ==\n", "exactly one"), ("-----BEGIN CERTIFICATE-----\nQQ==\n-----END CERTIFICATE-----", "valid X.509"),
                         ("-----BEGIN CERTIFICATE-----\n%%\n-----END CERTIFICATE-----", "valid X.509"), (String(repeating: "x", count: 65537), "64 KiB")] {
        try refused(part) { _ = try TrustStore.root(pem: text) }
    }
    for text in ["", "zz", String(wanted.dropLast()), wanted + "0", wanted + "\n"] { try refused("64 hex digits") { try TrustStore.remove(sha256: text, FakeTrustd().api) } }
}

// MARK: Files app storage

func filesAppStorageLookup() throws {
    let fm = FileManager.default
    let root = work + "/files-app-storage"
    try fm.createDirectory(atPath: root, withIntermediateDirectories: true)

    // Missing root directory and empty root directory both report no Files app storage.
    try refused("no storage on this device yet") { _ = try FilesAppStorage.locate(in: root + "/missing") }
    let empty = root + "/empty"
    try fm.createDirectory(atPath: empty, withIntermediateDirectories: true)
    try refused("no storage on this device yet") { _ = try FilesAppStorage.locate(in: empty) }

    // A stray regular file inside AppGroup (ENOTDIR) and unrelated containers do not break lookup.
    let unrelated = empty + "/UUID-OTHER"
    try fm.createDirectory(atPath: unrelated, withIntermediateDirectories: true)
    try Data("stray".utf8).write(to: URL(fileURLWithPath: empty + "/.DS_Store"))
    let otherPlist = try PropertyListSerialization.data(
        fromPropertyList: ["MCMMetadataIdentifier": "group.com.example.other"], format: .binary, options: 0,
    )
    try otherPlist.write(to: URL(fileURLWithPath: unrelated + "/" + FilesAppStorage.metadataFilename))
    try refused("no storage on this device yet") { _ = try FilesAppStorage.locate(in: empty) }

    // Unreadable metadata reports a permission error instead of claiming Files has no storage.
    if geteuid() != 0 {
        let denied = root + "/denied"
        let container = denied + "/UUID-DENIED"
        try fm.createDirectory(atPath: container, withIntermediateDirectories: true)
        let meta = container + "/" + FilesAppStorage.metadataFilename
        try otherPlist.write(to: URL(fileURLWithPath: meta))
        try check(chmod(meta, 0) == 0, "chmod 000 metadata plist")
        defer { _ = chmod(meta, 0o644) }
        try refused("MobileContainerManager") { _ = try FilesAppStorage.locate(in: denied) }

        let unreadableDir = root + "/denied-dir"
        try fm.createDirectory(atPath: unreadableDir, withIntermediateDirectories: true)
        try check(chmod(unreadableDir, 0) == 0, "chmod 000 groups dir")
        defer { _ = chmod(unreadableDir, 0o755) }
        try refused("MobileContainerManager") { _ = try FilesAppStorage.locate(in: unreadableDir) }
    }

    // Valid LocalStorage container resolves to its File Provider Storage path.
    let target = empty + "/UUID-FILES"
    try fm.createDirectory(atPath: target, withIntermediateDirectories: true)
    let filesPlist = try PropertyListSerialization.data(
        fromPropertyList: ["MCMMetadataIdentifier": FilesAppStorage.localStorageIdentifier], format: .binary, options: 0,
    )
    try filesPlist.write(to: URL(fileURLWithPath: target + "/" + FilesAppStorage.metadataFilename))
    try check(FilesAppStorage.locate(in: empty) == target + "/" + FilesAppStorage.storageSubpath, "matched LocalStorage container")
}

do {
    for (name, test) in [("IPv4 settings", ipv4Settings), ("host name", hostName), ("static names", staticNames), ("snapshot policy", snapshots), ("trusted roots", trustedRootStore), ("Files app storage", filesAppStorageLookup)] {
        do { try test() } catch { throw Fail(description: "\(name): \((error as? IcliError)?.message ?? "\(error)")") }
        print("\(name): all checks passed")
    }
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

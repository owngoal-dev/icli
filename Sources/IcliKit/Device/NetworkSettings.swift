import Foundation
import IcliPrivate

/// configd's network preferences, open for reading or, once locked, for a change.
private final class NetworkPreferences {
    private let handle: UnsafeMutableRawPointer

    init() throws {
        var status: Int32 = 0
        guard let handle = icli_network_preferences_open(&status) else { throw Self.error(status, "SCPreferencesCreate") }
        self.handle = handle
    }
    deinit { icli_network_preferences_close(handle) }

    /// Waits a few seconds for whoever is changing the preferences now.
    func lock() throws {
        var status: Int32 = 0
        _ = try poll(timeout: 5) { () -> Bool? in
            status = icli_network_preferences_lock(handle)
            return status == 3002 ? nil : true // kSCStatusPrefsBusy
        }
        guard status == 0 else { throw Self.error(status, "SCPreferencesLock") }
    }
    subscript(key: String) -> [String: Any] { icli_network_preferences_copy(handle, key as CFString) as? [String: Any] ?? [:] }
    func store(_ value: [String: Any], for key: String) throws {
        var step: UnsafePointer<CChar>?
        let status = icli_network_preferences_store(handle, key as CFString, value as CFDictionary, &step)
        guard status == 0 else { throw Self.error(status, step.map { String(cString: $0) } ?? "SCPreferences") }
    }

    private static func error(_ status: Int32, _ step: String) -> IcliError {
        if status == IcliNetworkPreferencesUnavailable.rawValue { return .unavailable("configd's network preferences are unavailable on this system.") }
        let reason = icli_network_error_text(status).map { String(cString: $0) } ?? "no reason given"
        let hint = status == 1003 // kSCStatusAccessError
            ? " Changing network settings needs the com.apple.SystemConfiguration.SCPreferences-write-access entitlement. Try again as root." : ""
        return .failed("\(step) failed: \(reason) (SCError \(status)).\(hint)")
    }
}

private func validateNetworkSettings(interface: String, owner: String) throws {
    try ensure(!interface.isEmpty && interface.utf8.count <= 15 && interface.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }, "Provide a network interface name.")
    try ensure(!owner.isEmpty, "the owner of the settings must not be empty")
}
private func networkService(_ interface: String, in services: [String: Any]) throws -> (id: String, settings: [String: Any]) {
    guard let id = NetworkConfiguration.serviceID(for: interface, in: services), let settings = services[id] as? [String: Any]
    else { throw IcliError.failed("no network service for \(interface)") }
    return (id, settings)
}
private func ipv4Report(_ interface: String, _ id: String, _ settings: [String: Any], owner: String) -> [String: Any] {
    var report = NetworkConfiguration(owner: owner).describe(settings)
    report["interface"] = interface; report["service"] = id
    return report
}

/// An interface's IPv4 settings in configd's preferences: `{interface, service,
/// method, managed, address?, subnet_mask?, router?, dns}`, with `method`
/// `manual` or `dhcp`. `active` holds the addresses in use now, the ones a DHCP
/// server gave included, and is missing while the interface has none.
///
/// `managed` says that the settings were written here for `owner`. A host that
/// wants to keep its marks apart from those of others passes a name of its own.
public func networkIPv4(interface: String = "en0", owner: String = "Icli") throws -> [String: Any] {
    try validateNetworkSettings(interface: interface, owner: owner)
    let (id, settings) = try networkService(interface, in: NetworkPreferences()["NetworkServices"])
    var report = ipv4Report(interface, id, settings, owner: owner)
    func state(_ entity: String) -> [String: Any]? { icli_network_state_copy("State:/Network/Service/\(id)/\(entity)" as CFString) as? [String: Any] }
    if let ipv4 = state("IPv4") { report["active"] = NetworkConfiguration.addresses(ipv4, dns: state("DNS")) }
    return report
}

private func changeNetworkIPv4(
    _ interface: String, owner: String, _ change: (NetworkConfiguration, [String: Any]) throws -> [String: Any]) throws -> [String: Any] {
    try validateNetworkSettings(interface: interface, owner: owner)
    let preferences = try NetworkPreferences()
    try preferences.lock()
    var services = preferences["NetworkServices"]
    let (id, before) = try networkService(interface, in: services), after = try change(NetworkConfiguration(owner: owner), before)
    let changed = !NetworkConfiguration.same(before, after)
    if changed { services[id] = after; try preferences.store(services, for: "NetworkServices") }
    return ipv4Report(interface, id, after, owner: owner).merging(["changed": changed]) { $1 }
}

/// Gives the interface a fixed address. It applies at once and stays over a
/// restart. Without `dns` the DNS settings stay as they are. An address that
/// `owner` did not set, such as one typed into Settings, is replaced only with
/// `force`. Answers what networkIPv4 does, without `active`, and `changed`.
public func setNetworkIPv4Manual(
    interface: String = "en0", address: String, subnetMask: String, router: String, dns: [String] = [], force: Bool = false,
    owner: String = "Icli") throws -> [String: Any] {
    let settings = NetworkConfiguration.Manual(address: address, subnetMask: subnetMask, router: router, dns: dns)
    if let problem = settings.problem { throw IcliError.failed(problem) }
    return try changeNetworkIPv4(interface, owner: owner) { configuration, service in
        guard force || !configuration.isForeignManual(service) else { throw IcliError.forceRequired("replace a fixed address that was set in another way") }
        return configuration.manual(settings, in: service)
    }
}

/// Puts the interface on DHCP, with the DNS settings from before. Manual settings that `owner` did not write,
/// such as an address typed into Settings, are left alone and reported with
/// `changed: false`, unless `force` is set.
public func setNetworkIPv4DHCP(interface: String = "en0", force: Bool = false, owner: String = "Icli") throws -> [String: Any] {
    try changeNetworkIPv4(interface, owner: owner) { $0.dhcp(in: $1, force: force) }
}

/// The name the device announces as `<name>.local`: `{local_host_name, managed}`.
public func networkHostName(owner: String = "Icli") throws -> [String: Any] {
    try ensure(!owner.isEmpty, "the owner of the settings must not be empty")
    return try NetworkConfiguration(owner: owner).describe(hostNames: NetworkConfiguration.hostNames(in: NetworkPreferences()["System"]))
}

/// Changes the name the device announces as `<name>.local`; nil puts back the
/// one `owner` replaced and leaves any other alone. Adds `changed`.
public func setNetworkHostName(_ name: String?, owner: String = "Icli") throws -> [String: Any] {
    try ensure(!owner.isEmpty, "the owner of the settings must not be empty")
    try ensure(name.map(NetworkConfiguration.isHostLabel) ?? true, "a host name is 1-63 letters, digits and hyphens, without a hyphen at either end")
    let configuration = NetworkConfiguration(owner: owner), preferences = try NetworkPreferences()
    try preferences.lock()
    let before = preferences["System"], after = configuration.hostName(name, in: before)
    let changed = !NetworkConfiguration.same(before, after)
    if changed { try preferences.store(after, for: "System") }
    return configuration.describe(hostNames: NetworkConfiguration.hostNames(in: after)).merging(["changed": changed]) { $1 }
}

import Darwin
import Foundation

// Standalone (no IcliPrivate/Internal): compiled directly by scripts/test-system-settings.sh.
// Ported from vphone's vphoned_network.m (MIT).
/// What the network settings change in configd's preferences, as plain
/// dictionaries: the services under `NetworkServices` and the names under
/// `System/Network/HostNames`.
struct NetworkConfiguration {
    typealias Dictionary = [String: Any]
    /// Settings written here carry `<owner>Managed`, and a replaced host name is
    /// kept under `<owner>OriginalLocalHostName`. Only marked ones are undone.
    let owner: String
    private var managedKey: String { owner + "Managed" }
    private var originalNameKey: String { owner + "OriginalLocalHostName" }

    struct Manual {
        var address: String, subnetMask: String, router: String, dns: [String]
        /// Why these are not usable settings, or nil when they are.
        var problem: String? {
            for (name, value) in [("address", address), ("subnet mask", subnetMask), ("router", router)] + dns.map({ ("DNS server", $0) })
                where NetworkConfiguration.ipv4(value) == nil { return "the \(name) must be a dotted IPv4 address: \(value)" }
            // A mask is ones and then zeros, so its complement plus one is a power of two.
            let hostBits = ~(NetworkConfiguration.ipv4(subnetMask) ?? 0)
            return hostBits & (hostBits &+ 1) == 0 && hostBits != .max ? nil : "not a subnet mask: \(subnetMask)"
        }
    }

    static func ipv4(_ text: String) -> UInt32? {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1 ? UInt32(bigEndian: address.s_addr) : nil
    }

    // MARK: IPv4

    static func serviceID(for interface: String, in services: Dictionary) -> String? {
        services.keys.sorted().first { ((services[$0] as? Dictionary)?["Interface"] as? Dictionary)?["DeviceName"] as? String == interface }
    }

    func describe(_ service: Dictionary) -> Dictionary {
        let ipv4 = service["IPv4"] as? Dictionary ?? [:], method = ipv4["ConfigMethod"] as? String ?? ""
        return Self.addresses(ipv4, dns: service["DNS"] as? Dictionary).merging([
            "method": ["Manual": "manual", "DHCP": "dhcp"][method] ?? method, "managed": marked(ipv4),
        ]) { $1 }
    }

    /// The addresses of an IPv4 and a DNS dictionary, which the preferences and
    /// the dynamic store write the same way.
    static func addresses(_ ipv4: Dictionary, dns: Dictionary?) -> Dictionary {
        var out: Dictionary = ["dns": dns?["ServerAddresses"] as? [String] ?? []]
        out["address"] = (ipv4["Addresses"] as? [String])?.first
        out["subnet_mask"] = (ipv4["SubnetMasks"] as? [String])?.first
        out["router"] = ipv4["Router"] as? String
        return out
    }

    func manual(_ settings: Manual, in service: Dictionary) -> Dictionary {
        let ipv4: Dictionary = [
            "ConfigMethod": "Manual", "Addresses": [settings.address], "SubnetMasks": [settings.subnetMask],
            "Router": settings.router, managedKey: true,
        ]
        return replacing(service, ipv4: ipv4, dns: settings.dns.isEmpty ? [:] : ["ServerAddresses": settings.dns, managedKey: true])
    }

    /// The service on DHCP. Manual settings without the mark are somebody
    /// else's, such as an address typed into Settings: they stay unless `force`.
    func dhcp(in service: Dictionary, force: Bool) -> Dictionary {
        let ipv4 = service["IPv4"] as? Dictionary ?? [:], dns = service["DNS"] as? Dictionary ?? [:]
        guard marked(ipv4) || (force && ipv4["ConfigMethod"] as? String != "DHCP") else { return service }
        return replacing(service, ipv4: ["ConfigMethod": "DHCP"], dns: marked(dns) ? [:] : dns)
    }

    private func marked(_ settings: Dictionary) -> Bool { settings[managedKey] as? Bool ?? false }
    private func replacing(_ service: Dictionary, ipv4: Dictionary, dns: Dictionary) -> Dictionary {
        var service = service
        service["IPv4"] = ipv4
        if service["DNS"] != nil || !dns.isEmpty { service["DNS"] = dns }
        return service
    }

    // MARK: Host name

    static func isHostLabel(_ name: String) -> Bool {
        name.range(of: "^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\z", options: .regularExpression) != nil
    }

    static func hostNames(in system: Dictionary) -> Dictionary { (system["Network"] as? Dictionary)?["HostNames"] as? Dictionary ?? [:] }

    func describe(hostNames names: Dictionary) -> Dictionary {
        ["local_host_name": names["LocalHostName"] as? String ?? NSNull(), "managed": names[originalNameKey] != nil]
    }

    /// `System` with the host name replaced, or with nil the replaced one put back.
    func hostName(_ name: String?, in system: Dictionary) -> Dictionary {
        var system = system, network = system["Network"] as? Dictionary ?? [:], names = Self.hostNames(in: system)
        if let name {
            if names[originalNameKey] == nil { names[originalNameKey] = names["LocalHostName"] as? String ?? "" }
            names["LocalHostName"] = name
        } else if let original = names.removeValue(forKey: originalNameKey) as? String {
            names["LocalHostName"] = original.isEmpty ? nil : original
        } else { return system }
        network["HostNames"] = names; system["Network"] = network
        return system
    }

    static func same(_ left: Dictionary, _ right: Dictionary) -> Bool { NSDictionary(dictionary: left).isEqual(to: right) }
}

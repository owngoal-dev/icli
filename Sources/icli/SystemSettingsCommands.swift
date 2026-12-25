import ArgumentParser
import Foundation
import IcliKit

extension Net {
    struct IPv4: ParsableCommand {
        static let configuration = cfg("IPv4 settings of an interface: DHCP or a fixed address", commandName: "ipv4", subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand {
            static let configuration = cfg("The stored settings, and under 'active' the addresses in use now")
            @OptionGroup var output: OutputOptions; @Option var interface: String = "en0"
            func run() { emitLocked(output) { try networkIPv4(interface: interface) } }
        }
        struct Set: ParsableCommand {
            static let configuration = cfg("Store and apply settings; run it as root", subcommands: [Manual.self, DHCP.self])
            struct Manual: ParsableCommand {
                static let configuration = cfg(
                    "Give the interface a fixed address",
                    discussion: "It applies at once, which ends connections over the old address, and stays over a restart. Without --dns the DNS settings stay as they are. 'net ipv4 set dhcp' goes back to DHCP and to the DNS settings from before."
                )
                @OptionGroup var output: OutputOptions; @Option var interface: String = "en0"
                @Option(help: "Address, such as 192.168.1.20") var address: String
                @Option(help: "Subnet mask, such as 255.255.255.0") var subnetMask: String
                @Option(help: "Address of the router") var router: String
                @Option(help: "Address of a DNS server; repeat for more than one") var dns: [String] = []
                @Flag(help: "Also replace a fixed address that icli did not set, such as one typed into Settings.") var force = false
                func run() { emitLocked(output) { try setNetworkIPv4Manual(interface: interface, address: address, subnetMask: subnetMask, router: router, dns: dns, force: force) } }
            }
            struct DHCP: ParsableCommand {
                static let configuration = cfg("Go back to DHCP from the fixed address icli set", commandName: "dhcp")
                @OptionGroup var output: OutputOptions; @Option var interface: String = "en0"
                @Flag(help: "Also replace a fixed address that icli did not set, such as one typed into Settings.") var force = false
                func run() { emitLocked(output) { try setNetworkIPv4DHCP(interface: interface, force: force) } }
            }
        }
    }
    struct Hostname: ParsableCommand {
        static let configuration = cfg("The name the device announces as <name>.local", subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try networkHostName() } } }
        struct Set: ParsableCommand {
            static let configuration = cfg("Change the name, or put back the one icli replaced; run it as root")
            @OptionGroup var output: OutputOptions
            @Argument(help: "1-63 letters, digits and hyphens") var name: String?
            @Flag(help: "Put back the name from before icli changed it.") var restore = false
            func run() {
                emitLocked(output) {
                    try ensure(restore != (name != nil), "pass a name or --restore")
                    return try setNetworkHostName(name)
                }
            }
        }
    }
    struct StaticNames: ParsableCommand {
        static let configuration = cfg(
            "Make .local names resolve to fixed IPv4 addresses while this command runs", commandName: "static-names",
            discussion: "Registers the names, which should end in .local, with mDNSResponder for this device only, looks each one up and keeps them for --seconds. They end with the command.\n\nExample:\n  icli net static-names 192.0.2.7=printer.local,scanner.local --seconds 60"
        )
        @OptionGroup var output: OutputOptions
        @Argument(help: "ADDRESS=NAME[,NAME...]") var entries: [String]
        @Option(help: "How long to keep the names, up to 86400 seconds") var seconds: Double = 5
        func run() {
            emitLocked(output) {
                try holdStaticHostNames(entries.map { entry in
                    let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
                    try ensure(parts.count == 2, "expected ADDRESS=NAME[,NAME...]: \(entry)")
                    return ["address": parts[0], "names": parts[1].split(separator: ",", omittingEmptySubsequences: false).map(String.init)]
                }, seconds: seconds)
            }
        }
    }
}

extension FS {
    struct Snapshots: ParsableCommand {
        static let configuration = cfg("APFS snapshots of a volume; run it as root", subcommands: [List.self, Delete.self])
        struct List: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Option(help: "Where the volume is mounted") var mount: String = "/"
            func run() { emitLocked(output) { try apfsSnapshots(mount: mount) } }
        }
        struct Delete: ParsableCommand {
            static let configuration = cfg(
                "Delete the snapshots a jailbreak left behind, orig-fs.disabled.rn-*",
                discussion: "Without --name or --prefix it deletes all of them. No other snapshot can be deleted: the device may start from it."
            )
            @OptionGroup var output: OutputOptions; @Option(help: "Where the volume is mounted") var mount: String = "/"
            @Option(help: "Delete only this snapshot") var name: String?
            @Option(help: "Delete only snapshots that start with this") var prefix: String?
            @Flag(help: "Confirm the deletion; required to run this command.") var force = false
            func run() {
                emitLocked(output) {
                    guard force else { throw IcliError.forceRequired("delete APFS snapshots of \(mount)") }
                    return try deleteAPFSSnapshots(mount: mount, name: name, prefix: prefix)
                }
            }
        }
    }
}

extension Sec {
    struct CA: ParsableCommand {
        static let configuration = cfg("Trusted root certificates added to this device", commandName: "ca", subcommands: [List.self, Install.self, Remove.self])
        struct List: ParsableCommand {
            static let configuration = cfg("SHA-256 and subject of each added root; the system's own are not listed")
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try trustedRoots() } }
        }
        struct Install: ParsableCommand {
            static let configuration = cfg(
                "Trust one PEM certificate as a root",
                discussion: "Every app that uses the system's trust checks then accepts servers with a certificate it signed. Install only a root whose key you control."
            )
            @OptionGroup var output: OutputOptions; @Argument(help: "PEM file, or - for stdin") var path: String
            @Flag(help: "Write the admin instead of the user trust domain.") var admin = false
            func run() {
                emitLocked(output) {
                    let limit = 64 * 1024
                    if path == "-" { return try installTrustedRoot(pem: String(decoding: readStdin(maxBytes: limit), as: UTF8.self), admin: admin) }
                    let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
                    defer { try? file.close() }
                    return try installTrustedRoot(pem: String(decoding: file.read(upToCount: limit + 1) ?? Data(), as: UTF8.self), admin: admin)
                }
            }
        }
        struct Remove: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Argument(help: "SHA-256 of the certificate, as 'sec ca list' shows it") var sha256: String
            @Flag(help: "Confirm the removal; required to run this command.") var force = false
            func run() {
                emitLocked(output) {
                    guard force else { throw IcliError.forceRequired("remove a trusted root") }
                    return try removeTrustedRoot(sha256: sha256)
                }
            }
        }
    }
}

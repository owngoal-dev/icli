import ArgumentParser
import IcliKit

struct Log: ParsableCommand {
    static let configuration = cfg("Capture system logs and read crash reports.", subcommands: [Syslog.self, Crashes.self, Crash.self])
    struct Syslog: ParsableCommand {
        static let configuration = cfg("Capture the live unified log; every filter applies before --max-lines")
        @OptionGroup var output: OutputOptions; @Option var seconds: Double = 3; @Option var maxLines: Int = 500
        @Option(help: "Case-insensitive substring of the process name") var process: String?
        @Option(help: "Process identifier") var pid: Int32?
        @Option(help: "Subsystem, with its dotted children") var subsystem: String?
        @Option(help: "Category, exactly") var category: String?
        @Option(help: "Case-sensitive substring of the message") var messageContains: String?
        @Option(help: "Minimum level: all, debug, info, default, notice, error or fault") var level: String = "all"
        func run() {
            emitLocked(output) {
                try captureSyslog(seconds: seconds, process: process, level: level, maxLines: maxLines, subsystem: subsystem, category: category, messageContains: messageContains, pid: pid)
            }
        }
    }
    struct Crashes: ParsableCommand {
        @OptionGroup var output: OutputOptions; @Option var bundleID: String?
        func run() { emit(output) { try crashLogs(bundleID: bundleID) } }
    }
    struct Crash: ParsableCommand {
        @OptionGroup var output: OutputOptions; @Argument var path: String
        @Option(help: "Read at most this many bytes; truncated says the report goes on") var maxBytes: Int?
        func run() { emit(output) { try readCrashLog(path, maxBytes: maxBytes) } }
    }
}

struct Pkg: ParsableCommand {
    static let configuration = cfg("Inspect, install, and remove Debian packages and manage package sources.", subcommands: [
        List.self, Install.self, Remove.self, Info.self, Extract.self, Status.self, Compare.self, Repos.self, AddRepo.self, Tweaks.self
    ])
    struct Info: ParsableCommand {
        static let configuration = cfg("Control fields, scripts and file list of a .deb")
        @OptionGroup var output: OutputOptions; @Argument var path: String
        func run() { emitLocked(output) { try readDeb(path) } }
    }
    struct Extract: ParsableCommand {
        static let configuration = cfg("Unpack a .deb into an empty directory (DEBIAN/ plus payload)")
        @OptionGroup var output: OutputOptions; @Argument var path: String
        @Argument var destination: String
        func run() { emitLocked(output) { try extractDeb(path, to: destination) } }
    }
    struct Status: ParsableCommand {
        static let configuration = cfg("Installed state and version from dpkg's database")
        @OptionGroup var output: OutputOptions; @Argument var name: String
        func run() { emitLocked(output) { try packageStatus(name) } }
    }
    struct Compare: ParsableCommand {
        static let configuration = cfg("Compare two Debian version strings")
        @OptionGroup var output: OutputOptions; @Argument var left: String
        @Argument var right: String
        func run() { emitLocked(output) { try compareDebianVersions(left, right) } }
    }
    struct List: ParsableCommand {
        @OptionGroup var output: OutputOptions; @Option var filter: String?
        func run() { emitLocked(output) { try listPackages(filter: filter) } }
    }
    struct Install: ParsableCommand {
        static let configuration = cfg("Install a local .deb natively (root); maintainer scripts are reported, not run")
        @OptionGroup var output: OutputOptions; @Argument var path: String
        @Flag(help: "Install even when Depends/Pre-Depends are not satisfied") var ignoreDepends = false
        func run() { emitLocked(output) { try installDebFile(path, ignoreDependencies: ignoreDepends) } }
    }
    struct Remove: ParsableCommand {
        static let configuration = cfg("Remove an installed Debian package. Requires root; keeps package configuration files unless --purge is supplied.")
        @OptionGroup var output: OutputOptions; @Argument var name: String
        @Flag var purge = false
        func run() { emitLocked(output) { try removeDeb(name, purge: purge) } }
    }
    struct Repos: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try listRepos() } } }
    struct AddRepo: ParsableCommand {
        static let configuration = cfg(commandName: "add-repo")
        @OptionGroup var output: OutputOptions; @Argument var url: String
        func run() { emitLocked(output) { try addRepo(url) } }
    }
    struct Tweaks: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try listTweaks() } } }
}

struct SB: ParsableCommand {
    static let configuration = cfg(
        "Refresh app registrations, restart SpringBoard, and manage system app visibility.",
        subcommands: [Uicache.self, Respring.self, SystemApps.self]
    )
    struct Uicache: ParsableCommand {
        static let configuration = cfg("Refresh app registrations in the bootstrap's /Applications")
        @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try refreshApps(directory: nil) } }
    }
    struct Respring: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try respring() } } }
    struct SystemApps: ParsableCommand {
        static let configuration = cfg("Visibility of non-default system apps", commandName: "system-apps", subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand {
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try systemAppsVisibility(set: nil) } }
        }
        struct Set: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Argument var value: String
            func run() { emitLocked(output) { try systemAppsVisibility(set: parseOnOff(value)) } }
        }
    }
}

struct Account: ParsableCommand {
    static let configuration = cfg("Bootstrap user accounts", subcommands: [SetPassword.self])
    struct SetPassword: ParsableCommand {
        static let configuration = cfg("Read the new password from stdin (first line) and store it for the bootstrap account", commandName: "set-password")
        @OptionGroup var output: OutputOptions; @Argument var user: String = "mobile"
        func run() {
            emitLocked(output) {
                guard let line = readLine(strippingNewline: true) else { throw IcliError.failed("no password on stdin") }
                return try setAccountPassword(user: user, password: line)
            }
        }
    }
}

struct Env: ParsableCommand {
    static let configuration = cfg("Runtime environment and capability report", subcommands: [Info.self, Basebin.self], defaultSubcommand: Info.self)
    struct Info: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try environmentReport() } } }
    struct Basebin: ParsableCommand {
        static let configuration = cfg("Compare the installed BaseBin version with a bundled basebin.tar")
        @OptionGroup var output: OutputOptions
        @Option(help: "Path to a basebin archive containing basebin/.version") var bundled: String?
        func run() { emitLocked(output) { try compareBaseBin(bundled: bundled) } }
    }
}

struct Proc: ParsableCommand {
    static let configuration = cfg("List running processes.", subcommands: [List.self])
    struct List: ParsableCommand {
        @OptionGroup var output: OutputOptions; @Option var filter: String?
        func run() { emit(output) { try listProcesses(filter: filter) } }
    }
}

struct Net: ParsableCommand {
    static let configuration = cfg(
        "Capture network traffic, and change the device's address and host names.",
        subcommands: [Capture.self, IPv4.self, Hostname.self, StaticNames.self]
    )
    struct Capture: ParsableCommand {
        @OptionGroup var output: OutputOptions; @Option var seconds: Double = 5; @Option var interface: String = "en0"
        @Option(help: "[tcp|udp|icmp] [src|dst] port N [src|dst] host A, joined with and") var filter: String?
        @Option(name: .customLong("output"), help: "pcap path (default: a temporary file)") var path: String?
        func run() { emitLocked(output) { try capturePackets(seconds: seconds, interface: interface, filter: filter, output: path) } }
    }
}

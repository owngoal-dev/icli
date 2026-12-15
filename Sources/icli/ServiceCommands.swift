import ArgumentParser
import IcliKit

private let servicePathsHelp: ArgumentHelp = "One or more existing service plist files or directories containing service plists."
private let serviceLabelHelp: ArgumentHelp = "Service label from its plist's Label key, without a domain prefix; for example, com.example.service."
private let envKeyHelp: ArgumentHelp = "Launchd environment variable name, such as PATH."
private let loadHelp = "Load services from plist files or directories."
private let unloadHelp = "Unload services from plist files or directories."

struct Svc: ParsableCommand {
    static let configuration = cfg(
        "Inspect and manage launchd services.",
        discussion: "Use plist paths with bootstrap, bootout, load, unload, and paths. On RootHide, bootstrap and load first rewrite the paths launchd reads into the jbroot, in place, as RootHide's launchctl does; 'paths' shows the result without writing. For commands that accept a label, use the plist's Label value without a domain prefix.\n\nEnable and disable set persistent overrides; they do not start or stop a process. Start and stop request a process change; check status afterward. A service with KeepAlive enabled may restart after stop.\n\nService changes require root and the launchd privileges granted by your jailbreak. Root alone may not provide every required privilege.\n\nExamples:\n  icli svc list\n  icli svc status com.example.service\n  icli svc start com.example.service\n  icli svc kickstart -k com.example.service\n  icli svc stop com.example.service\n\nRun 'icli svc <command> --help' for its arguments.",
        subcommands: [
            Bootstrap.self, Bootout.self, Load.self, Unload.self, Enable.self, Disable.self, Start.self,
            Kickstart.self, Stop.self, Kill.self, Remove.self, List.self, Print.self, PrintDisabled.self,
            Dump.self, Paths.self, Getenv.self, Setenv.self, Unsetenv.self, Status.self
        ]
    )
    struct Bootstrap: ParsableCommand {
        static let configuration = cfg(loadHelp)
        @OptionGroup var output: OutputOptions; @Argument(help: servicePathsHelp) var paths: [String]
        func run() { emitLocked(output) { try loadServices(paths, load: true, override: false) } }
    }
    struct Bootout: ParsableCommand {
        static let configuration = cfg(unloadHelp)
        @OptionGroup var output: OutputOptions; @Argument(help: servicePathsHelp) var paths: [String]
        func run() { emitLocked(output) { try loadServices(paths, load: false, override: false) } }
    }
    struct Load: ParsableCommand {
        static let configuration = cfg(loadHelp)
        @OptionGroup var output: OutputOptions; @Argument(help: servicePathsHelp) var paths: [String]
        @Flag(help: "Also clear a persistent disabled override (launchctl load -w)") var enable = false
        func run() { emitLocked(output) { try loadServices(paths, load: true, override: enable) } }
    }
    struct Unload: ParsableCommand {
        static let configuration = cfg(unloadHelp)
        @OptionGroup var output: OutputOptions; @Argument(help: servicePathsHelp) var paths: [String]
        @Flag(help: "Also set a persistent disabled override (launchctl unload -w)") var disable = false
        func run() { emitLocked(output) { try loadServices(paths, load: false, override: disable) } }
    }
    struct Enable: ParsableCommand {
        static let configuration = cfg("Persistently enable a service by label.")
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try setServiceEnabled(label, enabled: true) } }
    }
    struct Disable: ParsableCommand {
        static let configuration = cfg("Persistently disable a service by label.")
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try setServiceEnabled(label, enabled: false) } }
    }
    struct Start: ParsableCommand {
        static let configuration = cfg(
            "Request that a loaded service start.",
            discussion: "The service must already be loaded. An accepted request does not guarantee that the process stays running. Use 'icli svc status <label>' to check its state."
        )
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try startService(label) } }
    }
    struct Kickstart: ParsableCommand {
        static let configuration = cfg(
            "Start a loaded service now, optionally replacing a running instance.",
            discussion: "Like 'launchctl kickstart'. Without --kill a running service is left as it is. With --kill launchd kills the running instance, waits for it to exit and spawns a new one, which runs the program as it is on disk now; use it after replacing a daemon's binary. The new process id is in 'pid'."
        )
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        @Flag(name: .shortAndLong, help: "Kill a running instance before starting the service (launchctl kickstart -k)") var kill = false
        func run() { emitLocked(output) { try kickstartService(label, kill: kill) } }
    }
    struct Stop: ParsableCommand {
        static let configuration = cfg(
            "Request that a running service stop.",
            discussion: "Stopping does not unload or disable the service. launchd may restart it if its KeepAlive conditions apply. Use 'icli svc status <label>' to check its state."
        )
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try stopService(label) } }
    }
    struct Kill: ParsableCommand {
        static let configuration = cfg("Send a signal number or name to a service instance")
        @OptionGroup var output: OutputOptions; @Argument(help: "Signal number from 1 to 31, or a name such as TERM or SIGTERM.") var signal: String
        @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try signalService(label, signal: signal) } }
    }
    struct Remove: ParsableCommand {
        static let configuration = cfg("Remove a loaded service by label")
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try removeService(label) } }
    }
    struct List: ParsableCommand {
        static let configuration = cfg("List services, or show the status of one service by label.")
        @OptionGroup var output: OutputOptions; @Argument(help: "Service label without a domain prefix; omit to list all visible services.") var label: String?
        func run() { emitLocked(output) { try label.map(serviceStatus) ?? listServices() } }
    }
    struct Print: ParsableCommand {
        static let configuration = cfg("Print launchd's detailed description of a service")
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try printService(label) } }
    }
    struct PrintDisabled: ParsableCommand {
        static let configuration = cfg("Print persistent disabled-service overrides", commandName: "print-disabled")
        @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try disabledServiceOverrides() } }
    }
    struct Dump: ParsableCommand {
        static let configuration = cfg(
            "Every visible service with launchd's description, in one document.",
            discussion: "A label launchd refuses to describe is listed in 'errors'; the rest of the document is still returned."
        )
        @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try servicesDump() } }
    }
    struct Paths: ParsableCommand {
        static let configuration = cfg(
            "Show the paths launchd reads from service plists, as launchd will open them.",
            discussion: "Lists the program, working and root directories, standard streams, WatchPaths, QueueDirectories, path environment variables, KeepAlive PathState, socket paths and fsevents paths of each plist. 'written' is the plist's value; 'launchd' is the path launchd opens on this bootstrap. On RootHide, a load rewrites these paths into the jbroot first, and '/rootfs/x' names the system's '/x'; elsewhere they are used as written. When a path does not exist but its spelling on the other side of the jbroot does, 'hint' says what to write. Reads only; nothing is loaded or rewritten."
        )
        @OptionGroup var output: OutputOptions; @Argument(help: servicePathsHelp) var paths: [String]
        func run() { emitLocked(output) { try servicePlistPaths(paths) } }
    }
    struct Getenv: ParsableCommand {
        static let configuration = cfg("Read a launchd environment variable.")
        @OptionGroup var output: OutputOptions; @Argument(help: envKeyHelp) var key: String
        func run() { emitLocked(output) { try launchdEnvironment(key) } }
    }
    struct Setenv: ParsableCommand {
        static let configuration = cfg("Set a launchd environment variable and verify its value.")
        @OptionGroup var output: OutputOptions; @Argument(help: envKeyHelp) var key: String
        @Argument(help: "Value to store; quote values containing spaces.") var value: String
        func run() { emitLocked(output) { try setLaunchdEnvironment(key, value: value) } }
    }
    struct Unsetenv: ParsableCommand {
        static let configuration = cfg("Remove a launchd environment variable and verify removal.")
        @OptionGroup var output: OutputOptions; @Argument(help: envKeyHelp) var key: String
        func run() { emitLocked(output) { try setLaunchdEnvironment(key, value: nil) } }
    }
    struct Status: ParsableCommand {
        static let configuration = cfg("Show whether a service is enabled, loaded, and running.")
        @OptionGroup var output: OutputOptions; @Argument(help: serviceLabelHelp) var label: String
        func run() { emitLocked(output) { try serviceStatus(label) } }
    }
}

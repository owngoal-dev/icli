import ArgumentParser
import Foundation
import IcliKit

struct OutputOptions: ParsableArguments {
    @Flag(name: .long, help: "Human-readable text instead of JSON") var human = false
}

func emit(_ output: OutputOptions, locked: Bool = false, _ body: () throws -> [String: Any]) {
    Envelope.human = output.human
    Envelope.run(allowWhenLocked: locked, body)
}

func emitLocked(_ output: OutputOptions, _ body: () throws -> [String: Any]) { emit(output, locked: true, body) }

/// Reading the elements turns on two accessibility switches for a while. A signal ends icli
/// without `atexit`, which puts them back, so do it first. A caught signal, unlike an ignored
/// one, is back to its default in a program icli starts.
func restoringSwitchesOnSignal(_ body: () -> Void) {
    let sources = [SIGINT, SIGTERM, SIGHUP].compactMap { number -> DispatchSourceSignal? in
        let before = signal(number, { _ in })
        if unsafeBitCast(before, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self) { signal(number, SIG_IGN); return nil }
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { restoreAccessibilitySwitches(); signal(number, SIG_DFL); kill(getpid(), number) }
        source.resume(); return source
    }
    withExtendedLifetime(sources, body)
}

func ensure(_ ok: Bool, _ message: String) throws { if !ok { throw IcliError.failed(message) } }

func readStdin(maxBytes: Int) throws -> Data {
    var data = Data()
    while data.count <= maxBytes {
        guard let chunk = try FileHandle.standardInput.read(upToCount: min(65_536, maxBytes + 1 - data.count)), !chunk.isEmpty else {
            return data
        }
        data.append(chunk)
    }
    throw IcliError.failed("stdin exceeds \(maxBytes) bytes")
}

func cfg(
    _ abstract: String = "", commandName: String? = nil, discussion: String = "",
    subcommands: [ParsableCommand.Type] = [], defaultSubcommand: ParsableCommand.Type? = nil
) -> CommandConfiguration {
    CommandConfiguration(
        commandName: commandName, abstract: abstract, discussion: discussion,
        subcommands: subcommands, defaultSubcommand: defaultSubcommand
    )
}

@main
struct Icli: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "icli",
        abstract: "On-device iOS control CLI",
        discussion: "Run 'icli <command> --help' to see its subcommands and 'icli <command> <subcommand> --help' for arguments and options.\n\nExamples:\n  icli device info\n  icli svc list --human\n  icli svc status com.example.service\n\nCommands return JSON by default. Add --human to an action command for readable text.",
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
        subcommands: [
            Device.self, Screen.self, Button.self, Input.self, App.self, UI.self, Clipboard.self, FS.self,
            Log.self, URLCommand.self, Pkg.self, SB.self, Svc.self, Account.self, Env.self, Proc.self,
            Sec.self, Net.self, Prefs.self, Location.self, Notify.self, Probe.self, Tests.self
        ]
    )
}

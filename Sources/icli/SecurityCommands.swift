import ArgumentParser
import IcliKit

private let defaultKeychainGroup = "icli.test"

struct Sec: ParsableCommand {
    static let configuration = cfg(
        "Manage keychain items and trusted roots, and check for SSL Kill Switch files.",
        subcommands: [Keychain.self, CA.self, SSLKillswitch.self]
    )
    struct Keychain: ParsableCommand {
        static let configuration = cfg(
            "Keychain items", subcommands: [List.self, Database.self, Get.self, Add.self, Update.self, Delete.self],
            defaultSubcommand: List.self
        )
        struct List: ParsableCommand {
            @OptionGroup var output: OutputOptions
            @Option(name: .long, help: "generic_password, internet_password, certificate, key, identity") var `class`: String?
            @Option var service: String?
            @Option var account: String?
            @Option var server: String?
            @Option var group: String?
            func run() {
                emitLocked(output) { try listKeychain(className: `class`, service: service, account: account, server: server, group: group, includeData: false) }
            }
        }
        struct Database: ParsableCommand {
            static let configuration = cfg("Read protected Keychain database metadata (requires filesystem access).")
            @OptionGroup var output: OutputOptions
            @Option(name: .long, help: "genp, inet, cert, keys, or the full class name") var `class`: String?
            func run() { emitLocked(output) { try listKeychainDatabaseMetadata(className: `class`) } }
        }
        struct Get: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Option var `class`: String = "generic_password"
            @Option var service: String?
            @Option var account: String?
            @Option var server: String?
            @Option var group: String?
            func run() {
                emitLocked(output) { try getKeychain(className: `class`, service: service, account: account, server: server, group: group) }
            }
        }
        struct Add: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Option var `class`: String = "generic_password"
            @Option var service: String?
            @Option var account: String
            @Option var server: String?
            @Option var label: String?
            @Option var group: String = defaultKeychainGroup
            @Option var data: String
            func run() {
                emitLocked(output) {
                    try addKeychain(className: `class`, service: service, account: account, server: server, label: label, group: group, data: data)
                }
            }
        }
        struct Update: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Option var `class`: String = "generic_password"
            @Option var service: String?
            @Option var account: String
            @Option var server: String?
            @Option var group: String = defaultKeychainGroup
            @Option var data: String
            func run() {
                emitLocked(output) {
                    try updateKeychain(className: `class`, service: service, account: account, server: server, group: group, data: data)
                }
            }
        }
        struct Delete: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Option var `class`: String = "generic_password"
            @Option var service: String?
            @Option var account: String?
            @Option var server: String?
            @Option var group: String = defaultKeychainGroup; @Flag var force = false
            func run() {
                emitLocked(output) {
                    guard force else { throw IcliError.forceRequired("delete keychain item") }
                    return try deleteKeychain(className: `class`, service: service, account: account, server: server, group: group)
                }
            }
        }
    }
    struct SSLKillswitch: ParsableCommand {
        static let configuration = cfg("Check for SSL Kill Switch files in known installation locations.", commandName: "ssl-killswitch")
        @OptionGroup var output: OutputOptions; func run() { emit(output) { sslKillswitchStatus() } }
    }
}

import ArgumentParser
import IcliKit

extension Device {
    struct Unlock: ParsableCommand {
        static let configuration = cfg(
            "Light the display and dismiss the Lock Screen of a device without a passcode",
            discussion: "With a passcode set it changes nothing and answers device_locked. No passcode is ever tried."
        )
        @OptionGroup var output: OutputOptions
        @Option(help: "Seconds to wait for the Home Screen, 1 to 60.") var timeout: Double = 10
        func run() { emitLocked(output) { try unlockScreen(timeout: timeout) } }
    }
    struct AutoLock: ParsableCommand {
        static let configuration = cfg("Seconds without input before the device locks", commandName: "auto-lock", subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try autoLock() } } }
        struct Set: ParsableCommand {
            static let configuration = cfg(
                "Set Auto-Lock and confirm that the system applied it",
                discussion: "With 'never' the Lock Screen stays lit too, from the next start of SpringBoard."
            )
            @OptionGroup var output: OutputOptions; @Argument(help: "Seconds, or never.") var value: String
            func run() {
                emitLocked(output) {
                    guard let seconds = value == "never" ? 0 : Int(value), value == "never" || seconds > 0 else { throw IcliError.failed("pass a number of seconds above 0, or never") }
                    return try setAutoLock(seconds: seconds)
                }
            }
        }
    }
}

import ArgumentParser
import IcliKit

struct Device: ParsableCommand {
    static let configuration = cfg("Device info and settings", subcommands: [
        Info.self, Jetsam.self, Brightness.self, Volume.self, Rotation.self, Network.self,
        Ioreg.self, Devmode.self, Passcode.self, LowPower.self, Timezone.self, Reboot.self, Bootlogo.self,
        Unlock.self, AutoLock.self, Display.self, InputDevices.self, Accessibility.self, Shutdown.self
    ])
    struct Reboot: ParsableCommand {
        static let configuration = cfg("Request a full or userspace reboot (root); completion is proven by reconnecting")
        @OptionGroup var output: OutputOptions
        @Flag(help: "Restart userspace only (launchd re-exec) instead of the whole device") var userspace = false
        @Flag(help: "Confirm the restart; required to run this command.") var force = false
        func run() { emitLocked(output) { try requestReboot(userspace: userspace, force: force) } }
    }
    struct Bootlogo: ParsableCommand {
        static let configuration = cfg("Render a screen-sized JPEG 2000 boot logo from a mark image")
        @OptionGroup var output: OutputOptions; @Flag var dark = false
        @Option(help: "PNG/JPEG mark image") var mark: String
        @Option(name: .customLong("output"), help: "Destination .jp2 path") var destination: String
        @Option(help: "Canvas width in pixels (default: native screen)") var width: Int = 0
        @Option(help: "Canvas height in pixels (default: native screen)") var height: Int = 0
        @Option(help: "Maximum mark side length in points") var markPoints: Double = 128
        func run() { emitLocked(output) { try renderBootLogo(mark: mark, output: destination, dark: dark, width: width, height: height, markPoints: markPoints) } }
    }
    struct Info: ParsableCommand {
        static let configuration = cfg("Model, iOS, battery, storage, jailbreak")
        @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try collectDeviceSnapshot() } }
    }
    struct Jetsam: ParsableCommand {
        static let configuration = cfg(
            "Jetsam bands, jetsam property lists and memory pressure",
            discussion: "The priority list needs root or com.apple.private.memorystatus; without it the result carries 'priorities_error' and the rest still comes back."
        )
        @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try jetsamSnapshot() } }
    }
    struct Brightness: ParsableCommand {
        static let configuration = cfg(subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand {
            @OptionGroup var output: OutputOptions; func run() { emit(output) { brightnessReport(brightness()) } }
        }
        struct Set: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Argument(help: "Brightness from 0 to 1.") var value: Double
            func run() { emit(output) { try setBrightness(value); return brightnessReport(value) } }
        }
    }
    struct Volume: ParsableCommand {
        static let configuration = cfg(subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Option var category: String = "Audio/Video"
            func run() {
                emit(output) {
                    var state = try audioState()
                    state["volume"] = volume(category); state["category"] = category
                    return state
                }
            }
        }
        struct Set: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Argument(help: "Volume from 0 to 1.") var value: Double
            @Option var category: String = "Audio/Video"
            func run() { emit(output) { try setVolume(value, category: category) } }
        }
    }
    struct Rotation: ParsableCommand {
        static let configuration = cfg("Display orientation", subcommands: [Get.self, Set.self, Lock.self])
        struct Get: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emit(output) { rotationInfo() } } }
        struct Set: ParsableCommand {
            @OptionGroup var output: OutputOptions
            @Argument(help: "Orientation: portrait (0), landscape-left (90), upside-down (180), or landscape-right (270).") var value: String
            func run() { emit(output) { try setRotation(value) } }
        }
        struct Lock: ParsableCommand {
            static let configuration = cfg(subcommands: [Get.self, Set.self])
            struct Get: ParsableCommand {
                @OptionGroup var output: OutputOptions; func run() { emit(output) { ["locked": rotationInfo()["locked"] ?? false] } }
            }
            struct Set: ParsableCommand {
                @OptionGroup var output: OutputOptions; @Argument(help: "Set orientation lock to on or off.") var value: String
                func run() { emit(output) { try setRotationLock(parseOnOff(value)) } }
            }
        }
    }
    struct Devmode: ParsableCommand {
        static let configuration = cfg("Developer Mode status, and arming it when it is off", subcommands: [Get.self, Enable.self])
        struct Get: ParsableCommand {
            static let configuration = cfg("Whether Developer Mode is on, armed for the next restart, and changeable")
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try developerModeStatus() } }
        }
        struct Enable: ParsableCommand {
            static let configuration = cfg(
                "Arm Developer Mode so it turns on after the next restart",
                discussion: "Does nothing when Developer Mode is already on or armed. It does not restart the device; after the restart the user confirms the prompt on the device."
            )
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try enableDeveloperMode() } }
        }
    }
    struct LowPower: ParsableCommand {
        static let configuration = cfg("Low Power Mode", commandName: "low-power", subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try lowPowerMode() } } }
        struct Set: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Argument(help: "Turn Low Power Mode on or off.") var value: String
            func run() { emitLocked(output) { try setLowPowerMode(parseOnOff(value)) } }
        }
    }
    struct Timezone: ParsableCommand {
        static let configuration = cfg("System time zone", commandName: "timezone", subcommands: [Get.self, Set.self, Automatic.self])
        struct Get: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try timeZone() } } }
        struct Set: ParsableCommand {
            static let configuration = cfg(
                "Set the time zone and turn the automatic time zone off",
                discussion: "Running apps and SpringBoard switch at once. Settings does the same when a city is picked."
            )
            @OptionGroup var output: OutputOptions; @Argument(help: "An Olson name, such as Asia/Shanghai.") var identifier: String
            func run() { emitLocked(output) { try setTimeZone(identifier) } }
        }
        struct Automatic: ParsableCommand {
            static let configuration = cfg("Turn Set Automatically on or off; on hands the zone back to timed")
            @OptionGroup var output: OutputOptions; @Argument(help: "Turn the automatic time zone on or off.") var value: String
            func run() { emitLocked(output) { try setAutomaticTimeZone(parseOnOff(value)) } }
        }
    }
    struct Network: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emit(output) { networkInfo() } } }
    struct Ioreg: ParsableCommand {
        @OptionGroup var output: OutputOptions; @Option var plane: String = "IOService"
        func run() { emit(output) { try ioregistry(plane: plane) } }
    }
}

private func brightnessReport(_ level: Double) -> [String: Any] {
    var result: [String: Any] = ["brightness": level]
    if let auto = autoBrightness() { result["auto_brightness"] = auto }
    return result
}

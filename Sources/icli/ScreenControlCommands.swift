import ArgumentParser
import IcliKit

extension Device {
    struct Unlock: ParsableCommand {
        static let configuration = cfg(
            "Light the display and dismiss the Lock Screen",
            discussion: "While the device asks for a passcode it changes nothing and answers device_locked. It never tries one; `icli device passcode unlock` does."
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
    struct Display: ParsableCommand {
        static let configuration = cfg("What the system reports about its displays", subcommands: [
            Modes.self, Layout.self, Metrics.self, Capture.self, Hardware.self
        ])
        struct Modes: ParsableCommand {
            static let configuration = cfg("CoreAnimation's displays with their current and available modes")
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try displayModes() } }
        }
        struct Layout: ParsableCommand {
            static let configuration = cfg("FrontBoard's main display beside CoreAnimation's list of displays")
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try displayLayout() } }
        }
        struct Metrics: ParsableCommand {
            static let configuration = cfg("Size and scale of the main display, in points")
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try displayMetrics() } }
        }
        struct Capture: ParsableCommand {
            static let configuration = cfg(
                "Capture the main display as a PNG at its native pixels, and name the display",
                discussion: "The picture is in the panel's own orientation. 'icli screen shot' takes an upright JPEG."
            )
            @OptionGroup var output: OutputOptions
            @Option(name: .customLong("output"), help: "Destination PNG path; defaults to a temporary file.") var path: String?
            @Flag(help: "Include the PNG as Base64 in the result; keep a file only when --output is supplied.") var base64 = false
            func run() { emitLocked(output) { try captureDisplay(path: path, base64: base64) } }
        }
        struct Hardware: ParsableCommand {
            static let configuration = cfg("Display and GPU objects in the I/O Registry")
            @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try displayHardware() } }
        }
    }
    struct InputDevices: ParsableCommand {
        static let configuration = cfg("Touch screen, buttons, keyboards and other HID event services", commandName: "input-devices")
        @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try inputDevices() } }
    }
    struct Accessibility: ParsableCommand {
        static let configuration = cfg("VoiceOver, AssistiveTouch, Switch Control, Reduce Motion, Full Keyboard Access and the text size", subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { try accessibilitySettings() } } }
        struct Set: ParsableCommand {
            static let configuration = cfg("Change one accessibility setting and confirm that it stays")
            @OptionGroup var output: OutputOptions
            @Argument(help: "One of: \((AccessibilityFeature.allCases.map(\.rawValue) + ["text_size"]).joined(separator: ", ")).") var feature: String
            @Argument(help: "on or off; for text_size one of: \(TextSize.allCases.map(\.rawValue).joined(separator: ", ")).") var value: String
            func run() {
                emitLocked(output) {
                    if feature == "text_size" {
                        guard let size = TextSize(rawValue: value) else { throw IcliError.failed("unknown text size: \(value)") }
                        return try setTextSize(size)
                    }
                    guard let known = AccessibilityFeature(rawValue: feature) else { throw IcliError.failed("unknown accessibility setting: \(feature)") }
                    return try setAccessibility(known, enabled: parseOnOff(value))
                }
            }
        }
    }
    struct Shutdown: ParsableCommand {
        static let configuration = cfg("Shut the device down (root); it stays off until someone turns it on")
        @OptionGroup var output: OutputOptions
        @Flag(help: "Confirm the shutdown; required to run this command.") var force = false
        func run() { emitLocked(output) { try requestShutdown(force: force) } }
    }
}

extension Screen {
    struct TwoFingerTouch: ParsableCommand {
        static let configuration = cfg(
            "Send one raw digitizer event of two fingers: down, move or up.", commandName: "two-finger-touch",
            discussion: "A pinch is a down, several moves and an up."
        )
        @OptionGroup var output: OutputOptions; @Argument(help: "down, move or up.") var phase: String
        @Argument(help: "First finger.") var x1: Double
        @Argument(help: "First finger.") var y1: Double
        @Argument(help: "Second finger.") var x2: Double
        @Argument(help: "Second finger.") var y2: Double
        @Flag(help: "Coordinates are 0–1 in the fixed portrait digitizer space instead of UI points.") var normalized = false
        func run() {
            emit(output) {
                guard let phase = TouchPhase(rawValue: phase) else { throw IcliError.failed("phase must be down, move or up") }
                return try twoFingerTouch(phase, first: (x1, y1), second: (x2, y2), normalized: normalized)
            }
        }
    }
}

extension Location {
    struct Services: ParsableCommand {
        static let configuration = cfg("The Location Services switch", subcommands: [Get.self, Set.self])
        struct Get: ParsableCommand { @OptionGroup var output: OutputOptions; func run() { emitLocked(output) { locationServices() } } }
        struct Set: ParsableCommand {
            @OptionGroup var output: OutputOptions; @Argument(help: "Turn Location Services on or off.") var value: String
            func run() { emitLocked(output) { try setLocationServices(parseOnOff(value)) } }
        }
    }
}

extension FS {
    struct SaveToFiles: ParsableCommand {
        static let configuration = cfg("Copy a file to where the Files app shows it, under On My iPhone or On My iPad", commandName: "save-to-files")
        @OptionGroup var output: OutputOptions; @Argument(help: "The file to copy.") var path: String
        @Option(help: "Name in the Files app; defaults to the file's own.") var name: String?
        @Option(help: "Folder in the Files app, made when it is missing.") var folder: String?
        func run() { emitLocked(output) { try saveToFilesApp(path, name: name, folder: folder) } }
    }
}

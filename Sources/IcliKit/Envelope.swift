import Darwin
import Foundation
import IcliPrivate

// Re-export so callers linking IcliKit get IcliLaunch and IcliSystem without separate imports.
@_exported import IcliLaunch
@_exported import IcliSystem

public enum Envelope {
    public static var human = false
    public static var warning: String?

    public static func applyLockPolicy(allowWhenLocked: Bool) throws {
        warning = nil; icli_private_init()
        let status = icli_lock_status()
        guard status.locked || status.screen_off else { return }
        #if DEBUG
        let message = "device is locked or screen is off; debug build allowing execution"
        warning = message; FileHandle.standardError.write(Data("warning: \(message)\n".utf8))
        #else
        if !allowWhenLocked { throw IcliError.locked }
        #endif
    }

    public static func printJSON(_ value: Any) {
        var payload = value
        if let warning, var dict = value as? [String: Any] { dict["warning"] = warning; payload = dict }
        if human, let dict = payload as? [String: Any] { fputs(humanText(dict), stdout); return }
        // Check first: JSONSerialization raises an uncatchable ObjC exception on NaN or non-JSON types.
        let encodable = JSONSerialization.isValidJSONObject(payload) ? payload : jsonSafe(payload)
        let data = JSONSerialization.isValidJSONObject(encodable)
            ? (try? JSONSerialization.data(withJSONObject: encodable, options: [.prettyPrinted, .sortedKeys])) : nil
        // Use the throwing write; legacy write(_:) raises on EPIPE or EBADF.
        let bytes = (data ?? Data(#"{"error":"failed","message":"unencodable"}"#.utf8)) + Data("\n".utf8)
        try? FileHandle.standardOutput.write(contentsOf: bytes)
    }

    public static func run(allowWhenLocked: Bool = false, _ body: () throws -> [String: Any]) {
        do {
            try applyLockPolicy(allowWhenLocked: allowWhenLocked)
            let result = try body()
            printJSON(result)
            if let status = result["status"] as? Int, status != 0 { exit(status) }
        } catch {
            let icliError = (error as? IcliError) ?? .failed(error.localizedDescription)
            printJSON(icliError.payload)
            switch icliError {
            case .locked: exit(2)
            case let .commandFailed(result): exit(result["status"] as? Int ?? 1)
            default: exit(1)
            }
        }
    }

    private static func exit(_ status: Int) -> Never { Darwin.exit(Int32(min(max(status, 1), 255))) }
}

private func humanText(_ dict: [String: Any], indent: String = "") -> String {
    dict.keys.sorted().map { key in
        switch dict[key]! {
        case let nested as [String: Any]: "\(indent)\(key):\n" + humanText(nested, indent: indent + "  ")
        case let array as [[String: Any]]:
            "\(indent)\(key): (\(array.count))\n"
                + array.enumerated().map { "\(indent)  [\($0)]\n" + humanText($1, indent: indent + "    ") }.joined()
        case let value: "\(indent)\(key): \(value)\n"
        }
    }.joined()
}

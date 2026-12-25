import Foundation
import IcliSystemPrivate

public enum IcliError: Error {
    case locked, unavailable(String), forceRequired(String), missing(String), failed(String), commandFailed([String: Any])
    public var code: String {
        switch self {
        case .unavailable: "unavailable"
        case .locked: "device_locked"
        case .forceRequired: "force_required"
        case .missing: "missing_dependency"
        case .failed: "failed"
        case .commandFailed: "command_failed"
        }
    }
    public var message: String {
        switch self {
        case .locked: "device is locked or screen is off; wake the device before interactive commands"
        case let .forceRequired(action): "pass --force to \(action)"
        case let .unavailable(msg), let .failed(msg): msg
        case let .missing(name): "\(name) is not installed"
        case let .commandFailed(result): result["message"] as? String ?? "command exited with status \(result["status"] ?? 1)"
        }
    }
    public var payload: [String: Any] {
        var r: [String: Any] = if case let .commandFailed(o) = self { o } else { [:] }
        (r["error"], r["message"]) = (code, message)
        return r
    }
}

public func takeCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
    guard let ptr else { return nil }
    defer { icli_string_free(ptr) }
    return String(cString: ptr)
}

public func decodeBridgeJSON(_ raw: String?, _ what: String) throws -> [String: Any] {
    guard let raw, let result = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
        throw IcliError.failed("invalid \(what)")
    }
    if let error = result["error"] as? String { throw IcliError.failed(error) }
    return result
}

func sysJSON(_ ptr: UnsafeMutablePointer<CChar>?, _ what: String) throws -> [String: Any] { try decodeBridgeJSON(takeCString(ptr), what) }

func dirFiles(_ dir: String, prefix: String = "", suffix: String = "", sorted: Bool = false) -> [String] {
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
    return sorted ? names.sorted() : names
}

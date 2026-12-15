import Foundation
import IcliProbe
import IcliSystem

public struct ProbeResult {
    public let result: String?
    public let error: String?
    public let output: String
    public var ok: Bool { error == nil }
}
public typealias ProbeAPIHandler = (String, [String: Any]) throws -> Any
public struct ProbeAPIError: Error {
    public let code: String
    public let message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
}
public func probeAvailable() -> Bool { icli_probe_available() }

// Evaluates inline on the calling thread against one shared, non-reentrant JSContext.
public func evaluateProbe(_ source: String, api: ProbeAPIHandler? = nil) -> ProbeResult {
    withProbeAPI(api) {
        var errorPtr: UnsafeMutablePointer<CChar>?, outputPtr: UnsafeMutablePointer<CChar>?
        let result = takeCString(source.withCString { icli_probe_evaluate($0, &errorPtr, &outputPtr) })
        let error = takeCString(errorPtr), output = takeCString(outputPtr) ?? ""
        return ProbeResult(result: result, error: result == nil ? (error ?? "Unknown error") : nil, output: output)
    }
}

public func defaultProbeAPI(_ method: String, _ params: [String: Any]) throws -> Any {
    func string(_ key: String) throws -> String {
        guard let value = params[key] as? String, !value.isEmpty else { throw IcliError.failed("\(method) needs a '\(key)' parameter") }
        return value
    }
    switch method {
    case "env.info": return try environmentReport()
    case "device.info": return try collectDeviceSnapshot()
    case "screen.info": return screenInfo()
    case "passcode.status": return try passcodeStatus()
    case "svc.list": return try listServices()
    case "svc.status": return try serviceStatus(string("label"))
    case "app.list": return try listApps()
    case "proc.list": return try listProcesses(filter: params["filter"] as? String)
    default: throw IcliError.failed("unknown api method: \(method)")
    }
}

public func runProbeREPL(api: ProbeAPIHandler? = nil) -> Int32 { withProbeAPI(api) { icli_probe_repl() } }

// Single-threaded global backing the one shared, non-reentrant JSContext.
private var currentProbeAPI: ProbeAPIHandler?
private func withProbeAPI<T>(_ api: ProbeAPIHandler?, _ body: () -> T) -> T {
    icli_probe_set_api_handler(probeAPITrampoline); currentProbeAPI = api; defer { currentProbeAPI = nil }; return body()
}

// Returns malloc-owned JSON (`{"result": ...}` or `{"error": {code, message}}`) freed by C.
private func probeAPITrampoline(_ request: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? {
    guard let request,
          let object = try? JSONSerialization.jsonObject(with: Data(String(cString: request).utf8)) as? [String: Any],
          let method = object["method"] as? String
    else { return probeError("bad_request", "the api request was not JSON") }
    do { return probeReply(["result": jsonSafe(try (currentProbeAPI ?? defaultProbeAPI)(method, object["params"] as? [String: Any] ?? [:]))]) }
    catch let error as IcliError { return probeError(error.code, error.message) }
    catch let error as ProbeAPIError { return probeError(error.code, error.message) }
    catch { return probeError("failed", error.localizedDescription) }
}

private func probeError(_ code: String, _ message: String) -> UnsafeMutablePointer<CChar>? { probeReply(["error": ["code": code, "message": message]]) }
private func probeReply(_ object: [String: Any]) -> UnsafeMutablePointer<CChar>? {
    let safe = JSONSerialization.isValidJSONObject(object) ? object : ["error": ["code": "failed", "message": "unencodable reply"]]
    guard let data = try? JSONSerialization.data(withJSONObject: safe) else { return nil }
    return strdup(String(decoding: data, as: UTF8.self))
}

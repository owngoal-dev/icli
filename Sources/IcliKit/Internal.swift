import Foundation
import IcliSystem

func bridgeJSON(_ ptr: UnsafeMutablePointer<CChar>?, _ what: String) throws -> [String: Any] {
    try decodeBridgeJSON(takeCString(ptr), what)
}

func requireForce(_ force: Bool, _ action: String) throws {
    guard force else { throw IcliError.forceRequired(action) }
}

func ensure(_ condition: Bool, _ message: String) throws {
    guard condition else { throw IcliError.failed(message) }
}

func poll<T>(timeout: TimeInterval, interval: TimeInterval = 0.1, _ body: () throws -> T?) throws -> T? {
    let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
    let step = max(0, interval)
    while true {
        if let value = try autoreleasepool(invoking: body) { return value }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return nil }
        Thread.sleep(forTimeInterval: min(step, remaining))
    }
}

func appDicts(_ value: [String: Any], _ key: String = "apps") -> [[String: Any]] {
    value[key] as? [[String: Any]] ?? []
}

func processDicts(filter: String? = nil) throws -> [[String: Any]] {
    appDicts(try listProcesses(filter: filter), "processes")
}

func errnoMessage(_ code: Int32 = errno) -> String {
    String(cString: strerror(code))
}

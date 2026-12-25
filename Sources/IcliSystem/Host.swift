import Foundation
import IcliSystemPrivate

public enum SystemShell {
    #if os(tvOS)
    public static let bundleID = "com.apple.PineBoard"
    public static let processName = "PineBoard"
    public static let launchdLabel = "com.apple.PineBoard"
    #else
    public static let bundleID = "com.apple.springboard"
    public static let processName = "SpringBoard"
    public static let launchdLabel = "com.apple.SpringBoard"
    #endif
}

/// Every process with its parent and user. CPU time, age (without the time the
/// device slept) and memory are there only for those this process may inspect.
public func listProcesses(filter: String?) throws -> [String: Any] {
    var rows = try sysJSON(icli_processes_json(), "process list")["processes"] as? [[String: Any]] ?? []
    if let filter { rows = rows.filter { ($0["name"] as? String ?? "").localizedCaseInsensitiveContains(filter) } }
    return ["processes": rows, "count": rows.count]
}

public func listTweaks() throws -> [String: Any] {
    let r = JailbreakRoot.current
    let dirs = [r.jbrootPath("/Library/MobileSubstrate/DynamicLibraries"), r.jbrootPath("/usr/lib/TweakInject"), "/usr/lib/TweakInject"]
    return ["tweaks": dirs.flatMap { d in dirFiles(d, suffix: ".dylib").map { (d as NSString).appendingPathComponent($0) } }]
}

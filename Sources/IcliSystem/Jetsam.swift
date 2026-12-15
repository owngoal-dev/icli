import Foundation
import IcliSystemPrivate

public func jetsamSnapshot() throws -> [String: Any] {
    var result = try sysJSON(icli_jetsam_json(), "jetsam response")
    let dir = "/System/Library/LaunchDaemons"
    result["properties"] = Dictionary(dirFiles(
        dir, prefix: "com.apple.jetsamproperties.", suffix: ".plist", sorted: true
    ).compactMap { name in
        (NSDictionary(contentsOfFile: (dir as NSString).appendingPathComponent(name)) as? [String: Any]).map { (name, jsonSafe($0)) }
    }, uniquingKeysWith: { _, last in last })
    return result
}

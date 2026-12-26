import Foundation
import IcliSystemPrivate

public func jetsamSnapshot() throws -> [String: Any] {
    try jetsamSnapshot(includeProperties: true)
}

public func jetsamSnapshot(includeProperties: Bool) throws -> [String: Any] {
    try assembleJetsamSnapshot(
        includeProperties: includeProperties,
        propertiesDirectory: "/System/Library/LaunchDaemons"
    ) {
        try sysJSON(icli_jetsam_json(), "jetsam response")
    }
}

func assembleJetsamSnapshot(
    includeProperties: Bool,
    propertiesDirectory: String,
    readMemory: () throws -> [String: Any]
) throws -> [String: Any] {
    var result = try readMemory()
    guard includeProperties else { return result }
    result["properties"] = Dictionary(dirFiles(
        propertiesDirectory, prefix: "com.apple.jetsamproperties.", suffix: ".plist", sorted: true
    ).compactMap { name in
        (NSDictionary(contentsOfFile: (propertiesDirectory as NSString).appendingPathComponent(name)) as? [String: Any]).map { (name, jsonSafe($0)) }
    }, uniquingKeysWith: { _, last in last })
    return result
}

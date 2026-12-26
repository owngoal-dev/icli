import Foundation

private var failures = 0
private func expect(_ ok: Bool, _ what: String) {
    if !ok {
        fputs("FAIL: \(what)\n", stderr)
        failures += 1
    }
}

guard CommandLine.arguments.count == 2 else {
    fputs("usage: jetsam-snapshot-tests <dir>\n", stderr)
    exit(2)
}
let dir = CommandLine.arguments[1]

// 1. Both overload signatures compile cleanly (0-arg kept for source compatibility).
let zeroArg: () throws -> [String: Any] = jetsamSnapshot
let flagArg: (Bool) throws -> [String: Any] = jetsamSnapshot
_ = (zeroArg, flagArg)

// Populate a fixture directory with matching and non-matching plist files.
let matching: NSDictionary = ["Version4": ["SystemWide": ["ActiveSoftMemoryLimit": 64]]]
let ignored: NSDictionary = ["unrelated": true]
expect(matching.write(toFile: (dir as NSString).appendingPathComponent("com.apple.jetsamproperties.Test.plist"), atomically: true),
       "wrote matching jetsamproperties fixture")
expect(ignored.write(toFile: (dir as NSString).appendingPathComponent("com.apple.other.plist"), atomically: true),
       "wrote unrelated plist fixture")

// 2. includeProperties: false skips plist loading and omits "properties".
let withoutProps = try assembleJetsamSnapshot(includeProperties: false, propertiesDirectory: dir) {
    ["priorities": [["pid": 1, "priority": 18]], "memory": ["hw_memsize": 1024]]
}
expect(withoutProps["properties"] == nil, "includeProperties: false omits properties")
expect((withoutProps["priorities"] as? [[String: Any]])?.count == 1, "includeProperties: false preserves priorities")
expect((withoutProps["memory"] as? [String: Any])?["hw_memsize"] as? Int == 1024, "includeProperties: false preserves memory")

// 3. includeProperties: true reads only com.apple.jetsamproperties.*.plist files.
let withProps = try assembleJetsamSnapshot(includeProperties: true, propertiesDirectory: dir) {
    ["priorities": [["pid": 1, "priority": 18]]]
}
let props = withProps["properties"] as? [String: Any]
expect(props != nil && props?.count == 1, "includeProperties: true loads only matching plist")
expect(props?["com.apple.jetsamproperties.Test.plist"] != nil, "matching plist key present")
expect(props?["com.apple.other.plist"] == nil, "unrelated plist ignored")

// 4. Public entry point with includeProperties: false calls the C bridge and omits properties.
let publicFast = try jetsamSnapshot(includeProperties: false)
expect(publicFast["properties"] == nil, "public jetsamSnapshot(includeProperties: false) omits properties")
expect((publicFast["priorities"] as? [[String: Any]])?.count == 1, "public jetsamSnapshot(includeProperties: false) returns priorities")

if failures > 0 { exit(1) }
print("jetsam snapshot includeProperties: ok")

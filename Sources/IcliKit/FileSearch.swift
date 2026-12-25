import Foundation

// Standalone (no IcliSystem/Internal): compiled directly by scripts/test-file-search.sh.
enum FileSearch {
    /// Paths below `root` whose part after it contains `pattern`, ignoring case.
    /// `truncated` says the walk stopped at `limit` matches with entries left.
    static func run(root: String, pattern: String, limit: Int = 500) -> (matches: [String], truncated: Bool) {
        let enumerator = FileManager.default.enumerator(atPath: root), wanted = pattern.lowercased(), base = root as NSString
        var matches: [String] = [], more = enumerator != nil
        // The enumerator's paths are autoreleased. Without a pool of its own the
        // walk keeps every one until it ends: 520 MB for 460,000 entries.
        while more, matches.count < limit {
            autoreleasepool {
                for _ in 0 ..< 256 where matches.count < limit {
                    guard let path = enumerator?.nextObject() as? String else { more = false; return }
                    if path.lowercased().contains(wanted) { matches.append(base.appendingPathComponent(path)) }
                }
            }
        }
        return (matches, more && autoreleasepool { enumerator?.nextObject() != nil })
    }
}

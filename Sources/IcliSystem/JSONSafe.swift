import Foundation

private let maxDepth = 64
private let maxNodes = 100_000

private struct State {
    var active: Set<ObjectIdentifier> = []
    var remaining = maxNodes
    private var iso: ISO8601DateFormatter?
    mutating func format(_ d: Date) -> String {
        if let iso { return iso.string(from: d) }
        let f = ISO8601DateFormatter(); iso = f; return f.string(from: d)
    }
}

// Reduce arbitrary plist/private-API values so JSONSerialization won't throw an ObjC exception.
public func jsonSafe(_ value: Any) -> Any {
    var state = State()
    return convert(value, depth: 0, &state)
}

private func enter(_ obj: AnyObject, depth: Int, _ state: inout State, _ body: (inout State) -> Any) -> Any {
    guard depth < maxDepth else { return "<max depth>" }
    let id = ObjectIdentifier(obj)
    guard state.active.insert(id).inserted else { return "<cycle>" }
    defer { state.active.remove(id) }
    return body(&state)
}

private func mapDict(_ d: NSDictionary, depth: Int, _ state: inout State) -> [String: Any] {
    var out: [String: Any] = [:]
    for (k, v) in d {
        guard state.remaining > 0 else { out["<truncated>"] = true; break }
        let key = k is NSArray || k is NSDictionary ? "<key>" : "\(k)"
        if out[key] == nil { out[key] = convert(v, depth: depth + 1, &state) }
    }
    return out
}

private func mapArray<S: Sequence>(_ items: S, depth: Int, _ state: inout State) -> [Any] {
    var out: [Any] = []
    for item in items {
        guard state.remaining > 0 else { out.append("<truncated>"); break }
        out.append(convert(item, depth: depth + 1, &state))
    }
    return out
}

private func convert(_ value: Any, depth: Int, _ state: inout State) -> Any {
    guard state.remaining > 0 else { return "<truncated>" }
    state.remaining -= 1
    switch value {
    case let s as String: return s
    case let n as NSNumber: return n.doubleValue.isFinite ? n : "\(n.doubleValue)"
    case let d as Data: return d.base64EncodedString()
    case let d as Date: return state.format(d)
    case is NSNull: return value
    default: break
    }
    // Check ObjC/reference containers before Swift bridging to preserve object identity on cycles.
    if type(of: value) is AnyClass {
        if let d = value as? NSDictionary { return enter(d, depth: depth, &state) { mapDict(d, depth: depth, &$0) } }
        if let a = value as? NSArray { return enter(a, depth: depth, &state) { mapArray(a, depth: depth, &$0) } }
    }
    if let d = value as? [String: Any] {
        guard depth < maxDepth else { return "<max depth>" }
        var out: [String: Any] = [:]
        for (k, v) in d {
            guard state.remaining > 0 else { out["<truncated>"] = true; break }
            out[k] = convert(v, depth: depth + 1, &state)
        }
        return out
    }
    if let d = value as? NSDictionary {
        guard depth < maxDepth else { return "<max depth>" }
        return mapDict(d, depth: depth, &state)
    }
    if let a = value as? [Any] {
        guard depth < maxDepth else { return "<max depth>" }
        return mapArray(a, depth: depth, &state)
    }
    return "\(value)"
}

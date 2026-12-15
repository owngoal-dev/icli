import CoreFoundation
import Darwin
import Foundation
import IcliSystem

public enum PreferenceUser: String, CaseIterable {
    case mobile, root, current, any
    // Pass kCFPreferencesCurrentUser when targeting self so cfprefsd skips a user lookup.
    var cfUser: CFString {
        switch self {
        case .mobile: geteuid() == 501 ? kCFPreferencesCurrentUser : "mobile" as CFString
        case .root: geteuid() == 0 ? kCFPreferencesCurrentUser : "root" as CFString
        case .current: kCFPreferencesCurrentUser
        case .any: kCFPreferencesAnyUser
        }
    }
}

public enum PreferenceValue {
    case string(String), int(Int64), float(Double), bool(Bool), date(Date), data(Data), plist(Any)
    public static let typeNames = ["string", "int", "float", "bool", "date", "data", "json"]

    public init(text: String, type: String) throws {
        func req<T>(_ value: T?, _ message: @autoclosure () -> String) throws -> T { if let value { return value }; throw IcliError.failed(message()) }
        switch type {
        case "string": self = .string(text)
        case "int": self = .int(try req(Int64(text), "not an integer: \(text)"))
        case "float": self = .float(try req(Double(text).flatMap { $0.isFinite ? $0 : nil }, "not a finite number: \(text)"))
        case "bool": self = .bool(try req(["true": true, "yes": true, "1": true, "false": false, "no": false, "0": false][text.lowercased()], "not a boolean (true/false, yes/no, 1/0): \(text)"))
        case "date":
            let date = Double(text).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
                ?? isoFormatter().date(from: text) ?? isoFormatter(fractional: true).date(from: text)
            self = .date(try req(date, "not an ISO-8601 date or epoch seconds: \(text)"))
        case "data": self = .data(try req(Data(base64Encoded: text), "data must be Base64"))
        case "json":
            guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
                  value is [Any] || value is [String: Any], PropertyListSerialization.propertyList(value, isValidFor: .binary)
            else { throw IcliError.failed("json must be an array or object without nulls") }
            self = .plist(value)
        default: throw IcliError.failed("type must be one of \(Self.typeNames.joined(separator: ", "))")
        }
    }

    var propertyList: CFPropertyList {
        switch self {
        case let .string(value): value as CFString
        case let .int(value): NSNumber(value: value)
        case let .float(value): NSNumber(value: value)
        case let .bool(value): value ? kCFBooleanTrue : kCFBooleanFalse
        case let .date(value): value as NSDate
        case let .data(value): value as NSData
        case let .plist(value): value as AnyObject
        }
    }
}

public func readPreference(domain: String, key: String?, user: PreferenceUser = .mobile) throws -> [String: Any] {
    let domain = try checkedDomain(domain)
    if let key {
        let value = copyPref(domain, key, user)
        var result: [String: Any] = ["domain": domain, "user": user.rawValue, "key": key, "exists": value != nil]
        result.merge(value.map(describePreference) ?? ["value": NSNull(), "type": "null"]) { $1 }
        return result
    }
    let all = CFPreferencesCopyKeyList(domain as CFString, user.cfUser, kCFPreferencesAnyHost)
        .flatMap { CFPreferencesCopyMultiple($0, domain as CFString, user.cfUser, kCFPreferencesAnyHost) as? [String: Any] } ?? [:]
    let values = all.mapValues { describePreference($0 as CFPropertyList) }
    return ["domain": domain, "user": user.rawValue, "values": values, "count": values.count]
}

public func writePreference(
    domain: String, key: String, value: PreferenceValue, user: PreferenceUser = .mobile, notify: String? = nil) throws -> [String: Any] {
    try mutatePref(domain, key, user, notify) { domain in
        let plist = value.propertyList // .plist can come from a host's decoded JSON, not only init(text:type:).
        try ensure(PropertyListSerialization.propertyList(plist, isValidFor: .binary),
                   "\(key) is not a property-list value (no nulls; dictionary keys must be strings)")
        try setPref(domain, key, plist, user)
        guard let stored = copyPref(domain, key, user), CFEqual(stored, plist) else {
            throw IcliError.unavailable("cfprefsd did not store \(key) in \(domain) for user \(user.rawValue).")
        }
        return try readPreference(domain: domain, key: key, user: user)
    }
}
public func deletePreference(
    domain: String, key: String, user: PreferenceUser = .mobile, notify: String? = nil) throws -> [String: Any] {
    try mutatePref(domain, key, user, notify) { domain in
        let existed = copyPref(domain, key, user) != nil
        try setPref(domain, key, nil, user)
        guard copyPref(domain, key, user) == nil else {
            throw IcliError.unavailable("cfprefsd did not remove \(key) from \(domain) for user \(user.rawValue).")
        }
        return ["domain": domain, "key": key, "user": user.rawValue, "removed": existed, "exists": false]
    }
}

private func mutatePref(
    _ domain: String, _ key: String, _ user: PreferenceUser, _ notify: String?, _ body: (String) throws -> [String: Any]
) throws -> [String: Any] {
    let domain = try checkedDomain(domain)
    try ensure(!key.isEmpty && !key.contains("\0"), "key must not be empty")
    var result = try body(domain)
    if let notify {
        if !notify.isEmpty { CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(notify as CFString), nil, nil, true) }
        result["notified"] = notify
    }
    return result
}

private func copyPref(_ d: String, _ k: String, _ u: PreferenceUser) -> CFPropertyList? { CFPreferencesCopyValue(k as CFString, d as CFString, u.cfUser, kCFPreferencesAnyHost) }
private func setPref(_ d: String, _ k: String, _ v: CFPropertyList?, _ u: PreferenceUser) throws {
    CFPreferencesSetValue(k as CFString, v, d as CFString, u.cfUser, kCFPreferencesAnyHost)
    guard CFPreferencesSynchronize(d as CFString, u.cfUser, kCFPreferencesAnyHost) else { throw IcliError.unavailable("cfprefsd refused to synchronize \(d) for user \(u.rawValue).") }
}
private func checkedDomain(_ domain: String) throws -> String {
    try ensure(!domain.isEmpty && !domain.contains("\0"), "domain must not be empty")
    try ensure(!domain.hasPrefix("/") || domain.hasSuffix(".plist"), "a path domain must be an absolute path ending in .plist")
    return domain
}
private func isoFormatter(fractional: Bool = false) -> ISO8601DateFormatter {
    let f = ISO8601DateFormatter(); if fractional { f.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }; return f
}
private func formatDate(_ date: Date) -> String { isoFormatter(fractional: date.timeIntervalSince1970.rounded() != date.timeIntervalSince1970).string(from: date) }

private func describePreference(_ value: CFPropertyList) -> [String: Any] {
    let (encoded, kind): (Any, String)
    switch CFGetTypeID(value) {
    case CFBooleanGetTypeID(): (encoded, kind) = (CFBooleanGetValue((value as! CFBoolean)), "bool")
    case CFNumberGetTypeID(): let n = value as! NSNumber; (encoded, kind) = CFNumberIsFloatType((value as! CFNumber)) ? (jsonSafe(n), "float") : (n.int64Value, "int")
    case CFStringGetTypeID(): (encoded, kind) = (value as! String, "string")
    case CFDateGetTypeID(): (encoded, kind) = (formatDate(value as! Date), "date")
    case CFDataGetTypeID(): (encoded, kind) = ((value as! Data).base64EncodedString(), "data")
    case CFArrayGetTypeID(): (encoded, kind) = (jsonValue(value), "array")
    case CFDictionaryGetTypeID(): (encoded, kind) = (jsonValue(value), "dictionary")
    default: (encoded, kind) = (String(describing: value), "unknown")
    }
    return ["value": encoded, "type": kind]
}

private func jsonValue(_ value: Any) -> Any {
    switch value {
    case let data as Data: data.base64EncodedString()
    case let date as Date: formatDate(date)
    case let dictionary as [String: Any]: dictionary.mapValues(jsonValue)
    case let array as [Any]: array.map(jsonValue)
    default: jsonSafe(value)
    }
}

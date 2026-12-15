import Foundation
import IcliPrivate
import IcliSystem

private let zoneInfoDirectory = "/var/db/timezone/zoneinfo/", localTimeLink = "/var/db/timezone/localtime"

private func systemTimeZoneIdentifier() -> String? {
    // Read the symlink directly; TimeZone.current is cached in long-running processes.
    guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: localTimeLink) else { return nil }
    return target.hasPrefix(zoneInfoDirectory) ? String(target.dropFirst(zoneInfoDirectory.count)) : target
}
private func automaticTimeZoneEnabled() throws -> Bool? {
    switch icli_automatic_time_zone_get() {
    case 1: return true; case 0: return false
    case -2: throw IcliError.unavailable("timed did not answer within 3 seconds."); default: return nil
    }
}

public func timeZone() throws -> [String: Any] {
    let id = systemTimeZoneIdentifier(), zone = id.flatMap(TimeZone.init(identifier:))
    return try ["identifier": id.map { $0 as Any } ?? NSNull(),
                "automatic": automaticTimeZoneEnabled().map { $0 as Any } ?? NSNull(),
                "seconds_from_gmt": zone.map { $0.secondsFromGMT() as Any } ?? NSNull()]
}

public func setAutomaticTimeZone(_ enabled: Bool) throws -> [String: Any] {
    let unavailable = "CoreTime's automatic time zone setting is unavailable on this device."
    var state = try timeZone()
    guard let current = state["automatic"] as? Bool else { throw IcliError.unavailable(unavailable) }
    if current != enabled {
        try requireDeviceAvailable(icli_automatic_time_zone_set(enabled) == 0, unavailable)
        try requireDeviceAvailable(pollDeviceCondition(timeout: 2) { try automaticTimeZoneEnabled() == enabled },
                                   "timed did not apply the change. The process needs the com.apple.timed entitlement.")
        state = try timeZone()
    }
    state["changed"] = current != enabled; return state
}

public func setTimeZone(_ identifier: String) throws -> [String: Any] {
    var isDir: ObjCBool = false
    try ensure(!identifier.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0.hasPrefix(".") })
        && FileManager.default.fileExists(atPath: zoneInfoDirectory + identifier, isDirectory: &isDir) && !isDir.boolValue,
        "'\(identifier)' is not a time zone in \(zoneInfoDirectory); pass an Olson name such as Asia/Shanghai")
    let automaticChanged = try setAutomaticTimeZone(false)["changed"] as? Bool ?? false
    let linked = systemTimeZoneIdentifier() != identifier
    if linked {
        // Restore automatic mode if applying the requested zone fails.
        var applied = false
        defer { if !applied, automaticChanged { _ = try? setAutomaticTimeZone(true) } }
        switch icli_time_zone_link(identifier) {
        case 0: break
        case -1: throw IcliError.unavailable("libutil's tzlink is unavailable on this device.")
        case -2: throw IcliError.unavailable("tzlinkd did not answer within 5 seconds.")
        case EPERM: throw IcliError.unavailable("tzlinkd refused the change. The process needs the com.apple.tzlink.allow entitlement.")
        case let error: throw IcliError.unavailable("tzlinkd could not set \(identifier): \(errnoMessage(error)).")
        }
        try requireDeviceAvailable(systemTimeZoneIdentifier() == identifier, "tzlinkd accepted \(identifier), but \(localTimeLink) did not change.")
        applied = true
    }
    var state = try timeZone()
    state["changed"] = automaticChanged || linked; return state
}

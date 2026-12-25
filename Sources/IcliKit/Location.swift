import Foundation
import IcliPrivate
import IcliSystem

// Bridge failures mean locationd cannot report or simulate a location here.
private func decodeLocation(_ ptr: UnsafeMutablePointer<CChar>?) throws -> [String: Any] {
    do { return try bridgeJSON(ptr, "location response") }
    catch let IcliError.failed(message) { throw IcliError.unavailable(message) }
}
private func readLocation(timeout: Double, matching target: (Double, Double)? = nil) throws -> [String: Any] {
    try decodeLocation(icli_location_read_json(timeout, target != nil, target?.0 ?? 0, target?.1 ?? 0))
}
private func isFreshSimulated(_ r: [String: Any]) -> Bool { r["fresh"] as? Bool == true && r["simulated"] as? Bool == true }

public func simulateLocation(
    latitude: Double, longitude: Double, altitude: Double = 0, horizontalAccuracy: Double = 5,
    verticalAccuracy: Double = 5, speed: Double? = nil, course: Double? = nil) throws -> [String: Any] {
    try ensure(latitude.isFinite && (-90 ... 90).contains(latitude), "latitude must be between -90 and 90")
    try ensure(longitude.isFinite && (-180 ... 180).contains(longitude), "longitude must be between -180 and 180")
    try ensure(altitude.isFinite && abs(altitude) <= 100_000, "altitude must be between -100000 and 100000 metres")
    try ensure(horizontalAccuracy.isFinite && horizontalAccuracy >= 0, "horizontal accuracy must be 0 or more metres")
    try ensure(verticalAccuracy.isFinite && (verticalAccuracy >= 0 || verticalAccuracy == -1),
               "vertical accuracy must be 0 or more metres, or -1 for an unknown altitude")
    try ensure(speed.map { $0.isFinite && $0 >= 0 } ?? true, "speed must be 0 or more metres per second")
    try ensure(course.map { $0.isFinite && (0 ..< 360).contains($0) } ?? true, "course must be at least 0 and less than 360 degrees")
    let raw = icli_location_simulate_json(latitude, longitude, altitude, horizontalAccuracy, verticalAccuracy, speed ?? -1, course ?? -1)
    _ = try decodeLocation(raw)
    // locationd accepts without a reply and silently drops unentitled calls, so verify by read-back.
    do {
        let reported = try readLocation(timeout: 5, matching: (latitude, longitude))
        guard isFreshSimulated(reported) else { throw IcliError.unavailable("locationd did not apply the simulated location") }
        return ["simulating": true, "location": reported]
    } catch { _ = try? clearSimulatedLocation(); throw error }
}

public func clearSimulatedLocation() throws -> [String: Any] {
    _ = try decodeLocation(icli_location_clear_json())
    // locationd stops asynchronously and can still stamp one more simulated fix; sleep >1s so the -1s freshness window expires.
    let deadline = ProcessInfo.processInfo.systemUptime + 6
    repeat {
        Thread.sleep(forTimeInterval: 1.5)
        guard let reading = autoreleasepool(invoking: { try? readLocation(timeout: 1.5) }) else { return ["simulating": false] }
        if !isFreshSimulated(reading) { return ["simulating": false, "location": reading] }
    } while ProcessInfo.processInfo.systemUptime < deadline
    throw IcliError.failed("locationd still reports a fresh simulated location")
}

public func currentLocation(timeout: Double = 10) throws -> [String: Any] {
    try ensure(timeout.isFinite && timeout > 0 && timeout <= 300, "timeout must be more than 0 and at most 300 seconds")
    return try readLocation(timeout: timeout)
}

/// The Location Services switch in Settings › Privacy & Security.
public func locationServices() -> [String: Any] { ["enabled": icli_location_services_enabled()] }
/// Ported from vphone.
public func setLocationServices(_ enabled: Bool) throws -> [String: Any] {
    try requireDeviceAvailable(icli_location_services_set(enabled), "CoreLocation cannot switch Location Services on this system")
    try requireDeviceAvailable(pollDeviceCondition(timeout: 2, interval: 0.1) { icli_location_services_enabled() == enabled },
                               "locationd did not turn Location Services \(enabled ? "on" : "off")")
    return locationServices()
}

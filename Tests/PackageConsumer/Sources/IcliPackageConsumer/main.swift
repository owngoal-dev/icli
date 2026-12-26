import Foundation
import IcliKit

// Filter an existing tree through the public library without querying the display.
let rows: [[String: Any]] = [
    ["identifier": "title", "label": "Save", "role": "text", "clickable": false],
    ["identifier": "save-button", "label": "Save", "role": "button", "clickable": true, "value": "Draft"],
]
let exact = try ElementSelector(text: "SAVE", match: "exact", index: 1)
let matches = rows.filter(exact.matches)
precondition(matches.count == 2 && matches[exact.index]["identifier"] as? String == "save-button")
let control = try ElementSelector(text: "av", role: "control")
precondition(!control.matches(rows[0]) && control.matches(rows[1]))
let byLabel = try ElementSelector(text: nil, identifier: "Save", role: "button")
precondition(!byLabel.matches(rows[0]) && byLabel.matches(rows[1]))
let byID = try ElementSelector(text: "Save", identifier: "title", role: "element")
precondition(byID.matches(rows[0]) && !byID.matches(rows[1]))
let byValue = try ElementSelector(text: "draft", match: "exact")
precondition(byValue.matches(rows[1]))

/// This consumer imports only the public library product. No CLI entry point,
/// ArgumentParser dependency, or private bridge import is needed. The launchd
/// read APIs below come from IcliSystem, which IcliKit re-exports.
let comparison = try compareDebianVersions("1.0~beta", "1.0")
precondition(comparison["relation"] as? String == "lt")
let packages = try packageStatus("com.icli.icli")
precondition(packages["installed"] as? Bool == true)
let environment = try environmentReport()
precondition(environment["spawns_processes"] as? Bool == false)
let launchdAPIs: [Any] = [
    listServices as () throws -> [String: Any],
    disabledServiceOverrides as () throws -> [String: Any],
    serviceStatus as (String) throws -> [String: Any],
    printService as (String) throws -> [String: Any],
    startService as (String) throws -> [String: Any],
    kickstartService as (String, Bool) throws -> [String: Any],
    stopService as (String) throws -> [String: Any],
    removeService as (String) throws -> [String: Any],
    signalService as (String, String) throws -> [String: Any],
    launchdEnvironment as (String) throws -> [String: Any],
    setLaunchdEnvironment as (String, String?) throws -> [String: Any],
]
precondition(launchdAPIs.count == 11)
/// The 0.6.0 device features, which vphoned will call in-process. Referencing
/// each with its full type keeps them public and their signatures stable.
let deviceFeatureAPIs: [Any] = [
    simulateLocation as (Double, Double, Double, Double, Double, Double?, Double?) throws -> [String: Any],
    clearSimulatedLocation as () throws -> [String: Any],
    currentLocation as (Double) throws -> [String: Any],
    developerModeStatus as () throws -> [String: Any],
    enableDeveloperMode as () throws -> [String: Any],
    lowPowerMode as () throws -> [String: Any],
    setLowPowerMode as (Bool) throws -> [String: Any],
    timeZone as () throws -> [String: Any],
    setTimeZone as (String) throws -> [String: Any],
    setAutomaticTimeZone as (Bool) throws -> [String: Any],
    clipboardInfo as (String?) throws -> [String: Any],
    clipboardImagePNG as () throws -> Data?,
    setClipboardImage as (Data) throws -> [String: Any],
    readPreference as (String, String?, PreferenceUser) throws -> [String: Any],
    writePreference as (String, String, PreferenceValue, PreferenceUser, String?) throws -> [String: Any],
    deletePreference as (String, String, PreferenceUser, String?) throws -> [String: Any],
    touch as (TouchPhase, Double, Double, Bool) throws -> [String: Any],
    touchSequence as ([TouchEvent], Bool) throws -> [String: Any],
    hidEvent as (Int, Int, Bool) throws -> [String: Any],
    hidPress as (Int, Int) throws -> [String: Any],
    installIPAInContainer as (String, AppRegistrationType) throws -> [String: Any],
    installIPAInContainer as (String, AppRegistrationType, (String) throws -> Void) throws -> [String: Any],
    installPackage as (String, Bool, AppRegistrationType) throws -> [String: Any],
    uninstallApp as (String, Bool) throws -> [String: Any],
]
precondition(deviceFeatureAPIs.count == 24)
/// Network settings, static host names, snapshots and trusted roots, which two
/// guest daemons share. The names of a `StaticHostNames` end with the process.
let systemSettingsAPIs: [Any] = [
    networkIPv4 as (String, String) throws -> [String: Any],
    setNetworkIPv4Manual as (String, String, String, String, [String], Bool, String) throws -> [String: Any],
    setNetworkIPv4DHCP as (String, Bool, String) throws -> [String: Any],
    networkHostName as (String) throws -> [String: Any],
    setNetworkHostName as (String?, String) throws -> [String: Any],
    holdStaticHostNames as ([[String: Any]], Double) throws -> [String: Any],
    apfsSnapshots as (String) throws -> [String: Any],
    deleteAPFSSnapshots as (String, String?, String?) throws -> [String: Any],
    trustedRoots as () throws -> [String: Any],
    installTrustedRoot as (String, Bool) throws -> [String: Any],
    removeTrustedRoot as (String) throws -> [String: Any],
    runningAppProcesses as () throws -> [String: Any],
]
precondition(systemSettingsAPIs.count == 12)
let staticNames = StaticHostNames(savePath: nil)
staticNames.restore()
precondition((staticNames.describe()["entries"] as? [Any])?.isEmpty == true)
/// What a guest daemon needs to look after a device that nobody holds.
let deviceControlAPIs: [Any] = [
    unlockScreen as (Double) throws -> [String: Any],
    autoLock as () throws -> [String: Any],
    setAutoLock as (Int) throws -> [String: Any],
    matchLockScreenToAutoLock as () throws -> [String: Any],
    twoFingerTouch as (TouchPhase, (x: Double, y: Double), (x: Double, y: Double), Bool) throws -> [String: Any],
    displayModes as () throws -> [String: Any],
    displayLayout as () throws -> [String: Any],
    displayMetrics as () throws -> [String: Any],
    captureDisplay as (String?, Bool) throws -> [String: Any],
    displayHardware as () throws -> [String: Any],
    inputDevices as () throws -> [String: Any],
    accessibilitySettings as () throws -> [String: Any],
    setAccessibility as (AccessibilityFeature, Bool) throws -> [String: Any],
    setTextSize as (TextSize) throws -> [String: Any],
    locationServices as () -> [String: Any],
    setLocationServices as (Bool) throws -> [String: Any],
    requestShutdown as (Bool) throws -> [String: Any],
    filesAppStorage as () throws -> String,
    saveToFilesApp as (String, String?, String?) throws -> [String: Any],
]
precondition(deviceControlAPIs.count == 19)
let keychainMetadataAPI: (String?) throws -> [String: Any] = listKeychainDatabaseMetadata
_ = keychainMetadataAPI
// A host builds these values from its own protocol, not from command-line text.
let events = [TouchEvent(phase: .down, x: 0.5, y: 0.5, delayMS: 50), TouchEvent(phase: .up, x: 0.5, y: 0.5)]
let decoded = try TouchEvent.list(fromJSON: #"[{"phase":"down","x":1,"y":2}]"#)
precondition(decoded.first?.phase == events.first?.phase)
precondition(AppRegistrationType(rawValue: "system") == .system)
// Only reads run on the device. The write must be refused before cfprefsd sees it.
let developerMode = try developerModeStatus()
let lowPower = try lowPowerMode()
let zone = try timeZone()
var rejectsNonPropertyList = false
do {
    _ = try writePreference(domain: "dev.owngoal.icli.PackageConsumer", key: "null", value: .plist([NSNull()]))
} catch {
    rejectsNonPropertyList = true
}

precondition(rejectsNonPropertyList)
// icli probe, exposed through IcliKit: referenced with full types so the
// signatures stay stable, and run on the device to prove the in-process
// JavaScriptCore shell and its api() into IcliKit work for a host.
let probeAPIs: [Any] = [
    probeAvailable as () -> Bool,
    evaluateProbe as (String, ProbeAPIHandler?) -> ProbeResult,
    defaultProbeAPI as (String, [String: Any]) throws -> Any,
    runProbeREPL as (ProbeAPIHandler?) -> Int32,
    ProbeAPIError.init(code:message:) as (String, String) -> ProbeAPIError,
]
precondition(probeAPIs.count == 5)
let probe = evaluateProbe("api('env.info').spawns_processes")
precondition(probe.ok && probe.result == "false" && probe.error == nil)
// A host's handler answers api(), and its own error code reaches the script.
let hosted = evaluateProbe("try { api('host.fail', {}) } catch (error) { String(error) }") { method, _ in
    throw ProbeAPIError(code: "host_code", message: "\(method) refused")
}
precondition(hosted.ok && hosted.result == "Error: host_code: host.fail refused")
let report: [String: Any] = [
    "library": "IcliKit",
    "comparison": comparison,
    "installed_version": packages["version"] ?? "",
    "layout": environment["layout"] ?? "",
    "launchd_api_count": launchdAPIs.count,
    "device_feature_api_count": deviceFeatureAPIs.count,
    "system_settings_api_count": systemSettingsAPIs.count,
    "device_control_api_count": deviceControlAPIs.count,
    "developer_mode": developerMode,
    "low_power_mode": lowPower,
    "time_zone": zone,
    "probe_available": probeAvailable(),
    "probe_result": probe.result ?? "",
    "probe_host_error": hosted.result ?? "",
]
try print(String(decoding: JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))

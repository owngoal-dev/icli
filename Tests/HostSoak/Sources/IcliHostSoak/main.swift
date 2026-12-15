import Darwin
import Dispatch
import Foundation
import IcliKit

var failures: [String] = []
var report: [String: Any] = [:]
func check(_ name: String, _ ok: Bool, _ detail: Any) { report[name] = ["passed": ok, "detail": detail]; if !ok { failures.append(name) } }

final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock(); private var value: T
    init(_ value: T) { self.value = value }
    func with<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}
func cpuSeconds() -> Double {
    var u = rusage(); getrusage(RUSAGE_SELF, &u)
    return [u.ru_utime, u.ru_stime].reduce(0) { $0 + Double($1.tv_sec) + Double($1.tv_usec) / 1e6 }
}
func onWorker<T>(_ body: @escaping () -> T) -> T {
    var value: T?; let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { value = body(); done.signal() }; done.wait()
    return value!
}
func encodable(_ v: Any) -> Bool { JSONSerialization.isValidJSONObject(v) && (try? JSONSerialization.data(withJSONObject: v)) != nil }

let iterations = Int(ProcessInfo.processInfo.environment["SOAK_ITERATIONS"] ?? "") ?? 150
let scratch = JailbreakRoot.current.scratchDirectory() + "/icli-host-soak-\(getpid())"
try FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)

// 1. Screen captures settle after async surface reclamation (5s).
_ = onWorker { try? takeScreenshot(path: scratch + "/warm.jpg") }
let before = footprintMB()
let captures = onWorker { () -> Int in
    var done = 0
    for i in 0 ..< iterations {
        autoreleasepool {
            _ = screenInfo(); _ = rotationInfo()
            if (try? takeScreenshot(path: scratch + "/shot-\(i % 4).jpg")) != nil { done += 1 }
        }
    }
    return done
}
let peak = footprintMB(); sleep(5); let after = footprintMB()
check("capture_footprint", captures == iterations && after - before < 60,
      ["captures": captures, "before_mb": before, "peak_mb": peak, "settled_mb": after, "growth_mb": after - before])

// 2. Concurrent reads from eight workers (elements errors are expected without accessibility).
let group = DispatchGroup(), errors = Locked<[String]>([]), concurrentFootprint = footprintMB()
let calls: [(String, () throws -> Any)] = [
    ("frontmost", { frontmostApp() }), ("elements", { try uiElements(maxElements: 200) }),
    ("jetsam", { try jetsamSnapshot() }), ("services", { try listServices() }),
    ("processes", { try listProcesses(filter: nil) }), ("apps", { try listApps() }),
    ("brightness", { autoBrightness() as Any }), ("bootstrap", { JailbreakRoot.current.jbroot }),
]
for worker in 0 ..< 8 {
    DispatchQueue.global().async(group: group) {
        for round in 0 ..< max(iterations / 5, 10) {
            autoreleasepool {
                let (name, call) = calls[(worker + round) % calls.count]
                do { if !encodable(["value": try call()]) { errors.with { $0.append("\(name): not JSON-encodable") } } }
                catch where name != "elements" { errors.with { $0.append("\(name): \(error)") } }
                catch {}
            }
        }
    }
}
group.wait()
let errList = errors.with { $0 }
check("concurrent_reads", errList.isEmpty, ["errors": Array(errList.prefix(10)), "growth_mb": footprintMB() - concurrentFootprint])

// 3. Syslog capture does not spin a worker; cancelled streams end once with no late entries.
let cpuBefore = cpuSeconds(), syslog = onWorker { try? captureSyslog(seconds: 2, maxLines: 50) }, syslogCPU = cpuSeconds() - cpuBefore
check("syslog_worker_wait", syslog != nil && syslogCPU < 1.0, ["cpu_seconds": syslogCPU])
let streamResults = onWorker { () -> [String: Any] in
    var late = 0, ends: [String] = []
    for _ in 0 ..< 20 {
        let count = Locked(0)
        guard let stream = try? SyslogStream(handler: { _ in count.with { $0 += 1 }; return true }) else { return ["error": "unified log stream unavailable"] }
        Thread.sleep(forTimeInterval: 0.1); stream.cancel()
        let atCancel = count.with { $0 }; Thread.sleep(forTimeInterval: 0.05)
        late += count.with { $0 } - atCancel; ends.append(stream.wait(timeout: 2)?.rawValue ?? "none")
    }
    let timed = try? SyslogStream(seconds: 0.5, handler: { _ in true })
    return ["late_entries": late, "ends": Set(ends).sorted(), "timed_end": timed?.wait(timeout: 3)?.rawValue ?? "none"]
}
check("syslog_stream_cancel", streamResults["late_entries"] as? Int == 0 && streamResults["ends"] as? [String] == ["cancelled"] && streamResults["timed_end"] as? String == "duration", streamResults)

// 4. Plists and preferences with non-finite reals stay JSON-encodable.
let plistPath = scratch + "/nan.plist"
try """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>nan</key><real>nan</real><key>inf</key><real>+infinity</real>
<key>nested</key><array><real>-infinity</real><date>2026-10-03T00:00:00Z</date><data>AQI=</data></array></dict></plist>
""".write(toFile: plistPath, atomically: true, encoding: .utf8)
let plist = try readPlist(plistPath); check("nan_plist", encodable(plist), plist)
let domain = "dev.owngoal.icli.HostSoak", cfDomain = domain as CFString, cfUser = "mobile" as CFString
func setPref(_ k: String, _ v: CFPropertyList?) { CFPreferencesSetValue(k as CFString, v, cfDomain, cfUser, kCFPreferencesAnyHost) }
func syncPrefs() { CFPreferencesSynchronize(cfDomain, cfUser, kCFPreferencesAnyHost) }
setPref("nan", NSNumber(value: Double.nan)); setPref("list", [NSNumber(value: Double.infinity)] as CFArray); syncPrefs()
let preference = try readPreference(domain: domain, key: nil, user: .mobile); check("nan_preference", encodable(preference), preference)
for k in ["nan", "list"] { setPref(k, nil) }; syncPrefs()

// 5. Blocking XPC call stays bounded.
let start = Date(), developer = onWorker { try? developerModeStatus() }
check("developer_mode_bounded", Date().timeIntervalSince(start) < 15, ["answered": developer != nil])

// 6. Accessibility switches restore after querying an unlocked foreground app.
let accessibility = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW)
func switchesOn() -> [Bool] {
    ["_AXSApplicationAccessibilityEnabled", "_AXSAutomationEnabled"].map {
        dlsym(accessibility, $0).map { unsafeBitCast($0, to: (@convention(c) () -> Bool).self)() } ?? false
    }
}
_ = try? launchApp("com.apple.Preferences")
if lockState()["locked"] as? Bool == true {
    check("accessibility_restore", true, "skipped: the device is locked")
} else {
    restoreAccessibilitySwitches(); let initial = switchesOn(); var queryError = ""
    do { _ = try uiElements(maxElements: 20) } catch { queryError = "\(error)" }
    let during = switchesOn(); restoreAccessibilitySwitches(); let restored = switchesOn()
    check("accessibility_restore", during == [true, true] && restored == initial,
          ["initial": initial, "during_query": during, "after_restore": restored, "query_error": queryError])
}
_ = try? pressButton("home")

// 7. Envelope.printJSON survives non-finite numbers and non-JSON Foundation types.
let printed = Pipe(), savedOut = dup(STDOUT_FILENO)
dup2(printed.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
Envelope.printJSON(["value": Double.nan, "when": Date(), "bytes": Data([1])])
fflush(stdout); dup2(savedOut, STDOUT_FILENO); close(savedOut); try printed.fileHandleForWriting.close()
let printedText = String(decoding: printed.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
check("envelope_nan", printedText.contains("\"value\" : \"nan\""), printedText)

// exit() skips top-level defers; sleep lets cfprefsd settle (Dopamine keeps non-Apple domains in jbroot).
try? FileManager.default.removeItem(atPath: scratch); sleep(1)
let prefFile = "/var/mobile/Library/Preferences/\(domain).plist"
for p in Set([prefFile, JailbreakRoot.current.jbrootPath(prefFile)]) { try? FileManager.default.removeItem(atPath: p) }
report["iterations"] = iterations; report["failures"] = failures; report["footprint_mb"] = footprintMB()
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8))
exit(failures.isEmpty ? 0 : 1)

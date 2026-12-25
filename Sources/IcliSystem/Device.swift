import Darwin
import Foundation
import IcliSystemPrivate

public func deviceSnapshot() throws -> [String: Any] {
    let root = JailbreakRoot.current, info = ProcessInfo.processInfo, v = info.operatingSystemVersion
    var uts = utsname()
    uname(&uts)
    let disk = try URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
    let boot = (try? sysJSON(icli_boot_info_json(), "boot info")) ?? [:]
    return [
        "model": cStr(&uts.machine), "sysname": cStr(&uts.sysname), "kernel": cStr(&uts.release),
        "boot_time": boot["boot_time"] ?? 0, "boot_session_uuid": boot["boot_session_uuid"] ?? "",
        "uptime_seconds": boot["uptime_seconds"] ?? 0,
        "ios_version": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
        "host": cStr(&uts.nodename), // ProcessInfo.hostName asks DNS for the device's own address and can wait 30 seconds.
        "memory_bytes": info.physicalMemory, "processor_count": info.processorCount,
        "storage": ["total_bytes": disk.volumeTotalCapacity ?? 0, "available_bytes": disk.volumeAvailableCapacity ?? 0],
        "jailbreak": [
            "layout": root.layout.map { $0.rawValue as Any } ?? NSNull(),
            "jbroot": root.layout == nil ? NSNull() : root.jbroot as Any,
            "source": root.source,
        ] as [String: Any],
    ]
}

private func cStr(_ v: inout some Any) -> String {
    withUnsafeBytes(of: &v) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
}

import Foundation
import IcliSystemPrivate

public func listApps() throws -> [String: Any] {
    var apps = takeCString(icli_apps_json())
        .flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [[String: Any]] } ?? []
    let dirs = [
        "/Applications", "/var/containers/Bundle/Application", JailbreakRoot.current.jbrootPath("/Applications"),
        "/cores/binpack/Applications", "/private/var/containers/Bundle/tweaksupport/Applications",
    ]
    for dir in dirs {
        for name in dirFiles(dir, suffix: ".app") {
            let path = (dir as NSString).appendingPathComponent(name)
            let info = NSDictionary(contentsOfFile: path + "/Info.plist")
            apps.append([
                "name": info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String ?? name,
                "bundle_id": info?["CFBundleIdentifier"] as? String ?? "",
                "bundle_path": path,
            ])
        }
    }
    var seen = Set<String>()
    apps = apps.filter { ($0["bundle_id"] as? String).map { seen.insert($0).inserted } ?? true }
    return ["apps": apps, "count": apps.count]
}

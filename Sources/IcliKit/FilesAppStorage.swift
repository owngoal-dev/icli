import Darwin
import Foundation

// Standalone (no IcliPrivate/Internal): compiled directly by scripts/test-system-settings.sh.

enum FilesAppStorage {
    static let defaultGroupsRoot = "/var/mobile/Containers/Shared/AppGroup"
    static let metadataFilename = ".com.apple.mobile_container_manager.metadata.plist"
    static let localStorageIdentifier = "group.com.apple.FileProvider.LocalStorage"
    static let storageSubpath = "File Provider Storage"

    static func locate(in groups: String = defaultGroupsRoot) throws -> String {
        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: groups)
        } catch {
            if isMissingPath(error) {
                throw IcliError.unavailable("the Files app has no storage on this device yet; open Files once and try again")
            }
            if isPermissionDenied(error) {
                throw IcliError.unavailable(
                    "cannot list container metadata in \(groups): \(error.localizedDescription); "
                        + "the process needs the com.apple.private.security.storage.MobileContainerManager entitlement",
                )
            }
            throw IcliError.unavailable("cannot inspect \(groups): \(error.localizedDescription)")
        }

        var deniedCount = 0
        var firstDenied: String?
        var firstReadError: String?

        for name in entries.sorted() {
            let metadataPath = "\(groups)/\(name)/\(metadataFilename)"
            let data: Data
            do {
                data = try Data(contentsOf: URL(fileURLWithPath: metadataPath))
            } catch {
                if isMissingPath(error) { continue }
                if isPermissionDenied(error) {
                    deniedCount += 1
                    firstDenied = firstDenied ?? error.localizedDescription
                } else {
                    firstReadError = firstReadError ?? error.localizedDescription
                }
                continue
            }
            let plist: Any
            do {
                plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            } catch {
                firstReadError = firstReadError ?? error.localizedDescription
                continue
            }
            if let metadata = plist as? [String: Any],
               metadata["MCMMetadataIdentifier"] as? String == localStorageIdentifier
            {
                return "\(groups)/\(name)/\(storageSubpath)"
            }
        }

        if deniedCount > 0 {
            throw IcliError.unavailable(
                "cannot read container metadata in \(groups) (\(deniedCount) denied: \(firstDenied ?? "permission denied")); "
                    + "the process needs the com.apple.private.security.storage.MobileContainerManager entitlement",
            )
        }
        if let firstReadError {
            throw IcliError.unavailable("cannot read container metadata in \(groups): \(firstReadError)")
        }
        throw IcliError.unavailable("the Files app has no storage on this device yet; open Files once and try again")
    }

    private static func isMissingPath(_ error: Error) -> Bool {
        matches(error, cocoaCodes: [NSFileReadNoSuchFileError, NSFileNoSuchFileError], posixCodes: [ENOENT, ENOTDIR])
    }

    private static func isPermissionDenied(_ error: Error) -> Bool {
        matches(error, cocoaCodes: [NSFileReadNoPermissionError], posixCodes: [EPERM, EACCES])
    }

    private static func matches(_ error: Error, cocoaCodes: [Int], posixCodes: [Int32]) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 4 {
            if ns.domain == NSCocoaErrorDomain, cocoaCodes.contains(ns.code) { return true }
            if ns.domain == NSPOSIXErrorDomain, posixCodes.contains(Int32(ns.code)) { return true }
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }
}

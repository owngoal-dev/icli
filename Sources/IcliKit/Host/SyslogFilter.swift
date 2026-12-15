import Foundation

// Foundation only: compiled standalone by scripts/test-syslog.sh.
public struct SyslogFilter: Sendable, Hashable {
    public static let levels = ["all", "debug", "info", "default", "notice", "error", "fault"]
    public static let maximumFieldBytes = 1024
    public var process: String?
    public var pid: Int32?
    public var subsystem: String?
    public var category: String?
    public var messageContains: String?
    public var level: String

    public init(
        process: String? = nil, pid: Int32? = nil, subsystem: String? = nil,
        category: String? = nil, messageContains: String? = nil, level: String = "all") {
        self.process = process; self.pid = pid; self.subsystem = subsystem
        self.category = category; self.messageContains = messageContains; self.level = level
    }

    public var problem: String? {
        if !Self.levels.contains(level) { return "level must be one of " + Self.levels.joined(separator: ", ") }
        if let pid, pid <= 0 { return "pid must be positive" }
        let invalid = [process, subsystem, category, messageContains].compactMap(\.self)
            .contains { $0.contains("\0") || $0.utf8.count > Self.maximumFieldBytes }
        return invalid ? "filters must be at most \(Self.maximumFieldBytes) bytes with no NUL" : nil
    }
}

public struct SyslogEntry: Sendable, Hashable {
    public var date: Date?
    public var process: String
    public var pid: Int32
    public var subsystem: String
    public var category: String
    public var level: String
    public var message: String

    public init(
        date: Date?, process: String, pid: Int32, subsystem: String,
        category: String, level: String, message: String) {
        self.date = date; self.process = process; self.pid = pid; self.subsystem = subsystem
        self.category = category; self.level = level; self.message = message
    }

    public var jsonObject: [String: Any] {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [
            "process": process, "pid": Int(pid), "message": message, "subsystem": subsystem,
            "category": category, "level": level, "date": date.map(formatter.string(from:)) ?? "",
        ]
    }
}

public enum SyslogStreamEnd: String, Sendable {
    case cancelled, duration, entryLimit = "entry_limit", handler, interrupted
}

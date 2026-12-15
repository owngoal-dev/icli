import Foundation
import IcliPrivate
import IcliSystem

public func captureSyslog(
    seconds: TimeInterval, process: String? = nil, level: String = "all", maxLines: Int = 500,
    subsystem: String? = nil, category: String? = nil, messageContains: String? = nil, pid: Int32? = nil) throws -> [String: Any] {
    try captureSyslog(
        seconds: seconds,
        filter: SyslogFilter(process: process, pid: pid, subsystem: subsystem, category: category, messageContains: messageContains, level: level),
        maxLines: maxLines
    )
}

public func captureSyslog(seconds: TimeInterval, filter: SyslogFilter, maxLines: Int = 500) throws -> [String: Any] {
    try ensure(seconds.isFinite && (0.1 ... 60).contains(seconds) && (1 ... 5000).contains(maxLines), "seconds must be 0.1–60 and max-lines 1–5000")
    if let problem = filter.problem { throw IcliError.failed(problem) }
    return try bridgeJSON(icli_syslog_json(
        seconds, filter.process, filter.pid ?? 0, filter.subsystem,
        filter.category, filter.messageContains, filter.level, Int32(maxLines)
    ), "unified log response")
}

public final class SyslogStream: @unchecked Sendable {
    public static let secondsRange: ClosedRange<TimeInterval> = 0.1 ... 86400
    public static let maxEntriesRange: ClosedRange<Int> = 1 ... 1_000_000
    private let handle: UnsafeMutableRawPointer
    private let state: State

    public init(
        filter: SyslogFilter = SyslogFilter(), seconds: TimeInterval? = nil, maxEntries: Int? = nil,
        handler: @escaping @Sendable (SyslogEntry) -> Bool, onEnd: (@Sendable (SyslogStreamEnd) -> Void)? = nil) throws {
        if let problem = filter.problem { throw IcliError.failed(problem) }
        if let seconds { try ensure(seconds.isFinite && Self.secondsRange.contains(seconds), "seconds must be 0.1–86400") }
        if let maxEntries { try ensure(Self.maxEntriesRange.contains(maxEntries), "max-entries must be 1–1000000") }
        let state = State(onEnd: onEnd)
        let entry: IcliSyslogEntryHandler = { process, pid, subsystem, category, level, message, date in
            handler(SyslogEntry(
                date: date.isNaN ? nil : Date(timeIntervalSince1970: date),
                process: cfString(process), pid: pid, subsystem: cfString(subsystem),
                category: cfString(category), level: cfString(level), message: cfString(message)
            ))
        }
        guard let handle = icli_syslog_stream_open(
            filter.process, filter.pid ?? 0, filter.subsystem, filter.category, filter.messageContains,
            filter.level, seconds ?? 0, maxEntries ?? 0, entry, { reason, _ in state.finish(streamEnd(reason)) }
        ) else { throw IcliError.unavailable("unified log stream unavailable") }
        self.handle = handle; self.state = state
    }

    deinit { icli_syslog_stream_release(handle) }
    public func cancel() { icli_syslog_stream_cancel(handle) }
    public var end: SyslogStreamEnd? { state.current }

    @discardableResult
    public func wait(timeout: TimeInterval? = nil) -> SyslogStreamEnd? {
        state.wait(until: timeout.map { Date(timeIntervalSinceNow: $0) })
    }

    private final class State: @unchecked Sendable {
        private let condition = NSCondition()
        private var reason: SyslogStreamEnd?
        private let onEnd: (@Sendable (SyslogStreamEnd) -> Void)?
        init(onEnd: (@Sendable (SyslogStreamEnd) -> Void)?) { self.onEnd = onEnd }
        var current: SyslogStreamEnd? { condition.lock(); defer { condition.unlock() }; return reason }

        func finish(_ end: SyslogStreamEnd) {
            condition.lock()
            guard reason == nil else { condition.unlock(); return }
            reason = end; condition.broadcast(); condition.unlock()
            onEnd?(end)
        }

        func wait(until deadline: Date?) -> SyslogStreamEnd? {
            condition.lock(); defer { condition.unlock() }
            while reason == nil {
                guard let deadline else { condition.wait(); continue }
                if !condition.wait(until: deadline) { break }
            }
            return reason
        }
    }
}

private func cfString(_ value: CFString?) -> String { value.map { $0 as String } ?? "" }

private func streamEnd(_ reason: IcliSyslogEnd) -> SyslogStreamEnd {
    switch reason {
    case IcliSyslogEndDuration: .duration
    case IcliSyslogEndEntryLimit: .entryLimit
    case IcliSyslogEndStopped: .handler
    case IcliSyslogEndInterrupted: .interrupted
    default: .cancelled
    }
}

public func syslogEntries(
    filter: SyslogFilter = SyslogFilter(), seconds: TimeInterval? = nil, maxEntries: Int? = nil, bufferLimit: Int = 1000) throws -> AsyncStream<SyslogEntry> {
    try ensure(bufferLimit > 0, "buffer limit must be positive")
    let (entries, continuation) = AsyncStream.makeStream(of: SyslogEntry.self, bufferingPolicy: .bufferingOldest(bufferLimit))
    let stream = try SyslogStream(filter: filter, seconds: seconds, maxEntries: maxEntries, handler: {
        if case .terminated = continuation.yield($0) { return false }; return true
    }, onEnd: { _ in continuation.finish() })
    // Retain the stream until the sequence terminates either way.
    continuation.onTermination = { _ in stream.cancel() }
    return entries
}

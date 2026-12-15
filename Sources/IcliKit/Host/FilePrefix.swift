import Darwin
import Foundation

// Standalone (no IcliSystem/Internal): compiled directly by scripts/test-syslog.sh.
struct FilePrefix {
    var data: Data, size: Int
    var truncated: Bool { data.count < size }

    // O_NONBLOCK + S_IFREG prevents blocking on FIFOs.
    static func read(_ path: String, limit: Int?) throws -> FilePrefix {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw FilePrefixError.open(String(cString: strerror(errno))) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw FilePrefixError.notRegular }
        let size = Int(info.st_size), wanted = min(size, limit ?? size)
        var data = Data(count: wanted), filled = 0
        while filled < wanted {
            let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + filled, wanted - filled) }
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { throw FilePrefixError.read(String(cString: strerror(errno))) }
            if n == 0 { break }
            filled += n
        }
        data.count = filled
        return FilePrefix(data: data, size: max(size, filled))
    }

    static func utf8Prefix(_ data: Data) -> Data {
        let bytes = [UInt8](data.suffix(4))
        guard let i = bytes.lastIndex(where: { $0 & 0xC0 != 0x80 }) else { return data }
        let lead = bytes[i], length = lead < 0xC0 ? 1 : lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : 2
        return bytes.count - i < length ? data.dropLast(bytes.count - i) : data
    }
}

enum FilePrefixError: Error {
    case open(String), notRegular, read(String)
    var message: String {
        switch self {
        case let .open(reason): "cannot open the file: \(reason)"
        case .notRegular: "not a regular file"
        case let .read(reason): "cannot read the file: \(reason)"
        }
    }
}

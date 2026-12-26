import Darwin
import Foundation

// On iDroid, idroid-installd mirrors the Applications bundles of a rootless or RootHide bootstrap into /var/containers and syncs when its FIFO is written.
enum IDroidInstalld {
    static let wakeFIFO = "/private/var/mobile/Media/iDroidInbox/.wake"

    static func isPresent(fifo: String = wakeFIFO) -> Bool {
        var st = stat()
        return lstat(fifo, &st) == 0 && (st.st_mode & S_IFMT) == S_IFIFO
    }

    // mobile can replace anything in this folder while icli runs as root: never follow a link, and write only to what opened as a FIFO.
    // Opening fails with ENXIO while nobody reads, so a reader that is reopening gets until the timeout. False means nobody was woken.
    static func wake(fifo: String = wakeFIFO, timeout: TimeInterval = 1) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var fd = open(fifo, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        while fd < 0, errno == ENXIO || errno == EINTR, ProcessInfo.processInfo.systemUptime < deadline {
            usleep(50000)
            fd = open(fifo, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var st = stat()
        // A reader that closes between open and write must not end icli, or an installation that links it, with SIGPIPE.
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFIFO, fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else { return false }
        var byte: UInt8 = 0x31
        // EAGAIN: the FIFO is full, so a wake is already waiting to be read.
        return write(fd, &byte, 1) == 1 || errno == EAGAIN
    }

    static let notListening = "idroid-installd is not listening on \(wakeFIFO)"
}

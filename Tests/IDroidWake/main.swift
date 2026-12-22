import Darwin
import Foundation

let work = CommandLine.arguments[1]
func path(_ name: String) -> String { work + "/" + name }
func check(_ ok: Bool, _ what: String) { guard ok else { print("FAIL \(what)"); exit(1) }; print("PASS \(what)") }
func wake(_ name: String, timeout: TimeInterval = 0) -> Bool { IDroidInstalld.wake(fifo: path(name), timeout: timeout) }

check(!IDroidInstalld.isPresent(fifo: path("none")) && !wake("none"), "no FIFO")

let original = Data("root:*:0:0\n".utf8)
try original.write(to: URL(fileURLWithPath: path("victim")))
symlink(path("victim"), path("link"))
check(!IDroidInstalld.isPresent(fifo: path("link")) && !wake("link"), "a link to a file is refused")
check(!IDroidInstalld.isPresent(fifo: path("victim")) && !wake("victim"), "a regular file is refused")
check(try Data(contentsOf: URL(fileURLWithPath: path("victim"))) == original, "the file behind the link is untouched")

mkfifo(path("fifo"), 0o600)
check(IDroidInstalld.isPresent(fifo: path("fifo")) && !wake("fifo"), "a FIFO nobody reads wakes nobody")
symlink(path("fifo"), path("fifo-link"))
let reader = open(path("fifo"), O_RDONLY | O_NONBLOCK)
check(!wake("fifo-link"), "a link to a FIFO is refused")
var byte: UInt8 = 0
check(wake("fifo") && read(reader, &byte, 1) == 1 && byte == 0x31, "a reader gets one byte")
var full = 0
while full < 1_000_000, wake("fifo") { full += 1; if full > 70000 { break } }
check(full > 70000, "a full FIFO counts as woken")
close(reader)

let late = Thread { usleep(200_000); _ = open(path("fifo"), O_RDONLY | O_NONBLOCK) }
late.start()
check(wake("fifo", timeout: 3), "a reader that opens late is waited for")

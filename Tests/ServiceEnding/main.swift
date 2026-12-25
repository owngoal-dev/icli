import Foundation

struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ good: Bool, _ what: String) throws { if !good { throw Fail(description: what) } }
func description(state: String, timeout: String) -> String {
    """
    system/dev.owngoal.icli.testdaemon = {
    \tactive count = 1
    \tpath = /private/var/jb/Library/LaunchDaemons/dev.owngoal.icli.testdaemon.plist
    \ttype = LaunchDaemon
    \tstate = \(state)

    \tprogram = /private/var/jb/usr/bin/sleep
    \tvoluntary exit timeout = 3
    \tminimum runtime = 10
    \texit timeout = \(timeout)
    \truns = 1

    \tendpoints = {
    \t\t"dev.owngoal.icli" = {
    \t\t\tstate = active
    \t\t\texit timeout = 99
    \t\t}
    \t}
    }
    """
}
func read(_ state: String, _ timeout: String) -> (Bool, TimeInterval) {
    let ending = ServiceEnding(description: description(state: state, timeout: timeout))
    return (ending.isSignalled, ending.exitTimeout)
}

do {
    try check(read("running", "5") == (false, 5), "a job that launchd left alone")
    try check(read("languishing", "5") == (false, 5), "a job that launchd gave up on")
    try check(read("SIGTERMed", "45") == (true, 45), "a job that is ending")
    try check(read("SIGKILLed", "5") == (true, 5), "a job that was killed")
    try check(read("SIGTERMed", "0") == (true, 20) && read("SIGTERMed", "soon") == (true, 20), "no usable limit")
    for text in [nil, "", "Could not find service"] {
        let ending = ServiceEnding(description: text)
        try check(!ending.isSignalled && ending.exitTimeout == 20, "without a description")
    }
    print("service ending: all checks passed")
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

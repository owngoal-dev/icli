import Foundation

struct Fail: Error, CustomStringConvertible { let description: String }
func check(_ good: Bool, _ what: String) throws { if !good { throw Fail(description: what) } }

do {
    // 1. Waits while FrontBoard still reports a just-killed PID, then returns once it clears.
    do {
        let responses: [Int32] = [485, 485, 485, -1]
        var index = 0, clock: TimeInterval = 100, sleeps = [TimeInterval]()
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: 5, interval: 0.05,
            frontBoardPID: { defer { index += 1 }; return responses[min(index, responses.count - 1)] },
            sleep: { sleeps.append($0); clock += $0 },
            now: { clock }
        )
        try check(settled && index == 4 && sleeps == [0.05, 0.05, 0.05], "expected 3 polls before clearing")
    }

    // 2. Returns immediately when FrontBoard reports a different (relaunched) PID instead of stalling.
    do {
        var polls = 0, sleeps = 0
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: 5, interval: 0.05,
            frontBoardPID: { polls += 1; return 510 },
            sleep: { _ in sleeps += 1 },
            now: { 0 }
        )
        try check(settled && polls == 1 && sleeps == 0, "must not stall when app relaunched with a new PID")
    }

    // 3. Returns immediately when FrontBoard is unavailable (-1 or 0).
    for unavailable: Int32 in [-1, 0] {
        var polls = 0, sleeps = 0
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: 5, interval: 0.05,
            frontBoardPID: { polls += 1; return unavailable },
            sleep: { _ in sleeps += 1 },
            now: { 0 }
        )
        try check(settled && polls == 1 && sleeps == 0, "unavailable FrontBoard (\(unavailable)) must skip wait")
    }

    // 4. Handles multiple killed PIDs and stops only once none of them remain.
    do {
        let responses: [Int32] = [485, 486, 486, 512]
        var index = 0, clock: TimeInterval = 0
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [-1, 0, 485, 486], timeout: 5, interval: 0.05,
            frontBoardPID: { defer { index += 1 }; return responses[min(index, responses.count - 1)] },
            sleep: { clock += $0 },
            now: { clock }
        )
        try check(settled && index == 4, "must wait across all positive killed PIDs until another PID or -1 appears")
    }

    // 5. Best-effort timeout: clamps final sleep, stops at deadline, and returns false without throwing.
    do {
        var clock: TimeInterval = 10, polls = 0, sleeps = [TimeInterval]()
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: 0.12, interval: 0.05,
            frontBoardPID: { polls += 1; return 485 },
            sleep: { sleeps.append($0); clock += $0 },
            now: { clock }
        )
        try check(!settled && polls == 4 && sleeps.count == 3
                  && abs(sleeps[0] - 0.05) < 0.0001
                  && abs(sleeps[1] - 0.05) < 0.0001
                  && abs(sleeps[2] - 0.02) < 0.0001, "timeout must clamp final sleep to remaining deadline")
    }

    // 6. Clears on the exact final poll at the deadline and returns true.
    do {
        var clock: TimeInterval = 0, polls = 0
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: 0.10, interval: 0.05,
            frontBoardPID: { polls += 1; return polls < 3 ? 485 : -1 },
            sleep: { clock += $0 },
            now: { clock }
        )
        try check(settled && polls == 3 && abs(clock - 0.10) < 0.0001, "clearing on final poll at deadline must succeed")
    }

    // 7. Slow frontBoardPID advancing past deadline on first poll returns false without sleeping.
    do {
        var clock: TimeInterval = 0, sleeps = 0
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: 0.10, interval: 0.05,
            frontBoardPID: { clock += 0.25; return 485 },
            sleep: { _ in sleeps += 1 },
            now: { clock }
        )
        try check(!settled && sleeps == 0, "past-deadline first poll must not sleep")
    }

    // 8. Empty or non-positive killedPIDs skips querying FrontBoard altogether.
    for empty in [[], [0, -1]] as [[Int]] {
        var polls = 0
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: empty, timeout: 5, interval: 0.05,
            frontBoardPID: { polls += 1; return 485 },
            sleep: { _ in },
            now: { 0 }
        )
        try check(settled && polls == 0, "no valid killed PIDs (\(empty)) should skip FrontBoard polling")
    }

    // 9. Degenerate timeouts and intervals never busy-spin or loop infinitely.
    for badTimeout in [0, -1, .nan, .infinity, -.infinity] as [TimeInterval] {
        var polls = 0, sleeps = 0
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: badTimeout, interval: 0.05,
            frontBoardPID: { polls += 1; return 485 },
            sleep: { _ in sleeps += 1 },
            now: { 10 }
        )
        try check(!settled && polls == 1 && sleeps == 0, "degenerate timeout \(badTimeout) must poll once and return false")
    }
    for badInterval in [0, -1, .nan, .infinity, -.infinity] as [TimeInterval] {
        var clock: TimeInterval = 0, sleeps = [TimeInterval]()
        let settled = AppTermination.waitForFrontBoardExit(
            killedPIDs: [485], timeout: 0.12, interval: badInterval,
            frontBoardPID: { 485 },
            sleep: { sleeps.append($0); clock += $0 },
            now: { clock }
        )
        try check(!settled && sleeps.count == 3 && sleeps.allSatisfy { $0 > 0 },
                  "degenerate interval \(badInterval) must fall back to positive poll interval")
    }

    print("app termination: all checks passed")
} catch { FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8)); exit(1) }

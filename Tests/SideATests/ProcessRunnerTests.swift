import Foundation
@testable import SideA
import Testing

@Test func aChildThatFillsStderrStillFinishes() async {
    let run = await ProcessRunner.run("/bin/sh", ["-c", "head -c 300000 /dev/zero | tr '\\0' e >&2; echo done"], timeout: 10)
    #expect(!run.timedOut && run.status == 0)
    #expect(run.errors.count == 300_000)
    #expect(String(decoding: run.output, as: UTF8.self) == "done\n")
}

@Test func aRunPastItsTimeoutIsStopped() async {
    let run = await ProcessRunner.run("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 0.1; done"], timeout: 0.5)
    #expect(run.timedOut && run.status != 0)
    #expect(run.elapsed < 5)
}

@Test func stdinIsTheInputOrNothing() async {
    let input = Data(String(repeating: "line\n", count: 40_000).utf8)
    let echoed = await ProcessRunner.run("/bin/cat", [], input: input, timeout: 10)
    #expect(echoed.output == input)
    let empty = await ProcessRunner.run("/bin/cat", [], timeout: 10)
    #expect(!empty.timedOut && empty.status == 0 && empty.output.isEmpty)
}

@Test func aFailureComesBackWithItsStatusAndStderr() async {
    let run = await ProcessRunner.run("/bin/sh", ["-c", "echo \"$SIDEA_RUNNER_TEST${HOME:+home}\" >&2; exit 3"],
                                      environment: ["SIDEA_RUNNER_TEST": "set-"], removing: ["HOME"], timeout: 10)
    #expect(run.status == 3 && run.launchError == nil)
    #expect(String(decoding: run.errors, as: UTF8.self) == "set-\n")
}

@Test func aMissingProgramSaysWhy() async {
    let run = await ProcessRunner.run("/nonexistent/side-a-runner-test", [], timeout: 10)
    #expect(run.launchError != nil && run.status == -1 && run.output.isEmpty)
}

/// More long waits at once than the global queue has threads for (each hosted session's `tmux wait-for` is one): every
/// one still ends at its timeout, not when its child happens to exit.
@Test func manyRunsWaitingAtOnceEachEndAtTheirTimeout() async {
    let runs = 100, started = ContinuousClock.now
    let stopped = await withTaskGroup(of: Bool.self) { group in
        for _ in 0..<runs { group.addTask { await ProcessRunner.run("/bin/sleep", ["30"], timeout: 0.5).timedOut } }
        return await group.reduce(into: 0) { $0 += $1 ? 1 : 0 }
    }
    #expect(stopped == runs)
    #expect(ContinuousClock.now - started < .seconds(15))
}

@Test func aChildHoldingThePipeOpenDoesNotOutlastTheTimeout() async {
    let run = await ProcessRunner.run("/bin/sh", ["-c", "echo early; sleep 6 & exit 0"], timeout: 0.5)
    #expect(run.timedOut)
    #expect(run.elapsed < 4)
}

/// Blocks every thread the global pool will give, as a pile of pipe reads once did; how many it took, and the way out.
private func fillGlobalPool(_ blockers: Int) -> (filled: Int, release: @Sendable () -> Void) {
    let gate = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
    for _ in 0..<blockers { DispatchQueue.global().async { started.signal(); _ = gate.wait(timeout: .now() + 60) } }
    var filled = 0
    while filled < blockers, started.wait(timeout: .now() + 0.5) == .success { filled += 1 }
    return (filled, { for _ in 0..<blockers { gate.signal() } })
}

/// With the global pool full, a timeout still fires and an exit is still seen. The pool is given back once both are in.
@Test func aTimeoutFiresWhileTheGlobalPoolIsFull() async {
    let blockers = 200
    let pool = fillGlobalPool(blockers)
    defer { pool.release() }
    #expect(pool.filled < blockers, "the pool never filled, so this proves nothing")
    let stuck = await ProcessRunner.run("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 0.1; done"], timeout: 0.5)
    #expect(stuck.timedOut && stuck.elapsed < 10)
    let quick = await ProcessRunner.run("/bin/echo", ["ok"], timeout: 10)
    #expect(!quick.timedOut && quick.status == 0 && quick.output == Data("ok\n".utf8))
}

@Test func theTailscaleRunnerReturnsStatusAndOutputButNotASignal() async {
    let ran = await TailscaleCLI.run("/bin/sh", ["-c", "echo hello; exit 3"])
    #expect(ran?.status == 3 && ran?.stdout == Data("hello\n".utf8))
    #expect(await TailscaleCLI.run("/bin/sh", ["-c", "kill -9 $$"]) == nil)
    #expect(await TailscaleCLI.run("/nonexistent/tailscale", ["version"]) == nil)
}

@Test func theMacsNamesComeFromConfigdAsHostWouldGiveThem() {
    #expect(MacNames.computer != nil && MacNames.computer == Host.current().localizedName)
    #expect(MacNames.local?.hasSuffix(".local") == true && MacNames.local?.count ?? 0 > 6)
}

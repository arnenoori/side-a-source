import Foundation
import os
@testable import SideA
import SideAProtocol
import Testing

private final class Lines: Sendable {
    private let lines = OSAllocatedUnfairLock(initialState: [String]())
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

/// A queue standing in for the main thread, so a test can stop it without stopping the suite's.
private func probing(_ queue: DispatchQueue) -> StallWatchdog.Probe {
    StallWatchdog.Probe(name: "test queue", part: .main) { ran in queue.async(execute: ran) }
}

private func folder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sa-hang-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func hangFiles(_ folder: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("hang-") }.sorted()
}

/// Writes 3 MB where `sample` would write its report, to show the file is cut to the limit.
private func fakeSampler(_ folder: URL) -> HangSampler {
    HangSampler(folder: folder, tool: "/bin/sh") { ["-c", "head -c 3000000 /dev/zero > \"$1\"", "sh", $0.path] }
}

@Test func aStallIsReportedOnceWithOneSampleAndItsEndIsToo() async throws {
    let probed = DispatchQueue(label: "test.probed")
    let lines = Lines(), dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let watchdog = StallWatchdog(probes: [probing(probed)], reportAfter: .seconds(2), report: lines.add)
    watchdog.start(sampler: fakeSampler(dir))
    defer { watchdog.stop() }

    // Working normally: probes come back and nothing is said.
    #expect(await eventually { watchdog.answers >= 3 })
    #expect(lines.all.isEmpty && watchdog.stall() == nil)

    let gate = DispatchSemaphore(value: 0)
    probed.async { _ = gate.wait(timeout: .now() + 120) }
    defer { gate.signal() }
    #expect(await eventually { lines.all.contains { $0.hasPrefix("stall: sampled into hang-") } })
    #expect(watchdog.stall()?.what == .main)
    #expect(lines.all.filter { $0.hasPrefix("stall: the test queue hasn't run for 2 s") }.count == 1)
    let files = hangFiles(dir)
    #expect(files.count == 1 && files[0].hasSuffix("-test-queue.txt"))
    let attributes = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(files[0]).path)
    #expect(attributes[.size] as? Int == HangSampler.limit && attributes[.posixPermissions] as? Int == 0o600)

    // Still stuck a few seconds on: no second report, no second sample.
    let said = lines.all.count
    #expect(await eventually { (watchdog.stall()?.seconds ?? 0) >= 4 })
    #expect(lines.all.count == said)

    gate.signal()
    #expect(await eventually { lines.all.contains { $0.hasPrefix("stall: the test queue ran again after") } })
    #expect(watchdog.stall() == nil)

    // A second stall is reported, but one sample an hour is enough.
    let again = DispatchSemaphore(value: 0)
    probed.async { _ = again.wait(timeout: .now() + 120) }
    defer { again.signal() }
    #expect(await eventually { lines.all.contains("stall: not sampled, one was taken within the hour") })
    #expect(lines.all.filter { $0.hasPrefix("stall: the test queue hasn't run for") }.count == 2)
    #expect(hangFiles(dir).count == 1)
}

@Test func busyWorkThatAnswersWithinTheThresholdIsNoStall() async {
    let probed = DispatchQueue(label: "test.busy")
    let lines = Lines()
    let watchdog = StallWatchdog(probes: [probing(probed)], reportAfter: .seconds(2), report: lines.add)
    watchdog.start()
    defer { watchdog.stop() }
    // Half a second of work at a time, each queuing the next, so a probe waits behind one at most: busy, never stuck.
    @Sendable func work(_ left: Int) {
        probed.async {
            _ = DispatchSemaphore(value: 0).wait(timeout: .now() + 0.5)
            if left > 0 { work(left - 1) }
        }
    }
    work(6)
    #expect(await eventually { watchdog.answers >= 4 })
    #expect(lines.all.isEmpty && watchdog.stall() == nil)
}

@Test func onlyTheNewestThreeSamplesAreKept() async throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    for name in ["hang-2026-01-01-000000-a.txt", "hang-2026-01-02-000000-a.txt", "hang-2026-01-03-000000-a.txt", "remote.log"] {
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data("x".utf8))
    }
    let queue = DispatchQueue(label: "test.sampler"), lines = Lines()
    let sampler = HangSampler(folder: dir, tool: "/bin/sh") { ["-c", "echo report > \"$1\"", "sh", $0.path] }
    queue.async { sampler.sample("main-thread", on: queue, done: lines.add) }
    #expect(await eventually { !lines.all.isEmpty })
    #expect(lines.all.first?.hasPrefix("stall: sampled into hang-") == true)
    let left = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    #expect(left.count == 4 && left.contains("remote.log") && !left.contains("hang-2026-01-01-000000-a.txt"))
}

@Test func aSampleThatNeverStartedLeavesTheHourFree() async throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let tool = dir.appendingPathComponent("bin/sample")
    let queue = DispatchQueue(label: "test.unlaunchable"), lines = Lines()
    let sampler = HangSampler(folder: dir.appendingPathComponent("logs"), tool: tool.path) { [$0.path] }
    queue.async { sampler.sample("main-thread", on: queue, done: lines.add) }
    #expect(await eventually { lines.all.count == 1 })
    #expect(lines.all.first?.hasPrefix("stall: couldn't sample:") == true, "\(lines.all)")

    // The tool is there now: the next stall is sampled, not turned away for the hour the failed run never used.
    try FileManager.default.createDirectory(at: tool.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\necho report > \"$1\"\n".utf8).write(to: tool)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
    queue.async { sampler.sample("main-thread", on: queue, done: lines.add) }
    #expect(await eventually { lines.all.count == 2 })
    #expect(lines.all.last?.hasPrefix("stall: sampled into hang-") == true, "\(lines.all)")
}

/// The real tool, with the app's own arguments, on a child this test starts: sampling the test process itself would
/// pause every other test for as long.
@Test func sampleReadsAProcessOfTheSameUser() async throws {
    let dir = try folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["60"]
    try child.run()
    defer { child.terminate() }
    let queue = DispatchQueue(label: "test.sample"), lines = Lines(), pid = child.processIdentifier
    let sampler = HangSampler(folder: dir) { HangSampler.sampling(pid, into: $0) }
    queue.async { sampler.sample("main-thread", on: queue, done: lines.add) }
    #expect(await eventually(30) { !lines.all.isEmpty })
    #expect(lines.all.first?.hasPrefix("stall: sampled into hang-") == true, "\(lines.all)")
    let report = try hangFiles(dir).first.map { try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8) } ?? ""
    #expect(report.contains("Call graph") && report.contains("sleep"))
    #expect(HangSampler.sampling(getpid(), into: dir).first == "\(getpid())")
}

@Test func durationsAreSaidTheWayAPersonWould() {
    #expect(StallWatchdog.spoken(.seconds(10)) == "10 s")
    #expect(StallWatchdog.spoken(.seconds(600)) == "10 min")
    #expect(StallWatchdog.spoken(.seconds(22 * 3_600 + 180)) == "22 h 3 min")
}

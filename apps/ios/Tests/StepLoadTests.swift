import SideAProtocol
import XCTest
@testable import SideARemote

/// The steps an opening page left out load when an opened turn shows where they were.
@MainActor
final class StepLoadTests: XCTestCase {
    func testStepsAskedForDuringALoadComeAfterItAsFarAsTheEarliest() async throws {
        let store = TranscriptStore(["s": []])
        var asked: [Int] = []
        var release: CheckedContinuation<Void, Never>?
        store.onLoadSteps = { _, seq in
            asked.append(seq)
            if asked.count == 1 { await withCheckedContinuation { release = $0 } }
        }
        store.loadSteps("s", through: 164)
        for _ in 0..<100 where release == nil { try await Task.sleep(for: .milliseconds(10)) }
        store.loadSteps("s", through: 121)
        store.loadSteps("s", through: 200)
        XCTAssertEqual(store.stepLoads["s"], .loading)
        release?.resume()
        for _ in 0..<100 where store.stepLoads["s"] != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(asked, [164, 121], "one load at a time, the next as far as the earliest row that asked")
        XCTAssertNil(store.stepLoads["s"])
    }

    func testAFailedLoadWaitsForTryAgainAndKeepsHowFarItWasAsked() async throws {
        let store = TranscriptStore(["s": []])
        var asked: [Int] = []
        var fails = true
        store.onLoadSteps = { _, seq in
            asked.append(seq)
            if fails { throw URLError(.timedOut) }
        }
        store.loadSteps("s", through: 121)
        for _ in 0..<100 where store.stepLoads["s"] != .failed { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.stepLoads["s"], .failed)
        store.loadSteps("s", through: 300)
        XCTAssertEqual(asked, [121], "a row coming into view again doesn't retry by itself")
        fails = false
        store.loadSteps("s", through: 300, again: true)
        for _ in 0..<100 where store.stepLoads["s"] != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(asked, [121, 121])
        XCTAssertNil(store.stepLoads["s"])
    }
}

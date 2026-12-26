import Foundation
import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class TerminalScrollTests: XCTestCase {
    private let up = TermMouse.wheel(up: true, column: 1, row: 1)
    private let down = TermMouse.wheel(up: false, column: 1, row: 1)
    private let fineUp = TermMouse.wheel(up: true, fine: true, column: 1, row: 1)
    private let fineDown = TermMouse.wheel(up: false, fine: true, column: 1, row: 1)
    private let start = Date(timeIntervalSince1970: 1000)

    private func times(_ count: Int, _ step: [UInt8]) -> [UInt8] { (0..<count).flatMap { _ in step } }

    // MARK: The steps

    func testASwipeAsksOnceAndGoesOnWhenTheHistoryIsUp() {
        var steps = WheelSteps()
        steps.begin(showing: false)
        XCTAssertEqual(steps.move(rows: 0.6, column: 1, row: 1, now: start), [])
        XCTAssertEqual(steps.move(rows: 0.6, column: 1, row: 1, now: start), up)
        XCTAssertEqual(steps.move(rows: 2, column: 1, row: 1, now: start + 0.1), [], "tmux hasn't answered")
        XCTAssertTrue(steps.waiting)
        steps.mode(showing: true)
        XCTAssertEqual(steps.move(rows: 0, column: 1, row: 1, now: start + 0.2), times(3, fineUp), "the distance swiped while waiting")
        XCTAssertEqual(steps.move(rows: 13, column: 1, row: 1, now: start + 0.3), times(2, up))
        XCTAssertEqual(steps.move(rows: 0, column: 1, row: 1, now: start + 0.3), times(3, fineUp), "13 rows are 13 lines")
        XCTAssertEqual(steps.move(rows: -2.4, column: 1, row: 1, now: start + 0.4), times(2, fineDown))
    }

    func testAProgramThatTakesTheMouseGetsPlainStepsAndNoFlood() {
        var steps = WheelSteps()
        steps.begin(showing: false)
        XCTAssertEqual(steps.move(rows: 1, column: 1, row: 1, now: start), up)
        XCTAssertEqual(steps.move(rows: 2, column: 1, row: 1, now: start + WheelSteps.answer + 0.1), times(2, up))
        XCTAssertEqual(steps.move(rows: 50, column: 1, row: 1, now: start + 1), times(WheelSteps.burst, up))
        XCTAssertEqual(steps.move(rows: 0, column: 1, row: 1, now: start + 1), [], "played back after the finger is done")
        steps.begin(showing: false)
        XCTAssertEqual(steps.move(rows: -1, column: 1, row: 1, now: start + 2), down, "the next swipe has nothing to ask")
    }

    /// The computer says "no history" on every new connection, also of a program that takes the mouse.
    func testTheFirstSwipeOnAConnectionReachesAProgramAsPlainSteps() {
        var steps = WheelSteps()
        steps.mode(showing: false)
        steps.begin(showing: false)
        XCTAssertEqual(steps.move(rows: -1, column: 1, row: 1, now: start), down)
        XCTAssertEqual(steps.move(rows: 1, column: 1, row: 1, now: start), up)
        XCTAssertEqual(steps.move(rows: 2, column: 1, row: 1, now: start + WheelSteps.answer + 0.1), times(2, up), "never a one-line step")
    }

    func testTheEndOfTheHistoryDropsWhatIsLeft() {
        var steps = WheelSteps()
        steps.begin(showing: true)
        XCTAssertEqual(steps.move(rows: -1, column: 1, row: 1, now: start), fineDown)
        steps.mode(showing: false)
        XCTAssertEqual(steps.move(rows: -9, column: 1, row: 1, now: start), [])
        XCTAssertEqual(steps.move(rows: 2, column: 1, row: 1, now: start), up + times(2, fineUp), "tmux is known, so nothing to ask")
        // That answer never came: a program took the mouse since.
        steps.begin(showing: false)
        XCTAssertEqual(steps.move(rows: 3, column: 1, row: 1, now: start), up)
    }

    func testAFlingSlowsDownAndEndsLikeAScrollViews() {
        var fling = Fling(velocity: 2000)
        var distance = 0.0, ticks = 0
        while !fling.ended, ticks < 1000 {
            distance += fling.distance(after: 1.0 / 30)
            ticks += 1
        }
        XCTAssertEqual(distance, 1000, accuracy: 20)
        XCTAssertEqual(Double(ticks) / 30, 2.3, accuracy: 0.2)
        XCTAssertTrue(Fling(velocity: 5).ended)
    }

    // MARK: The model

    private let pipe = FakeTerminal()

    private func model(scrolls: Bool = true, owner: String = "phone") async throws -> TerminalModel {
        let model = TerminalModel(name: "sa-app", session: pipe, unlock: TerminalUnlock { _, _ in true })
        model.scrolls = { scrolls }
        model.start()
        try await until { model.phase == .live }
        if owner != "phone" {
            pipe.yield.yield(.size(cols: 80, rows: 24, owner: owner))
            try await until { model.size?.owner == owner }
        }
        return model
    }

    private func until(_ condition: () async -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never happened", line: line)
    }

    private func show(_ history: Bool, _ model: TerminalModel) async throws {
        pipe.yield.yield(.copyMode(history))
        try await until { model.copyMode == history }
    }

    func testKeysTypedOverTheHistoryWaitForLiveAndKeepTheirOrder() async throws {
        let model = try await model()
        model.scroll(up)
        try await show(true, model)
        XCTAssertTrue(model.canReturn)
        model.send(Array("rm ".utf8))
        model.send(Array("-rf\r".utf8))
        XCTAssertEqual(model.keysHeld, 2)
        model.scroll(fineUp)
        try await until { await self.pipe.sent.count == 2 }
        let scrolled = await pipe.sent.reduce(Data(), +)
        XCTAssertEqual(scrolled, Data(up + fineUp), "only the swipe went out")

        model.backToLive()
        try await until { await self.pipe.lives == 1 }
        let early = await pipe.sent.count
        XCTAssertEqual(early, 2, "tmux hasn't left its history yet")
        try await show(false, model)
        try await until { await self.pipe.text.hasSuffix("rm -rf\r") }
        XCTAssertEqual(model.keysHeld, 0)
        XCTAssertFalse(model.canReturn)
    }

    func testAKeyRightAfterASwipeWaitsForTheAnswer() async throws {
        let model = try await model()
        model.scroll(up)
        model.send(Array("q".utf8))
        XCTAssertTrue(model.holdsKeys)
        XCTAssertEqual(model.keysHeld, 0, "nothing to show for a moment's wait")
        // No answer: a program took the step, and the key follows it.
        try await until { await self.pipe.text.hasSuffix("q") }
        let text = await pipe.text
        XCTAssertEqual(text, String(decoding: up, as: UTF8.self) + "q")
    }

    func testLeavingTheTerminalEndsItsOwnScrollingOnly() async throws {
        let mine = try await model()
        mine.scroll(up)
        try await show(true, mine)
        mine.stop()
        try await until { await self.pipe.closed }
        let lives = await pipe.lives
        XCTAssertEqual(lives, 1)
    }

    func testLeavingTheTerminalLeavesTheComputersScrollingAlone() async throws {
        let model = try await model()
        try await show(true, model)
        XCTAssertTrue(model.canReturn, "but it can be ended by hand")
        model.stop()
        try await until { await self.pipe.closed }
        let lives = await pipe.lives
        XCTAssertEqual(lives, 0)
    }

    func testScrollingOnInTheComputersHistoryDoesNotMakeItThePhones() async throws {
        let model = try await model()
        try await show(true, model)
        model.scroll(up)
        model.stop()
        try await until { await self.pipe.closed }
        let lives = await pipe.lives
        XCTAssertEqual(lives, 0)
    }

    func testTheTerminalsOwnAnswersAreNotKeysWaiting() async throws {
        let model = try await model()
        try await show(true, model)
        model.send(Array("\u{1B}[O".utf8))
        XCTAssertEqual(model.keysHeld, 0)
        try await until { await self.pipe.text == "\u{1B}[O" }
    }

    func testAnOlderComputerIsNeverScrolled() async throws {
        let model = try await model(scrolls: false)
        model.scroll(up)
        try await show(true, model)
        XCTAssertFalse(model.canReturn)
        model.send(Array("q".utf8))
        try await until { await self.pipe.text.hasSuffix("q") }
        let text = await pipe.text
        XCTAssertEqual(text, "q", "keys go as they always did")
    }

    func testASwipeDoesNothingWhileTheComputerHoldsTheSize() async throws {
        let model = try await model(owner: "mac")
        model.scroll(up)
        model.send(Array("x".utf8))
        try await until { await self.pipe.text.hasSuffix("x") }
        let text = await pipe.text
        XCTAssertEqual(text, "x")
    }

    func testANewConnectionKeepsThePlaceAndTheKeys() async throws {
        let model = try await model()
        try await show(true, model)
        model.send(Array("x".utf8))
        pipe.yield.yield(.closed(code: 1006))
        try await until { model.phase == .reconnecting }
        try await until { model.phase == .live }
        XCTAssertTrue(model.canReturn)
        XCTAssertEqual(model.keysHeld, 1)
        try await show(false, model)
        try await until { await self.pipe.text == "x" }
    }

    func testTheFirstKeyOnANewConnectionWaitsForTheFirstWord() async throws {
        let model = try await model()
        model.send(Array("q".utf8))
        XCTAssertTrue(model.holdsKeys)
        try await show(true, model)
        let sent = await pipe.sent
        XCTAssertEqual(sent, [], "it would have closed the history the computer had open")
        try await show(false, model)
        try await until { await self.pipe.text == "q" }
    }
}

import SideAProtocol
import SideARemoteKit
import XCTest
@testable import SideARemote

@MainActor
final class TerminalPasteTests: XCTestCase {
    private let pipe = FakeTerminal()
    private let start = "\u{1B}[200~", end = "\u{1B}[201~"

    private func model() async throws -> TerminalModel {
        let model = TerminalModel(name: "sa-app", session: pipe, unlock: TerminalUnlock { _, _ in true })
        model.scrolls = { true }
        model.start()
        try await until { model.phase == .live }
        return model
    }

    private func until(_ condition: () async -> Bool, line: UInt = #line) async throws {
        for _ in 0..<1000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("never happened", line: line)
    }

    /// 200 KB of numbered lines, with a character that a careless cut would split.
    private var log: String { (0..<15_000).map { "line \($0) é\r" }.joined() }

    func testALongPasteArrivesWholeInOrderInsideOnePaste() async throws {
        let model = try await model()
        await pipe.limit(64 * 1024)
        let paste = start + log + end
        XCTAssertGreaterThan(paste.utf8.count, 190_000)
        XCTAssertTrue(model.send(Data(paste.utf8)))
        model.send(Array("\r".utf8))
        try await until { model.pasting }
        try await until {
            await self.pipe.confirm()
            return await self.pipe.text.utf8.count >= paste.utf8.count + 1
        }
        let sent = await pipe.sent
        XCTAssertEqual(String(decoding: sent.reduce(Data(), +), as: UTF8.self), paste + "\r")
        XCTAssertTrue(sent.allSatisfy { $0.count <= TermFrame.maxInput && String(data: $0, encoding: .utf8) != nil })
        await pipe.confirm()
        try await until { !model.pasting }
    }

    func testAPasteOverAMegabyteIsRefusedInWords() async throws {
        let model = try await model()
        XCTAssertFalse(model.send(Data(repeating: 0x61, count: 1_400_000)))
        XCTAssertEqual(model.notice, "That's too long to paste here (1.4 MB). Attach it as a file in the chat.")
        model.send(Array("x".utf8))
        try await until { await self.pipe.text == "x" }
    }

    /// Without the paste's start, every line break left of it would press Return.
    func testARestartInTheMiddleEndsThePaste() async throws {
        let model = try await model()
        await pipe.limit(32 * 1024)
        model.send(Data((start + log + end).utf8))
        model.send(Array("next".utf8))
        try await until { await self.pipe.sent.count == 2 }
        pipe.yield.yield(.closed(code: 1006))
        pipe.yield.yield(.notice(TerminalSession.restartNotice))
        try await until { model.notice == TerminalSession.restartNotice }
        await pipe.confirm()
        try await until { await self.pipe.text.hasSuffix("next") }
        let after = await pipe.sent.dropFirst(2).reduce(Data(), +)
        XCTAssertEqual(String(decoding: after, as: UTF8.self), end + "next")
    }

    /// The connection ended the paste where it was, so the rest would arrive as typing.
    func testNothingOfAPasteFollowsItsEnd() async throws {
        let model = try await model()
        await pipe.limit(32 * 1024)
        model.send(Data((start + log + end).utf8))
        model.send(Array("later".utf8))
        try await until { await self.pipe.sent.count == 2 }
        XCTAssertFalse(model.canScroll, "a wheel step would land in the paste")
        pipe.yield.yield(.pasteEnded)
        try await until { model.canScroll }
        await pipe.confirm()
        try await until { await self.pipe.sent.count == 3 }
        let last = await pipe.sent.last
        XCTAssertEqual(last, Data("later".utf8))
    }

    func testLineBreaksInAPasteAreReturns() async throws {
        let model = try await model()
        model.send(Data((start + "a\nb\r\nc\rd" + end).utf8))
        try await until { await self.pipe.text == self.start + "a\rb\rc\rd" + self.end }
    }

    func testAnEndMarkCutInTwoStillEndsThePaste() async throws {
        let model = try await model()
        await pipe.limit(TermFrame.maxInput)
        let paste = start + String(repeating: "a", count: 2 * TermFrame.maxInput - start.utf8.count - 3) + end
        model.send(Data(paste.utf8))
        try await until { await self.pipe.sent.count == 1 }
        pipe.yield.yield(.closed(code: 1006))
        pipe.yield.yield(.notice(TerminalSession.restartNotice))
        try await until { model.notice == TerminalSession.restartNotice }
        await pipe.confirm()
        try await until { await self.pipe.sent.count == 2 }
        let last = await pipe.sent.last
        XCTAssertEqual(last, Data(end.utf8))
    }

    func testAPasteWaitsForTheConnectionLikeTyping() async throws {
        let model = TerminalModel(name: "sa-app", session: pipe, unlock: TerminalUnlock { _, _ in true })
        XCTAssertTrue(model.send(Data(log.utf8)), "as the terminal hands it over before the program has asked for whole pastes")
        let early = await pipe.sent.count
        XCTAssertEqual(early, 0)
        model.start()
        try await until { await self.pipe.text.hasSuffix(self.end) }
        let text = await pipe.text
        XCTAssertEqual(text, start + log + end)
    }
}

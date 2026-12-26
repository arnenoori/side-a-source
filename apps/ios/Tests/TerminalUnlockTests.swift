import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

@MainActor
final class TerminalUnlockTests: XCTestCase {
    /// A Mac no line stays up to: each one breaks as soon as it's read.
    private final class LiftRide: Transport, @unchecked Sendable {
        private final class Broken: SocketConnection {
            func send(_ message: SocketMessage) async throws { throw URLError(.networkConnectionLost) }
            func receive() async throws -> SocketMessage { throw URLError(.networkConnectionLost) }
            func sendPing() async throws {}
            func close(code: Int, reason: String?) {}
        }

        private let lock = NSLock()
        private var opened = 0
        var lines: Int { lock.withLock { opened } }

        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.networkConnectionLost) }
        func socket(_ request: URLRequest) -> any SocketConnection {
            lock.withLock { opened += 1 }
            return Broken()
        }
    }

    private struct Keys: CredentialStore {
        func token(for macID: String) async throws -> String? { "token" }
        func setToken(_ token: String?, for macID: String) async throws {}
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail(what)
    }

    func testALineThatComesBackAsksNothingUntilTheAppIsLeft() async throws {
        var asked: [String] = []
        let unlock = TerminalUnlock { reason, _ in asked.append(reason); return true }
        let ride = LiftRide()
        let endpoint = Endpoint(macID: "lift", baseURL: try XCTUnwrap(URL(string: "https://100.64.0.9:47800")), serverKeyHash: "k", name: "MacBook Pro")
        let client = RemoteClient(endpoint: endpoint, credentials: Keys(), transport: ride)
        let terminal = TerminalModel(name: "sa-side-a-3f2c", session: TerminalSession(client: client, name: "sa-side-a-3f2c", viewer: "v", outbox: try proofOutbox()),
                                     unlock: unlock)
        terminal.words = TerminalWords(title: "Fix the relay notices", mac: "MacBook Pro")
        terminal.start()
        defer { terminal.stop() }

        try await eventually("never came back") { ride.lines >= 2 }
        XCTAssertEqual(asked, ["Type into \u{201C}Fix the relay notices\u{201D} on MacBook Pro"])

        terminal.leftTheApp()
        XCTAssertEqual(terminal.phase, .attaching)
        let lines = ride.lines
        // Longer than the wait before the next try.
        for _ in 0..<75 where ride.lines == lines { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(ride.lines, lines, "nothing connects in the background")
        XCTAssertEqual(asked.count, 1, "or asks where nobody can answer")
        terminal.cameBack()
        try await eventually("came back without asking") { asked.count == 2 && ride.lines > lines }
    }

    func testLeavingClosesALiveTerminalAndComingBackAsks() async throws {
        var asked = 0
        let pipe = FakeTerminal()
        let terminal = TerminalModel(name: "sa-app", session: pipe, unlock: TerminalUnlock { _, _ in asked += 1; return true })
        terminal.start()
        defer { terminal.stop() }
        try await eventually("never live") { terminal.phase == .live }
        terminal.leftTheApp()
        XCTAssertEqual(terminal.phase, .reconnecting)
        terminal.send(Array("x".utf8))
        let sent = await pipe.sent
        XCTAssertEqual(sent, [], "the line is no longer open to keys")
        terminal.cameBack()
        try await eventually("never came back") { terminal.phase == .live }
        XCTAssertEqual(asked, 2)
    }

    func testAnAnswerGivenBeforeLeavingDoesNotCountAfter() async {
        var answer: CheckedContinuation<Bool, Never>?
        let unlock = TerminalUnlock { _, _ in await withCheckedContinuation { answer = $0 } }
        async let passed = unlock.pass("Type")
        while answer == nil { await Task.yield() }
        unlock.leftTheApp()
        answer?.resume(returning: true)
        let counted = await passed
        XCTAssertFalse(counted)
        XCTAssertFalse(unlock.held)
    }

    func testARefusalIsAskedAgain() async {
        var answers = [false, true], asked = 0
        let unlock = TerminalUnlock { _, _ in asked += 1; return answers.removeFirst() }
        let refused = await unlock.pass("Type"), passed = await unlock.pass("Type"), held = await unlock.pass("Type")
        XCTAssertEqual([refused, passed, held], [false, true, true])
        XCTAssertEqual(asked, 2)
    }

    func testTheQuestionsNameTheSessionAndTheComputer() {
        let words = TerminalWords(title: "Fix the relay notices", mac: "MacBook Pro")
        XCTAssertEqual(words.unlock, "Type into \u{201C}Fix the relay notices\u{201D} on MacBook Pro")
        XCTAssertEqual(words.copyTitle, "Let \u{201C}Fix the relay notices\u{201D} copy to your \(ThisDevice.kind)?")
        XCTAssertEqual(TerminalWords(title: nil, mac: "build-box").unlock, "Type into the new session on build-box")

        let long = TerminalWords.short("Find out why the nightly build of the relay fails on Linux only")
        XCTAssertEqual(long, "Find out why the ni\u{2026}fails on Linux only")
        XCTAssertLessThanOrEqual(long.count, 40)
        XCTAssertEqual(TerminalWords.short(String(repeating: "x", count: 40)), String(repeating: "x", count: 40))
        XCTAssertEqual(TerminalWords.short("two\nlines"), "two lines")
        XCTAssertEqual(TerminalWords.short("a\u{202E}b"), "a\\u{202E}b", "a title is the agent's own words")
    }
}

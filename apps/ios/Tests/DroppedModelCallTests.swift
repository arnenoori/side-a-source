import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// A call lives on its computer's model. Leaving the demo, pairing out of it and pairing the same Mac again drop that model,
/// as unpairing does, and the call ends with it rather than going on with nothing left to show or end it.
@MainActor
final class DroppedModelCallTests: XCTestCase {
    private final class Line: CallTransport, CallHost {
        nonisolated deinit {}

        let events: AsyncStream<CallTransportEvent>
        let updates: AsyncStream<CallUpdate>
        private let heard: AsyncStream<CallTransportEvent>.Continuation
        private let told: AsyncStream<CallUpdate>.Continuation
        var answered = false

        init() {
            (events, heard) = AsyncStream.makeStream(of: CallTransportEvent.self)
            (updates, told) = AsyncStream.makeStream(of: CallUpdate.self)
        }

        var line: CallLine { CallLine(transport: self, host: self) }
        func start(exchange: @escaping @MainActor (String) async throws -> String) async throws {
            _ = try await exchange("offer")
            answered = true
        }
        func exchange(_ offer: String) async throws -> String { "answer" }
        func setMuted(_ muted: Bool) {}
        func end() async {
            heard.finish()
            told.finish()
        }
        func sent(_ proposal: CallProposal, turn: String?) {}
        func discarded(_ proposal: CallProposal) {}
        func withdrawn(_ proposal: CallProposal) {}
        func hangUp() async {}
        var takesRetry: Bool { true }
    }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    /// A Mac no pairing on this simulator has a token for: its link reads Not Paired and reaches nothing.
    private let studio = PairedMac(endpoint: Endpoint(macID: "dropped-model", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"),
                                                      serverKeyHash: "k", name: "Studio"),
                                   deviceID: "d", deviceName: "iPhone")

    private func root(_ arguments: [String]) -> (AppRoot, Calls, Line) {
        let root = AppRoot(arguments: arguments)
        let calls = Calls()
        root.calls = calls
        let line = Line()
        calls.connect = { _, _ in { .success(line.line) } }
        addTeardownBlock { @MainActor in for mac in root.macs { mac.link?.stop() } }
        return (root, calls, line)
    }

    func testLeavingTheDemoEndsItsCall() async throws {
        let (root, calls, line) = root(["--demo"])
        let call = try XCTUnwrap(calls.start("s", on: root.macs[0]))
        try await until("answered") { line.answered }
        root.leaveDemo()
        XCTAssertFalse(calls.showing)
        try await until("ended with the demo") { call.state.isOver }
    }

    func testPairingOutOfTheDemoEndsItsCall() async throws {
        let (root, calls, line) = root(["--demo"])
        let call = try XCTUnwrap(calls.start("s", on: root.macs[0]))
        try await until("answered") { line.answered }
        root.paired(studio)
        XCTAssertFalse(calls.showing)
        try await until("ended with the demo") { call.state.isOver }
        XCTAssertEqual(root.macs.map(\.macID), ["dropped-model"])
    }

    func testPairingTheSameMacAgainEndsTheCallOnItsOldModel() async throws {
        let (root, calls, line) = root([])
        root.paired(studio)
        let old = try XCTUnwrap(root.macs.first { $0.macID == "dropped-model" })
        let call = try XCTUnwrap(calls.start("s", on: old))
        try await until("answered") { line.answered }
        root.paired(studio)
        XCTAssertFalse(calls.showing)
        try await until("ended with its model") { call.state.isOver }
        XCTAssertFalse(root.macs.contains { $0 === old }, "the model it was on is gone")
    }

    /// Pairing another Mac leaves a call on this one alone.
    func testPairingAnotherMacKeepsTheCall() async throws {
        let (root, calls, line) = root([])
        root.paired(studio)
        let call = try XCTUnwrap(calls.start("s", on: try XCTUnwrap(root.macs.first { $0.macID == "dropped-model" })))
        try await until("answered") { line.answered }
        root.paired(PairedMac(endpoint: Endpoint(macID: "dropped-model-2", baseURL: URL(string: "https://100.64.0.10:47800") ?? URL(filePath: "/"),
                                                 serverKeyHash: "k2", name: "Mini"),
                              deviceID: "d", deviceName: "iPhone"))
        XCTAssertFalse(call.state.isOver)
        XCTAssertTrue(calls.showing)
        calls.macGone("dropped-model")
    }
}

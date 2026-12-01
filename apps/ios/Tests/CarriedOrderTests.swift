import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import XCTest
@testable import SideARemote

/// Interrupt and Send: the Mac types what the stop took back, then the new reply, as one prompt. Once that prompt is in the
/// transcript neither the carried reply nor the new one keeps a bubble beside it, in every order the row, the carried
/// reply's read receipt and the new reply's answers can come in, on a Mac that names the row and one that doesn't, for a
/// new message long enough to name and one too short to, and across a relaunch or a restart of Side A on the Mac.
@MainActor
final class CarriedOrderTests: XCTestCase {
    private let waiting = "check the logs first"
    /// The store's clock, fixed: nothing here depends on when the test runs, which in a long suite is minutes after this
    /// class was made. A held reply read now takes its place at `now`, and the rows, sent `base` on, are within
    /// `aboutThen` of it.
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var base: Double { now.timeIntervalSince1970 - 20 }

    private func clocked(_ store: TranscriptStore = TranscriptStore([:])) -> TranscriptStore {
        store.now = { [now] in now }
        return store
    }

    private enum Step: CaseIterable { case row, carriedRead, newSent, newRead }

    private struct Variant {
        let new: String
        let named: Bool
    }

    private let variants = [
        Variant(new: "rebuild it", named: false),
        Variant(new: "actually, stop and rebuild the whole project from scratch", named: false),
        Variant(new: "actually, stop and rebuild the whole project from scratch", named: true),
    ]

    private func row(_ text: String, reply: String? = nil, at: Double) -> TranscriptMessage {
        TranscriptMessage(seq: 0, uuid: "u0", role: .user, at: at, text: text, replyID: reply)
    }

    private func rows(_ store: TranscriptStore) -> [String] {
        let items = TranscriptLayout.items(messages: store.messages["s"] ?? [], earlier: 0, outgoing: store.outgoing["s"] ?? [])
        return TranscriptLayout.rows(items, echoes: store.echoes(in: "s")).map(\.id)
    }

    private func permutations(_ steps: [Step]) -> [[Step]] {
        guard !steps.isEmpty else { return [[]] }
        return steps.flatMap { step in permutations(steps.filter { $0 != step }).map { [step] + $0 } }
    }

    /// Every order with the new reply's Sent before its Read: twelve.
    private var orders: [[Step]] {
        permutations(Step.allCases).filter { order in
            guard let sent = order.firstIndex(of: .newSent), let read = order.firstIndex(of: .newRead) else { return false }
            return sent < read
        }
    }

    func testNoOrderLeavesABubbleBesideTheJoinedRow() {
        XCTAssertEqual(orders.count, 12)
        for variant in variants {
            for order in orders {
                let store = clocked()
                let earlier = store.send(waiting, to: "s", at: Date(timeIntervalSince1970: base))
                store.bind(earlier.id, item: "k1", in: "s")
                store.mark(earlier.id, in: "s", .held)
                let turn = store.send(variant.new, to: "s", at: Date(timeIntervalSince1970: base + 10))
                store.carry(in: "s", with: turn.id)
                store.bind(turn.id, item: "k2", in: "s")
                var arrived = false
                for step in order {
                    switch step {
                    case .row:
                        store.set([row(waiting + "\n" + variant.new, reply: variant.named ? "k2" : nil, at: base + 11)], hasEarlier: false, for: "s")
                        arrived = true
                    case .carriedRead: store.mark(earlier.id, in: "s", .read)
                    case .newSent: store.mark(turn.id, in: "s", .sent)
                    case .newRead: store.mark(turn.id, in: "s", .read)
                    }
                    if arrived {
                        XCTAssertEqual(store.outgoing["s"]?.map(\.text) ?? [], [], "\(variant.new.count) letters, named: \(variant.named), \(order.map { "\($0)" }) at \(step)")
                    }
                }
                XCTAssertEqual(rows(store), ["o-\(turn.id)"], "one message, \(variant.new.count) letters, named: \(variant.named), \(order.map { "\($0)" })")
            }
        }
    }

    /// The stop took back something typed on the Mac, not a reply from here: the prompt ends with the new reply all the same.
    func testAShortReplyAfterTheMacsOwnWordsLeavesWithTheirPrompt() {
        let store = clocked()
        let turn = store.send("rebuild it", to: "s", at: Date(timeIntervalSince1970: base + 10))
        store.carry(in: "s", with: turn.id)
        store.bind(turn.id, item: "k2", in: "s")
        store.set([row("left in the prompt on the Mac\nrebuild it", at: base + 11)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id) ?? [], [])
        XCTAssertEqual(rows(store), ["o-\(turn.id)"])
    }

    /// Without a stop, a short reply whose words merely end someone's prompt still waits for its own row.
    func testAShortReplyNoStopCarriedIsNotTakenByAPromptEndingInItsWords() {
        let store = clocked()
        let turn = store.send("yes", to: "s", at: Date(timeIntervalSince1970: base + 10))
        store.bind(turn.id, item: "k2", in: "s")
        store.mark(turn.id, in: "s", .sent)
        store.set([row("is the build green?\nyes", at: base + 11)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [turn.id])
    }

    /// A row from before the stop isn't the prompt it sends.
    func testARowFromBeforeTheStopIsNotItsPrompt() {
        let store = clocked()
        let turn = store.send("rebuild it", to: "s", at: now)
        store.carry(in: "s", with: turn.id)
        store.set([row("rebuild it", at: now.timeIntervalSince1970 - TranscriptStore.aboutThen - 60)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [turn.id])
    }

    /// Relaunched before the Mac typed it: the new reply's bubble comes back from its flight, Sending, with only its own
    /// words, and the prompt that arrives still settles it.
    func testARelaunchedBubbleLeavesWithItsJoinedRowWhetherOrNotItWasAnswered() {
        for answered in [false, true] {
            let store = clocked()
            store.adopt("t2", text: "rebuild it", at: Date(timeIntervalSince1970: base + 10), to: "s")
            store.noteCarry("t2", since: Date(timeIntervalSince1970: base + 9), in: "s")
            store.bind("t2", item: "k2", in: "s")
            if answered { store.mark("t2", in: "s", .sent) }
            store.set([row(waiting + "\nrebuild it", at: base + 11)], hasEarlier: false, for: "s")
            XCTAssertEqual(store.outgoing["s"]?.map(\.id) ?? [], [], "answered: \(answered)")
            XCTAssertEqual(rows(store), ["o-t2"])
        }
    }

    /// Side A restarted on the Mac, which loses what the stop took back: that comes back to the field, and the prompt is the
    /// new reply alone.
    func testAfterTheMacRestartsTheNewReplyLeavesWithItsOwnRow() {
        let store = clocked()
        let earlier = store.send(waiting, to: "s", at: Date(timeIntervalSince1970: base))
        store.bind(earlier.id, item: "k1", in: "s")
        store.mark(earlier.id, in: "s", .held)
        let turn = store.send("rebuild it", to: "s", at: Date(timeIntervalSince1970: base + 10))
        store.carry(in: "s", with: turn.id)
        store.bind(turn.id, item: "k2", in: "s")
        store.restarted(mac: "Studio", receipts: [])
        XCTAssertEqual(store.outgoing["s"]?.map(\.id), [turn.id])
        XCTAssertEqual(store.drafts["s"], waiting)
        store.set([row("rebuild it", at: base + 11)], hasEarlier: false, for: "s")
        XCTAssertEqual(store.outgoing["s"]?.map(\.id) ?? [], [])
    }

    private final class Silent: Transport, @unchecked Sendable {
        func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
        func socket(_ request: URLRequest) -> any SocketConnection { fatalError("no socket") }
    }

    private func eventually(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("never: \(what)")
    }

    /// The carry outlives the process on the reply's flight. A flight's own lifetime runs on the wall clock, so this one is
    /// sent moments before the test runs rather than at `base`.
    func testTheCarryIsKeptOnTheFlightAcrossARelaunch() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("carry-\(UUID().uuidString).sqlite")
        let endpoint = Endpoint(macID: "carry", baseURL: URL(string: "https://100.64.0.9:47800") ?? URL(filePath: "/"), serverKeyHash: "k", name: "Studio")
        let base = Date.now.timeIntervalSince1970 - 20
        let saved = try Outbox(file: file)
        await saved.setFlight(ReplyFlight(session: "s", turn: "t2", body: RemoteReply(text: "rebuild it"), at: base + 10, phase: .waiting, carryAt: base + 9),
                              item: "i2", mac: "carry")
        let model = AppModel.unpaired()
        let link = LiveLink(mac: PairedMac(endpoint: endpoint, deviceID: "d", deviceName: "iPhone"), outbox: saved, transport: Silent())
        link.attach(model)
        addTeardownBlock { @MainActor in link.stop() }
        try await eventually("the bubble comes back") { model.transcripts.outgoing["s"]?.contains { $0.id == "t2" } == true }
        model.transcripts.set([row(waiting + "\nrebuild it", at: base + 11)], hasEarlier: false, for: "s")
        XCTAssertEqual(model.transcripts.outgoing["s"]?.map(\.id) ?? [], [])
    }
}

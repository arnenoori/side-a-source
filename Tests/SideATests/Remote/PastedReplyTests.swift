import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

// A reply of several lines is typed into Claude Code as one paste, and Claude Code (2.1.289 to 2.1.332) logs it between
// whole-line tags in each line about it: the queue's enqueue and remove, the queued_command echo, the prompt.
private let reply = "Ship the pelican fix\n\n- keep the beak\n- drop the hat"
private let logged = "<pasted_content id=\"d05e\">\n\(reply)\n</pasted_content id=\"d05e\">"

/// Stamped now: a settled receipt is kept for five minutes from its line's time.
private func entry(_ fields: [String: Any]) -> String {
    var line = fields
    let stamp = ISO8601DateFormatter()
    stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    line["timestamp"] = stamp.string(from: Date())
    return String(decoding: (try? JSONSerialization.data(withJSONObject: line)) ?? Data(), as: UTF8.self) + "\n"
}

private func append(_ file: URL, _ lines: [String]) throws {
    let handle = try FileHandle(forWritingTo: file)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(lines.joined().utf8))
}

/// A Claude session hosted in Side A, its transcript in a folder of the test's own, and receipts that read it.
@MainActor private struct Hosted {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("sa-pasted-\(UUID().uuidString.prefix(8))")
    let transcript: URL
    let live: LiveSession
    let receipts: ReplyReceipts
    /// Held here: receipts keep only a weak reference.
    let store: AccountStore

    init() throws {
        let cwd = "/code/pelican"
        let folder = home.appendingPathComponent(".claude/projects").appendingPathComponent(AgentActivity.projectFolder(cwd))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        transcript = folder.appendingPathComponent("S-pasted.jsonl")
        try Data().write(to: transcript)
        store = AccountStore(demo: true, root: home.appendingPathComponent("side-a"))
        var live = LiveSession(pid: 4_242, sessionID: "S-pasted", name: nil, title: nil, cost: nil, cwd: cwd, status: LiveStatus(rawValue: "working"), waitingFor: nil, since: nil)
        live.hosted = "sidea-pelican"
        self.live = live
        store.sessions.live = [live]
        receipts = ReplyReceipts(store: store, home: home)
    }

    var stages: [ReplyReceipt.Stage]? { receipts.receipts(live)?.map(\.stage) }
}

private let read = [entry(["type": "queue-operation", "operation": "remove", "reason": "absorbed_mid_turn", "content": logged]),
                    entry(["type": "attachment", "uuid": "q1", "attachment": ["type": "queued_command", "prompt": logged]])]

/// Before, no line matched the reply's words, so the pane's "may not have been sent" found nothing in the transcript and
/// settled it unsent although Claude had queued it, and a retry of it was typed again.
@MainActor @Test func aPastedReplyClaudeQueuedIsHeldNotUnsentAndARetryIsNotTypedAgain() async throws {
    let hosted = try Hosted()
    defer { try? FileManager.default.removeItem(at: hosted.home) }
    #expect(hosted.receipts.expect("k1", text: reply, live: hosted.live))
    try append(hosted.transcript, [entry(["type": "queue-operation", "operation": "enqueue", "content": logged])])
    // The pane's check, as when a dialog opens right after Claude queued it.
    hosted.receipts.unsent("k1", reason: "It may not have been sent.")
    #expect(await eventually { hosted.stages == [.held] }, "\(String(describing: hosted.receipts.receipts(hosted.live)))")
    #expect(hosted.receipts.answer(ReplyReceipt.retry(of: "k1", 1), text: reply) == .typed, "a retry is answered from the reply that went in")
    try append(hosted.transcript, read)
    #expect(await eventually { hosted.stages == [.read] })
}

/// Before, a reply Claude had read stayed "typed", so a Stop took it as unread, and one that found someone else's text in
/// the prompt (or a dialog) handed it back as unsent.
@MainActor @Test func aStopNeverHandsBackAPastedReplyClaudeRead() async throws {
    let hosted = try Hosted()
    defer { try? FileManager.default.removeItem(at: hosted.home) }
    #expect(hosted.receipts.expect("k1", text: reply, live: hosted.live))
    try append(hosted.transcript, [entry(["type": "queue-operation", "operation": "enqueue", "content": logged])] + read)
    #expect(await eventually { hosted.stages == [.read] })
    let taken = await hosted.receipts.stopping(hosted: "sidea-pelican")
    #expect(taken.isEmpty, "a Stop takes back only what Claude hasn't read")
    await hosted.receipts.stopped(taken.map(\.key), .left, carry: false)
    #expect(hosted.stages == [.read])
}

@Test func aUserRowAsClaudeCodeLoggedThePasteStillNamesItsReply() {
    let sent = SentReplies()
    sent.record(conversation: "c", key: "k1", text: reply, at: 1_000)
    let row = TranscriptMessage(seq: 0, uuid: "u0", role: .user, at: 1_001, text: logged)
    #expect(sent.annotate([row], conversation: "c").first?.replyID == "k1")
}

@Test func theMacsTranscriptShowsWhatWasPasted() {
    let rows = [TranscriptMessage(seq: 0, uuid: "u0", role: .user, text: logged), TranscriptMessage(seq: 1, uuid: "a0", role: .assistant, text: logged)]
    let prepared = WireWindow.prepare(rows)
    #expect(prepared[0]?.text == reply)
    #expect(prepared[1]?.text == logged, "Claude quoting a transcript keeps its words")
}

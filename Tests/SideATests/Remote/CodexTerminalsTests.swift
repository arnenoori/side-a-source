import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor @Test func theHarnessTwoWayRowsAnswerLikeTheirDaemons() async throws {
    let store = AccountStore.forTest()
    HarnessScene.twoWay(store)
    store.remote.confirmCheck = { _, _, _, _, _ in nil }
    func call(_ method: String, _ path: String, _ body: Any? = nil) async throws -> (Int, [String: Any]) {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
        let request = HTTPRequest(method: method, target: "/" + path, path: path.split(separator: "/").map(String.init), query: [:],
                                  headers: HTTPHeaders([]), body: data)
        let response = await RemoteRoutes.route(request, RemoteServer.Caller(device: "d1", connection: 1), store.remote)
        return (response.status, response.body.isEmpty ? [:] : try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any]))
    }
    func session(_ pid: Int) throws -> RemoteSession { WireBuilders.session(try #require(store.sessions.live.first { $0.pid == pid }), store: store, finished: []) }
    func reply(_ id: String, _ extra: [String: Any] = [:]) async throws -> (Int, String?) {
        let (status, body) = try await call("POST", "v1/sessions/\(id)/reply", ["text": "from the phone", "mode": "auto", "attachments": []].merging(extra) { $1 })
        return (status, body["delivery"] as? String)
    }
    #expect(store.remote.capabilities.contains(.replyTerminal) && store.remote.capabilities.contains(.replyInbox))
    #expect(try session(94001).abilities.isSuperset(of: [.replyTerminal, .interrupt]) && session(94001).status == .working)
    #expect(try await reply("codex-steer") == (200, "typed"))
    #expect(try await reply("codex-steer", ["submit": "queue"]) == (200, "queued"))
    #expect(try await reply("codex-steer", ["mode": "followUp"]) == (200, "queued"))
    let (status, body) = try await call("POST", "v1/sessions/codex-steer/interrupt")
    #expect(try status == 200 && body["method"] as? String == "turnInterrupt" && session(94001).status == .idle)

    #expect(try session(94002).status == .idle)
    #expect(try await reply("codex-idle") == (200, "typed"))
    #expect(try session(94002).status == .working)

    #expect(try !session(94003).abilities.contains(.replyTerminal))

    #expect(try session(94004).flag?.kind == .unsent)
    #expect(try await reply("codex-dropped") == (200, "typed"))
    #expect(try session(94004).flag?.kind != .unsent)

    #expect(try session(94005).abilities.contains(.replyInbox))
    #expect(try await reply("claude-inbox") == (200, "inbox"))
}

@MainActor @Test func claudeSessionsDiffTheirTurnsAndSayWhyTheyCantCompactOrReview() async throws {
    let store = AccountStore.forTest(), id = "c1a00000-0000-4000-8000-000000000000"
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-turns-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let home = folder.appendingPathComponent("home")
    try TranscriptFixture.write(TranscriptFixture.lines(session: id, cwd: "/tmp/work"), session: id, home: home)
    store.sessions.transcriptSource = (home: home, bridge: TranscriptFixture.bridge, python: "/usr/bin/python3", root: folder.appendingPathComponent("Side A"))
    store.sessions.live = [try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: [
        "pid": 4201, "id": id, "status": "idle", "cwd": "/tmp/work", "started": 1_700_000_000, "agent": "claude", "turnID": "u1"]))]
    let commands = SessionCommands(store: store)
    let diff = try await commands.turnDiff(id, turn: "u1")
    #expect(diff.turnID == "u1" && !diff.running && diff.files.map(\.path) == ["/tmp/work/a.js"])
    #expect(diff.files.first?.hunks.first?.lines == ["-x = 1", "+x = 2"])
    #expect(diff.note == "Edits made with Claude's file tools; shell changes aren't shown.")
    await #expect(throws: SessionCommands.Failure(status: 404, code: .turnNotFound, message: "Side A has no changes for that turn.")) {
        _ = try await commands.turnDiff(id, turn: "a1")
    }
    let row = WireBuilders.session(store.sessions.live[0], store: store, finished: [])
    #expect(row.turnID == "u1" && row.abilities.contains(.turnDiff) && !row.abilities.contains(.review))
    #expect(row.abilityReasons?["turnDiff"] == nil)
    #expect(row.abilityReasons?["review"] == "Ask Claude in a reply.")
    await #expect(throws: SessionCommands.cannot("Compacting needs a session Side A hosts.")) { try await commands.compact(id) }
    await #expect(throws: SessionCommands.cannot("Ask Claude in a reply.")) { try await commands.review(id, ReviewRequest()) }
    await #expect(throws: SessionCommands.Failure.noSession) { try await commands.compact("nope") }
}

/// Codex's app server went away: the replies its threads still followed (sent and unread, in Codex's queue, or held by
/// Interrupt and Send) go back to the phone at once, instead of staying open with nothing left to settle them.
@MainActor @Test func aLostConnectionToCodexGivesBackWhatItHadNotRead() throws {
    let store = AccountStore.forTest()
    let live = try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: [
        "pid": 7171, "id": "t1", "status": "busy", "cwd": "/tmp/app", "started": 1_700_000_000, "agent": "codex"]))
    let receipts = store.remote.receipts
    receipts.expect("k-sent", text: "steer it", live: live, client: "c-sent", delivery: .typed)
    receipts.expect("k-queued", text: "then this", live: live, client: "c-queued", delivery: .queued)
    receipts.expect("k-held", text: "held back", live: live, client: "c-held", delivery: .typed)
    let link = CodexTerminals.Link(home: "/tmp/codex-home")
    var state = CodexTerminals.Thread(status: .idle, turn: nil)
    state.sent["c-sent"] = ("steer it", Date())
    state.queued["c-queued"] = ("then this", Date())
    state.carry = ([(id: "c-held", text: "held back")], Date())
    link.threads["t1"] = state

    store.remote.codex.reset(link)
    #expect(link.threads.isEmpty)
    let rows = receipts.receipts(live) ?? []
    #expect(rows.count == 3 && rows.allSatisfy { $0.stage == .unsent }, "\(rows)")
    #expect(rows.filter { $0.reason == CodexTerminals.lostConnection }.count == 2)
    #expect(rows.contains { $0.reason == ReplyReceipt.stopped(agent: .codex) })
}

/// The daemon's lists (`thread/loaded/list`, `thread/queue/list`) come a page at a time. `thread/loaded/list` was paged
/// with no bound: a daemon that kept handing out cursors kept Side A asking for ever.
@MainActor @Test func aDaemonsListIsReadAtMostTwentyPagesAndNeverTheSameCursorTwice() async {
    var asked = 0
    let endless = await CodexTerminals.paged { _ in
        asked += 1
        return .object(["data": .array([.string("t\(asked)")]), "nextCursor": .string("c\(asked)")])
    }
    #expect(asked == 20 && endless.data.count == 20 && !endless.finished)
    asked = 0
    let looping = await CodexTerminals.paged { _ in
        asked += 1
        return .object(["data": .array([.string("t")]), "nextCursor": .string("again")])
    }
    #expect(asked == 2 && !looping.finished)

    var cursors: [CodexAppServer.JSON] = []
    let whole = await CodexTerminals.paged { cursor in
        cursors.append(cursor)
        return cursor == .null ? .object(["data": .array([.string("a")]), "nextCursor": .string("next")]) : .object(["data": .array([.string("b")])])
    }
    #expect(whole.finished && whole.data == [.string("a"), .string("b")] && cursors == [.null, .string("next")])
    let broken = await CodexTerminals.paged { cursor in cursor == .null ? .object(["data": .array([.string("a")]), "nextCursor": .string("next")]) : nil }
    #expect(!broken.finished && broken.data == [.string("a")], "as far as it got")
}

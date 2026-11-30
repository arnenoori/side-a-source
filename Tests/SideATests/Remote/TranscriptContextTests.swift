import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// A session whose last turn is hundreds of steps: its newest page is all of them, which a phone folds behind one line.
@MainActor
private final class LongTurn {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("long-turn-\(UUID().uuidString)")
    let store: AccountStore
    let session = "longturn1"

    init() throws {
        let home = folder.appendingPathComponent("home")
        store = AccountStore(demo: true, root: folder)
        var seed: UInt64 = 7
        func noise() -> String {
            (0..<80).map { _ in
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return "shard \(seed >> 40): \(String(seed, radix: 36)) passed in \(seed >> 54) ms"
            }.joined(separator: "\n")
        }
        var lines: [[String: Any]] = []
        func entry(_ type: String, _ uuid: String, _ content: [[String: Any]]) {
            lines.append(["type": type, "uuid": uuid, "sessionId": session, "timestamp": "\(TranscriptFixture.today)T10:00:00Z", "cwd": "/tmp/app",
                          "message": ["role": type, "id": "m-\(uuid)", "model": "claude-opus-5-5", "content": content]])
        }
        entry("user", "u0", [["type": "text", "text": "Fix the flaky build"]])
        entry("assistant", "a0", [["type": "text", "text": "Fixed: the cache key was wrong."]])
        entry("user", "u1", [["type": "text", "text": "Now make the whole suite pass"]])
        entry("assistant", "b0", [["type": "text", "text": "Running every shard."]])
        for call in 0..<240 {
            if call == 120 { entry("assistant", "b1", [["type": "text", "text": "Half the shards pass."]]) }
            entry("assistant", "c\(call)", [["type": "tool_use", "id": "t\(call)", "name": "Bash", "input": ["command": "npm test -- --shard \(call)"]]])
            entry("user", "r\(call)", [["type": "tool_result", "tool_use_id": "t\(call)", "content": noise(), "is_error": false]])
        }
        try TranscriptFixture.write(lines, session: session, home: home)
        let index = home.appendingPathComponent("Side A")
        TranscriptFixture.index(home: home, root: index)
        store.sessions.transcriptSource = (home: home, bridge: TranscriptFixture.bridge, python: "/usr/bin/python3", root: index)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func get(_ path: String, gzip: Bool = true) async -> HTTPResponse {
        let parts = URLComponents(string: "/" + path)
        let query = Dictionary((parts?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        let request = HTTPRequest(method: "GET", target: "/" + path, path: (parts?.path ?? path).split(separator: "/").map(String.init), query: query,
                                  headers: HTTPHeaders(gzip ? [("Accept-Encoding", "gzip")] : []), body: Data())
        return RemoteServer.compressed(await RemoteRoutes.route(request, RemoteServer.Caller(device: "d1", connection: 1), store.remote), for: request)
    }

    func page(_ query: String) async throws -> TranscriptPage {
        let response = await get("v1/sessions/\(session)/transcript\(query)", gzip: false)
        try #require(response.status == 200)
        return try JSONDecoder().decode(TranscriptPage.self, from: response.body)
    }
}

@MainActor @Test func theNewestPageOfALongTurnBringsItsLastTwoPromptsInOneRoundTrip() async throws {
    let session = try LongTurn()
    let plain = try await session.page("")
    #expect(plain.context == nil)
    #expect(!plain.messages.contains { $0.role == .user }, "the newest page alone is all steps")

    let page = try await session.page("?context=2")
    let context = try #require(page.context)
    #expect(context.map(\.uuid) == ["u0", "a0", "u1", "b0", "b1"])
    #expect(context.allSatisfy { $0.role == .user || $0.role == .assistant })
    #expect((context.last?.seq ?? .max) < (page.messages.first?.seq ?? 0))
    #expect(page.messages.last?.seq == page.count - 1)
    let body = try JSONEncoder().encode(page).count
    #expect(body < 110 << 10, "the context shares the page's budget")

    let sent = await session.get("v1/sessions/\(session.session)/transcript?context=2")
    let alone = await session.get("v1/sessions/\(session.session)/transcript")
    Measure.record("open a long turn with its last two prompts", before: alone.body.count, after: sent.body.count)
    #expect(sent.headers["Content-Encoding"] == "gzip" && sent.body.count < 48 << 10)

    let earlier = try await session.page("?context=2&before=\(try #require(page.before).raw)")
    #expect(earlier.context == nil, "only the newest page has context")
    #expect(earlier.messages.last?.seq == (page.messages.first?.seq ?? 0) - 1, "the steps left out page in from before")
}

@MainActor @Test func theMacSaysItGivesContext() {
    #expect(RemoteController.capabilities.contains(.transcriptContext))
}

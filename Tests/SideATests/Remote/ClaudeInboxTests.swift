import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor @Test func aClaudeInboxNobodyReadsIsTakenBackAndFlagged() async throws {
    let store = AccountStore(demo: true)
    let folder = store.root.appendingPathComponent("runtime/inbox")
    let live = try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: [
        "pid": Int(getpid()), "id": "s", "status": "idle", "cwd": "/tmp/app", "started": 1_700_000_000, "agent": "claude"]))
    store.sessions.live = [live]
    #expect(!store.remote.inbox.watching(live))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "1".write(to: folder.appendingPathComponent("\(getpid()).watcher"), atomically: true, encoding: .utf8)
    #expect(!store.remote.inbox.watching(live))
    #expect(store.remote.inbox.leave("hello", to: live))
    await eventually { store.remote.inbox.unsent(live) != nil }
    #expect(store.remote.inbox.unsent(live) == "hello")
    #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(getpid()).json").path))
    #expect(WireBuilders.session(live, store: store, finished: []).flag?.kind == .unsent)
}

/// One message waits for the hook at a time: a second left before the first was taken would replace it, and the first
/// would still count as delivered. And only a hook's word that it woke the session counts as delivered.
@MainActor @Test func aSecondInboxMessageWaitsForTheFirstAndOnlyAHooksWordCountsAsDelivered() async throws {
    let store = AccountStore(demo: true, root: FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))"))
    let folder = store.root.appendingPathComponent("runtime/inbox")
    let live = try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: [
        "pid": Int(getpid()), "id": "s", "status": "idle", "cwd": "/tmp/app", "started": 1_700_000_000, "agent": "claude"]))
    store.sessions.live = [live]
    let box = folder.appendingPathComponent("\(getpid()).json"), marker = folder.appendingPathComponent("\(getpid()).delivered")
    #expect(store.remote.inbox.leave("first", to: live))
    #expect(!store.remote.inbox.leave("second", to: live))
    // The hook takes the first and says it woke the session with it.
    let first = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: box)) as? [String: Any])
    try FileManager.default.removeItem(at: box)
    try JSONSerialization.data(withJSONObject: ["id": first["id"] ?? "", "at": Date().timeIntervalSince1970]).write(to: marker)
    #expect(store.remote.inbox.leave("second", to: live))
    // The second is taken, and nothing says it was delivered.
    try FileManager.default.removeItem(at: box)
    #expect(await eventually { store.remote.inbox.unsent(live) != nil })
    #expect(store.remote.inbox.unsent(live) == "second")
}

import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor @Test func remotePinsMatchAccountPinsForUnicodeNames() {
    for name in ["Straße", "STRASSE", "İstanbul", "Σ Team", "Équipe", "æ", "  Studio / Work  ", "💻"] {
        #expect(RemoteProjects.pin(name) == AccountStore.pinName(name))
    }
    #expect(RemoteProjects.pin("Straße") == "strasse")
}

@MainActor @Test func codexLiveAccountUsesItsProviderAndProtectsPidReuse() throws {
    let store = AccountStore.forTest()
    let claude = Account(id: "claude-work", name: "Claude", email: "c@example.com")
    let codex = Account(id: "codex-work", name: "Codex", email: "x@example.com", provider: .codex)
    store.config.accounts = [claude, codex]
    store.activeIDs[.codex] = codex.id
    store.busyLogins = ["mac": claude.id]
    let live = try JSONDecoder().decode(LiveSession.self, from: Data(#"{"pid":999991,"id":"cx1","agent":"codex","status":"idle","cwd":"/fixture/app","started":123}"#.utf8))
    store.sessions.live = [live]
    store.sessions.identities[live.pid] = (live.started, "mac", .profile(codex.id))
    #expect(store.sessions.accountID(of: live) == codex.id)
    #expect(store.sessions.accountID(of: live, agent: .claude) == claude.id)
    #expect(WireBuilders.session(live, store: store, finished: []).accountID == codex.id)
    #expect(WireBuilders.accounts(store).first { $0.id == codex.id }?.sessions == 1)
    #expect(WireBuilders.accounts(store).first { $0.id == claude.id }?.sessions == 0)
    store.sessions.identities[live.pid] = (124, "mac", .profile(codex.id))
    #expect(store.sessions.accountID(of: live) == nil)
}

@MainActor @Test func aCorruptMoveJournalCannotBeOverwritten() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sa-journal-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("runtime/moves/journal.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let corrupt = Data("{incomplete".utf8)
    try corrupt.write(to: file)
    let hosted = HostedSessions(root: root, bridge: { _ in Data() })
    let places = Moves.Places(claudeProjects: root.appendingPathComponent("projects"), codexStores: [], landing: root.appendingPathComponent("landing"))
    let moves = Moves(root: root, hosted: hosted, places: places, me: { MacInfo(id: "mac", name: "Mac") }, bridge: { _ in Data() }, live: { [] })
    #expect(moves.unreadable)
    #expect(throws: MoveFailure.self) { try moves.record { _ in } }
    #expect(try Data(contentsOf: file) == corrupt)
    #expect(moves.journal.all.isEmpty)
}

@MainActor @Test func codexForkUsesItsCodexAccountBeforeStarting() async throws {
    let store = AccountStore.forTest()
    let claude = Account(id: "claude-work", name: "Claude")
    let codex = Account(id: "codex-work", name: "Codex", provider: .codex)
    store.config.accounts = [claude, codex]
    store.busyLogins = ["mac": claude.id]
    let live = try JSONDecoder().decode(LiveSession.self, from: Data(#"{"pid":999992,"id":"cx-fork","agent":"codex","status":"idle","cwd":"/fixture/app","started":123}"#.utf8))
    store.sessions.live = [live]
    store.sessions.identities[live.pid] = (live.started, "mac", .profile(codex.id))
    // Hosting has never been installed in this fixture: account validation must succeed before that refusal.
    #expect(!store.hosted.available)
    do {
        _ = try await SessionCommands(store: store).fork("cx-fork", origin: "mac")
        Issue.record("Expected hosting to be unavailable")
    } catch let failure {
        #expect(failure.code == .tmuxMissing)
        #expect(failure.status == 503)
    }
}

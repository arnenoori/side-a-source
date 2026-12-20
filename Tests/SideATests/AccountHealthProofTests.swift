import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

@MainActor @Test func unauthenticatedObservationsCannotClearSignIn() async throws {
    let states: [LoginHealth?] = [nil, .idle, .offline, .verify, .signIn(), .signIn(replacedBy: "you")]
    for initial in states {
        let store = AccountStore.forTest()
        let account = Account(name: "alex", ready: true, allowAuto: true)
        store.config.accounts = [account]
        let windows = [UsageWindow(id: "five_hour", label: "5-hour", percent: 10, resetsAt: 1000)]
        let usage = AccountUsage(windows: windows)
        store.health[account.id] = initial
        let accepted = store.takeLive(windows, for: account.id, at: 100, exact: true)
        #expect(accepted)
        let afterLive = initial == .idle || initial == .offline ? nil : initial
        #expect(store.health[account.id] == afterLive)
        if initial?.takesWork == false {
            #expect(Planner.best([account], usage: store.usage, health: store.health, active: nil, full: 95, now: 100) == nil)
        }
        store.checksLogins = true
        store.activeIDs = [:]
        store.testBridge = { _ in throw BridgeFailure(message: "No answer") }
        let verified = await store.verify(account.id, reportError: false)
        #expect(!verified && store.health[account.id] == afterLive)
        let encoded = try JSONEncoder().encode(usage)
        store.testBridge = { args in
            switch args.first {
            case "login": return Data()
            case "status": return Data(#"{"loggedIn":true,"email":"alex@example.com","authMethod":"oauth"}"#.utf8)
            case "usage": return encoded
            default: throw BridgeFailure(message: "Unexpected bridge command")
            }
        }
        let signedIn = await store.signIn(account.id)
        #expect(signedIn && store.health[account.id] == nil)
    }
}

@MainActor @Test func anUnreadableLibraryIsReadAgainAndNeverOverwritten() throws {
    let store = AccountStore.forTest()
    try FileManager.default.createDirectory(at: store.root, withIntermediateDirectories: true)
    let file = store.root.appendingPathComponent("config.json")
    let corrupt = Data("not json".utf8)
    try corrupt.write(to: file)
    for _ in 0..<3 {
        store.readConfig()
        #expect(store.startupError && store.error != nil)
        let saved = store.persist()
        let onDisk = try Data(contentsOf: file)
        #expect(!saved && onDisk == corrupt)
    }
    var config = Configuration()
    config.accounts = [Account(name: "alex")]
    try PrivateFile.write(config, to: file)
    store.readConfig()
    #expect(!store.startupError && store.error == nil && store.config.accounts.map(\.name) == ["alex"])
}

@MainActor @Test func anEndpointFailureMustNotSoftenAConfirmedSignOut() async {
    let store = AccountStore.forTest()
    let account = Account(name: "alex", ready: true, allowAuto: true)
    store.config.accounts = [account]
    store.health[account.id] = .signIn()
    store.testBridge = { _ in throw BridgeFailure(message: "Endpoint unavailable") }
    await store.refreshUsage(account.id)
    #expect(store.health[account.id] == .signIn())
}

@MainActor @Test func onlySuccessfulSignOutEvictsTheCachedPoolLogin() async throws {
    for succeeds in [false, true] {
        let store = AccountStore.forTest()
        let account = Account(name: "alex", ready: true, allowAuto: true)
        store.config.accounts = [account]
        store.activeIDs = [:]
        let id = account.id
        store.health[id] = .signIn()
        store.readAt[id] = Date(timeIntervalSince1970: 100)
        store.testBridge = { _ in
            if !succeeds { throw BridgeFailure(message: "Sign-out unavailable") }
            return Data()
        }
        var reads = 0
        let bridge: ([String]) async throws -> Data = { _ in
            reads += 1
            return Data(#"{"accessToken":"fixture-\#(reads)","expiresAt":4102444800000,"hash":"test"}"#.utf8)
        }
        let before = try await store.poolTokens.token(id, refused: nil, codex: false, now: 100, bridge: bridge)
        await store.signOut(id)
        #expect(store.config.accounts.first?.ready == !succeeds)
        #expect(store.health[id] == (succeeds ? nil : .signIn()))
        #expect((store.readAt[id] == nil) == succeeds)
        let after = try await store.poolTokens.token(id, refused: nil, codex: false, now: 100, bridge: bridge)
        #expect((before != after) == succeeds && reads == (succeeds ? 2 : 1))
    }
}

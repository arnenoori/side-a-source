import Foundation
@testable import SideA
import SideACore
import Testing

@MainActor private final class Calls { var argv: [[String]] = [] }

@MainActor private func demoStore(_ calls: Calls, failing: Set<String>) -> AccountStore {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sa-\(UUID().uuidString.prefix(8))")
    let store = AccountStore(demo: true, root: root)
    store.testBridge = { args in
        calls.argv.append(args)
        if let command = args.first, failing.contains(command) { throw BridgeFailure(stderr: "Side A: the helper didn't finish.") }
        return Data()
    }
    return store
}

@MainActor @Test func signingOutIsOnlyReportedOnceTheBridgeHasDoneIt() async throws {
    let calls = Calls()
    let store = demoStore(calls, failing: [])
    let studio = store.config.accounts[1]
    #expect(studio.ready && !store.isActive(studio))
    await store.signOut(studio.id)
    #expect(calls.argv == [["logout", studio.id]])
    #expect(store.config.accounts[1].ready == false && store.error == nil)
}

@MainActor @Test func aSignOutTheBridgeFailedIsntShownAsDone() async throws {
    let calls = Calls()
    let store = demoStore(calls, failing: ["logout"])
    let studio = store.config.accounts[1]
    await store.signOut(studio.id)
    #expect(store.config.accounts[1].ready)
    #expect(store.error == "Couldn't sign out of \(studio.name). Try again.")
}

@MainActor @Test func removingAnAccountWhoseSavedSignInCouldntBeForgottenSaysSo() async throws {
    let calls = Calls()
    let store = demoStore(calls, failing: ["forget"])
    let studio = store.config.accounts[1]
    #expect(studio.provider == .claude)
    store.remove(studio.id)
    #expect(!store.config.accounts.contains { $0.id == studio.id })
    for _ in 0..<250 where store.error == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(store.error == "Removed \(studio.name), but its saved sign-in is still in your Keychain.")
}

@MainActor @Test func signingOutClearsHealthReadTimesAndCachedPoolTokens() async throws {
    let store = demoStore(Calls(), failing: [])
    let account = store.config.accounts[1]
    let id = account.id
    store.health[id] = .signIn()
    store.readAt[id] = Date()
    store.loginEnds[id] = Date().timeIntervalSince1970 + 3600
    var reads = 0
    let bridge: ([String]) async throws -> Data = { _ in
        reads += 1
        return Data("{\"accessToken\":\"test-token-\(reads)\",\"expiresAt\":4102444800000,\"hash\":\"test-hash\"}".utf8)
    }
    let first = try await store.poolTokens.token(id, refused: nil, codex: false, now: 0, bridge: bridge)
    await store.signOut(id)
    #expect(store.health[id] == nil)
    #expect(store.usage[id] == nil)
    #expect(store.readAt[id] == nil)
    #expect(store.loginEnds[id] == nil)
    let next = try await store.poolTokens.token(id, refused: nil, codex: false, now: 0, bridge: bridge)
    #expect(reads == 2)
    #expect(first != next)
}

@MainActor @Test func failedSignOutPreservesHealthReadTimesAndPoolTokens() async throws {
    let store = demoStore(Calls(), failing: ["logout"])
    let id = store.config.accounts[1].id
    let readAt = Date()
    store.health[id] = .offline
    store.readAt[id] = readAt
    store.loginEnds[id] = 123
    let bridge: ([String]) async throws -> Data = { _ in
        Data(#"{"accessToken":"test-token","expiresAt":4102444800000,"hash":"test-hash"}"#.utf8)
    }
    let first = try await store.poolTokens.token(id, refused: nil, codex: false, now: 0, bridge: bridge)
    await store.signOut(id)
    #expect(store.health[id] == .offline)
    #expect(store.readAt[id] == readAt)
    #expect(store.loginEnds[id] == 123)
    let cached = try await store.poolTokens.token(id, refused: nil, codex: false, now: 0) { _ in throw BridgeFailure(message: "Cache was cleared") }
    #expect(cached == first)
}

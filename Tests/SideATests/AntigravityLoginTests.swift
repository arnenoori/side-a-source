import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import Testing

/// `testBridge` stands in for the bridge, so no test here starts Python or `agy`.
@MainActor @Suite struct AntigravityLoginTests {
    final class Bridge {
        var email = "", calls: [[String]] = []
        var refusal: BridgeFailure?
    }

    private func store(_ accounts: [Account] = []) -> (AccountStore, Bridge) {
        let store = AccountStore.forTest(), bridge = Bridge()
        store.config.accounts = accounts
        store.dependencies.antigravity = Dependency(name: "Antigravity CLI", path: "/usr/local/bin/agy", version: "1.6.4", state: .ready)
        store.checksLogins = true
        store.testBridge = { args in
            bridge.calls.append(args)
            switch args.first {
            case "antigravity-login":
                if let refusal = bridge.refusal { throw refusal }
                return try JSONEncoder().encode(["email": bridge.email])
            case "adopt": return try JSONEncoder().encode(["email": bridge.email])
            case "status": return Data(#"{"loggedIn":true,"email":"\#(bridge.email)","authMethod":"oauth-personal"}"#.utf8)
            case "usage": return Data(#"{"windows":[{"id":"seven_day","label":"Weekly","percent":27}],"stale":false}"#.utf8)
            default: return Data("{}".utf8)
            }
        }
        return (store, bridge)
    }

    private func look(_ store: AccountStore) async {
        store.antigravityAskedAt = .distantPast
        await store.refreshAntigravityLogin()
    }

    @Test func theLoginAgyUsesIsAddedAndReadWithoutAsking() async throws {
        let (store, bridge) = store()
        await look(store)
        #expect(store.config.accounts.isEmpty && store.unknownLogins.isEmpty)

        bridge.email = "alex@example.com"
        await look(store)
        #expect(await eventually { store.config.accounts.first?.ready == true && store.adopting.isEmpty })
        let account = try #require(store.config.accounts.first)
        #expect(account.provider == .antigravity && account.name == "alex" && account.email == "alex@example.com")
        #expect(store.usage[account.id]?.weekly?.percent == 27)
        #expect(store.activeIDs[.antigravity] == account.id && store.unknownLogins.isEmpty)

        await look(store)
        #expect(store.config.accounts.count == 1)
        #expect(bridge.calls.filter { $0.first == "adopt" }.count == 1)
    }

    @Test func aRemovedAccountIsOfferedAndNotAddedAgain() async {
        let (store, bridge) = store()
        store.config.noteRemoved(Account(name: "alex", email: "alex@example.com", provider: .antigravity))
        bridge.email = "alex@example.com"
        await look(store)
        #expect(store.config.accounts.isEmpty)
        #expect(store.loginsToAdd == [.antigravity: "alex@example.com"])
        #expect(!bridge.calls.contains { $0.first == "adopt" })
    }

    @Test func anAccountSignedInHereBeforeIsTheOneInUse() async {
        let mine = Account(name: "alex", email: "Alex@example.com", ready: true, provider: .antigravity)
        let (store, bridge) = store([mine])
        bridge.email = "alex@example.com"
        await look(store)
        #expect(store.activeIDs[.antigravity] == mine.id && store.unknownLogins.isEmpty)
        #expect(store.config.accounts.count == 1)

        // A look that fails says nothing about who is signed in.
        bridge.refusal = BridgeFailure(message: "No answer")
        await look(store)
        #expect(store.activeIDs[.antigravity] == mine.id)
        bridge.refusal = nil; bridge.email = ""
        await look(store)
        #expect(store.activeIDs[.antigravity] == nil)
    }

    @Test func agyIsNotAskedOnEveryTick() async {
        let (store, bridge) = store()
        for _ in 0..<5 { await store.refreshAntigravityLogin() }
        #expect(bridge.calls == [["antigravity-login"]])
        store.dependencies.antigravity = Dependency(name: "Antigravity CLI", state: .missing)
        await look(store)
        #expect(bridge.calls.count == 1)
    }
}

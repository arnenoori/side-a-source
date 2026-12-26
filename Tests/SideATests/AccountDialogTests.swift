import Foundation
@testable import SideA
import SideACore
import Testing

/// Claude Code's account question is off for new sessions only while `runtime/continue-accounts` is there, so these check
/// when it is. What `claude` then starts with is in bridge/tests (test_bridge.py, test_hosting.py).
@MainActor private func mac(_ accounts: [Account]) -> AccountStore {
    let store = AccountStore.forTest()
    store.testBridge = { _ in Data(#"{"installed":true}"#.utf8) }
    store.shellSwitching = true
    var config = Configuration()
    config.accounts = accounts
    store.config = config
    store.activeIDs = [.claude: accounts[0].id]
    store.syncAccountDialog()
    return store
}

@MainActor private func questionIsOff(_ store: AccountStore) -> Bool {
    let mark = try? String(contentsOf: store.root.appendingPathComponent("runtime/continue-accounts"), encoding: .utf8)
    return mark == "\(ProcessInfo.processInfo.processIdentifier)\n"
}

private func account(_ name: String, ready: Bool = true, auto: Bool = true, _ provider: AgentProvider = .claude) -> Account {
    Account(name: name, email: "\(name.lowercased())@example.com", ready: ready, allowAuto: auto, provider: provider)
}

@MainActor @Test func theAccountQuestionStaysOnWithoutTwoAccountsInAutopilot() {
    #expect(!questionIsOff(mac([account("Personal")])))
    #expect(!questionIsOff(mac([account("Personal"), account("Studio", auto: false)])), "the second is not in Autopilot")
    #expect(!questionIsOff(mac([account("Personal"), account("Studio", ready: false)])), "the second is signed out")
    #expect(!questionIsOff(mac([account("Personal"), account("Work", .codex)])), "the second is Codex's")
    #expect(!questionIsOff(mac([account("Work", auto: false), account("Personal"), account("Studio")])), "new commands use one Autopilot leaves alone")
    #expect(questionIsOff(mac([account("Personal"), account("Studio")])))
}

@MainActor @Test func theAccountQuestionComesBackWithEverySwitchThatStopsMoves() {
    let store = mac([account("Personal"), account("Studio")])
    let studio = store.config.accounts[1].id
    store.setAuto(studio, false)
    #expect(!questionIsOff(store))
    store.setAuto(studio, true)
    #expect(questionIsOff(store))
    store.setAutopilot(false)
    #expect(!questionIsOff(store))
    store.setAutopilot(true)
    #expect(questionIsOff(store))
    store.setContinueStopped(false)
    #expect(!questionIsOff(store))
    store.setContinueStopped(true)
    #expect(questionIsOff(store))
}

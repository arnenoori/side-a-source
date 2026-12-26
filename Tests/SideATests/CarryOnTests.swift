import Foundation
@testable import SideA
import SideACore
import Testing

@MainActor private final class Mac {
    let store = AccountStore.forTest()
    var bridge: [[String]] = []

    /// One Claude account signed in, with nothing chosen and no line in `~/.zshrc`.
    init(pool: Bool? = nil) {
        store.testBridge = { [weak self] args in
            self?.bridge.append(args)
            return Data(#"{"installed":true}"#.utf8)
        }
        store.shellSwitching = false
        var config = Configuration()
        config.accounts = [Account(name: "Personal", email: "you@example.com", ready: true, allowAuto: true)]
        config.pool = pool
        store.config = config
        store.activeIDs = [.claude: config.accounts[0].id]
        store.checksLogins = true
    }

    func add(_ name: String, _ provider: AgentProvider = .claude) {
        store.config.accounts.append(Account(name: name, email: "\(name.lowercased())@example.com", ready: false, allowAuto: true, provider: provider))
        store.config.accounts[store.config.accounts.count - 1].ready = true
    }

    var shellCalls: [[String]] { bridge.filter { $0.first == "shell" } }
}

@MainActor @Test func oneAccountTurnsNothingOn() async {
    let mac = Mac()
    let first = mac.store.config.accounts[0]
    // The way a new install gets it: added, then signed in.
    mac.store.config.accounts = []
    mac.store.config.accounts = [Account(id: first.id, name: first.name, email: first.email, ready: false)]
    mac.store.config.accounts[0].ready = true
    mac.add("Work", .codex)
    await settle()
    #expect(mac.store.config.pool == nil)
    #expect(mac.store.carryOnQuestion == nil)
    #expect(mac.shellCalls.isEmpty)
    #expect(!mac.store.settingsIssues.contains(.switchInTerminal), "nothing to switch to, so nothing to fix")
}

@MainActor @Test func aSecondAccountAsksAndWaitsForTheAnswer() async {
    let mac = Mac()
    mac.add("Studio")
    #expect(await eventually { mac.store.carryOnQuestion != nil })
    let question = mac.store.carryOnQuestion
    #expect(question?.title == "Carry on with Studio when Personal is full?")
    #expect(question?.yes == "Carry On with Studio")
    #expect(question?.detail == "New claude commands then go through Side A on this Mac, by a line it adds to ~/.zshrc. Anthropic doesn't support this setup.")
    #expect(mac.store.config.pool == nil && !mac.store.config.smartMode)
    #expect(mac.shellCalls.isEmpty)
    mac.add("Weekend")
    #expect(mac.store.carryOnQuestion?.title == "Carry on with your other accounts when Personal is full?")
}

@MainActor @Test func theAnswerIsWhatHappens() async {
    let yes = Mac(), no = Mac()
    for mac in [yes, no] {
        mac.add("Studio")
        #expect(await eventually { mac.store.carryOnQuestion != nil })
        mac.store.checksLogins = false  // no listener in a test
    }
    await yes.store.carryOn(true)
    #expect(yes.store.config.pool == true && yes.store.config.smartMode)
    #expect(yes.shellCalls == [["shell", "on"]])
    await no.store.carryOn(false)
    #expect(no.store.config.pool == false && !no.store.config.smartMode)
    #expect(no.shellCalls.isEmpty)
    for mac in [yes, no] {
        #expect(mac.store.carryOnQuestion == nil)
        mac.store.checksLogins = true
        mac.store.config.accounts.removeLast()
        mac.add("Weekend")
        await settle()
        #expect(mac.store.carryOnQuestion == nil, "asked once")
    }
}

@MainActor @Test func peopleWithPoolOnKeepItAndAreNotAsked() async {
    let mac = Mac(pool: true)
    mac.add("Studio")
    await settle()
    #expect(mac.store.config.pool == true && mac.store.config.smartMode)
    #expect(mac.store.carryOnQuestion == nil)
}

@MainActor @Test func aLibraryThatAlreadyHadTwoAccountsIsNotAsked() async {
    let mac = Mac()
    var saved = Configuration()
    saved.accounts = [Account(name: "Personal", ready: true), Account(name: "Studio", ready: true)]
    mac.store.config = Configuration()
    saved.settleCarryOn()
    mac.store.config = saved
    // Signing one of them in again is no arrival either.
    mac.store.config.accounts[1].ready = false
    mac.store.config.accounts[1].ready = true
    await settle()
    #expect(mac.store.carryOnQuestion == nil)
    #expect(mac.store.config.smartMode)
}

@MainActor @Test func theShellLineIsOnlyAddedByAnAnswer() async {
    let mac = Mac()
    mac.store.checksLogins = false
    mac.add("Studio")
    let studio = mac.store.config.accounts[1].id
    // Autopilot turned on by hand doesn't bring the line with it; Settings asks for it there.
    mac.store.setAutopilot(false)
    mac.store.setAutopilot(true)
    await settle()
    #expect(mac.shellCalls.isEmpty)
    #expect(mac.store.settingsIssues.contains(.switchInTerminal))

    var asked: [String] = []
    mac.store.testShellLineAnswer = { asked.append($0); return false }
    await mac.store.pick(studio)
    #expect(asked == ["To run new claude commands as Studio, Side A adds a line to ~/.zshrc. Turning off Switch in Terminal in Settings takes it out again."])
    #expect(mac.shellCalls.isEmpty)
    #expect(mac.store.activeIDs[.claude] != studio, "Cancel leaves the account as it was")

    mac.store.testShellLineAnswer = { asked.append($0); return true }
    await mac.store.pick(studio)
    #expect(mac.shellCalls == [["shell", "on"]])
    #expect(mac.store.activeIDs[.claude] == studio)
    // With the line there, nothing is asked again.
    await mac.store.pick(mac.store.config.accounts[0].id)
    #expect(asked.count == 2 && mac.shellCalls.count == 1)
}

@MainActor @Test func turningAutopilotOnByHandIsTheAnswer() async {
    let mac = Mac()
    mac.add("Studio")
    #expect(await eventually { mac.store.carryOnQuestion != nil })
    mac.store.setAutopilot(true)
    mac.store.config.accounts[1].ready = false
    mac.store.config.accounts[1].ready = true
    await settle()
    #expect(mac.store.carryOnQuestion == nil && mac.store.config.smartMode)
}

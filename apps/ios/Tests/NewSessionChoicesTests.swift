import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class NewSessionChoicesTests: XCTestCase {
    private let opus = ModelOption(id: "claude-opus", title: "Opus", agent: .claude, efforts: [.low, .high])
    private let sonnet = ModelOption(id: "claude-sonnet", title: "Sonnet", agent: .claude)
    private let gpt = ModelOption(id: "gpt-5", title: "GPT-5", agent: .codex, efforts: [.medium, .xhigh])
    private let bothInstalled = [AgentOptions(agent: .claude, installed: true), AgentOptions(agent: .codex, installed: true)]
    private let codexOnly = [AgentOptions(agent: .claude, installed: false), AgentOptions(agent: .codex, installed: true)]
    private let notKnownYet: [AgentOptions] = []

    private func defaults() throws -> UserDefaults {
        let suite = "NewSessionChoicesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    func testSwitchingToTheOtherAgentAndBackKeepsEachOnesModelEffortAndAccount() {
        let form = NewSessionForm()
        form.modelID = "claude-opus"
        form.effort = .high
        form.accountID = "work"
        form.provider = RemoteProvider(.codex)
        XCTAssertNil(form.modelID)
        XCTAssertNil(form.effort)
        XCTAssertNil(form.accountID)
        form.modelID = "gpt-5"
        form.choices = form.choices.offered(models: [gpt], accounts: [])
        form.provider = RemoteProvider(.claude)
        XCTAssertEqual(form.modelID, "claude-opus")
        XCTAssertEqual(form.effort, .high)
        XCTAssertEqual(form.accountID, "work", "a pin made in this sheet survives the round trip")
        form.provider = RemoteProvider(.codex)
        XCTAssertEqual(form.modelID, "gpt-5")
    }

    func testOnlyWhatTheComputerDoesntOfferGoesBackToItsDefault() {
        var choices = NewSessionChoices()
        choices.current = AgentChoice(modelID: "claude-opus", effort: .high, accountID: "work")
        XCTAssertEqual(choices.offered(models: [opus, sonnet], accounts: ["work"]), choices)
        XCTAssertEqual(choices.offered(models: [sonnet], accounts: ["work"]).current, AgentChoice(accountID: "work"),
                       "a model no longer listed takes its effort with it")
        choices.current.effort = .xhigh
        XCTAssertEqual(choices.offered(models: [opus], accounts: ["work"]).current, AgentChoice(modelID: "claude-opus", accountID: "work"))
        XCTAssertNil(choices.offered(models: [opus], accounts: ["home"]).current.accountID, "a login that signed out isn't pinned")
    }

    func testNothingIsDroppedBeforeTheComputerSaysWhatItOffers() {
        var choices = NewSessionChoices()
        choices.current = AgentChoice(modelID: "claude-opus", effort: .high, accountID: "work")
        XCTAssertEqual(choices.offered(models: nil, accounts: ["work"]), choices)
    }

    func testCheckingOneAgentLeavesTheOthersChoiceAlone() {
        var choices = NewSessionChoices()
        choices.current = AgentChoice(modelID: "claude-opus", effort: .high, accountID: "work")
        choices.agent = .codex
        choices = choices.offered(models: [gpt], accounts: [])
        XCTAssertEqual(choices.perAgent[RemoteProvider(.claude)], AgentChoice(modelID: "claude-opus", effort: .high, accountID: "work"))
    }

    func testOpeningBringsBackTheAgentAndEachAgentsModelButNeverAnAccount() throws {
        let legacy = Data(#"{"agent":"codex","modelID":"gpt-5","effort":"xhigh","accountID":"work","worktree":true}"#.utf8)
        let saved = try JSONDecoder().decode(NewSessionPrefs.self, from: legacy)
        let choices = NewSessionChoices.seeded(saved, opening: true, agent: .claude, agents: bothInstalled)
        XCTAssertEqual(choices.agent, .codex)
        XCTAssertTrue(choices.worktree)
        XCTAssertEqual(choices.current, AgentChoice(modelID: "gpt-5", effort: .xhigh), "a saved pin isn't restored into a fresh sheet")
        XCTAssertEqual(NewSessionChoices.seeded(nil, opening: true, agent: .claude, agents: bothInstalled), NewSessionChoices())
    }

    func testSwitchingComputersKeepsTheAgentAndTakesThatComputersChoices() {
        var saved = NewSessionPrefs()
        saved.record(agent: .codex, modelID: "gpt-5", effort: nil, worktree: false)
        saved.record(agent: .claude, modelID: "claude-sonnet", effort: nil, worktree: true)
        let choices = NewSessionChoices.seeded(saved, opening: false, agent: .codex, agents: bothInstalled)
        XCTAssertEqual(choices.agent, .codex, "the agent tapped before switching stays")
        XCTAssertEqual(choices.current, AgentChoice(modelID: "gpt-5"), "no account from the other computer comes along")
        XCTAssertEqual(choices.perAgent[RemoteProvider(.claude)], AgentChoice(modelID: "claude-sonnet"))
        XCTAssertTrue(choices.worktree)
        XCTAssertEqual(NewSessionChoices.seeded(nil, opening: false, agent: .codex, agents: bothInstalled), NewSessionChoices(agent: .codex))
    }

    func testAnAgentTheComputerLacksGivesWayToOneItHas() {
        XCTAssertEqual(NewSessionChoices.available(.claude, among: codexOnly), .codex)
        XCTAssertEqual(NewSessionChoices.available(.codex, among: codexOnly), .codex)
        XCTAssertEqual(NewSessionChoices.available(.claude, among: notKnownYet), .claude, "not known yet isn't missing")
        XCTAssertEqual(NewSessionChoices.available(.claude, among: [AgentOptions(agent: .claude, installed: false)]), .claude,
                       "with nothing else installed it stays")
        let saved = NewSessionPrefs(agent: .claude)
        XCTAssertEqual(NewSessionChoices.seeded(saved, opening: true, agent: .claude, agents: codexOnly).agent, .codex)
    }

    func testWhatIsPickedWhileTheComputerAnswersOutlastsTheAnswer() {
        var saved = NewSessionPrefs()
        saved.record(agent: .claude, modelID: "claude-opus", effort: .high, worktree: false)
        saved.record(agent: .codex, modelID: "gpt-5", effort: nil, worktree: false)
        // The sheet is seeded before anything is loaded, from the saved choices alone.
        var choices = NewSessionChoices.seeded(saved, opening: true, agent: .claude, agents: notKnownYet)
        XCTAssertEqual(choices.agent, .codex)
        XCTAssertEqual(choices.current.modelID, "gpt-5", "kept until the computer says whether it still offers it")
        choices.agent = .claude
        choices = choices.offered(models: nil, accounts: ["home"])
        choices.current.accountID = "home"
        choices.worktree = true
        // The options arrive.
        choices.agent = NewSessionChoices.available(choices.agent, among: bothInstalled)
        choices = choices.offered(models: [opus, sonnet], accounts: ["home"])
        XCTAssertEqual(choices.agent, .claude)
        XCTAssertEqual(choices.current, AgentChoice(modelID: "claude-opus", effort: .high, accountID: "home"))
        XCTAssertTrue(choices.worktree)
    }

    func testAStartIsRememberedForItsAgentAndKeepsTheOthers() throws {
        let defaults = try defaults()
        ListPrefsStore.recordNewSession(agent: .claude, modelID: "claude-opus", effort: .high, worktree: true, mac: "studio", in: defaults)
        ListPrefsStore.recordNewSession(agent: .codex, modelID: "gpt-5", effort: .xhigh, worktree: false, mac: "studio", in: defaults)
        let saved = try XCTUnwrap(ListPrefsStore.newSession(mac: "studio", in: defaults))
        XCTAssertEqual(saved.agent, .codex)
        XCTAssertFalse(saved.worktree)
        XCTAssertEqual(saved.agents["claude"], NewSessionPrefs.PerAgent(modelID: "claude-opus", effort: .high))
        XCTAssertEqual(saved.agents["codex"], NewSessionPrefs.PerAgent(modelID: "gpt-5", effort: .xhigh))
        XCTAssertNil(ListPrefsStore.newSession(mac: "laptop", in: defaults), "each computer keeps its own")
        ListPrefsStore.forget(mac: "studio", in: defaults)
        XCTAssertNil(ListPrefsStore.newSession(mac: "studio", in: defaults))
    }

    func testChoicesSavedByAnEarlierBuildStillReadAndAreKeptOnTheNextStart() throws {
        let defaults = try defaults()
        let legacy = Data(#"{"agent":"claude","modelID":"claude-opus","effort":"high","accountID":"work","worktree":true}"#.utf8)
        defaults.set(legacy, forKey: ListPrefsStore.newSessionKey(mac: "studio"))
        let saved = try XCTUnwrap(ListPrefsStore.newSession(mac: "studio", in: defaults))
        XCTAssertEqual(saved, NewSessionPrefs(agent: .claude, worktree: true, agents: ["claude": .init(modelID: "claude-opus", effort: .high)]))
        ListPrefsStore.recordNewSession(agent: .codex, modelID: "gpt-5", effort: nil, worktree: false, mac: "studio", in: defaults)
        let after = try XCTUnwrap(ListPrefsStore.newSession(mac: "studio", in: defaults))
        XCTAssertEqual(after.agents["claude"], .init(modelID: "claude-opus", effort: .high), "Claude's model outlives a Codex start")
        XCTAssertEqual(after.agents["codex"], .init(modelID: "gpt-5"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(after)) as? [String: Any])
        XCTAssertNil(json["accountID"], "no account is written")
        XCTAssertNil(json["modelID"])
    }

    func testARecordWithAnAgentThisBuildDoesntKnowStillReads() throws {
        let data = Data(#"{"agent":"gemini","worktree":true,"agents":{"gemini":{"modelID":"g"},"claude":{"modelID":"claude-opus","effort":7}}}"#.utf8)
        let saved = try JSONDecoder().decode(NewSessionPrefs.self, from: data)
        XCTAssertNil(saved.agent)
        XCTAssertTrue(saved.worktree)
        XCTAssertEqual(saved.agents["claude"], .init(modelID: "claude-opus"))
        let choices = NewSessionChoices.seeded(saved, opening: true, agent: .claude, agents: bothInstalled)
        XCTAssertEqual(choices.agent, .claude)
        XCTAssertEqual(choices.current, AgentChoice(modelID: "claude-opus"))
        XCTAssertEqual(choices.perAgent.count, 1)
    }
}

import SideAProtocol
import XCTest
@testable import SideARemote

/// What Start sends for each choice, and when the ⋯ menu's dot says a choice isn't the default.
@MainActor
final class NewSessionStartTests: XCTestCase {
    private let opus = ModelOption(id: "claude-opus", title: "Opus", agent: .claude, efforts: [.low, .high])
    private let sonnet = ModelOption(id: "claude-sonnet", title: "Sonnet", agent: .claude)
    private let gpt = ModelOption(id: "gpt-5", title: "GPT-5", agent: .codex, efforts: [.medium, .xhigh])
    private let repository = RemoteProject(path: "/Users/you/Coding/side-a", name: "side-a", gitRoot: "/Users/you/Coding/side-a", branch: "main")
    private let folder = RemoteProject(path: "/Users/you/Documents/notes", name: "notes")

    private func request(_ choices: NewSessionChoices, project: RemoteProject? = nil, models: [ModelOption]? = nil, accounts: [String] = [],
                         prompt: String = "Fix the build", photos: [String] = [], opensTab: Bool = true, canOpenTab: Bool = false) -> StartHosted {
        NewSessionStart.request(project: project ?? repository, choices: choices, models: models ?? [opus, sonnet], accounts: accounts, prompt: prompt,
                                photos: photos, opensTab: opensTab, canOpenTab: canOpenTab)
    }

    func testTheDefaultsSendNothingButTheFolderTheAgentAndThePrompt() {
        XCTAssertEqual(request(NewSessionChoices(), prompt: "  Fix the build\n"),
                       StartHosted(cwd: repository.path, agent: .claude, prompt: "Fix the build"))
    }

    func testAModelAndEffortTheComputerOffersGoAsChosen() {
        var choices = NewSessionChoices()
        choices.current = AgentChoice(modelID: "claude-opus", effort: .high)
        let sent = request(choices)
        XCTAssertEqual(sent.model, "claude-opus")
        XCTAssertEqual(sent.effort, "high")
    }

    func testAModelTheComputerNoLongerListsGoesAsItsDefaultAndTakesItsEffortWithIt() {
        var choices = NewSessionChoices()
        choices.current = AgentChoice(modelID: "claude-opus", effort: .high)
        let sent = request(choices, models: [sonnet])
        XCTAssertNil(sent.model)
        XCTAssertNil(sent.effort)
        choices.current.effort = .medium
        XCTAssertNil(request(choices).effort, "an effort the model doesn't list goes as the model's default")
        XCTAssertEqual(request(choices).model, "claude-opus")
    }

    func testCodexSendsItsOwnChoicesNotClaudes() {
        var choices = NewSessionChoices()
        choices.current = AgentChoice(modelID: "claude-opus", effort: .high, accountID: "work")
        choices.agent = .codex
        choices.current = AgentChoice(modelID: "gpt-5", effort: .xhigh)
        let sent = request(choices, models: [gpt], accounts: ["work"])
        XCTAssertEqual(sent.agent, .codex)
        XCTAssertEqual(sent.model, "gpt-5")
        XCTAssertEqual(sent.effort, "xhigh")
        XCTAssertNil(sent.accountID)
    }

    func testAWorktreeOnlyInARepository() {
        var choices = NewSessionChoices()
        choices.worktree = true
        XCTAssertTrue(request(choices).worktree)
        XCTAssertFalse(request(choices, project: folder).worktree, "a folder that isn't a repository has no worktree to make")
        XCTAssertEqual(request(choices, project: folder).cwd, folder.path)
    }

    func testAPinnedAccountGoesOnlyWhileItIsSignedIn() {
        var choices = NewSessionChoices()
        choices.current.accountID = "work"
        XCTAssertEqual(request(choices, accounts: ["home", "work"]).accountID, "work")
        XCTAssertNil(request(choices, accounts: ["home"]).accountID)
    }

    func testTheTabOnTheComputerOnlyWhenItCanOpenOneAndItIsOn() {
        XCTAssertEqual(request(NewSessionChoices(), canOpenTab: true).openOnMac, true)
        XCTAssertNil(request(NewSessionChoices(), opensTab: false, canOpenTab: true).openOnMac, "off is left out, not sent as false")
        XCTAssertNil(request(NewSessionChoices(), canOpenTab: false).openOnMac, "a computer that can't is never asked")
    }

    func testThePhotosGoInTheOrderTheyWereAdded() {
        XCTAssertEqual(request(NewSessionChoices(), photos: ["b", "a"]).attachments, ["b", "a"])
    }

    // MARK: The page it becomes

    func testTheStartedPageIsTitledAsTheComputerWillNameTheSession() {
        XCTAssertEqual(NewSessionStart.title(prompt: "Fix the build\nThen run the tests", folder: repository.path), "Fix the build")
        XCTAssertEqual(NewSessionStart.title(prompt: "  ", folder: repository.path), "side-a", "no words: the folder, as the computer does")
        let long = String(repeating: "a", count: 120)
        XCTAssertEqual(NewSessionStart.title(prompt: long, folder: repository.path), String(repeating: "a", count: 80) + "…")
    }

    func testTheFirstPromptKeepsTheBubblesIdAndReadsAsTakenOnceItsSessionWorks() {
        let transcripts = TranscriptStore([:])
        transcripts.started("sa-side-a-1a2b", prompt: "Fix the build", at: Date(timeIntervalSince1970: 1_000), id: "bubble")
        XCTAssertEqual(transcripts.firstPrompts["sa-side-a-1a2b"]?.id, "bubble")
        transcripts.carryFirstPrompt("sa-side-a-1a2b", to: "c1")
        XCTAssertEqual(transcripts.outgoing["c1"]?.map(\.id), ["bubble"])
        transcripts.mark("bubble", in: "c1", .read)
        XCTAssertEqual(transcripts.outgoing["c1"]?.first?.state, .read, "not a reply waiting for the step to end")
    }

    // MARK: Under the title

    private func room(_ letters: Int) -> (String) -> Bool { { $0.count <= letters } }

    func testTheLineUnderTheTitleNamesTheAccountAndWhatIsNotTheDefault() {
        XCTAssertEqual(NewSessionStart.subtitle(computer: nil, login: NewSessionStart.Login(name: "Personal", left: 88), worktree: false, noTab: nil,
                                                fits: room(100)), "Personal")
        XCTAssertEqual(NewSessionStart.subtitle(computer: "MacBook Pro", login: NewSessionStart.Login(name: "Work", left: 12), worktree: true,
                                                noTab: "No Mac tab", fits: room(100)),
                       "MacBook Pro · Work 12% left · New worktree · No Mac tab")
        XCTAssertEqual(NewSessionStart.subtitle(computer: nil, login: nil, worktree: false, noTab: nil, fits: room(100)), "")
    }

    func testWhatDoesNotFitUnderTheTitleIsCountedNotCut() {
        let line = NewSessionStart.subtitle(computer: "MacBook Pro", login: NewSessionStart.Login(name: "Personal"), worktree: true,
                                            noTab: "No Mac tab", fits: room(30))
        XCTAssertEqual(line, "MacBook Pro · Personal · +2")
    }

    func testALongAccountNameGoesWholeIntoTheCount() {
        let login = NewSessionStart.Login(name: "Weekend projects and the band's site", left: 12)
        let narrow = NewSessionStart.fits(258, .caption1, size: .large)
        let line = NewSessionStart.subtitle(computer: "MacBook Pro", login: login, worktree: true, noTab: nil, fits: narrow)
        XCTAssertEqual(line, "MacBook Pro · +2")
        XCTAssertTrue(narrow(line))
        XCTAssertEqual(NewSessionStart.subtitle(computer: nil, login: login, worktree: false, noTab: nil, fits: room(10)),
                       "Weekend projects and the band's site 12% left", "alone it is all there is to say")
    }

    func testAnAccountThatIsOutSaysSoAndLeavesWhenToTheNotice() {
        XCTAssertEqual(NewSessionStart.Login(name: "Work", left: 0, out: true).said, "Work out")
        XCTAssertEqual(NewSessionStart.Login(name: "Work", left: 31).said, "Work", "what is left only once it runs low")
    }

    func testAnAccountThatIsOutOffersTheOtherWithTheMostRoom() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func gauge(_ id: String, used: Double, out: Bool = false) -> AccountGauge {
            let usage = AccountUsage(windows: [UsageWindow(id: "five_hour", label: "5-hour", percent: used, resetsAt: nil)])
            let account = RemoteAccount(id: id, name: id.capitalized, provider: .claude, ready: true, usage: usage, readAt: now.timeIntervalSince1970 - 60,
                                        limited: out, backAt: out ? now.timeIntervalSince1970 + 38 * 60 : nil)
            return AccountGauge(account, now: now)
        }
        let work = gauge("work", used: 100, out: true), home = gauge("home", used: 60), side = gauge("side", used: 20)
        let gone = gauge("gone", used: 0, out: true)
        XCTAssertNil(NewSessionStart.Out(home, others: [work, home, side]), "one with room starts as it is")
        let out = try XCTUnwrap(NewSessionStart.Out(work, others: [work, gone, home, side]))
        XCTAssertEqual(out.account.id, "work")
        XCTAssertEqual(out.back, now.addingTimeInterval(38 * 60))
        XCTAssertEqual(out.spare?.id, "side", "the most room, never one that is out")
        XCTAssertNil(NewSessionStart.Out(work, others: [work, gone])?.spare, "none with room: only Start Anyway")
    }

    // MARK: The title

    func testALongFolderLosesItsMiddleSoTheAgentShows() {
        let folder = "billing-dashboard-v2-experimental-migration"
        XCTAssertEqual(NewSessionStart.context(folder: "side-a", agent: "Claude", fits: room(40)), "side-a · Claude")
        let title = NewSessionStart.context(folder: folder, agent: "Codex", fits: room(30))
        XCTAssertTrue(title.hasSuffix(" · Codex"))
        XCTAssertTrue(title.hasPrefix("billing-"))
        XCTAssertTrue(title.contains("…") && title.hasSuffix("migration · Codex"), title)
        XCTAssertLessThanOrEqual(title.count, 30)

        let bar = NewSessionStart.fits(230, .headline, size: .large)
        let measured = NewSessionStart.context(folder: folder, agent: "Claude", fits: bar)
        XCTAssertTrue(bar(measured))
        XCTAssertTrue(measured.hasSuffix(" · Claude"))
    }
}

import SideAProtocol
import XCTest
@testable import SideARemote

@MainActor
final class SessionMenusTests: XCTestCase {
    private func session(_ status: SessionStatus = .idle, hosted: String? = nil, abilities: Set<SessionAbility> = [.transcript],
                         ports: [ListeningPort]? = nil, turnID: String? = nil, mail: MailState? = nil) -> RemoteSession {
        RemoteSession(id: "s", conversationID: "s", agent: .claude, title: "Session", project: "side-a", status: status, statusAt: 1_000,
                      mail: mail, hosted: hosted, abilities: abilities, ports: ports, turnID: turnID)
    }

    private var everything: MacTools { MacTools(.demo(.init(options: OptionsList(agents: []), projects: []))) }
    private var nothing: MacTools { MacTools() }

    /// With nothing on the running turn to act on, the ⋯ is dimmed in its place rather than opening on an empty menu.
    func testMoreOffersNothingForAnIdleSessionWithNoTurnActions() {
        XCTAssertFalse(TranscriptMoreMenu.offers(nil, tools: everything, terminalInMore: true))
        XCTAssertFalse(TranscriptMoreMenu.offers(session(), tools: everything, terminalInMore: false))
        // A turn with no diff to show is no Changes row.
        XCTAssertFalse(TranscriptMoreMenu.offers(session(turnID: "t1"), tools: everything, terminalInMore: false))
    }

    func testMoreOffersWhatActsOnTheTurn() {
        XCTAssertTrue(TranscriptMoreMenu.offers(session(.working, hosted: "sa-1", abilities: [.interrupt]), tools: everything, terminalInMore: false))
        XCTAssertTrue(TranscriptMoreMenu.offers(session(mail: MailState(kind: .note, at: 1_000)), tools: everything, terminalInMore: false))
        XCTAssertTrue(TranscriptMoreMenu.offers(session(abilities: [.compact]), tools: everything, terminalInMore: false))
        XCTAssertTrue(TranscriptMoreMenu.offers(session(abilities: [.review]), tools: everything, terminalInMore: false))
        XCTAssertTrue(TranscriptMoreMenu.offers(session(abilities: [.turnDiff], turnID: "t1"), tools: everything, terminalInMore: false))
    }

    func testPortsAndTerminalNeedTheMacToOfferThem() {
        let serving = session(ports: [ListeningPort(port: 5173, process: "vite")])
        XCTAssertTrue(TranscriptMoreMenu.offers(serving, tools: everything, terminalInMore: false))
        XCTAssertFalse(TranscriptMoreMenu.offers(serving, tools: nothing, terminalInMore: false))
        let hosted = session(hosted: "sa-1")
        XCTAssertTrue(TranscriptMoreMenu.offers(hosted, tools: everything, terminalInMore: true))
        XCTAssertFalse(TranscriptMoreMenu.offers(hosted, tools: everything, terminalInMore: false))
        XCTAssertFalse(TranscriptMoreMenu.offers(hosted, tools: nothing, terminalInMore: true))
    }

    /// Two changes sent one after the other share a busy key, and the second was dropped: a new model and a new mode picked
    /// together lost the mode.
    func testTheSheetSendsModelAndModeAsOneChange() throws {
        let was: (model: String?, effort: Effort?) = ("claude-opus-5-5", .high)
        let change = try XCTUnwrap(LiveModelSheet.change(from: was, to: ("claude-sonnet-5", .high), picks: .init(mode: .plan)))
        XCTAssertEqual(change, SettingsChange(model: "claude-sonnet-5", mode: .plan))
        XCTAssertEqual(LiveModelSheet.title(change, model: "Sonnet 5 · High"), "Sonnet 5 · High, Plan")
        // A raising mode in the same change asks Face ID for all of it.
        XCTAssertTrue(try XCTUnwrap(LiveModelSheet.change(from: was, to: was, picks: .init(mode: .bypassPermissions))).raises)
    }

    func testNothingPickedSendsNothing() {
        let was: (model: String?, effort: Effort?) = ("claude-opus-5-5", .high)
        XCTAssertNil(LiveModelSheet.change(from: was, to: was, picks: .init()))
        let fast = LiveModelSheet.change(from: was, to: was, picks: .init(fast: true))
        XCTAssertEqual(fast, SettingsChange(fast: true))
        XCTAssertEqual(fast.map { LiveModelSheet.title($0, model: nil) }, "fast mode")
    }

    /// The long press sends through the same one change as Done, so a mode picked there can't be the dropped second one.
    func testTheChipsLongPressSendsTheModeAsOneChange() throws {
        XCTAssertEqual(LiveModelSheet.change(.plan, from: .auto), SettingsChange(mode: .plan))
        XCTAssertNil(LiveModelSheet.change(.plan, from: .plan))
        XCTAssertTrue(try XCTUnwrap(LiveModelSheet.change(.bypassPermissions, from: .plan)).raises)
        XCTAssertEqual(LiveModelSheet.title(SettingsChange(mode: .plan), model: nil), "Plan")
    }

    /// The long press and the sheet name each mode from one place, in the Mac chip's words; one this build doesn't know
    /// shows as sent.
    func testEveryModeHasOneNameTheMacsChipUses() {
        let names = PermissionMode.offered(.claude, current: PermissionMode(rawValue: "yolo")).map(\.name)
        XCTAssertEqual(names, ["Ask", "Accept edits", "Plan", "Auto", "Bypass", "yolo"])
        XCTAssertEqual(PermissionMode.offered(.codex, current: nil).map(\.name), ["Ask", "Plan"])
    }

    func testTheLongPressNeedsTheHostToChangeTheMode() {
        XCTAssertFalse(ModeQuickMenu.offers(session(abilities: [.transcript])))
        XCTAssertTrue(ModeQuickMenu.offers(session(abilities: [.transcript, .settingsMode])))
    }

    /// The sheet offers every mode the agent takes, the ones that lift its checks too; each of those asks for Face ID.
    func testEveryModeIsOfferedAndThePermissiveOnesRaise() {
        let claude = PermissionMode.offered(.claude, current: .default)
        XCTAssertEqual(claude, [.default, .acceptEdits, .plan, .auto, .bypassPermissions])
        XCTAssertEqual(claude.filter(\.raises), [.auto, .bypassPermissions])
        XCTAssertEqual(PermissionMode.offered(.codex, current: .default), [.default, .plan])
    }
}

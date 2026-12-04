import AppKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SwiftUI
import Testing

@MainActor private func store(_ sessions: [[String: Any]]) throws -> AccountStore {
    let store = AccountStore.forTest()
    store.island.installed[.claude] = true
    for object in sessions {
        var object = object
        object["cwd"] = "/tmp/app"; object["started"] = 1_700_000_000
        store.sessions.live.append(try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object)))
    }
    return store
}

/// The phone dropped a second change sent while the first ran; on the Mac a Codex mode sent before a model change is
/// confirmed would carry the old model back. So a running session takes one change at a time, wherever it was picked.
@MainActor @Test func aSessionTakesOneSettingsChangeAtATime() async throws {
    let store = try store([["pid": 971, "id": "s-busy", "status": "busy", "agent": "claude", "hosted": "sa-app-9"]])
    let sessions = store.sessions
    let live = sessions.live[0]
    #expect(sessions.changeSettings(live, SettingsChange(model: "sonnet"), turn: nil))
    #expect(!sessions.changeSettings(live, SettingsChange(mode: .plan), turn: nil), "a second change waits for the first")
    #expect(sessions.desk.settings.pending["s-busy"] == SettingsChange(model: "sonnet"))
    #expect(await eventually { sessions.desk.settings.pending["s-busy"] == nil })
    #expect(sessions.error == "Claude is working. Try when it's idle.")
    #expect(sessions.changeSettings(live, SettingsChange(mode: .plan), turn: nil), "free again once the first has answered")
    #expect(await eventually { sessions.desk.settings.pending["s-busy"] == nil })
}

@MainActor private final class Finished {
    var callers: [String] = []
}

/// The phone and this Mac change the same session at the same moment: each change waits for the one under way, and
/// they go in the order they came, so each is made from what the one before it left.
@MainActor @Test func settingsChangesFromTwoCallersGoOneAfterTheOther() async throws {
    let store = try store([["pid": 973, "id": "s-two", "status": "busy", "agent": "claude", "hosted": "sa-app-8"]])
    let commands = SessionCommands(store: store)
    let finished = Finished()
    await SessionCommands.settle("s-two")
    // The first caller's change is under way.
    let mac = Task {
        do { _ = try await commands.settings("s-two", SettingsChange(model: "sonnet")) } catch { finished.callers.append("mac") }
    }
    #expect(await eventually { SessionCommands.waiting("s-two") == 1 })
    let phone = Task {
        do { _ = try await SessionCommands(store: store).settings("s-two", SettingsChange(mode: .plan)) } catch { finished.callers.append("phone") }
    }
    #expect(await eventually { SessionCommands.waiting("s-two") == 2 })
    await settle()
    #expect(finished.callers.isEmpty, "neither runs while another change is under way")
    SessionCommands.settled("s-two")
    #expect(await eventually { finished.callers.count == 2 })
    #expect(finished.callers == ["mac", "phone"])
    #expect(SessionCommands.waiting("s-two") == nil)
    _ = await (mac.value, phone.value)
}

/// A session whose settings nothing here can reach shows them as one fact, not three chips that are always off, and
/// offers the move that would let them change where there is one.
@MainActor @Test func aSessionSideACantChangeOffersTheWayItCould() throws {
    let store = try store([["pid": 974, "id": "s-host", "status": "idle", "agent": "claude", "hosted": "sa-app-9"],
                           ["pid": 975, "id": "s-plain", "status": "idle", "agent": "claude"],
                           ["pid": 976, "id": "s-codex", "status": "idle", "agent": "codex"]])
    func face(_ index: Int, reach: TerminalTyping.Reach? = nil, hostable: Bool = true) -> SettingsChip.Face {
        let live = store.sessions.live[index]
        return SettingsChip.face(live, row: WireBuilders.session(live, store: store, finished: []), reach: reach, hostable: hostable)
    }
    #expect(face(0) == .choices)
    #expect(face(1) == .fact(continues: true))
    #expect(face(1, hostable: false) == .fact(continues: false))
    #expect(face(1, reach: .tmux) == .choices, "the user's own tmux can take a change")
    #expect(face(2) == .fact(continues: false), "a Codex session off the app server has nowhere to go")
}

@Test func aCodexModeCarriesTheModelItLastRead() {
    // Why the chips wait: this is what a mode picked mid-change would send while the thread still reports gpt-5.4.
    let before = CodexAppServer.Settings(model: "gpt-5.4", effort: "high", mode: "default")
    let mode = before.update(thread: "t1", model: nil, effort: nil, mode: "plan")
    #expect(mode["collaborationMode"]?["settings"]?["model"]?.string == "gpt-5.4")
    #expect(mode["collaborationMode"]?["settings"]?["reasoning_effort"]?.string == "high")
}

@MainActor @Test func aChangeForTheNextTurnSaysSoUntilThatTurnBegins() {
    let changes = SettingsChanges()
    #expect(changes.begin("c1", SettingsChange(model: "gpt-5.5")))
    changes.end("c1", nextTurn: .init(change: SettingsChange(model: "gpt-5.5"), turn: "turn-1"))
    #expect(changes.pending["c1"] == nil)
    #expect(changes.begin("c1", SettingsChange(effort: .high)))
    changes.end("c1", nextTurn: .init(change: SettingsChange(effort: .high), turn: "turn-1"))
    #expect(changes.waiting("c1", turn: "turn-1") == SettingsChange(model: "gpt-5.5", effort: .high))
    #expect(changes.waiting("c1", turn: "turn-2") == nil, "the next turn has begun")
    #expect(changes.begin("c1", SettingsChange(mode: .plan)))
    changes.end("c1", nextTurn: nil)
    #expect(changes.waiting("c1", turn: "turn-1") == SettingsChange(model: "gpt-5.5", effort: .high), "a failed change leaves the note")
}

@Test func aNewModelBringsAnEffortItTakes() {
    let codex = ModelOption(id: "gpt-5.5-mini", title: "GPT-5.5 Mini", agent: .codex, efforts: [.low, .medium], defaultEffort: .medium)
    #expect(SessionOptions.clamp(.xhigh, to: codex, agent: .codex) == .medium)
    #expect(SessionOptions.clamp(.low, to: codex, agent: .codex) == nil, "one it takes is kept")
    #expect(SessionOptions.clamp(nil, to: codex, agent: .codex) == nil)
    // Claude's model list keeps the level where it can; its own default (auto) is no level to send, so it picks.
    let older = ModelOption(id: "claude-opus-4-1", title: "Opus 4.1", agent: .claude, efforts: RemoteOptions.claudeEfforts("claude-opus-4-1"),
                            defaultEffort: .auto)
    #expect(SessionOptions.clamp(.max, to: older, agent: .claude) == nil)
    #expect(SessionOptions.efforts(.claude, models: [older], model: older.id) == [.low, .medium, .high], "auto is for a start")
    #expect(SessionOptions.efforts(.claude, models: [], model: "claude-opus-5-5") == [.low, .medium, .high, .xhigh, .max])
    #expect(SessionOptions.efforts(.codex, models: [codex], model: "gpt-5.5").isEmpty, "a Codex model it hasn't listed")
    #expect(SessionOptions.models([codex], current: "gpt-5.4", agent: .codex).map(\.id) == ["gpt-5.4", "gpt-5.5-mini"])
    #expect(SessionOptions.modes(.codex, current: .never) == [.default, .plan, .never])
    #expect(SessionOptions.modes(.claude, current: .plan) == [.default, .acceptEdits, .plan, .auto, .bypassPermissions])
}

private struct RaiseDialog: View {
    @State private var asking: PermissionMode? = .bypassPermissions
    var body: some View {
        Color.clear.raiseConfirmation($asking, agent: .claude) { _ in }
    }
}

@MainActor private func confirmationButtons(in view: NSView) -> [NSButton] {
    [view as? NSButton].compactMap { $0 } + view.subviews.flatMap { confirmationButtons(in: $0) }
}

@MainActor @Test func returnNeverConfirmsAPermissionRaise() async throws {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: RaiseDialog().frame(width: 420, height: 200))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 420, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
    window.orderFrontRegardless()
    defer {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.orderOut(nil)
    }
    try #require(await eventually { window.attachedSheet != nil })
    let sheet = try #require(window.attachedSheet)
    let buttons = sheet.contentView.map { confirmationButtons(in: $0) } ?? []
    #expect(buttons.first { $0.hasDestructiveAction }?.keyEquivalent == "")
    #expect(buttons.contains { $0.keyEquivalent == "\u{1B}" } && !buttons.contains { $0.keyEquivalent == "\r" })
}

import AppKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SwiftUI
import Testing

@MainActor private func store(_ sessions: [[String: Any]]) throws -> AccountStore {
    let store = AccountStore(demo: true)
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

/// A session's chips keep one width whether it is idle, working or taking a change, so the chips after them don't move
/// every turn, and near the edge Changes doesn't hop between lines and shift the conversation under it.
@MainActor @Test func aSessionsChipsKeepTheirWidthWhileItWorks() throws {
    let store = try store([["pid": 977, "id": "s-idle", "status": "idle", "agent": "claude", "hosted": "sa-app-7"],
                           ["pid": 978, "id": "s-work", "status": "busy", "agent": "claude", "hosted": "sa-app-6"]])
    let sessions = store.sessions
    for index in sessions.live.indices {
        sessions.live[index].model = "claude-opus-5-5"; sessions.live[index].effort = "high"; sessions.live[index].mode = "bypassPermissions"
    }
    let idle = sessions.live[0], working = sessions.live[1]
    func width(_ live: LiveSession) -> CGFloat {
        NSHostingView(rootView: ChipFlow { SettingsChip(model: sessions, live: live) }).fittingSize.width
    }
    let resting = width(idle)
    #expect(resting > 200, "three chips: \(resting)")
    #expect(width(working) == resting)
    for change in [SettingsChange(model: "claude-opus-5-5"), SettingsChange(effort: .high), SettingsChange(mode: .bypassPermissions)] {
        #expect(sessions.desk.settings.begin(WireBuilders.key(idle), change))
        #expect(width(idle) == resting, "while \(change) is on its way")
        sessions.desk.settings.end(WireBuilders.key(idle), nextTurn: nil)
    }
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

@Test func aRaiseSaysWhoWillDoWhat() {
    #expect(PermissionMode.auto.warning(.claude) == "Claude will edit files and run commands without asking, unless its safety check flags one.")
    #expect(PermissionMode.bypassPermissions.warning(.claude, in: "app") == "Claude will edit files and run any command in app without asking.")
    #expect(PermissionMode.never.warning(.codex) == "Codex will run commands without asking for approval.")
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

@MainActor @Test func theReadOnlyChipKeepsContextAndWhatsRunning() throws {
    let store = try store([["pid": 972, "id": "s-use", "status": "idle", "agent": "claude"]])
    store.sessions.live[0].contextPercent = 41.6
    store.sessions.live[0].backgroundTasks = (1...2).map { n in LiveSession.BackgroundTask(id: "t\(n)", type: "bash", status: "running", description: nil) }
    #expect(SettingsChip.usage(WireBuilders.session(store.sessions.live[0], store: store, finished: [])) == "42% context · 2 running")
    store.sessions.live[0].contextPercent = nil
    store.sessions.live[0].backgroundTasks = nil
    #expect(SettingsChip.usage(WireBuilders.session(store.sessions.live[0], store: store, finished: [])) == nil)
}

/// The menu as AppKit gets it: Bypass after a separator of its own, in red, checked when it's the mode.
@MainActor @Test func bypassSitsApartAndRed() throws {
    guard #available(macOS 14.4, *) else { return }
    let menu = NSHostingMenu(rootView: ModeItems(modes: SessionOptions.modes(.claude, current: .bypassPermissions), selection: .bypassPermissions) { _ in })
    menu.update()
    let items = menu.items
    #expect(items.map { $0.isSeparatorItem ? "—" : $0.title } == ["Ask before acting", "Accept edits", "Plan", "Auto", "—", "Bypass permissions"],
            "one divider sets it apart")
    let bypass = try #require(items.firstIndex { $0.title == "Bypass permissions" })
    #expect(items[bypass].state == .on && items.filter { $0.state == .on }.count == 1)
    let color = items[bypass].attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
    let red = try #require(color?.usingColorSpace(.sRGB))
    #expect(red.redComponent > 0.9 && red.greenComponent < 0.4, "red: \(red)")
    #expect(items.first { $0.title == "Plan" }?.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) == nil,
            "the others keep the menu's own colour")
}

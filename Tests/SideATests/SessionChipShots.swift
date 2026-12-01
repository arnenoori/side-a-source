import AppKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SwiftUI
import Testing

/// Pictures of the model, effort and mode chips in a running session's header and in New Session, Restart Fresh and
/// Start There, light and dark, for a design review:
/// `SIDEA_CHIP_SHOTS=~/scratch/shots swift test --filter SessionChipShots`. Skipped otherwise. Offscreen windows only.
private let shots = ProcessInfo.processInfo.environment["SIDEA_CHIP_SHOTS"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
private let prefix = "macchips3-"

/// Hosted in an offscreen window so AppKit-backed controls draw as they do in the app.
@MainActor private func shoot(_ view: some View, _ name: String, size: CGSize, dialog: Bool = false, before: () -> Void = {}) async throws {
    guard let shots else { return }
    _ = NSApplication.shared
    try FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
    for dark in [false, true] {
        before()
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = CGRect(origin: .zero, size: size)
        // A dialog needs a titled window to hang its sheet on.
        let window = NSWindow(contentRect: host.frame, styleMask: dialog ? [.titled] : [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- a screenshot, not an assertion: AppKit gives no signal that the window has drawn
        try await Task.sleep(for: .milliseconds(1200))
        let drawn: NSView
        if dialog {
            let sheet = try #require(window.attachedSheet, "the dialog is up")
            let buttons = sheet.contentView.map { buttons(in: $0) } ?? []
            // Return presses nothing: the destructive button has no key, only Cancel's Esc.
            #expect(buttons.first { $0.hasDestructiveAction }?.keyEquivalent == "")
            #expect(buttons.contains { $0.keyEquivalent == "\u{1B}" } && !buttons.contains { $0.keyEquivalent == "\r" })
            drawn = try #require(sheet.contentView)
            drawn.display()
        } else {
            drawn = host
        }
        drawn.layoutSubtreeIfNeeded()
        let rep = try #require(drawn.bitmapImageRepForCachingDisplay(in: drawn.bounds))
        drawn.cacheDisplay(in: drawn.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: shots.appendingPathComponent("\(prefix)\(name)-\(dark ? "dark" : "light").png"))
        window.attachedSheet.map { window.endSheet($0) }
        window.orderOut(nil)
    }
}

@MainActor private func buttons(in view: NSView) -> [NSButton] {
    [view as? NSButton].compactMap { $0 } + view.subviews.flatMap { buttons(in: $0) }
}

@MainActor private func demo() throws -> AccountStore {
    let store = AccountStore(demo: true, root: FileManager.default.temporaryDirectory.appendingPathComponent("sa-chips-\(UUID().uuidString.prefix(8))"))
    store.island.installed[.claude] = true
    let rows: [[String: Any]] = [["pid": 961, "id": "s-idle", "status": "idle", "agent": "claude", "hosted": "sa-app-1"],
                                 ["pid": 962, "id": "s-plain", "status": "idle", "agent": "claude"],
                                 ["pid": 963, "id": "s-bypass", "status": "idle", "agent": "claude", "hosted": "sa-app-2"],
                                 ["pid": 964, "id": "s-work", "status": "busy", "agent": "claude", "hosted": "sa-app-3"]]
    for object in rows {
        var object = object
        object["cwd"] = "/Users/you/Code/app"; object["started"] = 1_700_000_000
        var live = try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object))
        live.model = "claude-opus-5-5"; live.effort = "high"; live.mode = live.pid == 963 ? "bypassPermissions" : "acceptEdits"
        live.contextPercent = 41.6
        live.backgroundTasks = (1...2).map { n in LiveSession.BackgroundTask(id: "t\(n)", type: "bash", status: "running", description: nil) }
        store.sessions.live.append(live)
    }
    return store
}

/// The whole transcript header, as the window shows it, for a session with these settings.
@MainActor private func open(_ id: String, in model: SessionStore) throws {
    let detail: [String: Any] = ["session": ["id": id, "agent": "claude", "cwd": "/Users/you/Code/app", "branch": "mac-session-chips",
                                             "title": "Make the settings chips one component", "lastTs": Date().timeIntervalSince1970 - 300],
                                 "messages": [], "truncated": 0, "forks": []]
    model.detail = try JSONDecoder().decode(SessionDetail.self, from: JSONSerialization.data(withJSONObject: detail))
    model.selectedID = id
}

/// The header's row as SessionViewer lays it out.
private struct HeaderRow: View {
    let model: SessionStore
    let live: LiveSession
    var body: some View {
        ChipFlow {
            SettingsChip(model: model, live: live)
            ChangesChip(model: model, live: live)
            RunChip(model: model)
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A menu can't be opened offscreen, so this draws the items AppKit was given (NSHostingMenu builds them as a Menu does):
/// their titles, checks, separators and colours, in a menu's shape.
@available(macOS 14.4, *)
private struct MenuItemsPicture: View {
    let items: [NSMenuItem]
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                if item.isSeparatorItem {
                    Divider().padding(.vertical, 5).padding(.horizontal, 10)
                } else {
                    let color = item.attributedTitle?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).opacity(item.state == .on ? 1 : 0)
                        Text(item.title).foregroundStyle(color.map { Color(nsColor: $0) } ?? Color.primary)
                    }
                    .font(.system(size: 13)).padding(.horizontal, 10).frame(height: 22, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 5).frame(width: 220, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.line))
        .padding(20)
    }
}

private struct RaiseDialog: View {
    @State private var asking: PermissionMode? = .bypassPermissions
    var body: some View {
        Color.clear.raiseConfirmation($asking, agent: .claude) { _ in }
    }
}

@MainActor @Test(.enabled(if: shots != nil), .timeLimit(.minutes(5))) func sessionChipShots() async throws {
    let store = try demo()
    let model = store.sessions
    let idle = model.live[0], plain = model.live[1], bypass = model.live[2], working = model.live[3]
    for width in [480.0, 640.0] {
        try open("s-bypass", in: model)
        try await shoot(SessionViewer(model: model), "header-\(Int(width))-bypass", size: CGSize(width: width, height: 200))
    }
    let row = CGSize(width: 640, height: 64)
    try await shoot(HeaderRow(model: model, live: idle), "chips-1-idle", size: row)
    #expect(model.desk.settings.begin(WireBuilders.key(idle), SettingsChange(model: "sonnet")))
    try await shoot(HeaderRow(model: model, live: idle), "chips-2-changing", size: row)
    model.desk.settings.end(WireBuilders.key(idle), nextTurn: nil)
    try await shoot(HeaderRow(model: model, live: working), "chips-3-working", size: row)
    // Side A's own tmux, on a socket of the test's own, so Continue in Side A is offered.
    let fixture = try HostedFixture()
    store.hosted = HostedSessions(root: fixture.root, environment: fixture.environment, bridge: fixture.bridge)
    await store.hosted.install()
    defer { fixture.stop() }
    try await shoot(HeaderRow(model: model, live: plain), "chips-4-not-hosted", size: row)
    try await shoot(HeaderRow(model: model, live: bypass), "chips-5-bypass", size: row)

    if #available(macOS 14.4, *) {
        let menu = NSHostingMenu(rootView: ModeItems(modes: SessionOptions.modes(.claude, current: .acceptEdits), selection: .acceptEdits) { _ in })
        menu.update()
        let items = menu.items
        let listing = menu.items.map { "\($0.isSeparatorItem ? "—" : $0.title) hidden=\($0.isHidden) state=\($0.state.rawValue)" }
        try listing.joined(separator: "\n").write(to: try #require(shots).appendingPathComponent("\(prefix)mode-menu-items.txt"), atomically: true, encoding: .utf8)
        try await shoot(MenuItemsPicture(items: items), "mode-menu-items", size: CGSize(width: 260, height: 200))
    }
    try await shoot(RaiseDialog(), "raise-dialog", size: CGSize(width: 420, height: 200), dialog: true)

    // The sheet takes the folder it was opened on once, so each appearance gets it again.
    try await shoot(NewSessionSheet(model: model), "new-session", size: CGSize(width: 600, height: 260)) { model.desk.startFolder = "/Users/you/Code/app" }
    let handoff = Handoff(goal: "Make the settings chips one component", branch: "mac-session-chips", failed: "", next: "Render both themes",
                          lastMessages: "**You:** chips\n\n**Claude:** on it", cwd: "/Users/you/Code/app", project: "app", model: "claude-opus-5-5")
    try await shoot(RestartSheet(model: model, session: idle, draft: handoff), "restart", size: CGSize(width: 520, height: 400))
    let projects = [RemoteProject(path: "/Users/you/Code/app", name: "app", gitRoot: "/Users/you/Code/app", branch: "main")]
    let options = [AgentOptions(agent: .claude, installed: true, models: RemoteOptions.claudeModels(used: [])),
                   AgentOptions(agent: .codex, installed: true, models: [ModelOption(id: "gpt-5.5-codex", title: "GPT-5.5 Codex", agent: .codex,
                                                                                    efforts: [.low, .medium, .high], defaultEffort: .medium)])]
    try await shoot(StartThereSheet(model: model, computerID: "", offered: (projects, options)), "start-there", size: CGSize(width: 600, height: 260))
}

import AppKit
import Foundation
@testable import SideA
import SideACore
import SideAProtocol
import SwiftUI
import Testing

/// Pictures of every Mac surface that draws an agent's mark, light and dark, and of each mark enlarged at the smallest
/// size it is drawn: `SIDEA_MARK_SHOTS=~/scratch/shots swift test --filter agentMarkShots`. Skipped otherwise.
/// Offscreen windows only.
private let shots = ProcessInfo.processInfo.environment["SIDEA_MARK_SHOTS"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
private let prefix = "mark3-mac-"

/// Draws `view` in an offscreen window in each appearance and writes it at 2x, as a Retina display shows it.
@MainActor private func shoot(_ view: some View, _ name: String, size: CGSize, background: Color = Color(nsColor: .windowBackgroundColor),
                              before: () -> Void = {}) async throws {
    guard let shots else { return }
    for dark in [false, true] {
        before()
        let host = try await drawn(view.frame(width: size.width, height: size.height).background(background), size: size, dark: dark)
        try write(bitmap(host), to: shots.appendingPathComponent("\(prefix)\(name)-\(dark ? "dark" : "light").png"))
        host.window?.orderOut(nil)
    }
}

@MainActor private func drawn(_ view: some View, size: CGSize, dark: Bool) async throws -> NSView {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
    window.orderFrontRegardless()
    // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- a screenshot, not an assertion: AppKit gives no signal that the window has drawn
    try await Task.sleep(for: .milliseconds(900))
    host.layoutSubtreeIfNeeded()
    return host
}

/// The view's pixels at `scale` (2x as a Retina display shows it, 1x as a plain one does), in sRGB so a colour picker
/// reads the publishers' values.
@MainActor private func bitmap(_ view: NSView, scale: CGFloat = 2) throws -> NSBitmapImageRep {
    let size = view.bounds.size
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8,
                                            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    rep.size = size
    view.cacheDisplay(in: view.bounds, to: rep)
    return try #require(rep.converting(to: .sRGB, renderingIntent: .default))
}

private func write(_ rep: NSBitmapImageRep, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #require(rep.representation(using: .png, properties: [:])).write(to: url)
}

/// `view` drawn at its real size on a Retina display (or a 1x one), then each pixel blown up `factor` times with no
/// smoothing, so the mark's edges, its clear space and its colour can be checked pixel by pixel.
@MainActor private func crop(_ view: some View, _ name: String, size: CGSize, factor: Int = 8, scale: CGFloat = 2) async throws {
    guard let shots else { return }
    for dark in [false, true] {
        let host = try await drawn(view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)), size: size, dark: dark)
        let small = try bitmap(host, scale: scale)
        host.window?.orderOut(nil)
        let big = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: small.pixelsWide * factor, pixelsHigh: small.pixelsHigh * factor,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: big))
        context.imageInterpolation = .none
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        small.draw(in: CGRect(x: 0, y: 0, width: big.pixelsWide, height: big.pixelsHigh), from: .zero, operation: .copy, fraction: 1,
                   respectFlipped: false, hints: [.interpolation: NSImageInterpolation.none.rawValue])
        NSGraphicsContext.restoreGraphicsState()
        try write(try #require(big.converting(to: .sRGB, renderingIntent: .default)),
                  to: shots.appendingPathComponent("\(prefix)crop-\(name)\(scale == 1 ? "-at-1x" : "")-\(factor)x-\(dark ? "dark" : "light").png"))
    }
}

private let now = Date().timeIntervalSince1970

/// A demo store with Claude and Codex sessions in every state a row shows.
/// Titles long enough to be cut short in a 300 pt list, for the rows whose mark follows the title.
private let long = (claude: "Fix the flaky upload test that fails on every third run in CI", codex: "Add the export endpoint with paging, filters and CSV")

@MainActor private func liveStore(longTitles: Bool = false) throws -> AccountStore {
    let store = AccountStore(demo: true, root: FileManager.default.temporaryDirectory.appendingPathComponent("sa-marks-\(UUID().uuidString.prefix(8))"))
    store.island.installed[.claude] = true
    let rows: [[String: Any]] = [
        ["pid": 971, "id": "m-claude-work", "title": longTitles ? long.claude : "Polish the island transitions", "status": "busy", "agent": "claude",
         "activity": "Editing IslandView.swift"],
        ["pid": 972, "id": "m-codex-work", "title": longTitles ? long.codex : "Add the export endpoint", "status": "busy", "agent": "codex", "activity": "Running npm test"],
        ["pid": 973, "id": "m-codex-wait", "title": longTitles ? "Migrate the billing tables to the new ledger schema" : "Migrate the billing tables",
         "status": "waiting", "waitingFor": "approval to run psql", "agent": "codex"],
        ["pid": 974, "id": "m-claude-wait", "title": longTitles ? "Fix the flaky upload test before the release goes out" : "Fix the flaky upload test",
         "status": "waiting", "waitingFor": "your answer", "agent": "claude"],
        ["pid": 975, "id": "m-codex-idle", "title": "Review the onboarding copy", "status": "idle", "agent": "codex"],
    ]
    for var object in rows {
        object["cwd"] = "/Users/you/Code/app"; object["started"] = now - 900; object["since"] = now - 60
        store.sessions.live.append(try JSONDecoder().decode(LiveSession.self, from: JSONSerialization.data(withJSONObject: object)))
    }
    return store
}

private func info(_ id: String, agent: String, title: String, project: String = "/Users/you/Code/app", snippet: String? = nil) throws -> SessionInfo {
    var object: [String: Any] = ["id": id, "agent": agent, "cwd": project, "title": title, "firstTs": now - 7200, "lastTs": now - 3600]
    if let snippet { object["snippets"] = [["uuid": "u-\(id)", "role": "assistant", "ts": now - 3600, "text": snippet]] }
    return try JSONDecoder().decode(SessionInfo.self, from: JSONSerialization.data(withJSONObject: object))
}

/// The transcript of a session of `agent`, so the window draws the header over each of its turns.
@MainActor private func open(_ agent: String, in model: SessionStore) throws {
    let words = agent == "codex" ? "Streaming the rows now: the endpoint writes each page as it reads it." : "The flaky test waited on a timer; it now waits for the upload to finish."
    let detail: [String: Any] = [
        "session": ["id": "t-\(agent)", "agent": agent, "cwd": "/Users/you/Code/app", "title": "Agent marks", "lastTs": now - 300],
        "messages": [["role": "user", "text": "Make it reliable", "tools": [], "uuid": "u1", "ts": now - 400, "inherited": false],
                     ["role": "assistant", "text": words, "tools": [], "uuid": "a1", "ts": now - 390, "inherited": false]],
        "truncated": 0, "forks": []]
    model.detail = try JSONDecoder().decode(SessionDetail.self, from: JSONSerialization.data(withJSONObject: detail)).prepared()
    model.selectedID = "t-\(agent)"
}

private func request(_ agent: IslandAgent) -> Island.Pending {
    Island.Pending(connection: nil, request: IslandRequest(agent: agent, cwd: "/Users/you/Code/web-app", tool: "Bash", action: .command("npm run test -- --watch=false"),
                                                           reason: "Run the test suite"),
                   title: agent == .claude ? "Fix the flaky login test" : "Add the export endpoint", account: "Work", handBackAt: nil)
}

@MainActor private func island(pending: [IslandAgent] = [], ready: [IslandAgent] = [], expanded: Bool = false, notch: Bool = true) -> Island {
    let island = AccountStore.forTest().island
    island.layout.notch = notch ? CGSize(width: 185, height: 32) : nil
    island.pending = pending.map(request)
    island.ready = ready.map { agent in
        Island.Ready(finish: IslandFinish(agent: agent, sessionID: "s-\(agent.rawValue)", cwd: "/Users/you/Code/api", pid: nil, summary: "All 214 tests pass"),
                     title: agent == .claude ? "Fix the flaky login test" : "Add the export endpoint")
    }
    island.expanded = expanded
    return island
}

/// A menu can't be opened offscreen, so this draws the items AppKit was given, with their images, in a menu's shape;
/// `highlighted` draws one under the pointer as AppKit does, on the accent colour with white words.
@available(macOS 14.4, *)
private struct MenuItemsPicture: View {
    let items: [NSMenuItem]
    var highlighted: Int?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(spacing: 6) {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).opacity(item.state == .on ? 1 : 0)
                    if let image = item.image { Image(nsImage: image) }
                    Text(item.title)
                }
                .font(.system(size: 13)).padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 22, maxHeight: 22, alignment: .leading)
                .foregroundStyle(index == highlighted ? Color.white : Color.primary)
                .background(index == highlighted ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .padding(.horizontal, 5)
            }
        }
        .padding(.vertical, 5).frame(width: 200, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.line))
        .padding(20)
    }
}

/// Old symbol beside new mark, at each size the Mac draws an agent, with a hairline at the text's baseline.
private struct Calibration: View {
    let sizes: [CGFloat] = [10, 10.5, 11, 12, 13, 14, 17]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(sizes, id: \.self) { size in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("\(size, specifier: "%.1f")").font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary).frame(width: 30, alignment: .leading)
                    Image(systemName: "asterisk").font(.system(size: size, weight: .bold)).foregroundStyle(.secondary)
                    AgentMark(.claude).font(.system(size: size, weight: .bold))
                    Text("Claude").font(.system(size: size))
                    Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: size, weight: .bold)).foregroundStyle(.secondary)
                    AgentMark(.codex).font(.system(size: size, weight: .bold))
                    Text("Codex Hxg").font(.system(size: size))
                }
                .background(alignment: .bottom) { Rectangle().fill(.red.opacity(0.4)).frame(height: 0.5) }
            }
        }
        .padding(12)
    }
}

/// Each Mac site's mark at 1x, beside the words it goes with, with the 7.5 pt search mark it replaced for comparison: a
/// plain display has one pixel per point, so a mark too small to stay crisp shows here first.
private struct OneX: View {
    let sites: [(String, Font, Image.Scale)] = [("title", .body, .medium), ("menu bar", .system(size: 11, weight: .medium), .medium),
                                                ("chip", .system(size: 10.5), .medium), ("island", .system(size: 12, weight: .bold), .medium),
                                                ("was search", .subheadline, .small)]
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(sites, id: \.0) { name, font, scale in
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(name).font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
                    AgentMark(.claude).font(font).imageScale(scale)
                    AgentMark(.codex).font(font).imageScale(scale)
                    Text("Add the export endpoint").font(font)
                }
            }
        }
        .padding(8)
    }
}

/// A list's selection filled with the accent colour, as a focused sidebar draws it (an offscreen window is never key, so
/// the fill and the prominence it sets are given here): the words turn white, the Blossom takes OpenAI's white file and
/// the spark keeps its Clay. The rows beside it are the same marks unselected and on the app's own selection wash.
private struct Selections: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            column(fill: .clear, words: .primary, prominence: .standard)
            column(fill: Ink.selected, words: .primary, prominence: .standard)
            column(fill: .accentColor, words: .white, prominence: .increased)
        }
        .padding(10)
    }

    private func column(fill: Color, words: Color, prominence: BackgroundProminence) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach([AgentProvider.claude, .codex], id: \.self) { agent in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    AgentMark(agent)
                    Text(agent.title)
                }
                .font(.body).foregroundStyle(words)
                .padding(.horizontal, 8).frame(width: 110, height: 26, alignment: .leading)
                .background(fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .environment(\.backgroundProminence, prominence)
            }
        }
    }
}

@MainActor @Observable private final class Flip { var on = false }

private struct Flipping<Content: View>: View {
    let flip: Flip
    @ViewBuilder let content: (Bool) -> Content
    var body: some View { content(flip.on) }
}

/// A swap as it plays: the view, `change` made, and a frame every 15 ms or so for 300 ms, side by side with the time each
/// was taken, at 2x. Frames come from the running window, so they show what the animation draws, not a model of it.
@MainActor private func filmstrip(_ view: some View, _ name: String, size: CGSize, background: Color, dark: Bool = false,
                                  change: () -> Void) async throws {
    guard let shots else { return }
    let host = try await drawn(view.frame(width: size.width, height: size.height).background(background), size: size, dark: dark)
    var frames = [(0.0, try bitmap(host))]
    let start = Date()
    change()
    while Date().timeIntervalSince(start) < 0.3 {
        // swiftlint:disable:next sleep_as_sync_in_tests sleep_literal_in_tests -- frames of an animation as it runs, not an assertion
        try await Task.sleep(for: .milliseconds(15))
        frames.append((Date().timeIntervalSince(start), try bitmap(host)))
    }
    host.window?.orderOut(nil)
    let label: CGFloat = 16
    let strip = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2) * frames.count, pixelsHigh: Int((size.height + label) * 2),
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                              bytesPerRow: 0, bitsPerPixel: 0))
    let context = try #require(NSGraphicsContext(bitmapImageRep: strip))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    NSColor.white.setFill()
    CGRect(x: 0, y: 0, width: strip.pixelsWide, height: strip.pixelsHigh).fill()
    for (index, (time, frame)) in frames.enumerated() {
        let x = CGFloat(index) * size.width * 2
        frame.draw(in: CGRect(x: x, y: 0, width: size.width * 2, height: size.height * 2))
        let words = index == 0 ? "before" : "\(Int((time * 1000).rounded())) ms"
        (words as NSString).draw(at: CGPoint(x: x + 6, y: size.height * 2 + 4), withAttributes: [.font: NSFont.systemFont(ofSize: 20), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    try write(try #require(strip.converting(to: .sRGB, renderingIntent: .default)),
              to: shots.appendingPathComponent("\(prefix)swap-\(name)-frames.png"))
}

/// Each place the Mac draws a mark, as that place sizes it, measured so the smallest can be cropped and checked.
@MainActor private let sites: [(String, AnyView)] = [
    ("island-compact", AnyView(AgentMark(.claude).font(.system(size: 14, weight: .bold)))),
    ("island-card", AnyView(AgentMark(.claude).font(.system(size: 12, weight: .bold)))),
    ("island-ready", AnyView(AgentMark(.claude).font(.system(size: 13, weight: .bold)))),
    ("transcript-header", AnyView(AgentMark(.claude).font(.system(size: 14, weight: .semibold)))),
    ("title-mark (session list, History, search)", AnyView(TitleMark(.codex))),
    ("chip", AnyView(AgentMark(.claude).font(.system(size: 10.5)))),
    ("menu-bar", AnyView(AgentMark(.claude).font(.system(size: 11, weight: .medium)))),
]

@MainActor @Test(.enabled(if: shots != nil), .timeLimit(.minutes(15))) func agentMarkShots() async throws {
    let shots = try #require(shots)
    try await shoot(Calibration(), "calibration", size: CGSize(width: 360, height: 210))

    var sizes: [String] = []
    for (name, view) in sites {
        let size = NSHostingView(rootView: view).fittingSize
        sizes.append("\(name): frame \(size.width)x\(size.height) pt")
    }
    try sizes.joined(separator: "\n").write(to: shots.appendingPathComponent("\(prefix)sizes.txt"), atomically: true, encoding: .utf8)

    // The island draws on black whatever the Mac's appearance; both are taken to show it doesn't change.
    let desk = Color(white: 0.5)
    try await shoot(IslandRoot(island: island(pending: [.claude]), settled: true), "island-compact-claude", size: CGSize(width: 420, height: 60), background: desk)
    try await shoot(IslandRoot(island: island(pending: [.codex]), settled: true), "island-compact-codex", size: CGSize(width: 420, height: 60), background: desk)
    try await shoot(IslandRoot(island: island(ready: [.codex]), settled: true), "island-compact-done", size: CGSize(width: 420, height: 60), background: desk)
    try await shoot(IslandRoot(island: island(pending: [.claude], notch: false), settled: true), "island-compact-claude-no-notch", size: CGSize(width: 420, height: 70), background: desk)
    try await shoot(IslandRoot(island: island(pending: [.claude], expanded: true), settled: true), "island-card-claude", size: CGSize(width: 560, height: 330), background: desk)
    try await shoot(IslandRoot(island: island(pending: [.codex], expanded: true), settled: true), "island-card-codex", size: CGSize(width: 560, height: 330), background: desk)
    try await shoot(IslandRoot(island: island(ready: [.claude, .codex], expanded: true), settled: true), "island-ready", size: CGSize(width: 560, height: 220), background: desk)

    let store = try liveStore()
    let model = store.sessions
    try await shoot(SessionList(model: model), "session-list", size: CGSize(width: 300, height: 460))
    let history = (claude: try info("h-claude", agent: "claude", title: "Fix the flaky upload test"),
                   codex: try info("h-codex", agent: "codex", title: "Add the export endpoint"))
    let found = (codex: try info("r-codex", agent: "codex", title: "Add the export endpoint", snippet: "Streaming the rows now"),
                 claude: try info("r-claude", agent: "claude", title: "Fix the flaky upload test", snippet: "It now waits for the upload"))
    let child = try info("h-child", agent: "codex", title: "Hand the export to Codex")
    try await shoot(VStack(spacing: 0) {
        SessionRow(model: model, session: history.claude, depth: 0)
        SessionRow(model: model, session: history.codex, depth: 0)
        SessionRow(model: model, session: child, depth: 1)
        SearchResultRow(model: model, session: found.codex)
        SearchResultRow(model: model, session: found.claude)
    }.padding(8), "history-and-search-rows", size: CGSize(width: 300, height: 280))
    // Selected as the app selects: History's picked row and search's open one take the accent wash.
    try await shoot(VStack(spacing: 0) {
        SessionRow(model: model, session: history.claude, depth: 0)
        SessionRow(model: model, session: history.codex, depth: 0)
        SearchResultRow(model: model, session: found.codex)
        SearchResultRow(model: model, session: found.claude)
    }.padding(8), "rows-selected", size: CGSize(width: 300, height: 250)) {
        model.desk.picked = ["h-codex"]
        model.selectedID = "r-claude"
    }
    model.desk.picked = []
    // Titles too long for the row: each is cut short and its mark stays right after the ellipsis, on the same line.
    let longModel = try liveStore(longTitles: true).sessions
    let longHistory = (claude: try info("h-claude-long", agent: "claude", title: long.claude), codex: try info("h-codex-long", agent: "codex", title: long.codex))
    let longFound = (claude: try info("r-claude-long", agent: "claude", title: long.claude, snippet: "It now waits for the upload"),
                     codex: try info("r-codex-long", agent: "codex", title: long.codex, snippet: "Streaming the rows now"))
    let longChild = try info("h-child-long", agent: "codex", title: "Hand the export endpoint to Codex and keep the paging tests")
    try await shoot(HStack(alignment: .top, spacing: 0) {
        SessionList(model: longModel).frame(width: 300)
        Divider()
        VStack(spacing: 0) {
            SessionRow(model: longModel, session: longHistory.claude, depth: 0)
            SessionRow(model: longModel, session: longHistory.codex, depth: 0)
            SessionRow(model: longModel, session: longChild, depth: 1)
            SearchResultRow(model: longModel, session: longFound.claude)
            SearchResultRow(model: longModel, session: longFound.codex)
        }
        .padding(8).frame(width: 300)
    }, "rows-truncated", size: CGSize(width: 601, height: 460))
    try await shoot(Selections(), "selection-fills", size: CGSize(width: 380, height: 80))
    try await crop(OneX(), "sites", size: CGSize(width: 300, height: 120), factor: 4, scale: 1)
    for agent in ["claude", "codex"] {
        try open(agent, in: model)
        try await shoot(SessionViewer(model: model), "transcript-\(agent)", size: CGSize(width: 560, height: 300))
    }

    try await shoot(NewSessionSheet(model: model), "new-session", size: CGSize(width: 600, height: 260)) { model.desk.startFolder = "/Users/you/Code/app" }
    try await shoot(VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 6) { OptionChip(symbol: nil, text: "Claude", agents: [.claude]); OptionChip(symbol: nil, text: "Codex", agents: [.codex]) }
        OptionChip(symbol: nil, text: "Claude + Codex", agents: [.claude, .codex])
    }.padding(16), "agent-chips", size: CGSize(width: 300, height: 100))
    let projects = [RemoteProject(path: "/Users/you/Code/app", name: "app", gitRoot: "/Users/you/Code/app", branch: "main")]
    let options = [AgentOptions(agent: .claude, installed: true, models: RemoteOptions.claudeModels(used: [])),
                   AgentOptions(agent: .codex, installed: true, models: [ModelOption(id: "gpt-5.5-codex", title: "GPT-5.5 Codex", agent: .codex,
                                                                                    efforts: [.low, .medium, .high], defaultEffort: .medium)])]
    try await shoot(StartThereSheet(model: model, computerID: "", offered: (projects, options)), "start-there", size: CGSize(width: 600, height: 260))
    if #available(macOS 14.4, *) {
        let menu = NSHostingMenu(rootView: ChoiceItems(choices: [AgentProvider.claude, .codex], selected: .claude, title: NewSessionSheet.name) { _ in })
        menu.update()
        #expect(menu.items.count == 2 && menu.items.allSatisfy { $0.image == nil }, "agents are named in words in a menu")
        try await shoot(MenuItemsPicture(items: menu.items), "agent-menu", size: CGSize(width: 240, height: 100))
        try await shoot(HStack { MenuItemsPicture(items: menu.items, highlighted: 0); MenuItemsPicture(items: menu.items, highlighted: 1) },
                        "agent-menu-highlighted", size: CGSize(width: 480, height: 100))
    }

    // Two swaps as they play: the island's strip handed from a Claude request to a Codex one, and an agent chip changed.
    let strip = island(pending: [.claude])
    try await filmstrip(IslandRoot(island: strip, settled: true), "island-strip", size: CGSize(width: 420, height: 60), background: desk) {
        strip.pending = [request(.codex)]
    }
    let flip = Flip()
    try await filmstrip(Flipping(flip: flip) { codex in
        OptionChip(symbol: nil, text: codex ? "Codex" : "Claude", agents: [codex ? .codex : .claude]).padding(8)
    }, "agent-chip", size: CGSize(width: 110, height: 40), background: Color(nsColor: .windowBackgroundColor)) { flip.on = true }

    try await shoot(MenuPlayer(store: store, updates: Updates()), "menu-bar-accounts", size: CGSize(width: 340, height: 560))

    // Each mark at the smallest size the Mac draws it, with the words beside it, enlarged pixel for pixel: both are
    // smallest in the agent chip now that no row draws one in its grey metadata line.
    try await crop(OptionChip(symbol: nil, text: "Claude", agents: [.claude]).padding(4), "claude-chip", size: CGSize(width: 100, height: 32))
    try await crop(OptionChip(symbol: nil, text: "Codex", agents: [.codex]).padding(4), "codex-chip", size: CGSize(width: 100, height: 32))
}

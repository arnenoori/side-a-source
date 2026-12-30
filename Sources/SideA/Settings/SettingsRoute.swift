import Foundation
import SwiftUI
import SideACore
import SideAProtocol

/// A row Settings can land on, from search, a row in another pane, or a link from the menu bar. Every setting has one
/// home: the row's pane, `tab`.
enum SettingsRow: Hashable {
    case addAccount, accountList, otherMacs, account(String)
    case builtInProviders(AgentProvider), antigravityProvider, addProvider
    case autopilot, moveAt, followFable, answerRecommended, continueStopped, upNext, yourDay
    case poolMode, testPool, poolShare
    case totals, thisWeek, paidUsage, tokensPerDay, whenYouWork
    case hostTerminal, mcpAccess, searchIndex, storage
    case tools, switchInTerminal, liveLimits, limitHook, terminalMessages, claudeSetup
    case island, claudeRequests, codexRequests, antigravityRequests, madMax, sessionsFinish, automatedRuns, clearFinished, islandEvents, islandWaiting, showOn,
         islandShortcuts, islandSample
    case sessionNeedsYou, weeklyAlert, soundEffects, volume
    case remote, pairIPhone, screenShare, screenControl, openAIKey, calls, wifi, reachAnywhere, remoteDiagnostics
    case linkComputer, acceptSessions, includeEnv, standby
    case openAtLogin, menuBarOnly, player, appIcon, keepAwake, lidClosed, onBattery, sync, updates, privacy

    /// Every row but the per-account ones.
    static let all: [SettingsRow] = [
        .addAccount, .accountList, .otherMacs,
        .builtInProviders(.claude), .builtInProviders(.codex), .antigravityProvider, .addProvider,
        .autopilot, .moveAt, .followFable, .answerRecommended, .continueStopped, .upNext, .yourDay,
        .poolMode, .testPool, .poolShare,
        .totals, .thisWeek, .paidUsage, .tokensPerDay, .whenYouWork,
        .hostTerminal, .mcpAccess, .searchIndex, .storage,
        .tools, .switchInTerminal, .liveLimits, .limitHook, .terminalMessages, .claudeSetup,
        .island, .claudeRequests, .codexRequests, .antigravityRequests, .madMax, .sessionsFinish, .automatedRuns, .clearFinished, .islandEvents, .islandWaiting, .showOn,
        .islandShortcuts, .islandSample,
        .sessionNeedsYou, .weeklyAlert, .soundEffects, .volume,
        .remote, .pairIPhone, .screenShare, .screenControl, .openAIKey, .calls, .wifi, .reachAnywhere, .remoteDiagnostics,
        .linkComputer, .acceptSessions, .includeEnv, .standby,
        .openAtLogin, .menuBarOnly, .player, .appIcon, .keepAwake, .lidClosed, .onBattery, .sync, .updates, .privacy,
    ]

    static func answers(_ agent: IslandAgent) -> SettingsRow {
        switch agent {
        case .claude: .claudeRequests
        case .codex: .codexRequests
        case .antigravity: .antigravityRequests
        }
    }

    /// Settings shown as a second control in another pane, bound to the same setting, because that pane needs it at hand.
    /// Search and links still go to the row's home, `tab`.
    static let mirrors: [SettingsRow: Set<SettingsTab>] = [
        .switchInTerminal: [.autopilot], .terminalMessages: [.autopilot, .iphone],
        .claudeRequests: [.notch, .iphone], .codexRequests: [.notch, .iphone], .antigravityRequests: [.notch],
        .keepAwake: [.iphone], .remote: [.computers],
    ]

    var tab: SettingsTab {
        switch self {
        case .addAccount, .accountList, .otherMacs, .account: .accounts
        case .builtInProviders, .antigravityProvider, .addProvider, .claudeRequests, .codexRequests, .antigravityRequests: .providers
        case .autopilot, .moveAt, .followFable, .answerRecommended, .continueStopped, .upNext, .yourDay: .autopilot
        case .poolMode, .testPool, .poolShare: .pool
        case .totals, .thisWeek, .paidUsage, .tokensPerDay, .whenYouWork: .usage
        case .hostTerminal, .mcpAccess, .searchIndex, .storage: .sessions
        case .tools, .switchInTerminal, .liveLimits, .limitHook, .terminalMessages, .claudeSetup: .terminal
        case .island, .madMax, .sessionsFinish, .automatedRuns, .clearFinished, .islandEvents, .islandWaiting, .showOn,
             .islandShortcuts, .islandSample: .notch
        case .sessionNeedsYou, .weeklyAlert, .soundEffects, .volume: .notifications
        case .remote, .pairIPhone, .screenShare, .screenControl, .openAIKey, .calls, .wifi, .reachAnywhere, .remoteDiagnostics: .iphone
        case .linkComputer, .acceptSessions, .includeEnv, .standby: .computers
        case .openAtLogin, .menuBarOnly, .player, .appIcon, .keepAwake, .lidClosed, .onBattery, .sync, .updates, .privacy: .general
        }
    }
}

/// Where a link into Settings lands. The pane is `AccountStore.settingsTab`; this keeps the row until that pane has
/// scrolled to it, then marks the row for a moment.
@MainActor @Observable final class SettingsRoute {
    /// The row asked for, until its pane takes it.
    private(set) var target: SettingsRow?
    /// Counts the requests, so asking again for the row already asked for still scrolls to it.
    private(set) var requests = 0
    private(set) var previewing = false
    private(set) var marked: SettingsRow?
    @ObservationIgnored var markFor: Duration = .seconds(1.6)
    @ObservationIgnored private var unmark: Task<Void, Never>?

    func request(_ row: SettingsRow, preview: Bool = false) {
        previewing = preview
        target = row
        requests += 1
    }

    /// A whole pane was asked for, so a search still typed in Settings makes way for it.
    func requestPane() {
        previewing = false
        target = nil
        requests += 1
    }

    /// The row asked for, when it is one of `tab`'s, which that pane now scrolls to.
    func take(for tab: SettingsTab) -> SettingsRow? {
        guard let target, target.tab == tab else { return nil }
        self.target = nil
        return target
    }

    /// Marks a row and lets the mark go after `markFor`; with Reduce Motion it goes at once instead of fading.
    func mark(_ row: SettingsRow, fades: Bool) {
        unmark?.cancel()
        marked = row
        unmark = Task { [weak self, markFor] in
            try? await Task.sleep(for: markFor)
            guard !Task.isCancelled else { return }
            withAnimation(fades ? .easeOut(duration: 0.35) : nil) { self?.marked = nil }
        }
    }

    /// One per store, without a property on it: `AccountStore`'s length is pinned by the lint baseline.
    private static let routes = NSMapTable<AccountStore, SettingsRoute>.weakToStrongObjects()

    static func of(_ store: AccountStore) -> SettingsRoute {
        if let route = routes.object(forKey: store) { return route }
        let route = SettingsRoute()
        routes.setObject(route, forKey: store)
        return route
    }
}

extension AccountStore {
    var settingsRoute: SettingsRoute { SettingsRoute.of(self) }

    /// Opens Settings on `row`'s pane, scrolled to the row and marking it.
    func openSettings(at row: SettingsRow) {
        settingsTab = row.tab
        settingsRoute.request(row)
        openSettings()
    }

    func openSettings(on tab: SettingsTab) {
        settingsTab = tab
        settingsRoute.requestPane()
        openSettings()
    }
}

/// Which pane drew each row. Only the tests set one, to check that every setting has exactly one home.
@MainActor final class SettingsRowRecorder {
    private(set) var seen: [SettingsRow: Set<SettingsTab>] = [:]
    private(set) var mirrored: [SettingsRow: Set<SettingsTab>] = [:]
    func saw(_ row: SettingsRow, in pane: SettingsTab) { seen[row, default: []].insert(pane) }
    func sawMirror(_ row: SettingsRow, in pane: SettingsTab) { mirrored[row, default: []].insert(pane) }
}

private struct SettingsPaneActiveKey: EnvironmentKey { static let defaultValue = true }

private struct SettingsPaneKey: EnvironmentKey { static let defaultValue: SettingsTab? = nil }
private struct SettingsRowsKey: EnvironmentKey { static let defaultValue: SettingsRowRecorder? = nil }

extension EnvironmentValues {
    var settingsPaneActive: Bool {
        get { self[SettingsPaneActiveKey.self] }
        set { self[SettingsPaneActiveKey.self] = newValue }
    }
    /// The pane a view is drawn in.
    var settingsPane: SettingsTab? {
        get { self[SettingsPaneKey.self] }
        set { self[SettingsPaneKey.self] = newValue }
    }
    var settingsRows: SettingsRowRecorder? {
        get { self[SettingsRowsKey.self] }
        set { self[SettingsRowsKey.self] = newValue }
    }
}

extension View {
    /// Names a row, so search and links can scroll to it and mark it.
    func settingsRow(_ row: SettingsRow) -> some View { modifier(SettingsRowMark(row: row)) }

    /// Names a second control for a row whose home is another pane (`SettingsRow.mirrors`).
    func settingsMirror(_ row: SettingsRow) -> some View { modifier(SettingsMirrorMark(row: row)) }

    /// A control shared by its home and a mirror: names it as one or the other.
    func settingsRow(_ row: SettingsRow, mirror: Bool) -> some View { modifier(SettingsPlaceMark(row: row, mirror: mirror)) }
}

private struct SettingsPlaceMark: ViewModifier {
    let row: SettingsRow
    let mirror: Bool

    func body(content: Content) -> some View {
        if mirror { content.modifier(SettingsMirrorMark(row: row)) } else { content.modifier(SettingsRowMark(row: row)) }
    }
}

private struct SettingsMirrorMark: ViewModifier {
    let row: SettingsRow
    @Environment(\.settingsPane) private var pane
    @Environment(\.settingsRows) private var recorder

    func body(content: Content) -> some View {
        content.onAppear { if let pane { recorder?.sawMirror(row, in: pane) } }
    }
}

private struct SettingsRowMark: ViewModifier {
    let row: SettingsRow
    @Environment(SettingsRoute.self) private var route: SettingsRoute?
    @Environment(\.settingsPane) private var pane
    @Environment(\.settingsRows) private var recorder

    func body(content: Content) -> some View {
        content
            .id(row)
            // A grouped form isn't a list, so the mark is the row's own background, reaching out to the row's edges.
            .background {
                if route?.marked == row {
                    RoundedRectangle(cornerRadius: 7).fill(Color.accentColor.opacity(0.2))
                        .padding(.horizontal, -8).padding(.vertical, -5)
                        .accessibilityHidden(true)
                }
            }
            .onAppear { if let pane { recorder?.saw(row, in: pane) } }
    }
}

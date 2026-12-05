import AppKit
@testable import SideA
import SideACore
import SideAProtocol
import SideARemoteKit
import SwiftUI
import Testing

@Test func savedPanesFromBeforeTheSidebarOpenTheirNewHome() {
    let before: [String: SettingsTab] = ["accounts": .accounts, "autopilot": .autopilot, "usage": .usage, "notifications": .notifications,
                                         "remote": .iphone, "setup": .terminal, "general": .general]
    for (saved, tab) in before { #expect(SettingsTab(rawValue: saved) == tab, "\(saved)") }
    for tab in SettingsTab.allCases { #expect(SettingsTab(rawValue: tab.rawValue) == tab) }
    #expect(SettingsTab(rawValue: "") == nil)
    #expect(SettingsTab(rawValue: "island") == nil)
}

@Test func everyRowIsInThePaneItNames() {
    #expect(Set(SettingsRow.all).count == SettingsRow.all.count)
    for tab in SettingsTab.allCases { #expect(SettingsRow.all.contains { $0.tab == tab }, "\(tab)") }
    for entry in SettingsEntry.all { #expect(SettingsRow.all.contains(entry.row), "\(entry.title)") }
    #expect(Set(SettingsEntry.all.map(\.title)).count == SettingsEntry.all.count)
}

/// The search entries before the sidebar, by title, and the row each now opens.
@Test func everySearchEntryFromTheTabsStillOpensItsSetting() {
    let before: [String: SettingsRow] = [
        "Add Account": .addAccount, "Sign in again": .accountList, "Accounts on your other Macs": .otherMacs,
        "Autopilot": .autopilot, "Move at": .moveAt, "Follow Fable": .followFable, "Pool mode": .poolMode, "Test Pool": .testPool,
        "Share with my other Macs": .poolShare, "Answer with recommended after 1 minute": .answerRecommended,
        "Continue sessions once a limit lifts": .continueStopped, "Up next": .upNext, "Your day": .yourDay,
        "This week": .thisWeek, "Paid usage": .paidUsage, "Tokens per day": .tokensPerDay, "When you work": .whenYouWork,
        "Dynamic Island": .island, "Claude Code requests": .claudeRequests, "Codex requests": .codexRequests,
        "Sessions that finish": .sessionsFinish, "Include automated runs": .automatedRuns, "Show on": .showOn,
        "Island shortcuts": .islandShortcuts, "A session needs you": .sessionNeedsYou, "An account's week passes": .weeklyAlert,
        "Sound effects": .soundEffects, "Pair an iPhone": .pairIPhone, "Reach this Mac from anywhere": .reachAnywhere,
        "Call sessions from iPhone": .calls, "Switch in Terminal": .switchInTerminal, "Host terminal sessions": .hostTerminal,
        "Live limits from Claude Code": .liveLimits, "React the moment a limit hits": .limitHook,
        "Old conversations and worktrees": .storage, "Claude Code setup": .claudeSetup, "Open at login": .openAtLogin,
        "Show only in the menu bar": .menuBarOnly, "3D player": .player, "App Icon": .appIcon, "Keep awake while agents work": .keepAwake,
        "Sync with your other Macs": .sync, "Updates": .updates, "Search index": .searchIndex, "Privacy": .privacy,
    ]
    #expect(before.count == 45)
    // Headers are in title case now, which search ignores.
    // Renamed ones (Dynamic Island is the Notch switch now) are found by their old name.
    for (title, row) in before {
        let entry = SettingsEntry.all.first { $0.title.lowercased() == title.lowercased() } ?? SettingsEntry.matching(title).first
        #expect(entry?.row == row, "\(title)")
    }
}

@Test func backAndForwardRetraceThePanesVisited() {
    var history = SettingsHistory()
    history.moved(from: .accounts, to: .pool)
    history.moved(from: .pool, to: .notch)
    #expect(history.back(from: .notch) == .pool)
    history.moved(from: .notch, to: .pool)
    #expect(history.canGoForward)
    #expect(history.back(from: .pool) == .accounts)
    history.moved(from: .pool, to: .accounts)
    #expect(history.forward(from: .accounts) == .pool)
    history.moved(from: .accounts, to: .pool)
    history.moved(from: .pool, to: .general)
    #expect(!history.canGoForward)
    #expect(history.back(from: .general) == .pool)
}

@MainActor @Test func badgesCountWhatEachPaneShows() async throws {
    let store = AccountStore.forTest()
    try #require(await eventually { store.dependencies.claude.state != .checking })
    let quiet = store.settingsIssues
    store.config.accounts[1].ready = false
    #expect(store.settingsIssues.count == quiet.count + 1)
    #expect(store.settingsIssues(in: .accounts) == quiet.filter { $0.tab == .accounts }.count + 1)
    for issue in store.settingsIssues { #expect(store.settingsIssues(in: issue.tab) > 0) }
}

/// Settings in a window far off screen, with the store's links wired the way the menu bar's are.
@MainActor private func settingsWindow(_ store: AccountStore, defaults: UserDefaults) -> NSWindow {
    _ = NSApplication.shared
    let controller = NSHostingController(rootView: SettingsView(store: store, updates: Updates()).defaultAppStorage(defaults))
    controller.sceneBridgingOptions = [.toolbars, .title]
    let window = NSWindow(contentViewController: controller)
    window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
    window.orderFrontRegardless()
    return window
}

@MainActor @Test(.timeLimit(.minutes(5))) func everyLinkIntoSettingsLandsOnItsPaneAndRow() async throws {
    let store = AccountStore.forTest()
    let saved = store.settingsTab
    defer { store.settingsTab = saved }
    store.settingsRoute.markFor = .seconds(600)
    let window = settingsWindow(store, defaults: temporaryDefaults())
    defer { window.orderOut(nil) }
    let account = try #require(store.config.accounts.first)
    // The menu bar's links, the iPhone pane's rows that stand for settings elsewhere, then every search entry.
    let links: [SettingsRow] = [.totals, .keepAwake, .autopilot, .account(account.id), .claudeRequests, .terminalMessages,
                                .switchInTerminal, .remote] + SettingsEntry.all.map(\.row)
    for row in links {
        store.openSettings(at: row)
        #expect(store.settingsTab == row.tab, "\(row)")
        let landing = store.landing(for: row)
        #expect(await eventually { store.settingsRoute.marked == landing }, "\(row)")
    }
    // Asking again for the row already marked still lands.
    store.openSettings(at: .updates)
    store.openSettings(at: .updates)
    #expect(await eventually { store.settingsRoute.marked == .updates && store.settingsRoute.target == nil })

    // Add Account from the menu bar opens Accounts and its sheet.
    store.openLibrary()
    #expect(store.settingsTab == .accounts)
    #expect(await eventually { window.attachedSheet != nil && !store.addingAccount })
    window.attachedSheet.map { window.endSheet($0) }
}

/// Typing in the sidebar's search shows the highlighted result's pane beside the results, the arrow keys move both, and
/// Return ends the search on that pane with the setting marked.
@MainActor @Test(.timeLimit(.minutes(2))) func theHighlightedResultIsThePaneShown() async throws {
    let store = AccountStore.forTest()
    let saved = store.settingsTab
    defer { store.settingsTab = saved }
    store.settingsTab = .accounts
    store.settingsRoute.markFor = .seconds(600)
    let window = settingsWindow(store, defaults: temporaryDefaults())
    defer { window.orderOut(nil) }
    func field(in view: NSView) -> NSSearchField? { (view as? NSSearchField) ?? view.subviews.lazy.compactMap(field).first }
    let search = try #require(window.contentView.flatMap(field))
    func key(_ command: Selector) throws {
        _ = try #require(search.delegate as? NSControlTextEditingDelegate).control?(search, textView: NSTextView(), doCommandBy: command)
    }
    search.stringValue = "notch"
    search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
    #expect(await eventually { window.title == SettingsTab.notch.title })
    #expect(store.settingsTab == .accounts)
    // Results took the panes' place without taking the field, and the cursor in it, along.
    #expect(window.contentView.flatMap(field) === search)

    search.stringValue = "caffeinate"
    search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
    #expect(await eventually { window.title == SettingsTab.general.title })
    #expect(store.settingsTab == .accounts)
    #expect(await eventually { store.settingsRoute.marked == .keepAwake }, "\(String(describing: store.settingsRoute.marked))")

    search.stringValue = "sessions"
    search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
    let hits = SettingsHit.matching("sessions")
    try #require(hits.count > 1)
    #expect(await eventually { window.title == hits[0].tab.title })
    #expect(store.settingsTab == .accounts)
    try key(#selector(NSResponder.moveDown(_:)))
    #expect(await eventually { window.title == hits[1].tab.title })
    #expect(store.settingsTab == .accounts)
    try key(#selector(NSResponder.insertNewline(_:)))
    #expect(await eventually { search.stringValue.isEmpty && store.settingsTab == hits[1].tab })
    if case .entry(let entry) = hits[1] { #expect(await eventually { store.settingsRoute.marked == entry.row }) }

    // A link from outside search takes over, even if it names the already committed pane.
    store.settingsTab = .accounts
    #expect(await eventually { window.title == SettingsTab.accounts.title && search.stringValue.isEmpty })
    search.stringValue = "updates"
    search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
    #expect(await eventually { window.title == SettingsTab.general.title })
    #expect(store.settingsTab == .accounts)
    store.openSettings(at: .addAccount)
    #expect(await eventually { search.stringValue.isEmpty && window.title == SettingsTab.accounts.title })
    #expect(await eventually { store.settingsRoute.marked == .addAccount })
}

@MainActor @Test func signInAgainLandsOnTheAccountThatNeedsIt() {
    let store = AccountStore.forTest()
    store.config.accounts[1].ready = false
    #expect(store.landing(for: .accountList) == .account(store.config.accounts[1].id))
    #expect(store.landing(for: .poolMode) == .poolMode)
}

@MainActor @Test(.timeLimit(.minutes(5))) func everySettingHasExactlyOnePane() async throws {
    let defaults = temporaryDefaults()
    for key in [Island.onKey, Island.finishedKey] { defaults.set(true, forKey: key) }
    let store = AccountStore.forTest()
    try #require(await eventually { store.dependencies.claude.state != .checking })
    store.config.pool = true
    let claude = try #require(store.config.accounts.first { $0.provider == .claude })
    store.usage[claude.id]?.extra = ExtraUsage(enabled: true, used: 3.2, limit: 10)
    let keychain = try TestKeychain()
    try keychain.store.writeComputers(JSONEncoder().encode([LinkedComputer(id: "studio", name: "Studio Mac", endpoint: try SettingsFixtures.endpoint(),
                                                                          token: "t", linked: 0)]))
    let remote = RemoteController(store: store, keychain: keychain.store, addresses: ["127.0.0.1"], port: freePort())
    store.remote = remote
    defer { remote.server?.stop() }
    remote.signs = { _ in true }
    remote.on = true
    remote.start()
    try #require(await eventually { remote.pairReadiness == .ready })

    let recorder = SettingsRowRecorder()
    let updates = Updates()
    _ = NSApplication.shared
    for tab in SettingsTab.allCases {
        let pane = SettingsPane(tab: tab, store: store, updates: updates)
            .environment(\.settingsRows, recorder)
            .environment(store.settingsRoute)
            .defaultAppStorage(defaults)
            .frame(width: 520, height: 4_000)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 520, height: 4_000), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: pane)
        window.setFrameOrigin(CGPoint(x: -10_000, y: -10_000))
        window.orderFrontRegardless()
        let rows = SettingsRow.all.filter { $0.tab == tab }
        await eventually(1) { rows.allSatisfy { recorder.seen[$0] != nil } }
        window.orderOut(nil)
    }
    for (row, panes) in recorder.seen {
        #expect(panes == [row.tab], "\(row) is in \(panes)")
    }
    // A second control for a setting is only where it's declared, never in its home, and each declared one is drawn.
    for (row, panes) in recorder.mirrored {
        #expect(panes.isSubset(of: SettingsRow.mirrors[row] ?? []), "\(row) is mirrored in \(panes)")
    }
    for (row, panes) in SettingsRow.mirrors {
        #expect(!panes.contains(row.tab), "\(row)")
        #expect(recorder.mirrored[row] == panes, "\(row) is mirrored in \(recorder.mirrored[row] ?? [])")
    }
    // "Sign in again" lands on an account's own row.
    #expect(store.config.accounts.allSatisfy { recorder.seen[.account($0.id)] == [.accounts] })
    let missing = SettingsRow.all.filter { recorder.seen[$0] == nil && $0 != .accountList }
    // Rows that need what a test doesn't have: another Mac's accounts from iCloud, keep awake's privileged helper (the lid
    // rows), the relay (Reach this Mac from anywhere) and Screen Recording (clicks and typing, under screen sharing).
    #expect(Set(missing).isSubset(of: [.otherMacs, .lidClosed, .onBattery, .reachAnywhere, .screenControl]), "never drawn: \(missing)")
    _ = keychain
}

enum SettingsFixtures {
    static func endpoint() throws -> Endpoint {
        Endpoint(macID: "studio", baseURL: try #require(URL(string: "https://127.0.0.1:1")), serverKeyHash: "pin", name: "Studio Mac")
    }
}

@MainActor @Test func settingsObserversAreRemovedFromTheirOwnCentersWhenReleased() {
    @MainActor final class Received { var count = 0 }
    let received = Received()
    let centers = [NotificationCenter(), NotificationCenter()]
    let name = Notification.Name("settings-observer-test")
    var observers: NotificationBag? = NotificationBag()
    for center in centers {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { received.count += 1 }
        }
        observers?.append(token, center: center)
        center.post(name: name, object: nil)
    }
    #expect(received.count == 2)
    observers = nil
    for center in centers { center.post(name: name, object: nil) }
    #expect(received.count == 2)
}

@Test func providerSettingsFollowAccountsAndSearchLandsOnProviderRows() {
    #expect(SettingsTab.groups.first?.prefix(2).elementsEqual([.accounts, .providers]) == true)
    #expect(SettingsTab(rawValue: "providers") == .providers)
    #expect(SettingsHit.matching("providers").first == .pane(.providers))
    for query in ["acp", "custom agent", "registry"] {
        #expect(SettingsEntry.matching(query).first?.row == .addProvider, "\(query)")
    }
    #expect(SettingsEntry.matching("antigravity").first?.row == .antigravityProvider)
    #expect(SettingsEntry.matching("env").contains { $0.row == .addProvider })
    #expect(SettingsEntry.matching("antigravity cli requests").first?.row == .antigravityRequests)
}

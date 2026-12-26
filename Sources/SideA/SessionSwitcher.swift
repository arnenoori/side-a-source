import SideACore
import SideAProtocol
import SideASessionKit
import SwiftUI

/// ⌘K: go to a session by typing part of what is known about it, or do something: an action on the open one, an account
/// to use, a setting. ">" first leaves only the actions.
enum Switcher {
    struct Entry: Identifiable, Equatable {
        enum Kind: Equatable { case needsYou, ready, working, idle, past, action, folder, account, setting, search }
        let id: String
        let kind: Kind
        let title: String
        var detail = ""
        /// The shortcut that does the same, so ⌘K teaches it.
        var key = ""
        /// What matching looks in, beside the title.
        var fields: [String?] = []
        /// It changes what the open session is doing at once, with nothing to take it back.
        var interrupts = false
    }

    static let recentShown = 8
    static let most = 40
    /// How many rows actions, accounts and settings each get below the sessions.
    static let commandsShown = 3
    /// The sessions above those rows. Any more follow below them, or a word that is in every title would push them out of sight.
    static let sessionsFirst = 6

    /// Empty: what needs you, then what is ready, then recent ones, so ⌘K ↩ is "take me to the next thing". Typed:
    /// the sessions matching, running ones first, then the actions, accounts and settings that do, then a way into
    /// full-text search.
    static func entries(_ query: String, running: [Entry], past: [Entry], commands: [Entry]) -> [Entry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        if query.hasPrefix(">") {
            let wanted = String(query.dropFirst()).trimmingCharacters(in: .whitespaces)
            // A folder to start in is one of many, so it waits for something to match.
            let found = commands.filter { SessionSearch.matches(wanted, fields: [$0.title] + $0.fields) }
            return found.filter { $0.kind == .action } + (wanted.isEmpty ? [] : Array(found.filter { $0.kind == .folder }.prefix(commandsShown)))
        }
        let rank: [Entry.Kind] = [.needsYou, .ready, .working, .idle]
        let ordered = running.enumerated().sorted { a, b in
            let (x, y) = (rank.firstIndex(of: a.element.kind) ?? rank.count, rank.firstIndex(of: b.element.kind) ?? rank.count)
            return x == y ? a.offset < b.offset : x < y
        }.map(\.element)
        let taken = Set(ordered.map(\.id))
        let rest = past.filter { !taken.contains($0.id) }
        guard !query.isEmpty else { return Array((ordered + rest.prefix(recentShown)).prefix(most)) }
        let found = (ordered + rest).filter { SessionSearch.matches(query, fields: [$0.title] + $0.fields) }
        let others = best(query, commands.filter { $0.kind == .action || $0.kind == .folder })
            + best(query, commands.filter { $0.kind == .account }) + best(query, commands.filter { $0.kind == .setting })
        var rows = Array(found.prefix(most))
        rows.insert(contentsOf: others, at: min(sessionsFirst, rows.count))
        return rows + [Entry(id: "search", kind: .search, title: "Search conversations for “\(query)”")]
    }

    /// The row Enter takes when none was chosen: the first, but one that interrupts only once it is typed out. "st" on its
    /// way to a search must not stop the open session.
    static func first(_ query: String, in entries: [Entry]) -> Int {
        let typed = SettingsEntry.words(query).first
        return entries.firstIndex { !$0.interrupts || SettingsEntry.words($0.title).first == typed } ?? 0
    }

    /// The entries that every word typed is in, best first, scored as Settings scores its own search. One letter is in
    /// too many of them to say anything.
    static func best(_ query: String, _ entries: [Entry]) -> [Entry] {
        let terms = SettingsEntry.words(query)
        guard terms.contains(where: { $0.count > 1 }) else { return [] }
        let scored = entries.enumerated().compactMap { index, entry -> (entry: Entry, score: Int, index: Int)? in
            let scores = terms.compactMap { entry.score($0) }
            return scores.count == terms.count ? (entry, scores.reduce(0, +), index) : nil
        }
        return scored.sorted { ($0.score, -$0.index) > ($1.score, -$1.index) }.prefix(commandsShown).map(\.entry)
    }

    static func next(_ index: Int, by delta: Int, count: Int) -> Int {
        count == 0 ? 0 : (index + delta + count) % count
    }
}

extension Switcher.Entry {
    /// How well one word typed matches, nil when it doesn't. The title counts for more than the other words. Only the start
    /// of a word counts, or "arch" would bring up everything about search.
    func score(_ term: String) -> Int? {
        func best(_ words: [String]) -> Int? { words.filter { $0.hasPrefix(term) }.compactMap { SettingsEntry.quality(term, $0) }.max() }
        let title = best(SettingsEntry.words(title)).map { $0 + 30 }
        return [title, best(fields.compactMap { $0 }.flatMap(SettingsEntry.words))].compactMap { $0 }.max()
    }
}

extension SessionStore {
    var switcherRunning: [Switcher.Entry] {
        let listed = self.listed
        func entry(_ live: LiveSession, _ kind: Switcher.Entry.Kind) -> Switcher.Entry? {
            guard let id = live.sessionID else { return nil }
            let account = accountID(of: live, agent: live.provider).flatMap { id in store.config.accounts.first { $0.id == id }?.name }
            let project = project(of: live.cwd)
            return Switcher.Entry(id: id, kind: kind, title: names[id] ?? live.title ?? live.name ?? "Session",
                                  detail: [project, live.provider.title].joined(separator: "  ·  "),
                                  fields: [project, live.cwd, account, live.provider.rawValue])
        }
        let finished = listed.finished.compactMap { item -> Switcher.Entry? in
            guard let id = item.finish.sessionID else { return nil }
            return Switcher.Entry(id: id, kind: .ready, title: names[id] ?? item.title, detail: item.finish.summary)
        }
        return listed.waiting.compactMap { entry($0, .needsYou) } + finished + listed.working.compactMap { entry($0, .working) }
            + listed.idle.compactMap { entry($0, .idle) }
    }

    /// Conversations that have ended, newest first.
    var switcherPast: [Switcher.Entry] { switcherHistory }

    func updateSwitcherHistory() {
        switcherHistory = groups.flatMap(\.rows).map(\.session).sorted { ($0.lastTs ?? 0) > ($1.lastTs ?? 0) }.map { session in
            Switcher.Entry(id: session.id, kind: .past, title: session.name,
                           detail: [session.project, When.compact(session.lastTs)].filter { !$0.isEmpty }.joined(separator: "  ·  "),
                           fields: [session.project, session.branch, session.model, session.agent])
        }
    }

    func switcherChoose(_ entry: Switcher.Entry, query: String, commands: [SessionAction]) {
        desk.switching = false
        switch entry.kind {
        case .search:
            self.query = query.trimmingCharacters(in: .whitespaces)
            queryChanged()
            focusSearch += 1
        case .action, .folder, .account, .setting: commands.first { $0.id == entry.id }?.run()
        case .needsYou, .ready, .working, .idle, .past: go(entry.id)
        }
    }
}

struct SwitcherPanel: View {
    let model: SessionStore
    @State private var query = ""
    /// The row the arrows are on. By name, since rows come and go while it is open.
    @State private var chosen: String?
    @State private var folders: [String] = []
    @FocusState private var focused: Bool

    var body: some View {
        let commands = model.switcherCommands(folders: folders)
        let entries = Switcher.entries(query, running: model.switcherRunning, past: model.switcherPast, commands: commands.map(\.entry))
        let at = entries.firstIndex { $0.id == chosen } ?? Switcher.first(query, in: entries)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Go to a session, account or setting", text: $query)
                    .textFieldStyle(.plain).font(.system(size: 15))
                    .focused($focused)
                    .onSubmit { if entries.indices.contains(at) { model.switcherChoose(entries[at], query: query, commands: commands) } }
                    .onKeyPress(.downArrow) { step(1, from: at, in: entries); return .handled }
                    .onKeyPress(.upArrow) { step(-1, from: at, in: entries); return .handled }
                    .onExitCommand { model.desk.switching = false }
            }
            .padding(.horizontal, 14).frame(height: 44)
            if !entries.isEmpty {
                Rectangle().fill(Ink.line).frame(height: 1)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { offset, entry in
                                Button { model.switcherChoose(entry, query: query, commands: commands) } label: { SwitcherRow(entry: entry, selected: offset == at) }
                                    .buttonStyle(.plain).id(entry.id)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 340)
                    .onChange(of: at) { if entries.indices.contains(at) { proxy.scrollTo(entries[at].id) } }
                }
            }
        }
        .frame(width: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Ink.line))
        .shadow(color: .black.opacity(0.22), radius: 28, y: 10)
        .onAppear { model.updateSwitcherHistory(); focused = true }
        .task { folders = await model.switcherFolders() }
        .onChange(of: query) { chosen = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Go to a session, account or setting")
    }

    private func step(_ delta: Int, from at: Int, in entries: [Switcher.Entry]) {
        let next = Switcher.next(at, by: delta, count: entries.count)
        if entries.indices.contains(next) { chosen = entries[next].id }
    }
}

struct SwitcherRow: View {
    let entry: Switcher.Entry
    let selected: Bool
    var body: some View {
        HStack(spacing: 9) {
            mark.frame(width: 14)
            Text(entry.title).font(.body).lineLimit(1).foregroundStyle(selected ? Color.white : .primary)
                .layoutPriority(entry.key.isEmpty ? 0 : 1)
            Spacer(minLength: 8)
            Text(entry.detail).font(.subheadline).lineLimit(1).truncationMode(entry.kind == .folder ? .middle : .tail)
                .foregroundStyle(selected ? Color.white.opacity(0.8) : .secondary)
            if !entry.key.isEmpty {
                Text(entry.key).font(.subheadline).fixedSize().foregroundStyle(selected ? Color.white.opacity(0.8) : .secondary)
            }
        }
        .padding(.horizontal, 9).frame(height: 30)
        .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var mark: some View {
        switch entry.kind {
        case .needsYou: Circle().fill(selected ? .white : Ink.amber).frame(width: 7, height: 7).accessibilityLabel("Needs you")
        case .ready: Image(systemName: "checkmark.circle.fill").font(.system(size: 10)).foregroundStyle(selected ? .white : Ink.ready).accessibilityLabel("Ready")
        case .working: Image(systemName: "circle.dotted").font(.system(size: 10)).foregroundStyle(selected ? .white : .secondary).accessibilityLabel("Working")
        case .idle: Circle().fill(Color.secondary.opacity(0.5)).frame(width: 5, height: 5)
        case .past: Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(selected ? Color.white : Color.secondary.opacity(0.7))
        case .action: Image(systemName: "command").font(.system(size: 10)).foregroundStyle(selected ? .white : .secondary)
        case .folder: Image(systemName: "plus").font(.system(size: 10)).foregroundStyle(selected ? .white : .secondary)
        case .account: Image(systemName: "person.crop.circle").font(.system(size: 11)).foregroundStyle(selected ? .white : .secondary)
        case .setting: Image(systemName: "gearshape").font(.system(size: 11)).foregroundStyle(selected ? .white : .secondary)
        case .search: Image(systemName: "text.magnifyingglass").font(.system(size: 10)).foregroundStyle(selected ? .white : .secondary)
        }
    }
}

/// Something ⌘K can do besides opening a session. Most act on the open one, and the Session menu offers the same.
struct SessionAction: Identifiable {
    let id: String
    let title: String
    var key = ""
    var kind = Switcher.Entry.Kind.action
    var detail = ""
    /// What else someone might type for it.
    var fields: [String?] = []
    var interrupts = false
    let run: @MainActor () -> Void

    var entry: Switcher.Entry { Switcher.Entry(id: id, kind: kind, title: title, detail: detail, key: key, fields: fields, interrupts: interrupts) }
}

extension SessionStore {
    var actions: [SessionAction] {
        var list = [SessionAction(id: "new", title: "New Session", key: "⌘N", fields: ["chat conversation start"]) { [self] in creating = true }]
        if let live = openLive {
            let liveKey = WireBuilders.key(live)
            let abilities = viewerAbilities(live)
            if live.status.isWorking { list.append(SessionAction(id: "stop", title: "Stop", key: "⌘.", fields: ["interrupt cancel"], interrupts: true) { [self] in stop(live, now: true) }) }
            if live.cwd != nil || abilities.contains(.turnDiff) {
                list.append(SessionAction(id: "changes", title: desk.changesInspectorOpen ? "Hide Changes Inspector" : "Show Changes Inspector", key: "⌥⌘0", fields: ["diff git files"]) { [self] in
                    desk.changesInspectorOpen.toggle()
                })
            }
            if abilities.contains(.review) {
                list.append(SessionAction(id: "review", title: "Review Changes", interrupts: true) { [self] in review(live) })
            }
            if abilities.contains(.compact) {
                list.append(SessionAction(id: "compact", title: "Compact Conversation", fields: ["context summarize"], interrupts: true) { [self] in compact(live) })
            }
            let muted = store.remote.upgrades.sessionMeta.entry(for: liveKey)?.muted == true
            list.append(SessionAction(id: "mute", title: muted ? "Unmute Notifications" : "Mute Notifications") { [self] in
                store.remote.upgrades.sessionMeta.setMuted(!muted, for: liveKey)
                store.remote.events?.liveChanged()
            })
            if snooze(of: live) != nil {
                list.append(SessionAction(id: "wake", title: "Wake") { [self] in wake(live) })
            } else {
                list += SessionSnooze.Choice.offered.map { choice in
                    SessionAction(id: "snooze-\(choice.rawValue)", title: "Snooze: \(choice.title)", key: choice == .hour ? "⌥⌘S" : "") { [self] in snooze(live, choice) }
                }
            }
            if store.hosted.available, live.cwd != nil {
                list.append(SessionAction(id: "restart", title: "Restart Fresh…") { [self] in restarting = live })
            }
            list.append(SessionAction(id: "quit", title: "Quit Session", fields: ["close end kill"], interrupts: true) { [self] in requestQuit(live) })
        }
        let savedQuick = QuickCommandsStore.matching(
            store.remote.upgrades.quickCommands.list(),
            project: openSession.map { project(of: $0.cwd) },
            agent: openSession?.provider
        )
        if let live = openLive, let sid = live.sessionID {
            list += savedQuick.map { cmd in
                SessionAction(id: "quick-\(cmd.id)", title: "Quick: \(cmd.label)") { [self] in
                    let existing = drafts[sid] ?? ""
                    drafts[sid] = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? cmd.text : existing + "\n\n" + cmd.text
                    desk.composerFocus += 1
                }
            }
        }
        list += projectActions.enumerated().map { index, action in
            SessionAction(id: "run-\(action.name)", title: "Run: \(action.name)", key: index < 9 ? "⌃⌥\(index + 1)" : "", detail: action.command) { [self] in run(action) }
        }
        if let open = openSession {
            list.append(SessionAction(id: "show", title: openLive.map(showTerminalTitle) ?? "Resume", key: "⌘T") { [self] in showOrResume(open) })
            if let agent = Hosting.Agent(provider: open.provider), Hosting.supportsFork(agent), !open.isCodex || openLive == nil {
                list.append(SessionAction(id: "fork", title: "Branch into a New Session", fields: ["fork copy"]) { [self] in resume(open, fork: true, in: usualTerminal) })
            }
            list.append(SessionAction(id: "pin", title: isPinned(open.id) ? "Unpin" : "Pin", key: "⌥⌘P") { [self] in pin(open.id) })
            list.append(SessionAction(id: "rename", title: "Rename…", key: "⌥⌘R") { [self] in renaming = open })
            if openLive == nil {
                list.append(SessionAction(id: "archive", title: isArchived(open.id) ? "Unarchive" : "Archive", key: "⇧⌘A", fields: ["delete remove hide"]) { [self] in archive(open.id) })
            }
            list.append(SessionAction(id: "copy", title: "Copy Session ID") { SessionStore.copy(open.id) })
            list.append(SessionAction(id: "find", title: "Find in Conversation", key: "⌘F") { [self] in finding = true })
        }
        list.append(SessionAction(id: "board", title: desk.viewMode == .board ? "Switch to Sessions View" : "Switch to Board View", key: "⌘B") { [self] in
            desk.viewMode = desk.viewMode == .board ? .sessions : .board
        })
        list.append(SessionAction(id: "cleanup", title: "Clean Up Worktrees & Sessions…") { [self] in desk.cleanupOpen = true })
        list.append(SessionAction(id: "doctor", title: "Side A Doctor…") { [self] in desk.doctorOpen = true })
        list.append(SessionAction(id: "settings", title: "Settings…", key: "⌘,") { [self] in store.openSettings() })
        list.append(SessionAction(id: "sidebar", title: desk.sidebarHidden ? "Show Sidebar" : "Hide Sidebar", key: "⌘0") { [self] in desk.sidebarHidden.toggle() })
        return list
    }
}

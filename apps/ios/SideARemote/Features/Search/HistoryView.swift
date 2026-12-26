import SideAProtocol
import SwiftUI

/// Every past session to browse, Mac by Mac, with what's archived a tap away. Search is the list's: what it finds here
/// shows there, under Earlier (`EarlierSection`).
struct HistoryView: View {
    @Environment(AppRoot.self) private var root
    @State private var lists: [String: HistoryList] = [:]

    private var macs: [AppModel] { root.visible }

    var body: some View {
        Group {
            if macs.count > 1 {
                EveryMacBrowse(macs: macs, lists: lists)
            } else if let mac = macs.first {
                OneMacHistory(list: lists[mac.macID])
                    .environment(mac)
            }
        }
        .navigationTitle("History")
        .historyDestinations(lists: lists)
        .sessionActions()
        .task(id: macs.map { "\($0.macID):\($0.tools.can(.history))" }) {
            for mac in macs where lists[mac.macID] == nil {
                lists[mac.macID] = HistoryList(tools: mac.tools, archived: false, demo: mac.isDemo ? mac.history.past : nil)
            }
            await withTaskGroup { group in
                for mac in macs where mac.tools.can(.history) {
                    let list = lists[mac.macID]
                    group.addTask { await list?.refresh() }
                }
            }
        }
    }
}

private struct OneMacHistory: View {
    let list: HistoryList?
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.mac.state == .live && !model.tools.can(.history) && !model.tools.can(.search) {
            ContentUnavailableView("Update Side A on \(model.mac.name)", systemImage: "arrow.down.circle")
        } else if let list {
            HistoryBrowse(list: list)
        }
    }
}

enum HistoryRoute: Hashable {
    case archive(mac: String)
    case mac(String)

    var mac: String {
        switch self {
        case .archive(let mac), .mac(let mac): mac
        }
    }
}

private struct HistoryDestinations: ViewModifier {
    var lists: [String: HistoryList] = [:]
    @Environment(AppRoot.self) private var root
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.navigationDestination(for: HistoryRoute.self) { route in
            Group {
                switch route {
                case .archive: ArchiveView()
                case .mac: MacHistoryPage(list: lists[route.mac])
                }
            }
            .environment(root.model(for: route.mac) ?? model)
        }
    }
}

extension View {
    fileprivate func historyDestinations(lists: [String: HistoryList] = [:]) -> some View { modifier(HistoryDestinations(lists: lists)) }
}

extension HistoryList {
    fileprivate var layout: [String] { sessions.map { "\($0.id)|\($0.isPinned)|\($0.title)" } }
}

/// Keeps a list of a Mac's history in step with a change made in another: unarchived from Archived, it's back in History.
private struct FollowsChanges: ViewModifier {
    let list: HistoryList
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.onChange(of: model.tools.past.lastChange) { _, change in
            if let change { list.apply(change) }
        }
    }
}

extension View {
    fileprivate func followsChanges(of list: HistoryList) -> some View { modifier(FollowsChanges(list: list)) }
}

private struct MacHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 6) {
            ConnectionDot(state: model.mac.said, tried: model.mac.lastTriedAt)
            Text(model.mac.name)
        }
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct EveryMacBrowse: View {
    let macs: [AppModel]
    let lists: [String: HistoryList]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        List {
            ForEach(macs, id: \.macID) { mac in
                if let list = lists[mac.macID] { MacRecent(list: list).environment(mac) }
            }
        }
        .listStyle(.insetGrouped)
        .animation(Motion.smooth(reduceMotion), value: macs.map { lists[$0.macID]?.layout ?? [] })
        .refreshable {
            await withTaskGroup { group in
                for list in lists.values { group.addTask { await list.refresh() } }
            }
        }
    }
}

private struct MacRecent: View {
    let list: HistoryList
    @Environment(AppModel.self) private var model

    static let latest = 5

    var body: some View {
        let pinned = list.sessions.filter(\.isPinned)
        let latest = list.sessions.filter { !$0.isPinned }.prefix(Self.latest)
        Section {
            ForEach(pinned + latest) { HistoryRow(past: $0, list: list) }
            if !list.loaded && list.loading {
                ProgressView().frame(maxWidth: .infinity)
            } else if model.mac.state == .live, !model.tools.can(.history) {
                BannerRow(symbol: "arrow.down.circle", text: "Update Side A on \(model.mac.name)")
            } else if list.sessions.isEmpty {
                Text(list.error ?? "No past sessions").foregroundStyle(.secondary)
            } else {
                NavigationLink(value: HistoryRoute.mac(model.macID)) { Text("All History") }
            }
            if list.loaded, model.tools.can(.history) || model.isDemo {
                NavigationLink(value: HistoryRoute.archive(mac: model.macID)) { Text("Archived") }
            }
        } header: {
            MacHeader()
        }
        .headerProminence(.increased)
        .followsChanges(of: list)
    }
}

private struct MacHistoryPage: View {
    @Environment(AppModel.self) private var model
    @State private var list: HistoryList?

    init(list: HistoryList? = nil) { _list = State(initialValue: list) }

    var body: some View {
        Group {
            if let list { HistoryBrowse(list: list) }
        }
        .navigationTitle(model.mac.name)
        .sessionActions()
        .task {
            guard list == nil else { return }
            list = HistoryList(tools: model.tools, archived: false, demo: model.isDemo ? model.history.past : nil)
            await list?.refresh()
        }
    }
}

private struct HistoryBrowse: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let list: HistoryList

    var body: some View {
        let pinned = list.sessions.filter(\.isPinned)
        let recent = HistoryTree.byProject(list.sessions.filter { !$0.isPinned })
        List {
            if let error = list.error {
                Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.secondary) }
            }
            if !pinned.isEmpty {
                Section("Pinned") {
                    ForEach(pinned) { HistoryRow(past: $0, list: list) }
                }
            }
            ForEach(recent, id: \.project) { group in
                Section(group.project) {
                    ForEach(group.rows, id: \.session.id) { row in
                        HistoryRow(past: row.session, list: list, depth: row.depth)
                            .onAppear { if row.session.id == list.sessions.last?.id { Task { await list.loadMore() } } }
                    }
                }
            }
            if list.next != nil {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
                    .task(id: list.sessions.count) { await list.loadMore() }
            }
        }
        .listStyle(.insetGrouped)
        .animation(Motion.smooth(reduceMotion), value: list.layout)
        .refreshable { await list.refresh() }
        .followsChanges(of: list)
        .toolbar {
            // At the top rather than past the last page: a long history reads every page to reach the end.
            if model.tools.can(.history) || model.isDemo {
                ToolbarItem(placement: .topBarTrailing) {
                    // In words: a bare archive box read as an action (archive these), not as the way to what's archived.
                    NavigationLink(value: HistoryRoute.archive(mac: model.macID)) { Label("Archived", systemImage: "archivebox") }
                        .labelStyle(.titleOnly)
                }
            }
        }
        .overlay {
            if list.loaded && list.sessions.isEmpty && list.error == nil {
                ContentUnavailableView("No Past Sessions", systemImage: "clock")
            } else if !list.loaded && list.loading {
                ProgressView()
            }
        }
    }
}

enum HistoryTree {
    struct Row { let session: PastSession; let depth: Int }
    struct Group { let project: String; let rows: [Row] }

    static func byProject(_ sessions: [PastSession]) -> [Group] {
        let ids = Set(sessions.map(\.id))
        var children: [String: [PastSession]] = [:]
        var roots: [PastSession] = []
        for session in sessions {
            if let parent = session.parentID, ids.contains(parent), parent != session.id {
                children[parent, default: []].append(session)
            } else {
                roots.append(session)
            }
        }
        var groups: [(project: String, newest: Double, rows: [Row])] = []
        for root in roots {
            var rows: [Row] = []
            var seen: Set<String> = []
            func walk(_ session: PastSession, _ depth: Int) {
                guard seen.insert(session.id).inserted else { return }
                rows.append(Row(session: session, depth: depth))
                for child in children[session.id] ?? [] { walk(child, depth + 1) }
            }
            walk(root, 0)
            if let index = groups.firstIndex(where: { $0.project == root.project }) {
                groups[index].rows += rows
            } else {
                groups.append((root.project, root.lastAt ?? 0, rows))
            }
        }
        return groups.map { Group(project: $0.project, rows: $0.rows) }
    }
}

private struct ArchiveView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var list: HistoryList?

    var body: some View {
        Group {
            if let list {
                List {
                    ForEach(list.sessions) { past in
                        HistoryRow(past: past, list: list)
                            .onAppear { if past.id == list.sessions.last?.id { Task { await list.loadMore() } } }
                    }
                }
                .listStyle(.insetGrouped)
                .animation(Motion.smooth(reduceMotion), value: list.layout)
                .refreshable { await list.refresh() }
                .followsChanges(of: list)
                .overlay {
                    if list.loaded && list.sessions.isEmpty {
                        ContentUnavailableView("Nothing Archived", systemImage: "archivebox")
                    } else if let error = list.error, list.sessions.isEmpty {
                        ContentUnavailableView("Can't Load", systemImage: "exclamationmark.triangle", description: Text(error))
                    } else if !list.loaded {
                        ProgressView()
                    }
                }
            }
        }
        .navigationTitle("Archived")
        .sessionActions()
        .task {
            guard list == nil else { return }
            list = HistoryList(tools: model.tools, archived: true, demo: model.isDemo ? model.history.past : nil)
            await list?.refresh()
        }
    }
}

/// A past session: opens its transcript, or the live session it became; Resume and Fork are on a long press, and with
/// its `list` to change it, Pin, Rename and Archive too.
struct HistoryRow: View {
    @Environment(AppModel.self) private var model
    @Environment(SessionActions.self) private var actions
    @Environment(\.dynamicTypeSize) private var typeSize
    let past: PastSession
    let list: HistoryList?
    var search: HistorySearch?
    var query = ""
    var depth = 0
    /// With several Macs, which one it was on.
    var macName: String?
    @State private var renaming = false
    @State private var title = ""
    @State private var failure: (title: String, reason: String)?
    @State private var renamed = 0
    @State private var failed = 0

    private var large: Bool { typeSize.isAccessibilitySize }

    private var live: RemoteSession? {
        model.sessions.sessions.first { $0.conversationID == past.id || $0.id == past.id }
    }

    private var changes: Bool { list != nil && (model.tools.can(.history) || model.isDemo) }

    var body: some View {
        SidebarLink(live.map { Route.session($0.id, mac: model.macID) }
                    ?? .past(past, match: query.isEmpty ? nil : past.snippetUUID, mac: model.macID)) { label }
        .swipeActions(edge: .leading) {
            if changes {
                Button(past.isPinned ? "Unpin" : "Pin", systemImage: past.isPinned ? "pin.slash" : "pin") {
                    change(HistoryChange(pinned: !past.isPinned))
                }
                .tint(.yellow)
            }
        }
        .swipeActions(edge: .trailing) {
            if changes {
                Button(past.isArchived ? "Unarchive" : "Archive", systemImage: past.isArchived ? "tray.and.arrow.up" : "archivebox") {
                    change(HistoryChange(archived: !past.isArchived))
                }
                .tint(.gray)
            }
        }
        .contextMenu { menu }
        .sensoryFeedback(.success, trigger: renamed)
        .sensoryFeedback(.error, trigger: failed)
        .alert("Rename", isPresented: $renaming) {
            TextField("Title", text: $title)
            Button("Rename") { change(HistoryChange(title: title.trimmingCharacters(in: .whitespacesAndNewlines))) }
            Button("Cancel", role: .cancel) {}
        }
        .alert(failure?.title ?? "", isPresented: Binding { failure != nil } set: { if !$0 { failure = nil } }) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure?.reason ?? "")
        }
    }

    private var label: some View {
        let layout = large ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xxs))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Space.s))
        return layout {
            if depth > 0 {
                Image(systemName: "arrow.turn.down.right")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, CGFloat(depth - 1) * Space.m)
                    .accessibilityLabel("Fork")
            }
            AgentMark(past.agent)
                .font(.footnote.weight(.semibold))
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Text(past.title).font(.body.weight(.semibold)).lineLimit(large ? 5 : 2)
                    // Still running: a shape of its own as well as green, and the row opens the live session.
                    if live != nil {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.green)
                            .accessibilityLabel("Running")
                    }
                }
                Text(facts)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(large ? 3 : 1)
                if !query.isEmpty, let snippet = past.snippet {
                    Text(highlighted(snippet)).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var facts: String {
        [past.project, past.branch, past.day, macName].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private var menu: some View {
        if model.tools.can(.hosted), past.cwd != nil {
            if live == nil {
                Button("Resume", systemImage: "play.circle") { actions.on(model).resume(past) }
            }
            Button("Fork", systemImage: "arrow.triangle.branch") { actions.on(model).resume(past, .init(fork: true)) }
        }
        if changes {
            Button(past.isPinned ? "Unpin" : "Pin", systemImage: past.isPinned ? "pin.slash" : "pin") {
                change(HistoryChange(pinned: !past.isPinned))
            }
            Button("Rename…", systemImage: "pencil") {
                title = past.customTitle ?? past.title
                renaming = true
            }
            Button(past.isArchived ? "Unarchive" : "Archive", systemImage: past.isArchived ? "tray.and.arrow.up" : "archivebox") {
                change(HistoryChange(archived: !past.isArchived))
            }
        }
        Button("Copy Session ID", systemImage: "doc.on.doc") { UIPasteboard.general.string = past.id }
    }

    private func change(_ change: HistoryChange) {
        guard let list else { return }
        let wasPinned = past.isPinned
        let original = past
        search?.apply(past.applying(change))
        Task {
            do {
                let updated = try await list.change(original, change)
                search?.apply(updated)
                if change.title != nil { renamed += 1 }
                if let archived = change.archived {
                    Pill.undoable(archived ? "Archived" : "Unarchived") {
                        // Pinning takes it out of the archive too.
                        undo(updated, archived && wasPinned ? HistoryChange(pinned: true) : HistoryChange(archived: !archived),
                             failed: archived ? "Couldn't Unarchive It" : "Couldn't Archive It")
                    }
                }
                if let pinned = change.pinned { Pill.undoable(pinned ? "Pinned" : "Unpinned") { undo(updated, HistoryChange(pinned: !pinned), failed: pinned ? "Couldn't Unpin It" : "Couldn't Pin It") } }
            } catch {
                search?.apply(original)
                failure = (change.failed, MacTools.message(error))
                failed += 1
            }
        }
    }

    private func undo(_ session: PastSession, _ change: HistoryChange, failed title: String) {
        guard let list else { return }
        Task {
            do {
                _ = try await list.change(session, change)
            } catch {
                failure = (title, MacTools.message(error))
                failed += 1
            }
        }
    }

    private func highlighted(_ snippet: String) -> AttributedString {
        var text = AttributedString(snippet)
        for word in query.split(separator: " ") {
            var start = text.startIndex
            while let range = text[start...].range(of: word, options: .caseInsensitive) {
                text[range].font = .subheadline.bold()
                text[range].foregroundColor = .primary
                start = range.upperBound
            }
        }
        return text
    }
}

extension PastSession {
    /// When it was last used, "Nov 30", the one way History and the empty list date a past session.
    var day: String? { lastAt.map { Date(timeIntervalSince1970: $0).formatted(.dateTime.month(.abbreviated).day()) } }
}

private extension HistoryChange {
    /// The alert's title when the computer refuses it.
    var failed: String {
        if title != nil { return "Couldn't Rename It" }
        if let pinned { return pinned ? "Couldn't Pin It" : "Couldn't Unpin It" }
        return archived == false ? "Couldn't Unarchive It" : "Couldn't Archive It"
    }
}

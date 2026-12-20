import SideAProtocol
import SwiftUI

/// What the list's search finds in each Mac's history, shown under the live sessions it matches. A Mac is asked as History
/// asked it: once a quarter second after the typing stops, a page at a time, and not at all while it can't answer.
@Observable
final class EarlierSearch {
    nonisolated deinit {}

    static let debounce = Duration.milliseconds(250)

    private(set) var searches: [String: HistorySearch] = [:]

    /// Searches after the debounce; the next keystroke cancels it.
    func run(_ query: String, macs: [AppModel]) async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cached = macs.filter(Self.asks).allSatisfy { search(for: $0).hasCached(text) }
        if !text.isEmpty, !cached {
            do { try await Task.sleep(for: Self.debounce) } catch { return }
        }
        guard !Task.isCancelled else { return }
        await search(text, macs: macs)
    }

    /// Searches each Mac that can answer now, and clears what the others found before.
    func search(_ text: String, macs: [AppModel]) async {
        let pairs = macs.map { (search(for: $0), Self.asks($0) ? text : "") }
        await withTaskGroup { group in
            for (search, text) in pairs { group.addTask { await search.search(text) } }
        }
    }

    /// Still waiting on a Mac for `query`: typed within the debounce, or asked and not yet answered.
    func pending(_ query: String, macs: [AppModel]) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && macs.contains { Self.asks($0) && searches[$0.macID]?.query != text }
    }

    /// A Mac live and able to search its history; the demo searches its own.
    static func asks(_ mac: AppModel) -> Bool { mac.isDemo || (mac.mac.state == .live && mac.tools.can(.search)) }

    private func search(for mac: AppModel) -> HistorySearch {
        if let search = searches[mac.macID] { return search }
        let search = HistorySearch(tools: mac.tools, demo: mac.isDemo ? mac.history : nil)
        searches[mac.macID] = search
        return search
    }

    struct Row: Identifiable, Equatable {
        let past: PastSession
        let mac: String
        var id: String { "\(mac)/\(past.id)" }
    }

    /// Every Mac's results in one section, Mac by Mac in the list's order and each in the order its Mac ranked them, as
    /// History listed them. A session already listed above as a live match isn't listed again.
    static func rows(_ macs: [(id: String, results: [PastSession], listed: Set<String>)]) -> [Row] {
        macs.flatMap { mac in
            var seen: Set<String> = []
            return mac.results.filter { !mac.listed.contains($0.id) && seen.insert($0.id).inserted }.map { Row(past: $0, mac: mac.id) }
        }
    }

    func rows(_ query: String, macs: [AppModel]) -> [Row] {
        Self.rows(macs.map { mac in
            let matched = mac.sessions.sessions.filter { mac.sessions.matches($0, query) }
            let search = searches[mac.macID]
            let results = search?.query == query.trimmingCharacters(in: .whitespacesAndNewlines) ? search?.results ?? [] : []
            return (mac.macID, results, Set(matched.flatMap { [$0.id, $0.conversationID].compactMap(\.self) }))
        })
    }
}

/// History's results for the list's search, under its live matches.
struct EarlierSection: View {
    let query: String
    let search: EarlierSearch
    @Environment(AppRoot.self) private var root

    var body: some View {
        let macs = root.visible
        let rows = search.rows(query, macs: macs)
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    if let mac = root.model(for: row.mac), let found = search.searches[row.mac] {
                        HistoryRow(past: row.past, list: nil, search: found, query: query, macName: macs.count > 1 ? mac.mac.name : nil)
                            .environment(mac)
                            .onAppear { if row.past.id == found.results.last?.id { Task { await found.loadMore() } } }
                    }
                }
            } header: {
                Text("Earlier")
                    .foregroundStyle(Color(.secondaryLabel))
                    .pinnedHeader()
                    .accessibilityAddTraits(.isHeader)
            }
        }
    }
}

/// An empty list: New Session, and under it the latest sessions that ended, to pick one up again.
struct NoSessionsRunning: View {
    let canStart: Bool
    let macs: [AppModel]
    let newSession: () -> Void

    var body: some View {
        VStack(spacing: Space.l) {
            ContentUnavailableView {
                Text("No sessions running")
            } actions: {
                if canStart { Button("New Session", action: newSession).buttonStyle(.glassProminent).padding(.top, Space.xs) }
            }
            .fixedSize(horizontal: false, vertical: true)
            RecentSessions(macs: macs)
                .padding(.horizontal, Space.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The latest sessions that have ended, on an empty list, each with Continue. Read from the history page each connection
/// already reads, so an empty list asks the Mac for nothing more.
struct RecentSessions: View {
    let macs: [AppModel]
    @Environment(SessionActions.self) private var actions
    @Environment(\.openSession) private var openSession
    @Environment(\.dynamicTypeSize) private var typeSize

    struct Pick: Identifiable {
        let past: PastSession
        let mac: AppModel
        var id: String { "\(mac.macID)/\(past.id)" }
    }

    /// The latest across every Mac shown, newest first.
    static func picks(_ macs: [AppModel]) -> [Pick] {
        let all = macs.flatMap { mac in mac.recentPast.map { Pick(past: $0, mac: mac) } }
        return Array(all.sorted { ($0.past.lastAt ?? 0) > ($1.past.lastAt ?? 0) }.prefix(PinsAndTitles.recentCount))
    }

    var body: some View {
        let picks = Self.picks(macs)
        if !picks.isEmpty {
            VStack(spacing: 0) {
                ForEach(picks) { pick in
                    if pick.id != picks.first?.id { Divider().padding(.leading, Space.m) }
                    row(pick)
                }
            }
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 22))
            .frame(maxWidth: 440)
        }
    }

    private func row(_ pick: Pick) -> some View {
        let past = pick.past
        let facts = [past.project, past.day, macs.count > 1 ? pick.mac.mac.name : nil].compactMap(\.self).joined(separator: " · ")
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Space.xs))
            : AnyLayout(HStackLayout(spacing: Space.s))
        return layout {
            Button { openSession?(.past(past, match: nil, mac: pick.mac.macID)) } label: {
                HStack(spacing: Space.s) {
                    AgentMark(past.agent)
                        .font(.footnote.weight(.semibold))
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(past.title).font(.body.weight(.semibold)).lineLimit(2)
                        Text(facts).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .multilineTextAlignment(.leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(past.title), \(facts)")
            if pick.mac.tools.can(.hosted), past.cwd != nil {
                if actions.isBusy(.resume(past.id)) {
                    ProgressView().frame(minWidth: 44)
                } else {
                    Button("Continue") { actions.on(pick.mac).resume(past) }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                        .accessibilityLabel("Continue \(past.title)")
                }
            }
        }
        .padding(.horizontal, Space.m)
        .padding(.vertical, Space.s)
    }
}

extension AppModel {
    /// The latest sessions on this computer that have ended: the demo's own, or those the Mac's first history page listed.
    var recentPast: [PastSession] {
        let live = Set(sessions.sessions.flatMap { [$0.id, $0.conversationID].compactMap(\.self) })
        return PinsAndTitles.recent((isDemo ? history.past : tools.past.recent).filter { !live.contains($0.id) })
    }
}

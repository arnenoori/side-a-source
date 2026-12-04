import Foundation
import Observation
import SideAProtocol

@Observable
final class PinsAndTitles {
    nonisolated deinit {}

    private(set) var page: HistoryPage?
    private(set) var rows: [String: PastSession] = [:]
    private(set) var renames: [String: Rename] = [:]
    private(set) var recent: [PastSession] = []
    private(set) var lastChange: PastSession?

    struct Rename: Equatable {
        let title: String
        /// What the Mac's row showed when this phone renamed it. Anything else there is newer than the rename.
        let over: String
    }

    @ObservationIgnored private var macTitles: [String: String] = [:]
    @ObservationIgnored private var live = false
    @ObservationIgnored private var asked = false
    /// While a read is out, the conversations changed here meanwhile: the page it answers with may predate them.
    @ObservationIgnored private var changedSince: Set<String>?

    func title(_ session: RemoteSession) -> String {
        Self.title(mac: session.title, rename: session.conversationID.flatMap { renames[$0] })
    }

    func isPinned(_ conversation: String) -> Bool { rows[conversation]?.isPinned ?? false }

    func set(_ row: PastSession, renamed: Bool) {
        if rows[row.id] != row { rows[row.id] = row }
        lastChange = row
        if let page {
            var sessions = page.sessions.filter { $0.id != row.id }
            if !row.isArchived { sessions.append(row) }
            sessions.sort { ($0.lastAt ?? 0) > ($1.lastAt ?? 0) }
            self.page = HistoryPage(sessions: sessions, next: page.next)
        }
        let latest = Self.recent(recent.map { $0.id == row.id ? row : $0 })
        if latest != recent { recent = latest }
        changedSince?.insert(row.id)
        guard renamed else { return }
        let rename = Self.rename(row, macTitle: macTitles[row.id])
        if renames[row.id] != rename { renames[row.id] = rename }
    }

    func restore(_ row: PastSession?, id: String, rename: Rename?, recent: [PastSession], page: HistoryPage?) {
        rows[id] = row
        renames[id] = rename
        self.recent = recent
        self.page = page
    }

    func note(_ sessions: some Collection<RemoteSession>, live: Bool) {
        macTitles = Self.titles(sessions)
        for id in Self.spent(renames, macTitles: macTitles) { renames[id] = nil }
        if live != self.live {
            self.live = live
            if live { asked = false }
        }
    }

    func begin(again: Bool) -> Bool {
        guard changedSince == nil, again || (live && !asked) else { return false }
        asked = true
        changedSince = []
        return true
    }

    func finish(_ page: HistoryPage?) {
        let changed = changedSince ?? []
        changedSince = nil
        guard let page else { return }
        self.page = HistoryPage(sessions: page.sessions.map { changed.contains($0.id) ? rows[$0.id] ?? $0 : $0 }, next: page.next)
        let next = Self.merged(rows, page: page.sessions, keeping: changed)
        if next != rows { rows = next }
        let latest = Self.recent(page.sessions)
        if latest != recent { recent = latest }
    }

    static let recentCount = 3

    static func recent(_ sessions: [PastSession]) -> [PastSession] {
        Array(sessions.filter { !$0.isArchived }.sorted { ($0.lastAt ?? 0) > ($1.lastAt ?? 0) }.prefix(recentCount))
    }

    static func title(mac: String, rename: Rename?) -> String {
        guard let rename, rename.over == mac else { return mac }
        return rename.title
    }

    static func rename(_ row: PastSession, macTitle: String?) -> Rename? {
        guard let title = row.customTitle, let macTitle, macTitle != title else { return nil }
        return Rename(title: title, over: macTitle)
    }

    static func titles(_ sessions: some Collection<RemoteSession>) -> [String: String] {
        Dictionary(sessions.compactMap { session in session.conversationID.map { ($0, session.title) } }, uniquingKeysWith: { first, _ in first })
    }

    static func spent(_ renames: [String: Rename], macTitles: [String: String]) -> [String] {
        renames.compactMap { id, rename in macTitles[id].flatMap { $0 == rename.over ? nil : id } }
    }

    /// The Mac lists every pin on its first page, so a conversation the page leaves out isn't pinned. One changed here while the
    /// page was read keeps what this phone was answered.
    static func merged(_ rows: [String: PastSession], page: [PastSession], keeping changed: Set<String>) -> [String: PastSession] {
        var next: [String: PastSession] = [:]
        for row in page where row.isPinned && next[row.id] == nil { next[row.id] = row }
        for id in changed { next[id] = rows[id] }
        return next
    }
}

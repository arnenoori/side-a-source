import Foundation
import Observation
import SideAProtocol
import SideARemoteKit

@Observable
final class HistoryList {
    nonisolated deinit {}

    let archived: Bool
    private(set) var sessions: [PastSession] = []
    private(set) var next: Cursor?
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var error: String?

    @ObservationIgnored private let tools: MacTools
    @ObservationIgnored private var demo: [PastSession]?

    init(tools: MacTools, archived: Bool, demo: [PastSession]?) {
        self.tools = tools; self.archived = archived; self.demo = demo
        if !archived, let page = tools.past.page {
            sessions = page.sessions
            next = page.next
            loaded = true
        }
    }

    func refresh() async {
        if let demo {
            sessions = demo.filter { ($0.archived ?? false) == archived }
            loaded = true
            return
        }
        loading = true
        defer { loading = false }
        do {
            let page = try await tools.history(archived: archived, cursor: nil)
            sessions = page.sessions
            next = page.next
            error = nil
            loaded = true
        } catch is CancellationError {
        } catch {
            self.error = MacTools.message(error)
        }
    }

    func loadMore() async {
        guard let next, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await tools.history(archived: archived, cursor: next)
            let known = Set(sessions.map(\.id))
            sessions += page.sessions.filter { !known.contains($0.id) }
            self.next = page.next
        } catch is CancellationError {
        } catch {
            self.error = MacTools.message(error)
        }
    }

    @discardableResult func change(_ session: PastSession, _ change: HistoryChange) async throws -> PastSession {
        let optimistic = session.applying(change)
        apply(optimistic)
        do {
            let updated: PastSession
            if demo != nil {
                updated = optimistic
                demo = demo?.map { $0.id == session.id ? updated : $0 }
                tools.past.set(updated, renamed: change.title != nil)
            } else {
                updated = try await tools.change(session.id, change, seed: session)
            }
            apply(updated)
            return updated
        } catch {
            apply(session)
            throw error
        }
    }

    /// A change made here or in another list of the same Mac's: one archived leaves this list and one unarchived comes
    /// back to it, in its place by when it was last used.
    func apply(_ session: PastSession) {
        if (session.archived ?? false) != archived {
            sessions.removeAll { $0.id == session.id }
        } else if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            if sessions[index] != session { sessions[index] = session }
        } else if loaded {
            let at = sessions.firstIndex { ($0.lastAt ?? 0) < (session.lastAt ?? 0) }
            // Past the last page read, it shows when that page loads.
            if at != nil || next == nil { sessions.insert(session, at: at ?? sessions.endIndex) }
        }
    }
}

@Observable
final class HistorySearch {
    nonisolated deinit {}

    private(set) var query = ""
    private(set) var results: [PastSession] = []
    private(set) var next: Cursor?
    private(set) var searching = false
    private(set) var error: String?

    @ObservationIgnored private let tools: MacTools
    @ObservationIgnored private let demo: HistoryStore?
    @ObservationIgnored private var cache: [String: SearchResults] = [:]
    @ObservationIgnored private var revision = 0

    init(tools: MacTools, demo: HistoryStore?) { self.tools = tools; self.demo = demo }

    func hasCached(_ text: String) -> Bool { demo != nil || cache[text] != nil }

    func search(_ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != query || (!searching && results.isEmpty && !text.isEmpty) else { return }
        revision += 1
        let request = revision
        query = text
        results = []; next = nil; error = nil; searching = false
        guard !text.isEmpty else { return }
        if let demo { results = demo.search(text); return }
        if let page = cache[text] { results = page.results; next = page.next; return }
        searching = true
        defer {
            if revision == request {
                searching = false
                if Task.isCancelled { query = "" }
            }
        }
        do {
            let page = try await tools.search(text, cursor: nil)
            guard !Task.isCancelled, revision == request else { return }
            if cache.count >= 30 { cache.removeAll() }
            cache[text] = page
            results = page.results; next = page.next
        } catch is CancellationError {
        } catch {
            if revision == request { self.error = MacTools.message(error) }
        }
    }

    func loadMore() async {
        guard let next, !searching else { return }
        let request = revision, text = query
        searching = true
        defer { if revision == request { searching = false } }
        do {
            let page = try await tools.search(text, cursor: next)
            guard !Task.isCancelled, revision == request else { return }
            let known = Set(results.map(\.id))
            results += page.results.filter { !known.contains($0.id) }
            self.next = page.next
        } catch is CancellationError {
        } catch {
            if revision == request { self.error = MacTools.message(error) }
        }
    }

    func apply(_ session: PastSession) {
        cache.removeAll()
        if let index = results.firstIndex(where: { $0.id == session.id }) { results[index] = session }
    }
}

extension PastSession {
    func applying(_ change: HistoryChange) -> PastSession {
        let custom = change.title.map { $0.isEmpty ? nil : $0 } ?? customTitle
        return PastSession(id: id, agent: agent, title: custom ?? title, project: project, cwd: cwd, branch: branch,
                           firstAt: firstAt, lastAt: lastAt, snippet: snippet, snippetUUID: snippetUUID, parentID: parentID,
                           pinned: change.archived == true ? false : change.pinned ?? pinned,
                           archived: change.pinned == true ? false : change.archived ?? archived, customTitle: custom)
    }

    var isPinned: Bool { pinned ?? false }
    var isArchived: Bool { archived ?? false }
}

extension RemoteSession {
    var historySeed: PastSession {
        PastSession(id: conversationID ?? id, agent: agent, title: title, project: project, cwd: cwd, branch: branch, lastAt: statusAt)
    }
}

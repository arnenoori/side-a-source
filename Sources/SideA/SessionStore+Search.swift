import AppKit
import SideACore
import SwiftUI

extension SessionStore {
    nonisolated static func savedListing(_ url: URL) async -> SessionsListing? {
        await Task.detached(priority: .utility) { () -> SessionsListing? in
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? SessionBridge.decode(data, as: SessionsListing.self)
        }.value
    }

    func applySavedListing(_ listing: SessionsListing) {
        results = listing.sessions.map(localized).filter { !archived.contains($0.id) }
        recentResults = results
        projects = listing.projects ?? []
        pinnedSessions = (listing.pinned ?? []).map(localized).filter { pins.contains($0.id) }
    }

    var searchSignature: [String] { filterArguments + [showArchived ? "archived" : "active"] }

    func filterRecent() {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard recentSignature == searchSignature else { return }
        let recent = recentResults.map(localized).filter { archived.contains($0.id) == showArchived }
        if text.isEmpty { if results != recent { results = recent }; return }
        guard (1...2).contains(text.count) else { return }
        results = recent.filter { $0.name.localizedStandardContains(text) || ($0.cwd ?? "").localizedStandardContains(text) }
    }

    func queryChanged() {
        searchTask?.cancel()
        filterRecent()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            await refresh()
        }
    }

    func refresh() async {
        filterRecent()
        searchRevision += 1
        let revision = searchRevision

        guard let bridge else {
            listError = "Install Python 3 to search your conversations."
            return
        }
        let text = query.trimmingCharacters(in: .whitespaces)
        let only = showArchived ? (archived.isEmpty ? ["--only-none"] : archived.flatMap { ["--only", $0] }) : []
        let args = text.isEmpty ? ["recent"] + filterArguments + only + pins.flatMap { ["--pin", $0] } : ["search"] + filterArguments + ["--", text]
        let listing: SessionsListing
        do {
            let data = try await bridge.data(args)
            listing = try await Task.detached(priority: .utility) { try SessionBridge.decode(data, as: SessionsListing.self) }.value
            if text.isEmpty, !filtered, !Task.isCancelled, revision == searchRevision {
                let url = snapshotURL
                Task.detached(priority: .background) { try? data.write(to: url, options: .atomic) }
            }
        } catch is CancellationError {
            return
        } catch {
            if revision == searchRevision, text == query.trimmingCharacters(in: .whitespaces) { listError = error.localizedDescription }
            return
        }
        guard !Task.isCancelled, revision == searchRevision, text == query.trimmingCharacters(in: .whitespaces) else { return }
        var sessions = listing.sessions.map(localized).filter { archived.contains($0.id) == showArchived }
        let listed = Set(sessions.map(\.id))
        let renamed = names.filter { $0.value.localizedStandardContains(text) && !listed.contains($0.key) }.map(\.key)
        if !text.isEmpty, !renamed.isEmpty,
           let extra = try? await bridge.request(["recent"] + filterArguments + renamed.flatMap { ["--only", $0] }, as: SessionsListing.self) {
            sessions = extra.sessions.map(localized).filter { archived.contains($0.id) == showArchived } + sessions
        }
        guard !Task.isCancelled, revision == searchRevision, text == query.trimmingCharacters(in: .whitespaces) else { return }
        listError = nil
        if text.isEmpty { recentResults = sessions; recentSignature = searchSignature }
        if sessions != results { withAnimation(Ink.ease) { results = sessions } } else { regroup() }
        refreshWireMetadata(sessions)
        if !showArchived, let found = listing.projects { projects = found }
        let pinned = showArchived ? [] : (listing.pinned?.map(localized) ?? pinnedSessions)
        if pinned != pinnedSessions { withAnimation(Ink.ease) { pinnedSessions = pinned } }
        if !warmed && !searching {
            warmed = true
            for id in waiting.compactMap(\.sessionID).prefix(2) + results.prefix(1).map(\.id) { prefetch(id) }
        }
    }

    static func group(_ results: [SessionInfo]) -> [ProjectGroup] {
        let present = Set(results.map(\.id))
        let children = Dictionary(grouping: results.filter { $0.parent.map(present.contains) == true }, by: { $0.parent ?? "" })
        func tree(_ session: SessionInfo, _ depth: Int) -> [ProjectGroup.Row] {
            [.init(session: session, depth: depth)] + (children[session.id] ?? []).sorted { ($0.firstTs ?? 0) < ($1.firstTs ?? 0) }.flatMap { tree($0, depth + 1) }
        }
        var order: [String] = []
        var rows: [String: [ProjectGroup.Row]] = [:]
        for root in results where root.parent.map(present.contains) != true {
            let path = root.cwd ?? ""
            if rows[path] == nil { order.append(path) }
            rows[path, default: []] += tree(root, 0)
        }
        return order.map { ProjectGroup(path: $0, name: $0.isEmpty ? "No folder" : URL(fileURLWithPath: $0).lastPathComponent, rows: rows[$0] ?? []) }
    }

    func step(_ delta: Int) {
        let listed = self.listed
        let done = Set(listed.finished.compactMap(\.finish.sessionID))
        let running = (byProject(listed.working) + (idleOpen ? byProject(listed.idle) : [])).flatMap(\.sessions)
        let sections = showsSections ? listed.waiting.compactMap(\.sessionID) + listed.finished.compactMap(\.finish.sessionID)
            + running.compactMap(\.sessionID) + visiblePins.map(\.id).filter { !done.contains($0) } : []
        let ids = searching ? results.map(\.id) : sections + groups.flatMap { $0.rows.map(\.session.id).filter { !done.contains($0) } }
        guard !ids.isEmpty else { return }
        let next = selectedID.flatMap { ids.firstIndex(of: $0) }.map { min(max($0 + delta, 0), ids.count - 1) } ?? 0
        desk.steppedTo = ids[next]; open(ids[next], at: searching ? results[next].snippets?.first?.uuid : nil)
        if ids.indices.contains(next + delta) { prefetch(ids[next + delta], at: searching ? results[next + delta].snippets?.first?.uuid : nil) }
    }


}

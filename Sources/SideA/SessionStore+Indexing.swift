import AppKit
import SideACore
import SwiftUI

extension SessionStore {
    static let indexLockDelay: Duration = .seconds(5)

    func updateIndexRemaining(_ count: Int) {
        if count >= 0, remaining != count { remaining = count }
    }

    func indexDelay(after count: Int) -> Duration {
        if count < 0 { return Self.indexLockDelay }
        return remaining != 0 ? .seconds(1) : .seconds(20)
    }

    func refreshWindowListing() async {
        if liveOwners.contains("window") { await refresh() }
    }

    func filesChanged(_ paths: [String]) {
        for path in paths {
            if path.hasSuffix(".jsonl") { changed.insert(path); changedAt = .now } else if path.contains("/.claude/sessions/") { liveLooks.run() }
        }
        scheduleChanges(after: .milliseconds(300))
    }

    func scheduleChanges(after delay: Duration) {
        guard !changed.isEmpty || !unindexed.isEmpty, changeTask == nil else { return }
        // Only the index is owed: wait out its spacing rather than wake every 300 ms for nothing.
        let wait = changed.isEmpty ? max(delay, indexedAt + Self.indexSpacing - .now) : delay
        changeTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            await self?.applyChanges()
        }
    }

    /// Each pass reloads the open conversation through the reader. Indexing is a Python process of its own, and the
    /// live list reads every process and port, so while sessions stream those run at most every `indexSpacing`:
    /// the first change after a quiet spell at once, the rest gathered. A session's status is a small file of its own
    /// that Claude writes whole, so it waits for none of this (`liveLooks`).
    private func applyChanges() async {
        let paths = changed
        changed = []
        unindexed.formUnion(paths)
        var retry = false
        defer {
            changeTask = nil
            scheduleChanges(after: retry ? Self.indexLockDelay : .milliseconds(300))
        }
        if !paths.isEmpty {
            for id in Set(cache.keys).union(inflight.keys).union(desk.wire.keys).union([selectedID].compactMap { $0 }) where paths.contains(where: { $0.contains(id) }) { invalidate(id) }
            await reloadOpen(paths)
        }
        guard !unindexed.isEmpty, ContinuousClock.now - indexedAt >= Self.indexSpacing else { return }
        let batch = unindexed
        unindexed = []
        indexedAt = .now
        // A transcript feeds the live row of the session writing it; Codex has no registry, so its rollouts are how
        // a new one shows up. A look since the last change has seen it.
        let ids = Set(live.compactMap(\.sessionID))
        if lookedAt < changedAt, batch.contains(where: { path in Self.rollout(path) || ids.contains { path.contains($0) } }) {
            await refreshLive()
        }
        if await index(paths: Array(batch)) == -1 {
            unindexed.formUnion(batch)
            retry = true
            return
        }
        // Reordering results under the pointer while someone browses a search would be worse than a stale score.
        if !searching { await refreshWindowListing() }

    }

    struct IndexProgress: Decodable { let remaining: Int; let indexed: Int; let sessions: Int }

    static let indexerRestsAfter: Duration = .seconds(600)

    /// Files that just changed go to the running helper: starting Python for them took fifty times the work itself. The
    /// catch-up on the whole history has a process of its own, and so has a pass the helper couldn't do.
    func indexed(_ paths: [String]?) async -> IndexProgress? {
        let args = ["index", "--seconds", "8"] + (paths ?? []).flatMap { ["--path", $0] }
        if let indexer, paths?.isEmpty == false {
            indexerRest?.cancel()
            let deletions = indexDeletions
            let progress = try? await indexer.request(args, as: IndexProgress.self, timeout: .seconds(60))
            indexerRest = Task { [weak self] in
                try? await Task.sleep(for: Self.indexerRestsAfter)
                guard !Task.isCancelled else { return }
                await self?.indexer?.stop()
            }
            if let progress { return progress }
            // Stopped because the index is being deleted: a process of its own would make it again.
            guard deletions == indexDeletions else { return nil }
        }
        guard let data = try? await store.bridgeOutput(["sessions"] + args, timeout: 60, priority: paths == nil ? .background : .userInitiated) else { return nil }
        return try? JSONDecoder().decode(IndexProgress.self, from: data)
    }

    /// Someone reading a page further back keeps it; "Jump to latest" brings the update.
    private func reloadOpen(_ paths: Set<String>) async {
        guard let id = selectedID, paths.contains(where: { $0.contains(id) }) else { return }
        if let uuid = detail?.focus {
            if (detail?.later ?? 0) == 0, let value = try? await loadPage(id, uuid), selectedID == id { detail = value }
            return
        }
        if usesWire, !finding, focus == nil, (detail?.later ?? 0) == 0, let id = selectedID, paths.contains(where: { $0.contains(id) }) {
            await loadWire(id, refresh: true)
            return
        }
        if let id = selectedID, paths.contains(where: { $0.contains(id) }), (detail?.later ?? 0) == 0,
           let value = try? await load(id), selectedID == id, (detail?.later ?? 0) == 0 {
            detail = value
        }
    }

    func invalidate(_ id: String) {
        cache[id] = nil
        if wireTasks[id] != nil { wirePending.insert(id) }
        if id != selectedID || !usesWire || finding || focus != nil || detail?.focus != nil {
            desk.wire[id] = nil
            wireDetails[id] = nil
        }
        generation[id, default: 0] += 1
        for key in pages.keys where key.hasPrefix(id + " ") { pages[key] = nil }
    }

}

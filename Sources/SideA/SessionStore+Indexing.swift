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
            if path.hasSuffix(".jsonl") { changed.insert(path) } else if path.contains("/.claude/sessions/") { registryChanged = true }
        }
        scheduleChanges(after: .milliseconds(300))
    }

    func scheduleChanges(after delay: Duration) {
        guard !changed.isEmpty || registryChanged || !unindexed.isEmpty, changeTask == nil else { return }
        // Only the index is owed: wait out its spacing rather than wake every 300 ms for nothing.
        let wait = changed.isEmpty && !registryChanged ? max(delay, indexedAt + Self.indexSpacing - .now) : delay
        changeTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            await self?.applyChanges()
        }
    }

    /// Each pass reloads the open conversation through the reader. Indexing is a Python process of its own, and the
    /// live list reads every process and port, so while sessions stream those run at most every `indexSpacing`:
    /// the first change after a quiet spell at once, the rest gathered.
    private func applyChanges() async {
        let paths = changed
        let registry = registryChanged
        changed = []
        registryChanged = false
        unindexed.formUnion(paths)
        var retry = false
        defer {
            changeTask = nil
            scheduleChanges(after: retry ? Self.indexLockDelay : .milliseconds(300))
        }
        if registry { await refreshLive() }
        if !paths.isEmpty {
            for id in Set(cache.keys).union(inflight.keys).union(desk.wire.keys).union([selectedID].compactMap { $0 }) where paths.contains(where: { $0.contains(id) }) { invalidate(id) }
            await reloadOpen(paths)
        }
        guard !unindexed.isEmpty, ContinuousClock.now - indexedAt >= Self.indexSpacing else { return }
        let batch = unindexed
        unindexed = []
        indexedAt = .now
        // A transcript feeds the live row of the session writing it; Codex has no registry, so its rollouts are how
        // a new one shows up.
        let ids = Set(live.compactMap(\.sessionID))
        if !registry, batch.contains(where: { path in Self.rollout(path) || ids.contains { path.contains($0) } }) {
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

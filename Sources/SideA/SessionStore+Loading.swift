import AppKit
import SideACore
import SwiftUI

extension SessionStore {
    func open(_ id: String, at uuid: String? = nil) {
        selectedID = id
        focus = uuid
        historyLimits = historyLimits.filter { $0.key == id }
        if usesWire, uuid == nil { openWire(id); return }
        if let uuid, cache[id]?.messages.contains(where: { $0.uuid == uuid }) != true {
            openAround(id, uuid)
            return
        }
        if let cached = cache[id] {
            if detail?.session.id != id { detail = cached }
            error = nil; loadError = nil
            loading = false
            return
        }
        loading = true
        Task {
            do {
                let value = try await load(id)
                if selectedID == id { detail = value; error = nil; loadError = nil }
            } catch {
                if selectedID == id { detail = nil; loadError = LoadFailure(id: id, message: error.localizedDescription) }
            }
            if selectedID == id || selectedID == nil { loading = false }
        }
    }

    private func openAround(_ id: String, _ uuid: String) {
        let key = id + " " + uuid
        if let page = pages[key] {
            detail = page
            focus = page.focus ?? uuid
            error = nil; loadError = nil
            loading = false
            return
        }
        loading = true
        Task {
            // Another session's own load owns the spinner; with nothing selected, no load does.
            defer { if selectedID == id || selectedID == nil { loading = false } }
            do {
                let page = try await loadPage(id, uuid)
                guard selectedID == id else { return }
                detail = page
                focus = page.focus
                error = nil; loadError = nil
            } catch {
                if selectedID == id { detail = nil; loadError = LoadFailure(id: id, message: error.localizedDescription) }
            }
        }
    }

    func loadPage(_ id: String, _ uuid: String) async throws -> SessionDetail {
        let key = id + " " + uuid
        if let page = pages[key] { return page }
        guard let reader else { throw BridgeFailure(message: "Install Python 3 to search sessions.") }
        var page = try await Task.detached {
            try await reader.request(["show", "--limit", "150", "--around", uuid, "--", id], as: SessionDetail.self, timeout: .seconds(60)).prepared()
        }.value
        page.session = localized(page.session)
        page.forks = page.forks.map(localized)
        page.parent = page.parent.map(localized)
        // Pages are search-only and short-lived; the newest messages stay the conversation's cached view.
        pages[key] = page
        if pages.count > 8, let other = pages.keys.first(where: { $0 != key }) { pages.removeValue(forKey: other) }
        return page
    }

    func showLatest() {
        guard let id = selectedID else { return }
        focus = nil
        open(id)
    }

    func prefetch(_ id: String, at uuid: String? = nil) {
        if usesWire, uuid == nil {
            guard wireTasks.count < 2 else { return }
            Task { await loadWire(id); _ = try? await wireMetadata(id) }
            return
        }
        if let uuid {
            guard pages[id + " " + uuid] == nil, cache[id]?.messages.contains(where: { $0.uuid == uuid }) != true, inflight.count < 2 else { return }
            Task { _ = try? await loadPage(id, uuid) }
            return
        }
        // One guess at a time, so a real open never waits behind several.
        guard cache[id] == nil, inflight[id] == nil, inflight.count < 2 else { return }
        Task { _ = try? await load(id) }
    }

    func remoteReply(_ args: [String]) async throws -> Data {
        if let source = transcriptSource {
            if remoteReader == nil {
                remoteReader = SessionBridge(python: source.python, bridge: source.bridge, root: source.root,
                                             environment: ["HOME": source.home.path, "PATH": "/usr/bin:/bin"])
            }
        } else if reader == nil {
            warm()
        }
        guard let reader = remoteReader ?? reader else { throw BridgeFailure(message: "Side A can't read sessions on this Mac.") }
        return try await reader.data(args, timeout: .seconds(60))
    }

    /// Search has its own interpreter even in the harness, and cannot queue behind a transcript page.
    func remoteSearch(_ args: [String]) async throws -> Data {
        if remoteSearchBridge == nil {
            if let source = transcriptSource {
                remoteSearchBridge = SessionBridge(python: source.python, bridge: source.bridge, root: source.root,
                                                   environment: ["HOME": source.home.path, "PATH": "/usr/bin:/bin"])
            } else if let python = store.python, let url = store.bridgeURL {
                remoteSearchBridge = SessionBridge(python: python, bridge: url, root: store.root)
            }
        }
        guard let remoteSearchBridge else { throw BridgeFailure(message: "Side A can't search sessions on this Mac.") }
        return try await remoteSearchBridge.data(args)
    }

    func loadEarlier() {
        guard let id = selectedID, detail?.session.id == id else { return }
        invalidate(id)
        historyLimits[id] = max(historyLimits[id] ?? 150, detail?.messages.count ?? 150) + 300
        Task {
            if let value = try? await load(id), selectedID == id { detail = value }
        }
    }

    func load(_ id: String) async throws -> SessionDetail {
        if let cached = cache[id] { return cached }
        let limit = historyLimits[id] ?? 150
        let started = generation[id, default: 0]
        if let running = inflight[id], running.limit == limit { return try await running.task.value }
        guard let reader else { throw BridgeFailure(message: "Install Python 3 to search sessions.") }
        let task = Task.detached {
            try await reader.request(["show", "--limit", String(limit), "--", id], as: SessionDetail.self, timeout: .seconds(60)).prepared()
        }
        inflight[id] = (limit, task)
        defer { if inflight[id]?.limit == limit { inflight[id] = nil } }
        var value = try await task.value
        value.session = localized(value.session)
        value.forks = value.forks.map(localized)
        value.parent = value.parent.map(localized)
        // A file change during the load means this copy is already old: return it, don't keep it.
        guard generation[id, default: 0] == started else { return value }
        cache[id] = value
        recency.removeAll { $0 == id }
        recency.append(id)
        if recency.count > 24 { cache[recency.removeFirst()] = nil }
        return value
    }

}

import Foundation
import SideACore
import SideAProtocol

extension SessionPrefs {
    var classic: Bool { defaults.bool(forKey: Self.classicKey) }
}

extension SessionStore {
    func viewerAbilities(_ live: LiveSession) -> Set<SessionAbility> {
        if live.provider == .codex { return store.remote.codex.row(live)?.abilities ?? [] }
        guard live.provider == .claude, live.hosted != nil, live.status.isIdle,
              !store.island.pending.contains(where: { $0.request.sessionID != nil && $0.request.sessionID == live.sessionID || $0.request.pid == live.pid }) else { return [] }
        return [.compact]
    }

    var usesWire: Bool { (!store.isDemo || transcriptSource != nil) && !desk.prefs.classic }

    func wireMetadata(_ id: String) async throws -> SessionDetail {
        let value = try await metadataCache.value(id, ttl: 30, generation: generation[id, default: 0]) { [self] in
            try SessionBridge.decode(try await remoteReply(["show", "--limit", "1", "--", id]), as: SessionDetail.self)
        }
        var meta = value
        meta.messages = []
        let recent = results.first { $0.id == id && ($0.lastTs ?? 0) >= (meta.session.lastTs ?? 0) }
        meta.session = localized(recent ?? meta.session)
        meta.forks = meta.forks.map(localized)
        meta.parent = meta.parent.map(localized)
        wireDetails = wireDetails.filter { desk.wire[$0.key] != nil }
        wireDetails[id] = meta
        return meta
    }

    func refreshWireMetadata(_ sessions: [SessionInfo]) {
        guard usesWire, var detail, detail.messages.isEmpty,
              let session = sessions.first(where: { $0.id == detail.session.id }) else { return }
        detail.session = session
        self.detail = detail
        wireDetails[session.id] = detail
    }

    func openWire(_ id: String) {
        if desk.wire[id] != nil, let held = wireDetails[id] { detail = held; error = nil; loadError = nil }
        loading = desk.wire[id] == nil
        Task {
            do {
                async let metadata = wireMetadata(id)
                await loadWire(id)
                let value = try await metadata
                guard selectedID == id else { return }
                guard desk.wire[id] != nil else { throw BridgeFailure(message: "Side A couldn't read this conversation.") }
                detail = value
                error = nil; loadError = nil
            } catch {
                if selectedID == id { detail = nil; loadError = LoadFailure(id: id, message: error.localizedDescription) }
            }
            if selectedID == id { loading = false }
        }
    }

    func loadClassicSelection() {
        guard let id = selectedID else { return }
        Task {
            do {
                let value = try await load(id)
                if selectedID == id { detail = value }
            } catch {
                if selectedID == id { loadError = LoadFailure(id: id, message: error.localizedDescription) }
            }
        }
    }

    /// An open, hover and file notification share a run. A notification during that run owes one more delta.
    func loadWire(_ id: String, refresh: Bool = false) async {
        guard !store.isDemo || transcriptSource != nil else { return }
        if let task = wireTasks[id] {
            if refresh { wirePending.insert(id) }
            await task.value
            return
        }
        guard refresh || desk.wire[id] == nil else { desk.keepWire(id); return }
        let task = Task { [self] in
            repeat {
                wirePending.remove(id)
                await readWire(id)
            } while wirePending.contains(id) && !Task.isCancelled
            wireTasks[id] = nil
        }
        wireTasks[id] = task
        await task.value
    }

    private func readWire(_ id: String) async {
        do {
            for _ in 0..<64 {
                let cursor = desk.wire[id]?.after
                let options = cursor.map { ["--after", $0.raw] } ?? []
                let page = try await wirePage(["show", "--format", "remote", "--limit", String(WireWindow.page)] + options + ["--", id])
                let held = desk.wire[id]
                if let held, page.reset || held.generation != page.generation {
                    desk.wire[id] = nil
                    continue
                }
                guard await mergeWire(page, id: id, earlier: false) else {
                    desk.wire[id] = nil
                    continue
                }
                desk.keepWire(id)
                desk.settle(id, said: page.messages.filter { $0.role == .user }.map { ($0.shownText ?? "", $0.at) })
                if !page.hasMoreAfter { return }
            }
        } catch {
            Self.wireLog.error("transcript not read: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func wirePage(_ arguments: [String]) async throws -> TranscriptPage {
        let data = try await remoteReply(arguments)
        return try await Task.detached { try RemoteTranscript.page(data) }.value
    }

    /// The window can change while Markdown is prepared. Retry against that newer window, preserving both pages.
    private func mergeWire(_ page: TranscriptPage, id: String, earlier: Bool) async -> Bool {
        for _ in 0..<8 {
            let held = desk.wire[id]
            let merged = await Task.detached { () -> WireWindow? in
                guard var held else { return earlier ? nil : WireWindow(page) }
                return (earlier ? held.prepend(page) : held.append(page)) ? held : nil
            }.value
            guard let merged else { return false }
            guard desk.wire[id]?.revision == held?.revision, desk.wire[id]?.generation == held?.generation else { continue }
            desk.wire[id] = merged
            return true
        }
        return false
    }

    func loadWireEarlier(_ id: String) {
        guard let cursor = desk.wire[id]?.before, !desk.wireLoading.contains(id) else { return }
        desk.wireLoading.insert(id)
        Task {
            defer { desk.wireLoading.remove(id) }
            do {
                let page = try await wirePage(["show", "--format", "remote", "--limit", String(WireWindow.page), "--before", cursor.raw, "--", id])
                if !(await mergeWire(page, id: id, earlier: true)) { await loadWire(id, refresh: true) }
            } catch { Self.wireLog.error("earlier transcript not read: \(error.localizedDescription, privacy: .public)") }
        }
    }
}

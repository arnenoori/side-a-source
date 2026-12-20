import Foundation
import SideAProtocol
import SideARemoteKit

/// Polls a subagent's incremental transcript cursor into a `TranscriptStore`, slowing down when idle or failing.
enum SubagentPoller {
    @MainActor
    static func follow(_ ref: SubagentRef, using client: () async throws -> RemoteClient, into store: TranscriptStore) async {
        var failures = 0
        var rows: [TranscriptMessage] = []
        var generation = "", cursor: Cursor?
        var changedAt = ContinuousClock.now
        while !Task.isCancelled {
            var more = false
            do {
                // The newest rows once, then only what came after them: a poll that finds nothing new costs a few hundred bytes.
                let page = try await client().transcript(ref.parent, cursor.map { .after($0) } ?? .latest, limit: 200, agent: ref.agentID)
                failures = 0
                let before = rows
                if cursor == nil || page.reset || page.generation != generation {
                    rows = page.messages
                    generation = page.generation
                } else {
                    for message in page.replaced + page.messages {
                        if let index = rows.firstIndex(where: { $0.seq == message.seq }) { rows[index] = message } else { rows.append(message) }
                    }
                    rows.sort { $0.seq < $1.seq }
                }
                cursor = page.after
                more = page.hasMoreAfter
                if rows != before {
                    changedAt = .now
                    store.set(rows, hasEarlier: false, for: ref.key)
                }
            } catch {
                failures += 1
            }
            if more { continue }
            let still = ContinuousClock.now - changedAt > .seconds(60)
            try? await Task.sleep(for: .seconds(failures > 0 ? min(60, 3 << min(failures, 5)) : still ? 15 : 3))
        }
    }
}

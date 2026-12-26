import Foundation
import SideAProtocol

/// Persistent, synced diff review state per session (viewed file paths + inline line/range annotations),
/// plus a deterministic prompt formatter for sending focused review feedback back to an agent.
public final class DiffReviewStore: @unchecked Sendable {
    public static let maxSessions = 120
    public static let maxViewedFiles = 2000
    public static let maxCommentsPerSession = 100
    public static let maxCommentBodyChars = 2000

    private let url: URL
    private let lock = NSLock()
    private var entries: [SessionKey: DiffReviewState]?

    public init(url: URL) {
        self.url = url
    }

    public func state(for session: SessionKey) -> DiffReviewState {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return entries?[session] ?? DiffReviewState()
    }

    @discardableResult
    public func save(_ incoming: DiffReviewState, for session: SessionKey,
                     now: Timestamp = Date().timeIntervalSince1970) throws -> DiffReviewState {
        let cleaned = Self.sanitize(incoming, now: now)
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        var current = entries ?? [:]
        if cleaned.viewed.isEmpty && cleaned.comments.isEmpty {
            current.removeValue(forKey: session)
        } else {
            current[session] = cleaned
        }
        if current.count > Self.maxSessions {
            let keep = current.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(Self.maxSessions)
            current = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Under the lock: each save writes the whole file, so one that landed late would put older reviews back.
        try PrivateFiles.writePrivate(encoder.encode(current), to: url)
        entries = current
        return cleaned
    }

    public static func sanitize(_ state: DiffReviewState, now: Timestamp) -> DiffReviewState {
        var seenFiles: Set<String> = []
        let viewed = state.viewed.compactMap { raw -> String? in
            let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, path.count <= 500, !path.contains("\0"), seenFiles.insert(path).inserted else { return nil }
            return path
        }
        var seenIDs: Set<String> = []
        let comments = state.comments.compactMap { item -> WireDiffComment? in
            let id = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = item.path.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = item.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !path.isEmpty, !body.isEmpty, item.startLine > 0,
                  seenIDs.insert(id).inserted else { return nil }
            let start = item.startLine
            let end = max(start, item.endLine)
            let quote = item.quote.map { String($0.prefix(300)) }
            return WireDiffComment(
                id: id,
                path: path,
                scope: item.scope,
                startLine: start,
                endLine: end,
                side: item.side,
                body: String(body.prefix(maxCommentBodyChars)),
                quote: quote,
                at: item.at > 0 ? item.at : now
            )
        }
        return DiffReviewState(
            viewed: Array(viewed.prefix(maxViewedFiles)),
            comments: Array(comments.prefix(maxCommentsPerSession)),
            updatedAt: now
        )
    }

    /// Formats inline line/range annotations as one structured message to hand back to an agent.
    public static func formatMessage(_ comments: [WireDiffComment]) -> String {
        guard !comments.isEmpty else { return "" }
        var lines = ["Please address these diff review notes:", ""]
        for note in comments {
            let range = note.startLine == note.endLine
                ? "L\(note.startLine)"
                : "L\(note.startLine)-L\(note.endLine)"
            let sideTag = note.side == .old ? " (removed)" : ""
            lines.append("- `\(note.path):\(range)`\(sideTag): \(note.body)")
            if let quote = note.quote?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty {
                lines.append("  > `\(quote)`")
            }
        }
        return lines.joined(separator: "\n")
    }

    private func loadIfNeeded() {
        guard entries == nil else { return }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SessionKey: DiffReviewState].self, from: data) else {
            entries = [:]
            return
        }
        entries = decoded
    }
}

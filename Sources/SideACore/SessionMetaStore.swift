import Foundation
import SideAProtocol

/// Persistent store for agent-authored card checkpoints, parent-child session lineage overrides,
/// per-session read acknowledgements, and mute toggles (shared by Mac, Remote, and the `sidea` CLI).
public final class SessionMetaStore: @unchecked Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public var checkpoint: String?
        public var parentSessionID: SessionKey?
        public var lastReadAt: Timestamp?
        public var muted: Bool
        public var updatedAt: Timestamp

        public init(checkpoint: String? = nil, parentSessionID: SessionKey? = nil,
                    lastReadAt: Timestamp? = nil, muted: Bool = false, updatedAt: Timestamp = 0) {
            self.checkpoint = checkpoint
            self.parentSessionID = parentSessionID
            self.lastReadAt = lastReadAt
            self.muted = muted
            self.updatedAt = updatedAt
        }
    }

    public static let maxCheckpointChars = 160
    public static let maxEntries = 400

    private struct DiskStamp: Equatable {
        let modified: Date?
        let size: UInt64?
        let inode: UInt64?
    }

    private let url: URL
    private let lock = NSLock()
    private var entries: [SessionKey: Entry]?
    private var loadedStamp: DiskStamp?

    public init(url: URL) {
        self.url = url
    }

    public func entry(for session: SessionKey) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        return entries?[session]
    }

    public func setCheckpoint(_ text: String?, for session: SessionKey, now: Timestamp = Date().timeIntervalSince1970) {
        let cleaned = text
            .map { Redact.secrets($0).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : String($0.prefix(Self.maxCheckpointChars)) }
        mutate(session, now: now) { $0.checkpoint = cleaned }
    }

    public func setParent(_ parentID: SessionKey?, for session: SessionKey, now: Timestamp = Date().timeIntervalSince1970) {
        let cleaned = parentID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned != session else { return }
        mutate(session, now: now) { $0.parentSessionID = cleaned?.isEmpty == false ? cleaned : nil }
    }

    public func acknowledgeRead(for session: SessionKey, at: Timestamp = Date().timeIntervalSince1970) {
        mutate(session, now: at) { entry in
            entry.lastReadAt = max(entry.lastReadAt ?? 0, at)
        }
    }

    public func setMuted(_ muted: Bool, for session: SessionKey, now: Timestamp = Date().timeIntervalSince1970) {
        mutate(session, now: now) { $0.muted = muted }
    }

    /// True when the session has a reply newer than the user's last acknowledged view.
    public func isUnread(session: SessionKey, lastReplyAt: Timestamp?, status: SessionStatus) -> Bool {
        guard status == .finished || status == .waiting || status == .idle,
              let lastReplyAt, lastReplyAt > 0 else { return false }
        let readAt = entry(for: session)?.lastReadAt ?? 0
        return lastReplyAt > readAt
    }

    private func mutate(_ session: SessionKey, now: Timestamp, _ update: (inout Entry) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        loadIfNeeded()
        var map = entries ?? [:]
        var item = map[session] ?? Entry(updatedAt: now)
        update(&item)
        item.updatedAt = now
        if item.checkpoint == nil && item.parentSessionID == nil && item.lastReadAt == nil && !item.muted {
            map.removeValue(forKey: session)
        } else {
            map[session] = item
        }
        if map.count > Self.maxEntries {
            let kept = map.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(Self.maxEntries)
            map = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        entries = map

        if let data = try? JSONEncoder().encode(map) {
            // swiftlint:disable:next swallowed_try -- best-effort metadata persistence; in-memory state stays authoritative
            try? PrivateFiles.writePrivate(data, to: url)
            loadedStamp = Self.diskStamp(for: url)
        }
    }

    private func loadIfNeeded() {
        let stamp = Self.diskStamp(for: url)
        if entries != nil, stamp == loadedStamp { return }
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([SessionKey: Entry].self, from: data) else {
            if entries == nil { entries = [:] }
            loadedStamp = stamp
            return
        }
        entries = decoded
        loadedStamp = stamp
    }

    private static func diskStamp(for url: URL) -> DiskStamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return DiskStamp(
            modified: attrs[.modificationDate] as? Date,
            size: (attrs[.size] as? NSNumber)?.uint64Value,
            inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }
}

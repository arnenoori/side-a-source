import Foundation

/// The words for the Live Activity's focus, by the tag a push names it with (`ActivityFocusTag`), in the App Group's
/// `Library/Caches/activity-focus/<mac>/`: kept out of backups, and only while that Mac's Live Activity is on, since the
/// app keeps the folder only then and the Service Extension writes into none it doesn't find. One file per writer and
/// tag, so the app (`<tag>.json`) and the Service Extension (`<tag>.done.json`) never write over each other's.
public enum ActivityFocusCache {
    /// What the app last saw of a session.
    public struct Entry: Codable, Hashable, Sendable {
        /// The paired Mac's id and the session's, for its links.
        public var mac: String
        public var session: String
        public var title: String
        /// The step the app last saw while it worked, and when; only that turn's, and only while fresh, is shown.
        public var step: String?
        public var stepAt: Date?

        public init(mac: String, session: String, title: String, step: String? = nil, stepAt: Date? = nil) {
            self.mac = mac; self.session = session; self.title = title; self.step = step; self.stepAt = stepAt
        }
    }

    /// A finished turn's words, from its FINISHED notification.
    public struct Done: Codable, Hashable, Sendable {
        public var mac: String
        public var session: String
        public var title: String
        public var summary: String?
        /// When the Mac sent the notification.
        public var finishedAt: Date

        public init(mac: String, session: String, title: String, summary: String?, finishedAt: Date) {
            self.mac = mac; self.session = session; self.title = title; self.summary = summary; self.finishedAt = finishedAt
        }
    }

    /// What the Live Activity draws for a tag.
    public struct Words: Equatable, Sendable {
        public var entry: Entry?
        public var done: Done?
        public var mac: String? { entry?.mac ?? done?.mac }
        public var session: String? { entry?.session ?? done?.session }
        public var title: String? { entry?.title ?? done?.title }
        public init(entry: Entry?, done: Done?) { self.entry = entry; self.done = done }
    }

    /// Files not written for this long go: a session not seen in a day is no Live Activity's focus.
    public static let keep: TimeInterval = 24 * 3600
    /// An entry the app sees unchanged is written again once it is this old. Its date is what `prune` reads, here and in the
    /// Service Extension while the app is closed: a session idle for days is still listed, and its words must outlast that.
    public static let refresh: TimeInterval = keep / 2

    /// The real store, or with `demo`, the one `--demo` and the debug gallery write, so they never touch the real one.
    public static func root(demo: Bool = false) -> URL? {
        SharedStorage.container?.appending(path: demo ? "Library/Caches/activity-focus-demo" : "Library/Caches/activity-focus", directoryHint: .isDirectory)
    }

    static func folder(_ mac: String, in root: URL) -> URL {
        root.appending(path: mac.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "_", directoryHint: .isDirectory)
    }

    // MARK: The widget

    public static func words(_ tag: String, in root: URL? = root()) -> Words? {
        guard let root, let macs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return nil }
        for mac in macs {
            let entry = read(Entry.self, mac.appending(path: "\(tag).json"))
            let done = read(Done.self, mac.appending(path: "\(tag).done.json"))
            if entry != nil || done != nil { return Words(entry: entry, done: done) }
        }
        return nil
    }

    // MARK: The app

    /// Keeps a folder for each Mac in `on` and removes every other: one turned off or no longer paired.
    public static func keep(macs on: Set<String>, in root: URL? = root()) {
        guard let root else { return }
        let wanted = Set(on.map { folder($0, in: root).lastPathComponent })
        let present = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in present where !wanted.contains(folder.lastPathComponent) { remove(folder) }
        if !on.isEmpty { excludeFromBackup(root) }
        for mac in on {
            do {
                try FileManager.default.createDirectory(at: folder(mac, in: root), withIntermediateDirectories: true,
                                                        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            } catch {
                RemoteLog.error(.push, "couldn't keep the Live Activity's words: \(error.localizedDescription)")
            }
        }
    }

    /// Writes the app's entry unless it is already there as it is and was written within `refresh`.
    public static func write(_ entry: Entry, tag: String, now: Date = .now, in root: URL? = root()) {
        guard let root else { return }
        let folder = folder(entry.mac, in: root)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let url = folder.appending(path: "\(tag).json")
        if read(Entry.self, url) == entry, now.timeIntervalSince(written(url)) < refresh { return }
        save(entry, to: url)
    }

    public static func entry(_ tag: String, mac: String, in root: URL? = root()) -> Entry? {
        guard let root else { return nil }
        return read(Entry.self, folder(mac, in: root).appending(path: "\(tag).json"))
    }

    public static func done(_ tag: String, mac: String, in root: URL? = root()) -> Done? {
        guard let root else { return nil }
        return read(Done.self, folder(mac, in: root).appending(path: "\(tag).done.json"))
    }

    /// The turn this summary was about is over once its session works again.
    public static func removeDone(_ tag: String, mac: String, in root: URL? = root()) {
        guard let root else { return }
        let url = folder(mac, in: root).appending(path: "\(tag).done.json")
        if FileManager.default.fileExists(atPath: url.path) { remove(url) }
    }

    /// Removes what nothing has written for `keep`.
    public static func prune(now: Date = .now, in root: URL? = root()) {
        guard let root, let macs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for mac in macs {
            let files = (try? FileManager.default.contentsOfDirectory(at: mac, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in files where now.timeIntervalSince(written(file)) > keep { remove(file) }
        }
    }

    public static func removeAll(in root: URL? = root()) {
        guard let root, FileManager.default.fileExists(atPath: root.path) else { return }
        remove(root)
    }

    // MARK: The Service Extension

    /// Writes a finished turn's words, only into the folder the app keeps for that Mac while its Live Activity is on.
    public static func write(_ done: Done, tag: String, in root: URL? = root()) {
        guard let root else { return }
        let folder = folder(done.mac, in: root)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        save(done, to: folder.appending(path: "\(tag).done.json"))
    }

    // MARK: Files

    private static func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        do { return try JSONDecoder().decode(type, from: data) } catch {
            RemoteLog.error(.push, "the Live Activity's words were unreadable: \(error.localizedDescription)")
            return nil
        }
    }

    private static func written(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    private static func save(_ value: some Encodable, to url: URL) {
        do {
            try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            RemoteLog.error(.push, "couldn't keep the Live Activity's words: \(error.localizedDescription)")
        }
    }

    /// `Library/Caches` already stays out of backups; this says so for the folder itself, wherever the container is.
    private static func excludeFromBackup(_ root: URL) {
        var root = root
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
        } catch {
            RemoteLog.error(.push, "couldn't keep the Live Activity's words out of backups: \(error.localizedDescription)")
        }
    }

    private static func remove(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) } catch {
            RemoteLog.error(.push, "couldn't remove the Live Activity's words: \(error.localizedDescription)")
        }
    }
}

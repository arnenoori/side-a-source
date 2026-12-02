import ActivityKit
import CryptoKit
import Foundation
import SideAProtocol
import SideARemoteShared

/// Keeps `ActivityFocusCache` up to date with every session the app lists, under the tag each Mac's pushes name it by, and
/// redraws a Live Activity whose focus just got its words. The push said which session; only this phone knows its title.
@MainActor
enum ActivityFocusPublisher {
    /// A step unchanged this long is stamped as seen again; sooner, nothing is rewritten for every state the app hears.
    static let restamp: TimeInterval = 30
    /// A redraw for a new step at most this often; a new title redraws at once.
    static let redrawEvery: TimeInterval = 10
    static let pruneEvery: TimeInterval = 10 * 60
    private static var redrawn: [String: Date] = [:]
    /// What the last publish wrote from: the app refreshes on every state it hears, most of which change none of it.
    private static var last: (words: [String], on: Set<String>, at: Date)?
    private static var pruned: Date?

    /// What one session gives the store.
    struct Fresh: Equatable {
        var entry: ActivityFocusCache.Entry
        /// When it last went working, by the Mac's clock, as a connected Mac says it: not from a state kept since before
        /// a launch, which would make a session that finished look as if it had just started again.
        var workingSince: Date?
    }

    /// `macs` are the Macs whose sessions to name now; `paired` every paired Mac, whose words stay while it's offline. A Mac
    /// whose Live Activity is off, here or in Settings, keeps no words at all.
    static func publish(_ macs: [AppModel], paired: Set<String>, now: Date = .now, keychain: SharedKeychain = .shared,
                        on enabled: @MainActor (String) -> Bool = liveActivityOn) {
        let on = Set(paired.filter(enabled))
        let models = macs.filter { !$0.isDemo && on.contains($0.macID) }
        let words = models.flatMap { model in
            model.sessions.sessions.map { [model.macID, $0.id, model.sessions.title($0), $0.status == .working ? $0.step ?? "" : "-"].joined(separator: "\u{1F}") }
        }
        if let last, last.words == words, last.on == on, now.timeIntervalSince(last.at) < restamp { return }
        last = (words, on, now)
        let wrote = store(entries(models, now: now) { key(for: $0, keychain: keychain) }, on: on, now: now)
        if pruned.map({ now.timeIntervalSince($0) >= pruneEvery }) ?? true {
            pruned = now
            ActivityFocusCache.prune(now: now)
        }
        redraw(changed: wrote.changed, titled: wrote.titled, now: now)
    }

    /// Writes `fresh` into the store, keeping a folder for each Mac in `on` and none for any other.
    static func store(_ fresh: [String: Fresh], on: Set<String>, now: Date,
                      root: URL? = ActivityFocusCache.root()) -> (changed: Set<String>, titled: Set<String>) {
        ActivityFocusCache.keep(macs: on, in: root)
        var changed: Set<String> = [], titled: Set<String> = []
        for (tag, fresh) in fresh {
            let mac = fresh.entry.mac
            let kept = ActivityFocusCache.entry(tag, mac: mac, in: root)
            let entry = merged(kept, fresh: fresh.entry, now: now)
            // Working since after that turn finished: the summary kept was the turn before's.
            if let since = fresh.workingSince, let done = ActivityFocusCache.done(tag, mac: mac, in: root), done.finishedAt < since {
                ActivityFocusCache.removeDone(tag, mac: mac, in: root)
            }
            if kept?.title != entry.title { titled.insert(tag) }
            if kept?.title != entry.title || kept?.step != entry.step { changed.insert(tag) }
            ActivityFocusCache.write(entry, tag: tag, now: now, in: root)
        }
        return (changed, titled)
    }

    static func clear() {
        last = nil
        ActivityFocusCache.removeAll()
    }

    static func liveActivityOn(_ macID: String) -> Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled && NotificationPrefs.stored(for: macID).liveActivity
    }

    static func key(for macID: String, keychain: SharedKeychain) -> PushKey? {
        guard let stored = keychain.data("pushKey.\(macID)"), stored.count == 4 + 32 else { return nil }
        return PushKey(key: SymmetricKey(data: stored.dropFirst(4)), keyID: Data(stored.prefix(4)))
    }

    /// Every listed session of each Mac this phone holds a push key for, under its tag.
    static func entries(_ macs: [AppModel], now: Date, key: (String) -> PushKey?) -> [String: Fresh] {
        var entries: [String: Fresh] = [:]
        for model in macs {
            guard let key = key(model.macID) else { continue }
            let tag = ActivityFocusTag.maker(key)
            let live = model.mac.state == .live
            for session in model.sessions.sessions {
                let working = session.status == .working
                let step = working ? session.step.map(RequestText.visible).flatMap { $0.isEmpty ? nil : $0 } : nil
                let entry = ActivityFocusCache.Entry(mac: model.macID, session: session.id, title: RequestText.visible(model.sessions.title(session)),
                                                     step: step, stepAt: step == nil ? nil : now)
                let since = working && live ? session.statusAt.map { Date(timeIntervalSince1970: $0) } : nil
                entries[tag(session.id)] = Fresh(entry: entry, workingSince: since)
            }
        }
        return entries
    }

    /// A step seen again soon keeps when it was first seen, so the file isn't rewritten for it.
    static func merged(_ kept: ActivityFocusCache.Entry?, fresh: ActivityFocusCache.Entry, now: Date) -> ActivityFocusCache.Entry {
        var entry = fresh
        if let kept, kept.step == fresh.step, let stamped = kept.stepAt, now.timeIntervalSince(stamped) < restamp { entry.stepAt = stamped }
        return entry
    }

    /// A Live Activity is drawn when an update arrives; one whose focus just got words is drawn again, with the content it has.
    private static func redraw(changed: Set<String>, titled: Set<String>, now: Date) {
        guard !changed.isEmpty else { return }
        var due: Set<String> = []
        for activity in Activity<MacActivityAttributes>.activities where activity.activityState == .active {
            guard let tag = activity.content.state.focus, changed.contains(tag) else { continue }
            if !titled.contains(tag), let last = redrawn[activity.id], now.timeIntervalSince(last) < redrawEvery { continue }
            redrawn[activity.id] = now
            due.insert(activity.id)
        }
        guard !due.isEmpty else { return }
        Task {
            for activity in Activity<MacActivityAttributes>.activities where due.contains(activity.id) { await activity.update(activity.content) }
        }
    }
}

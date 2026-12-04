import SideAProtocol

extension SyncEngine {
    /// A transcript on screen: its feed, and presence saying it's the one being read. Each call needs its own `unwatch`.
    public func watch(_ session: SessionKey) async -> TranscriptFeed {
        watcherCount[session, default: 0] += 1
        let feed = transcript(session)
        if let saved = recentWindows.removeValue(forKey: session) {
            recentWindowOrder.removeAll { $0 == session }
            await feed.seed(saved)
        }
        await setViewing(session)
        return feed
    }

    /// The screen that called `watch` went away. The feed closes with the last screen on its session, and presence
    /// clears only if no other session took over in the meantime.
    public func unwatch(_ session: SessionKey) async {
        let left = (watcherCount[session] ?? 1) - 1
        watcherCount[session] = left > 0 ? left : nil
        guard left <= 0 else { return }
        if let feed = feeds.removeValue(forKey: session) {
            recentWindows[session] = await feed.window
            recentWindowOrder.removeAll { $0 == session }
            recentWindowOrder.append(session)
            while recentWindowOrder.count > 12 { recentWindows[recentWindowOrder.removeFirst()] = nil }
            await feed.close()
        }
        if viewing == session, watcherCount[session] == nil { await setViewing(nil) }
    }

}

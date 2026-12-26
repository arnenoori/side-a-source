import Foundation
import SideACore

@MainActor private enum AccountPromptSweep {
    struct Retry {
        let at: Double
        var tries: Int
        var last: Date
    }
    struct Watch {
        var last = Date.distantPast
        var running = false
        var firstSeen: [String: Date] = [:]
        var settled: Set<String> = []
        /// Sessions whose login Autopilot moved recently, keyed by session key and/or conversation id.
        var movedAt: [String: Date] = [:]
        /// Most recent auto-resume attempt per session key, so a stuck pane isn't retried endlessly.
        var tried: [String: Retry] = [:]
        var filesSeen = Date.distantPast
        var filesChecked = Date.distantPast
    }
    static var stores: [ObjectIdentifier: Watch] = [:]
    /// A resume of a long transcript can take this long to draw its first screen.
    static let window: TimeInterval = 180
    /// How long after a login swap Side A watches its moved sessions for the account dialog or a stale limit menu.
    static let swapWindow: TimeInterval = 600
    /// Claude re-reads Keychain within ~30 s of a swap; leave a stale limit menu alone until then.
    static let limitSettle: TimeInterval = 45
    /// Refusals older than this are left to the user.
    static let refusalWindow: TimeInterval = 3 * 3600
}

extension AccountStore {
    /// Marks sessions moved by an Autopilot swap so they are re-checked for Claude's account prompt and limit menu.
    func noteAccountSwap(sessions moved: [RotationRecord.Session], at epoch: Double) {
        let me = ObjectIdentifier(self)
        var watch = AccountPromptSweep.stores[me] ?? .init()
        let date = Date(timeIntervalSince1970: epoch)
        let movedKeys = Set(moved.map(\.id))
        for live in sessions.live where live.provider == .claude && movedKeys.contains(WireBuilders.key(live)) {
            if let hosted = live.hosted, let entry = self.hosted.sessions.first(where: { $0.name == hosted }) {
                let key = "hosted \(entry.name) \(entry.created)"
                watch.settled.remove(key)
                watch.movedAt[key] = date
            } else {
                let key = "own \(live.pid) \(live.started ?? 0)"
                watch.settled.remove(key)
                watch.movedAt[key] = date
            }
            if let id = live.sessionID { watch.movedAt[id] = date }
        }
        AccountPromptSweep.stores[me] = watch
    }

    /// Cheap poll of `~/.claude/sessions/*.json` mtimes (zero subprocesses): catches a newly opened account dialog
    /// or a session stopping right after a login swap within seconds, without waking the full usage tick.
    func accountPromptChanged() -> Bool {
        guard !isDemo, config.continueStopped != false else { return false }
        let me = ObjectIdentifier(self)
        var watch = AccountPromptSweep.stores[me] ?? .init()
        let now = Date()
        guard now.timeIntervalSince(watch.filesChecked) >= 5 else { return false }
        watch.filesChecked = now
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/sessions")
        let key = URLResourceKey.contentModificationDateKey
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [key])) ?? []
        let changed: [(URL, Date)] = files.compactMap { url in
            guard url.pathExtension == "json",
                  let date = (try? url.resourceValues(forKeys: [key]))?.contentModificationDate,
                  date > watch.filesSeen else { return nil }
            return (url, date)
        }
        if let newest = changed.map(\.1).max() {
            // Seed on the first pass without waking for historical session files.
            let seeded = watch.filesSeen != .distantPast
            watch.filesSeen = newest
            AccountPromptSweep.stores[me] = watch
            guard seeded else { return false }
            let recentSwap = slotMovedAt.values.contains { now.timeIntervalSince1970 - $0 < AccountPromptSweep.swapWindow }
            struct RegistryState: Decodable { let status: String?; let waitingFor: String? }
            let needsLook = changed.contains { url, _ in
                guard let data = try? Data(contentsOf: url),
                      let state = try? JSONDecoder().decode(RegistryState.self, from: data) else { return false }
                if state.waitingFor == "dialog open" { return true }
                return recentSwap && state.status != "busy"
            }
            if needsLook {
                Task { [weak self] in await self?.refreshLiveAndContinueOnThisLogin() }
            }
        } else {
            AccountPromptSweep.stores[me] = watch
        }
        return false
    }

    private func refreshLiveAndContinueOnThisLogin() async {
        await sessions.refreshLive()
        await continueOnThisLogin(every: 4)
    }

    /// A Claude resumed under a different login (a restore onto a new Mac, a login Autopilot traded away) asks
    /// before it sends anything, or refuses with `stored_login_refused` leaving the message in the composer.
    /// Answered only for a login in the library, in Side A's tmux or the user's own.
    /// With nothing new, swapped, or refused, a sweep starts no process.
    func continueOnThisLogin(every seconds: TimeInterval = 20) async {
        let me = ObjectIdentifier(self)
        var watch = AccountPromptSweep.stores[me] ?? .init()
        guard !watch.running, Date().timeIntervalSince(watch.last) >= seconds else { return }
        let now = Date()
        let epochNow = now.timeIntervalSince1970
        let hostedNow = hosted.sessions.filter { $0.agent == .claude }.map { entry in
            (key: "hosted \(entry.name) \(entry.created)", name: entry.name, live: sessions.live.first { $0.hosted == entry.name })
        }
        let ownNow = sessions.live.filter { $0.provider == .claude && $0.hosted == nil }.map {
            (key: "own \($0.pid) \($0.started ?? 0)", live: $0)
        }
        let keys = Set(hostedNow.map(\.key) + ownNow.map(\.key))
        watch.settled.formIntersection(keys)
        watch.firstSeen = watch.firstSeen.filter { keys.contains($0.key) }
        watch.tried = watch.tried.filter { keys.contains($0.key) }
        watch.movedAt = watch.movedAt.filter { now.timeIntervalSince($0.value) < AccountPromptSweep.swapWindow }
        for key in keys where watch.firstSeen[key] == nil { watch.firstSeen[key] = now }
        let emails = Set(config.accounts.filter { $0.provider == .claude && !$0.email.isEmpty }.map { $0.email.lowercased() })
        guard !emails.isEmpty else { AccountPromptSweep.stores[me] = watch; return }

        let plan = buildAccountPromptPlan(hostedNow: hostedNow, ownNow: ownNow, watch: &watch, now: now, epochNow: epochNow)
        guard !plan.isEmpty else { AccountPromptSweep.stores[me] = watch; return }
        watch.running = true
        AccountPromptSweep.stores[me] = watch
        let known: (String) -> Bool = { emails.contains($0.lowercased()) }
        var settled: Set<String> = []
        var retries = watch.tried
        func finish(_ item: AccountPromptWork, _ look: HostedSessions.AccountPromptLook?) {
            if item.options.resume != nil, let triggerAt = item.triggerAt {
                if look == .answered {
                    retries[item.key] = nil
                    if let cwd = item.live?.cwd { autopilotLog.write(Autopilot.continuedPrefix + sessions.project(of: cwd)) }
                } else {
                    let prev = retries[item.key].flatMap { $0.at == triggerAt ? $0.tries : nil } ?? 0
                    retries[item.key] = AccountPromptSweep.Retry(at: triggerAt, tries: prev + 1, last: Date())
                }
                return
            }
            let old = now.timeIntervalSince(watch.firstSeen[item.key] ?? now) >= AccountPromptSweep.window
            if look == .answered || look == .none(ready: true) || old { settled.insert(item.key) }
        }
        for item in plan {
            let look: HostedSessions.AccountPromptLook?
            if let hostedName = item.hostedName {
                look = await hosted.continueOnThisLogin(hostedName, options: item.options, known: known)
            } else if let live = item.live, remote.typer.reach(live) == .tmux, TerminalFocus.inFront(live.pid),
                      let pane = await TerminalFocus.tmuxPane(of: live.pid) {
                look = await hosted.continueOnThisLogin(own: pane, options: item.options, known: known)
            } else {
                look = nil
            }
            finish(item, look)
        }
        AccountPromptSweep.stores[me, default: watch].settled.formUnion(settled)
        AccountPromptSweep.stores[me, default: watch].tried = retries
        AccountPromptSweep.stores[me, default: watch].running = false
        AccountPromptSweep.stores[me, default: watch].last = Date()
    }

    private struct AccountPromptWork {
        let key: String
        let hostedName: String?
        let live: LiveSession?
        let options: HostedSessions.AccountPromptOptions
        let triggerAt: Double?
    }

    private func buildAccountPromptPlan(
        hostedNow: [(key: String, name: String, live: LiveSession?)],
        ownNow: [(key: String, live: LiveSession)],
        watch: inout AccountPromptSweep.Watch,
        now: Date,
        epochNow: Double
    ) -> [AccountPromptWork] {
        var work: [AccountPromptWork] = []
        func consider(key: String, hostedName: String?, live: LiveSession?) {
            let sessionID = live?.sessionID
            let refusedAt = refusalTime(live: live, sessionID: sessionID, now: epochNow)
            let movedAt = movedTime(key: key, live: live, watch: watch)
            let hasIslandRequest = live.map { l in
                island.pending.contains { $0.request.sessionID.map { $0 == l.sessionID } ?? ($0.request.pid == l.pid) }
            } ?? false
            let dialogOpen = live?.status == .waiting && live?.waitingFor == "dialog open" && !hasIslandRequest
            let accountHasRoom = live.flatMap { sessions.accountID(of: $0) }
                .flatMap { usage[$0] }
                .map { Planner.hasHeadroom($0, full: config.moveAt, now: epochNow) } ?? false
            let canStopLimit = movedAt.map { now.timeIntervalSince($0) >= AccountPromptSweep.limitSettle } == true && accountHasRoom
            let limitWaiting = canStopLimit && live?.status == .waiting && !hasIslandRequest
            let triggerAt = refusedAt ?? (dialogOpen ? (live?.since ?? movedAt?.timeIntervalSince1970) : nil)
                ?? (limitWaiting ? movedAt?.timeIntervalSince1970 : nil)
            let activeTrigger = refusedAt != nil || dialogOpen || limitWaiting
            if activeTrigger {
                watch.settled.remove(key)
                if let triggerAt, let tried = watch.tried[key], tried.at == triggerAt,
                   tried.tries >= 3 || now.timeIntervalSince(tried.last) < 60 { return }
                let wantsResume = refusedAt != nil || limitWaiting || (dialogOpen && movedAt != nil)
                let options = HostedSessions.AccountPromptOptions(
                    allowUnnamed: movedAt != nil || refusedAt != nil,
                    stopLimit: canStopLimit,
                    resume: wantsResume ? StoppedSessions.prompt : nil
                )
                work.append(AccountPromptWork(key: key, hostedName: hostedName, live: live, options: options, triggerAt: triggerAt))
                return
            }
            // A moved session can open the dialog long after it looked fine, over a message queued meanwhile, and Claude
            // Code can still call it busy then: it is looked at until the watch after the move ends.
            guard !watch.settled.contains(key) || movedAt != nil else { return }
            work.append(AccountPromptWork(key: key, hostedName: hostedName, live: live, options: .init(allowUnnamed: movedAt != nil), triggerAt: nil))
        }
        for session in hostedNow { consider(key: session.key, hostedName: session.name, live: session.live) }
        for session in ownNow { consider(key: session.key, hostedName: nil, live: session.live) }
        return work
    }

    private func refusalTime(live: LiveSession?, sessionID: String?, now: Double) -> Double? {
        let fromLive = live?.lastError?.code == "stored_login_refused" ? (live?.lastError?.at ?? live?.since) : nil
        let fromStall = sessionID.flatMap { stalls[$0]?.error == "stored_login_refused" ? stalls[$0]?.at : nil }
        guard let at = [fromLive, fromStall].compactMap({ $0 }).max(), now - at < AccountPromptSweep.refusalWindow else { return nil }
        return at
    }

    private func movedTime(key: String, live: LiveSession?, watch: AccountPromptSweep.Watch) -> Date? {
        if let date = watch.movedAt[key] { return date }
        if let id = live?.sessionID, let date = watch.movedAt[id] { return date }
        if let pid = live?.pid, let slot = sessions.identities[pid]?.slot, let at = slotMovedAt[slot] {
            let date = Date(timeIntervalSince1970: at)
            if Date().timeIntervalSince(date) < AccountPromptSweep.swapWindow { return date }
        }
        return nil
    }
}

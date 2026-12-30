import AppKit
import SideACore
import SwiftUI

@MainActor @Observable
final class SessionStore {
    let store: AccountStore
    var query = "" {
        willSet {
            if query.trimmingCharacters(in: .whitespaces).isEmpty { recentResults = results; recentSignature = searchSignature }
        }
    }
    var agent: String?
    var project: String?
    var days: Double?
    var includeAutomated = false
    var filtered: Bool { agent != nil || project != nil || days != nil || includeAutomated || showArchived }
    var results: [SessionInfo] = [] { didSet { regroup() } }
    var pinnedSessions: [SessionInfo] = []
    private(set) var pins: [String] = SessionPrefs().defaults.stringArray(forKey: "pinnedSessions") ?? [] {
        didSet {
            SessionPrefs().defaults.set(pins, forKey: "pinnedSessions")
            regroup()
        }
    }
    private(set) var groups: [ProjectGroup] = []
    var projects: [String] = []
    var live: [LiveSession] = [] {
        didSet {
            readIdentities()
            store.island.observeLive(live)
            notifyLiveChanged()
            liveByID = Dictionary(live.compactMap { session in
                session.status.isIdle ? nil : session.sessionID.map { ($0, session) }
            }, uniquingKeysWith: { first, _ in first })
            var seen = Set<String>()
            waiting = live.filter { $0.status.isWaiting && $0.sessionID != nil }
                .sorted { ($0.since ?? 0) > ($1.since ?? 0) }
                .filter { seen.insert($0.sessionID!).inserted }
            var seenRunning = Set<String>()
            running = live.filter { !$0.status.isWaiting }
                .filter { $0.sessionID.map { seenRunning.insert($0).inserted } ?? false }
                .sorted { ($0.started ?? 0, $0.pid) > ($1.started ?? 0, $1.pid) }
            if let app = Self.terminal(of: live, host: TerminalFocus.host(of:)) { usualTerminal = app }
            regroup()
        }
    }
    private(set) var waiting: [LiveSession] = []

    /// The terminal app the first live session runs in. Each pid is asked once: a lazy compactMap asks twice, and a
    /// process that exits in between answers nil the second time, which traps.
    static func terminal(of live: [LiveSession], host: (Int) -> TerminalFocus.Host?) -> TerminalApp? {
        for session in live {
            guard let found = host(session.pid) else { continue }
            if let app = TerminalApp.allCases.first(where: { $0.bundleID == found.bundleID }) { return app }
        }
        return nil
    }
    /// What each process's environment says about its login, read once per process: a pid reused later starts at another time.
    @ObservationIgnored var identities: [Int: (started: Double?, slot: String?, codexHome: ProcessEnvironment.CodexHome?)] = [:]
    var finished: [Island.Ready] {
        let busy = Set((waiting + running.filter(\.status.isWorking)).compactMap(\.sessionID))
        return store.island.ready.filter { $0.finish.sessionID.map { !busy.contains($0) } ?? false }
    }
    var liveMemory: Int { live.compactMap(\.memory).reduce(0, +) }
    var stale: [LiveSession] { running.filter(\.stale) }
    var quittingStale = false
    var quitting: LiveSession?

    /// Claude Code saves on SIGTERM, so a quit session resumes later with `claude --resume`; a hosted one ends with its
    /// tmux session. The phone's own Quit, checked again against a fresh list first.
    func quit(_ session: LiveSession) {
        guard !store.isDemo else { return }
        command { commands throws(SessionCommands.Failure) in try await commands.quit(WireBuilders.key(session)) }
    }

    func quitStale() {
        guard !store.isDemo else { return }
        let count = stale.count
        command { commands throws(SessionCommands.Failure) in
            let skipped = count - (try await commands.quitIdle(olderThanMinutes: LiveSession.staleMinutes)).count
            if skipped > 0 { self.error = skipped == 1 ? "That session changed since the list was shown, so it was left running." : "\(skipped) sessions changed since the list was shown, so they were left running." }
        }
    }

    /// SIGTERM to each session that a fresh list still shows as the same process passing `still`. Returns the ones
    /// signalled, or nil when the list couldn't be read.
    func terminate(_ sessions: [LiveSession], still: (LiveSession) -> Bool) async -> [LiveSession]? {
        guard let fresh = await freshLive() else { return nil }
        return signal(Self.current(sessions, in: fresh, still: still))
    }

    /// SIGTERM to each of `sessions`, as a fresh list shows them, whose pid still belongs to that process.
    func signal(_ sessions: [LiveSession]) -> [LiveSession] {
        sessions.filter { now in
            guard ProcessCheck.maySignal(pid: now.pid, started: now.started) else { return false }
            kill(pid_t(now.pid), SIGTERM)
            return true
        }
    }

    nonisolated static func current(_ sessions: [LiveSession], in fresh: [LiveSession], still: (LiveSession) -> Bool) -> [LiveSession] {
        sessions.compactMap { session in
            fresh.first { $0.pid == session.pid && $0.sessionID == session.sessionID && $0.started == session.started }.flatMap { still($0) ? $0 : nil }
        }
    }
    var stoppingServer: LiveSession.Port?

    func stopServer(_ port: LiveSession.Port) {
        guard !store.isDemo, let owner = live.first(where: { $0.ports?.contains(port) == true }) else { return }
        command { commands throws(SessionCommands.Failure) in try await commands.stopServer(WireBuilders.key(owner), port: port.port) }
    }

    /// SIGTERM to a server a session started, when a fresh list still shows that same process listening there;
    /// never the session's own process.
    func endServer(_ port: LiveSession.Port) async -> Bool {
        guard let owner = live.first(where: { $0.ports?.contains(port) == true }), let fresh = await freshLive(),
              let session = fresh.first(where: { $0.pid == owner.pid && $0.started == owner.started }),
              let now = session.ports?.first(where: { $0.pid == port.pid && $0.port == port.port && $0.started == port.started }),
              ProcessCheck.maySignal(pid: now.pid, started: now.started), now.pid != session.pid else { return false }
        kill(pid_t(now.pid), SIGTERM)
        return true
    }

    func freshLive() async -> [LiveSession]? {
        // The demo's list is set by hand, so it is its own truth.
        if store.isDemo { return live }
        return try? await liveBridge?.request(["live"], as: LiveSessionsEnvelope.self).sessions
    }
    /// Every running session, newest started first. Status and memory change every refresh,
    /// so ordering by them moved rows out from under the pointer.
    private(set) var running: [LiveSession] = []

    struct Listed {
        var waiting: [LiveSession] = []
        var finished: [Island.Ready] = []
        var working: [LiveSession] = []
        var idle: [LiveSession] = []
        fileprivate var shape: [[String]] {
            [waiting.map { "\($0.pid)" }, finished.map(\.id.uuidString), working.map { "\($0.pid)" }, idle.map { "\($0.pid)" }]
        }
    }
    struct RunningGroup: Identifiable {
        let project: String
        let sessions: [LiveSession]
        var id: String { project }
    }
    /// While the pointer is over the list, rows keep their sections and places so nothing moves under
    /// a click. They still update in place, and a session that ends still leaves.
    var holding = false {
        didSet {
            guard holding != oldValue else { return }
            if holding { held = current } else { withAnimation(Ink.ease) { held = nil } }
        }
    }
    private var held: Listed?
    var idleOpen = SessionPrefs().defaults.bool(forKey: "runningIdleOpen") {
        didSet { SessionPrefs().defaults.set(idleOpen, forKey: "runningIdleOpen") }
    }

    private var current: Listed {
        let finished = self.finished
        let done = Set(finished.compactMap(\.finish.sessionID))
        let rest = running.filter { !done.contains($0.sessionID ?? "") }
        // Codex, and a Claude session whose subagent asks, are at work to their own lists while Side A holds the request.
        let held = Set(store.island.pending.compactMap(\.request.sessionID))
        let asks = { (session: LiveSession) in session.sessionID.map(held.contains) ?? false }
        return Listed(waiting: waiting + rest.filter(asks), finished: finished, working: rest.filter { $0.status.isWorking && !asks($0) },
                      idle: rest.filter { !$0.status.isWorking && !asks($0) })
    }

    var listed: Listed { held.map(kept) ?? current }

    /// The list as shown, and whether holding it hides a change so the list can offer to show it; together, so a
    /// view works the sections out once.
    var shown: (listed: Listed, behind: Bool) {
        let current = self.current
        guard let held else { return (current, false) }
        let listed = kept(held)
        return (listed, listed.shape != current.shape)
    }

    private func kept(_ held: Listed) -> Listed {
        let fresh = Dictionary(live.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let keep = { (rows: [LiveSession]) in rows.compactMap { row in fresh[row.pid].flatMap { $0.started == row.started ? $0 : nil } } }
        let alive = Set(live.compactMap(\.sessionID))
        return Listed(waiting: keep(held.waiting), finished: held.finished.filter { $0.finish.sessionID.map(alive.contains) ?? false },
                      working: keep(held.working), idle: keep(held.idle))
    }

    func showHeld() { withAnimation(Ink.ease) { held = current } }

    /// Running sessions by project, alphabetically, newest first within each.
    func byProject(_ sessions: [LiveSession]) -> [RunningGroup] {
        Dictionary(grouping: sessions) { project(of: $0.cwd) }
            .map { RunningGroup(project: $0.key, sessions: $0.value) }
            .sorted { $0.project.localizedStandardCompare($1.project) == .orderedAscending }
    }

    @ObservationIgnored private var projectNames: [String: String] = [:]
    func project(of cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "No folder" }
        if let name = projectNames[cwd] { return name }
        let link = try? String(contentsOf: URL(fileURLWithPath: cwd).appendingPathComponent(".git"), encoding: .utf8)
        let name = Self.projectName(cwd: cwd, gitLink: link)
        projectNames[cwd] = name
        return name
    }

    /// A worktree's .git file points into its main checkout (<main>/.git/worktrees/<name>),
    /// so lanes sit with the project they branch from.
    nonisolated static func projectName(cwd: String, gitLink: String?) -> String {
        if let link = gitLink?.trimmingCharacters(in: .whitespacesAndNewlines), link.hasPrefix("gitdir: "),
           let range = link.range(of: "/.git/worktrees/") {
            let main = link[link.index(link.startIndex, offsetBy: 8)..<range.lowerBound]
            if !main.isEmpty { return URL(fileURLWithPath: String(main)).lastPathComponent }
        }
        return URL(fileURLWithPath: cwd).lastPathComponent
    }
    /// Notes and stops waiting for a session's next tool call, by pid.
    private(set) var mail: [Int: SessionMailKind] = [:] {
        didSet { if mail != oldValue { store.remote.events?.liveChanged() } }
    }
    private(set) var mailAt: [Int: Double] = [:]
    var noting: LiveSession?
    var drafts: [String: String] = [:] { didSet { desk.saved?.changed(drafts) } }
    var outcomes: [String: ComposerOutcome] = [:]
    var attachments: [String: [Upload]] = [:]
    /// Each agent's commands and skills, for the composer's suggestions; read again at most every half minute.
    var commands: (claude: [AgentOptions.Option], codex: [AgentOptions.Option]) = ([], [])
    private(set) var usualTerminal = TerminalApp.firstInstalled
    private(set) var liveByID: [String: LiveSession] = [:]
    var detail: SessionDetail?
    var selectedID: String?
    var focus: String?
    var remaining = 0
    var total = 0
    var loading = false
    var error: String?; var loadError: LoadFailure?
    var listError: String?
    var showsSections: Bool { !filtered && !searching }
    var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    var finding = false
    var focusSearch = 0; let desk: SessionDesk
    var showArchived = false
    var renaming: SessionInfo?
    /// Names and archiving are Side A's own; Claude Code's and Codex's files are never written.
    private(set) var names: [String: String] = SessionPrefs().defaults.dictionary(forKey: "sessionNames") as? [String: String] ?? [:] {
        didSet { SessionPrefs().defaults.set(names, forKey: "sessionNames") }
    }
    private(set) var archived = Set(SessionPrefs().defaults.stringArray(forKey: "archivedSessions") ?? []) {
        didSet { SessionPrefs().defaults.set(Array(archived), forKey: "archivedSessions") }
    }

    @ObservationIgnored var bridge: SessionBridge?
    // Conversations get their own process, so parsing a long transcript never delays a keystroke's search.
    @ObservationIgnored var reader: SessionBridge?
    @ObservationIgnored private var liveBridge: SessionBridge?
    /// Takes in what sessions write, up to every two seconds: a process of its own, so a long pass never holds up a
    /// conversation someone is opening.
    @ObservationIgnored var indexer: SessionBridge?
    @ObservationIgnored var indexerRest: Task<Void, Never>?
    @ObservationIgnored private(set) var indexDeletions = 0
    @ObservationIgnored var remoteSearchBridge: SessionBridge?
    @ObservationIgnored let metadataCache = RemoteCache()
    @ObservationIgnored var wireDetails: [String: SessionDetail] = [:]
    @ObservationIgnored var wireTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var wirePending: Set<String> = []
    @ObservationIgnored var recentSignature: [String] = []
    @ObservationIgnored var searchRevision = 0
    @ObservationIgnored var recentResults: [SessionInfo] = []
    var switcherHistory: [Switcher.Entry] = []
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored var searchTask: Task<Void, Never>?
    @ObservationIgnored var changeTask: Task<Void, Never>?
    @ObservationIgnored var changed: Set<String> = []
    @ObservationIgnored var changedAt = ContinuousClock.now
    @ObservationIgnored var lookedAt = ContinuousClock.now
    @ObservationIgnored lazy var liveLooks = Paced(spacing: .milliseconds(300)) { [weak self] in await self?.refreshLive() }
    @ObservationIgnored var unindexed: Set<String> = []
    @ObservationIgnored var indexedAt = ContinuousClock.now - .seconds(60)
    static let indexSpacing: Duration = .seconds(2)
    @ObservationIgnored var cache: [String: SessionDetail] = [:]
    @ObservationIgnored var recency: [String] = []
    @ObservationIgnored var inflight: [String: (limit: Int, task: Task<SessionDetail, Error>)] = [:]
    @ObservationIgnored var generation: [String: Int] = [:]
    @ObservationIgnored var pages: [String: SessionDetail] = [:]
    @ObservationIgnored private var liveLoaded = false
    @ObservationIgnored var historyLimits: [String: Int] = [:]
    @ObservationIgnored var warmed = false
    @ObservationIgnored private var shutdown: Task<Void, Never>?
    @ObservationIgnored private var painted = false
    var snapshotURL: URL { store.root.appendingPathComponent("runtime/sessions-snapshot.json") }

    var creating = false

    var restarting: LiveSession?

    /// Tabs asked for in the last few seconds, by session: tmux lists the client only once the tab has attached.
    var opening: [String: Date] = [:]

    /// The Remote harness only: the phone's transcripts come from this home, bridge and index root, even in the demo.
    /// The root is its own: every demo store in a process shares one, and parallel tests would index over each other.
    @ObservationIgnored var transcriptSource: (home: URL, bridge: URL, python: String, root: URL)? { didSet { listGeneration += 1 } }
    /// Moves on whenever the index takes in a transcript, so the phone's cached lists are made again.
    @ObservationIgnored private(set) var listGeneration = 0
    @ObservationIgnored var remoteReader: SessionBridge?

    init(store: AccountStore, prefs: SessionPrefs = SessionPrefs()) { self.store = store; desk = SessionDesk(prefs: prefs, persist: !store.isDemo) }

    func warm() {
        guard !store.isDemo else { return }
        shutdown?.cancel()
        if bridge == nil, let python = store.python, let url = store.bridgeURL {
            bridge = SessionBridge(python: python, bridge: url, root: store.root)
            reader = SessionBridge(python: python, bridge: url, root: store.root)
            liveBridge = SessionBridge(python: python, bridge: url, root: store.root)
            indexer = SessionBridge(python: python, bridge: url, root: store.root)
        }
        Task { [bridge, reader] in try? await bridge?.warm(); try? await reader?.warm() }
        paintSnapshot()
    }

    /// The last list, read from disk, so the first paint never waits for Python to start.
    private func paintSnapshot() {
        guard !painted, results.isEmpty else { return }
        painted = true

        Task { [weak self, url = snapshotURL, generation = listGeneration] in
            guard let listing = await Self.savedListing(url), let self else { return }
            guard listGeneration == generation, results.isEmpty, !searching, !filtered, recentSignature.isEmpty else { return }
            applySavedListing(listing)
        }
    }

    func appear() { if loop != nil { Task { await refreshWindowListing() } }; retainLive("window") }

    func disappear() { releaseLive("window") }

    /// Who needs the live list kept fresh: the Sessions window, and Remote while a phone is paired. The loop runs from
    /// the first owner to the last.
    @ObservationIgnored var liveOwners: Set<String> = []

    func retainLive(_ owner: String) {
        liveOwners.insert(owner)
        if store.isDemo, live.isEmpty { live = Self.demoLive }
        guard loop == nil, !store.isDemo else { return }
        shutdown?.cancel()
        warm()
        let home = FileManager.default.homeDirectoryForCurrentUser
        watcher = FolderWatcher(folders: [".claude/projects", ".claude/sessions", ".codex/sessions"].map { home.appendingPathComponent($0) } + [store.root.appendingPathComponent("codex-conversations")]) { [weak self] paths in
            self?.filesChanged(paths)
        }
        loop = Task { [weak self] in
            await self?.refreshWindowListing()
            var lastIndex = Date.distantPast
            while !Task.isCancelled, let self {
                await self.refreshLive()
                let shouldIndex = self.remaining != 0 || Date().timeIntervalSince(lastIndex) > 300
                let progress = shouldIndex ? await self.index() : 0
                if shouldIndex, progress >= 0 { lastIndex = Date() }
                let delay = self.indexDelay(after: progress)
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// The processes outlive the last owner for a while, so a quick reopen doesn't start Python again.
    func releaseLive(_ owner: String) {
        liveOwners.remove(owner)
        guard liveOwners.isEmpty else { return }
        loop?.cancel(); loop = nil
        watcher = nil
        shutdown?.cancel()
        shutdown = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled, let self, self.loop == nil else { return }
            await self.bridge?.stop()
            await self.reader?.stop()
            await self.liveBridge?.stop()
            await self.indexer?.stop()
            await self.remoteSearchBridge?.stop()
        }
    }

    /// Catching up on the whole history runs at background priority, so a first index never makes the Mac feel busy;
    /// a file that just changed is someone waiting to see it.
    @discardableResult
    func index(paths: [String]? = nil) async -> Int {
        guard let progress = await indexed(paths) else { return 0 }
        // -1: another indexer holds the lock; the caller tries again.
        if paths == nil { updateIndexRemaining(progress.remaining) }
        if progress.sessions > 0 { total = progress.sessions }
        if progress.indexed > 0 { listGeneration += 1 }
        if progress.indexed > 0 && paths == nil { await refreshWindowListing() }
        return progress.remaining
    }

    var indexFiles: [URL] {
        ["sessions.db", "sessions.db-wal", "sessions.db-shm", "sessions-snapshot.json"].map { store.root.appendingPathComponent("runtime/" + $0) }
    }

    var indexBytes: Int64 {
        indexFiles.reduce(0) { total, url in total + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0) }
    }

    func deleteIndex() async {
        indexDeletions += 1
        await bridge?.stop()
        await reader?.stop()
        await liveBridge?.stop()
        await indexer?.stop()
        await remoteSearchBridge?.stop()
        for url in indexFiles { try? FileManager.default.removeItem(at: url) }
        listGeneration += 1
    }

    /// Starts the index over from the transcripts; names, pins and archiving live in Side A's settings and stay.
    func rebuildIndex() async {
        await deleteIndex()
        cache = [:]; pages = [:]; recency = []; historyLimits = [:]
        results = []; pinnedSessions = []; detail = nil; selectedID = nil
        painted = false; warmed = false
        // -1 means the menu's background pass holds the index lock; it finishes within seconds.
        while !Task.isCancelled, case let left = await index(), left != 0 {
            if left < 0 { try? await Task.sleep(for: Self.indexLockDelay) }
        }
        await refresh()
    }

    var filterArguments: [String] {
        (agent.map { ["--agent", $0] } ?? []) + (project.map { ["--project", $0] } ?? []) + (days.map { ["--days", String($0)] } ?? []) + (includeAutomated ? ["--automated"] : [])
    }

    func isPinned(_ id: String) -> Bool { pins.contains(id) }

    func title(of id: String) -> String? {
        if let name = names[id] { return name }
        return (results + pinnedSessions).first { $0.id == id }?.title ?? (detail?.session.id == id ? detail?.session.title : nil)
    }
    func isArchived(_ id: String) -> Bool { archived.contains(id) }

    func localized(_ session: SessionInfo) -> SessionInfo {
        guard let name = names[session.id] else { return session }
        var copy = session
        copy.title = name
        return copy
    }

    func rename(_ session: SessionInfo, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names[session.id] = trimmed.isEmpty ? nil : trimmed
        cache[session.id] = nil
        if detail?.session.id == session.id { detail?.session.title = trimmed.isEmpty ? nil : trimmed }
        Task {
            await renameLive(session.id, trimmed)
            await refresh()
            if detail?.session.id == session.id, let value = try? await load(session.id) { detail = value }
        }
    }

    func toggleArchive(_ id: String) {
        Sounds.play(.tick)
        if archived.contains(id) {
            archived.remove(id)
        } else {
            archived.insert(id)
            pins.removeAll { $0 == id }
            pinnedSessions.removeAll { $0.id == id }
        }
        withAnimation(Ink.ease) { results.removeAll { $0.id == id } }
        Task { await refresh() }
    }

    /// The phone's changes to the same pins, names and archive, without the window's sounds and animation.
    /// Archiving unpins, and pinning brings a conversation back from the archive.
    func setPinned(_ id: String, _ pinned: Bool, refresh: Bool = true) {
        if pinned {
            archived.remove(id)
            if !pins.contains(id) { pins.insert(id, at: 0) }
        } else {
            pins.removeAll { $0 == id }
            pinnedSessions.removeAll { $0.id == id }
        }
        if refresh { Task { await self.refresh() } }
    }

    func setTitle(_ id: String, _ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        names[id] = trimmed.isEmpty ? nil : trimmed
        cache[id] = nil
        Task {
            await renameLive(id, trimmed)
            await refresh()
        }
    }

    /// A running Claude takes the title through its own inbox, so its terminal, /resume and its transcript say it too.
    /// Codex, a closed conversation or a Claude without an inbox keeps Side A's name alone; clearing one stays here.
    private func renameLive(_ id: String, _ title: String) async {
        guard !title.isEmpty, let bridge else { return }
        _ = try? await bridge.data(["rename", "--name=\(title)", "--", id], timeout: .seconds(5))
    }

    func setArchived(_ id: String, _ value: Bool, refresh: Bool = true) {
        if value {
            archived.insert(id)
            pins.removeAll { $0 == id }
            pinnedSessions.removeAll { $0.id == id }
        } else {
            archived.remove(id)
        }
        results.removeAll { $0.id == id }
        if refresh { Task { await self.refresh() } }
    }

    /// Each conversation shows once: waiting on you, else running, else pinned, else under its project.
    func regroup() {
        let shown = showsSections ? Set(pins).union((waiting + running).compactMap(\.sessionID)) : []
        let grouped = Self.group(results.filter { !shown.contains($0.id) })
        let changed = groups.map(\.path) != grouped.map(\.path) || groups.map(\.name) != grouped.map(\.name)
            || groups.map { $0.rows.map(\.session) } != grouped.map { $0.rows.map(\.session) }
            || groups.map { $0.rows.map(\.depth) } != grouped.map { $0.rows.map(\.depth) }
        if changed { groups = grouped; updateSwitcherHistory() }
    }

    var visiblePins: [SessionInfo] {
        let waitingIDs = Set((waiting + running).compactMap(\.sessionID))
        return pinnedSessions.filter { !waitingIDs.contains($0.id) }
    }

    func togglePin(_ id: String) {
        Sounds.play(.tick)
        withAnimation(Ink.ease) {
            if let index = pins.firstIndex(of: id) {
                pins.remove(at: index)
                pinnedSessions.removeAll { $0.id == id }
            } else {
                pins.insert(id, at: 0)
                if let session = results.first(where: { $0.id == id }) ?? (detail?.session.id == id ? detail?.session : nil) {
                    pinnedSessions.insert(session, at: 0)
                }
            }
        }
        Task { await refresh() }
    }

    func refreshLive() async {
        lookedAt = .now
        guard let value = try? await liveBridge?.request(["live"], as: LiveSessionsEnvelope.self) else { return }
        applyLive(value.sessions)
    }

    func applyLive(_ fresh: [LiveSession]) {
        guard fresh != live else { return }
        let waiting = Set(live.filter(\.status.isWaiting).map(\.pid))
        let newlyWaiting = fresh.filter { $0.status.isWaiting && !waiting.contains($0.pid) }
        if liveLoaded, newlyWaiting.contains(where: { store.remote.upgrades.sessionMeta.entry(for: WireBuilders.key($0))?.muted != true }) {
            Sounds.play(.nudge)
        }
        liveLoaded = true
        withAnimation(Ink.ease) { live = fresh }
        store.waitingNotifier.syncLiveSessions(fresh)
        pruneMail()
    }

    static let demoLive = [
        LiveSession(pid: 90001, sessionID: "demo-1", name: nil, title: "Polish the island transitions", cost: 2.4, cwd: "/Users/demo/side-a",
                    status: .busy, waitingFor: nil, since: Date().timeIntervalSince1970, activity: "Editing IslandView.swift", context: 64_000,
                    ports: [.init(port: 3000, pid: 90011, command: "node"), .init(port: 5173, pid: 90012, command: "node"), .init(port: 9229, pid: 90011, command: "node")]),
        LiveSession(pid: 90002, sessionID: "demo-2", name: nil, title: "Fix the flaky upload test", cost: 0.9, cwd: "/Users/demo/api",
                    status: .busy, waitingFor: nil, since: Date().timeIntervalSince1970, activity: "Running pytest -k upload", context: 41_000,
                    flag: .init(kind: .loop, text: "Repeated the same step 3 times")),
        LiveSession(pid: 90003, sessionID: "demo-3", name: nil, title: "Migrate the billing tables", cost: 7.1, cwd: "/Users/demo/billing",
                    status: .idle, waitingFor: nil, since: Date().timeIntervalSince1970, context: 182_000,
                    flag: .init(kind: .bloated, text: "Context is 182k tokens")),
        LiveSession(pid: 90004, sessionID: "demo-4", name: nil, title: "Add the export endpoint", cost: nil, cwd: "/Users/demo/api",
                    status: .busy, waitingFor: nil, since: Date().timeIntervalSince1970, activity: "Running npm test", agent: "codex"),
        LiveSession(pid: 90005, sessionID: "demo-5", name: nil, title: "Review the onboarding copy", cost: nil, cwd: "/Users/demo/web",
                    status: .unknown, waitingFor: nil, since: Date().timeIntervalSince1970, agent: "codex"),
    ]

    private var mailFolder: URL { store.root.appendingPathComponent("runtime/mail") }

    /// Where a session's mail goes. Claude's hooks look for their session's pid; Codex runs a turn's hooks in the
    /// process that runs the turn (the TUI, or the app server every TUI on it shares), so its mail goes by thread id.
    private func mailFile(_ session: LiveSession) -> URL? {
        switch session.provider {
        case .claude: return mailFolder.appendingPathComponent("\(session.pid).json")
        case .antigravity, .custom, .unknown: return nil
        case .codex: guard let thread = session.sessionID, !thread.isEmpty, thread.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
            return mailFolder.appendingPathComponent("codex/\(thread).json")
        }
    }

    /// The account a session runs on, looked up now: a trade changes a slot's owner without changing the environment.
    /// nil when its environment couldn't be read, rather than a guess.
    func accountID(of session: LiveSession, agent: AgentProvider? = nil) -> String? {
        guard let identity = identities[session.pid], identity.started == session.started else { return nil }
        let agent = agent ?? session.provider
        switch agent {
        case .claude: return identity.slot.flatMap(store.accountID(inSlot:))
        case .codex: return identity.codexHome.flatMap(store.accountID(codexHome:)); case .antigravity: return store.antigravityAccountID(session); case .custom, .unknown: return nil
        }
    }

    /// The `CODEX_HOME` a Codex session runs with, as its environment said; nil when that couldn't be read.
    func codexHome(of session: LiveSession) -> ProcessEnvironment.CodexHome? {
        guard let identity = identities[session.pid], identity.started == session.started else { return nil }
        return identity.codexHome
    }

    private func readIdentities() {
        guard !store.isDemo else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var next: [Int: (started: Double?, slot: String?, codexHome: ProcessEnvironment.CodexHome?)] = [:]
        for session in live {
            if let known = identities[session.pid], known.started == session.started { next[session.pid] = known; continue }
            let env = ProcessEnvironment.read(pid: pid_t(session.pid))
            next[session.pid] = (session.started, env.map(ProcessEnvironment.claudeSlot),
                                 env.map { ProcessEnvironment.codexHome($0, root: store.root.path, home: home) })
        }
        identities = next
    }

    func command(_ body: @escaping @MainActor (SessionCommands) async throws(SessionCommands.Failure) -> Void) {
        let commands = SessionCommands(store: store)
        Task {
            do throws(SessionCommands.Failure) {
                try await body(commands)
                Sounds.play(.tick)
            } catch { self.error = error.macMessage }
        }
    }

    /// Claude Code's mail hooks hand a note over after the session's next tool call.
    func note(_ text: String, to session: LiveSession) {
        command { commands throws(SessionCommands.Failure) in _ = try await commands.reply(WireBuilders.key(session), .init(text: text, mode: .note)) }
    }

    /// Now: Esc in a hosted pane, or Codex's own interrupt. Before its next step: stop mail, which Claude's hooks read.
    func stop(_ session: LiveSession, now: Bool) {
        command { commands throws(SessionCommands.Failure) in _ = try await commands.interrupt(WireBuilders.key(session), when: now ? .now : .nextStep) }
    }

    func review(_ session: LiveSession) {
        command { commands throws(SessionCommands.Failure) in try await commands.review(WireBuilders.key(session), ReviewRequest()) }
    }

    func compact(_ session: LiveSession) {
        command { commands throws(SessionCommands.Failure) in try await commands.compact(WireBuilders.key(session)) }
    }

    func noteText(_ session: LiveSession) -> String? {
        guard mail[session.pid] == .note, let file = mailFile(session), let data = try? Data(contentsOf: file) else { return nil }
        return (try? JSONDecoder().decode([String: String].self, from: data))?["text"]
    }

    /// Edit: the waiting note comes back to be changed and sent again, unless the session read it meanwhile. It
    /// goes into the composer when its conversation is open, else into the note sheet.
    var noteDraft = ""
    func editNote(_ session: LiveSession) {
        guard let text = noteText(session) else { return }
        command { commands throws(SessionCommands.Failure) in
            try commands.takeBack(WireBuilders.key(session))
            if let id = session.sessionID, id == self.selectedID {
                self.drafts[id] = text
                self.outcomes[id] = nil
            } else {
                self.noteDraft = text
                self.noting = session
            }
        }
    }

    func deleteMail(_ session: LiveSession) {
        command { commands throws(SessionCommands.Failure) in try commands.takeBack(WireBuilders.key(session)) }
    }

    /// `stopWaiting`: a note can't go while a stop the session hasn't acted on is in its mail.
    enum MailError: Error, Equatable { case hooksOff, notClaude, empty, stopWaiting, failed(String) }

    func leaveMail(_ kind: SessionMailKind, text: String? = nil, to session: LiveSession) throws(MailError) {
        // Codex takes notes only: it runs the tool a stop's hook answer would hold back.
        guard session.provider == .claude || kind == .note, let file = mailFile(session) else { throw .notClaude }
        guard store.isDemo || IslandAgent(rawValue: session.provider.rawValue).map { store.island.installed[$0] == true } == true else { throw .hooksOff }
        var note = try Self.mail(kind, over: file)
        if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { note["text"] = text } else if kind == .note { throw .empty }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Self.post(note, to: file)
        } catch {
            throw .failed(error.localizedDescription)
        }
        mailAt[session.pid] = Date().timeIntervalSince1970
        withAnimation(Ink.ease) { mail[session.pid] = kind }
    }

    /// Takes back mail the session hasn't read; false when there was none left to take.
    @discardableResult func cancelMail(_ session: LiveSession) -> Bool {

        guard let file = mailFile(session) else { return false }
        let unread = (try? Data(contentsOf: file)).map { (try? JSONDecoder().decode(SessionMailRecord.self, from: $0))?.since == nil } ?? false
        try? FileManager.default.removeItem(at: file)
        mailAt[session.pid] = nil
        withAnimation(Ink.ease) { mail[session.pid] = nil }
        return unread
    }

    /// Mail is gone once a session took it; a stop it took (stamped "since") is done once its hold is over,
    /// and mail for sessions that ended is dropped.
    private func pruneMail() {

        let running = Set(live.map(\.pid))
        let threads = Dictionary(live.filter { $0.provider == .codex }.compactMap { live in live.sessionID.map { ($0, live.pid) } }) { a, _ in a }
        func files(_ folder: URL) -> [URL] {
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "json" }
        }
        var left = Set<Int>()
        for (file, codex) in files(mailFolder).map({ ($0, false) }) + files(mailFolder.appendingPathComponent("codex")).map({ ($0, true) }) {
            let since = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(SessionMailRecord.self, from: $0) }?.since
            let name = file.deletingPathExtension().lastPathComponent
            if let pid = codex ? threads[name] : Int(name), running.contains(pid) {
                if since == nil { left.insert(pid) }
                if since.map({ Date().timeIntervalSince1970 - $0 < Self.stopHold }) ?? true { continue }
            }
            try? FileManager.default.removeItem(at: file)
        }
        if mail.keys.contains(where: { !left.contains($0) }) {
            mailAt = mailAt.filter { left.contains($0.key) }
            withAnimation(Ink.ease) { mail = mail.filter { left.contains($0.key) } }
        }
    }


}

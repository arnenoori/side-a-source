import Foundation
import Observation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

@Observable
final class AppModel {
    nonisolated deinit {}

    let mac: MacConnection
    let sessions: SessionsStore
    let requests: RequestsStore
    let transcripts: TranscriptStore
    let accounts: AccountsStore
    let history: HistoryStore
    let images: ImageStore
    let tools: MacTools
    let deliveryChoices = DeliveryChoices()
    let handoffs = HandoffDrafts()
    var tips = OnboardingTipState(persist: false)
    @ObservationIgnored var stopResends = StopResends()
    /// This Mac's call settings as the phone reads them: with the model, so a Mac paired again starts afresh.
    @ObservationIgnored private(set) lazy var callSetup = CallSetupStore.make(for: self)
    enum Mode {
        case unpaired
        case demo(id: String)
        case live(PairedMac?, LiveLink?)
    }

    let mode: Mode

    var isDemo: Bool { if case .demo = mode { true } else { false } }
    var paired: Bool { if case .unpaired = mode { false } else { true } }
    var link: LiveLink? { if case .live(_, let link) = mode { link } else { nil } }
    var pairing: PairedMac? { if case .live(let mac, _) = mode { mac } else { nil } }
    /// Whether this model has a live transport (or runs in demo mode) capable of sending mutations.
    var hasTransport: Bool { isDemo || link != nil }

    func canSend(now: Date = .now) -> Bool {
        hasTransport && ConnectionNotice.takesAnswers(mac.shown, now: now, tried: mac.lastTriedAt)
    }

    var incidents: [Incident] { link?.state.incidents ?? [] }

    var macID: String {
        switch mode {
        case .demo(let id): id
        case .live(let mac, let link): link?.mac.endpoint.macID ?? mac?.endpoint.macID ?? NotificationAnswer.demoMac
        case .unpaired: NotificationAnswer.demoMac
        }
    }

    init(mac: MacConnection, sessions: SessionsStore, requests: RequestsStore, transcripts: TranscriptStore,
         accounts: AccountsStore, history: HistoryStore, mode: Mode, live: MacTools.Live? = nil) {
        self.mac = mac; self.sessions = sessions; self.requests = requests; self.transcripts = transcripts
        self.accounts = accounts; self.history = history; self.mode = mode
        let demo: Bool = if case .demo = mode { true } else { false }
        images = ImageStore(isDemo: demo)
        tools = MacTools(demo ? .demo(.sample(sessions.sessions)) : live.map(MacTools.Mode.live) ?? .unavailable)
        sessions.title = { [weak tools] in tools?.title(for: $0) ?? $0.title }
        tools.onLaunch = { [weak sessions] in sessions?.launch($0.name) }
    }

    convenience init(mac: MacConnection, sessions: SessionsStore, requests: RequestsStore, transcripts: TranscriptStore,
                     accounts: AccountsStore, history: HistoryStore, isDemo: Bool, paired: Bool, live: MacTools.Live? = nil) {
        let mode: Mode = isDemo ? .demo(id: NotificationAnswer.demoMac) : paired ? .live(nil, nil) : .unpaired
        self.init(mac: mac, sessions: sessions, requests: requests, transcripts: transcripts,
                  accounts: accounts, history: history, mode: mode, live: live)
    }

    static func demo(now: Date = .now) -> AppModel {
        let model = demo(DemoData(now: now), name: "MacBook Pro", id: NotificationAnswer.demoMac, now: now)
        model.mac.route = .wifi
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo-linux") {
            model.mac.reportedName = "build-box"
            model.mac.kind = .linux
        }
        #endif
        return model
    }

    static func demoSecond(now: Date = .now) -> AppModel {
        let model = demo(DemoData(now: now).second, name: "Mac mini", id: "demo-2", now: now)
        model.mac.route = .tailscale
        return model
    }

    #if DEBUG
    /// A third Mac for `--demo-macs 3`, to show the Mac panel with three.
    static func demoThird(now: Date = .now) -> AppModel {
        let model = demo(DemoData(now: now).second, name: "Mac Studio", id: "demo-3", now: now)
        model.mac.route = .relay
        return model
    }
    #endif

    private static func demo(_ data: DemoData, name: String, id: String, now: Date) -> AppModel {
        let requests = RequestsStore(data.requests)
        let sessions = SessionsStore(data.sessions, extras: data.extras, macID: id)
        let transcripts = TranscriptStore(data.transcripts, earlier: data.earlier)
        let model = AppModel(mac: MacConnection(name: name, state: .live, lastSeen: now),
                             sessions: sessions, requests: requests, transcripts: transcripts,
                             accounts: AccountsStore(data.accounts, autopilot: data.autopilot), history: HistoryStore(data.history + DemoData.archived(now: now)),
                             mode: .demo(id: id))
        model.mac.onPower = true
        model.mac.portable = id == NotificationAnswer.demoMac
        model.mac.memoryUsed = 21.4
        model.mac.memoryTotal = 36
        model.mac.keepAwake = true
        model.tools.showDemoRotation(data.rotation, outlook: data.autopilot.isEmpty ? nil : data.outlook)
        model.foldAnswers()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--cut-message") { model.cutDemoMessage() }
        if id == NotificationAnswer.demoMac { DemoAccounts.apply(to: model, data: data, now: now) }
        #endif
        return model
    }

    #if DEBUG
    private func cutDemoMessage() {
        let session = DemoData.ID.syncTest
        guard var list = transcripts.messages[session], let index = list.lastIndex(where: { $0.role == .assistant }),
              let text = list[index].text else { return }
        let full = list[index]
        let cut = String(text.prefix(while: { $0 != "\n" }))
        list[index] = TranscriptMessage(seq: full.seq, uuid: full.uuid, role: full.role, at: full.at, model: full.model, text: cut,
                                        textTruncated: true)
        transcripts.set(list, hasEarlier: transcripts.earlier[session] ?? 0 > 0, for: session)
        let fails = ProcessInfo.processInfo.arguments.contains("--cut-fails")
        transcripts.onLoadWhole = { _, _ in
            try await Task.sleep(for: .seconds(1.5))
            if fails { throw ToolError.demo }
            return full
        }
    }
    #endif

    /// Fed by the Mac. Without the App Group (a build without its entitlement) the outbox can't
    /// open: the model stays empty and connecting, and its tools refuse every change.
    static func live(_ mac: PairedMac) -> AppModel {
        let outbox = SharedStorage.database.flatMap { try? Outbox(file: $0) }
        let link = outbox.map { LiveLink(mac: mac, outbox: $0) }
        var live: MacTools.Live?
        if let link, let outbox { live = MacTools.Live(engine: link.engine, paired: mac, outbox: outbox) }
        let connection = MacConnection(name: mac.endpoint.name, nickname: MacNicknames.nickname(for: mac.endpoint.macID), state: .connecting, lastSeen: .now)
        connection.kind = mac.endpoint.kind
        connection.portable = MacShapes.portable(mac.endpoint.macID)
        connection.tagColor = MacTags.color(for: mac.endpoint.macID)
        connection.tagLabel = MacTags.label(for: mac.endpoint.macID)
        let model = AppModel(mac: connection, sessions: SessionsStore([], macID: mac.endpoint.macID),
                             requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                             history: HistoryStore([]), mode: .live(mac, link), live: live)
        model.foldAnswers()
        if let link {
            link.bind(model)
            let engine = link.engine
            model.images.fetch = { id, thumbnail in try await engine.client.image(id, thumbnail: thumbnail) }
            Task {
                let cache = await StateCache.load(mac.endpoint.macID)
                guard !link.stopped else { return }
                if let cache {
                    model.restore(cache)
                    link.flights.cachedFinished = cache.finished
                    Launch.mark("sessions from cache", "\(cache.sessions.count) sessions, \(cache.transcripts.count) transcripts")
                }
                link.start()
            }
        }
        return model
    }

    private func foldAnswers() {
        requests.onResolve = { [weak sessions, weak transcripts] request, outcome in
            guard let id = request.sessionID else { return }
            sessions?.resolve(request.id, in: id)
            transcripts?.record(outcome, for: request, in: id)
        }
    }

    static func unpaired() -> AppModel {
        AppModel(mac: MacConnection(name: "", state: .connecting, lastSeen: .now), sessions: SessionsStore([]),
                 requests: RequestsStore([]), transcripts: TranscriptStore([:]), accounts: AccountsStore([]),
                 history: HistoryStore([]), mode: .unpaired)
    }
}

@Observable
final class MacConnection: Identifiable {
    nonisolated deinit {}

    enum Offline: Equatable {
        case tailscaleOff, macUnreachable, macAsleep, relayRefused, noNetwork, revoked, keyChanged, incompatible(installed: String?), appOutdated
        /// The Mac's own last words: Side A was quit there, or Remote turned off.
        case macQuit, remoteOff
        /// Local Network is off for this app in Settings, and the Mac has no other route.
        case localNetworkOff
        /// Side A on the Mac took the connection and never answered: it's open but stuck.
        case notResponding

        var needsPairing: Bool { self == .revoked || self == .keyChanged }

        var comesBack: Bool {
            [.tailscaleOff, .localNetworkOff, .macUnreachable, .macAsleep, .macQuit, .remoteOff, .relayRefused, .noNetwork, .notResponding].contains(self)
        }

        var offersPairAgain: Bool { self == .tailscaleOff || self == .macUnreachable || self == .relayRefused }

        /// Known for certain, so said at once rather than after a reconnect's wait: what the Mac said as it left, and iOS
        /// keeping this app off the local network.
        init?(known cause: Connection.Cause) {
            switch cause {
            case .localNetworkOff: self = .localNetworkOff
            case .macAsleep: self = .macAsleep
            case .macQuit: self = .macQuit
            case .remoteOff: self = .remoteOff
            case .unknown, .relayRefused, .noNetwork, .notResponding: return nil
            }
        }
    }

    enum State: Equatable {
        case connecting, live, reconnecting(since: Date), offline(Offline)

        var isOffline: Bool { if case .offline = self { true } else { false } }
    }

    var isOffline: Bool { state.isOffline }

    private(set) var shown: State
    @ObservationIgnored private var showing: Task<Void, Never>?
    static let blip: Duration = .milliseconds(800)

    /// What the chip, the lists and the cards say: `state`, calmly. Most drops are over within seconds, so one says nothing
    /// until `calm.after`, and what it says then stays for `calm.atLeast`, long enough to read. A reason that waiting
    /// doesn't mend (asleep, removed, a new key) is said at once. What a person can do goes by `shown` instead: a reply
    /// sent during a drop says that it waits, whatever the chip says.
    private(set) var said: State
    @ObservationIgnored private var saying: Task<Void, Never>?
    @ObservationIgnored private var downAt = ContinuousClock.now
    @ObservationIgnored private var upAt = ContinuousClock.now
    @ObservationIgnored private var saidDownAt = ContinuousClock.now
    @ObservationIgnored private var inFront = true
    @ObservationIgnored var calm = (after: Duration.seconds(5), atLeast: Duration.seconds(2))

    /// The phone itself has no network: known before `state` gives up on the reconnect it broke, and what is said about a
    /// drop once there's something to say. Not sooner than any other drop: Wi-Fi handing over to mobile data looks the same.
    @ObservationIgnored var phoneOffline = false {
        didSet { if phoneOffline != oldValue { speak() } }
    }

    var isAway: Bool {
        switch shown {
        case .reconnecting: true
        case .offline(let reason): reason.comesBack
        default: false
        }
    }

    let id = UUID()
    var reportedName: String { didSet { if reportedName != oldValue { onRename() } } }
    var nickname: String? { didSet { if nickname != oldValue { onRename() } } }
    /// Tells the link that `name` may have changed, for the words its errors use.
    @ObservationIgnored var onRename: () -> Void = {}
    var name: String { nickname ?? reportedName }
    var isNicknamed: Bool { nickname.map { !$0.isEmpty && $0 != reportedName } ?? false }
    var tagColor: MacTagColor?
    var tagLabel: String?
    var kind: HostOS = .macos
    var state: State {
        didSet {
            guard state != oldValue else { return }
            // One that comes back only to go again is still the same trouble, or it would never be said.
            if oldValue == .live, upAt + calm.atLeast <= .now { downAt = .now }
            if state == .live {
                upAt = .now
                if said != .live { downAt = .now }
            }
            settle()
            speak()
        }
    }
    var lastSeen: Date
    var onPower: Bool?
    var battery: Int?
    var portable = false
    var memoryUsed: Double?
    var memoryTotal: Double?
    var memoryPressure = MacState.Pressure.normal
    var keepAwake: Bool?
    var vpnUp = true
    var route: Route?
    /// When Try Now was last tapped for this computer, so every view of it shows it trying.
    var lastTriedAt: Date?

    enum Route: Equatable {
        case wifi, tailscale, relay

        init?(_ path: Paths.Path?) {
            switch path {
            case .relay?: self = .relay
            case .direct(let url)?: self = Tailscale.isTailnet(url.host() ?? "") ? .tailscale : .wifi
            case nil: return nil
            }
        }

        var title: String {
            switch self {
            case .wifi: "Wi\u{2011}Fi"
            case .tailscale: "Tailscale"
            case .relay: "Relay"
            }
        }
    }

    /// What every visible line says about the connection: `said`, as the chip does, so a short drop never reads
    /// "Reconnecting…" beside a green dot.
    var status: String {
        guard said == .live, let route else { return said.title }
        return "Connected via \(route.title)"
    }

    init(name: String, nickname: String? = nil, state: State, lastSeen: Date) {
        reportedName = name; self.nickname = nickname; self.state = state; self.lastSeen = lastSeen; shown = state; said = state
    }

    private func settle() {
        showing?.cancel()
        guard case .reconnecting = state, shown == .live else { return shown = state }
        showing = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.blip)
            guard !Task.isCancelled, let self else { return }
            shown = state
        }
    }

    private func speak() {
        saying?.cancel()
        guard inFront else { return }
        let next: State = if case .reconnecting = state, phoneOffline { .offline(.noNetwork) } else { state }
        let at: ContinuousClock.Instant? = switch (said, next) {
        case (.live, .reconnecting), (.live, .offline(.noNetwork)): downAt + calm.after
        case (.reconnecting, .live), (.offline(.noNetwork), .live): saidDownAt + calm.atLeast
        default: nil
        }
        guard let at, at > .now else { return say(next) }
        saying = Task { @MainActor [weak self] in
            try? await Task.sleep(until: at, clock: .continuous)
            if !Task.isCancelled { self?.say(next) }
        }
    }

    private func say(_ next: State) {
        guard said != next else { return }
        if said == .live { saidDownAt = .now }
        said = next
    }

    func rename(_ nickname: String?, macID: String, persist: Bool = true, in defaults: UserDefaults = SharedStorage.defaults) {
        let trimmed = nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed?.isEmpty == false && trimmed != reportedName) ? trimmed : nil
        if persist { MacNicknames.set(effective, for: macID, in: defaults) }
        let next = persist ? MacNicknames.nickname(for: macID, in: defaults) : effective
        if self.nickname != next { self.nickname = next }
    }

    func setTagColor(_ color: MacTagColor?, macID: String, persist: Bool = true, in defaults: UserDefaults = SharedStorage.defaults) {
        if persist { MacTags.setColor(color, for: macID, in: defaults) }
        if tagColor != color { tagColor = color }
    }

    func setTagLabel(_ label: String?, macID: String, persist: Bool = true, in defaults: UserDefaults = SharedStorage.defaults) {
        let normalized = MacTags.normalizedLabel(label)
        if persist { MacTags.setLabel(normalized, for: macID, in: defaults) }
        if tagLabel != normalized { tagLabel = normalized }
    }

    func noteTried(now: Date = .now) { lastTriedAt = now }

    /// The engine's connection when the app came forward and tried again: "Reconnecting…" lasts until that try reports,
    /// not the minute a drop from live is given to ride out.
    @ObservationIgnored var retryingFrom: Connection?

    /// `engine` is the engine's connection as the app came forward, before it tries again.
    func foregrounded(now: Date = .now, engine: Connection? = nil) {
        // The time away isn't time without an answer; a reason that came meanwhile is said before the next try.
        downAt = .now
        inFront = true
        speak()
        switch state {
        // A drop still riding out its wait starts it over; the next refusal doesn't end it (`retryingFrom`).
        case .reconnecting(let since) where now.timeIntervalSince(since) < Self.reconnectingFor(engine ?? .connecting):
            state = .reconnecting(since: now)
            return
        case .reconnecting, .offline(.macUnreachable), .offline(.macAsleep), .offline(.macQuit), .offline(.remoteOff), .offline(.noNetwork),
             .offline(.notResponding), .offline(.localNetworkOff):
            state = .reconnecting(since: now)
        case .offline(.tailscaleOff) where vpnUp: state = .reconnecting(since: now)
        default: return
        }
        retryingFrom = engine
    }

    /// Nobody reads it, and a wait iOS suspends would be over the moment the app is back.
    func backgrounded() {
        inFront = false
        saying?.cancel()
    }
}

/// Whether a Mac has a battery, kept so its chip shows a laptop while it is out of reach and says nothing.
enum MacShapes {
    static let key = "mac.portable"

    static func portable(_ macID: String, in defaults: UserDefaults = SharedStorage.defaults) -> Bool {
        (defaults.dictionary(forKey: key) as? [String: Bool])?[macID] ?? false
    }

    static func set(portable: Bool, for macID: String, in defaults: UserDefaults = SharedStorage.defaults) {
        var all = defaults.dictionary(forKey: key) as? [String: Bool] ?? [:]
        guard all[macID] != portable else { return }
        all[macID] = portable
        defaults.set(all, forKey: key)
    }

    static func forget(mac macID: String, in defaults: UserDefaults = SharedStorage.defaults) {
        guard var all = defaults.dictionary(forKey: key) as? [String: Bool], all.removeValue(forKey: macID) != nil else { return }
        defaults.set(all, forKey: key)
    }
}

extension MacConnection {
    var symbol: String {
        switch kind {
        case .macos: portable ? "laptopcomputer" : "desktopcomputer"
        case .windows, .wsl: "pc"
        default: "server.rack"
        }
    }
}

/// Tracks dropped-reply IDs already returned to drafts per paired computer so they aren't re-inserted on reconnect.
enum SettledDropsStore {
    private static func key(for macID: String) -> String { "settledDrops." + macID }

    static func ids(for macID: String, in defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: key(for: macID)) ?? [])
    }

    static func save(_ ids: Set<String>, for macID: String, in defaults: UserDefaults = .standard) {
        defaults.set(Array(ids), forKey: key(for: macID))
    }

    static func forget(mac macID: String, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(for: macID))
    }
}

import SideASessionKit
import AppKit
import CryptoKit
import Foundation
import IOKit
import Network
import Observation
import SideACore
import SystemConfiguration

@MainActor @Observable
final class RemoteController {
    static let enabledKey = RemotePrefs.enabledKey
    static let portKey = RemotePrefs.portKey
    static let lanKey = RemotePrefs.lanKey
    static let anywhereKey = RemotePrefs.anywhereKey
    /// The Host the phone sends over the relay: it can't resolve, so no browser can send it (docs/remote/tunnel.md).
    nonisolated static let relayHost = "sidea-relay.invalid"
    static var enabled: Bool { RemotePrefs().enabled }
    static var basePort: UInt16 { AppCopies.isRelease ? 47800 : 47900 }

    var on: Bool
    /// Kept from the device list, so what asks whether Remote is active never reads the Keychain.
    @ObservationIgnored private(set) var hasDevices = false
    var active: Bool { on && hasDevices }
    private(set) var tailscale: TailscaleStatus?
    /// Nil until checked, or when `socketfilterfw` couldn't be read.
    private(set) var firewall: FirewallStatus?
    private(set) var listening: [String: RemoteServer.ListenerState] = [:]
    private(set) var port: UInt16
    private(set) var pairing: PairingSession?
    private(set) var keyID: String?
    var error: String? { didSet { errorSource = nil } }
    @ObservationIgnored var errorSource: RemoteErrorSource?
    let key = KeyCheck()
    private(set) var portsRanOut = false
    @ObservationIgnored private(set) var opened = false
    @ObservationIgnored var probe: @Sendable () async -> TailscaleStatus = { await TailscaleCLI.shared.status() }
    var signs: @Sendable (RemoteKeychain.Identity) -> Bool {
        get { key.signs }
        set { key.signs = newValue }
    }
    private(set) var connected: [String: Int] = [:]
    var phoneConnected: Bool { connected.values.contains { $0 > 0 } }
    private(set) var tunnelStatus: TunnelClient.Status = .off

    @ObservationIgnored private(set) weak var store: AccountStore?
    @ObservationIgnored var cleanupBridge: (@MainActor @Sendable ([String], TimeInterval) async throws -> Data)?
    @ObservationIgnored private(set) lazy var devices = DeviceStore(keychain: keychain, prefs: prefs)
    @ObservationIgnored private(set) lazy var transcription = RemoteTranscription(keychain: keychain)
    @ObservationIgnored lazy var calls = CallBroker.forApp(self)
    nonisolated let cache = RemoteCache()
    @ObservationIgnored let keychain: RemoteKeychain
    @ObservationIgnored let prefs: RemotePrefs
    @ObservationIgnored private let fixed: [String]?
    @ObservationIgnored private let firstPort: UInt16
    @ObservationIgnored private var identity: RemoteKeychain.Identity?
    @ObservationIgnored var server: RemoteServer?
    @ObservationIgnored var hub: EventHub?
    @ObservationIgnored private(set) var terminals: TerminalHub?
    /// ScreenShare follows it: a new hub, or none after tearDown, and its reports start over.
    @ObservationIgnored private(set) var screens: ScreenHub? { didSet { screen.hub = screens } }
    let screen = ScreenShare()
    @ObservationIgnored private(set) var transcripts: TranscriptStream?
    @ObservationIgnored private(set) var events: RemoteEvents?
    @ObservationIgnored private(set) var tunnel: TunnelClient?
    @ObservationIgnored private(set) var pairTicket: Data?
    /// New with each server (`renewEpoch`): its event ring starts at seq 0, so a phone's place in the last one must not be
    /// replayed from.
    @ObservationIgnored var epoch = RemoteController.freshEpoch()
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var busySince: Date?
    @ObservationIgnored private let observers = NotificationBag()
    @ObservationIgnored lazy var idempotencyURL = (store?.root ?? URL(fileURLWithPath: NSTemporaryDirectory()))
        .appendingPathComponent("remote/idempotency.sqlite")
    @ObservationIgnored lazy var approvals = ApprovalsLog(url: (store?.root ?? URL(fileURLWithPath: NSTemporaryDirectory()))
        .appendingPathComponent("remote/approvals.json"))
    @ObservationIgnored lazy var snoozes = Snoozes(url: (store?.root ?? URL(fileURLWithPath: NSTemporaryDirectory())).appendingPathComponent("remote/snoozes.json")) { [weak self] in self?.events?.liveChanged() }
    @ObservationIgnored lazy var pulls = PullRequests { [weak self] in self?.events?.liveChanged() }
    @ObservationIgnored var checkForUpdates: (@MainActor () -> Bool)?
    @ObservationIgnored lazy var moves = Moves.forApp(self)
    @ObservationIgnored private(set) lazy var computers = LinkedComputers(keychain: keychain)

    init(store: AccountStore, keychain: RemoteKeychain, prefs: RemotePrefs = RemotePrefs(), addresses: [String]? = nil, port fixedPort: UInt16? = nil) {
        self.store = store; self.keychain = keychain; self.prefs = prefs; fixed = addresses
        on = prefs.enabled
        let saved = prefs.savedPort
        let range = addresses != nil ? 1_024...65_535 : Int(Self.basePort)...Int(Self.basePort) + 9
        firstPort = fixedPort ?? Self.basePort
        port = fixedPort ?? (range.contains(saved) ? UInt16(saved) : Self.basePort)
        store.keepAwake.phoneConnected = { [weak self] in self?.phoneConnected == true }
    }

    /// Demo mode and `swift run` never serve: the demo's data is fictional, and outside an app there is no Keychain identity.
    var available: Bool { fixed != nil || (Bundle.main.bundleURL.pathExtension == "app" && store?.isDemo == false) }

    var mac: MacInfo {
        MacInfo(id: Self.macID, name: Self.harness("SIDEA_HARNESS_NAME") ?? Self.macName(MacNames.computer ?? "Mac", release: AppCopies.isRelease), os: .macos)
    }

    nonisolated static func macName(_ name: String, release: Bool) -> String { release ? name : name + " Dev" }

    static func harness(_ name: String) -> String? {
        #if DEBUG
        return ProcessInfo.processInfo.environment[name].flatMap { $0.isEmpty ? nil : $0 }
        #else
        return nil
        #endif
    }

    var endpoints: Endpoints? {
        if let fixed, let address = fixed.first {
            let lans = fixed.dropFirst().map { Self.hostPort($0, port) }
            return Endpoints(tailnet: Self.hostPort(address, port), lan: lans.first, lans: lans.isEmpty ? nil : lans)
        }
        let lans = boundLAN.map { Self.hostPort($0, port) }
        if let address = boundTailnet.first {
            return Endpoints(tailnet: Self.hostPort(address, port), name: tailscale?.dnsName.map { "\($0):\(port)" },
                             lan: lans.first, lans: lans.isEmpty ? nil : lans)
        }
        guard let primary = lans.first else { return nil }
        return Endpoints(tailnet: primary, lan: primary, lans: lans)
    }

    var lanOn: Bool { prefs.lan }

    var anywhereOn: Bool { prefs.anywhere }

    func start() {
        guard available else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.macDidWake() }
        }, center: center)
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.macWillSleep() }
        }, center: center)
        observers.append(center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.macWillPowerOff() }
        }, center: center)
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appWillQuit() }
        }, center: .default)
        if on {
            open()
            bringUp()
        }
        refresh()
    }

    private func open() {
        guard !opened else { return }
        opened = true
        if fixed == nil, store?.isDemo == false { RemoteLog.shared.open() }
        let info = Bundle.main.infoDictionary
        RemoteLog.shared("Side A \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?")) "
                         + "\(Bundle.main.bundleIdentifier ?? "") at \(Bundle.main.bundlePath); port \(port), \(devices.devices.count) paired")
        hasDevices = !devices.devices.isEmpty
        if devices.unreadable != nil { error = devices.unreadable }
        if let store { HandoffLinks.of(store).load(store) }
        // Loading them arms the timer that wakes a timed snooze kept from before a restart.
        _ = snoozes
    }

    func setEnabled(_ value: Bool) {
        if value { open() }
        RemoteLog.shared("Remote turned \(value ? "on" : "off")")
        on = value
        prefs.enabled = value
        Task { await store?.syncHosting() }
        Task { await store?.syncPool() }
        if value {
            bringUp()
            refresh()
        } else {
            tearDown(goodbye: ServerEvent.byeOff)
            store?.island.handBackUnseen()
        }
        store?.startNotifications()
    }

    func setLAN(_ value: Bool) {
        prefs.lan = value
        rebind()
    }

    func setAnywhere(_ value: Bool) {
        prefs.anywhere = value
        if value { startTunnel() } else { stopTunnel() }
        rebind()
    }

    func handOff() {
        leaving = ServerEvent.byeUpdate
        calls.end(.lostMac)
        screen.end(.ended)
        server?.goodbye(leaving)
    }

    /// The update didn't happen, so quitting is quitting again.
    func cancelHandOff() { leaving = ServerEvent.byeQuit }

    /// What the phones are told when the app ends: that it was quit, unless an update or a shutdown is what ends it.
    @ObservationIgnored private(set) var leaving = ServerEvent.byeQuit

    /// The server's goodbyes leave first, since the tunnel carries them to a phone away from home.
    func appWillQuit() {
        if opened { devices.flush() }
        server?.goodbye(leaving)
        server?.stop(flush: true)
        // Quitting is the owner's doing: the relay says nothing to the phones about a Mac that said so.
        tunnel?.goodbye(TunnelControl.Goodbye.quit, flush: true)
    }

    func macWillSleep() { calls.end(.sleep); server?.goodbye(ServerEvent.byeSleep); tunnel?.suspend(goodbye: TunnelControl.Goodbye.sleep) }

    /// Another app can call the shutdown off, and nothing says so: quitting long after it is quitting.
    func macWillPowerOff() {
        leaving = ServerEvent.byeShutdown
        shutdownPassed?.cancel()
        shutdownPassed = Task { [weak self, shutdownWithin] in
            try? await Task.sleep(for: shutdownWithin)
            if !Task.isCancelled, self?.leaving == ServerEvent.byeShutdown { self?.leaving = ServerEvent.byeQuit }
        }
    }

    @ObservationIgnored private var shutdownPassed: Task<Void, Never>?
    @ObservationIgnored var shutdownWithin: Duration = .seconds(300)

    func macDidWake() { tunnel?.resume(); refresh() }

    private func bringUp() {
        guard available else { return }
        do {
            guard let identity = try keychain.identity() else { return }
            self.identity = identity
            keyID = SPKI.keyID(identity.spkiHash.base64URL)
        } catch {
            key.unreadable()
            return
        }
        guard key.state == .signed else {
            if let identity { key.check(identity) { [weak self] in if self?.on == true { self?.bringUp() } } }
            return
        }
        if server == nil, let identity {
            let server = RemoteServer(identity: identity, epoch: renewEpoch(), idempotency: IdempotencyStore(url: idempotencyURL),
                                      handler: RemoteRoutes.handler(self))
            server.proxy = { request, port, target, cookie in await PreviewProxy.forward(request, port: port, target: target, cookie: cookie) }
            server.stateChanged = { [weak self] states in
                Task { @MainActor in self?.listenersChanged(states) }
            }
            server.authenticated = { [weak self] id in
                Task { @MainActor in
                    self?.devices.seen(id)
                    self?.store?.keepAwake.phoneSeen()
                }
            }
            server.active = { [weak self] in
                Task { @MainActor in self?.store?.keepAwake.phoneSeen() }
            }
            server.connectionClosed = { [weak self] id in
                Task { @MainActor in self?.pairing?.dropped(connection: id) }
            }
            server.devicesUnavailable = { [weak self] in
                Task { @MainActor in self?.reloadDevices() }
            }
            let hub = EventHub(queue: server.queue, epoch: epoch, snapshot: { [weak self] in
                self?.events?.snapshot() ?? { seq, epoch in StateSnapshot(seq: seq, epoch: epoch) }
            }, hello: { [weak self] in
                self?.hello(paired: true) ?? Hello(app: "", build: 0, mac: MacInfo(id: "", name: ""), capabilities: [], epoch: "", serverTime: 0,
                                                   remoteOn: false, endpoints: Endpoints(tailnet: ""), keyID: "")
            })
            server.savedHello = { [weak hub] in hub?.savedHello() }
            server.changed = { [weak hub] in hub?.keepGreeting() }
            hub.greeted = { [weak self] device, capabilities in
                Task { @MainActor in self?.noteCapabilities(device, capabilities) }
            }
            hub.socketsChanged = { [weak self] counts in
                Task { @MainActor in self?.socketsChanged(counts) }
            }
            hub.presenceChanged = { [weak self] _ in Task { @MainActor in self?.push.watchingChanged() } }
            push.attentionState = { [weak self] id in
                guard let entry = self?.upgrades.sessionMeta.entry(for: id) else { return (false, false) }
                return (entry.muted, entry.parentSessionID != nil)
            }
            let terminals = TerminalHub(queue: server.queue, epoch: epoch) { [weak self] in self?.store?.hosted }
            store?.hosted.onRefresh = { [weak self, weak terminals] in
                self?.events?.hostedChanged()
                guard let terminals else { return }
                terminals.queue.async { terminals.evaluateAll() }
            }
            store?.hosted.onEnded = { [weak terminals] name, status, reason in terminals?.ended(name, status: status, reason: reason) }
            store?.hosted.onAttention = { [weak self] name, attention in
                if attention.kind == .unsent, let reply = attention.reply { self?.receipts.unsent(reply, reason: attention.text) }
                self?.events?.hostedAttention(name, attention)
            }
            let screens = ScreenHub(queue: server.queue, share: screen) { [weak self] name in
                guard let tab = await self?.store?.hosted.clients(name).first(where: { !$0.phone }) else { return nil }
                return TerminalFocus.host(of: Int(tab.pid))?.pid
            }
            screen.deviceName = { [weak self] id in self?.devices.name(id) }
            server.opened = { [weak hub, weak terminals, weak screens] peer in
                switch peer.path {
                case ["v1", "ws", "events"]: hub?.attach(peer)
                case let path where path.count == 4 && path.starts(with: ["v1", "ws", "term"]): terminals?.attach(peer, name: path[3])
                case let path where path.count == 4 && path.starts(with: ["v1", "ws", "screen"]): screens?.attach(peer, mode: path[3])
                default: peer.close(4404, "no such socket")
                }
            }
            server.farewell = { [weak hub] peer, reason in hub?.farewell(peer, reason: reason) }
            if let store {
                events = RemoteEvents(store: store, hub: hub, queue: server.queue)
                transcripts = TranscriptStream(store: store, hub: hub)
            }
            self.hub = hub
            self.terminals = terminals
            self.screens = screens
            server.macID = Self.macID
            self.server = server
            sweeper = Task { [weak self] in
                while !Task.isCancelled {
                    self?.sweepOrphans()
                    await self?.push.forgetUnpaired()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
        }
        recordIfActive()
        server?.setDevices(devices.hashes, keys: devices.confirmKeys)
        if monitor == nil, fixed == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                Task { @MainActor in self?.networkReported(SeenNetwork(path: path, addresses: .current())) }
            }
            monitor.start(queue: DispatchQueue(label: "com.arnenoori.sidea.remote.path"))
            self.monitor = monitor
        }
        startTunnel()
        rebind()
    }

    private func startTunnel() {
        guard on, anywhereOn, tunnel == nil, let server, let base = relayURL, let key = readInstallKey() else { return }
        let tunnel = TunnelClient(base: base, key: key, register: { try await RelayClient(base: base, key: key).register() }) { [weak server] done in
            guard let server else { return done(nil) }
            server.tunnelPort(done)
        }
        tunnel.statusChanged = { [weak self] status in
            Task { @MainActor in
                self?.tunnelStatus = status
                if status == .connected { self?.push.relayMayBeBack() }
            }
        }
        server.setTunnel(true)
        if devices.unreadable == nil { tunnel.setDevices(tunnelDevices) }
        if let pairTicket { tunnel.setPairing(ticket: pairTicket) }
        tunnel.start()
        self.tunnel = tunnel
    }

    private func stopTunnel() {
        tunnel?.stop(goodbye: TunnelControl.Goodbye.off)
        tunnel = nil
        server?.setTunnel(false)
        tunnelStatus = .off
    }

    private var tunnelDevices: [TunnelControl.Device] {
        devices.devices.map { TunnelControl.Device(id: $0.id, secretHash: $0.secretHash) }
    }

    static let noPort = "Side A can't open a port for your iPhone. Quit other servers, then try again."

    @ObservationIgnored private var sweeper: Task<Void, Never>?
    @ObservationIgnored private var reprobe: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var busyPortTask: Task<Void, Never>?
    @ObservationIgnored private var serverGeneration = 0
    @ObservationIgnored var reprobeAfter: Duration = .seconds(60)
    @ObservationIgnored var busyFor: Duration = .seconds(10)
    @ObservationIgnored private var reprobes = 0

    func sweepOrphans(now: Date = Date()) {
        devices.saveRemovals()
        for device in devices.orphans(now: now) {
            RemoteLog.shared("pairing: \(device.name) (device \(device.id.prefix(6))) never connected within \(Int(DeviceStore.claimTime / 60)) minutes; removed")
            revoke(device.id)
        }
    }

    /// `goodbye` tells the phones connected now why, while the hub that writes it and the tunnel that carries it are up.
    func tearDown(goodbye reason: String? = nil) {
        calls.end(.remoteOff)
        if let reason {
            screen.end(.ended)
            server?.goodbye(reason)
        }
        sweeper?.cancel(); sweeper = nil
        stopTunnel()
        codex.stop()
        events?.stop(); events = nil
        push.stopScheduling()
        previews.revokeAll()
        hub = nil
        transcripts?.stop(); transcripts = nil
        terminals = nil
        if let screens { screens.queue.sync { screens.stopAll() } }
        // ScreenShare drops its reports still on their way, and nobody is watching: the watcher would outlive the socket.
        screens = nil
        server?.stop()
        server = nil
        monitor?.cancel(); monitor = nil
        network = nil
        reprobe?.cancel(); reprobe = nil
        refreshTask?.cancel(); refreshTask = nil
        refreshGeneration += 1
        busyPortTask?.cancel(); busyPortTask = nil
        busySince = nil
        serverGeneration += 1
        listening = [:]
        connected = [:]
        portsRanOut = false
        endPairing()
    }

    struct SeenNetwork: Equatable {
        var path: NWPath?
        var addresses: RemoteAddresses
    }

    @ObservationIgnored private var network: SeenNetwork?

    /// macOS also reports a network that is as it was. What failed here is tried again then too, in this process; asking
    /// Tailscale and the firewall starts five others.
    func networkReported(_ now: SeenNetwork) {
        guard on else { return }
        guard now != network else {
            retryConnections()
            return rebind()
        }
        network = now
        refresh()
    }

    /// The paired devices, the tunnel and the relay, where the last try at them failed.
    private func retryConnections() {
        reloadDevices()
        if tunnel == nil { startTunnel() }
        tunnel?.networkChanged()
        push.relayMayBeBack()
    }

    /// Tailscale's state and the addresses to bind, re-read on launch, wake, network changes and while the tab is open.
    /// Off, nothing is probed: finding the CLI can take a login shell.
    func refresh() {
        guard on else { return }
        retryConnections()
        guard fixed == nil else { return rebind() }
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let status = await probe()
            guard !Task.isCancelled, on, generation == refreshGeneration else { return }
            let changed = status.state != tailscale?.state || status.addresses != tailscale?.addresses
            tailscale = status
            if changed { RemoteLog.shared("tailscale: \(status.state), \(status.addresses.count) addresses, \(boundTailnet.count) to listen on") }
            rebind()
            // Tailscale installed but not up when asked, as it can be for a moment at login or after its own update:
            // nothing else would ask again until the network changed, and the phone would find no one at the address.
            reprobe?.cancel()
            reprobe = nil
            if on, [.stopped, .noAddress, .needsLogin].contains(status.state) {
                let wait = reprobeAfter * min(1 << min(reprobes, 4), 10)
                reprobe = Task { [weak self] in
                    try? await Task.sleep(for: wait)
                    guard !Task.isCancelled else { return }
                    self?.reprobes += 1
                    self?.refresh()
                }
            } else {
                reprobes = 0
            }
            // Loopback is exempt, so a blocked Mac answers itself and drops only the phone; this is the one place it shows.
            if on {
                let checked = await Firewall.status()
                guard !Task.isCancelled, on, generation == refreshGeneration else { return }
                if checked != firewall { RemoteLog.shared("firewall: \(checked.map { "\($0)" } ?? "couldn't be read")") }
                firewall = checked
            }
        }
    }

    private(set) var boundTailnet: [String] = []
    private(set) var boundLAN: [String] = []

    private func snapshotInterfaces() { guard fixed == nil else { return }
        let interfaces = RemoteAddresses.current(primary: Self.primaryInterface())
        boundLAN = lanOn ? interfaces.lan : []
        guard let status = tailscale, status.state == .ready else { boundTailnet = []; return }
        boundTailnet = interfaces.tailnet.isEmpty ? status.addresses : status.addresses.filter(interfaces.tailnet.contains)
    }

    private static func primaryInterface() -> String? {
        let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any]; return global?["PrimaryInterface"] as? String
    }

    private func rebind() {
        snapshotInterfaces()
        guard on, let server else { return }
        let addresses = fixed ?? boundTailnet + boundLAN
        var names = Set<String>()
        if let name = tailscale?.dnsName { names.insert(name) }
        if lanOn, let local = MacNames.local { names.insert(local) }
        if tunnel != nil { names.insert(Self.relayHost) }
        server.serve(addresses: addresses, port: port, names: names)
    }

    private func listenersChanged(_ states: [String: RemoteServer.ListenerState]) {
        listening = states
        // The previous copy may still be exiting; after ten seconds busy, move up a port (at most nine).
        if states.values.contains(.portInUse) {
            if busySince == nil {
                busySince = Date()
                let generation = serverGeneration
                busyPortTask?.cancel()
                busyPortTask = Task { [weak self] in
                    guard let wait = self.map({ $0.hurried ? .zero : $0.busyFor }) else { return }
                    try? await Task.sleep(for: wait)
                    guard let self, !Task.isCancelled, generation == serverGeneration,
                          busySince != nil, listening.values.contains(.portInUse) else { return }
                    busySince = nil
                    guard let next = Self.nextPort(after: port, base: Self.basePort) else {
                        portsRanOut = true
                        hurried = false
                        return
                    }
                    move(to: next)
                }
            }
        } else {
            if states.values.contains(.ready) { hurried = false }
            busyPortTask?.cancel(); busyPortTask = nil
            busySince = nil
        }
    }

    /// After a click no earlier copy is still leaving, so a taken port is passed at once: ten waits would be over a minute.
    @ObservationIgnored private var hurried = false

    private func move(to next: UInt16) {
        port = next
        prefs.savedPort = Int(next)
        server?.serve(addresses: [], port: next)
        rebind()
    }

    /// On the user's click, after Side A couldn't listen: from the first port again when it ran out of them.
    func tryListening() {
        guard on else { return }
        let next = portsRanOut ? firstPort : port
        portsRanOut = false
        hurried = true
        move(to: next)
    }

    nonisolated static func nextPort(after port: UInt16, base: UInt16) -> UInt16? {
        port < base + 9 ? port + 1 : nil
    }

    private func recordIfActive() {
        if active { events?.start(); codex.start(); push.sweepStaleAlerts(); Task { await inbox.refresh() } } else { events?.stop(); codex.stop(); push.stopScheduling() }
    }

    func socketsChanged(_ counts: [String: Int]) {
        let wasConnected = phoneConnected
        connected = counts
        // Its rows can have been built before it counted as connected, with a pull request nobody had asked about lately.
        if phoneConnected, !wasConnected { events?.liveChanged() }
        for id in counts.keys { devices.seen(id) }
        push.watchingChanged()
    }

    @ObservationIgnored private(set) lazy var push = RemotePush(controller: self)
    @ObservationIgnored private(set) lazy var previews = RemotePreviews(controller: self)
    @ObservationIgnored private(set) lazy var codex = CodexTerminals(store: store)
    @ObservationIgnored private(set) lazy var inbox = ClaudeInbox(store: store)
    @ObservationIgnored private(set) lazy var receipts = ReplyReceipts(store: store)
    @ObservationIgnored let typer = TerminalTyper()

    /// SIDEA_RELAY_URL for a local relay; release builds use production, every other build staging. The demo (and the
    /// harness) only ever uses SIDEA_RELAY_URL, so it never reaches a real relay unasked.
    @ObservationIgnored lazy var relayURL: URL? = ProcessInfo.processInfo.environment["SIDEA_RELAY_URL"].flatMap(URL.init(string:))
        ?? (store?.isDemo != false ? nil
            : URL(string: Bundle.main.bundleIdentifier == AppCopies.releaseID ? "https://push.getsidea.com" : "https://push-staging.getsidea.com"))

    /// For what shows in a view: reading it never changes what the settings say, since a view body may read it. Acting on
    /// the key goes through `readInstallKey`.
    var installKey: Curve25519.Signing.PrivateKey? { try? keychain.installKey() }

    var installID: String? { installKey.map { RelaySignature.installID($0.publicKey.rawRepresentation) } }

    enum PairReadiness: Equatable {
        case ready, starting, keyWaiting, keyBroken, noNetwork, devicesUnreadable
        case cantListen(String)
    }

    var pairReadiness: PairReadiness {
        if devices.unreadable != nil { return .devicesUnreadable }
        if listening.values.contains(.ready) || tunnelStatus == .connected { return .ready }
        switch key.state {
        case .waiting: return .keyWaiting
        case .refused, .unreadable: return .keyBroken
        case .unchecked, .checking, .signed: break
        }
        if portsRanOut { return .cantListen(Self.noPort) }
        if let failure = listening.values.compactMap({ if case .failed(let why) = $0 { why } else { nil } }).first {
            return .cantListen("Side A couldn't listen: \(failure)")
        }
        if endpoints == nil, !(anywhereOn && relayURL != nil) { return .noNetwork }
        return .starting
    }

    func beginPairing() {
        guard on else { return }
        pairing?.end()
        pairing = PairingSession(installID: readInstallKey().map { RelaySignature.installID($0.publicKey.rawRepresentation) })
        pairTicket = Data(Secret.bytes(16))
        tunnel?.setPairing(ticket: pairTicket)
        refresh()
    }

    func endPairing() {
        pairing?.end()
        pairing = nil
        pairTicket = nil
        tunnel?.setPairing(ticket: nil)
    }

    var qrLink: String? {
        guard let pairing, let identity else { return nil }
        var relay: (url: URL, installID: String, ticket: Data)?
        if tunnel != nil, let installID, let relayURL, let pairTicket { relay = (relayURL, installID, pairTicket) }
        guard endpoints != nil || relay != nil else { return nil }
        return PairingSession.link(address: endpoints?.tailnet, lan: endpoints?.lans ?? [], spki: identity.spkiHash, mac: mac,
                                   tailnetName: tailscale?.tailnet, code: pairing.code.code, relay: relay)
    }

    var spki: Data? { identity?.spkiHash }

    /// For Copy Diagnostics: a release build's key should say teamid:…, never cdhash:….
    var keyAccess: String { keychain.keyAccess() }

    static func p256(_ key: String?) -> String? {
        guard let key, let raw = Secret.base64url(key), raw.count == 65, (try? P256.Signing.PublicKey(x963Representation: raw)) != nil else { return nil }
        return key
    }

    func completePairing(_ attemptID: String) -> PairResponse? {
        guard let (attempt, key) = pairing?.takeApproved(attemptID) else { return nil }
        let request = attempt.request
        let token = DeviceToken.make()
        let device = RemoteDevice(id: request.deviceID, name: String(request.device.name.prefix(100)), model: String(request.device.model.prefix(40)),
                                  system: String(request.device.system.prefix(40)), app: String(request.device.app.prefix(20)),
                                  build: request.device.build, hash: DeviceToken.hash(token), secretHash: request.deviceSecretHash,
                                  pushKey: key?.data, pushKeyID: key?.keyID,
                                  confirmKey: Self.p256(request.confirmKey), unlockKey: Self.p256(request.unlockKey),
                                  created: Date().timeIntervalSince1970, lastSeen: nil, computer: request.device.capabilities.contains(.computer) ? "" : nil)
        let replacedSameID = devices.devices.contains { $0.id == device.id }
        do { try devices.add(device, replacing: request.replaces) } catch {
            RemoteLog.shared("pairing: \(device.name) approved, but saving it failed: \(error.localizedDescription)")
            report(error.localizedDescription, from: .pairing)
            pairing?.finished(attemptID, saved: false)
            return nil
        }
        pairing?.finished(attemptID, saved: true)
        resolve(.pairing)
        RemoteLog.shared("pairing: paired \(device.name) (device \(device.id.prefix(6)))" + (request.replaces.map { ", replacing \($0.prefix(6))" } ?? ""))
        if let old = request.replaces, old != device.id { invalidate(old) }
        if replacedSameID { invalidate(device.id, keepPush: true) }
        devicesChanged()
        if store?.island.installed[.claude] != true { Task { await store?.setIsland(.claude, "on") } }
        let relay = key.flatMap { key in installID.flatMap { id in relayURL.map { RelayInfo(url: $0.absoluteString, installID: id, keyID: key.keyID.base64URL) } } }
        return PairResponse(token: token, deviceID: device.id, mac: mac, relay: relay, hello: hello(paired: true))
    }

    func revoke(_ id: String) {
        devices.remove(id)
        resolve(.devices)
        invalidate(id)
        devicesChanged()
    }

    /// Everything a device's token opened: its sockets, idempotency records, previews and, unless it was only paired
    /// again under the same id with its new push key already saved, its push key. The one place for this, so a
    /// removal, a replacement and a reset can't each forget something. Tunnel streams are covered twice: what runs in
    /// them is ordinary server connections, closed here, and devicesChanged sends the relay the new list, on which it
    /// closes the phone's socket.
    private func invalidate(_ id: String, keepPush: Bool = false) {
        if !keepPush { server?.revoke(id); push.forget(id) }
        previews.revoke(device: id); calls.revoked(id)
        store?.island.dropQueued(device: id)
    }

    func reloadDevices(now: Date = Date()) {
        guard opened, let was = devices.unreadable, now.timeIntervalSince(lastDeviceReload) >= Self.deviceReloadEvery else { return }
        lastDeviceReload = now
        devices.load()
        guard devices.unreadable == nil else { return }
        RemoteLog.shared("paired devices readable again: \(devices.devices.count)")
        if error == was { error = nil }
        devicesChanged()
    }

    nonisolated static let deviceReloadEvery: TimeInterval = 5
    @ObservationIgnored private var lastDeviceReload = Date.distantPast

    func resetDevices() {
        // A list that can't be read doesn't say which phones it held: what they left queued does, and the relay drops
        // everything it has for this Mac.
        let unknown = devices.unreadable != nil
        let gone = Set(devices.devices.map(\.id)).union(store?.island.devicesQueueing ?? [])
        do { try devices.reset() } catch { self.error = error.localizedDescription; return }
        for id in gone { invalidate(id) }
        if unknown { Task { await push.deleteInstall() } }
        error = nil
        devicesChanged()
    }

    /// After a refused or unreadable key: asked again on the user's click, never on its own, since asking can raise a
    /// keychain dialog. Paired iPhones stay.
    func tryKeyAgain() {
        guard on, key.state == .refused || key.state == .unreadable else { return }
        key.reset()
        bringUp()
        refresh()
    }

    func makeNewKey() {
        tearDown()
        keychain.deleteIdentity()
        identity = nil
        key.reset()
        for device in devices.devices {
            devices.remove(device.id)
            invalidate(device.id)
        }
        // One that can't be read now would let everyone back in once it can.
        if devices.unreadable != nil { resetDevices() }
        devicesChanged()
        if on { bringUp(); refresh() }
    }

    func devicesChanged() {
        hasDevices = !devices.devices.isEmpty
        server?.setDevices(devices.hashes, keys: devices.confirmKeys)
        tunnel?.setDevices(tunnelDevices)
        store?.island.handBackUnseen()
        recordIfActive()
        store?.startNotifications()
    }

    func uninstall() async {
        tearDown()
        if (try? keychain.installKey(create: false)) != nil { await push.deleteInstall() }
        await computers.removeAll(mac)
        keychain.deleteTranscriptionKey()
        keychain.deleteInstallKey()
        keychain.deleteDevices()
        keychain.deleteIdentity()
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: idempotencyURL.path + suffix) }
        approvals.forget()
        prefs.resetEnabled()
    }

    #if DEBUG
    var confirmCheck: (@Sendable (HTTPRequest, String, ConfirmPurpose, String, ConfirmProof) -> HTTPResponse?)?
    #endif

    static let capabilities: Set<Capability> = [.providers, .gzip, .repliesEcho, .confirmSigned, .confirmActions, .events, .answersQuestions, .answersPlans, .answersMode, .replyFollowUp, .replyNote, .interrupt, .images, .diffs,
                                                .uploads, .setup, .options, .push, .transcriptStream, .transcriptContext, .ports, .interruptNextStep,
                                                .quit, .mac, .history, .search, .cleanup, .incidents, .autopilot, .autopilotToggle, .autopilotAnswers, .autopilotContinues, .repliesQueue, .files, .fileRead,
                                                .accountsUse, .worth, .rotation, .repliesDropped, .repliesReceipts, .transcribe,
                                                .repliesSeen, .repliesPromote, .interruptResend, .screen, .pullRequests, .snooze, .failures, .ping, .callSetup]

    func noteCapabilities(_ device: String, _ capabilities: Set<Capability>) {
        let rotation = capabilities.contains(.rotation), groups = capabilities.contains(.readyGroups), focus = capabilities.contains(.activityFocus)
        guard let known = devices.devices.first(where: { $0.id == device }),
              known.rotationPushes ?? false != rotation || known.readyGroups ?? false != groups || known.activityFocus ?? false != focus else { return }
        do {
            try devices.update(device) {
                $0.rotationPushes = rotation
                $0.readyGroups = groups; $0.activityFocus = focus
            }
        } catch { RemoteLog.shared("couldn't save device \(device.prefix(6))'s capabilities: \(error.localizedDescription)") }
    }

    var capabilities: Set<Capability> {
        var capabilities = store?.hosted.available == true ? Self.capabilities.union(RemoteUpgrades.capabilities).union([.hosted, .replySteer, .terminal, .terminalScroll, .continueOnPhone, .restart, .restartAgent, .restartAgentImages, .sessionSettings, .hostedTrust, .hostedShow, .moves, .movesWhen, .standby])
            : Self.capabilities.union(RemoteUpgrades.capabilities)
        if checkForUpdates != nil { capabilities.insert(.updateCheck) }
        if codex.offered { capabilities.formUnion([.replyTerminal, .sessionSettings]) }
        if inbox.installed { capabilities.insert(.replyInbox) }
        if screen.on { capabilities.insert(.screenOn) }
        return calls.offered ? capabilities.union([.call, .callHandsFree, .callReport]) : capabilities
    }

    /// Without a token (`paired` nil) or with one the Mac doesn't know (false), only what a phone needs before pairing:
    /// versions and the switch. Anyone on the same Wi-Fi can ask, so the Mac's name, id, addresses and key stay out; the
    /// QR code carries those.
    func hello(paired: Bool?) -> Hello {
        let info = Bundle.main.infoDictionary ?? [:]
        let known = paired == true
        return Hello(protocolVersion: ProtocolVersion.current, minProtocol: 1, maxProtocol: ProtocolVersion.current,
                     app: info["CFBundleShortVersionString"] as? String ?? "0", build: Int(info["CFBundleVersion"] as? String ?? "") ?? 0,
                     mac: known ? mac : MacInfo(id: "", name: ""), capabilities: known ? capabilities : [], minClientBuild: RemotePolicy.minClientBuild, epoch: epoch,
                     serverTime: Date().timeIntervalSince1970, paired: paired, remoteOn: on,
                     endpoints: known ? endpoints ?? Endpoints(tailnet: "") : Endpoints(tailnet: ""), keyID: known ? keyID ?? "" : "")
    }

    /// The phone's key for this Mac: a hash of the hardware UUID, so the UUID itself never leaves.
    static let macID: String = {
        if let id = harness("SIDEA_HARNESS_MAC_ID") { return id }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        let uuid = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        return macID(hardware: uuid ?? "unknown", bundleID: Bundle.main.bundleIdentifier, release: AppCopies.isRelease)
    }()

    /// Release keeps the id phones already hold. Side A Dev has its own, or the phone's one record per Mac would make each
    /// pairing overwrite the other's.
    nonisolated static func macID(hardware uuid: String, bundleID: String?, release: Bool) -> String {
        let seed = release ? uuid : uuid + "\n" + (bundleID ?? "")
        return IDs.hashed(seed)
    }

    static func hostPort(_ address: String, _ port: UInt16) -> String { address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)" }
}

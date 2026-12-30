import CryptoKit
import Foundation
import os
import SideACore
import SideAProtocol

@MainActor
final class RemotePush {
    private(set) var relayState = "unregistered"
    weak var controller: RemoteController?
    private var client: RelayClient?
    private let log = Logger(subsystem: "com.arnenoori.sidea", category: "push")
    private(set) var diagnostics: [String: (device: String, sent: Date, received: Date?)] = [:]

    let delivery = PushDelivery()
    /// Requests whose answer is still wanted: an alert for one stops retrying, and is held back or sent late, only while it is.
    var open: Set<String> = []
    var watched: [String: Watched] = [:]
    var watchTimer: Task<Void, Never>?
    /// Alerts to a request, question or plan that a relaunch would leave on a phone with nothing behind them.
    var outstanding = PushDismissals()
    var outstandingURL: URL?
    var swept = false
    var presenceOf: (String) -> EventHub.Presence? = { _ in nil }

    #if DEBUG
    var sealing: ((PushPayload, PushCategory, String, [String]) -> Void)?
    #endif

    init(controller: RemoteController) {
        self.controller = controller
        outstandingURL = controller.store?.root.appendingPathComponent("remote/pending-pushes.json")
        presenceOf = { [weak controller] device in controller?.hub?.presence(device) }
        delivery.noted = { [weak self] device, result in
            self?.relayState = "ok"
            self?.note(device, result)
        }
        delivery.failed = { [weak self] error in self?.failed(error, device: nil, doing: "send a notification") }
        delivery.relay = { [weak self] in self?.relay }
        delivery.paired = { [weak controller] device in controller?.devices.devices.contains { $0.id == device } != false }
    }

    var relay: RelayClient? {
        if let client { return client }
        guard let controller, let base = controller.relayURL, let key = controller.readInstallKey() else { return nil }
        client = RelayClient(base: base, key: key)
        return client
    }

    func checkRelay() async -> String {
        guard let relay else { return relayState }
        if let checked, Date().timeIntervalSince(checked) < 60 { return relayState }
        checked = Date()
        do {
            relayState = try await relay.registered() ? "ok" : "unregistered"
        } catch {
            failed(error, device: nil, doing: "check the relay")
        }
        return relayState
    }

    private var checked: Date?
    private(set) var tokenWarned: [String: Date] = [:]
    static let tokenWarnEvery: TimeInterval = 3_600

    static func warns(from previous: String?, to next: String, warned: Date?, now: Date) -> Bool {
        guard let previous, previous != next else { return false }
        return warned.map { now.timeIntervalSince($0) >= tokenWarnEvery } ?? true
    }

    func register(_ device: String, _ registration: PushRegistration) async -> Bool {
        guard let controller, let record = controller.devices.devices.first(where: { $0.id == device }) else { return false }
        do { try controller.devices.update(device) { $0.push = registration } } catch {
            RemoteLog.shared("couldn't save device \(device.prefix(6))'s push registration: \(error.localizedDescription)")
        }
        let now = Date()
        if Self.warns(from: record.push?.apnsToken, to: registration.apnsToken, warned: tokenWarned[device], now: now) {
            tokenWarned[device] = now
            RemoteLog.shared("device \(device) reported a new push token")
            NotificationRouter.deviceMoved(device, name: record.shownName)
        }
        perform(activities.reported(device, activities: Array(registration.activityTokens.keys), now: Date().timeIntervalSince1970))
        defer { refreshActivities() }
        return await put(device, registration, secretHash: record.secretHash, app: record.app)
    }

    private(set) var unacknowledged: Set<String> = [] {
        didSet { if unacknowledged.isEmpty { attempts = 0 } }
    }
    @ObservationIgnored private var retrying: Task<Void, Never>?
    private(set) var attempts = 0
    var retryAfter: Duration = .seconds(15)
    var putDevice: ((String, RelayClient.Device) async throws -> Bool)?
    var deleteDevice: ((String) async throws -> Void)?
    private var forgetting = false

    private func put(_ device: String, _ registration: PushRegistration, secretHash: String, app: String) async -> Bool {
        let input = RelayClient.Device(apnsToken: registration.apnsToken, bundleID: registration.bundleID,
                                       apnsEnvironment: registration.apnsEnvironment.rawValue, secretHash: secretHash,
                                       pushToStartToken: registration.pushToStartToken, appVersion: Self.version(app),
                                       notifyQuiet: registration.prefs.macQuiet)
        let send: (String, RelayClient.Device) async throws -> Bool
        if let putDevice { send = putDevice } else if let relay { send = { try await relay.put($0, $1) } } else { return false }
        do {
            let verified = try await send(device, input)
            guard stays(device) else { return false }
            relayState = "ok"
            note(device, verified ? "ok" : "unverified")
            unacknowledged.remove(device)
            return true
        } catch {
            guard stays(device) else { return false }
            if failed(error, device: device, doing: "register a phone") {
                unacknowledged.insert(device)
                scheduleRetry()
            } else {
                unacknowledged.remove(device)
            }
            return false
        }
    }

    /// Unpaired while its registration was on its way, answered or not: it is not to stay at the relay.
    private func stays(_ device: String) -> Bool {
        if controller?.devices.devices.contains(where: { $0.id == device }) != false { return true }
        forget(device)
        return false
    }

    private func scheduleRetry() {
        guard retrying == nil, !unacknowledged.isEmpty else { return }
        let wait = retryAfter * min(1 << min(attempts, 4), 10)
        attempts += 1
        retrying = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            retrying = nil
            await retryUnacknowledged()
        }
    }

    private func retryUnacknowledged() async {
        for device in unacknowledged.sorted() {
            guard let record = controller?.devices.devices.first(where: { $0.id == device }), let registration = record.push else {
                unacknowledged.remove(device)
                continue
            }
            _ = await put(device, registration, secretHash: record.secretHash, app: record.app)
        }
    }

    func relayMayBeBack() {
        guard !unacknowledged.isEmpty else { return }
        retrying?.cancel()
        retrying = nil
        attempts = 0
        Task { [weak self] in await self?.retryUnacknowledged() }
    }

    /// Unpaired: the relay forgets the device, now or once it answers. Until then it would go on telling that phone when
    /// this Mac goes quiet.
    func forget(_ device: String) {
        activities.forget(device)
        unacknowledged.remove(device)
        guard let controller, deleteDevice != nil || controller.relayURL != nil else { return }
        controller.prefs.forgetting.insert(device)
        Task { await forgetUnpaired() }
    }

    /// Asked again every minute by the controller's sweeper, for a relay that didn't answer the first time.
    func forgetUnpaired() async {
        guard !forgetting, let controller, !controller.prefs.forgetting.isEmpty else { return }
        let send: (String) async throws -> Void
        if let deleteDevice { send = deleteDevice } else if let relay { send = { try await relay.delete($0) } } else { return }
        forgetting = true
        defer { forgetting = false }
        var unanswered: Set<String> = []
        while let device = controller.prefs.forgetting.subtracting(unanswered).min() {
            // Paired again meanwhile: the relay is to keep it.
            if !controller.devices.devices.contains(where: { $0.id == device }) {
                do { try await send(device) } catch {
                    failed(error, device: nil, doing: "unpair a device at the relay")
                    // Busy (429) or a clock it doesn't trust (401) is no answer either; only a refusal of the request itself is.
                    guard [400, 409].contains((error as? RelayClient.Failure)?.status) else { unanswered.insert(device); continue }
                }
            }
            controller.prefs.forgetting.remove(device)
        }
    }

    func deleteInstall() async {
        do {
            guard let relay else { throw RelayClient.Failure.unreachable }
            try await relay.deleteInstall()
            controller?.prefs.forgetting = []
        } catch {
            RemoteLog.shared("the relay didn't delete this install: \(error.localizedDescription)")
        }
        client = nil
        relayState = "unregistered"
    }

    var presence: () -> UserPresence = UserPresence.now
    var clock: () -> Date = Date.init
    var attentionState: ((SessionKey) -> (muted: Bool, coordinatorOwned: Bool))?
    private(set) var scheduler = PushScheduler()
    var held: [String: () -> Void] = [:]
    private var wake: Task<Void, Never>?

    func request(_ request: RemoteRequest) {
        if let sid = request.sessionID, let state = attentionState?(sid) {
            let decision = AttentionPolicy.evaluate(.init(
                status: .waiting, hasOpenRequest: true, muted: state.muted, coordinatorOwned: state.coordinatorOwned
            ))
            if !decision.deliverPush {
                skipped("request", request.id, decision.reason.rawValue)
                return
            }
        }
        let (category, first) = RemotePushPayload.request(request, mac: RemoteController.macID, now: 0)
        open.insert(request.id)
        held[request.id] = { [weak self] in
            guard let self else { return }
            let (category, payload) = RemotePushPayload.request(request, mac: RemoteController.macID, now: clock().timeIntervalSince1970)
            let wanted: (NotificationPrefs) -> Bool = switch payload.kind {
            case .question: \.questions
            case .plan: \.plans
            default: \.requests
            }
            var spec = PushSpec(payload: payload, category: category, collapse: Self.collapse(request.id), wanted: wanted,
                                level: category == .request || category == .requestDestructive ? "time-sensitive" : "active", timeSensitive: true)
            spec.alive = { [weak self] in self?.open.contains(request.id) == true }
            sendRequest(spec, id: request.id)
        }
        run(scheduler.add(request.id, .ask(destructive: category == .requestDestructive), now: clock(), presence: presence()))
        logHeld(request.id, kind: first.t)
    }

    func finished(_ finished: FinishedSession, ran: TimeInterval?) {
        if let state = attentionState?(finished.sessionID) {
            let decision = AttentionPolicy.evaluate(.init(
                status: .finished, settlesTurn: true, muted: state.muted, coordinatorOwned: state.coordinatorOwned
            ))
            if !decision.deliverPush {
                for queued in scheduler.ready where queued.sessionID == finished.sessionID {
                    scheduler.resolve(queued.turnID)
                }
                skipped("finished", finished.turnID, decision.reason.rawValue)
                return
            }
        }
        if (ran ?? .infinity) < PushScheduler.shortTurn { skipped("finished", finished.turnID, "short-turn") }
        run(scheduler.finished(finished, ran: ran, now: clock(), presence: presence()))
    }

    /// The relay's only removal is its "Answered" push, so Ready shrinks in place while turns are left.
    func finishedResolved(_ turnID: String, reason: Island.ReadyReason = .replied) {
        let shown = scheduler.ready.contains { $0.turnID == turnID }
        let silently = reason == .expired || reason == .released
        resolve(turnID)
        clear(Self.collapse(turnID), silently: silently)
        guard shown else { return }
        let left = scheduler.ready
        guard !left.isEmpty else { return clear(Self.readyCollapse, silently: silently) }
        let showing = Set(dismissals.showing(Self.readyCollapse))
        guard !showing.isEmpty else { return }
        var spec = PushSpec(payload: RemotePushPayload.ready(left, mac: RemoteController.macID, now: clock().timeIntervalSince1970, quiet: true, faceID: needsFaceID),
                            category: .finished, collapse: Self.readyCollapse, wanted: \.finished, level: "passive", sound: false)
        spec.only = { showing.contains($0.id) }
        spec.reason = "ready-shrank"
        send(spec)
    }

    private func ready(_ turns: [FinishedSession], quiet: Bool) {
        guard !turns.isEmpty else { return }
        let now = clock().timeIntervalSince1970
        var group = PushSpec(payload: RemotePushPayload.ready(turns, mac: RemoteController.macID, now: now, quiet: quiet, faceID: needsFaceID),
                             category: .finished, collapse: Self.readyCollapse, wanted: \.finished, level: "active", sound: !quiet)
        group.only = Self.groupsReady
        let grouped = send(group).sent
        dismissals.sent(Self.readyCollapse, to: grouped)
        var newest = Dictionary(grouped.map { ($0, Self.readyCollapse) }, uniquingKeysWith: { a, _ in a })
        var sounded = quiet
        for turn in turns.reversed() where !perTurnSent.contains(turn.turnID) {
            perTurnSent.insert(turn.turnID)
            let payload = RemotePushPayload.finished(turn, mac: RemoteController.macID, now: now, quiet: sounded, faceID: needsFaceID(turn.sessionID))
            var each = PushSpec(payload: payload, category: .finished, collapse: Self.collapse(turn.turnID), wanted: \.finished, level: "active", sound: !sounded)
            each.only = { !Self.groupsReady($0) }
            let sent = send(each).sent
            dismissals.sent(each.collapse, to: sent)
            if turn.turnID == turns.first?.turnID { for device in sent { newest[device] = each.collapse } }
            sounded = true
        }
        perTurnSent.formIntersection(turns.map(\.turnID))
        if let turn = turns.first { activitiesFinished(turn.sessionID, notified: newest) }
    }

    private func needsFaceID(_ session: SessionKey) -> Bool {
        guard let store = controller?.store, let mode = SessionCommands(store: store).permissionMode(session) else { return false }
        return ConfirmPolicy.session(mode: mode) == .biometric
    }

    private var perTurnSent: Set<String> = []

    /// Per Mac, so two Macs' Ready notifications on one phone don't replace each other.
    static var readyCollapse: String { opaque("ready-" + RemoteController.macID) }

    nonisolated static func groupsReady(_ device: RemoteDevice) -> Bool { device.readyGroups == true }

    func health(_ session: RemoteSession, _ flag: SessionFlag) {
        guard Self.notifies(flag) else { return healthEnded(session.id) }
        if let last = healthSent[session.id], clock().timeIntervalSince(last) < 3600 {
            return skipped("health", Self.opaque("health-" + session.id), "already-warned-within-an-hour")
        }
        let id = Self.healthID(session.id)
        held[id] = { [weak self] in
            guard let self else { return }
            let now = clock()
            healthSent[session.id] = now
            let payload = RemotePushPayload.health(session, flag: flag, mac: RemoteController.macID, now: now.timeIntervalSince1970)
            send(PushSpec(payload: payload, category: .health, collapse: Self.opaque("health-" + session.id), wanted: \.health, level: "passive"))
        }
        run(scheduler.add(id, .health, now: clock(), presence: presence()))
        logHeld(id, kind: "health", collapse: Self.opaque("health-" + session.id))
    }

    func healthEnded(_ session: SessionKey) { resolve(Self.healthID(session)) }

    private static func healthID(_ session: SessionKey) -> String { "health:" + session }

    func resolve(_ id: String) {
        if held[id] != nil { skipped("held", Self.collapse(id), "settled-before-sent") }
        scheduler.resolve(id)
        held[id] = nil
        open.remove(id)
        watched[id] = nil
        schedule()
    }

    private func run(_ actions: [PushScheduler.Action]) {
        for action in actions {
            switch action {
            case .send(let id): held.removeValue(forKey: id)?()
            case .ready(let turns, let quiet): ready(turns, quiet: quiet)
            }
        }
        schedule()
    }

    private func schedule() {
        wake?.cancel()
        wake = nil
        guard let delay = scheduler.nextCheck(now: clock(), presence: presence()) else { return }
        wake = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            wake = nil
            tick()
        }
    }

    func tick() { run(scheduler.tick(now: clock(), presence: presence())) }

    func stopScheduling() {
        retrying?.cancel()
        retrying = nil
        attempts = 0
        unacknowledged = []
        wake?.cancel()
        wake = nil
        held = [:]
        scheduler = PushScheduler()
        perTurnSent = []
        endActivities()
        open = []
        watched = [:]
        watchTimer?.cancel()
        watchTimer = nil
    }

    nonisolated static func notifies(_ flag: SessionFlag) -> Bool { flag.kind != .bloated }

    func queuedDropped(session: SessionKey, title: String?, text: String) {
        let payload = RemotePushPayload.queuedDropped(session: session, title: title, text: text, mac: RemoteController.macID, now: Date().timeIntervalSince1970)
        send(PushSpec(payload: payload, category: .health, collapse: Self.opaque("dropped-" + session), wanted: \.health, level: "active"))
    }

    /// A new reading of a window that stood at `before`. Only the account in use is worth a notification.
    func limitRead(_ account: RemoteAccount, _ window: UsageWindow, before: Double) {
        if window.percent < before { limitFell(account, window) }
        guard account.active else { return }
        for threshold in Self.limitThresholds where window.percent >= Double(threshold) && before < Double(threshold) {
            limit(account, window, threshold: threshold)
        }
    }

    func limit(_ account: RemoteAccount, _ window: UsageWindow, threshold: Int) {
        guard limitSent.insert(Self.limitKey(account, window, threshold)).inserted else {
            return skipped("limit", Self.opaque("limit-" + account.id + "-" + window.id), "already-sent-for-this-threshold")
        }
        holdLimit(account, window)
    }

    /// A window reads lower than before: reset early, or its last reading was wrong. A notification still held says
    /// what is true now or isn't sent, and passing the threshold again is news again.
    private func limitFell(_ account: RemoteAccount, _ window: UsageWindow) {
        for threshold in Self.limitThresholds where window.percent < Double(threshold) {
            limitSent.remove(Self.limitKey(account, window, threshold))
        }
        let id = "limit:" + Self.opaque("limit-" + account.id + "-" + window.id)
        guard held[id] != nil else { return }
        if window.percent < Double(Self.limitThresholds[0]) { resolve(id) } else { holdLimit(account, window) }
    }

    private nonisolated static let limitThresholds = [90, 100]

    private static func limitKey(_ account: RemoteAccount, _ window: UsageWindow, _ threshold: Int) -> String {
        "\(account.id)|\(window.id)|\(threshold)|\(Int(window.resetsAt ?? 0))"
    }

    private func holdLimit(_ account: RemoteAccount, _ window: UsageWindow) {
        let collapse = Self.opaque("limit-" + account.id + "-" + window.id)
        notice("limit:" + collapse) { [weak self] in
            guard let self else { return }
            let payload = RemotePushPayload.limit(account, window: window, mac: RemoteController.macID, now: clock().timeIntervalSince1970)
            send(PushSpec(payload: payload, category: .limit, collapse: collapse, wanted: \.limits, level: "active"))
        }
    }

    /// Autopilot moved sessions or ran out of accounts. Only phones that said they can show one get it: an older phone's
    /// Service Extension has no words for this kind, and the relay would still wake it. Held while someone is at the Mac;
    /// the latest replaces one still held, as it would the notification.
    func rotation(title: String, body: String?, account: String?, resetsAt: Timestamp?, blocks: Bool) {
        notice("rotation") { [weak self] in
            guard let self else { return }
            let payload = RemotePushPayload.rotation(title: title, body: body, account: account, resetsAt: resetsAt, mac: RemoteController.macID,
                                                     now: clock().timeIntervalSince1970)
            var spec = PushSpec(payload: payload, category: .rotation, collapse: "rotation", wanted: { $0.rotation == true }, level: Self.rotationLevel(blocks: blocks))
            spec.only = Self.showsRotation
            send(spec)
        }
    }

    private func notice(_ id: String, _ send: @escaping () -> Void) {
        held[id] = send
        run(scheduler.add(id, .notice, now: clock(), presence: presence()))
        logHeld(id, kind: id.hasPrefix("limit:") ? "limit" : id, collapse: id.hasPrefix("limit:") ? String(id.dropFirst(6)) : id)
    }

    nonisolated static func rotationLevel(blocks: Bool) -> String { blocks ? "active" : "passive" }

    nonisolated static func showsRotation(_ device: RemoteDevice) -> Bool { device.rotationPushes == true }

    private var healthSent: [SessionKey: Date] = [:]
    private var limitSent: Set<String> = []

    var dismissals = PushDismissals()

    /// One send names at most the relay's limit of devices; more go in further sends rather than fail together.
    nonisolated static func batches(_ devices: [String]) -> [[String]] {
        stride(from: 0, to: devices.count, by: RelayClient.maxDevices).map { Array(devices[$0..<min($0 + RelayClient.maxDevices, devices.count)]) }
    }

    func test(_ device: String) async -> DiagnosticPush {
        let id = "diag-" + UUID().uuidString.prefix(8).lowercased()
        guard let relay, let record = controller?.devices.devices.first(where: { $0.id == device }), record.push != nil,
              let key = Self.key(record) else { return DiagnosticPush(id: id, relay: .unreachable) }
        let payload = RemotePushPayload.test(mac: RemoteController.macID, name: controller?.mac.name ?? "your Mac", now: Date().timeIntervalSince1970)
        guard let sealed = try? PushEnvelope.seal(RemotePushPayload.encoded(payload), with: key, category: .test, collapseID: id, deviceID: device) else {
            return DiagnosticPush(id: id, relay: .rejected)
        }
        diagnostics[id] = (device, Date(), nil)
        let body = RelayClient.Send(devices: [device], kind: "alert", category: PushCategory.test.rawValue, collapseId: id, priority: 10,
                                    expiresIn: 300, sound: false, level: "passive", sealed: [device: sealed])
        do {
            let result = try await relay.send(body).first?.result ?? "rejected"
            relayState = "ok"
            note(device, result)
            return DiagnosticPush(id: id, relay: DiagnosticPush.Relay(rawValue: result))
        } catch {
            failed(error, device: device, doing: "send a test notification")
            return DiagnosticPush(id: id, relay: .unreachable)
        }
    }

    func received(_ id: String, from device: String) -> Bool {
        guard diagnostics[id]?.device == device else { return false }
        diagnostics[id]?.received = Date()
        return true
    }

    private var activities = LiveActivities()
    private var ticker: Task<Void, Never>?
    /// Per phone, the FINISHED notification the card that first shows that turn done goes after, so its words are there.
    var finishedCollapse: [String: (session: SessionKey, collapse: String)] = [:]
    /// The relay's `sidea-features` as last heard this run, word for word; nil until it has answered.
    var relayFeatures: String?
    /// What `sidea-features` said when the relay refused the focus: none goes again until it says something else.
    var focusRefused: String?
    var relayAsked: Date?
    var askingFeatures = false
    /// Cards went, or waited, while the relay's answer was awaited: the answer brings them all up to date.
    var awaitingFeatures = false
    /// Per phone, the activity sends made, so a card that waited behind a notification never replaces a newer one.
    var activitySends: [String: Int] = [:]
    #if DEBUG
    var activityTransmit: ((RelayClient.Activity) async throws -> [RelayClient.Result])?
    var featuresProbe: (() async -> String?)?
    #endif

    func activity(_ state: ActivityContentState, focus: ActivityFocusPicker.Focus? = nil) {
        perform(activities.changed(state, focus: focus, devices: activityDevicesNow(for: state, after: activities.state), now: Date().timeIntervalSince1970))
        if !activities.active { ticker?.cancel(); ticker = nil } else if ticker == nil {
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(60))
                    guard let self else { return }
                    refreshActivities()
                }
            }
        }
    }

    func refreshActivities() { activity(activities.state, focus: activities.focus) }

    func relayAnswered() { relayState = "ok" }

    /// The newest turn's FINISHED went to `notified` (phone → collapse id): that notification is the turn's one alert, and
    /// their card shows the turn done quietly, after it. A phone that draws the focus but has Finished notifications off was
    /// sent nothing, so its card alerts instead, silently: there the activity is where the turn's end shows.
    private func activitiesFinished(_ session: SessionKey, notified: [String: String]) {
        for (device, collapse) in notified { finishedCollapse[device] = (session, collapse) }
        let records = controller?.devices.devices ?? []
        let alerting = activityDevices().filter { device in
            notified[device.id] == nil && records.first { $0.id == device.id }?.push?.prefs.finished == false
        }
        perform(activities.finished(session, alerting: alerting, now: Date().timeIntervalSince1970))
    }

    private func endActivities() {
        ticker?.cancel()
        ticker = nil
        let devices = (controller?.devices.devices ?? []).map { LiveActivities.Device(id: $0.id, wanted: false, canStart: false) }
        perform(activities.changed(activities.state, focus: activities.focus, devices: devices, now: Date().timeIntervalSince1970))
        activities = LiveActivities()
        finishedCollapse = [:]
        awaitingFeatures = false
    }

    #if DEBUG
    var acting: (([LiveActivities.Action]) -> Void)?
    var ticking: Bool { ticker != nil }
    #endif

    private func perform(_ actions: [LiveActivities.Action]) {
        #if DEBUG
        if !actions.isEmpty { acting?(actions) }
        #endif
        guard canSendActivities else { return }
        let devices = Dictionary(activityDevices().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func shown(_ device: String) -> LiveActivities.Shown {
            activities.view(for: devices[device] ?? LiveActivities.Device(id: device, wanted: false, canStart: false))
        }
        for action in actions {
            switch action {
            case .start(let device): activitySend(device, "start", id: nil, shown: shown(device), priority: 10)
            case .update(let device, let id, let priority, let alert): activitySend(device, "update", id: id, shown: shown(device), priority: priority, alert: alert)
            case .end(let device, let id): activitySend(device, "end", id: id, shown: shown(device), dismissal: Date().timeIntervalSince1970)
            }
        }
    }

    func targets(_ include: (RemoteDevice) -> Bool) -> [RemoteDevice] {
        (controller?.devices.devices ?? []).filter { $0.pushKey != nil && include($0) }
    }

    func note(_ device: String, _ result: String) {
        guard let controller, controller.devices.devices.first(where: { $0.id == device })?.pushResult != result else { return }
        do { try controller.devices.update(device) { $0.pushResult = result } } catch {
            RemoteLog.shared("couldn't save device \(device.prefix(6))'s push result: \(error.localizedDescription)")
        }
    }

    @discardableResult
    func failed(_ error: Error, device: String?, doing: String) -> Bool {
        let failure = error as? RelayClient.Failure
        let transient = failure == nil || failure == .unreachable || (failure?.status ?? 0) >= 500
        if transient { relayState = "unreachable" }
        log.error("couldn't \(doing, privacy: .public): \(error.localizedDescription, privacy: .public)")
        if let device, let failure, failure.status == 409 || failure.status == 400 { note(device, "rejected") }
        return transient
    }

    nonisolated static func key(_ device: RemoteDevice) -> PushKey? {
        guard let key = device.pushKey, let id = device.pushKeyID else { return nil }
        return PushKey(key: SymmetricKey(data: key), keyID: id)
    }

    /// The relay's collapse ids are up to 64 characters of [A-Za-z0-9_-].
    /// A collapse id for something the relay shouldn't learn the name of: a session's or an account's id.
    nonisolated static func opaque(_ id: String) -> String { Data(SHA256.hash(data: Data(id.utf8)).prefix(24)).base64URL }

    nonisolated static func collapse(_ id: String) -> String {
        let clean = String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "-" || $0 == "_" })
        return clean.isEmpty || clean.count > 64 ? Data(SHA256.hash(data: Data(id.utf8)).prefix(24)).base64URL : clean
    }

    /// A version string the relay accepts: up to 32 of [0-9A-Za-z.+() -].
    nonisolated static func version(_ app: String) -> String {
        let clean = String(app.filter { $0.isASCII && ($0.isLetter || $0.isNumber || ".+() -".contains($0)) }.prefix(32))
        return clean.isEmpty ? "0" : clean
    }
}

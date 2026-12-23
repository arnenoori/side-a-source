import ActivityKit
import CryptoKit
import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UIKit
import UserNotifications

@MainActor
final class PushRegistrar {
    nonisolated deinit {}

    static let shared = PushRegistrar()

    private let defaults: UserDefaults
    private let prefsDefaults: UserDefaults
    /// Hands the token to every paired Mac's relay; false when one couldn't be reached.
    private let reportToRelay: (String) async -> Bool
    private let retryWait: Duration

    init(defaults: UserDefaults = SharedStorage.defaults, prefsDefaults: UserDefaults = .standard, retryWait: Duration = .seconds(5),
         reportToRelay: @escaping (String) async -> Bool = { token in
             await RelayDevice.report(token: token, bundleID: PushRegistrar.bundleID, environment: PushRegistrar.environment)
         }) {
        self.defaults = defaults; self.prefsDefaults = prefsDefaults; self.retryWait = retryWait; self.reportToRelay = reportToRelay
    }
    private static let tokenKey = "push.apnsToken"
    private static let relayOwedKey = "push.relayOwed"
    private static let quietOwedKey = "push.quietOwed"
    private static let quietMigratedKey = "push.quietDefaultOffMigrated"

    var apnsToken: String? { defaults.string(forKey: Self.tokenKey) }

    var observers: [String: () -> Void] = [:]

    private func onChange() { for observer in observers.values { observer() } }

    private(set) var pushToStartToken: String?
    private(set) var activityTokens: [String: String] = [:]
    private var activityMacs: [String: String] = [:]
    private var watching = false
    private var retrying: Task<Void, Never>?
    private var quietSync: Task<Void, Never>?
    private var quietSyncGeneration: UInt64 = 0
    private var quietRescan = false
    private var quietBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// At launch: once notifications are allowed, iOS needs asking every launch to hand back the token.
    func registerIfAllowed() async {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        RemoteLog.log(.push, "notifications \(status.rawValue)")
        guard [.authorized, .provisional, .ephemeral].contains(status) else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func received(_ token: Data) {
        let hex = Self.hex(token)
        if hex != apnsToken {
            defaults.set(hex, forKey: Self.tokenKey)
            defaults.set(true, forKey: Self.relayOwedKey)
            onChange()
        }
        reportOwed()
    }

    func reportOwed() {
        migrateQuietDefaultIfNeeded()
        reportQuietOwed()
        guard defaults.bool(forKey: Self.relayOwedKey), apnsToken != nil else { return }
        retrying?.cancel()
        retrying = Task {
            var wait = retryWait
            while defaults.bool(forKey: Self.relayOwedKey), !Task.isCancelled, let token = apnsToken {
                if await reportToRelay(token) {
                    // A newer token may have arrived meanwhile and owes its own report.
                    if token == apnsToken { defaults.set(false, forKey: Self.relayOwedKey) }
                    await reportActivities()
                    continue
                }
                try? await Task.sleep(for: wait)
                wait = min(wait * 2, .seconds(300))
            }
        }
    }

    /// Marks a computer's `macQuiet` preference as needing a direct relay sync and sends it right away under a
    /// background task so toggling off and immediately locking the phone still silences the relay.
    func noteQuietChanged(macID: String) {
        var owed = Set(defaults.stringArray(forKey: Self.quietOwedKey) ?? [])
        owed.insert(macID)
        defaults.set(Array(owed), forKey: Self.quietOwedKey)
        reportQuietOwed()
    }

    func forgetQuietOwed(macID: String) {
        var owed = Set(defaults.stringArray(forKey: Self.quietOwedKey) ?? [])
        guard owed.remove(macID) != nil else { return }
        defaults.set(Array(owed), forKey: Self.quietOwedKey)
    }

    /// One-time migration for upgrades from when `macQuiet` defaulted on: any paired computer whose resolved switch is
    /// now off gets reconciled with the relay directly even if that computer is currently offline.
    func migrateQuietDefaultIfNeeded() {
        guard !defaults.bool(forKey: Self.quietMigratedKey) else { return }
        guard case .loaded(let macs) = PairedMac.allResult() else { return }
        defaults.set(true, forKey: Self.quietMigratedKey)
        let off = macs.map(\.endpoint.macID).filter { !NotificationPrefs.Key.macQuiet.value(mac: $0, in: prefsDefaults) }
        guard !off.isEmpty else { return }
        let owed = Set(defaults.stringArray(forKey: Self.quietOwedKey) ?? []).union(off)
        defaults.set(Array(owed), forKey: Self.quietOwedKey)
    }

    private func endQuietBackgroundTask() {
        guard quietBackgroundTask != .invalid else { return }
        let id = quietBackgroundTask
        quietBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    func reportQuietOwed() {
        let initial = Set(defaults.stringArray(forKey: Self.quietOwedKey) ?? [])
        guard !initial.isEmpty else { return }
        // Coalesce onto an active sync instead of cancelling another Mac's live relay request.
        if let active = quietSync, !active.isCancelled {
            quietRescan = true
            return
        }
        quietSyncGeneration &+= 1
        let gen = quietSyncGeneration
        quietRescan = false
        quietBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "ReportQuietPref") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.quietSyncGeneration == gen else { return }
                self.quietSyncGeneration &+= 1
                self.quietSync?.cancel()
                self.quietSync = nil
                self.endQuietBackgroundTask()
            }
        }
        quietSync = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.quietSyncGeneration == gen {
                    let restart = self.quietRescan
                    self.quietSync = nil
                    self.quietRescan = false
                    self.endQuietBackgroundTask()
                    if restart { self.reportQuietOwed() }
                }
            }
            var attempted = Set<String>()
            while !Task.isCancelled {
                if self.quietRescan {
                    self.quietRescan = false
                    attempted.removeAll()
                }
                let owed = Set(self.defaults.stringArray(forKey: Self.quietOwedKey) ?? []).subtracting(attempted)
                guard !owed.isEmpty else { break }
                guard case .loaded(let macs) = PairedMac.allResult() else { break }
                let byID = Dictionary(uniqueKeysWithValues: macs.map { ($0.endpoint.macID, $0) })
                for macID in owed {
                    guard !Task.isCancelled else { return }
                    attempted.insert(macID)
                    guard let mac = byID[macID], mac.relayInstallID != nil, mac.relayURL != nil else {
                        self.forgetQuietOwed(macID: macID)
                        continue
                    }
                    let wanted = NotificationPrefs.Key.macQuiet.value(mac: macID, in: self.prefsDefaults)
                    if await RelayDevice.reportQuiet(wanted, mac: mac),
                       NotificationPrefs.Key.macQuiet.value(mac: macID, in: self.prefsDefaults) == wanted {
                        self.forgetQuietOwed(macID: macID)
                    }
                }
            }
        }
    }

    func registration(for macID: String) -> PushRegistration? {
        guard let apnsToken else { return nil }
        return PushRegistration(apnsToken: apnsToken, bundleID: Self.bundleID,
                                apnsEnvironment: Self.environment, pushToStartToken: pushToStartToken,
                                activityTokens: activityTokens, prefs: .stored(for: macID))
    }

    static var environment: PushRegistration.Environment {
        (Bundle.main.object(forInfoDictionaryKey: "SideAAPNsEnvironment") as? String).map(PushRegistration.Environment.init) ?? .production
    }

    func watchActivities() {
        guard !watching else { return }
        watching = true
        Task {
            for await token in Activity<MacActivityAttributes>.pushToStartTokenUpdates {
                let hex = Self.hex(token)
                guard hex != pushToStartToken else { continue }
                pushToStartToken = hex
                onChange()
            }
        }
        endActivitiesIfOff()
        for activity in Activity<MacActivityAttributes>.activities { watch(activity) }
        Task {
            for await activity in Activity<MacActivityAttributes>.activityUpdates { watch(activity) }
        }
    }

    private func watch(_ activity: Activity<MacActivityAttributes>) {
        let macID = activity.attributes.macID
        if case .loaded(let macs) = PairedMac.allResult(), Self.ends(activity: macID, macs: macs) { return endActivitiesIfOff() }
        activityMacs[activity.id] = macID
        Task {
            for await token in activity.pushTokenUpdates {
                let hex = Self.hex(token)
                guard activityTokens[activity.id] != hex else { continue }
                activityTokens[activity.id] = hex
                onChange()
                await RelayDevice.putActivity(activity.id, token: hex, macID: macID, bundleID: Self.bundleID, environment: Self.environment)
            }
        }
        Task {
            for await state in activity.activityStateUpdates where state == .ended || state == .dismissed {
                activityMacs[activity.id] = nil
                await RelayDevice.deleteActivity(activity.id, macID: macID)
                if activityTokens.removeValue(forKey: activity.id) != nil { onChange() }
            }
        }
    }

    func endActivitiesIfOff() {
        guard case .loaded(let macs) = PairedMac.allResult() else { return }
        // The words go with the card: the store keeps a folder only for a Mac whose Live Activity is on.
        ActivityFocusCache.keep(macs: Set(macs.map(\.endpoint.macID).filter(ActivityFocusPublisher.liveActivityOn)))
        Task {
            for activity in Activity<MacActivityAttributes>.activities {
                let macID = activity.attributes.macID
                guard Self.ends(activity: macID, macs: macs) else { continue }
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        onChange()
    }

    /// A card ends when its Mac's switch is off or its Mac is no longer paired. Its attributes name the Mac by a hash of
    /// the relay install (`RelayDevice.activityMacID`), and the switch is under the Mac's own id.
    static func ends(activity macID: String, macs: [PairedMac], defaults: UserDefaults = .standard) -> Bool {
        guard macID != NotificationAnswer.demoMac else { return false }
        guard let mac = RelayDevice.mac(activity: macID, in: macs) else { return true }
        return !NotificationPrefs.stored(for: mac.endpoint.macID, in: defaults).liveActivity
    }

    /// The relay drops these with a new device token and refuses them until the device is proven, so this runs after both.
    func reportActivities() async {
        for (id, token) in activityTokens {
            guard let macID = activityMacs[id] else { continue }
            await RelayDevice.putActivity(id, token: token, macID: macID, bundleID: Self.bundleID, environment: Self.environment)
        }
    }

    private static var bundleID: String { Bundle.main.bundleIdentifier ?? PushRegistration.defaultBundleID }

    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    func report(to client: RemoteClient) async {
        guard let registration = registration(for: client.endpoint.macID) else {
            RemoteLog.log(.push, "registration skipped: no APNs token")
            return
        }
        do {
            try await client.registerPush(registration)
            RemoteLog.log(.push, "registered with \(client.endpoint.name): \(registration.activityTokens.count) activities, push-to-start \(registration.pushToStartToken == nil ? "no" : "yes")")
            await reportActivities()
        } catch {
            RemoteLog.error(.push, "registration failed: \(KitLog.describe(error))")
        }
    }
}

extension NotificationPrefs {
    enum Key: String, CaseIterable {
        case requests = "notify.requests", questions = "notify.questions", plans = "notify.plans", finished = "notify.finished"
        case limits = "notify.limits", health = "notify.health", rotation = "notify.rotation", macQuiet = "notify.macQuiet"
        case timeSensitive = "notify.timeSensitive", quietWhileWatching = "notify.quietWhileWatching"
        case liveActivity = "activity.enabled"

        var fallback: Bool { self != .rotation && self != .macQuiet }
        func key(mac: String) -> String { "\(rawValue).\(mac)" }
        func value(mac: String, in defaults: UserDefaults = .standard) -> Bool {
            defaults.object(forKey: key(mac: mac)) as? Bool ?? defaults.object(forKey: rawValue) as? Bool ?? fallback
        }
    }

    static func stored(for macID: String, in defaults: UserDefaults = .standard) -> NotificationPrefs {
        func flag(_ key: Key) -> Bool { key.value(mac: macID, in: defaults) }
        return NotificationPrefs(requests: flag(.requests), questions: flag(.questions), plans: flag(.plans), finished: flag(.finished),
                                 limits: flag(.limits), timeSensitiveRequests: flag(.timeSensitive), liveActivity: flag(.liveActivity),
                                 suppressWhileWatching: flag(.quietWhileWatching), health: flag(.health), macQuiet: flag(.macQuiet),
                                 rotation: flag(.rotation))
    }

    static func forget(macID: String, in defaults: UserDefaults = .standard) {
        for key in Key.allCases { defaults.removeObject(forKey: key.key(mac: macID)) }
    }
}

enum RelayDevice {
    static func answer(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard let verify = userInfo["verify"] as? [String: Any], let install = verify["install"] as? String,
              let device = verify["device"] as? String, let challenge = verify["challenge"] as? String,
              let mac = PairedMac.all().first(where: { $0.relayInstallID == install && $0.deviceID == device }),
              var request = request("POST", "device/verify", mac: mac) else { return false }
        request.httpBody = try? JSONEncoder().encode(["challenge": challenge])
        guard let (_, response) = try? await URLSession.shared.data(for: request) else {
            RemoteLog.error(.push, "relay verify failed to send")
            return false
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        RemoteLog.log(.push, "relay verify → \(status)")
        return (200..<300).contains(status)
    }

    typealias Send = @Sendable (URLRequest) async throws -> Int

    static let deliver: Send = { request in
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    /// `PUT /v1/device/tokens` to each paired Mac's relay. False when one couldn't be reached, so it's owed for next launch;
    /// a relay that answers has had its say, even if that's a refusal the Mac's own registration will settle.
    static func report(token: String, bundleID: String, environment: PushRegistration.Environment, macs: [PairedMac]? = nil,
                       send: Send = deliver) async -> Bool {
        let targets: [PairedMac]
        if let macs {
            targets = macs
        } else {
            guard case .loaded(let loaded) = PairedMac.allResult() else { return false }
            targets = loaded
        }
        var reached = true
        for mac in targets {
            guard var request = request("PUT", "device/tokens", mac: mac) else { continue }
            request.httpBody = try? JSONEncoder().encode(["apnsToken": token, "bundleID": bundleID, "apnsEnvironment": environment.rawValue])
            do {
                let status = try await send(request)
                RemoteLog.log(.push, "relay tokens for \(mac.endpoint.name) → \(status)")
            } catch {
                RemoteLog.error(.push, "relay tokens for \(mac.endpoint.name) failed: \(KitLog.describe(error))")
                reached = false
            }
        }
        return reached
    }

    /// Updates the relay's quiet-alert preference directly from the phone so toggling it off silences alerts even while
    /// the computer is offline.
    @discardableResult
    static func reportQuiet(_ notifyQuiet: Bool, mac: PairedMac, send: Send = deliver) async -> Bool {
        guard var request = request("PUT", "device/tokens", mac: mac) else { return false }
        request.httpBody = try? JSONEncoder().encode(["notifyQuiet": notifyQuiet])
        do {
            let status = try await send(request)
            RemoteLog.log(.push, "relay notifyQuiet=\(notifyQuiet) for \(mac.endpoint.name) → \(status)")
            return (200..<300).contains(status)
        } catch {
            RemoteLog.error(.push, "relay notifyQuiet for \(mac.endpoint.name) failed: \(KitLog.describe(error))")
            return false
        }
    }

    /// What a Live Activity's attributes call the Mac, which the relay derives from its install: no paired id says it.
    static func activityMacID(install: String) -> String {
        Data(SHA256.hash(data: Data("SideA macID v1\n\(install)".utf8)).prefix(12)).base64URL
    }

    static func mac(activity macID: String, in macs: [PairedMac]) -> PairedMac? {
        macs.first { $0.relayInstallID.map(activityMacID(install:)) == macID }
    }

    static func putActivity(_ id: String, token: String, macID: String, bundleID: String, environment: PushRegistration.Environment,
                            macs: [PairedMac] = PairedMac.all(), send: Send = deliver) async {
        guard let mac = mac(activity: macID, in: macs), var request = request("PUT", "device/activities/\(id)", mac: mac) else { return }
        request.httpBody = try? JSONEncoder().encode(["updateToken": token, "bundleID": bundleID, "apnsEnvironment": environment.rawValue])
        await activityCall(request, doing: "activity token", mac: mac, send: send)
    }

    static func deleteActivity(_ id: String, macID: String, macs: [PairedMac] = PairedMac.all(), send: Send = deliver) async {
        guard let mac = mac(activity: macID, in: macs), let request = request("DELETE", "device/activities/\(id)", mac: mac) else { return }
        await activityCall(request, doing: "activity end", mac: mac, send: send)
    }

    private static func activityCall(_ request: URLRequest, doing: String, mac: PairedMac, send: Send) async {
        do {
            RemoteLog.log(.push, "relay \(doing) for \(mac.endpoint.name) → \(try await send(request))")
        } catch {
            RemoteLog.error(.push, "relay \(doing) for \(mac.endpoint.name) failed: \(KitLog.describe(error))")
        }
    }

    private static func request(_ method: String, _ path: String, mac: PairedMac) -> URLRequest? {
        guard let install = mac.relayInstallID, let relay = mac.relayURL, let secret = SharedKeychain.shared.data("secret.\(mac.endpoint.macID)"),
              let url = URL(string: "\(relay)/v1/\(path)") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(mac.relayBearer(install: install, secret: secret), forHTTPHeaderField: "Authorization")
        return request
    }
}

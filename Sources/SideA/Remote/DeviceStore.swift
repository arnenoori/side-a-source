import Foundation
import Observation
import SideACore
import SideAProtocol

/// A paired iPhone. Only the token's hash is kept, never the token.
struct RemoteDevice: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var model: String
    var system: String
    var app: String
    var build: Int
    let hash: Data
    /// base64url SHA-256 of the phone's relay secret, registered with the relay; the secret stays on the phone.
    let secretHash: String
    var pushKey: Data?
    var pushKeyID: Data?
    /// The phone's Secure Enclave keys (X9.63): one behind Face ID, one usable only while unlocked. Nil for a pairing
    /// made before they existed, which may then do only what a locked phone may.
    var confirmKey: String?
    var unlockKey: String?
    var push: PushRegistration?
    var rotationPushes: Bool?
    var readyGroups: Bool?
    /// Its hello said `activity.focus`. Nil until it has said hello since the Mac knew to ask.
    var activityFocus: Bool?
    /// The relay's last word on this device: ok, gone, retry, rejected, unverified.
    var pushResult: String?
    let created: Double
    var lastSeen: Double?
    /// Set for another computer running Side A, which may send sessions here: its host id, or empty until it has said.
    var computer: String?
    /// What it was renamed to on this Mac. Nothing here changes what the phone calls itself.
    var givenName: String?
    /// Asked about once, when a newer one was paired, and kept.
    var keptWhenReplaced: Bool?

    var kind: DeviceModel.Kind { computer != nil ? .computer : DeviceModel(model).kind }
    var shownName: String { givenName ?? defaultName }
    /// Its name until it is renamed here.
    var defaultName: String { DeviceName.shown(own: name, model: model) }
    /// Its model where its name says something else. A computer has none to speak of.
    var modelIfNotItsName: String? {
        let model = DeviceModel(model).name
        return kind == .computer || model == shownName ? nil : model
    }
    /// Nil for one that has never connected.
    var lastSeenAgo: String? { lastSeen.map { Date(timeIntervalSince1970: $0).formatted(.relative(presentation: .named)) } }
}

extension DeviceInfo {
    var kind: DeviceModel.Kind { capabilities.contains(.computer) ? .computer : DeviceModel(model).kind }
}

extension DeviceModel.Kind {
    var symbol: String {
        switch self {
        case .phone: "iphone.gen3"
        case .tablet: "ipad.gen2"
        case .computer: "desktopcomputer"
        }
    }
}

/// The paired devices, kept in one Keychain item. If that item exists but can't be read, nothing is accepted and the
/// item is never replaced silently.
@MainActor @Observable
final class DeviceStore {
    private(set) var devices: [RemoteDevice] = []
    private(set) var unreadable: String?
    @ObservationIgnored private let keychain: RemoteKeychain
    @ObservationIgnored private var lastWrite = Date.distantPast
    @ObservationIgnored private var seenDirty = false
    @ObservationIgnored private let prefs: RemotePrefs

    init(keychain: RemoteKeychain, prefs: RemotePrefs) {
        self.keychain = keychain
        self.prefs = prefs
        load()
    }

    func load() {
        do {
            let saved = try keychain.readDevices().map { try JSONDecoder().decode([RemoteDevice].self, from: $0) } ?? []
            let removed = prefs.removed
            devices = saved.filter { !removed.contains($0.id) }
            unreadable = nil
        } catch {
            devices = []
            unreadable = "Side A can't read its list of paired phones."
        }
    }

    var confirmKeys: [String: ConfirmGate.Keys] {
        Dictionary(devices.map { ($0.id, ConfirmGate.Keys(confirm: $0.confirmKey, unlock: $0.unlockKey)) }, uniquingKeysWith: { a, _ in a })
    }

    /// What Settings › iPhone lists; Settings › Computers has the rest.
    var phones: [RemoteDevice] { devices.filter { $0.computer == nil } }

    /// The phone the newest one seems to stand in for: of the same kind, not seen for a week and never asked about. Of
    /// several, the one used last.
    func outlived(now: Date = Date()) -> RemoteDevice? {
        guard let newest = phones.max(by: { $0.created < $1.created }) else { return nil }
        let seen = { (device: RemoteDevice) in device.lastSeen ?? device.created }
        return phones.filter { $0.id != newest.id && $0.kind == newest.kind && $0.keptWhenReplaced != true && now.timeIntervalSince1970 - seen($0) >= Self.unusedFor }
            .max { seen($0) < seen($1) }
    }

    static let unusedFor: TimeInterval = 7 * 86_400

    func name(_ id: String) -> String? { devices.first { $0.id == id }?.shownName }

    /// Nothing visible in `name`, or the name it has anyway, and it goes by its own again.
    /// True when that changed anything.
    func rename(_ id: String, to name: String) throws -> Bool {
        let name = DeviceName.cleaned(name)
        guard let device = devices.first(where: { $0.id == id }) else { return false }
        let given = name.isEmpty || name == device.defaultName ? nil : name
        return try given != device.givenName && update(id) { $0.givenName = given }
    }

    var hashes: [(id: String, hash: Data)]? { unreadable == nil ? devices.map { ($0.id, $0.hash) } : nil }

    /// The same phone paired again keeps the name it was given here.
    func add(_ device: RemoteDevice, replacing old: String?) throws {
        var next = devices.filter { $0.id != device.id && $0.id != old }
        next.append(device)
        next[next.count - 1].givenName = device.givenName ?? devices.first { $0.id == device.id || $0.id == old }?.givenName
        try save(next)
    }

    /// Gone even when the Keychain won't save the list, or couldn't read it: noted outside the Keychain until it does, so
    /// a removed device doesn't get in again after a restart either.
    func remove(_ id: String) {
        do { try save(devices.filter { $0.id != id }) } catch {
            devices.removeAll { $0.id == id }
            prefs.removed.insert(id)
            RemoteLog.shared("couldn't save that device \(id.prefix(6)) was removed: \(error.localizedDescription)")
        }
    }

    func saveRemovals() {
        if !prefs.removed.isEmpty { flush() }
    }

    @discardableResult
    func update(_ id: String, _ change: (inout RemoteDevice) -> Void) throws -> Bool {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return false }
        var next = devices
        change(&next[index])
        try save(next)
        return true
    }

    /// Refused, the list stays unreadable, so nobody gets in and starting over is still offered.
    func reset() throws {
        let was = unreadable
        keychain.deleteDevices()
        unreadable = nil
        do { try save([]) } catch {
            unreadable = was
            throw error
        }
    }

    /// Kept in memory; written at most every ten minutes, and by `flush` on quit. The first time is written at once: it is
    /// what keeps a new pairing from being swept as an orphan after a relaunch.
    func seen(_ id: String) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        let first = devices[index].lastSeen == nil
        devices[index].lastSeen = Date().timeIntervalSince1970
        seenDirty = true
        if first || -lastWrite.timeIntervalSinceNow > 600 { flush() }
    }

    static let claimTime: TimeInterval = 600

    func orphans(now: Date = Date()) -> [RemoteDevice] {
        devices.filter { $0.lastSeen == nil && now.timeIntervalSince1970 - $0.created > Self.claimTime }
    }

    func flush() {
        guard seenDirty || !prefs.removed.isEmpty, unreadable == nil else { return }
        do { try save(devices) } catch { RemoteLog.shared("couldn't save the paired devices: \(error.localizedDescription)") }
    }

    private func save(_ next: [RemoteDevice]) throws {
        guard unreadable == nil else { throw RemoteKeychain.Failure(status: errSecInteractionNotAllowed, what: unreadable!) }
        try keychain.writeDevices(try JSONEncoder().encode(next))
        devices = next
        lastWrite = Date()
        seenDirty = false
        if !prefs.removed.isEmpty { prefs.removed = [] }
    }
}

extension RemoteController {
    /// False when the name couldn't be saved.
    @discardableResult
    func rename(_ id: String, to name: String) -> Bool {
        do {
            if try devices.rename(id, to: name) { resolve(.devices) }
            return true
        } catch {
            report(error.localizedDescription, from: .devices)
            return false
        }
    }

    func keep(_ id: String) {
        do { try devices.update(id) { $0.keptWhenReplaced = true }; resolve(.devices) } catch { report(error.localizedDescription, from: .devices) }
    }
}

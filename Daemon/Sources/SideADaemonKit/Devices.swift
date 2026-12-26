import Foundation
import SideACore
import SideAProtocol

/// A paired iPhone. Only the token's hash is kept, never the token.
public struct PairedDevice: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var model: String
    public var system: String
    public var app: String
    public var build: Int
    public let hash: Data
    /// base64url SHA-256 of the phone's relay secret, registered with the relay; the secret stays on the phone.
    public let secretHash: String
    public var pushKey: Data?
    public var pushKeyID: Data?
    public var confirmKey: String?
    public var unlockKey: String?
    public var push: PushRegistration?
    public var capabilities: Set<Capability>?
    public let created: Double
    public var lastSeen: Double?
    /// The host id of the linked computer that comes in as this device (`POST /v1/computers`); nil for a phone.
    public var computer: String?
    /// What `sidead rename` called it on this computer. Nothing here changes what the phone calls itself.
    public var givenName: String?

    public var shownName: String { givenName ?? defaultName }
    var defaultName: String { DeviceName.shown(own: name, model: model) }

    /// Paired as another computer running Side A, not as a phone (`Capability.computer` in its `DeviceInfo`).
    public var isComputer: Bool { capabilities?.contains(.computer) == true || computer != nil }
}

/// The paired devices, kept in one 0600 file. A file that exists but can't be read leaves the list unavailable: nothing
/// is accepted and the file is never replaced, as with the Mac's Keychain item.
public actor DeviceRegistry {
    public private(set) var devices: [PairedDevice] = []
    public private(set) var unreadable: String?
    private let record: JSONRecord<[PairedDevice]>
    private var lastWrite = Date.distantPast
    private var dirty = false

    public init(store: any SecretStore) {
        record = JSONRecord(store: store, name: "devices.json")
        do { devices = try record.load(default: []) } catch { unreadable = "Paired devices couldn't be read (\(error)). Pair again." }
    }

    /// Nil while the list can't be read, so no token is accepted.
    public var hashes: [(id: String, hash: Data)]? { unreadable == nil ? devices.map { ($0.id, $0.hash) } : nil }

    public var confirmKeys: [String: ConfirmGate.Keys] {
        Dictionary(devices.map { ($0.id, ConfirmGate.Keys(confirm: $0.confirmKey, unlock: $0.unlockKey)) }, uniquingKeysWith: { first, _ in first })
    }

    /// The device a bearer token belongs to. Every hash is compared in full, so the time says nothing about which.
    public func device(token: String) -> PairedDevice? {
        guard token.hasPrefix(DeviceToken.prefix), token.count < 100, let hashes else { return nil }
        return DeviceToken.match(token, in: hashes.map(\.hash)).map { devices[$0] }
    }

    public func device(id: String) -> PairedDevice? { devices.first { $0.id == id } }

    enum Find { case one(PairedDevice), missing, several }

    /// The device whose id is `text` or starts with it, as `sidead devices` prints it.
    func find(_ text: String) -> Find {
        if let exact = device(id: text) { return .one(exact) }
        let found = text.isEmpty ? [] : devices.filter { $0.id.hasPrefix(text) }
        return found.count > 1 ? .several : found.first.map(Find.one) ?? .missing
    }

    /// Nothing visible in `name`, or the name it has anyway, and it goes by its own again. Its name afterwards.
    func rename(_ id: String, to name: String) throws -> String? {
        guard let device = device(id: id) else { return nil }
        let name = DeviceName.cleaned(name)
        try update(id) { $0.givenName = name.isEmpty || name == device.defaultName ? nil : name }
        return self.device(id: id)?.shownName
    }

    /// The same phone paired again keeps the name it was given here.
    public func add(_ device: PairedDevice, replacing old: String?) throws {
        var next = devices.filter { $0.id != device.id && $0.id != old }
        next.append(device)
        next[next.count - 1].givenName = device.givenName ?? devices.first { $0.id == device.id || $0.id == old }?.givenName
        try save(next)
    }

    /// Gone from the list in memory even when the file can't be written: a removed device never gets in again while this
    /// process runs. The file is tried again with the next write (`flush`); the error says it still lists the device.
    public func remove(_ id: String) throws {
        do { try save(devices.filter { $0.id != id }) } catch {
            devices.removeAll { $0.id == id }
            dirty = true
            throw error
        }
    }

    @discardableResult
    public func update(_ id: String, _ change: (inout PairedDevice) -> Void) throws -> Bool {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return false }
        var next = devices
        change(&next[index])
        try save(next)
        return true
    }

    /// Kept in memory, written at most every ten minutes (the first time at once: a new pairing is then not an orphan
    /// after a restart).
    public func seen(_ id: String, now: Date = Date()) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        let first = devices[index].lastSeen == nil
        devices[index].lastSeen = now.timeIntervalSince1970
        dirty = true
        if first || now.timeIntervalSince(lastWrite) > 600 { flush(now: now) }
    }

    public func flush(now: Date = Date()) {
        guard dirty, unreadable == nil else { return }
        do { try save(devices, now: now) } catch { dirty = true }
    }

    private func save(_ next: [PairedDevice], now: Date = Date()) throws {
        guard unreadable == nil else { throw SecretStoreError.permissions("devices.json") }
        try record.save(next)
        devices = next
        lastWrite = now
        dirty = false
    }
}

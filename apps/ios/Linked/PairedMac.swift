import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared

struct PairedMac: Codable, Hashable {
    var endpoint: Endpoint
    var deviceID: String
    var deviceName: String
    var relayInstallID: String?
    /// The push relay the Mac registered this iPhone with, only ever from the Mac; nil means no relay, so no pushes.
    var relayURL: String?
    var tailnet: String?
    /// From the Mac's last hello. A notification's reply goes without asking the Mac, and may carry only fields it reads:
    /// the signature covers the body, so an older Mac refuses one it doesn't know.
    var capabilities: Set<Capability>?

    enum LoadResult: Equatable {
        case loaded([PairedMac])
        case unavailable(OSStatus)
    }

    /// Keychain accounts: `macs`, every paired Mac in the order they were paired, then `token.`, `secret.`
    /// and `pushKey.` with each Mac's id. A phone paired before multi-Mac kept its one Mac under `mac`.
    static func allResult(_ keychain: SharedKeychain = .shared) -> LoadResult {
        switch keychain.read("macs") {
        case .found(let data):
            return .loaded(((try? JSONDecoder().decode([PairedMac].self, from: data)) ?? []).map(\.withRelay))
        case .unavailable(let status):
            return .unavailable(status)
        case .missing:
            break
        }
        switch keychain.read("mac") {
        case .found(let old):
            guard let mac = try? JSONDecoder().decode(PairedMac.self, from: old) else { return .loaded([]) }
            if store([mac], keychain) { keychain.set(nil, for: "mac") }
            return .loaded([mac.withRelay])
        case .unavailable(let status):
            return .unavailable(status)
        case .missing:
            return .loaded([])
        }
    }

    static func all(_ keychain: SharedKeychain = .shared) -> [PairedMac] {
        guard case .loaded(let macs) = allResult(keychain) else { return [] }
        return macs
    }

    static func load(_ macID: String, keychain: SharedKeychain = .shared) -> PairedMac? {
        all(keychain).first { $0.endpoint.macID == macID }
    }

    static func matching(_ invitation: PairingClient.Invitation, keychain: SharedKeychain = .shared) -> PairedMac? {
        invitation.macID.flatMap { load($0, keychain: keychain) }
    }

    /// The device a pairing from `invitation` takes the place of on the Mac: the pairing in use, or one forgotten while
    /// the Mac was away, whose revocation saving the new pairing drops (`Revocations.cancel`).
    static func replacedDevice(_ invitation: PairingClient.Invitation, current: PairedMac?, keychain: SharedKeychain = .shared) -> String? {
        current?.deviceID ?? Revocations.pending(keychain).first { $0.mac.endpoint.macID == invitation.macID }?.mac.deviceID
    }

    static func identityWarning(_ invitation: PairingClient.Invitation, keychain: SharedKeychain = .shared) -> String? {
        let macs = all(keychain)
        if let same = macs.first(where: { $0.endpoint.macID == invitation.macID }) {
            guard same.endpoint.serverKeyHash != invitation.fp else { return nil }
            return "This code's security key isn't the one \(RequestText.visible(same.displayName)) paired with. Pair only if you reset Side A on that \(same.endpoint.kind.noun)."
        }
        func folded(_ name: String) -> String {
            name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // The person knows it by either name.
        guard let name = invitation.macName,
              let twin = macs.first(where: { [folded($0.displayName), folded($0.endpoint.name)].contains(folded(name)) }) else { return nil }
        let shown = twin.displayName
        let called = folded(shown) == folded(name) ? "" : " and calls itself \(RequestText.visible(twin.endpoint.name))"
        return "\(RequestText.visible(shown)) is already paired\(called), and this code is from a different \(twin.endpoint.kind.noun) with the same name. Pair only if you meant to add another \(twin.endpoint.kind.noun)."
    }

    static func otherTailnet(_ invitation: PairingClient.Invitation, keychain: SharedKeychain = .shared) -> PairedMac? {
        guard let tailnet = invitation.tailnet, invitation.relay == nil else { return nil }
        return all(keychain).first { mac in
            mac.endpoint.macID != invitation.macID && mac.endpoint.relay == nil && mac.tailnet.map { $0 != tailnet } == true
        }
    }

    @discardableResult
    private static func store(_ macs: [PairedMac], _ keychain: SharedKeychain) -> Bool {
        guard let data = try? JSONEncoder().encode(macs) else { return false }
        return keychain.set(data, for: "macs")
    }

    @discardableResult
    private static func upsert(_ mac: PairedMac, _ keychain: SharedKeychain) -> Bool {
        guard case .loaded(var macs) = allResult(keychain) else { return false }
        if let index = macs.firstIndex(where: { $0.endpoint.macID == mac.endpoint.macID }) { macs[index] = mac } else { macs.append(mac) }
        return store(macs, keychain)
    }

    var withRelay: PairedMac {
        guard endpoint.relay == nil, let relayURL, let url = URL(string: relayURL), let relayInstallID else { return self }
        var mac = self
        let old = endpoint
        mac.endpoint = Endpoint(macID: old.macID, baseURL: old.baseURL, alternates: old.alternates, serverKeyHash: old.serverKeyHash, name: old.name,
                                relay: RelayRoute(url: url, installID: relayInstallID, deviceID: deviceID), os: old.os)
        return mac
    }

    func relayBearer(install: String, secret: Data) -> String {
        "Bearer d1.\(install).\(deviceID).\(secret.base64URL)"
    }

    struct NotSaved: Error {}

    /// Every credential, then the record that says they're there; throws when the keychain refused any.
    static func save(_ paired: PairingClient.Paired, deviceName: String, tailnet: String? = nil,
                     keychain: SharedKeychain = .shared) throws -> PairedMac {
        let mac = PairedMac(endpoint: paired.endpoint, deviceID: paired.response.deviceID, deviceName: deviceName,
                            relayInstallID: paired.response.relay?.installID, relayURL: paired.response.relay?.url, tailnet: tailnet).withRelay
        let id = mac.endpoint.macID
        let pushKey = paired.pushKey.map { $0.keyID + $0.key.withUnsafeBytes { Data($0) } }
        guard keychain.set(Data(paired.response.token.utf8), for: "token.\(id)"),
              keychain.set(paired.deviceSecret, for: "secret.\(id)"),
              keychain.set(pushKey, for: "pushKey.\(id)"),
              upsert(mac, keychain) else { throw NotSaved() }
        Revocations.cancel(id, keychain: keychain)
        return mac
    }

    /// What this computer's hello says about it now: where it is, what it can do and what it's called. Only one that knows
    /// this phone counts, and it came over the pinned key. A record that answers as another computer keeps its name.
    func updating(_ hello: Hello, keychain: SharedKeychain = .shared) -> PairedMac {
        guard hello.paired == true else { return self }
        var mac = self
        mac.endpoint = endpoint.updated(with: hello.endpoints).updated(os: hello.mac.os)
        if hello.mac.id == endpoint.macID { mac.endpoint = mac.endpoint.updated(name: hello.mac.name) }
        mac.capabilities = hello.capabilities
        if mac != self, PairedMac.load(endpoint.macID, keychain: keychain) != nil { PairedMac.upsert(mac, keychain) }
        return mac
    }

    func sign(_ signer: DeviceKeys.Signer, purpose: ConfirmPurpose, subject: String, reason: String? = nil,
              fromNotification: Bool = false) async -> String? {
        await DeviceKeys.header(signer, macID: endpoint.macID, deviceID: deviceID, purpose: purpose, subject: subject,
                                reason: reason ?? "Confirm on \(endpoint.kind.your())",
                                fromNotification: fromNotification)
    }

    /// The confirm key, after a Face ID of its own whose prompt says `reason` (`DeviceKeys.freshHeader`).
    func signAfresh(purpose: ConfirmPurpose, subject: String, reason: String) async -> String? {
        await DeviceKeys.freshHeader(macID: endpoint.macID, deviceID: deviceID, purpose: purpose, subject: subject, reason: reason)
    }

    /// The token, secret, push key and device keys, but not the Mac's entry, which may already be a new pairing's.
    func dropCredentials(keychain: SharedKeychain = .shared) {
        for account in ["token.", "secret.", "pushKey."] { keychain.set(nil, for: account + endpoint.macID) }
        DeviceKeys.delete(for: endpoint.macID)
    }

    /// Removes this Mac only. Its credentials stay until the Mac has heard the phone is gone (`Revocations`).
    func forget(keychain: SharedKeychain = .shared) {
        guard case .loaded(let macs) = PairedMac.allResult(keychain),
              PairedMac.store(macs.filter { $0.endpoint.macID != endpoint.macID }, keychain) else { return }
        keychain.set(nil, for: "pushKey.\(endpoint.macID)")
        Revocations.add(self, keychain: keychain)
    }
}

struct KeychainCredentials: CredentialStore {
    private let keychain: SharedKeychain

    init(keychain: SharedKeychain = .shared) { self.keychain = keychain }

    func token(for macID: String) async throws -> String? {
        switch keychain.read("token.\(macID)") {
        case .found(let data): return String(data: data, encoding: .utf8)
        case .missing: return nil
        case .unavailable(let status): throw KeychainUnavailableError(status: status)
        }
    }

    func setToken(_ token: String?, for macID: String) async throws {
        keychain.set(token.map { Data($0.utf8) }, for: "token.\(macID)")
    }

    func relaySecret(for macID: String) async throws -> Data? {
        switch keychain.read("secret.\(macID)") {
        case .found(let data): return data
        case .missing: return nil
        case .unavailable(let status): throw KeychainUnavailableError(status: status)
        }
    }
}

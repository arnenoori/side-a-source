import Foundation

/// Persisted Remote settings on the Mac. Tests pass an isolated `UserDefaults` suite.
struct RemotePrefs {
    static let enabledKey = "remote"
    static let portKey = "remotePort"
    static let lanKey = "remoteLAN"
    static let anywhereKey = "remoteAnywhere"
    static let codeOfferedKey = "remotePairingCodeOffered"
    static let forgettingKey = "remoteForgetting"
    static let removedKey = "remoteRemoved"

    let defaults: UserDefaults

    // swiftlint:disable:next user_defaults_standard -- this is the type that owns these settings; tests pass their own.
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var enabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    var savedPort: Int {
        get { defaults.integer(forKey: Self.portKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.portKey) }
    }

    var lan: Bool {
        get { defaults.object(forKey: Self.lanKey) as? Bool ?? false }
        nonmutating set { defaults.set(newValue, forKey: Self.lanKey) }
    }

    var anywhere: Bool {
        get { defaults.object(forKey: Self.anywhereKey) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.anywhereKey) }
    }

    /// The pairing code opened by itself once.
    var codeOffered: Bool {
        get { defaults.bool(forKey: Self.codeOfferedKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.codeOfferedKey) }
    }

    /// Unpaired devices the relay hasn't dropped yet.
    var forgetting: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.forgettingKey) ?? []) }
        nonmutating set { defaults.set(newValue.isEmpty ? nil : newValue.sorted(), forKey: Self.forgettingKey) }
    }

    /// Unpaired devices the saved list still has.
    var removed: Set<String> {
        get { Set(defaults.stringArray(forKey: Self.removedKey) ?? []) }
        nonmutating set { defaults.set(newValue.isEmpty ? nil : newValue.sorted(), forKey: Self.removedKey) }
    }

    func resetEnabled() {
        for key in [Self.enabledKey, Self.codeOfferedKey, Self.forgettingKey, Self.removedKey] { defaults.removeObject(forKey: key) }
    }
}

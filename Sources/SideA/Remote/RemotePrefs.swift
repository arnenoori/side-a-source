import Foundation

/// Persisted Remote settings on the Mac. Tests pass an isolated `UserDefaults` suite.
struct RemotePrefs {
    static let enabledKey = "remote"
    static let portKey = "remotePort"
    static let lanKey = "remoteLAN"
    static let anywhereKey = "remoteAnywhere"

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

    func resetEnabled() {
        defaults.removeObject(forKey: Self.enabledKey)
    }
}

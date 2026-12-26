import Foundation
import SideARemoteShared

/// The names the person gave their computers, in the App Group so the widgets and the notification extensions say them too.
enum MacNicknames {
    static let key = "mac.nicknames"

    static func nickname(for macID: String, in defaults: UserDefaults = SharedStorage.defaults) -> String? {
        (defaults.dictionary(forKey: key) as? [String: String])?[macID]
    }

    static func set(_ nickname: String?, for macID: String, in defaults: UserDefaults = SharedStorage.defaults) {
        var all = defaults.dictionary(forKey: key) as? [String: String] ?? [:]
        let trimmed = nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
        all[macID] = trimmed?.isEmpty == false ? trimmed : nil
        defaults.set(all, forKey: key)
    }

    static func name(_ reported: String, macID: String, in defaults: UserDefaults = SharedStorage.defaults) -> String {
        nickname(for: macID, in: defaults) ?? reported
    }
}

extension PairedMac {
    /// What the person calls this computer: the name they gave it, else its own. Everything they read says this one; only
    /// logs keep `endpoint.name`.
    var displayName: String { displayName(in: SharedStorage.defaults) }

    func displayName(in nicknames: UserDefaults) -> String { MacNicknames.name(endpoint.name, macID: endpoint.macID, in: nicknames) }
}

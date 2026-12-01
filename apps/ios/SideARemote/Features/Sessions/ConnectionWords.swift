import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

// Everything the app says about a Mac's connection, so a reason added to `MacConnection.Offline` gets its words, symbol
// and action in one file: the chip and the section headers (`State.title`), the banners and hints (`Offline.message`),
// the list's capsule (`ConnectionNotice`), and each Mac's card in the panel (`Offline.card`).

/// What the list says about a Mac that isn't live, in a few words, and the one thing worth doing about it.
struct ConnectionNotice: Equatable {
    enum Action: Equatable {
        case tryAgain, pairAgain, openTailscale, updateApp, checkAgain

        var title: String {
            switch self {
            case .tryAgain: "Try Again"
            case .pairAgain: "Pair Again"
            case .openTailscale: "Open Tailscale"
            case .updateApp: "Update"
            case .checkAgain: "Check Again"
            }
        }
    }

    /// The second line: what the person can do about it when only they can, else how old the list under it is.
    enum Detail: Equatable {
        case none, age
        case hint(String)
    }

    let symbol: String
    let title: String
    let action: Action?
    var detail = Detail.age

    private init(_ symbol: String, _ title: String, _ action: Action?, detail: Detail = .age) {
        self.symbol = symbol; self.title = title; self.action = action; self.detail = detail
    }

    static let tailscaleOff = "Tailscale is off"
    /// Under "Tailscale is off" in the capsule, which has no room for it on the same line; a card has, and says it there.
    static var onThisPhone: String { "On this \(ThisDevice.kind)" }
    static var phoneOffline: String { "This \(ThisDevice.kind) is offline" }

    /// What the capsule over `model`'s list says. Shown with the faded rows (`ListFade`), not before: a reconnect on every
    /// return to the app would flash it.
    static func shown(for model: AppModel, faded: Bool) -> ConnectionNotice? {
        guard model.mac.shown == .live || faded else { return nil }
        return ConnectionNotice(model.mac.shown, mac: model.mac.name, needsKeys: model.tools.needsKeys)
    }

    /// Nil when there is nothing to say: the Mac is live (and paired fully), or this phone is still making its first try.
    init?(_ state: MacConnection.State, mac: String, needsKeys: Bool = false) {
        switch state {
        case .live where needsKeys:
            self.init(Biometry.current.symbol, "Pair again to approve from this \(ThisDevice.kind)", .pairAgain, detail: .none)
        case .live, .connecting:
            return nil
        case .reconnecting:
            self.init("arrow.trianglehead.2.clockwise", "Reconnecting…", .tryAgain)
        case .offline(let reason):
            let symbol = reason.symbol
            switch reason {
            case .macAsleep: self.init(symbol, "\(mac) is asleep", .tryAgain)
            case .macUnreachable: self.init(symbol, "Can't reach \(mac)", .tryAgain, detail: .hint("It may be asleep or Side A is closed"))
            // The phone keeps trying by itself; what helps is on the Mac.
            case .notResponding: self.init(symbol, "Side A isn't responding", nil, detail: .hint("Quit and reopen it on \(mac)"))
            // Both are this phone's to fix, so they say so rather than reading as the Mac's trouble.
            case .tailscaleOff: self.init(symbol, Self.tailscaleOff, .openTailscale, detail: .hint(Self.onThisPhone))
            case .noNetwork: self.init(symbol, Self.phoneOffline, nil)
            // The relay only turns away a phone the Mac no longer knows: the same fix as a removed one.
            case .relayRefused: self.init(symbol, "\(mac) doesn't know this \(ThisDevice.kind)", .pairAgain)
            case .revoked: self.init(symbol, "Removed from \(mac)", .pairAgain)
            case .keyChanged: self.init(symbol, "\(mac) has a new security key", .pairAgain)
            case .incompatible: self.init(symbol, "Update Side A on \(mac)", .checkAgain)
            case .appOutdated: self.init(symbol, "Update Side A Remote", .updateApp)
            }
        }
    }
}

extension MacConnection.State {
    var title: String {
        switch self {
        case .live: "Connected"
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .offline(.notResponding): "Not responding"
        case .offline: "Offline"
        }
    }
}

extension MacConnection.Offline {
    /// The one symbol for a reason, in the capsule, the banners and the composer alike. Exhaustive, so a new reason picks
    /// its own rather than falling through to a lost connection.
    var symbol: String {
        switch self {
        case .tailscaleOff: "network.slash"
        case .macUnreachable: "wifi.exclamationmark"
        case .macAsleep: "moon.zzz"
        case .relayRefused, .revoked: "iphone.slash"
        case .noNetwork: "wifi.slash"
        case .keyChanged: "key.slash"
        case .incompatible, .appOutdated: "arrow.down.circle"
        case .notResponding: "exclamationmark.triangle"
        }
    }

    func message(mac: String) -> String {
        switch self {
        case .tailscaleOff: "Tailscale is off on this \(ThisDevice.kind)"
        case .macUnreachable: "Can't reach \(mac). It may be asleep or Side A is closed."
        case .macAsleep: "\(mac) is asleep"
        case .relayRefused: RelayRefused().localizedDescription
        case .noNetwork: "This \(ThisDevice.kind) has no internet connection"
        case .revoked: "This \(ThisDevice.kind) was removed from \(mac)"
        case .keyChanged: "\(mac) has a new security key, so this \(ThisDevice.kind) has to pair again."
        case .incompatible(let installed?): "Update Side A on \(mac) from \(installed) to use it with this \(ThisDevice.kind)"
        case .incompatible(nil): "Update Side A on \(mac) to use it with this \(ThisDevice.kind)"
        case .appOutdated: "Update Side A Remote to use it with \(mac)"
        case .notResponding: "Side A on \(mac) isn't responding. Quit it and open it again."
        }
    }

    /// A Mac that sleeps or can't be reached may answer now; the engine's own retries slow down the longer it's gone.
    var offersTryAgain: Bool { self == .macUnreachable || self == .macAsleep }

    /// The capsule's words on the computer's own card, under its name, so "this Mac" stands for it; and what helps when
    /// no button can. A phone with no network says so once over the cards instead (`ConnectionNotice.phoneOffline`).
    func card(host: HostOS) -> (title: String, hint: String?) {
        switch self {
        case .macAsleep: ("Asleep", nil)
        case .macUnreachable: ("Out of reach", "It may be asleep or Side A is closed")
        case .notResponding: ("Side A isn't responding", "Quit and reopen it on this \(host.noun)")
        case .tailscaleOff: ("\(ConnectionNotice.tailscaleOff) on this \(ThisDevice.kind)", nil)
        case .noNetwork: (ConnectionNotice.phoneOffline, nil)
        case .relayRefused: ("Doesn't know this \(ThisDevice.kind)", nil)
        case .revoked: ("Removed this \(ThisDevice.kind)", nil)
        case .keyChanged: ("Has a new security key", nil)
        case .incompatible(let installed?): ("Update Side A on this \(host.noun)", "Side A \(installed) is too old")
        case .incompatible(nil): ("Update Side A on this \(host.noun)", nil)
        case .appOutdated: ("Update Side A Remote", nil)
        }
    }

    /// Out of reach for a reason that passes by itself or on this phone, rather than one only pairing, updating or
    /// reopening Side A mends.
    var passes: Bool { [.macAsleep, .macUnreachable, .tailscaleOff, .noNetwork].contains(self) }

    /// Mended by an update on one side or the other: worth doing, not an alarm.
    var wantsUpdate: Bool { if case .incompatible = self { true } else { self == .appOutdated } }
}

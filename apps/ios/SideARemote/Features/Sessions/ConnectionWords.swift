import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI

// Everything the app says about a Mac's connection, so a reason added to `MacConnection.Offline` gets its words, symbol
// and action in one file: one title, hint and fix per reason (`Offline.title`, `hint`, `action`) for the capsule over
// Sessions and Accounts (`ConnectionNotice`) and each Mac's card and page (`Offline.card`); the chip and the section
// headers (`State.title`); and the full sentence for VoiceOver hints and the capsule's menu (`Offline.message`).

/// What the list says about a Mac that isn't live, in a few words, and the one thing worth doing about it.
struct ConnectionNotice: Equatable {
    enum Action: Equatable {
        case tryAgain, pairAgain, openTailscale, openSettings, updateApp, checkAgain

        var title: String {
            switch self {
            // The phone tries again by itself, more slowly the longer the Mac is gone; this tries at once.
            case .tryAgain: "Try Now"
            case .pairAgain: "Pair Again"
            case .openTailscale: "Open Tailscale"
            case .openSettings: "Open Settings"
            case .updateApp: "Update"
            case .checkAgain: "Check Again"
            }
        }
    }

    /// The second line: what the person can do about it when only they can, else when the Mac was last heard from.
    enum Detail: Equatable {
        case none, age
        case hint(String)
    }

    /// How loudly the symbol reads, the same on the capsule and the Mac's card.
    enum Tint: Equatable {
        /// Passes by itself or on this phone, or on its way back.
        case quiet
        /// Live, but this phone needs pairing again to approve.
        case attention
        /// Only the person can fix it: pair again, or reopen Side A.
        case broken

        var color: Color {
            switch self {
            case .quiet: .secondary
            case .attention: .amberText
            case .broken: .red
            }
        }
    }

    let symbol: String
    let title: String
    /// The title with "this Mac" for the name, where the whole of a long name won't fit beside the action, and a word or
    /// two where even that won't ("Removed"), at the largest text sizes. The chip over the capsule names the Mac.
    var short: String?
    var brief: String?
    let action: Action?
    var detail = Detail.age
    /// On its way back, a reconnect or a Try Now: the arrows turn, and there is nothing to press yet.
    var trying = false
    var tint = Tint.quiet

    private init(_ symbol: String, _ title: String, _ action: Action?, detail: Detail = .age, trying: Bool = false, tint: Tint = .quiet) {
        self.symbol = symbol; self.title = title; self.action = action; self.detail = detail; self.trying = trying; self.tint = tint
    }

    static let tailscaleOff = "Tailscale is off"
    /// Under "Tailscale is off", as what helps.
    static var onThisPhone: String { "On this \(ThisDevice.kind)" }
    static var phoneOffline: String { "This \(ThisDevice.kind) is offline" }
    static let reconnecting = "Reconnecting\u{2026}"

    /// How long a reconnect, or a Try Now, reads as trying. Past it, a Mac still not back reads as out of reach, with Try Now.
    static let tryingFor: TimeInterval = 8

    /// "Last seen 4m ago": when a computer out of reach was last heard from, the one way every view says it.
    static func lastSeen(_ date: Date, now: Date = .now) -> String? { Formatting.age(of: date, now: now, lead: "Last seen") }

    /// What the capsule over `model`'s list says.
    init?(_ model: AppModel, now: Date = .now, tried: Date? = nil) {
        self.init(model.mac.said, mac: model.mac.name, host: model.mac.kind, needsKeys: model.tools.needsKeys, now: now, tried: tried)
    }

    /// Nil when there is nothing to say: the Mac is live (and paired fully), or this phone is still making its first try.
    /// `mac` names it, or says "this Mac" where its name is already over the words. `tried`: when Try Now was last pressed.
    init?(_ state: MacConnection.State, mac: String, host: HostOS = .macos, needsKeys: Bool = false, now: Date = .now, tried: Date? = nil) {
        switch state {
        case .live where needsKeys:
            self.init(Biometry.current.symbol, "Pair again to approve from this \(ThisDevice.kind)", .pairAgain, detail: .none, tint: .attention)
        case .live, .connecting:
            return nil
        case .reconnecting(let since):
            guard !Self.isTrying(since: max(since, tried ?? since), now: now) else { self = .onItsWay; return }
            // Out of reach as a Mac that can't be reached reads, but only just: when it was last heard from, not why.
            self.init(.macUnreachable, mac: mac, host: host)
            detail = .age
        case .offline(let reason):
            if reason.action == .tryAgain, let tried, Self.isTrying(since: tried, now: now) {
                self = .onItsWay
            } else {
                self.init(reason, mac: mac, host: host)
            }
        }
    }

    private init(_ reason: MacConnection.Offline, mac: String, host: HostOS) {
        self.init(reason.symbol, reason.title(mac: mac), reason.action, detail: reason.hint(mac: mac).map(Detail.hint) ?? .age,
                  tint: reason.passes || reason.wantsUpdate ? .quiet : .broken)
        let short = reason.title(mac: "this \(host.noun)")
        self.short = short == title ? nil : short
        brief = reason.brief
    }

    static let tryingSymbol = "arrow.trianglehead.2.clockwise"

    private static let onItsWay = ConnectionNotice(tryingSymbol, reconnecting, nil, trying: true)

    private static func isTrying(since: Date, now: Date) -> Bool { now.timeIntervalSince(since) < tryingFor }

    /// Whether `state` reads as on its way back at `now`, rather than out of reach.
    static func isTrying(_ state: MacConnection.State, now: Date, tried: Date? = nil) -> Bool {
        switch state {
        case .connecting: true
        case .reconnecting(let since): isTrying(since: max(since, tried ?? since), now: now)
        case .offline(let reason): reason.action == .tryAgain && tried.map { isTrying(since: $0, now: now) } == true
        case .live: false
        }
    }

    /// Whether an answer goes from this phone: at once while the Mac is live, or from the outbox once a reconnect that is
    /// still trying gets through. Once the Mac reads as out of reach (Can't reach, offline, removed), answers are off.
    static func takesAnswers(_ state: MacConnection.State, now: Date, tried: Date? = nil) -> Bool {
        switch state {
        case .live, .connecting: true
        case .reconnecting: isTrying(state, now: now, tried: tried)
        case .offline: false
        }
    }

    /// When what's said about `state` next changes by itself: the end of a reconnect's, or a Try Now's, trying.
    static func changes(_ state: MacConnection.State, tried: Date?, now: Date) -> Date? {
        let start: Date? = switch state {
        case .reconnecting(let since): max(since, tried ?? since)
        case .offline(let reason) where reason.action == .tryAgain: tried
        default: nil
        }
        return start.map { $0.addingTimeInterval(tryingFor) }.flatMap { $0 > now ? $0 : nil }
    }
}

/// A connection's symbol: the turning arrows while it's on its way back, else the reason's own, still. Two views rather
/// than one whose symbol changes, so the turn belongs to the arrows alone and stops the moment they go; a change swaps one
/// for the other rather than fading them over each other.
struct ConnectionGlyph: View {
    let symbol: String
    let trying: Bool
    var tint = ConnectionNotice.Tint.quiet
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if trying {
            Image(systemName: ConnectionNotice.tryingSymbol)
                .foregroundStyle(.secondary)
                .symbolEffect(.rotate.wholeSymbol, options: .repeat(.continuous), isActive: !reduceMotion)
                .transition(.identity)
        } else {
            Image(systemName: symbol)
                .foregroundStyle(tint.color)
                .id(symbol)
                .transition(.identity)
        }
    }
}

/// Keeps `now` current for a computer's connection words, which change by themselves when trying ends.
struct ConnectionClock: ViewModifier {
    let state: MacConnection.State
    let tried: Date?
    @Binding var now: Date

    private struct Key: Equatable {
        let state: MacConnection.State
        let tried: Date?
    }

    func body(content: Content) -> some View {
        content.task(id: Key(state: state, tried: tried)) {
            now = .now
            guard let next = ConnectionNotice.changes(state, tried: tried, now: now) else { return }
            try? await Task.sleep(for: .seconds(next.timeIntervalSince(now)))
            if !Task.isCancelled { now = .now }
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
        case .tailscaleOff, .localNetworkOff: "network.slash"
        case .macUnreachable: "wifi.exclamationmark"
        case .macAsleep: "moon.zzz"
        case .macQuit: "power"
        case .remoteOff: "antenna.radiowaves.left.and.right.slash"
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
        case .localNetworkOff: "Local Network is off for Side A Remote. Turn it on in Settings to reach \(mac)."
        case .macUnreachable: "Can't reach \(mac). It may be asleep or Side A is closed."
        case .macAsleep: "\(mac) is asleep"
        case .macQuit: "Side A was quit on \(mac). Open it there to connect."
        case .remoteOff: "Remote is off on \(mac). Turn it on there in Settings \u{203A} iPhone."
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
    var offersTryAgain: Bool { action == .tryAgain }

    /// The one title for a reason, wherever it shows. `mac` is the computer's name, or "this Mac" under its name on its
    /// own card and page.
    func title(mac: String) -> String {
        let title = switch self {
        case .macAsleep: "\(mac) is asleep"
        case .macQuit: "Side A was quit on \(mac)"
        case .remoteOff: "Remote is off on \(mac)"
        case .macUnreachable: "Can't reach \(mac)"
        case .notResponding: "Side A isn't responding"
        // These are this phone's to fix, so they say so rather than reading as the Mac's trouble.
        case .tailscaleOff: ConnectionNotice.tailscaleOff
        case .localNetworkOff: "Local Network is off"
        case .noNetwork: ConnectionNotice.phoneOffline
        // The relay only turns away a phone the Mac no longer knows: the same fix as a removed one.
        case .relayRefused: "\(mac) doesn't know this \(ThisDevice.kind)"
        case .revoked: "Removed from \(mac)"
        case .keyChanged: "\(mac) has a new security key"
        case .incompatible: "Update Side A on \(mac)"
        case .appOutdated: "Update Side A Remote"
        }
        // "This Mac is asleep" on its card; a name keeps its own case.
        return title.hasPrefix("this ") ? "T" + title.dropFirst() : title
    }

    /// The title in a word or two, without the computer's name, for where no more fits.
    var brief: String? {
        switch self {
        case .macAsleep: "Asleep"
        case .macQuit: "Side A was quit"
        case .remoteOff: "Remote is off"
        case .macUnreachable: "Can't reach"
        case .revoked: "Removed"
        case .relayRefused: "Not recognized"
        case .keyChanged: "New security key"
        case .incompatible: "Update Side A"
        case .tailscaleOff, .localNetworkOff, .noNetwork, .notResponding, .appOutdated: nil
        }
    }

    /// What helps when no button can, under the title.
    func hint(mac: String) -> String? {
        switch self {
        case .macUnreachable: "It may be asleep or Side A is closed"
        case .macQuit: "Open it there to connect"
        case .remoteOff: "Turn it on there in Settings \u{203A} iPhone"
        // The phone keeps trying by itself; what helps is on the Mac.
        case .notResponding: "Quit and reopen it on \(mac)"
        case .tailscaleOff: ConnectionNotice.onThisPhone
        case .localNetworkOff: "Turn it on for this app"
        default: nil
        }
    }

    /// The one fix for a reason, wherever it's offered.
    var action: ConnectionNotice.Action? {
        switch self {
        // Tried again by hand once it's open, on or running there, sooner than the phone's own slowing retries.
        case .macAsleep, .macUnreachable, .macQuit, .remoteOff, .notResponding: .tryAgain
        case .noNetwork: nil
        case .tailscaleOff: .openTailscale
        case .localNetworkOff: .openSettings
        case .relayRefused, .revoked, .keyChanged: .pairAgain
        case .incompatible: .checkAgain
        case .appOutdated: .updateApp
        }
    }

    /// Its title and hint on the computer's own card, under its name, where "this Mac" stands for it. A phone with no
    /// network says so once over the cards instead (`ConnectionNotice.phoneOffline`).
    func card(host: HostOS) -> (title: String, hint: String?) {
        let noun = "this \(host.noun)"
        if case .incompatible(let installed?) = self { return (title(mac: noun), "Side A \(installed) is too old") }
        return (title(mac: noun), hint(mac: noun))
    }

    /// Out of reach for a reason that passes by itself or on this phone, or that someone chose there, rather than a fault
    /// only pairing, updating or reopening Side A mends.
    var passes: Bool { [.macAsleep, .macQuit, .remoteOff, .macUnreachable, .tailscaleOff, .localNetworkOff, .noNetwork].contains(self) }

    /// Mended by an update on one side or the other: worth doing, not an alarm.
    var wantsUpdate: Bool { if case .incompatible = self { true } else { self == .appOutdated } }
}

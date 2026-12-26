import Foundation
import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import UIKit

/// What a computer's card says about its connection, under its name: the state in a few words, what helps, and the one
/// fix that fits. The words, the fix and the timing are the connection capsule's (`ConnectionWords.swift`), so a state
/// reads and offers the same on the list and in the panel.
struct MacCardStatus: Equatable {
    enum Tone: Equatable {
        /// Connected: a green dot.
        case live
        /// On its way back by itself: connecting or reconnecting.
        case waiting
        /// Out of reach for a reason that passes: asleep, no network, Tailscale off.
        case away
        /// Live, but this phone needs pairing again before it can approve.
        case attention
        /// Mended by an update: worth doing, not an alarm.
        case update
        /// Only the person can fix it: pair again or reopen Side A.
        case broken
    }

    /// The state, as the line under the name.
    let title: String
    /// What the person can do when only they can (no button does it), else nil.
    let hint: String?
    /// "Last seen 4m ago" while the computer is out of reach, as the capsule says it.
    let seen: String?
    let tone: Tone
    let symbol: String?
    /// On its way back: the symbol turns, as the capsule's does.
    let trying: Bool
    let fix: ConnectionNotice.Action?
    /// Out of reach so long that the pairing may be one to drop: the card offers Unpair beside its fix.
    let offersUnpair: Bool

    /// Unseen this long, a pairing is likely a computer that's gone.
    static let unpairAfter: TimeInterval = 14 * 86_400

    /// Under "Unpair Work?", on the card and on the computer's page.
    static let unpairing = "Its sessions keep running. To see them here again, pair it again."

    /// The capsule's words (`ConnectionNotice`), with "this Mac" for the computer whose name is over them.
    init(_ state: MacConnection.State, route: MacConnection.Route?, host: HostOS = .macos, lastSeen: Date, needsKeys: Bool = false,
         now: Date = .now, tried: Date? = nil) {
        let notice = ConnectionNotice(state, mac: "this \(host.noun)", needsKeys: needsKeys, now: now, tried: tried)
        let age = ConnectionNotice.lastSeen(lastSeen, now: now)
        fix = notice?.action
        trying = notice?.trying == true
        symbol = state == .live && !needsKeys || state == .offline(.noNetwork) ? nil : notice?.symbol
        offersUnpair = state.isOffline && now.timeIntervalSince(lastSeen) > Self.unpairAfter
        switch state {
        case .live:
            title = route.map { "Connected via \($0.title)" } ?? "Connected"
            hint = needsKeys ? notice?.title : nil
            seen = nil
            tone = needsKeys ? .attention : .live
        case .connecting:
            title = "Connecting\u{2026}"
            hint = nil
            seen = nil
            tone = .waiting
        case .offline(.noNetwork):
            // The phone is what's offline; the panel says so once over the cards, and each card only how old it is.
            title = age ?? "Last seen just now"
            hint = nil
            seen = nil
            tone = .away
        case .reconnecting,
             .offline where trying:
            title = notice?.title ?? ConnectionNotice.reconnecting
            hint = nil
            seen = age
            tone = trying ? .waiting : .away
        case .offline(let reason):
            (title, hint) = reason.card(host: host)
            seen = age
            tone = reason.passes ? .away : reason.wantsUpdate ? .update : .broken
        }
    }

    init(_ model: AppModel, now: Date = .now) {
        self.init(model.mac.said, route: model.mac.route, host: model.mac.kind, lastSeen: model.mac.lastSeen, needsKeys: model.tools.needsKeys,
                  now: now, tried: model.mac.lastTriedAt)
    }

    /// One line for VoiceOver: the state, then what helps.
    var spoken: String { [title, hint, seen].compactMap { $0 }.joined(separator: ", ") }

    /// The card's button: the capsule's, which has none while the computer is on its way back.
    var button: ConnectionNotice.Action? { tone == .waiting ? nil : fix }

    /// Secondary identity line when a computer is nicknamed or runs a distinct/non-Mac OS.
    static func identitySubtitle(for mac: MacConnection, mixedOS: Bool) -> String? {
        let parts: [String] = [
            mac.isNicknamed ? mac.reportedName : nil,
            (mixedOS || !mac.kind.isMac) ? mac.kind.platformName : nil
        ].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// What a connection fix does, wherever it's offered: the list's capsule, New Session's notice, a computer's card and its
/// page. Apart from the views, so a test can hold each action to its effect.
enum MacFixEffect: Equatable {
    case reconnect, pairAgain
    case open(URL)

    init(_ action: ConnectionNotice.Action, tailscaleInstalled: Bool = Tailscale.installed) {
        switch action {
        case .tryAgain, .checkAgain: self = .reconnect
        case .pairAgain: self = .pairAgain
        case .openTailscale: self = .open(tailscaleInstalled ? Tailscale.app : Tailscale.appStore)
        case .openSettings: self = URL(string: UIApplication.openSettingsURLString).map(Self.open) ?? .reconnect
        case .updateApp: self = .open(SideARemoteApp.appStore)
        }
    }

    /// `pairAgain` puts up the view's own pairing sheet.
    func run(on model: AppModel, open: (URL) -> Void, pairAgain: () -> Void) {
        switch self {
        case .reconnect:
            model.mac.noteTried()
            if let engine = model.link?.engine { Task { await engine.reconnectNow() } }
        case .pairAgain: pairAgain()
        case .open(let url): open(url)
        }
    }
}

/// What a computer is holding while live: "3 working · 1 needs you · 2 ready". Nothing while offline, since a cached
/// list from before it went away may no longer be true.
struct MacActivity: Equatable {
    let working: Int
    let needsYou: Int
    let ready: Int
    let idle: Int

    init(working: Int, needsYou: Int, ready: Int = 0, idle: Int = 0) {
        self.working = working; self.needsYou = needsYou; self.ready = ready; self.idle = idle
    }

    init(_ model: AppModel) {
        self.init(working: model.sessions.rows(.working).count + model.bootingRows.count,
                  needsYou: model.sessions.rows(.needsYou).count,
                  ready: model.sessions.rows(.ready).count,
                  idle: model.sessions.rows(.idle).count)
    }

    var isEmpty: Bool { working == 0 && needsYou == 0 && ready == 0 && idle == 0 }
    var workingText: String? { working > 0 ? "\(working) working" : nil }
    var needsYouText: String? { needsYou > 0 ? "\(needsYou) \(needsYou == 1 ? "needs" : "need") you" : nil }
    var readyText: String? { ready > 0 ? "\(ready) ready" : nil }
    var idleText: String? { idle > 0 ? "\(idle) idle" : nil }
    var parts: [String] { [workingText, needsYouText, readyText, idleText].compactMap { $0 } }
    var text: String { parts.joined(separator: " · ") }
    /// As `text`, for VoiceOver, which reads the dot aloud.
    var spoken: String { parts.joined(separator: ", ") }

    static func + (a: Self, b: Self) -> Self {
        Self(working: a.working + b.working, needsYou: a.needsYou + b.needsYou, ready: a.ready + b.ready, idle: a.idle + b.idle)
    }

    /// What every live computer in `models` is holding together, for "All Macs".
    static func all(_ models: [AppModel]) -> Self { models.map(Self.init).reduce(Self(working: 0, needsYou: 0), +) }
}

/// The card's memory and power lines.
struct MacVitals: Equatable {
    /// Used over total, 0–1.
    let fraction: Double
    /// "21.4 of 36 GB": short enough to share a row with its gauge.
    let memory: String
    let pressure: MacState.Pressure
    /// "On battery · 62%" while a laptop runs on its battery; nil on power, where there's nothing to do about it.
    let power: String?
    let powerSymbol: String?

    init?(used: Double?, total: Double?, pressure: MacState.Pressure = .normal, onBattery: Bool, battery: Int?) {
        guard let used, let total, total > 0 else { return nil }
        fraction = min(max(used / total, 0), 1)
        memory = "\(String(format: "%.1f", used)) of \(Int(total.rounded())) GB"
        self.pressure = pressure
        power = onBattery ? "On battery" + (battery.map { " · \($0)%" } ?? "") : nil
        powerSymbol = onBattery ? Self.batterySymbol(battery) : nil
    }

    init?(_ mac: MacConnection) {
        self.init(used: mac.memoryUsed, total: mac.memoryTotal, pressure: mac.memoryPressure, onBattery: mac.onPower == false,
                  battery: mac.battery)
    }

    private static func batterySymbol(_ level: Int?) -> String {
        switch level ?? 100 {
        case ..<13: "battery.0percent"
        case ..<38: "battery.25percent"
        case ..<63: "battery.50percent"
        case ..<88: "battery.75percent"
        default: "battery.100percent"
        }
    }

    /// Only a pressure the Mac reports as high is worth a word; a full gauge alone is normal for macOS.
    var pressureText: String? {
        switch pressure {
        case .critical: "Memory pressure is critical"
        case .warning: "Memory pressure is high"
        default: nil
        }
    }
}

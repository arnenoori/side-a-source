import SideAProtocol
import UIKit
import UserNotifications

/// What the app shows while it's in front, as far as a notification arriving then cares. The tabs keep `current` up to
/// date; `AppDelegate` reads it when a notification comes.
struct InFront: Equatable {
    enum Screen: Equatable {
        /// The Sessions list, showing these computers' rows: a request there shows as its row.
        case list(macs: Set<String>)
        /// A session's page, or a page pushed over it.
        case session(SessionKey, mac: String)
        /// Accounts, a sheet, New Session: nothing that shows a request as it comes.
        case other
    }

    var screen = Screen.other
    /// The request the approval sheet shows.
    var sheet: RequestID?
    var calling = false
    /// The demo's computers, always live.
    var demoMacs: Set<String> = []

    static var current = InFront()

    /// `covered`: a sheet or a full-screen page is over the tab.
    static func screen(tab: AppTab, path: [Route], covered: Bool, listMacs: [String]) -> Screen {
        guard tab == .sessions, !covered else { return .other }
        guard let last = path.last else { return .list(macs: Set(listMacs)) }
        guard let session = last.session else { return .other }
        for case .session(let id, let mac) in path.reversed() where id == session { return .session(session, mac: mac) }
        return .other
    }
}

/// How a notification shows while the app is in front.
struct ForegroundPresentation: Equatable {
    var options: UNNotificationPresentationOptions
    var haptic: Haptic?

    /// Felt as the banner shows, since in front it comes without its sound.
    enum Haptic: Equatable {
        case ask, risky

        func play() {
            switch self {
            case .ask: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .risky: UINotificationFeedbackGenerator().notificationOccurred(.warning)
            }
        }
    }

    static let system = Self(options: [.banner, .list, .sound])
    static let quiet = Self(options: [])

    /// In the background, or from a computer this phone isn't live to, every notification shows as the system shows it.
    /// In front and live, a request, question or plan shows as a banner, without sound, when it belongs to a session the
    /// screen doesn't show already: not the session's own page, not a list with its row on it, not the sheet already
    /// open on it, and nothing during a call. Everything else is already on screen, or waits.
    static func of(_ payload: PushPayload?, active: Bool, live: Set<String>, front: InFront) -> Self {
        guard active, let payload, live.contains(payload.mac) || front.demoMacs.contains(payload.mac) else { return .system }
        guard payload.kind.asks, let session = payload.sid, !front.calling else { return .quiet }
        if let request = payload.rid, front.sheet == request { return .quiet }
        switch front.screen {
        case .session(let shown, let mac) where shown == session && mac == payload.mac: return .quiet
        case .list(let macs) where macs.contains(payload.mac): return .quiet
        default: break
        }
        // An update to one already shown is listed again, not announced again.
        if payload.quiet == true { return Self(options: [.list]) }
        let risky = payload.risk == .destructive || payload.gate == .biometric
        return Self(options: [.banner, .list], haptic: risky ? .risky : .ask)
    }
}

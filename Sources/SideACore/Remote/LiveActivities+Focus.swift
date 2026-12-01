import Foundation
import SideAProtocol

/// Which session the Live Activity names (relay-and-release, Live Activity): the newest finished turn still waiting for a
/// reply, for `doneHold` or for as long as nothing else works; else the session that has worked longest. Neither changes
/// while a turn runs, so the focus costs no updates beyond the counts': a step never sends one.
public struct ActivityFocusPicker: Sendable {
    /// How long a finished turn keeps the focus while other sessions work, before the card goes back to the one that has
    /// worked longest. Taken at the next update that happens anyway.
    public static let doneHold: TimeInterval = 2 * 60

    public struct Working: Sendable, Equatable {
        public let id: SessionKey
        /// When it went working, as the Mac's row says.
        public let since: Timestamp?
        public init(id: SessionKey, since: Timestamp?) { self.id = id; self.since = since }
    }

    public struct Finished: Sendable, Equatable {
        public let id: SessionKey
        public let at: Timestamp
        public init(id: SessionKey, at: Timestamp) { self.id = id; self.at = at }
    }

    /// Mac-only: it names the session by its id, which no phone, relay or Apple is sent.
    public struct Focus: Sendable, Equatable {
        public let session: SessionKey
        public let phase: ActivityPhase
        public let since: Timestamp
        public init(session: SessionKey, phase: ActivityPhase, since: Timestamp) { self.session = session; self.phase = phase; self.since = since }
    }

    /// When each working session was first seen working this stretch: a row's status time can move without the turn
    /// changing, and each move would be an update.
    var starts: [SessionKey: Timestamp] = [:]

    public init() {}

    public mutating func pick(working: [Working], finished: [Finished], now: Timestamp) -> Focus? {
        var kept: [SessionKey: Timestamp] = [:]
        for session in working { kept[session.id] = starts[session.id] ?? session.since ?? now }
        starts = kept
        let busy = Set(working.map(\.id))
        if let done = finished.filter({ !busy.contains($0.id) }).max(by: { $0.at < $1.at }),
           working.isEmpty || now - done.at < Self.doneHold {
            return Focus(session: done.id, phase: .done, since: done.at)
        }
        guard let longest = kept.min(by: { $0.value == $1.value ? $0.key < $1.key : $0.value < $1.value }) else { return nil }
        return Focus(session: longest.key, phase: .working, since: longest.value)
    }
}

public extension LiveActivities {
    /// What a phone's card shows: the counts, and for a phone that draws it, the focus, still by session id.
    struct Shown: Sendable, Equatable {
        public var state: ActivityContentState
        public var focus: ActivityFocusPicker.Focus?

        /// What this phone is sent: the focus under the tag only it can match, `focusSince` in whole seconds since 2001.
        public func wire(tag: (SessionKey) -> String) -> ActivityContentState {
            guard let focus else { return state }
            var wire = state
            wire.focus = tag(focus.session)
            wire.focusPhase = focus.phase
            wire.focusSince = (focus.since - Date.timeIntervalBetween1970AndReferenceDate).rounded(.down)
            return wire
        }
    }

    func view(for device: Device) -> Shown { Shown(state: state, focus: device.focus ? focus : nil) }

    /// The turn finished and these phones, which draw the focus, were sent no FINISHED notification for it: the update that
    /// shows it done alerts, silently. One already showing it gets the alert now.
    mutating func finished(_ session: SessionKey, alerting devices: [Device], now: TimeInterval) -> [Action] {
        var actions: [Action] = []
        for device in devices where device.focus && device.wanted {
            alerts[device.id] = Alert(session: session, at: now)
            guard case .running(let id, _, let shown) = cards[device.id], let shown, shown == view(for: device),
                  takeAlert(device, showing: shown, now: now) else { continue }
            actions.append(.update(device: device.id, activity: id, priority: 10, alert: true))
        }
        return actions
    }
}

extension LiveActivities {
    /// True once, for the update that shows the finished turn an alert is waiting for. One left past `alertWait`, or for a
    /// phone that no longer draws the focus, is dropped.
    mutating func takeAlert(_ device: Device, showing view: Shown, now: TimeInterval) -> Bool {
        guard let alert = alerts[device.id] else { return false }
        guard device.focus, now - alert.at <= Self.alertWait else {
            alerts[device.id] = nil
            return false
        }
        guard view.focus?.phase == .done, view.focus?.session == alert.session else { return false }
        alerts[device.id] = nil
        return true
    }
}

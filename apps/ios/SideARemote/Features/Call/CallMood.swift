import SideAProtocol
import SwiftUI

enum CallMood: Hashable, CaseIterable {
    case connecting
    case listening
    case hearing
    case thinking
    case speaking
    case needsYou
    case reconnecting
    case ended

    init(phase: CallPhase, speaker: CallSpeaker?, lastSpeaker: CallSpeaker?, working: Bool, waiting: Bool, away: Bool) {
        switch phase {
        case .ending, .ended: self = .ended
        case .idle, .connecting: self = .connecting
        case .live:
            if away { self = .reconnecting }
            else if speaker == .voice { self = .speaking }
            else if speaker == .you { self = .hearing }
            else if waiting { self = .needsYou }
            else if working || lastSpeaker == .you { self = .thinking }
            else { self = .listening }
        }
    }

    var spoken: String {
        switch self {
        case .connecting: "Connecting"
        case .listening: "Listening"
        case .hearing: "Hearing you"
        case .thinking: "Working on it"
        case .speaking: "Speaking"
        case .needsYou: "Waiting for you"
        case .reconnecting: "Reconnecting"
        case .ended: "Call over"
        }
    }
}

struct CallOrbLook: Hashable {
    var form: CallOrbForm
    var brisk: Bool
    var rest = CallOrbRest()

    init(_ mood: CallMood, muted: Bool = false, waiting: Bool = false) {
        var form = CallOrbForm()
        rest = CallOrbRest(mood)
        switch mood {
        case .connecting:
            form.size = 0.62; form.opacity = 0.75; form.life = 0.5; form.drain = 0.4; form.rim = 0.3; form.glow = 0.22; form.halo = 0.6
            form.forming = 1; form.soft = 0.2
        case .listening:
            form.life = 0.5; form.rim = 0.55; form.glow = 0.42; form.halo = 0.85; form.core = 0.3; form.breath = 1; form.youGain = 1
        case .hearing:
            form.size = 0.78; form.life = 0.6; form.rim = 0.2; form.glow = 0.3; form.halo = 0.55; form.pale = 0.7; form.core = 0.5; form.youGain = 1
        case .thinking:
            form.size = 0.76; form.life = 0.4; form.rim = 0.35; form.glow = 0.3; form.halo = 0.7; form.core = 0.35; form.spin = 1
        case .speaking:
            form.size = 0.84; form.life = 0.8; form.rim = 0.85; form.glow = 0.6; form.halo = 1.15; form.core = 0.25; form.voiceGain = 1
        case .needsYou:
            form.life = 0.45; form.rim = 0.6; form.glow = 0.45; form.halo = 0.9; form.core = 0.35; form.warm = 1; form.beacon = 1
            form.youGain = 1
        case .reconnecting:
            form.size = 0.72; form.opacity = 0.7; form.life = 0.3; form.drain = 0.55; form.rim = 0.25; form.glow = 0.14; form.halo = 0.6
            form.core = 0.35; form.flicker = 1
        case .ended:
            form.size = 0.5; form.opacity = 0.45; form.drain = 0.85; form.rim = 0.1; form.glow = 0.06; form.halo = 0.5; form.core = 0.2
            form.soft = 1
        }
        if waiting, [.hearing, .thinking, .speaking].contains(mood) { form.warm = 1 }
        var brisk = [.hearing, .thinking, .speaking].contains(mood)
        if muted, [.listening, .hearing, .needsYou].contains(mood) {
            form.drain = max(form.drain, 0.75)
            form.opacity = min(form.opacity, 0.8)
            form.youGain = 0
            form.glow *= 0.4
            form.halo *= 0.8
            form.life *= 0.8
            form.rim *= 0.5
            form.core = min(form.core, 0.15)
            form.breath = 0
            form.pale = 0
            brisk = false
            rest = CallOrbRest(time: 33)
        }
        self.form = form
        self.brisk = brisk
    }

    var still: Bool { form.life == 0 && form.spin == 0 && form.forming == 0 && form.breath == 0 && form.beacon == 0 && form.flicker == 0 }
}

struct CallOrbRest: Hashable {
    var time = CallOrbFrame.restingTime
    var you = 0.0
    var voice = 0.0

    init(time: Double = CallOrbFrame.restingTime, you: Double = 0, voice: Double = 0) {
        self.time = time
        self.you = you
        self.voice = voice
    }

    init(_ mood: CallMood) {
        switch mood {
        case .connecting: self.init(time: 5)
        case .listening: self.init(time: 13)
        case .hearing: self.init(time: 21, you: 0.5)
        case .thinking: self.init(time: 13)
        case .speaking: self.init(time: 29, voice: 0.5)
        case .needsYou: self.init(time: 9)
        case .reconnecting: self.init(time: 17)
        case .ended: self.init(time: 25)
        }
    }
}

struct CallOrbForm: Hashable {
    var size = 0.8
    var opacity = 1.0
    var life = 0.0
    var drain = 0.0
    var warm = 0.0
    var glow = 0.0
    var halo = 0.8
    var rim = 0.0
    var core = 0.0
    var pale = 0.0
    var spin = 0.0
    var forming = 0.0
    var breath = 0.0
    var beacon = 0.0
    var flicker = 0.0
    var soft = 0.0
    var youGain = 0.0
    var voiceGain = 0.0

    func mixed(with other: CallOrbForm, by amount: Double) -> CallOrbForm {
        func mix(_ path: WritableKeyPath<CallOrbForm, Double>, into form: inout CallOrbForm) {
            // This weighting lands exactly on the destination at amount == 1.
            form[keyPath: path] = self[keyPath: path] * (1 - amount) + other[keyPath: path] * amount
        }
        var form = self
        for path in Self.parts { mix(path, into: &form) }
        let draining = other.drain - drain
        if abs(draining) > 0.2 {
            let eased = draining > 0 ? 1 - (1 - amount) * (1 - amount) : amount * amount
            for path in [\CallOrbForm.core, \.glow, \.beacon] {
                form[keyPath: path] = self[keyPath: path] * (1 - eased) + other[keyPath: path] * eased
            }
        }
        let paling = other.pale - pale
        if abs(paling) > 0.2 {
            let eased = paling < 0 ? 1 - (1 - amount) * (1 - amount) : amount * amount
            form.pale = pale * (1 - eased) + other.pale * eased
        }
        return form
    }

    private static let parts: [WritableKeyPath<CallOrbForm, Double>] = [
        \.size, \.opacity, \.life, \.drain, \.warm, \.glow, \.halo, \.rim, \.core, \.pale, \.spin, \.forming, \.breath, \.beacon,
        \.flicker, \.soft, \.youGain, \.voiceGain,
    ]
}

struct CallLevelFollower: Hashable {
    private var from = 0.0
    private var to = 0.0
    private var since = Date.distantPast

    func value(at date: Date) -> Double {
        let elapsed = max(0, date.timeIntervalSince(since))
        let lag = to > from ? 0.06 : 0.14
        return to + (from - to) * exp(-elapsed / lag)
    }

    mutating func aim(_ level: Double, at date: Date) {
        from = value(at: date)
        to = min(1, max(0, level))
        since = date
    }
}

struct CallOrbMorph: Hashable {
    private(set) var from: CallOrbForm
    private(set) var to: CallOrbLook
    private var since = Date.distantPast

    static let length = 0.6

    init(_ look: CallOrbLook) {
        from = look.form
        to = look
    }

    func progress(at date: Date) -> Double {
        let linear = min(1, max(0, date.timeIntervalSince(since) / Self.length))
        return linear * linear * (3 - 2 * linear)
    }

    func form(at date: Date) -> CallOrbForm { from.mixed(with: to.form, by: progress(at: date)) }

    mutating func go(to look: CallOrbLook, at date: Date) {
        guard look != to else { return }
        from = form(at: date)
        to = look
        since = date
    }
}

struct CallSignals: Hashable {
    var waiting: Bool
    var working: Bool
    var away: Bool

    init(waiting: Bool, working: Bool, away: Bool) {
        self.waiting = waiting; self.working = working; self.away = away
    }

    init(_ call: CallModel) {
        let live = call.state.isLive
        let handoffState = call.handoffState
        let asks = call.handoff?.asks == true && handoffState == .proposed
        let needsYou = call.session.map { SessionPhase($0) == .needsYou } ?? false
        waiting = live && (call.request != nil || asks || needsYou)
        working = live && [.sending, .takingBack].contains(handoffState)
        away = live && call.model?.mac.isAway == true
    }
}

enum CallPillState: Hashable {
    case connecting, live, muted, needsYou, reconnecting

    init(phase: CallPhase, muted: Bool, signals: CallSignals) {
        switch phase {
        case .idle, .connecting: self = .connecting
        default:
            if signals.away { self = .reconnecting }
            else if signals.waiting { self = .needsYou }
            else if muted { self = .muted }
            else { self = .live }
        }
    }

    var symbol: String {
        switch self {
        case .connecting: "phone.fill"
        case .live: "waveform"
        case .muted: "mic.slash.fill"
        case .needsYou: "hand.raised.fill"
        case .reconnecting: "arrow.triangle.2.circlepath"
        }
    }

    var word: String? {
        switch self {
        case .needsYou: "Needs you"
        case .reconnecting: "Reconnecting"
        default: nil
        }
    }

    var spoken: String? {
        switch self {
        case .connecting: nil
        case .live: nil
        case .muted: "Muted"
        case .needsYou: "Needs you"
        case .reconnecting: "Reconnecting"
        }
    }
}

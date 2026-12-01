import SideAProtocol
import SwiftUI

/// What the call is doing, as its orb shows it. Read off the call alone, so the mapping is tested without drawing.
enum CallMood: Hashable, CaseIterable {
    case connecting
    /// Live, the line open, nobody talking.
    case listening
    /// You're talking.
    case hearing
    /// You've stopped and the voice hasn't answered: it is deciding, or waiting on the agent.
    case thinking
    case speaking
    /// A card, or the agent's question, waits for you.
    case needsYou
    /// The host that runs the call is out of reach; the audio may still flow, but nothing it hears gets done.
    case reconnecting
    case ended

    /// `speaker`: who is talking now, held through the short gaps between words. `lastSpeaker`: whose line the captions
    /// end on, so a line of yours with nobody talking is one being answered. `working`: an instruction is on its way to
    /// the agent. `waiting`: something on screen waits for you. `away`: the host can't be reached.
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

    /// What VoiceOver says the orb is showing.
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

/// How the orb draws a mood. Each one looks unlike the others even standing still, which is all Reduce Motion shows:
/// listening breathes; hearing you goes pale with its light gathered in the middle and held close; speaking is bright to
/// its rim with light reaching far out; working turns colour round a core that brightens and dims; waiting on you turns
/// amber and swells now and then; connecting is small and faint; reconnecting is the same light dimmed and unsteady; an
/// ended call is an ember whose edge melts into the dark.
struct CallOrbLook: Hashable {
    var form: CallOrbForm
    /// Moved by a voice, or by colour going round: thirty frames a second would look stepped beside captions that move
    /// at the screen's own rate. The calm moods drift slowly enough for thirty.
    var brisk: Bool
    /// What Reduce Motion holds it at.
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
            // Keeping a little of its colour, and a light going round its rim, so it never looks like muted.
            form.size = 0.72; form.opacity = 0.7; form.life = 0.3; form.drain = 0.55; form.rim = 0.25; form.glow = 0.14; form.halo = 0.6
            form.core = 0.35; form.flicker = 1
        case .ended:
            form.size = 0.5; form.opacity = 0.45; form.drain = 0.85; form.rim = 0.1; form.glow = 0.06; form.halo = 0.5; form.core = 0.2
            form.soft = 1
        }
        // Whatever it is doing, something on screen still waits for you: it stays amber until that is answered.
        if waiting, [.hearing, .thinking, .speaking].contains(mood) { form.warm = 1 }
        var brisk = [.hearing, .thinking, .speaking].contains(mood)
        // Muted, it can't hear you: drained, dim and still, its glass as crisp as ever, and deaf to the microphone.
        if muted, [.listening, .hearing, .needsYou].contains(mood) {
            form.drain = max(form.drain, 0.75)
            form.opacity = min(form.opacity, 0.8)
            form.youGain = 0
            form.glow *= 0.4
            form.halo *= 0.8
            // Still flowing, slowly: muted isn't gone.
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

    /// Nothing left to move: the timeline can stop.
    var still: Bool { form.life == 0 && form.spin == 0 && form.forming == 0 && form.breath == 0 && form.beacon == 0 && form.flicker == 0 }
}

/// The moment and the levels a mood is held at under Reduce Motion: each mood a moment of its own, so no two hold the
/// light inside in the same pose, and hearing you and speaking at a voice's middling level, so they show what they do.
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

/// The orb's numbers, which go from one mood's to the next over a moment rather than jumping. Each is 0 to 1 unless it
/// says otherwise.
struct CallOrbForm: Hashable {
    /// Its size at rest, as a share of its room.
    var size = 0.8
    var opacity = 1.0
    /// How far the light inside it drifts: 0 holds still.
    var life = 0.0
    /// 0 in colour, 1 grey.
    var drain = 0.0
    /// 0 the accent, 1 amber.
    var warm = 0.0
    /// How bright the light round it is.
    var glow = 0.0
    /// How far that light reaches, in the orb's radii; about 1 is far.
    var halo = 0.8
    /// Light at its rim, brighter than its middle.
    var rim = 0.0
    /// Light in its middle.
    var core = 0.0
    /// Paler, toward white.
    var pale = 0.0
    /// Colour turning round its core, which brightens and dims.
    var spin = 0.0
    /// Its light gathering and easing off, as it comes together.
    var forming = 0.0
    /// A slow swell of its light.
    var breath = 0.0
    /// Its light swelling outward now and then, calling.
    var beacon = 0.0
    /// Its light fading and coming back unevenly.
    var flicker = 0.0
    /// How far its edge melts into the dark: 0 a soft edge, 1 hardly any.
    var soft = 0.0
    /// How much your voice, or the voice's, moves it.
    var youGain = 0.0
    var voiceGain = 0.0

    func mixed(with other: CallOrbForm, by amount: Double) -> CallOrbForm {
        func mix(_ path: WritableKeyPath<CallOrbForm, Double>, into form: inout CallOrbForm) {
            // Weighted this way, a finished morph lands exactly on its look rather than a rounding off it.
            form[keyPath: path] = self[keyPath: path] * (1 - amount) + other[keyPath: path] * amount
        }
        var form = self
        for path in Self.parts { mix(path, into: &form) }
        // Going grey, its light goes as quickly as its colour does (`CallOrbColor.mix`), and coming back it returns with
        // it, so the way between is never a bright ball with its colour gone: a pale, washed-out beige.
        let draining = other.drain - drain
        if abs(draining) > 0.2 {
            let eased = draining > 0 ? 1 - (1 - amount) * (1 - amount) : amount * amount
            for path in [\CallOrbForm.core, \.glow, \.beacon] {
                form[keyPath: path] = self[keyPath: path] * (1 - eased) + other[keyPath: path] * eased
            }
        }
        // Its paleness goes first and comes back last: a ball still pale has a brighter edge for the light round it to
        // start from, so with the next mood's stronger light on it the way between flared brighter than either end.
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

/// A level that rises in about 60 ms and falls in about 140, read at any moment between the transport's updates (about
/// twelve a second), so what it drives swells and settles rather than twitching, yet still dips between syllables.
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

/// One mood's look giving way to the next.
struct CallOrbMorph: Hashable {
    private(set) var from: CallOrbForm
    private(set) var to: CallOrbLook
    private var since = Date.distantPast

    static let length = 0.6

    init(_ look: CallOrbLook) {
        from = look.form
        to = look
    }

    /// 0 to 1, eased at both ends.
    func progress(at date: Date) -> Double {
        let linear = min(1, max(0, date.timeIntervalSince(since) / Self.length))
        return linear * linear * (3 - 2 * linear)
    }

    func form(at date: Date) -> CallOrbForm { from.mixed(with: to.form, by: progress(at: date)) }

    /// From wherever it is now, so a mood that changes mid-way carries on without a jump.
    mutating func go(to look: CallOrbLook, at date: Date) {
        guard look != to else { return }
        from = form(at: date)
        to = look
        since = date
    }
}

/// What the call screen and the pill read off a call, apart from its levels.
struct CallSignals: Hashable {
    /// Something on screen waits for you: a request's Allow or Deny, an instruction's Send, or the agent's question.
    var waiting: Bool
    /// An instruction is on its way to the agent, or being taken back.
    var working: Bool
    /// The host that runs the call can't be reached: the voice may still answer, but nothing it hears gets done.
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

/// What the pill over every page says of a call behind it.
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

    /// The word beside the clock, for the states you'd act on or wait for.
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

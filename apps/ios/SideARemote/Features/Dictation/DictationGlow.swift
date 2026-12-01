import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import UIKit

/// What the light along the composer's foot shows. Read off the dictation alone, so the mapping is tested without drawing.
enum DictationGlowLook: Hashable {
    /// Nothing: before a dictation, and once its words are in the field.
    case off
    /// Rising from the edge, blooming with the voice.
    case listening
    /// Gathered into a beam that sweeps the edge until the words come.
    case processing
    /// Gone grey as it fades: the recording failed, the microphone is off, or nothing was heard.
    case drained

    init(phase: DictationPhase, heard: Bool) {
        switch phase {
        case .recording: self = .listening
        case .transcribing: self = .processing
        case .failed, .denied: self = .drained
        case .idle: self = heard ? .off : .drained
        }
    }
}

/// The glow's numbers, which go from one look's to the next over the call orb's morph rather than jumping. Each is 0 to 1
/// unless it says otherwise.
struct DictationGlowForm: Hashable {
    var opacity = 0.0
    /// How much the voice lifts and brightens it.
    var bloom = 0.0
    /// Its width with nobody talking, as a share of the card's.
    var width = 0.7
    /// How high it stands with nobody talking, as a share of how far a loud voice lifts it.
    var lift = 0.32
    /// How bright it is with nobody talking.
    var glow = 0.55
    /// How far it has gathered into the beam that sweeps the edge.
    var sweep = 0.0
    /// 0 in colour, 1 grey.
    var drain = 0.0

    /// Where a look goes from `previous`: off and drained fade what was there rather than change its shape.
    static func of(_ look: DictationGlowLook, reduceMotion: Bool, after previous: Self = Self()) -> Self {
        var form = previous
        switch look {
        case .listening:
            // With nobody talking it still stands a little off the edge and breathes, so an open line never looks off.
            form = Self(opacity: 1, bloom: 1, width: 0.7, lift: 0.32, glow: 0.55)
        case .processing where reduceMotion:
            // Nothing travels: the listening glow, held still and a touch brighter, with "Transcribing…" saying the rest.
            form = Self(opacity: 1, width: 0.7, lift: 0.36, glow: 0.62)
        case .processing:
            form = Self(opacity: 1, width: 0.22, lift: 0.6, glow: 1, sweep: 1)
        case .off:
            form.opacity = 0
        case .drained:
            form.opacity = 0
            form.drain = 1
        }
        return form
    }

    func mixed(with other: Self, by amount: Double) -> Self {
        func mix(_ path: WritableKeyPath<Self, Double>, into form: inout Self) {
            form[keyPath: path] = self[keyPath: path] * (1 - amount) + other[keyPath: path] * amount
        }
        var form = self
        for path in [\Self.opacity, \.bloom, \.width, \.lift, \.glow, \.sweep, \.drain] { mix(path, into: &form) }
        return form
    }
}

/// One look giving way to the next, over the call orb's morph and on its curve.
struct DictationGlowMorph: Hashable {
    private(set) var from: DictationGlowForm
    private(set) var to: DictationGlowForm
    private var since = Date.distantPast
    private(set) var length = CallOrbMorph.length

    init(_ form: DictationGlowForm) {
        from = form
        to = form
    }

    func progress(at date: Date) -> Double {
        let linear = min(1, max(0, date.timeIntervalSince(since) / length))
        return linear * linear * (3 - 2 * linear)
    }

    func form(at date: Date) -> DictationGlowForm { from.mixed(with: to, by: progress(at: date)) }

    /// From wherever it is now, so a look that changes mid-way carries on without a jump.
    mutating func go(to form: DictationGlowForm, at date: Date, over length: TimeInterval = CallOrbMorph.length) {
        guard form != to else { return }
        from = self.form(at: date)
        to = form
        since = date
        self.length = length
    }
}

/// What the glow is drawn from apart from the voice and its colours: its form, the beam's clock, and how much of the edge
/// the bar leaves clear. A value, so what each turn of a dictation does to the light is tested without drawing.
struct DictationGlowScene: Hashable {
    /// How long an error or a cancel takes to grey the light and put it out, where it stands.
    static let stop: TimeInterval = 0.2

    private(set) var morph = DictationGlowMorph(DictationGlowForm())
    /// When the beam began working, and when the words came in.
    private(set) var working = Date.distantPast
    private(set) var landed: Date?
    /// When an error or a cancel stopped it: from then on it is drawn as it was at that moment, only greying and fading,
    /// so nothing travels on across what the bar says next.
    private(set) var stopped: Date?
    /// How far the bar's controls and words reach from the leading edge while a dictation runs, and where the bar's own
    /// trailing controls begin, as last measured: as the words land or a dictation stops, the beam keeps the stretch it had.
    private(set) var clearTo: CGFloat = 0
    private(set) var clearFrom: CGFloat?

    /// What it shows at `date`: frozen at the moment it stopped, if it has.
    func frame(at date: Date, voice: DictationVoiceFollower) -> Frame {
        let shown = stopped.map { min(date, $0) } ?? date
        let beam = DictationBeam(clearTo: clearTo, clearFrom: clearFrom, working: shown.timeIntervalSince(working),
                                 landed: landed.map { date.timeIntervalSince($0) }, keepsClear: morph.to.sweep > 0)
        return Frame(form: morph.form(at: date), beam: beam, time: DictationGlow.clock(shown), voice: voice.value(at: shown))
    }

    struct Frame {
        let form: DictationGlowForm
        let beam: DictationBeam
        let time: Double
        let voice: Double
    }

    mutating func change(to look: DictationGlowLook, from old: DictationGlowLook, landing: Bool, reduceMotion: Bool, at date: Date) {
        // The words are in: the beam, as it is, carries on while they fade in, and is gone as the last arrives.
        if landing, old == .processing, !reduceMotion {
            landed = date
            return
        }
        landed = nil
        switch look {
        case .listening, .processing:
            stopped = nil
            if look == .processing { working = date }
            morph.go(to: DictationGlowForm.of(look, reduceMotion: reduceMotion, after: morph.to), at: date)
        case .off, .drained:
            if old == .listening || old == .processing { stopped = date }
            // Faded from what it is this moment, not from where it was going, so its shape holds too.
            morph.go(to: DictationGlowForm.of(look, reduceMotion: reduceMotion, after: morph.form(at: date)), at: date, over: Self.stop)
        }
    }

    /// Reduce Motion turned on or off: the look's form under the new setting.
    mutating func retune(_ look: DictationGlowLook, reduceMotion: Bool, at date: Date) {
        morph.go(to: DictationGlowForm.of(look, reduceMotion: reduceMotion, after: morph.to), at: date)
    }

    /// The last of the words is in: nothing left to draw.
    mutating func landingEnded(reduceMotion: Bool) {
        morph = DictationGlowMorph(DictationGlowForm.of(.off, reduceMotion: reduceMotion, after: morph.to))
        landed = nil
    }

    /// The bar as laid out now. Its trailing controls show only while no dictation has the row; the controls and words of a
    /// running one are followed until it lands or stops, and then left as they were.
    mutating func measure(clearTo: CGFloat, clearFrom: CGFloat?, look: DictationGlowLook) {
        if let clearFrom { self.clearFrom = clearFrom }
        guard clearTo > 0, stopped == nil, landed == nil, look == .listening || look == .processing else { return }
        self.clearTo = clearTo
    }
}

/// The voice as the glow takes it, from the recorder's meter (about -50 dB to -5 dB as 0 to 1): nothing under a quiet
/// room's hum, so silence stays calm, then rising to full at a loud voice.
enum VoiceGate {
    /// About -40 dB, over a quiet room and under a voice at arm's length.
    static let floor: Float = 0.22
    /// About -12 dB.
    static let full: Float = 0.85

    static func open(_ level: Float) -> Double { Double(min(1, max(0, (level - floor) / (full - floor)))) }

    /// Reduce Motion's level: a third, two thirds or full, so the glow brightens in a few steps rather than moving.
    static func stepped(_ open: Double) -> Double { (min(1, max(0, open)) * 3).rounded(.up) / 3 }
}

/// The voice as the glow shows it: up as fast as the call orb's light (`CallLevelFollower`), and down more slowly, so the
/// end of a word eases off over a third of a second rather than dropping between syllables.
struct DictationVoiceFollower: Hashable {
    /// How long a fall takes to come down by two thirds.
    static let fall = 0.35

    private var rising = CallLevelFollower()
    private var held = 0.0
    private var since = Date.distantPast

    func value(at date: Date) -> Double {
        max(rising.value(at: date), held * exp(-max(0, date.timeIntervalSince(since)) / Self.fall))
    }

    mutating func aim(_ level: Double, at date: Date) {
        held = value(at: date)
        since = date
        rising.aim(level, at: date)
    }
}

/// How dictated words come into the field: faded in from the leading edge while the glow's beam carries on along the
/// edge, together, so the beam ends as the last of them arrives.
enum DictationArrival {
    static let length: TimeInterval = 0.55

    /// 0 as the words land, 1 once they are all in, eased at both ends.
    static func progress(_ seconds: Double) -> Double {
        let linear = min(1, max(0, seconds / length))
        return linear * linear * (3 - 2 * linear)
    }

    /// How opaque the character at `index` of `count` arriving ones is at `progress`: a soft front a few characters long
    /// passing through them in reading order.
    static func alpha(of index: Int, in count: Int, at progress: Double) -> Double {
        let (front, feather) = front(count, at: progress)
        return min(1, max(0, (front - Double(index)) / feather))
    }

    /// Where the caret shows while they arrive, as characters into them: just past those already mostly in, so it leads
    /// the words rather than waiting at their end ahead of them.
    static func caret(in count: Int, at progress: Double) -> Int {
        let (front, feather) = front(count, at: progress)
        return min(count, max(0, Int((front - feather / 2).rounded())))
    }

    private static func front(_ count: Int, at progress: Double) -> (front: Double, feather: Double) {
        let feather = min(16, max(4, Double(count) / 4))
        return (progress * (Double(count) + feather), feather)
    }
}

/// The words a dictation just put in a field, to fade them in. `id` tells one landing from the next.
struct DictationLanding: Equatable {
    let id: Int
    let range: NSRange
}

/// The bar's controls the beam keeps out from behind: those of a running dictation along the leading end, and the bar's own
/// trailing ones, the mic and the round button, where the words land.
struct DictationGlowClearance: PreferenceKey {
    struct Kept {
        var leading: [Anchor<CGRect>] = []
        var trailing: [Anchor<CGRect>] = []
    }

    static let defaultValue = Kept()

    static func reduce(value: inout Kept, nextValue: () -> Kept) {
        let next = nextValue()
        value.leading += next.leading
        value.trailing += next.trailing
    }
}

/// The light along the composer's foot while it listens: risen from the bottom edge and following the card's corners,
/// in the accent's family of colours. It blooms with the voice, gathers to its middle into a beam that sweeps the clear
/// stretch of edge while the words are worked out, and carries on to the end of that stretch as they arrive. An error or a
/// cancel stops it where it is, greys it and puts it out in a fifth of a second. Under Reduce Motion it stands still: its
/// brightness steps with the voice, and working holds it.
///
/// Gradients only, in one canvas: 30 frames a second when calm, 60 while a voice or the beam moves it, none once it has
/// settled out, off screen or with the app in the background. Low Power Mode draws fewer layers, at 30.
struct DictationGlow: View {
    let dictation: Dictation
    let radius: CGFloat
    var clearTo: CGFloat = 0
    /// Where the bar's own trailing controls begin, while it shows them.
    var clearFrom: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    /// `Color.accentColor` resolves to the asset's blue, not the tint the user picked.
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @State private var voice = DictationVoiceFollower()
    @State private var scene = DictationGlowScene()
    /// The look has finished fading out, so nothing is drawn.
    @State private var settled = true
    /// A voice over the gate, held while its fall is still drawn.
    @State private var speaking = false
    @State private var lastVoice = Date.distantPast
    @State private var onScreen = false
    @State private var seenLandings = 0

    private var moment: Moment { Moment(look: DictationGlowLook(phase: dictation.phase, heard: dictation.heard), landings: dictation.landings) }

    private struct Moment: Hashable {
        let look: DictationGlowLook
        let landings: Int
    }

    static func framesPerSecond(_ look: DictationGlowLook, speaking: Bool, lowPower: Bool) -> Double {
        guard !lowPower else { return CallOrb.calmRate }
        return look == .processing || look == .listening && speaking ? CallOrb.briskRate : CallOrb.calmRate
    }

    var body: some View {
        let look = moment.look
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let palette = DictationGlowPalette.of(accent, dark: scheme == .dark)
        Group {
            if settled && (look == .off || look == .drained) {
                Color.clear
            } else if reduceMotion {
                still(look, palette: palette, lowPower: lowPower)
            } else {
                // Landing or stopping, it moves or fades over a fraction of a second: briskly.
                let quick = scene.landed != nil || scene.stopped != nil
                let rate = Self.framesPerSecond(quick ? .processing : look, speaking: speaking, lowPower: lowPower)
                TimelineView(.animation(minimumInterval: 1 / rate, paused: scenePhase != .active || !onScreen)) { context in
                    let frame = scene.frame(at: context.date, voice: voice)
                    canvas(DictationGlowLight(form: frame.form, voice: frame.voice, time: frame.time, beam: frame.beam, palette: palette,
                                              radius: radius, dark: scheme == .dark, lowPower: lowPower))
                }
                // It changes only through its own morph: an animation around it would cross-fade two glows.
                .transaction { $0.animation = nil }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { onScreen = true }
        .onDisappear { onScreen = false }
        .onChange(of: dictation.level) { hear(dictation.level) }
        .onChange(of: clearTo, initial: true) { scene.measure(clearTo: clearTo, clearFrom: clearFrom, look: moment.look) }
        .onChange(of: clearFrom, initial: true) { scene.measure(clearTo: clearTo, clearFrom: clearFrom, look: moment.look) }
        .onChange(of: moment, initial: true) { old, new in change(from: old, to: new) }
        .onChange(of: reduceMotion) { scene.retune(look, reduceMotion: reduceMotion, at: .now) }
        .task(id: moment) { await settle(moment.look) }
    }

    private func change(from old: Moment, to new: Moment) {
        defer { seenLandings = new.landings }
        guard old != new else { return }
        scene.change(to: new.look, from: old.look, landing: new.landings != seenLandings, reduceMotion: reduceMotion, at: .now)
    }

    private func settle(_ look: DictationGlowLook) async {
        guard look == .off || look == .drained else { return settled = false }
        if let landed = scene.landed {
            settled = false
            try? await Task.sleep(for: .seconds(max(0, DictationArrival.length - Date.now.timeIntervalSince(landed)) + 0.05))
            guard !Task.isCancelled else { return }
            scene.landingEnded(reduceMotion: reduceMotion)
            settled = true
            return
        }
        // Nothing showing to fade, as when the composer first appears.
        guard scene.morph.form(at: .now).opacity > 0.01 else { return settled = true }
        settled = false
        try? await Task.sleep(for: .seconds(scene.morph.length + 0.1))
        settled = !Task.isCancelled
    }

    private func hear(_ level: Float) {
        // Stopped, it is drawn as it was: the voice it showed then stays.
        guard scene.stopped == nil else { return }
        let now = Date.now
        let open = VoiceGate.open(level)
        // A room under the gate, with the light already down, changes nothing: no redraw of the view for its hum.
        if open > 0 || voice.value(at: now) > 0.001 { voice.aim(open, at: now) }
        if open > 0 { lastVoice = now }
        let over = now.timeIntervalSince(lastVoice) < 1
        if over != speaking { speaking = over }
    }

    /// Reduce Motion: the look's own form at once, the voice in steps, faded between rather than moved.
    private func still(_ look: DictationGlowLook, palette: DictationGlowPalette, lowPower: Bool) -> some View {
        let form = DictationGlowForm.of(look, reduceMotion: true, after: scene.morph.to)
        let shown = Still(look: look, level: look == .listening ? VoiceGate.stepped(VoiceGate.open(dictation.level)) : 0)
        return canvas(DictationGlowLight(form: form, voice: shown.level, time: 0, beam: DictationBeam(), palette: palette, radius: radius,
                                         dark: scheme == .dark, lowPower: lowPower))
            .id(shown)
            .transition(.opacity)
            .animation(Motion.smooth(true), value: shown)
    }

    private struct Still: Hashable {
        let look: DictationGlowLook
        let level: Double
    }

    /// Flattened on the GPU: drawn by the processor, its strokes and gradients cost a phone's battery every frame.
    private func canvas(_ light: DictationGlowLight) -> some View {
        Canvas { context, size in light.draw(in: &context, size: size) }
            .drawingGroup()
    }

    /// Seconds on a clock that wraps every hour, so the light's waves keep their precision.
    static func clock(_ date: Date) -> Double { date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) }
}

/// The glow's colours, from the call orb's so the two are one family: the accent in the middle and its neighbours about
/// 35° round either side, with a near-white for the hottest light on a dark card. On a light one,
/// where light added to light wouldn't show, the accent itself laid on as a tint, its neighbours turned the same way.
struct DictationGlowPalette: Equatable {
    var left: SIMD4<Double>
    var middle: SIMD4<Double>
    var right: SIMD4<Double>
    /// Its hottest light, at the top of its crest.
    var core: SIMD4<Double>
    /// The card's edge, lit.
    var edge: SIMD4<Double>
    var grey: SIMD4<Double>

    /// How far round its neighbours stand, in radians of hue.
    static let spread = 0.6

    init(accent: Accent, dark: Bool) {
        let palettes = CallOrbPalettes.of(accent)
        let orb = palettes.accent
        if dark {
            // The orb's light turned each way, let a little toward its pale rim so a bar of them doesn't glare.
            left = CallOrbColor.mix(Self.turned(orb.glow, by: -Self.spread), orb.rim, by: 0.2)
            middle = CallOrbColor.mix(orb.glow, orb.rim, by: 0.1)
            right = CallOrbColor.mix(Self.turned(orb.glow, by: Self.spread), orb.rim, by: 0.2)
            core = orb.core + (SIMD4(1, 1, 1, 1) - orb.core) * 0.55
            edge = orb.rim
            grey = palettes.grey.rim
        } else {
            let base = Self.rgba(accent.uiColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)))
            left = Self.turned(base, by: -Self.spread)
            middle = base
            right = Self.turned(base, by: Self.spread)
            core = base
            edge = base
            grey = Self.rgba(UIColor.systemGray.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)))
        }
    }

    private static var made: [String: DictationGlowPalette] = [:]

    static func of(_ accent: Accent, dark: Bool) -> Self {
        let key = "\(accent.rawValue)-\(dark)"
        if let palette = made[key] { return palette }
        let palette = Self(accent: accent, dark: dark)
        made[key] = palette
        return palette
    }

    /// Toward grey by `amount`, as the orb drains: by lightness, colourfulness and hue, so it greys without turning.
    func drained(_ amount: Double) -> Self {
        guard amount > 0.001 else { return self }
        var palette = self
        for path in [\Self.left, \.middle, \.right, \.core, \.edge] {
            palette[keyPath: path] = CallOrbColor.mix(self[keyPath: path], grey, by: amount)
        }
        return palette
    }

    /// The same lightness and colourfulness a hue turned by `radians`; a grey stays grey.
    /// A vivid colour turned can fall outside what a screen shows, and clipping it back turns it back too: it gives up
    /// a little colourfulness instead, until what comes back is the colour asked for.
    static func turned(_ color: SIMD4<Double>, by radians: Double) -> SIMD4<Double> {
        let lch = CallOrbColor.lch(color)
        var chroma = lch.y
        var rgb = CallOrbColor.srgb(fromLCh: SIMD3(lch.x, chroma, lch.z + radians))
        for _ in 0..<60 where abs(CallOrbColor.lch(SIMD4(rgb, 1)).y - chroma) > 0.004 {
            chroma *= 0.96
            rgb = CallOrbColor.srgb(fromLCh: SIMD3(lch.x, chroma, lch.z + radians))
        }
        return SIMD4(rgb, color.w)
    }

    /// In sRGB's range: a system colour defined wider than it reads below 0 or above 1 there.
    private static func rgba(_ color: UIColor) -> SIMD4<Double> {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return SIMD4(Double(red), Double(green), Double(blue), Double(alpha)).clamped(lowerBound: .zero, upperBound: .one)
    }
}

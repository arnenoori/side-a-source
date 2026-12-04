import SideAProtocol
import SideARemoteKit
import SideARemoteShared
import SwiftUI
import UIKit

enum DictationGlowLook: Hashable {
    case off
    case listening
    case processing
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

struct DictationGlowForm: Hashable {
    var opacity = 0.0
    var bloom = 0.0
    var width = 0.7
    var lift = 0.32
    var glow = 0.55
    var sweep = 0.0
    var drain = 0.0

    static func of(_ look: DictationGlowLook, reduceMotion: Bool, after previous: Self = Self()) -> Self {
        var form = previous
        switch look {
        case .listening:
            form = Self(opacity: 1, bloom: 1, width: 0.7, lift: 0.32, glow: 0.55)
        case .processing where reduceMotion:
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

    mutating func go(to form: DictationGlowForm, at date: Date, over length: TimeInterval = CallOrbMorph.length) {
        guard form != to else { return }
        from = self.form(at: date)
        to = form
        since = date
        self.length = length
    }
}

struct DictationGlowScene: Hashable {
    static let stop: TimeInterval = 0.2

    private(set) var morph = DictationGlowMorph(DictationGlowForm())
    private(set) var working = Date.distantPast
    private(set) var landed: Date?
    private(set) var stopped: Date?
    private(set) var clearTo: CGFloat = 0
    private(set) var clearFrom: CGFloat?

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
            morph.go(to: DictationGlowForm.of(look, reduceMotion: reduceMotion, after: morph.form(at: date)), at: date, over: Self.stop)
        }
    }

    mutating func retune(_ look: DictationGlowLook, reduceMotion: Bool, at date: Date) {
        morph.go(to: DictationGlowForm.of(look, reduceMotion: reduceMotion, after: morph.to), at: date)
    }

    mutating func landingEnded(reduceMotion: Bool) {
        morph = DictationGlowMorph(DictationGlowForm.of(.off, reduceMotion: reduceMotion, after: morph.to))
        landed = nil
    }

    mutating func measure(clearTo: CGFloat, clearFrom: CGFloat?, look: DictationGlowLook) {
        if let clearFrom { self.clearFrom = clearFrom }
        guard clearTo > 0, stopped == nil, landed == nil, look == .listening || look == .processing else { return }
        self.clearTo = clearTo
    }
}

enum VoiceGate {
    static let floor: Float = 0.22
    static let full: Float = 0.85

    static func open(_ level: Float) -> Double { Double(min(1, max(0, (level - floor) / (full - floor)))) }

    static func stepped(_ open: Double) -> Double { (min(1, max(0, open)) * 3).rounded(.up) / 3 }
}

struct DictationVoiceFollower: Hashable {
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

enum DictationArrival {
    static let length: TimeInterval = 0.55

    static func progress(_ seconds: Double) -> Double {
        let linear = min(1, max(0, seconds / length))
        return linear * linear * (3 - 2 * linear)
    }

    static func alpha(of index: Int, in count: Int, at progress: Double) -> Double {
        let (front, feather) = front(count, at: progress)
        return min(1, max(0, (front - Double(index)) / feather))
    }

    static func caret(in count: Int, at progress: Double) -> Int {
        let (front, feather) = front(count, at: progress)
        return min(count, max(0, Int((front - feather / 2).rounded())))
    }

    private static func front(_ count: Int, at progress: Double) -> (front: Double, feather: Double) {
        let feather = min(16, max(4, Double(count) / 4))
        return (progress * (Double(count) + feather), feather)
    }
}

struct DictationLanding: Equatable {
    let id: Int
    let range: NSRange
}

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

struct DictationGlow: View {
    let dictation: Dictation
    let radius: CGFloat
    var clearTo: CGFloat = 0
    var clearFrom: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    /// `Color.accentColor` resolves to the asset's blue, not the tint the user picked.
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @State private var voice = DictationVoiceFollower()
    @State private var scene = DictationGlowScene()
    @State private var settled = true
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
                let quick = scene.landed != nil || scene.stopped != nil
                let rate = Self.framesPerSecond(quick ? .processing : look, speaking: speaking, lowPower: lowPower)
                TimelineView(.animation(minimumInterval: 1 / rate, paused: scenePhase != .active || !onScreen)) { context in
                    let frame = scene.frame(at: context.date, voice: voice)
                    canvas(DictationGlowLight(form: frame.form, voice: frame.voice, time: frame.time, beam: frame.beam, palette: palette,
                                              radius: radius, dark: scheme == .dark, lowPower: lowPower))
                }
                // Disable inherited animations; the morph already animates the glow.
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
        guard scene.morph.form(at: .now).opacity > 0.01 else { return settled = true }
        settled = false
        try? await Task.sleep(for: .seconds(scene.morph.length + 0.1))
        settled = !Task.isCancelled
    }

    private func hear(_ level: Float) {
        guard scene.stopped == nil else { return }
        let now = Date.now
        let open = VoiceGate.open(level)
        if open > 0 || voice.value(at: now) > 0.001 { voice.aim(open, at: now) }
        if open > 0 { lastVoice = now }
        let over = now.timeIntervalSince(lastVoice) < 1
        if over != speaking { speaking = over }
    }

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

    // Rasterize on the GPU to avoid CPU drawing every frame.
    private func canvas(_ light: DictationGlowLight) -> some View {
        Canvas { context, size in light.draw(in: &context, size: size) }
            .drawingGroup()
    }

    static func clock(_ date: Date) -> Double { date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) }
}

struct DictationGlowPalette: Equatable {
    var left: SIMD4<Double>
    var middle: SIMD4<Double>
    var right: SIMD4<Double>
    var core: SIMD4<Double>
    var edge: SIMD4<Double>
    var grey: SIMD4<Double>

    static let spread = 0.6

    init(accent: Accent, dark: Bool) {
        let palettes = CallOrbPalettes.of(accent)
        let orb = palettes.accent
        if dark {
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

    func drained(_ amount: Double) -> Self {
        guard amount > 0.001 else { return self }
        var palette = self
        for path in [\Self.left, \.middle, \.right, \.core, \.edge] {
            palette[keyPath: path] = CallOrbColor.mix(self[keyPath: path], grey, by: amount)
        }
        return palette
    }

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

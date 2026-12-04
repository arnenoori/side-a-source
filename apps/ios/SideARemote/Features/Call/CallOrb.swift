import SideARemoteShared
import SwiftUI
import UIKit

struct CallOrb: View {
    let look: CallOrbLook
    let levels: CallLevels
    var hueTurn = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// `Color.accentColor` mixed into a gradient resolves to the asset's blue, not the tint the user picked.
    @AppStorage(Accent.key, store: SharedStorage.defaults) private var accent = Accent.blue
    @State private var driver = CallOrbDriver()
    @State private var settled = false
    @State private var onScreen = true
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var hot = CallOrbPacing.hot(ProcessInfo.processInfo.thermalState)
    private let gpu = CallOrbGPU.shared

    static let briskRate: Double = 60
    static let calmRate: Double = 30

    static func framesPerSecond(_ look: CallOrbLook, lowPower: Bool) -> Double { look.brisk && !lowPower ? briskRate : calmRate }

    private var pacing: CallOrbPacing {
        CallOrbPacing(look: look, reduceMotion: reduceMotion, active: scenePhase == .active, settled: settled, onScreen: onScreen, lowPower: lowPower,
                      hot: hot)
    }

    var body: some View {
        let palettes = CallOrbPalettes.of(accent, turn: hueTurn)
        let pacing = pacing
        let path = CallOrbPath.choose(gpu.stage, canvasAsked: CallOrbDebug.canvas)
        ZStack {
            switch path {
            case .shader:
                CallOrbShaderView(driver: driver, look: look, palettes: palettes, pacing: pacing, still: reduceMotion)
                    .transition(.opacity)
            case .canvas:
                TimelineView(.animation(minimumInterval: 1 / pacing.framesPerSecond, paused: !pacing.running)) { context in
                    CallOrbDrawing(frame: driver.frame(at: context.date, look: look, still: reduceMotion), palettes: palettes)
                }
                .transition(.opacity)
            }
        }
        // Disable inherited animations so only a rendering-path change cross-fades the orb.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: path)
        .transaction { $0.animation = nil }
        .aspectRatio(1, contentMode: .fit)
        .onChange(of: levels, initial: true) { driver.aim(levels) }
        .onChange(of: look) { old, new in driver.go(from: old, to: new, at: .now) }
        .task(id: look) {
            settled = false
            guard look.still else { return }
            try? await Task.sleep(for: .seconds(CallOrbMorph.length + 0.1))
            settled = !Task.isCancelled
        }
        .task {
            gpu.prepare()
            for await _ in NotificationCenter.default.notifications(named: .NSProcessInfoPowerStateDidChange).map({ _ in () }) {
                lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }
        .task {
            for await _ in NotificationCenter.default.notifications(named: ProcessInfo.thermalStateDidChangeNotification).map({ _ in () }) {
                hot = CallOrbPacing.hot(ProcessInfo.processInfo.thermalState)
            }
        }
        .onScrollVisibilityChange(threshold: 0.01) { onScreen = $0 }
    }
}

// A frame reads this reference without invalidating the enclosing view; clamp elapsed time after pauses.
final class CallOrbDriver {
    nonisolated deinit {}

    private var heard = CallLevels.silent
    private var you = CallOrbSwell()
    private var voice = CallOrbSwell()
    private var morph: CallOrbMorph?
    private var clock: Date?
    private var lastFrame: Date?
    let phase: Double

    init(phase: Double = .random(in: 0..<600)) {
        self.phase = phase
    }

    func aim(_ levels: CallLevels) {
        heard = levels
    }

    func go(from old: CallOrbLook, to new: CallOrbLook, at date: Date) {
        var next = morph ?? CallOrbMorph(old)
        next.go(to: new, at: clock ?? date)
        morph = next
    }

    func frame(at date: Date, look: CallOrbLook, still: Bool) -> CallOrbFrame {
        let time = (date.timeIntervalSinceReferenceDate + phase).truncatingRemainder(dividingBy: 3600)
        if still { return CallOrbFrame(form: look.form, you: look.rest.you, voice: look.rest.voice, time: look.rest.time) }
        let seconds = tick(to: date)
        #if DEBUG
        if let cycled = CallOrbDebug.cycle(at: clock ?? date) {
            you.follow(cycled.you, for: seconds)
            voice.follow(cycled.voice, for: seconds)
            return CallOrbFrame(form: cycled.form, you: you.value, voice: voice.value, time: time)
        }
        #endif
        you.follow(min(1, max(0, Double(heard.you))), for: seconds)
        voice.follow(min(1, max(0, Double(heard.voice))), for: seconds)
        let morph = morph ?? CallOrbMorph(look)
        return CallOrbFrame(form: morph.form(at: clock ?? date), you: you.value, voice: voice.value, time: time)
    }

    private func tick(to date: Date) -> Double {
        guard let clock, let lastFrame else {
            self.clock = date
            lastFrame = date
            return 0
        }
        let seconds = min(max(date.timeIntervalSince(lastFrame), 0), CallOrbSwell.longest)
        self.clock = clock.addingTimeInterval(seconds)
        self.lastFrame = max(lastFrame, date)
        return seconds
    }
}

struct CallOrbFrame {
    var form: CallOrbForm
    var you: Double
    var voice: Double
    var time: Double

    static let restingTime = 13.0
}

struct CallOrbPalettes: Equatable {
    let accent: CallOrbPalette
    let amber: CallOrbPalette
    let grey: CallOrbPalette

    init(accent: UIColor) {
        self.accent = CallOrbPalette(accent)
        amber = CallOrbPalette(UIColor(named: "Amber") ?? .systemOrange, spread: 0.35, depth: 0.5)
        grey = CallOrbPalette(UIColor(red: 0.5, green: 0.52, blue: 0.6, alpha: 1))
    }

    private static var made: [String: CallOrbPalettes] = [:]

    static func of(_ accent: Accent, turn: Double = 0) -> CallOrbPalettes {
        let key = "\(accent.rawValue) \(Int((turn * 1000).rounded()))"
        if let palettes = made[key] { return palettes }
        let palettes = CallOrbPalettes(accent: turn == 0 ? accent.uiColor : turned(accent.uiColor, by: turn))
        made[key] = palettes
        return palettes
    }

    static func turned(_ color: UIColor, by turn: Double) -> UIColor {
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let shifted = (Double(hue) + turn).truncatingRemainder(dividingBy: 1)
        let wheel = shifted < 0 ? shifted + 1 : shifted
        var fromRed = abs(wheel * 360 - 8)
        if fromRed > 180 { fromRed = 360 - fromRed }
        let red = max(0, 1 - fromRed / 30)
        return UIColor(hue: wheel, saturation: Double(saturation) * (1 - 0.38 * red), brightness: brightness, alpha: alpha)
    }

    func blend(_ form: CallOrbForm) -> CallOrbPalette {
        accent.mixed(with: amber, by: form.warm).mixed(with: grey, by: form.drain).paled(by: 0.45 * form.pale)
    }
}

struct CallOrbPalette: Equatable {
    var mesh: [SIMD4<Double>]
    var glow: SIMD4<Double>
    var rim: SIMD4<Double>
    var core: SIMD4<Double>
    var turn: [SIMD4<Double>]
    var limb: SIMD4<Double>

    init(_ color: UIColor, spread: Double = 1, depth: Double = 1) {
        let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        resolved.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        func shade(_ turn: Double, _ saturate: Double, _ brighten: Double) -> SIMD4<Double> {
            let shifted = (Double(hue) + turn * spread + 1).truncatingRemainder(dividingBy: 1)
            return Self.rgba(UIColor(hue: shifted, saturation: min(1, Double(saturation) * saturate), brightness: min(1, Double(brightness) * brighten), alpha: 1))
        }
        let deeper: Double = CallOrbColor.lch(shade(0.06, 1, 1)).x < CallOrbColor.lch(shade(-0.06, 1, 1)).x ? 1 : -1
        let light = shade(0.005, 0.55, 1.05), bright = shade(0, 0.8, 0.92), middle = shade(0, 0.95, 1 - 0.2 * depth)
        let deep = shade(0.03 * deeper, 1, 1 - 0.36 * depth)
        mesh = [bright, deep, middle,
                middle, light, deep,
                deep, middle, bright]
        glow = shade(0, 1, 1.05)
        rim = shade(-0.02 * deeper, 0.45, 1.4)
        core = shade(-0.025 * deeper, 0.28, 1.5)
        turn = [shade(0.1, 0.9, 1.2), shade(-0.08, 0.75, 1.3)]
        limb = shade(0.06 * deeper, 1, 1 - 0.5 * depth)
    }

    private init(mesh: [SIMD4<Double>], glow: SIMD4<Double>, rim: SIMD4<Double>, core: SIMD4<Double>, turn: [SIMD4<Double>], limb: SIMD4<Double>) {
        self.mesh = mesh; self.glow = glow; self.rim = rim; self.core = core; self.turn = turn; self.limb = limb
    }

    func mixed(with other: CallOrbPalette, by amount: Double) -> CallOrbPalette {
        guard amount > 0 else { return self }
        guard amount < 1 else { return other }
        func mix(_ a: SIMD4<Double>, _ b: SIMD4<Double>) -> SIMD4<Double> { CallOrbColor.mix(a, b, by: amount) }
        return CallOrbPalette(mesh: zip(mesh, other.mesh).map(mix), glow: mix(glow, other.glow), rim: mix(rim, other.rim), core: mix(core, other.core),
                              turn: zip(turn, other.turn).map(mix), limb: mix(limb, other.limb))
    }

    func paled(by amount: Double) -> CallOrbPalette {
        guard amount > 0 else { return self }
        let white = SIMD4<Double>(1, 1, 1, 1)
        func pale(_ color: SIMD4<Double>) -> SIMD4<Double> { color + (white - color) * amount }
        return CallOrbPalette(mesh: mesh.map(pale), glow: glow + (white - glow) * amount * 0.4, rim: rim, core: pale(core), turn: turn.map(pale),
                              limb: limb + (white - limb) * amount * 0.35)
    }

    static func color(_ rgba: SIMD4<Double>, opacity: Double = 1) -> Color {
        Color(.sRGB, red: rgba.x, green: rgba.y, blue: rgba.z, opacity: rgba.w * min(1, max(0, opacity)))
    }

    private static func rgba(_ color: UIColor) -> SIMD4<Double> {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return SIMD4(Double(red), Double(green), Double(blue), Double(alpha))
    }
}

private struct CallOrbDrawing: View {
    let frame: CallOrbFrame
    let palettes: CallOrbPalettes

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let light = CallOrbLight(frame: frame, palette: palettes.blend(frame.form), side: side)
            Canvas { context, size in light.draw(in: &context, size: size) }
                .frame(width: side * CallOrbScene.reach, height: side * CallOrbScene.reach)
                .opacity(frame.form.opacity)
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

struct CallOrbLight {
    let frame: CallOrbFrame
    let palette: CallOrbPalette
    let side: CGFloat

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let form = frame.form
        let time = frame.time
        let you = frame.you * form.youGain
        let voice = frame.voice * form.voiceGain
        let breathing = min(1, 2 * form.life) * (0.5 + 0.5 * sin(time * 1.8))
        let breath = form.breath * breathing
        let calling = form.beacon * pow(0.5 + 0.5 * sin(time * 1.6), 2)
        let gathering = form.forming * (0.5 + 0.5 * sin(time * 1.4))
        let steady = 1 - form.flicker * (1 - Self.unsteady(time))
        let radius = side * 0.35 * form.size * (1 + 0.18 * voice + 0.1 * you + 0.03 * breath)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)

        let strength = min(0.95, form.glow * (1.2 + 0.45 * breathing + 0.7 * calling + 0.8 * gathering) + 0.6 * voice + 0.4 * you) * steady
        let reach = max(0.25, form.halo * (1 + 0.12 * breathing + 0.5 * voice + 0.3 * you + 0.4 * calling))
        glow(&context, center: center, radius: radius, strength: strength, reach: reach, room: min(size.width, size.height) / 2)

        var body = context
        body.opacity = 0.72 + 0.28 * steady
        body.translateBy(x: center.x, y: center.y)
        inside(&body, radius: radius, steady: steady, you: you, voice: voice, breathing: breathing)
    }

    private func glow(_ context: inout GraphicsContext, center: CGPoint, radius: CGFloat, strength: Double, reach: Double, room: CGFloat) {
        guard strength > 0.005, radius > 0 else { return }
        let step = min(0.38 * reach, (room / radius - 1) / 5)
        let end = 1 + step * 5
        var stops: [Gradient.Stop] = [.init(color: CallOrbPalette.color(palette.glow, opacity: strength), location: 0),
                                      .init(color: CallOrbPalette.color(palette.glow, opacity: strength), location: 0.9 / end)]
        for steps in [0.0, 0.5, 1, 1.6, 2.3, 3.1, 3.9, 4.5] {
            stops.append(.init(color: CallOrbPalette.color(palette.glow, opacity: strength * exp(-steps) * CallOrbScene.haloFade(steps)), location: (1 + step * steps) / end))
        }
        stops.append(.init(color: CallOrbPalette.color(palette.glow, opacity: 0), location: 1))
        let outer = radius * end
        let disc = outer + 4
        context.fill(Path(ellipseIn: CGRect(x: center.x - disc, y: center.y - disc, width: disc * 2, height: disc * 2)),
                     with: .radialGradient(Gradient(stops: stops), center: center, startRadius: 0, endRadius: outer))
    }

    private func inside(_ context: inout GraphicsContext, radius: CGFloat, steady: Double, you: Double, voice: Double, breathing: Double) {
        let form = frame.form
        let time = frame.time
        let disc = { (reach: CGFloat) in Path(ellipseIn: CGRect(x: -reach, y: -reach, width: reach * 2, height: reach * 2)) }
        context.drawLayer { layer in
            var turning = layer
            turning.rotate(by: .radians(time * 0.22))
            let span = radius * 1.25
            turning.fill(Path(CGRect(x: -span, y: -span, width: span * 2, height: span * 2)),
                         with: .style(MeshGradient(width: 3, height: 3, points: Self.points(time: time, life: form.life),
                                                   colors: palette.mesh.map { CallOrbPalette.color($0) })))
            layer.blendMode = .plusLighter
            let pulse = 0.5 + 0.5 * sin(time * 2.2)
            let core = min(1, (form.core * (0.5 + 0.3 * breathing) + 0.4 * you + 0.42 * voice + form.spin * 0.3 * pulse) * steady)
            if core > 0.01 {
                let color = palette.core
                layer.fill(disc(radius), with: .radialGradient(Gradient(stops: [
                    .init(color: CallOrbPalette.color(color, opacity: core), location: 0),
                    .init(color: CallOrbPalette.color(color, opacity: 0.62 * core), location: 0.3),
                    .init(color: CallOrbPalette.color(color, opacity: 0.3 * core), location: 0.6),
                    .init(color: CallOrbPalette.color(color, opacity: 0.12 * core), location: 0.85),
                    .init(color: CallOrbPalette.color(color, opacity: 0), location: 1),
                ]), center: .zero, startRadius: 0, endRadius: radius))
            }
            layer.blendMode = .screen
            clouds(&layer, radius: radius)
            if form.spin > 0.01 { turn(&layer, radius: radius) }
            layer.blendMode = .destinationIn
            let melt = (8 + 34 * form.soft) / max(radius, 1)
            let inner = max(0.25, 1 - 0.6 * melt), outer = 1 + 0.4 * melt
            let feather = radius * outer
            layer.fill(Path(CGRect(x: -span * 1.5, y: -span * 1.5, width: span * 3, height: span * 3)), with: .radialGradient(Gradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: inner / outer),
                .init(color: .black.opacity(0.86), location: (inner + (outer - inner) * 0.25) / outer),
                .init(color: .black.opacity(0.55), location: (inner + (outer - inner) * 0.5) / outer),
                .init(color: .black.opacity(0.2), location: (inner + (outer - inner) * 0.75) / outer),
                .init(color: .black.opacity(0), location: 1),
            ]), center: .zero, startRadius: 0, endRadius: feather))
        }
        let rim = min(1, 0.42 * form.rim * (1 - 0.85 * form.voiceGain)) * steady * (1 - 0.6 * form.soft)
        guard rim > 0.01 else { return }
        context.blendMode = .plusLighter
        let past = 1 + 0.5 * (8 + 34 * form.soft) / max(radius, 1)
        let edge = radius * past
        func at(_ location: Double) -> Double { location / past }
        context.fill(disc(edge), with: .radialGradient(Gradient(stops: [
            .init(color: CallOrbPalette.color(palette.rim, opacity: 0), location: at(0.3)),
            .init(color: CallOrbPalette.color(palette.rim, opacity: 0.18 * rim), location: at(0.55)),
            .init(color: CallOrbPalette.color(palette.rim, opacity: 0.45 * rim), location: at(0.72)),
            .init(color: CallOrbPalette.color(palette.rim, opacity: 0.78 * rim), location: at(0.85)),
            .init(color: CallOrbPalette.color(palette.rim, opacity: rim), location: at(0.94)),
            .init(color: CallOrbPalette.color(palette.rim, opacity: 0.6 * rim), location: at(1)),
            .init(color: CallOrbPalette.color(palette.rim, opacity: 0.15 * rim), location: at((1 + past) / 2)),
            .init(color: CallOrbPalette.color(palette.rim, opacity: 0), location: 1),
        ]), center: .zero, startRadius: 0, endRadius: edge))
    }

    private func clouds(_ context: inout GraphicsContext, radius: CGFloat) {
        let form = frame.form
        let opacity = 0.18 + 0.42 * form.life
        let color = palette.mesh[4]
        let width = radius * 0.55
        for index in 0..<2 {
            let time = frame.time
            let turn = time * (index == 0 ? 0.75 : -0.62) + Double(index) * 2.4
            let out = radius * (0.38 + 0.12 * sin(time * (index == 0 ? 0.9 : 0.7) + Double(index)))
            var cloud = context
            cloud.translateBy(x: out * cos(turn), y: out * sin(turn))
            cloud.rotate(by: .radians(turn * 0.6 + Double(index) * 1.3))
            cloud.scaleBy(x: 1.8, y: 1)
            cloud.fill(Path(ellipseIn: CGRect(x: -width, y: -width, width: width * 2, height: width * 2)),
                       with: .radialGradient(Self.soft(color, opacity: opacity), center: .zero, startRadius: 0, endRadius: width))
        }
    }

    private func turn(_ context: inout GraphicsContext, radius: CGFloat) {
        let form = frame.form
        let width = radius * 0.42
        for (index, color) in palette.turn.enumerated() {
            let angle = frame.time * 0.9 + Double(index) * .pi
            var drift = context
            drift.translateBy(x: radius * 0.52 * cos(angle), y: radius * 0.52 * sin(angle))
            drift.rotate(by: .radians(angle + .pi / 2))
            drift.scaleBy(x: 1.7, y: 1)
            drift.fill(Path(ellipseIn: CGRect(x: -width, y: -width, width: width * 2, height: width * 2)),
                       with: .radialGradient(Self.soft(color, opacity: min(1, form.spin)), center: .zero, startRadius: 0, endRadius: width))
        }
    }

    private static func soft(_ color: SIMD4<Double>, opacity: Double) -> Gradient {
        Gradient(stops: [0, 0.2, 0.4, 0.6, 0.8, 1].map { location in
            let fall = 0.5 + 0.5 * cos(.pi * location)
            return .init(color: CallOrbPalette.color(color, opacity: opacity * fall), location: location)
        })
    }

    static func unsteady(_ time: Double) -> Double {
        let wave = 0.5 * sin(time * 1.3) + 0.3 * sin(time * 3.7 + 1) + 0.2 * sin(time * 7.9 + 2)
        return min(1, max(0.3, 0.68 + 0.42 * wave))
    }

    private static func points(time: Double, life: Double) -> [SIMD2<Float>] {
        let clock = Float(time)
        let drift = Float(0.06 + 0.16 * life)
        let slide = drift * 0.7
        return [
            SIMD2(0, 0), SIMD2(0.5 + slide * sin(clock * 0.81), 0), SIMD2(1, 0),
            SIMD2(0, 0.5 + slide * cos(clock * 0.7 + 1)), SIMD2(0.5 + drift * sin(clock * 0.92), 0.5 + drift * cos(clock * 0.74 + 2)),
            SIMD2(1, 0.5 + slide * sin(clock * 0.86 + 3)),
            SIMD2(0, 1), SIMD2(0.5 + slide * cos(clock * 0.66 + 4), 1), SIMD2(1, 1),
        ]
    }
}

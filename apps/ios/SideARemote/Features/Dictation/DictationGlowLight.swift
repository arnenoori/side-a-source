import SwiftUI

/// Where the beam is: the stretch of edge the bar leaves it, and its clock.
struct DictationBeam {
    /// From the card's leading edge, how far the controls and words in the bar reach.
    var clearTo: CGFloat = 0
    /// From the card's leading edge, where the bar's own trailing controls begin, if known.
    var clearFrom: CGFloat?
    /// Seconds since it began working.
    var working: Double = 0
    /// Seconds since the words came in, while they are coming in.
    var landed: Double?
    /// Whether it is rubbed out where the bar's controls stand either side: for a beam, from the moment it starts to gather.
    var keepsClear = false

    /// A sweep out and back.
    static let period = 2.4
}

/// One frame of the glow, drawn inside the card's rounded shape: a mound of light standing on the bottom edge in the
/// accent and its neighbouring hues, drifting past one another, under a bright crest whose height is the voice and whose
/// top is the hottest light; and the edge under it lit, following the corners up and fading. On a dark card the light is
/// added; on a light one it is laid on as a tint, its body lower and fainter and its crest and edge as strong.
struct DictationGlowLight {
    let form: DictationGlowForm
    /// The voice, gated and eased, 0 to 1.
    let voice: Double
    /// Seconds, for the slow drift and the breath.
    let time: Double
    let beam: DictationBeam
    let palette: DictationGlowPalette
    let radius: CGFloat
    let dark: Bool
    /// One colour instead of three, and no light feathered up from the edge.
    let lowPower: Bool

    private struct Mound {
        let center: CGFloat
        let width: CGFloat
        let height: CGFloat
        let strength: Double
    }

    func draw(in context: inout GraphicsContext, size: CGSize) {
        let arriving = beam.landed.map(DictationArrival.progress)
        // Gone as the last of the words arrives.
        let fade = arriving.map { 1 - Self.smooth(($0 - 0.55) / 0.45) } ?? 1
        let opacity = form.opacity * fade
        guard opacity > 0.003, size.width > 0, size.height > 0 else { return }
        let card = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: radius, style: .continuous)
        context.clip(to: card)
        // On a light card, added light would vanish into it: there it is a tint.
        context.blendMode = dark ? .plusLighter : .normal
        guard beam.keepsClear else {
            context.opacity = opacity
            return paint(&context, size: size, card: card, arriving: arriving)
        }
        // Drawn on a layer of its own whose ends, where the bar's controls stand, are rubbed out softly before it is laid
        // on: whatever shape it is in, no light shows behind them.
        context.drawLayer { layer in
            layer.blendMode = dark ? .plusLighter : .normal
            layer.opacity = opacity
            paint(&layer, size: size, card: card, arriving: arriving)
            layer.opacity = 1
            layer.blendMode = .destinationOut
            layer.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(Self.ends(width: size.width, beam: beam),
                                                                                       startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0)))
        }
    }

    private func paint(_ context: inout GraphicsContext, size: CGSize, card: Path, arriving: Double?) {
        let colors = palette.drained(form.drain)
        let voice = voice * form.bloom
        // On a light card it keeps low, under the clock and the words in the bar.
        let reach = min(size.height, 110) * (dark ? 0.8 : 0.5)
        // A slow swell with nobody talking, so an open line never looks switched off.
        let breath = 0.5 + 0.5 * sin(time * 1.3)
        let height = reach * (form.lift * (0.8 + 0.4 * breath) + 0.85 * voice)
        let strength = min(1, form.glow * (0.8 + 0.2 * breath) + 0.75 * voice)
        let center = Self.center(width: size.width, radius: radius, half: size.width * form.width / 2, sweep: form.sweep, beam: beam, arriving: arriving)
        let drift = size.width * 0.025 * (1 - form.sweep) * sin(time * 0.45)
        let mound = Mound(center: center + drift, width: size.width * (form.width + 0.14 * voice), height: height, strength: strength)
        body(&context, size: size, mound: mound, colors: colors)
        crest(&context, size: size, mound: mound, colors: colors)
        edge(&context, size: size, card: card, mound: mound, colors: colors)
    }

    /// Where the light's middle is. Listening, the card's middle. Working, it sets out from there and sweeps the stretch of
    /// edge clear of the bar's controls and words and short of where the mic and the round button stand, so it never sits
    /// behind them. Once the words are in, it carries on from wherever it was to the end of that stretch.
    static func center(width: CGFloat, radius: CGFloat, half: CGFloat, sweep: Double, beam: DictationBeam, arriving: Double? = nil) -> CGFloat {
        let middle = width / 2
        guard sweep > 0.001 else { return middle }
        let (low, high) = stretch(width: width, radius: radius, half: half, beam: beam)
        let mid = (low + high) / 2, reach = (high - low) / 2
        let start = min(max(middle, low), high)
        let phase = asin(min(1, max(-1, (start - mid) / reach)))
        func along(_ seconds: Double) -> CGFloat { mid + reach * sin(2 * .pi * seconds / DictationBeam.period + phase) }
        var x = along(beam.working)
        if let landed = beam.landed, let arriving {
            let from = along(beam.working - landed)
            x = from + (high - from) * arriving
        }
        return middle + (x - middle) * sweep
    }

    /// The beam's middle keeps most of its half-width past the leading controls and short of the trailing ones.
    static func stretch(width: CGFloat, radius: CGFloat, half: CGFloat, beam: DictationBeam) -> (low: CGFloat, high: CGFloat) {
        let high = max(radius + 24, min(width - radius, beam.clearFrom.map { $0 - half * 0.8 } ?? width))
        return (min(max(radius, beam.clearTo + half * 0.8), high - 24), high)
    }

    /// What is rubbed out of a beam: everything behind the leading controls, and once the words land and the bar's own row
    /// is back, behind the trailing ones; softly at their edges. Until then nothing stands at the trailing end to clear.
    static func ends(width: CGFloat, beam: DictationBeam) -> Gradient {
        let feather: CGFloat = 20
        func at(_ x: CGFloat) -> CGFloat { min(1, max(0, x / width)) }
        var leading: [CGFloat] = [at(beam.clearTo), at(beam.clearTo + feather)]
        let from = beam.landed == nil ? nil : beam.clearFrom
        var trailing: [CGFloat] = from.map { [at($0 - feather), at($0)] } ?? [1, 1]
        if leading[1] > trailing[0] {
            let meet = (leading[1] + trailing[0]) / 2
            leading[1] = meet
            trailing[0] = meet
        }
        let gone = Color.black, kept = Color.black.opacity(0)
        return Gradient(stops: [.init(color: gone, location: 0), .init(color: gone, location: min(leading[0], leading[1])),
                                .init(color: kept, location: leading[1]), .init(color: kept, location: trailing[0]),
                                .init(color: gone, location: max(trailing[0], trailing[1])), .init(color: gone, location: 1)])
    }

    // MARK: Parts

    /// The accent's haze with a plume of each neighbouring hue either side, each drifting sideways on its own slow clock so
    /// the colours move past one another as light through water does. As the beam gathers, they are drawn in to it.
    private func body(_ context: inout GraphicsContext, size: CGSize, mound: Mound, colors: DictationGlowPalette) {
        guard mound.height > 0.5 else { return }
        let gather = 1 - 0.75 * form.sweep, sway = 1 - form.sweep
        // On a light card the body is a wash under the crest, not a block over the bar.
        let body = dark ? 1 : 0.5
        let lobes = lowPower ? [Lobe(offset: 0, tall: 1, wide: 0.9, color: colors.middle, phase: 0, share: 0.6)]
            : [Lobe(offset: -0.24, tall: 0.95, wide: 0.5, color: colors.left, phase: 0, share: 0.5),
               Lobe(offset: 0, tall: 1.05, wide: 0.75, color: colors.middle, phase: 2.2, share: 0.55),
               Lobe(offset: 0.24, tall: 1, wide: 0.5, color: colors.right, phase: 4.1, share: 0.5)]
        for (index, lobe) in lobes.enumerated() {
            let wander = 0.17 * sin(time * (0.5 + 0.13 * Double(index)) + lobe.phase) * sway
            let x = mound.center + mound.width * (lobe.offset + wander) * gather
            let tall = mound.height * lobe.tall * (1 + 0.1 * sin(time * 0.9 + lobe.phase) * sway)
            ellipse(&context, at: CGPoint(x: x, y: size.height), wide: mound.width * lobe.wide / 2, tall: tall,
                    gradient: Self.haze(lobe.color, strength: mound.strength * lobe.share * body))
        }
    }

    /// The mound's top, a peak of light rather than a dome: a fine bright filament in a soft halo, strongest at the peak and
    /// gone well before the flanks reach the edge, its colours following the plumes under it; and at the peak the hottest
    /// light, near white on a dark card.
    private func crest(_ context: inout GraphicsContext, size: CGSize, mound: Mound, colors: DictationGlowPalette) {
        let height = mound.height * 0.72
        guard height > 0.5 else { return }
        let half = mound.width / 2, sway = 1 - form.sweep
        let shift = 0.09 * sin(time * 0.5) * sway
        var line = Path()
        var peak = CGPoint(x: mound.center, y: size.height)
        let steps = 24
        for step in 0...steps {
            let along = Double(step) / Double(steps) * 2 - 1
            // Leaning a little one way then the other, as a wave does.
            let rise = exp(-3 * along * along) * (1 - pow(along, 4)) * (1 + 0.12 * sin(.pi * along + time * 0.8) * sway)
            let point = CGPoint(x: mound.center + half * along, y: size.height - height * rise)
            if step == 0 { line.move(to: point) } else { line.addLine(to: point) }
            if point.y < peak.y { peak = point }
        }
        let hot = dark ? colors.core : colors.middle
        func shading(_ alpha: Double) -> GraphicsContext.Shading {
            let stops: [(Double, SIMD4<Double>, Double)] = [(0.18, colors.left, 0), (0.3 + shift, colors.left, 0.35), (0.42 + shift, colors.middle, 0.8),
                                                            (0.5 + shift, hot, 1), (0.58 + shift, colors.middle, 0.8), (0.7 + shift, colors.right, 0.35),
                                                            (0.82, colors.right, 0)]
            let gradient = Gradient(stops: stops.map { .init(color: CallOrbPalette.color($0.1, opacity: alpha * $0.2), location: $0.0) })
            return .linearGradient(gradient, startPoint: CGPoint(x: mound.center - half, y: 0), endPoint: CGPoint(x: mound.center + half, y: 0))
        }
        let alpha = min(1, mound.strength * (dark ? 0.9 : 0.8))
        context.stroke(line, with: shading(alpha * (dark ? 0.22 : 0.14)), style: StrokeStyle(lineWidth: 7, lineCap: .round, lineJoin: .round))
        context.stroke(line, with: shading(alpha), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        ellipse(&context, at: peak, wide: half * 0.16, tall: max(3, height * 0.3), gradient: Self.haze(hot, strength: mound.strength * (dark ? 0.5 : 0.25)))
    }

    /// The bottom edge, lit where the light stands and fading to either side and up round the corners: a fine line on the
    /// outline, and light feathered up from it to nothing.
    private func edge(_ context: inout GraphicsContext, size: CGSize, card: Path, mound: Mound, colors: DictationGlowPalette) {
        let alpha = min(1, mound.strength * (dark ? 0.8 : 0.75))
        let spread = mound.width * 0.8
        func across(_ alpha: Double) -> GraphicsContext.Shading {
            let gradient = Gradient(stops: [0, 0.2, 0.35, 0.5, 0.65, 0.8, 1].map { location in
                let fall = 0.5 + 0.5 * cos(.pi * (location - 0.5) * 2)
                return .init(color: CallOrbPalette.color(colors.edge, opacity: alpha * fall), location: location)
            })
            return .linearGradient(gradient, startPoint: CGPoint(x: mound.center - spread, y: 0), endPoint: CGPoint(x: mound.center + spread, y: 0))
        }
        let line = across(alpha)
        let whole = Path(CGRect(origin: .zero, size: size))
        context.drawLayer { layer in
            // Stroked on the outline and clipped to it, so half shows: a one-point line.
            layer.stroke(card, with: line, style: StrokeStyle(lineWidth: 2))
            layer.blendMode = .destinationIn
            let rise = min(radius * 1.6, size.height * 0.7)
            layer.fill(whole, with: .linearGradient(Gradient(colors: [.black.opacity(0), .black]), startPoint: CGPoint(x: 0, y: size.height - rise),
                                                   endPoint: CGPoint(x: 0, y: size.height)))
        }
        guard !lowPower else { return }
        // One soft ellipse standing on the edge: it falls off up and to the sides alike, so no band shows a hard top.
        ellipse(&context, at: CGPoint(x: mound.center, y: size.height), wide: spread, tall: min(12, size.height * 0.2),
                gradient: Self.haze(colors.edge, strength: alpha * 0.4))
    }

    /// One of the mound's colours: where it stands from the middle as a share of the mound's width, its height and
    /// width as shares of the mound's, and where on its own clock it starts.
    private struct Lobe {
        let offset: Double
        let tall: Double
        let wide: Double
        let color: SIMD4<Double>
        let phase: Double
        /// Its share of the glow's strength.
        let share: Double
    }

    // MARK: Shapes

    /// A radial gradient drawn out into an ellipse centred on `point`, `wide` across each way and `tall` each way up.
    private func ellipse(_ context: inout GraphicsContext, at point: CGPoint, wide: CGFloat, tall: CGFloat, gradient: Gradient) {
        guard wide > 0.5, tall > 0.5 else { return }
        var shape = context
        shape.translateBy(x: point.x, y: point.y)
        shape.scaleBy(x: wide / tall, y: 1)
        shape.fill(Path(ellipseIn: CGRect(x: -tall, y: -tall, width: tall * 2, height: tall * 2)),
                   with: .radialGradient(gradient, center: .zero, startRadius: 0, endRadius: tall))
    }

    /// Light falling off from its middle as a glow does, quickly and then slowly, to nothing at its edge with no corner on
    /// the way, so no ring shows where it ends.
    private static func haze(_ color: SIMD4<Double>, strength: Double) -> Gradient {
        Gradient(stops: [0, 0.15, 0.3, 0.45, 0.6, 0.75, 0.9, 1].map { location in
            let fall = exp(-2.6 * location * location) * (1 - pow(location, 6))
            return .init(color: CallOrbPalette.color(color, opacity: strength * fall), location: location)
        })
    }

    private static func smooth(_ value: Double) -> Double {
        let clamped = min(1, max(0, value))
        return clamped * clamped * (3 - 2 * clamped)
    }
}

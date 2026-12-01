import Foundation

/// Colours mixed the way the eye sees them, in Oklab, where equal steps look equal. A mix by red, green and blue dims
/// through the middle, and so does a straight line through Oklab between two hues far apart: blue to amber that way
/// passes a pale grey that reads as muted. Two colours alike in how colourful they are mix round the hue wheel instead,
/// their lightness moving steadily from one to the other and their colour held up all the way: blue to amber by violet
/// and rose, never through green. A colour draining to grey goes straight to it, its colour first.
enum CallOrbColor {
    /// `a` toward `b`, both sRGB with alpha; alpha mixes as it is.
    static func mix(_ a: SIMD4<Double>, _ b: SIMD4<Double>, by amount: Double) -> SIMD4<Double> {
        let from = oklab(SIMD3(linear(a.x), linear(a.y), linear(a.z))), to = oklab(SIMD3(linear(b.x), linear(b.y), linear(b.z)))
        var mixed = from + (to - from) * amount
        let fromChroma = (from.y * from.y + from.z * from.z).squareRoot(), toChroma = (to.y * to.y + to.z * to.z).squareRoot()
        let duller = min(fromChroma, toChroma), richer = max(fromChroma, toChroma)
        if richer > 0.06 {
            // Toward or from a grey, the colour goes first, and toward a darker grey its brightness with it, so amber
            // draining to grey dims as it greys and passes no pale beige on the way: on the straight line its colour
            // lingered at half strength while it stayed light.
            let colour = toChroma < fromChroma ? 1 - (1 - amount) * (1 - amount) : amount * amount
            mixed.y = from.y + (to.y - from.y) * colour
            mixed.z = from.z + (to.z - from.z) * colour
            let neutral = toChroma < fromChroma ? to : from, coloured = toChroma < fromChroma ? from : to
            if neutral.x < coloured.x { mixed.x = from.x + (to.x - from.x) * colour }
        }
        // How alike the two are in colourfulness: a hue changing rather than a colour draining. Eased in, so a mix with a
        // colour that is partly grey moves smoothly between the two ways.
        let alike = smooth(0.25, 0.5, duller / max(richer, 1e-9)) * smooth(0.015, 0.03, duller)
        if alike > 0 { mixed += (roundTheWheel(from, to, by: amount, chroma: (fromChroma, toChroma)) - mixed) * alike }
        let rgb = linearRGB(fromOklab: inGamut(mixed))
        return SIMD4(gamma(rgb.x), gamma(rgb.y), gamma(rgb.z), a.w + (b.w - a.w) * amount)
    }

    /// Green, in Oklab's hue: a change of colour never passes it, unless one end is near it already.
    private static let green = 145.0 * .pi / 180

    /// Round the hue wheel the shorter way that misses green, colourfulness moving straight between the ends and lightness
    /// only ever one way, lingering near the darker end: sRGB holds a violet or a rose as colourful only darker, and blue
    /// to amber passes them early on.
    private static func roundTheWheel(_ from: SIMD3<Double>, _ to: SIMD3<Double>, by amount: Double, chroma: (Double, Double)) -> SIMD3<Double> {
        let fromHue = atan2(from.z, from.y), toHue = atan2(to.z, to.y)
        var turn = remainder(toHue - fromHue, 2 * .pi)
        let toGreen = remainder(green - fromHue, 2 * .pi)
        let nearGreen = min(abs(remainder(fromHue - green, 2 * .pi)), abs(remainder(toHue - green, 2 * .pi))) < 25.0 * .pi / 180
        if toGreen * turn > 0, abs(toGreen) < abs(turn), !nearGreen { turn -= turn > 0 ? 2 * .pi : -2 * .pi }
        let hue = fromHue + turn * amount
        let colour = chroma.0 + (chroma.1 - chroma.0) * amount
        let lighter = to.x > from.x ? amount * amount : 1 - (1 - amount) * (1 - amount)
        return SIMD3(from.x + (to.x - from.x) * lighter, colour * cos(hue), colour * sin(hue))
    }

    /// Less colourful at the same lightness and hue until sRGB can show it: past its edge, a channel cut off at full
    /// would shift the hue and the lightness both.
    private static func inGamut(_ lab: SIMD3<Double>) -> SIMD3<Double> {
        func shows(_ lab: SIMD3<Double>) -> Bool {
            let rgb = linearRGB(fromOklab: lab)
            return min(rgb.x, rgb.y, rgb.z) > -0.0005 && max(rgb.x, rgb.y, rgb.z) < 1.0005
        }
        guard !shows(lab) else { return lab }
        var kept = 0.0, lost = 1.0
        for _ in 0..<16 {
            let share = (kept + lost) / 2
            if shows(SIMD3(lab.x, lab.y * share, lab.z * share)) { kept = share } else { lost = share }
        }
        return SIMD3(lab.x, lab.y * kept, lab.z * kept)
    }

    private static func smooth(_ low: Double, _ high: Double, _ value: Double) -> Double {
        let share = min(1, max(0, (value - low) / (high - low)))
        return share * share * (3 - 2 * share)
    }

    /// Lightness, chroma and hue in radians.
    static func lch(_ color: SIMD4<Double>) -> SIMD3<Double> {
        let lab = oklab(SIMD3(linear(color.x), linear(color.y), linear(color.z)))
        return SIMD3(lab.x, (lab.y * lab.y + lab.z * lab.z).squareRoot(), atan2(lab.z, lab.y))
    }

    static func srgb(fromLCh lch: SIMD3<Double>) -> SIMD3<Double> {
        let lab = SIMD3(lch.x, lch.y * cos(lch.z), lch.y * sin(lch.z))
        let rgb = linearRGB(fromOklab: lab)
        return SIMD3(gamma(rgb.x), gamma(rgb.y), gamma(rgb.z))
    }

    private static func oklab(_ rgb: SIMD3<Double>) -> SIMD3<Double> {
        let l = cbrt(0.4122214708 * rgb.x + 0.5363325363 * rgb.y + 0.0514459929 * rgb.z)
        let m = cbrt(0.2119034982 * rgb.x + 0.6806995451 * rgb.y + 0.1073969566 * rgb.z)
        let s = cbrt(0.0883024619 * rgb.x + 0.2817188376 * rgb.y + 0.6299787005 * rgb.z)
        return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    private static func linearRGB(fromOklab lab: SIMD3<Double>) -> SIMD3<Double> {
        let l = pow(lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z, 3)
        let m = pow(lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z, 3)
        let s = pow(lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z, 3)
        return SIMD3(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                     -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                     -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    }

    private static func linear(_ value: Double) -> Double {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    /// Clamped: a shade turned from Oklab can land a touch outside what sRGB shows.
    private static func gamma(_ value: Double) -> Double {
        let clamped = min(1, max(0, value))
        return clamped <= 0.0031308 ? clamped * 12.92 : 1.055 * pow(clamped, 1 / 2.4) - 0.055
    }
}

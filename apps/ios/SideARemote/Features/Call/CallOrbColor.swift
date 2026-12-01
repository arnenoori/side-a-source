import Foundation

/// Colours mixed the way the eye sees them: in Oklab's lightness, colourfulness and hue, the hue going the short way round.
/// A mix by red, green and blue dims and greys through the middle when the two are far apart.
enum CallOrbColor {
    /// `a` toward `b`, both sRGB with alpha; alpha mixes as it is.
    static func mix(_ a: SIMD4<Double>, _ b: SIMD4<Double>, by amount: Double) -> SIMD4<Double> {
        let from = lch(a), to = lch(b)
        // A grey has no hue of its own: it takes the other's, so a colour drains toward it without turning.
        let grey = 0.02
        let fromHue = from.y < grey ? to.z : from.z
        let toHue = to.y < grey ? from.z : to.z
        var turn = toHue - fromHue
        if turn > .pi { turn -= 2 * .pi }
        if turn < -.pi { turn += 2 * .pi }
        let mixed = SIMD3(from.x + (to.x - from.x) * amount, from.y + (to.y - from.y) * amount, fromHue + turn * amount)
        let rgb = srgb(fromLCh: mixed)
        return SIMD4(rgb.x, rgb.y, rgb.z, a.w + (b.w - a.w) * amount)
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

    /// Clamped: a mix the short way round can land a touch outside what sRGB shows.
    private static func gamma(_ value: Double) -> Double {
        let clamped = min(1, max(0, value))
        return clamped <= 0.0031308 ? clamped * 12.92 : 1.055 * pow(clamped, 1 / 2.4) - 0.055
    }
}

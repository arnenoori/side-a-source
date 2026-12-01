import SideARemoteShared
import XCTest
@testable import SideARemote

/// The orb's colours, and how they go from one mood's to the next.
@MainActor
final class CallOrbColourTests: XCTestCase {
    func testColoursMixAsTheEyeSeesThem() {
        let blue = SIMD4<Double>(0.04, 0.52, 1, 1), amber = SIMD4<Double>(1, 0.7, 0.2, 1), grey = SIMD4<Double>(0.5, 0.52, 0.6, 1)
        let draining = CallOrbColor.lch(CallOrbColor.mix(blue, grey, by: 0.6))
        XCTAssertEqual(draining.z, CallOrbColor.lch(blue).z, accuracy: 0.35, "blue draining to grey stays blue, never olive")
        let end = CallOrbColor.mix(blue, amber, by: 1)
        for (got, want) in [(end.x, amber.x), (end.y, amber.y), (end.z, amber.z)] { XCTAssertEqual(got, want, accuracy: 0.005) }
        for (from, to) in [(blue, amber), (amber, grey), (amber, blue), (grey, blue)] {
            for amount in stride(from: 0.1, through: 0.9, by: 0.1) {
                let mixed = CallOrbColor.mix(from, to, by: amount)
                XCTAssertFalse(mixed.y > mixed.x + 0.02 && mixed.y > mixed.z + 0.02, "\(from) to \(to) at \(amount) is green: \(mixed)")
            }
        }
        // Amber draining to grey loses its colour first and dims with it, so it passes no pale beige; by the end what
        // colour it has is the grey's own.
        for amount in stride(from: 0.1, through: 0.6, by: 0.1) {
            let draining = CallOrbColor.lch(CallOrbColor.mix(amber, grey, by: amount))
            XCTAssertLessThanOrEqual(draining.x, CallOrbColor.lch(amber).x + 0.001, "lighter than amber at \(amount)")
            XCTAssertLessThan(draining.y, CallOrbColor.lch(amber).y * (1 - amount) + 0.001, "its colour lingers at \(amount)")
        }
        // Blue to amber goes round by violet and rose, as colourful all the way as the duller of the two and getting
        // lighter only one way: a straight line passed a pale grey, the grey of muted, lighter than either.
        var lightness = CallOrbColor.lch(blue).x
        for amount in stride(from: 0.05, through: 0.95, by: 0.05) {
            let mixed = CallOrbColor.lch(CallOrbColor.mix(blue, amber, by: amount))
            XCTAssertGreaterThan(mixed.y, min(CallOrbColor.lch(blue).y, CallOrbColor.lch(amber).y) - 0.03, "greyed at \(amount)")
            XCTAssertGreaterThanOrEqual(mixed.x, lightness - 0.001, "darker again at \(amount)")
            lightness = mixed.x
        }
        let rose = CallOrbColor.mix(blue, amber, by: 0.5)
        XCTAssertGreaterThan(rose.x, rose.y + 0.2, "halfway, more red than green")
        XCTAssertGreaterThan(rose.z, rose.y, "and more blue than green: rose, not grey")
    }

    /// From one mood to another every part of it changes colour together and none goes through green: a blue that went
    /// round the wheel to amber passed through teal, mint and olive, its rim the other way through pink.
    func testAChangeOfColourNeverPassesThroughGreen() {
        let palettes = CallOrbPalettes.of(.blue)
        func greenless(_ palette: CallOrbPalette, _ what: String) {
            for (name, color) in [("body", palette.mesh[2]), ("deep", palette.mesh[1]), ("limb", palette.limb), ("rim", palette.rim),
                                  ("glow", palette.glow), ("core", palette.core)] {
                XCTAssertFalse(color.y > color.x + 0.02 && color.y > color.z + 0.02, "\(what): its \(name) is green: \(color)")
            }
        }
        for amount in stride(from: 0.1, through: 0.9, by: 0.1) {
            greenless(palettes.accent.mixed(with: palettes.amber, by: amount), "blue to amber at \(amount)")
            greenless(palettes.amber.mixed(with: palettes.grey, by: amount), "amber to grey at \(amount)")
            greenless(palettes.accent.mixed(with: palettes.grey, by: amount), "blue to grey at \(amount)")
        }
        var needsYou = CallOrbLook(.thinking).form
        needsYou.warm = 1
        let halfway = CallOrbLook(.thinking).form.mixed(with: needsYou, by: 0.5)
        greenless(palettes.blend(halfway), "working, halfway to waiting on you")
        // Waiting on you, then muted: it dims as it greys, and passes no pale beige on the way.
        let between = CallOrbLook(.needsYou).form.mixed(with: CallOrbLook(.listening, muted: true).form, by: 0.5)
        let body = CallOrbColor.lch(palettes.blend(between).mesh[2])
        XCTAssertLessThan(body.x, max(CallOrbColor.lch(palettes.amber.mesh[2]).x, CallOrbColor.lch(palettes.grey.mesh[2]).x))
        XCTAssertLessThan(between.core, (CallOrbLook(.needsYou).form.core + CallOrbLook(.listening, muted: true).form.core) / 2,
                          "its light goes with its colour")
    }

    /// From any mood in colour to any other, in every accent, each shade of it stays about as colourful as the duller of
    /// the two ends and never gets lighter than the lighter: speaking to waiting on you went blue, grey-white, cream,
    /// amber, brighter in the middle than either end and for a moment the grey that means muted or over. (A shade may
    /// lose a little colour where sRGB can't show it as colourful at that lightness and hue.)
    func testBetweenTwoMoodsInColourEveryShadeKeepsItsColourAndGetsNoLighter() {
        let looks = [CallMood.connecting, .listening, .hearing, .thinking, .speaking, .needsYou].map { CallOrbLook($0) }
            + [CallOrbLook(.thinking, waiting: true), CallOrbLook(.speaking, waiting: true)]
        func shades(_ palette: CallOrbPalette) -> [(String, SIMD3<Double>)] {
            [("limb", palette.limb), ("deep", palette.mesh[1]), ("body", palette.mesh[2]), ("pale", palette.mesh[4]), ("glow", palette.glow),
             ("rim", palette.rim), ("core", palette.core)].map { ($0.0, CallOrbColor.lch($0.1)) }
        }
        for accent in Accent.allCases where accent != .graphite {
            let palettes = CallOrbPalettes.of(accent)
            for from in looks {
                for to in looks where to != from {
                    let one = shades(palettes.blend(from.form)), other = shades(palettes.blend(to.form))
                    for step in 1..<12 {
                        let between = shades(palettes.blend(from.form.mixed(with: to.form, by: Double(step) / 12)))
                        for ((name, shade), ((_, start), (_, end))) in zip(between, zip(one, other)) {
                            let what = "\(accent), \(from.form) to \(to.form), its \(name) at \(step) of 12"
                            XCTAssertGreaterThan(shade.y, min(start.y, end.y) - 0.03, "\(what) greys")
                            XCTAssertLessThan(shade.x, max(start.x, end.x) + 0.002, "\(what) flares")
                        }
                    }
                }
            }
        }
    }
}

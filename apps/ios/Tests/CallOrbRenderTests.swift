import Metal
import XCTest
@testable import SideARemote

/// The orb as the GPU draws it, read back pixel by pixel.
@MainActor
final class CallOrbRenderTests: XCTestCase {
    private struct Drawn {
        let pixels: [UInt8]
        let size: Int

        /// The light at a point, as it shows on a page of this lightness: its own light, and the page's where it lets the
        /// page through.
        func light(x: Int, y: Int, page: Double) -> Double {
            let index = (y * size + x) * 4
            let channel = { (offset: Int) in Double(self.pixels[index + offset]) / 255 }
            let alpha = channel(3)
            let red = channel(0) + page * (1 - alpha), green = channel(1) + page * (1 - alpha), blue = channel(2) + page * (1 - alpha)
            return (0.2126 * red + 0.7152 * green + 0.0722 * blue) * 255
        }

        func rgba(_ x: Int, _ y: Int) -> SIMD4<Double> {
            let index = (y * size + x) * 4
            return SIMD4(Double(pixels[index]), Double(pixels[index + 1]), Double(pixels[index + 2]), Double(pixels[index + 3])) / 255
        }

        /// How much it covers at a point on the canvas, between pixels too: each pixel's value is at its middle.
        func alpha(at point: SIMD2<Double>) -> Double {
            let from = point - 0.5
            let x = Int(from.x.rounded(.down)), y = Int(from.y.rounded(.down))
            let across = from.x - Double(x), down = from.y - Double(y)
            func at(_ x: Int, _ y: Int) -> Double { Double(pixels[(y * size + x) * 4 + 3]) / 255 }
            let top = at(x, y) * (1 - across) + at(x + 1, y) * across, bottom = at(x, y + 1) * (1 - across) + at(x + 1, y + 1) * across
            return top * (1 - down) + bottom * down
        }

        /// The mean colour over the middle `share` of the canvas on a dark page, as a capture cropped to the orb sees it.
        func mean(share: Double) -> SIMD4<Double> {
            let half = Int(Double(size) * share / 2)
            var sum = SIMD4<Double>(), count = 0.0
            for y in stride(from: size / 2 - half, to: size / 2 + half, by: 3) {
                for x in stride(from: size / 2 - half, to: size / 2 + half, by: 3) {
                    let index = (y * size + x) * 4
                    sum += SIMD4(Double(pixels[index]), Double(pixels[index + 1]), Double(pixels[index + 2]), 255) / 255
                    count += 1
                }
            }
            return sum / count
        }
    }

    private func draw(_ uniforms: CallOrbUniforms) throws -> Drawn {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw XCTSkip("no GPU here") }
        let library = try device.makeLibrary(source: CallOrbShader.source, options: nil)
        let described = MTLRenderPipelineDescriptor()
        described.vertexFunction = library.makeFunction(name: CallOrbShader.vertex)
        described.fragmentFunction = library.makeFunction(name: CallOrbShader.fragment)
        described.colorAttachments[0].pixelFormat = .rgba8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: described)
        let size = Int(uniforms.frame.x.rounded())
        let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false)
        target.usage = [.renderTarget]
        target.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: target))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        let buffer = try XCTUnwrap(queue.makeCommandBuffer())
        let encoder = try XCTUnwrap(buffer.makeRenderCommandEncoder(descriptor: pass))
        encoder.setRenderPipelineState(pipeline)
        var copy = uniforms
        encoder.setFragmentBytes(&copy, length: MemoryLayout<CallOrbUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        texture.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
        return Drawn(pixels: pixels, size: size)
    }

    private struct Ray {
        /// Out from the middle, in the orb's radii, and the light there.
        var points: [(out: Double, light: Double)]
    }

    private func uniforms(_ look: CallOrbLook, voice: Double, time: Double, turn: Double = 0) -> CallOrbUniforms {
        let frame = CallOrbFrame(form: look.form, you: 0, voice: voice, time: time)
        return CallOrbScene.uniforms(frame, palette: CallOrbPalettes.of(.blue, turn: turn).blend(look.form), side: 278, scale: 2)
    }

    /// The light along rays from `from` of its radius out to the canvas's edge, every 30 degrees, at several moments.
    private func rays(_ look: CallOrbLook, voice: Double = 0, page: Double, from: Double = 0.85, turn: Double = 0,
                      change: (inout CallOrbUniforms) -> Void = { _ in }) throws -> [Ray] {
        var all: [Ray] = []
        for time in [3.0, 11, 19.5, 28, 41] {
            var uniforms = uniforms(look, voice: voice, time: time, turn: turn)
            change(&uniforms)
            let drawn = try draw(uniforms)
            let middle = Double(drawn.size) / 2, radius = Double(uniforms.frame.z)
            for degrees in stride(from: 0.0, to: 360, by: 30) {
                let angle = degrees * .pi / 180
                let points = stride(from: from * radius, to: middle - 2, by: 1.5).map { out in
                    (out / radius, drawn.light(x: Int(middle + out * cos(angle)), y: Int(middle - out * sin(angle)), page: page))
                }
                all.append(Ray(points: points))
            }
        }
        return all
    }

    func testEveryMoodIsGlassWithItsRimAndWindowAndGreysAreNotAlike() {
        for look in CallMood.allCases.map({ CallOrbLook($0) }) + [CallOrbLook(.listening, muted: true), CallOrbLook(.speaking)] {
            for voice in [0.0, 1] {
                let shown = uniforms(look, voice: voice, time: 1)
                XCTAssertGreaterThan(shown.light.y, 0.2, "\(look.form): its rim, whatever the voice")
                XCTAssertGreaterThan(shown.look.z, 0.2, "\(look.form): its window")
            }
        }
        // Reconnecting has a light going round its rim and keeps a little colour; muted is a still grey glass.
        let reconnecting = uniforms(CallOrbLook(.reconnecting), voice: 0, time: 1), muted = uniforms(CallOrbLook(.listening, muted: true), voice: 0, time: 1)
        XCTAssertEqual(reconnecting.look.y, 1)
        XCTAssertEqual(muted.look.y, 0)
        XCTAssertGreaterThan(reconnecting.tilt.w, muted.tilt.w + 0.15, "more colour")
        // Grey and amber clouds are calmer, so they don't mottle into a moon or a planet.
        XCTAssertGreaterThan(muted.look.x, 0.5)
        XCTAssertGreaterThan(uniforms(CallOrbLook(.needsYou), voice: 0, time: 1).look.x, 0.5)
        XCTAssertEqual(uniforms(CallOrbLook(.listening), voice: 0, time: 1).look.x, 0)
    }

    /// From the glass's rim outward its light only falls, at the top of a loud swell too: the rim stays on its outline
    /// as it swells, and no second ring lies beyond it, as a bowl or a contact lens would show.
    func testFromItsRimOutwardItsLightOnlyFalls() throws {
        for (name, look, voice) in [("speaking at full voice", CallOrbLook(.speaking), 1.0), ("listening", CallOrbLook(.listening), 0),
                                    ("waiting on you", CallOrbLook(.needsYou), 0), ("muted", CallOrbLook(.listening, muted: true), 0)] {
            for ray in try rays(look, voice: voice, page: 0) {
                let near = ray.points.indices.filter { (0.95...1.06).contains(ray.points[$0].out) }
                let rim = try XCTUnwrap(near.max { ray.points[$0].light < ray.points[$1].light })
                var lowest = Double.infinity, rise = 0.0
                for point in ray.points[rim...] {
                    lowest = min(lowest, point.light)
                    rise = max(rise, point.light - lowest)
                }
                XCTAssertLessThan(rise, 4, "\(name): past its rim its light rises again by \(rise) of 255")
            }
        }
    }

    /// However loud, the light inside keeps a shape, its brightest part sloping up to a middle rather than one flat
    /// patch, in the accent and in a voice's own colours; it stays inside the glass, with a band of the body's colour
    /// between it and the rim; and the rim still shows over it.
    func testALoudVoicesLightKeepsAShapeInsideTheGlass() throws {
        for (name, turn) in [("blue", 0.0), ("violet", 71.0 / 360), ("coral", -203.0 / 360)] {
            for time in [3.0, 19.5, 41] {
                // Without the window, which is the one thing meant to be brighter than the light inside.
                var bare = uniforms(CallOrbLook(.speaking), voice: 1, time: time, turn: turn)
                bare.look.z = 0
                let drawn = try draw(bare)
                let middle = drawn.size / 2, reach = Int(0.6 * Double(bare.frame.z))
                var inside: [Double] = []
                for y in (middle - reach)...(middle + reach) {
                    for x in (middle - reach)...(middle + reach) where (x - middle) * (x - middle) + (y - middle) * (y - middle) < reach * reach {
                        inside.append(drawn.light(x: x, y: y, page: 0))
                    }
                }
                let brightest = try XCTUnwrap(inside.max())
                let flat = Double(inside.filter { $0 >= brightest - 6 }.count) / Double(inside.count)
                XCTAssertLessThan(flat, 0.2, "\(name) at \(time) s: \(Int(flat * 100)) % of its middle is one flat patch")
                XCTAssertLessThan(brightest, 240, "\(name) at \(time) s: its light clips")
            }
            for ray in try rays(CallOrbLook(.speaking), voice: 1, page: 0, from: 0, turn: turn, change: { $0.look.z = 0 }) {
                let middle = ray.points.prefix { $0.out < 0.3 }.map(\.light).max() ?? 0
                let band = ray.points.filter { (0.86...0.92).contains($0.out) }.map(\.light).min() ?? 255
                let rim = ray.points.filter { (0.95...1.06).contains($0.out) }.map(\.light).max() ?? 0
                XCTAssertLessThan(band, middle - 60, "\(name): its light reaches the shell")
                XCTAssertGreaterThan(rim, band + 6, "\(name): no rim shows over it")
            }
        }
    }

    /// On a light page nothing rings it: from its outline out its light only rises to the page's, never above it in a
    /// pale band first. (Inside, its own light may well be brighter than its limb: waiting on you it glows like a sun.)
    func testOnALightPageNothingRingsIt() throws {
        let page = 0.949
        for (name, look) in [("listening", CallOrbLook(.listening)), ("waiting on you", CallOrbLook(.needsYou)),
                             ("muted", CallOrbLook(.listening, muted: true)), ("connecting", CallOrbLook(.connecting))] {
            for ray in try rays(look, page: page, from: 0.97) {
                var highest = -Double.infinity, fall = 0.0
                for light in ray.points.map(\.light) {
                    highest = max(highest, light)
                    fall = max(fall, highest - light)
                }
                XCTAssertLessThan(fall, 4, "\(name): a band \(fall) of 255 brighter than what lies beyond it")
            }
        }
    }

    /// However loud the voice, its outline stays a circle: the voice swells it all round, and the life is inside it. Its
    /// outline used to swell into lobes, which on a light page read as a ball bulging on one side and flat on the other.
    func testItsOutlineStaysACircleHoweverLoud() throws {
        for time in [3.0, 11, 19.5, 28, 41] {
            // Its outline alone: without the light round it, its rim and its window, how much it covers depends only on
            // how far a point is from its outline.
            var shown = uniforms(CallOrbLook(.speaking), voice: 1, time: time)
            shown.halo.x = 0
            shown.light.y = 0
            shown.look.y = 0
            shown.look.z = 0
            let drawn = try draw(shown)
            let middle = Double(drawn.size) / 2, radius = Double(shown.frame.z)
            var reaches: [Double] = []
            for degrees in stride(from: 0.0, to: 360, by: 15) {
                let angle = degrees * .pi / 180
                func alpha(_ out: Double) -> Double { drawn.alpha(at: SIMD2(middle + out * cos(angle), middle - out * sin(angle))) }
                // Where its cover falls through a half, between the last step over it and the first under.
                let past = try XCTUnwrap(stride(from: 0.7 * radius, to: 1.2 * radius, by: 0.25).first { alpha($0) < 0.5 })
                let over = alpha(past - 0.25), under = alpha(past)
                reaches.append((past - 0.25 + 0.25 * (over - 0.5) / (over - under)) / radius)
            }
            let widest = try XCTUnwrap(reaches.max()), narrowest = try XCTUnwrap(reaches.min())
            XCTAssertLessThan(widest - narrowest, 0.006, "at \(time) s its outline runs from \(narrowest) to \(widest) of its radius")
        }
    }

    /// From a mood in colour to waiting on you and back, no frame between is brighter than both ends or greyer than
    /// either: speaking to waiting on you flashed a grey-white brighter than either, the grey of muted.
    func testBetweenTwoMoodsInColourTheOrbNeverFlaresOrGreys() throws {
        let side = 160.0, share = 1 / CallOrbScene.reach
        func shown(_ form: CallOrbForm) throws -> (light: Double, colour: Double) {
            let frame = CallOrbFrame(form: form, you: 0, voice: 0.4 * form.voiceGain, time: 29)
            let mean = try draw(CallOrbScene.uniforms(frame, palette: CallOrbPalettes.of(.blue).blend(form), side: side, scale: 2)).mean(share: share)
            return (0.2126 * mean.x + 0.7152 * mean.y + 0.0722 * mean.z, CallOrbColor.lch(mean).y)
        }
        for mood in [CallMood.listening, .hearing, .thinking, .speaking] {
            for (from, to) in [(CallOrbLook(mood).form, CallOrbLook(.needsYou).form), (CallOrbLook(.needsYou).form, CallOrbLook(mood).form)] {
                let start = try shown(from), end = try shown(to)
                for step in 1..<10 {
                    let linear = Double(step) / 10
                    let between = try shown(from.mixed(with: to, by: linear * linear * (3 - 2 * linear)))
                    XCTAssertLessThan(between.light, max(start.light, end.light) + 0.003, "\(mood) and waiting on you, \(step) of 10: it flares")
                    XCTAssertGreaterThan(between.colour, min(start.colour, end.colour) - 0.012, "\(mood) and waiting on you, \(step) of 10: it greys")
                }
            }
        }
    }

    /// Its very middle is drawn like everything round it, on the call screen, in the voice picker and in a grid. The
    /// reflections and the light going round its rim are measured as an angle round the middle, which the middle itself
    /// doesn't have; the app's canvas is a whole number of pixels, and an odd number puts one exactly there. It came out
    /// black: a dark speck in the middle of every orb.
    func testItsMiddleIsLikeWhatIsRoundIt() throws {
        let looks = CallMood.allCases.map { CallOrbLook($0) } + [CallOrbLook(.listening, muted: true)]
        for (place, side, turn) in [("call screen", 278.0, 0.0), ("voice picker", 320, 71.0 / 360), ("grid", 96, 0)] {
            for look in looks {
                let frame = CallOrbFrame(form: look.form, you: look.rest.you, voice: look.rest.voice, time: look.rest.time)
                var shown = CallOrbScene.uniforms(frame, palette: CallOrbPalettes.of(.blue, turn: turn).blend(look.form), side: side, scale: 2)
                for pixels in [Int(shown.frame.x) | 1, Int(shown.frame.x) / 2 * 2] {
                    shown.frame.x = Float(pixels)
                    shown.frame.y = Float(pixels)
                    let drawn = try draw(shown)
                    let middle = drawn.size / 2
                    for (x, y) in [(middle, middle), (middle - 1, middle), (middle, middle - 1), (middle - 1, middle - 1)] {
                        let round = [(-3, 0), (3, 0), (0, -3), (0, 3), (-2, -2), (2, 2), (-2, 2), (2, -2)].map { drawn.rgba(x + $0.0, y + $0.1) }
                        let mean = round.reduce(SIMD4<Double>(), +) / Double(round.count)
                        let difference = drawn.rgba(x, y) - mean
                        let off = max(abs(difference.x), abs(difference.y), abs(difference.z), abs(difference.w))
                        XCTAssertLessThan(off, 0.03, "\(place), \(pixels) pixels, \(look.form): the pixel at \(x - middle), \(y - middle) is \(drawn.rgba(x, y)) among \(mean)")
                    }
                }
            }
        }
    }
}

import Foundation

/// One frame of the orb as the shader draws it, worked out from the frame and its colours alone, so what each mood shows
/// is tested without a GPU.
enum CallOrbScene {
    /// How far past its square the canvas reaches, for the light round it.
    static let reach = 1.8

    /// How much of the light round it is left `steps` of its falloff out: all of it near the orb, then down to none by
    /// the fifth step, smoothly, so no circle shows where it ends. The shader's `haloFade`.
    static func haloFade(_ steps: Double) -> Double {
        let share = min(1, max(0, (steps - 1.5) / 3.3))
        return 1 - share * share * share * (share * (6 * share - 15) + 10)
    }

    /// `side`: the orb's square in points. `scale`: pixels to a point. `tilt`: the phone's tilt, eased and clamped (see
    /// `CallOrbTilt`). `full`: every layer; fewer in Low Power Mode or when the phone runs hot.
    static func uniforms(_ frame: CallOrbFrame, palette: CallOrbPalette, side: Double, scale: Double, tilt: SIMD2<Double> = .zero,
                         full: Bool = true) -> CallOrbUniforms {
        let form = frame.form
        let time = frame.time
        let you = frame.you * form.youGain
        let voice = frame.voice * form.voiceGain
        // The light round it breathes every three and a half seconds while it lives at all; listening swells with it.
        let breathing = min(1, 2 * form.life) * (0.5 + 0.5 * sin(time * 1.8))
        let breath = form.breath * breathing
        let calling = form.beacon * pow(0.5 + 0.5 * sin(time * 1.6), 2)
        let gathering = form.forming * (0.5 + 0.5 * sin(time * 1.4))
        let steady = 1 - form.flicker * (1 - CallOrbLight.unsteady(time))
        let pulse = 0.5 + 0.5 * sin(time * 2.2)
        // Reconnecting, it fades and comes back every two and a half seconds, as if feeling for the line: muted it is
        // as dim, but steady.
        let seeking = form.flicker * (0.5 + 0.5 * sin(time * 2.5))
        let fading = 1 - 0.45 * seeking
        // The voice pushes it out; you talking draws its light in, so it grows only a little.
        let radius = max(1, side * 0.35 * form.size * (1 + 0.16 * voice + 0.04 * you + 0.03 * breath + 0.04 * seeking))
        let strength = min(0.95, form.glow * (1.2 + 0.45 * breathing + 0.7 * calling + 0.8 * gathering) + 0.6 * voice + 0.4 * you) * steady * fading
        let halo = max(0.25, form.halo * (1 + 0.12 * breathing + 0.5 * voice + 0.3 * you + 0.4 * calling))
        // Five steps out to nothing, and never past the canvas's edge.
        let canvas = side * reach / 2
        let step = max(0.05, min(0.38 * halo, (canvas / radius - 0.96) / 5))
        // Its edge melts over a little of its size: crisp, as glass is, grey or not, though never under a pixel and a half,
        // so a small orb's outline doesn't step; softer only as the call ends.
        let melt = (max(1.5, 0.035 * radius) + 18 * form.soft) / radius
        // The cloud's finest wisps need room: left out below about 120 points, where they would streak, and fading in
        // above.
        let room = min(1, max(0, (side - 120) / 50))
        // Speaking, and waiting on you, it is lit from inside like a sun: a brighter core, even standing still.
        let core = min(1, (form.core * (0.55 + 0.3 * breathing) + 0.4 * you + 0.3 * voice + form.spin * 0.3 * pulse + 0.25 * gathering
                           + 0.5 * form.voiceGain + 0.3 * form.beacon) * steady * fading)
        // The glass's rim and its window show in every mood and at every level, whatever the light inside is doing; the
        // rim brightens a little as it hears you, and both fade as the call does.
        let rim = min(1, 0.35 + 0.25 * form.rim + 0.3 * you) * (0.6 + 0.4 * steady * fading) * (1 - 0.4 * form.soft)
        let window = (0.6 + 0.25 * room) * (1 - 0.6 * form.soft)
        // A grey or amber ball with a mottled inside reads as a moon or a planet: their clouds are smoother.
        let calm = max(form.drain, 0.8 * form.warm)

        func float(_ color: SIMD4<Double>) -> SIMD4<Float> { SIMD4<Float>(color) }
        var uniforms = CallOrbUniforms()
        uniforms.frame = SIMD4<Float>(Float(side * reach * scale), Float(side * reach * scale), Float(radius * scale), Float(time))
        uniforms.shape = SIMD4<Float>(Float(melt), 0, Float(form.opacity * (1 - 0.4 * seeking)), full ? 1 : 0)
        uniforms.light = SIMD4<Float>(Float(core), Float(rim), Float(form.life), Float(min(1, form.spin)))
        uniforms.halo = SIMD4<Float>(Float(strength), Float(step), Float(0.3 + 0.2 * voice), Float(0.72 + 0.28 * steady))
        uniforms.voice = SIMD4<Float>(Float(you), Float(voice), Float(min(1, 1.2 * you)), Float(room * room * (3 - 2 * room)))
        uniforms.tilt = SIMD4<Float>(Float(tilt.x), Float(tilt.y), Float(gathering), Float(1 - form.drain))
        uniforms.look = SIMD4<Float>(Float(calm), Float(form.flicker), Float(window), 0)
        uniforms.limb = float(palette.limb)
        uniforms.deep = float(palette.mesh[1])
        uniforms.body = float(palette.mesh[2])
        uniforms.pale = float(palette.mesh[4])
        // Speaking, its core warms toward a white with sun in it.
        uniforms.core = float(palette.core + (SIMD4(1, 0.95, 0.86, 1) - palette.core) * 0.35 * form.voiceGain)
        uniforms.rim = float(palette.rim)
        uniforms.glow = float(palette.glow)
        uniforms.turnA = float(palette.turn[0])
        uniforms.turnB = float(palette.turn[1])
        return uniforms
    }
}

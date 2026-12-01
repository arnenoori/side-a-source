/// The orb as a ball of glass with light moving inside it, drawn by the GPU in one pass. Compiled from this source when
/// the app first draws an orb rather than at build time, so building the app needs no Metal toolchain (the reason the
/// terminal package stays on a version that ships none).
///
/// What gives it depth: a body deepest and coolest at its limb, where a ray crosses the least of it; inside, seen
/// through the glass as through a lens, magnified in the middle, a fine cloud deep down and big masses of light nearer,
/// with soft but definite cloud edges, turning opposite ways and leaning opposite ways as the phone tilts, so they slide
/// past each other; a core deep inside. All of that light stays inside the glass and rolls off toward a ceiling rather
/// than flattening. On top of it, at every level, the glass: a crisp round outline with a fine rim of light along it,
/// brightest toward the light; the window it reflects high on that side, drawn out along the curve of the glass, and a
/// faint second reflection low on the other. Round it, a halo that starts no brighter than the body's edge, so from the
/// rim outward the light only falls, and fades to nothing before the canvas ends; on a light page the edge becomes the
/// halo, so no dark outline rings it.
enum CallOrbShader {
    static let vertex = "callOrbVertex"
    static let fragment = "callOrbFragment"

    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Orb {
        float4 frame;   // the canvas's width and height in pixels, the orb's radius in pixels, seconds
        float4 shape;   // edge melt in radii, unused, opacity, quality (0 fewer layers)
        float4 light;   // core, rim, drift, spin
        float4 halo;    // strength, one step of its falloff in radii, bloom, body opacity
        float4 voice;   // you, voice, gathering in, detail (how much of the cloud's finest wisps its size has room for)
        float4 tilt;    // the phone's tilt as an offset in radii, forming, colour (0 drained to grey)
        float4 look;    // calm (how smooth the cloud inside is), seeking (reconnecting's light going round), window, unused
        float4 limb;
        float4 deep;
        float4 body;
        float4 pale;
        float4 core;
        float4 rim;
        float4 glow;
        float4 turnA;
        float4 turnB;
    };

    struct Corner { float4 position [[position]]; };

    vertex Corner callOrbVertex(uint id [[vertex_id]]) {
        // One triangle over the whole canvas.
        float2 uv = float2((id << 1) & 2, id & 2);
        Corner out;
        out.position = float4(uv * 2.0 - 1.0, 0.0, 1.0);
        return out;
    }

    static float3 turnY(float3 p, float a) { float c = cos(a), s = sin(a); return float3(c * p.x + s * p.z, p.y, c * p.z - s * p.x); }
    static float3 turnX(float3 p, float a) { float c = cos(a), s = sin(a); return float3(p.x, c * p.y - s * p.z, s * p.y + c * p.z); }
    static float3 screen(float3 a, float3 b) { return a + b - a * b; }
    // Five steps of the light round it fade to nothing before the canvas ends, with no corner anywhere along the way, so
    // no circle shows where it stops, even on a light page.
    static float haloFade(float d) { float x = saturate((d - 1.5) / 3.3); return 1.0 - x * x * x * (x * (6.0 * x - 15.0) + 10.0); }
    // A light far off, reflected where the glass faces halfway between it and the eye, as seen at `s`: drawn out along
    // the curve of the glass, round the middle at that distance, `along` each way and `across` in and out; brightest in
    // its middle and feathered all round.
    static float reflected(float2 s, float3 light, float along, float across) {
        float2 at = normalize(light + float3(0.0, 0.0, 1.0)).xy;
        float out = length(at);
        // How far round the middle from it. The middle itself has no way round, and an angle taken there is not a
        // number, which drew a dark speck: it is `out` from the reflection whichever way, so it is measured straight
        // toward it.
        float2 way = length(s) > 1e-6 ? s : at;
        float turn = atan2(at.x * way.y - at.y * way.x, dot(at, way));
        float u = out * turn / along, v = (length(s) - out) / across;
        return exp(-(u * u + v * v));
    }
    // The light inside as it shows: as gathered up to a point, then rolling off toward a ceiling it never reaches, so
    // its brightest part keeps a shape rather than flattening into one patch.
    static float soften(float v) { return v < 0.8 ? v : 0.8 + 0.85 * (1.0 - exp(-(v - 0.8) / 0.85)); }

    // Drifting light: a point pushed about by waves of its own other axes, so it curls like smoke, read a little finer at
    // each step, each finer part fainter, so it has broad drifts and fine wisps both. 0 to 1, mostly middling.
    static float smoke(float3 p, float t, int steps) {
        float3 q = p;
        // Each step runs its own way, so no one way shows through as a straight band.
        float3 way = float3(0.9, 1.1, -0.8);
        float sum = 0.0, weight = 0.5, total = 0.0;
        for (int i = 0; i < steps; i++) {
            // Pushed less at each finer step, so it never folds over itself into a crease.
            q += (0.7 / (1.0 + 1.1 * float(i))) * sin(q.yzx * 1.4 + float3(1.3, 2.9, 4.7) * float(i + 1) + t * (0.6 + 0.17 * float(i)));
            sum += weight * sin(dot(q, way) + float(i) * 1.7);
            total += weight;
            weight *= 0.62;
            way = way.yzx * float3(1.0, -1.0, 1.0);
            q = q * 1.55 + float3(0.7, -1.3, 2.1);
        }
        return 0.5 + 0.5 * sum / total;
    }

    // Where the eye's ray through the glass at `s` meets a sphere `depth` of the way out, as that sphere is turned; and,
    // in w, how much of it is there, fading from the middle out, so the sphere's own edge never shows as a crescent.
    static float4 inner(float2 s, float depth, float lens, float2 shift, float tiltX, float spin) {
        float2 a = s * lens / depth + shift;
        float aa = dot(a, a);
        float3 p = float3(a, sqrt(max(0.0, 1.0 - min(aa, 0.94))));
        return float4(turnY(turnX(p, tiltX), spin), 1.0 - smoothstep(0.0, 1.0, aa));
    }

    // Big masses of light: three glows orbiting inside on paths of their own over twenty seconds or more, larger,
    // brighter and leaning further with the phone as they come round to the front, smaller and dimmer behind. Each is
    // round where it is seen, so none is ever squeezed into a streak; only near the rim the glass bends it a little
    // along the rim. Each glow's share in xyz.
    static float3 masses(float2 at, float t, float2 shift, float2 outward, float edge) {
        float3 each = 0.0;
        for (int i = 0; i < 3; i++) {
            float f = float(i);
            float a = t * (0.13 + 0.05 * f) + f * 2.1;
            float b = sin(t * (0.07 + 0.02 * f) + f * 1.7) * 0.75;
            float3 c = turnX(float3(cos(a) * cos(b), sin(b), sin(a) * cos(b)) * 0.58, -0.3);
            float near = 0.5 + 0.5 * c.z / 0.58;
            float2 d = at - c.xy - shift * (0.4 + 0.6 * near);
            d += outward * dot(d, outward) * 0.35 * edge;
            float reach = 0.26 + 0.16 * near;
            each[i] = exp(-dot(d, d) / (reach * reach)) * (0.3 + 0.7 * near) * (1.0 - 0.12 * f);
        }
        return each;
    }

    fragment float4 callOrbFragment(Corner in [[stage_in]], constant Orb& o [[buffer(0)]]) {
        float2 size = o.frame.xy;
        float radius = max(o.frame.z, 1.0);
        float t = o.frame.w;
        bool full = o.shape.w > 0.5;
        // The cloud's finest wisps only where there is room for them: on a small orb they would be streaks.
        int steps = full && o.voice.w > 0.5 ? 5 : 3;
        float2 q = (in.position.xy - size * 0.5) / radius;
        q.y = -q.y;

        // Its outline is a circle whatever moves it: a voice swells it all round, by its radius, and the life is inside.
        float r = length(q);

        // The light round it: from just inside its edge, falling off by the same share each step, with no corner, a
        // little paler than the accent. It starts no brighter than the body's own colour, and the body takes it on
        // toward its outline, so from the body outward the light only falls: no dark ring between them, no bright ring
        // beyond. Its colour stays the same all the way out, so what it gives and what it covers fall together and on a
        // light page it only ever fades into the page.
        const float3 luma = float3(0.2126, 0.7152, 0.0722);
        float3 haloStart = mix(o.glow.rgb, o.pale.rgb, 0.35 * o.halo.z) * o.halo.x;
        float startCap = min(1.0, 1.05 * dot(o.deep.rgb, luma) / max(dot(haloStart, luma), 0.001));
        haloStart *= startCap;
        float d = max(0.0, r - 0.96) / max(o.halo.y, 0.05);
        float haloA = o.halo.x * startCap * exp(-d) * haloFade(d);
        float3 color = haloStart * (haloA / max(o.halo.x * startCap, 0.0001));
        // On a light page a coloured halo tints it a little; a grey one covers about as much as it gives.
        float glowLight = dot(o.glow.rgb, luma);
        float haloCover = mix(glowLight, 0.85, o.tilt.w * o.tilt.w);
        float alpha = haloA * haloCover;

        float melt = o.shape.x;
        float cover = 1.0 - smoothstep(1.0 - 0.6 * melt, 1.0 + 0.4 * melt, r);
        if (cover > 0.0005) {
            float2 s = r > 0.995 ? q * (0.995 / r) : q;
            float z = sqrt(max(0.0, 1.0 - dot(s, s)));
            float edge = 1.0 - z;
            float2 tilt = o.tilt.xy;
            float you = o.voice.x, voice = o.voice.y;

            // Seen through the glass as through a lens: magnified in the middle, and near the rim bent, so what is
            // inside stretches along the rim as it nears it.
            float lens = 0.6 + 0.4 * dot(s, s);
            float2 bent = s * (1.0 + 0.15 * edge * edge);
            // Less sharp toward the limb, as if out of focus there.
            float focus = 0.4 + 0.6 * smoothstep(0.0, 0.6, z);
            float drift = o.light.z;
            float gather = o.voice.z;

            // How much light a ray gathers crossing it: more the more of it the ray crosses, and more where the clouds
            // drifting inside are dense. Deep down, a fine cloud, soft as if out of focus; nearer, big slow masses of
            // light turning the other way and leaning the other way with the phone, so the two slide past each other.
            float4 back = inner(bent, 0.78 - 0.16 * gather, lens, -tilt * 0.35, 0.5, t * 0.21);
            float cloud = smoke(back.xyz * 1.55, t * 0.32, steps);
            // Calm moods' clouds are smoother: a grey or amber one mottled reads as a moon or a planet, not as glass.
            float calm = o.look.x;
            float contrast = (0.4 + 0.6 * drift) * focus * (0.35 + 0.65 * o.voice.w) * (1.0 - 0.7 * calm);
            // Faded where its sphere turns away, which would press it into lines along the rim.
            float wisp = (cloud - 0.5) * back.w;
            float glowIn = pow(z, 0.6) * (0.5 + wisp * contrast * 0.8);
            float2 outward = s / max(length(s), 0.0001);
            float3 glows = masses(s * lens, t, tilt * 0.3, outward, edge);
            // Where a mass thins the cloud decides where it ends, so it has a soft but definite edge, as a cloud has.
            float mass = smoothstep(0.1, 0.65, glows.x + glows.y + glows.z + wisp * 0.25 * o.voice.w * (1.0 - calm));
            // The masses recede where the core burns bright, so speaking and waiting on you are lit from the middle
            // like a sun.
            float inside = mass * (0.32 + 0.3 * drift + 0.12 * voice) * focus * (1.0 - 0.5 * o.light.x) * (1.0 - 0.4 * calm);
            // The fine cloud shows most inside the masses, as the wisps of a cloud in sunlight.
            inside += wisp * mass * contrast * 0.5;
            // The core, deep inside, so the glass slides over it as the phone tilts: soft, swelling with a voice.
            float2 heartAt = s * lens + tilt * 0.18;
            float heartR = 0.3 + 0.06 * voice + 0.1 * gather + 0.06 * o.tilt.z;
            float heart = exp(-dot(heartAt, heartAt) / (heartR * heartR)) * o.light.x;
            inside += heart * (0.7 + 0.6 * you + 0.7 * o.light.x);
            // All of that light is inside the glass: it fades out before the shell, so however loud the voice, a band of
            // the body's own colour always lies between it and the rim and it never crosses the outline.
            float shell = 1.0 - smoothstep(0.55, 0.9, length(s));
            glowIn += inside * shell;
            // That light through the family: deep and cool where faint, through the accent, to pale and near white where
            // it is strongest, rolling off rather than flattening.
            float v = soften(max(glowIn, 0.0));
            float3 col = mix(o.limb.rgb, o.deep.rgb, smoothstep(0.0, 0.25, v));
            col = mix(col, o.body.rgb, smoothstep(0.15, 0.5, v));
            // Pale and core are about as bright in most colours: the pale step stops short of the pale, so brightness
            // keeps rising with the light all the way to the core and the brightest part slopes up to its middle rather
            // than flattening into one patch.
            col = mix(col, mix(o.body.rgb, o.pale.rgb, 0.75), smoothstep(0.45, 1.1, v));
            col = mix(col, o.core.rgb, smoothstep(0.95, 1.6, v));
            // Two of the glows lean toward the accent's neighbours, so its light isn't all one colour.
            col = screen(col, (o.turnA.rgb * glows.y + o.turnB.rgb * glows.z) * mass * shell * (0.16 + 0.1 * drift) * o.tilt.w * focus);

            // Working: two neighbouring colours going slowly round the core, nearer and brighter in front.
            float spin = o.light.w;
            if (spin > 0.01) {
                for (int i = 0; i < 2; i++) {
                    float a = t * 0.9 + float(i) * M_PI_F;
                    float3 c = turnX(float3(0.5 * cos(a), 0.0, 0.5 * sin(a)), 0.45);
                    float2 dc = s * lens - c.xy;
                    float reach = 0.34 + 0.1 * c.z;
                    float g = exp(-dot(dc, dc) / (reach * reach)) * (0.6 + 0.5 * c.z) * spin * shell;
                    col = screen(col, (i == 0 ? o.turnA.rgb : o.turnB.rgb) * g);
                }
            }

            // Toward its outline the body becomes the light round it, in what it gives and in how much it covers, so on
            // a light page no dark outline rings it and on a dark one no bright ring lies beyond it.
            float toHalo = smoothstep(0.9, 1.0, r);
            col = mix(col, haloStart, toHalo);
            float bodyCover = mix(1.0, o.halo.x * startCap * haloCover, toHalo);
            float bodyA = cover * o.halo.w;
            color = col * bodyA + color * (1.0 - bodyA);
            alpha = bodyCover * bodyA + alpha * (1.0 - bodyA);

            // The glass itself, on top of whatever light is inside, at every level: a fine rim of light along the
            // outline, brightest and broadest toward the light, as glass catches more of it the more it faces it, never
            // gone on the far side, and a little lifted low on the right, where the second reflection is; brighter a
            // little as it hears you; reconnecting, a brighter stretch of it going round, feeling for the line. At
            // least a pixel and a half wide, so it never breaks up on a small orb. The light it reflects moves with
            // the phone's tilt.
            float3 key = normalize(float3(-0.45 + tilt.x, 0.6 + tilt.y, 0.66));
            float3 kick = normalize(float3(0.62 - tilt.x, -0.7 - tilt.y, -0.3));
            float toward = 0.5 + 0.5 * dot(outward, normalize(key.xy));
            float lifted = pow(saturate(dot(outward, normalize(kick.xy))), 3.0);
            float catches = 0.3 + 0.75 * toward * toward + 0.15 * lifted;
            float width = max(0.022, 1.5 / radius);
            // Broader inward only, so past the outline it ends as crisply all the way round.
            float off = (r - (0.985 - width)) / (r < 0.985 - width ? width * (1.0 + 1.3 * toward * toward) : width);
            float line = exp(-off * off);
            float seek = o.look.y;
            // The middle has no way round, and is nowhere near the rim: any way will do there.
            float2 way = r > 1e-6 ? s : float2(1.0, 0.0);
            float around = atan2(way.y, way.x) - t * 1.6;
            float behind = atan2(sin(around), cos(around)) / 0.55;
            float sought = exp(-behind * behind);
            float rim = saturate(line * (o.light.y * catches + seek * 0.8 * sought)) * cover;
            float3 rimColor = mix(o.rim.rgb, float3(1.0), 0.25);
            color = color * (1.0 - rim) + rimColor * rim;
            alpha = alpha * (1.0 - rim) + rim;
            // And the window it reflects, high on the side toward it, following the curve of the glass rather than
            // sitting on it as a dot; and, faint, low on the other side, the light that comes round behind it.
            float spot = reflected(s, key, 0.22, 0.085);
            float window = (0.5 * spot + 0.45 * pow(spot, 4.0) + 0.16 * reflected(s, kick, 0.32, 0.05)) * o.look.z * cover;
            color = color * (1.0 - window) + float3(1.0) * window;
            alpha = alpha * (1.0 - window) + window;
        }

        float opacity = o.shape.z;
        color *= opacity;
        alpha *= opacity;
        // Dithered, colour and cover both, so the long falloffs show no steps on a dark page or a light one; the grain
        // itself fades out with the light, so where the light ends shows no edge either.
        float grain = (fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715)))) - 0.5) / 255.0 * smoothstep(0.0, 0.006, alpha);
        return float4(max(color + grain, 0.0), saturate(alpha + grain));
    }
    """#
}

/// What one frame tells the shader, laid out as the shader's `Orb`: every field four floats, so Swift and Metal agree on
/// where each one is.
struct CallOrbUniforms: Hashable {
    var frame = SIMD4<Float>()
    var shape = SIMD4<Float>()
    var light = SIMD4<Float>()
    var halo = SIMD4<Float>()
    var voice = SIMD4<Float>()
    var tilt = SIMD4<Float>()
    var look = SIMD4<Float>()
    var limb = SIMD4<Float>()
    var deep = SIMD4<Float>()
    var body = SIMD4<Float>()
    var pale = SIMD4<Float>()
    var core = SIMD4<Float>()
    var rim = SIMD4<Float>()
    var glow = SIMD4<Float>()
    var turnA = SIMD4<Float>()
    var turnB = SIMD4<Float>()
}

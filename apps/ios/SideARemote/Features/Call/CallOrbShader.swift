// Compiled at runtime because the supported Xcode package ships without the Metal toolchain.
enum CallOrbShader {
    static let vertex = "callOrbVertex"
    static let fragment = "callOrbFragment"

    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    struct Orb {
        float4 frame;
        float4 shape;
        float4 light;
        float4 halo;
        float4 voice;
        float4 tilt;
        float4 look;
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
        float2 uv = float2((id << 1) & 2, id & 2);
        Corner out;
        out.position = float4(uv * 2.0 - 1.0, 0.0, 1.0);
        return out;
    }

    static float3 turnY(float3 p, float a) { float c = cos(a), s = sin(a); return float3(c * p.x + s * p.z, p.y, c * p.z - s * p.x); }
    static float3 turnX(float3 p, float a) { float c = cos(a), s = sin(a); return float3(p.x, c * p.y - s * p.z, s * p.y + c * p.z); }
    static float3 screen(float3 a, float3 b) { return a + b - a * b; }
    static float haloFade(float d) { float x = saturate((d - 1.5) / 3.3); return 1.0 - x * x * x * (x * (6.0 * x - 15.0) + 10.0); }
    static float reflected(float2 s, float3 light, float along, float across) {
        float2 at = normalize(light + float3(0.0, 0.0, 1.0)).xy;
        float out = length(at);
        // atan2(0, 0) is undefined on the GPU; use the reflection direction at the center.
        float2 way = length(s) > 1e-6 ? s : at;
        float turn = atan2(at.x * way.y - at.y * way.x, dot(at, way));
        float u = out * turn / along, v = (length(s) - out) / across;
        return exp(-(u * u + v * v));
    }
    static float soften(float v) { return v < 0.8 ? v : 0.8 + 0.85 * (1.0 - exp(-(v - 0.8) / 0.85)); }

    static float smoke(float3 p, float t, int steps) {
        float3 q = p;
        float3 way = float3(0.9, 1.1, -0.8);
        float sum = 0.0, weight = 0.5, total = 0.0;
        for (int i = 0; i < steps; i++) {
            q += (0.7 / (1.0 + 1.1 * float(i))) * sin(q.yzx * 1.4 + float3(1.3, 2.9, 4.7) * float(i + 1) + t * (0.6 + 0.17 * float(i)));
            sum += weight * sin(dot(q, way) + float(i) * 1.7);
            total += weight;
            weight *= 0.62;
            way = way.yzx * float3(1.0, -1.0, 1.0);
            q = q * 1.55 + float3(0.7, -1.3, 2.1);
        }
        return 0.5 + 0.5 * sum / total;
    }

    static float4 inner(float2 s, float depth, float lens, float2 shift, float tiltX, float spin) {
        float2 a = s * lens / depth + shift;
        float aa = dot(a, a);
        float3 p = float3(a, sqrt(max(0.0, 1.0 - min(aa, 0.94))));
        return float4(turnY(turnX(p, tiltX), spin), 1.0 - smoothstep(0.0, 1.0, aa));
    }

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
        int steps = full && o.voice.w > 0.5 ? 5 : 3;
        float2 q = (in.position.xy - size * 0.5) / radius;
        q.y = -q.y;

        float r = length(q);

        const float3 luma = float3(0.2126, 0.7152, 0.0722);
        float3 haloStart = mix(o.glow.rgb, o.pale.rgb, 0.35 * o.halo.z) * o.halo.x;
        float startCap = min(1.0, 1.05 * dot(o.deep.rgb, luma) / max(dot(haloStart, luma), 0.001));
        haloStart *= startCap;
        float d = max(0.0, r - 0.96) / max(o.halo.y, 0.05);
        float haloA = o.halo.x * startCap * exp(-d) * haloFade(d);
        float3 color = haloStart * (haloA / max(o.halo.x * startCap, 0.0001));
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

            float lens = 0.6 + 0.4 * dot(s, s);
            float2 bent = s * (1.0 + 0.15 * edge * edge);
            float focus = 0.4 + 0.6 * smoothstep(0.0, 0.6, z);
            float drift = o.light.z;
            float gather = o.voice.z;

            float4 back = inner(bent, 0.78 - 0.16 * gather, lens, -tilt * 0.35, 0.5, t * 0.21);
            float cloud = smoke(back.xyz * 1.55, t * 0.32, steps);
            float calm = o.look.x;
            float contrast = (0.4 + 0.6 * drift) * focus * (0.35 + 0.65 * o.voice.w) * (1.0 - 0.7 * calm);
            float wisp = (cloud - 0.5) * back.w;
            float glowIn = pow(z, 0.6) * (0.5 + wisp * contrast * 0.8);
            float2 outward = s / max(length(s), 0.0001);
            float3 glows = masses(s * lens, t, tilt * 0.3, outward, edge);
            float mass = smoothstep(0.1, 0.65, glows.x + glows.y + glows.z + wisp * 0.25 * o.voice.w * (1.0 - calm));
            float inside = mass * (0.32 + 0.3 * drift + 0.12 * voice) * focus * (1.0 - 0.5 * o.light.x) * (1.0 - 0.4 * calm);
            inside += wisp * mass * contrast * 0.5;
            float2 heartAt = s * lens + tilt * 0.18;
            float heartR = 0.3 + 0.06 * voice + 0.1 * gather + 0.06 * o.tilt.z;
            float heart = exp(-dot(heartAt, heartAt) / (heartR * heartR)) * o.light.x;
            inside += heart * (0.7 + 0.6 * you + 0.7 * o.light.x);
            float shell = 1.0 - smoothstep(0.55, 0.9, length(s));
            glowIn += inside * shell;
            float v = soften(max(glowIn, 0.0));
            float3 col = mix(o.limb.rgb, o.deep.rgb, smoothstep(0.0, 0.25, v));
            col = mix(col, o.body.rgb, smoothstep(0.15, 0.5, v));
            col = mix(col, mix(o.body.rgb, o.pale.rgb, 0.75), smoothstep(0.45, 1.1, v));
            col = mix(col, o.core.rgb, smoothstep(0.95, 1.6, v));
            col = screen(col, (o.turnA.rgb * glows.y + o.turnB.rgb * glows.z) * mass * shell * (0.16 + 0.1 * drift) * o.tilt.w * focus);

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

            float toHalo = smoothstep(0.9, 1.0, r);
            col = mix(col, haloStart, toHalo);
            float bodyCover = mix(1.0, o.halo.x * startCap * haloCover, toHalo);
            float bodyA = cover * o.halo.w;
            color = col * bodyA + color * (1.0 - bodyA);
            alpha = bodyCover * bodyA + alpha * (1.0 - bodyA);

            float3 key = normalize(float3(-0.45 + tilt.x, 0.6 + tilt.y, 0.66));
            float3 kick = normalize(float3(0.62 - tilt.x, -0.7 - tilt.y, -0.3));
            float toward = 0.5 + 0.5 * dot(outward, normalize(key.xy));
            float lifted = pow(saturate(dot(outward, normalize(kick.xy))), 3.0);
            float catches = 0.3 + 0.75 * toward * toward + 0.15 * lifted;
            float width = max(0.022, 1.5 / radius);
            float off = (r - (0.985 - width)) / (r < 0.985 - width ? width * (1.0 + 1.3 * toward * toward) : width);
            float line = exp(-off * off);
            float seek = o.look.y;
            // The center has no angle; choose a nonzero direction for atan2.
            float2 way = r > 1e-6 ? s : float2(1.0, 0.0);
            float around = atan2(way.y, way.x) - t * 1.6;
            float behind = atan2(sin(around), cos(around)) / 0.55;
            float sought = exp(-behind * behind);
            float rim = saturate(line * (o.light.y * catches + seek * 0.8 * sought)) * cover;
            float3 rimColor = mix(o.rim.rgb, float3(1.0), 0.25);
            color = color * (1.0 - rim) + rimColor * rim;
            alpha = alpha * (1.0 - rim) + rim;
            float spot = reflected(s, key, 0.22, 0.085);
            float window = (0.5 * spot + 0.45 * pow(spot, 4.0) + 0.16 * reflected(s, kick, 0.32, 0.05)) * o.look.z * cover;
            color = color * (1.0 - window) + float3(1.0) * window;
            alpha = alpha * (1.0 - window) + window;
        }

        float opacity = o.shape.z;
        color *= opacity;
        alpha *= opacity;
        float grain = (fract(52.9829189 * fract(dot(in.position.xy, float2(0.06711056, 0.00583715)))) - 0.5) / 255.0 * smoothstep(0.0, 0.006, alpha);
        return float4(max(color + grain, 0.0), saturate(alpha + grain));
    }
    """#
}

// Keep four floats per field and the same order as Metal's Orb layout.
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

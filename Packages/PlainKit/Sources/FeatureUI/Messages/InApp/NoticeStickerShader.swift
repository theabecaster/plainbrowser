import simd

/// Mirrors `Uniforms` in `noticeStickerShaderSource`, field for field. Lengths are points, angles
/// radians, y down, z toward the eye.
nonisolated struct NoticeStickerUniforms {
    /// The drawn area's width and height, the eye's distance, how lit the room is (1 by day).
    var view: SIMD4<Float>
    /// The sticker's width, height and corner radius, and its die-cut border.
    var sheet: SIMD4<Float>
    /// The lift: the way it points, where its line lies from the centre, how tightly it rolls.
    var curl: SIMD4<Float>
    /// The most the lift turns, how much tighter one end of it rolls, age 0 to 1, gloss 0 to 1.
    var curl2: SIMD4<Float>
    /// The whole sheet's bend: its direction, its curvature, the crease's strength.
    var bend: SIMD4<Float>
    /// The crease's two ends.
    var crease: SIMD4<Float>
    /// The sheet in the air: three rows of a turn, and in `w` where its centre is.
    var row0: SIMD4<Float>
    var row1: SIMD4<Float>
    var row2: SIMD4<Float>
    /// Where the sheen lies, how dark a shadow gets, how much of the sticker shows.
    var light: SIMD4<Float>
}

nonisolated enum NoticeStickerMesh {
    /// Fine enough for a roll a few points wide; the vertex count never follows the notice's size.
    static let columns = 128
    static let rows = 40
}

/// A notice as a sticker: one sheet, bent on the GPU, lit by the intro's light (`PaperMetal`).
/// Three passes: the sheet dropped along the light onto the page (`drop`, with its height), the
/// page's shadow read from that, and the sheet itself.
nonisolated let noticeStickerShaderSource = """
#include <metal_stdlib>
using namespace metal;

constant uint COLUMNS = \(NoticeStickerMesh.columns);
constant uint ROWS = \(NoticeStickerMesh.rows);

struct Uniforms {
    float4 view, sheet, curl, curl2, bend, crease, row0, row1, row2, light;
};

// Where a point of the flat sheet is once the sheet has rolled, bent and turned.
// `turn` returns how far the lift has turned it.
static float3 placed(float2 q, constant Uniforms &u, thread float &turn) {
    float2 d = u.curl.xy, along = float2(-d.y, d.x);
    float s = dot(q, d) - u.curl.z, t = dot(q, along);
    // The line a lift stops at is never ruler-straight.
    s += 0.7 * sin(t * 0.13 + 1.7) + 0.35 * sin(t * 0.31);
    float3 p = float3(q, 0.0);
    turn = 0.0;
    if (s > 0.0 && u.curl.w > 0.0) {
        float k = u.curl.w * (1.0 + u.curl2.y * clamp(t / 60.0, -1.0, 1.0));
        // It leaves the page gently, then rolls: the turn grows with s squared before it is even.
        const float ease = 5.0;
        float x = 0.0, z = 0.0, step = s / 20.0;
        for (int i = 0; i < 20; i++) {
            float m = (float(i) + 0.5) * step;
            float a = m < ease ? k * m * m / (2.0 * ease) : k * (m - 0.5 * ease);
            a = min(a, u.curl2.x);
            x += cos(a) * step;
            z += sin(a) * step;
        }
        turn = min(s < ease ? k * s * s / (2.0 * ease) : k * (s - 0.5 * ease), u.curl2.x);
        p = float3(q + d * (x - s), z);
    }
    float k = u.bend.z;
    if (abs(k) > 1e-5) {
        float2 b = u.bend.xy;
        float r = dot(p.xy, b), a = k * r;
        p = float3(p.xy + b * (sin(a) / k - p.z * sin(a) - r), (1.0 - cos(a)) / k + p.z * cos(a));
    }
    return float3(dot(u.row0.xyz, p) + u.row0.w, dot(u.row1.xyz, p) + u.row1.w, dot(u.row2.xyz, p) + u.row2.w);
}

static float2 onSheet(uint vid, constant Uniforms &u) {
    float2 uv = float2(vid % COLUMNS, vid / COLUMNS) / float2(COLUMNS - 1, ROWS - 1);
    // A point past the cut all round, so the outline's soft edge is whole.
    return (uv - 0.5) * (u.sheet.xy + 2.0);
}

// Distance outside the rounded outline.
static float outline(float2 q, float2 size, float r) {
    float2 a = abs(q) - 0.5 * size + r;
    return length(max(a, 0.0)) + min(max(a.x, a.y), 0.0) - r;
}

// MARK: The sheet, dropped onto the page along the light

struct Drop {
    float4 position [[position]];
    float2 q;
    float z;
    float turn;
};

vertex Drop drop_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 q = onSheet(vid, u);
    float turn;
    float3 p = placed(q, u, turn);
    const float3 L = float3(-0.35, -0.55, 0.75);
    float2 at = p.xy - L.xy / L.z * max(p.z, 0.0);
    return { float4(at.x * 2.0 / u.view.x, -at.y * 2.0 / u.view.y, 0.5, 1.0), q, p.z, turn };
}

fragment float4 drop_fragment(Drop in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    float e = outline(in.q, u.sheet.xy, u.sheet.z);
    float a = saturate(0.5 - e / max(fwidth(e), 1e-4));
    if (a <= 0.0) { discard_fragment(); }
    // Coverage, height, and the lifted part alone, which also shades the sheet under it.
    return float4(a, a * max(in.z, 0.0), a * smoothstep(1.2, 5.0, in.z) * step(0.5, in.turn), 1.0);
}

// How much light a point `h` below what covers it loses: sharp near, wide far.
static float covered(texture2d<float> drop, sampler s, float2 uv, float2 perPoint, float radius, int channel) {
    float sum = 0.0;
    // Even steps round a sunflower: no noise, so nothing crawls from frame to frame.
    float lod = max(log2(radius * 0.55 * perPoint.x * drop.get_width()), 0.0);
    for (int i = 0; i < 28; i++) {
        float r = sqrt((float(i) + 0.5) / 28.0) * radius, a = float(i) * 2.39996;
        sum += drop.sample(s, uv + float2(cos(a), sin(a)) * r * perPoint, level(lod))[channel];
    }
    return sum / 28.0;
}

struct Page {
    float4 position [[position]];
    float2 uv;
};

vertex Page page_vertex(uint vid [[vertex_id]]) {
    float2 uv = float2((vid << 1) & 2, vid & 2);
    return { float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.999, 1.0), uv };
}

fragment float4 page_fragment(Page in [[stage_in]], texture2d<float> drop [[texture(0)]], sampler s [[sampler(0)]],
                              constant Uniforms &u [[buffer(0)]]) {
    float2 pt = 1.0 / u.view.xy;
    // How high the sheet hangs hereabouts: a wide even look round, or its edge steps.
    float c = 0.0, g = 0.0;
    for (int i = 0; i < 20; i++) {
        float r = sqrt((float(i) + 0.5) / 20.0) * 11.0, t = float(i) * 2.39996;
        float4 d = drop.sample(s, in.uv + float2(cos(t), sin(t)) * r * pt, level(2.5));
        float w = exp(-r * r / 60.0);
        c += d.r * w;
        g += d.g * w;
    }
    float h = g / (c + 0.02);
    // Stuck: a dark hairline on the side away from the light. Lifted: wide, soft and lighter.
    float stuck = covered(drop, s, in.uv - float2(0.3, 0.5) * pt, pt, 1.3, 0) * exp(-0.55 * h);
    float wide = covered(drop, s, in.uv, pt, 0.9 + 0.42 * h, 0) * (1.0 - exp(-0.5 * h)) / (1.0 + 0.012 * h);
    float a = 1.0 - (1.0 - 0.42 * stuck) * (1.0 - 0.30 * wide);
    return float4(0.0, 0.0, 0.0, a * u.light.z * u.light.w);
}

// MARK: The sheet

struct Sheet {
    float4 position [[position]];
    float2 q;
    float3 p;
    float3 n;
    float turn;
};

vertex Sheet sheet_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 q = onSheet(vid, u);
    float turn, t;
    float3 p = placed(q, u, turn);
    const float e = 0.25;
    float3 dx = placed(q + float2(e, 0.0), u, t) - placed(q - float2(e, 0.0), u, t);
    float3 dy = placed(q + float2(0.0, e), u, t) - placed(q - float2(0.0, e), u, t);
    float D = u.view.z, w = (D - p.z) / D;
    float2 ndc = p.xy * 2.0 / u.view.xy;
    return { float4(ndc.x, -ndc.y, (0.5 - p.z / 2000.0) * w, w), q, p, normalize(cross(dx, dy)), turn };
}

fragment float4 sheet_fragment(constant uint &lifted [[buffer(1)]], Sheet in [[stage_in]], bool front [[front_facing]], texture2d<float> picture [[texture(0)]],
                               texture2d<float> grain [[texture(1)]], texture2d<float> drop [[texture(2)]],
                               sampler s [[sampler(0)]], sampler tiled [[sampler(1)]], constant Uniforms &u [[buffer(0)]]) {
    float e = outline(in.q, u.sheet.xy, u.sheet.z);
    float a = saturate(0.5 - e / max(fwidth(e), 1e-4));
    if (a <= 0.004) { discard_fragment(); }
    // What has rolled over is drawn after what lies under it, so its soft edge has the sheet behind it.
    if ((in.turn > 1.45) != (lifted == 1)) { discard_fragment(); }
    float age = u.curl2.z;
    // Real scale: fibers a fraction of a point wide, and the slow unevenness of a hand-pressed sheet.
    // Both belong to the sheet, so they bend and fall with it.
    float4 fiber = grain.sample(tiled, in.q / 128.0);
    float4 swell = grain.sample(tiled, in.q / 900.0 + 0.37);
    float3 base = normalize(in.n);
    if (base.z < 0.0) { base = -base; }
    float2 ripple = (swell.ba - 0.5) * (0.02 + 0.03 * age) + (fiber.ba - 0.5) * 0.05;

    // The crease: a thin ridge, one side to the light and one away from it, the ink-free vinyl
    // paler where it was bent.
    float2 c0 = u.crease.xy, c1 = u.crease.zw, cd = c1 - c0;
    float ct = dot(in.q - c0, cd) / max(dot(cd, cd), 1e-3);
    float2 cn = normalize(float2(-cd.y, cd.x) + 1e-5);
    float off = dot(in.q - c0, cn) + 0.8 * sin(ct * 5.0) + 0.25 * sin(ct * 17.0);
    float run = smoothstep(0.0, 0.1, ct) * (1.0 - smoothstep(0.45, 1.0, ct)) * u.bend.w;
    ripple += cn * run * (-off / 0.5) * exp(-off * off / 0.45) * 0.28;
    float pale = run * exp(-off * off / 0.10);

    float3 n = normalize(base + float3(ripple, 0.0));
\(PaperMetal.lightSource)
    float3 color;
    if (front) {
        float2 uv = in.q / u.sheet.xy + 0.5;
        float4 ink = picture.sample(s, uv, level(0.0));
        color = ink.rgb;
        // The paper alone dries and warms, never the words.
        float bare = ink.a;
        color *= mix(float3(1.0), float3(0.992, 0.968, 0.915), age * bare);
        color *= 1.0 + (fiber.r - 0.5) * 0.05 * bare;
        color = mix(color, float3(0.985, 0.98, 0.965), pale * 0.55);
        // Darker in its own hue, lighter toward white: a cream pushed past 1 turns yellow. In the
        // air light also comes off the page, so no side goes to mud.
        color = lit <= 1.0 ? color * mix(1.0, max(lit, 0.62), 0.85) : mix(color, float3(1.0), (lit - 1.0) * 1.6 * bare);
        // What the lift above it keeps from the light.
        float2 at = in.p.xy / u.view.xy + 0.5;
        float over = covered(drop, s, at, 1.0 / u.view.xy, 3.2, 2);
        color *= 1.0 - 0.34 * over * (1.0 - smoothstep(0.4, 2.5, in.p.z)) * (1.0 - smoothstep(0.2, 0.9, in.turn));
        // The room in a satin surface: a broad window, broken by the ripples, stronger where the
        // sheet turns to it.
        float3 r = reflect(float3(0.0, 0.0, -1.0), n);
        float2 w = r.xy - u.light.xy + in.p.xy * float2(0.0011, 0.0045);
        float window = exp(-dot(w * float2(1.5, 2.3), w * float2(1.5, 2.3)) * 5.0);
        float graze = pow(1.0 - saturate(n.z), 3.0);
        color += (1.0 - color) * (0.10 * window * mix(0.25, 1.0, bare) + 0.45 * graze) * u.curl2.w * (1.0 - 0.55 * age);
    } else {
        // The back: matte, greyer, the glue mottled on it; darkest inside the roll.
        float glue = 0.6 * swell.r + 0.4 * fiber.g;
        color = float3(0.865, 0.855, 0.825) * (0.93 + 0.14 * glue);
        color *= mix(1.0, lit, 1.5);
        float inside = 1.0 - smoothstep(0.0, 7.0, -e);
        color *= mix(0.72, 1.0, max(inside, smoothstep(1.7, 2.9, in.turn)));
    }
    // The cut: the sheet's own thickness, bright toward the light and dark away from it.
    float2 g = normalize(float2(dfdx(e), dfdy(e)) + 1e-6);
    float cut = smoothstep(-0.75, -0.2, e);
    float facing = dot(g, normalize(float2(-0.35, -0.55)));
    color = mix(color, color * (facing > 0.0 ? 1.0 + 0.05 * facing : 1.0 + 0.20 * facing), cut);
    // A darker room dims the same sticker, a little more in the blue: never a grey one.
    color *= mix(float3(0.865, 0.845, 0.815), float3(1.0), u.view.w);
    a *= u.light.w;
    return float4(saturate(color) * a, a);
}
"""

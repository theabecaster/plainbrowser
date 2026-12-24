import simd

/// Mirrors `Uniforms` in `noticeStickerShaderSource`, field for field. Lengths are points, angles
/// radians, y down, z toward the eye.
nonisolated struct NoticeStickerUniforms {
    /// The drawn area's width and height, the eye's distance, how lit the room is (1 by day).
    var view: SIMD4<Float>
    /// The sticker's width, height and corner radius, and how far its shadow may reach past it.
    var sheet: SIMD4<Float>
    /// The lift: the way it points, where its line lies from the centre, how tightly it rolls.
    var curl: SIMD4<Float>
    /// The most the lift turns, how much tighter one end of it rolls, nothing, gloss 0 to 1.
    var curl2: SIMD4<Float>
    /// The whole sheet's bend: its direction, its curvature; how much of the old words still shows.
    var bend: SIMD4<Float>
    /// How long the lift takes to reach its even roll, how much its line shades as the sheet is
    /// smoothed on, how dry the paper is, and how tall the sheet was with its old words.
    var made: SIMD4<Float>
    /// A finger on it: where, and how deep it gives.
    var touch: SIMD4<Float>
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
/// One pass: the same sheet twice, first dropped along the light onto the page as its own shadow,
/// whose edge is as soft as the sheet is high there, then the sheet. No texture is drawn into.
nonisolated let noticeStickerShaderSource = """
#include <metal_stdlib>
using namespace metal;

constant uint COLUMNS = \(NoticeStickerMesh.columns);
constant uint ROWS = \(NoticeStickerMesh.rows);

constant int POINTS_X = \(NoticeStickerPaper.columns);
constant int POINTS_Y = \(NoticeStickerPaper.rows);

struct Uniforms {
    float4 view, sheet, curl, curl2, bend, made, touch, row0, row1, row2, light;
};

// Where a point of the flat sheet is once the sheet has rolled, bent and turned.
// `turn` returns how far the lift has turned it.
static float3 placed(float2 q, constant Uniforms &u, thread float &turn) {
    float2 d = u.curl.xy, along = float2(-d.y, d.x);
    float s = dot(q, d) - u.curl.z, t = dot(q, along);
    // The line a lift stops at is never ruler-straight. A peel's is: a finger pulls it taut, and a
    // roll would double every wave.
    s += 0.8 * sin(t * 0.045 + 1.7) * (1.0 - smoothstep(1.0, 1.6, u.curl2.x));
    float3 p = float3(q, 0.0);
    turn = 0.0;
    if (s > 0.0 && u.curl.w > 0.0) {
        float k = u.curl.w * (1.0 + u.curl2.y * clamp(t / (0.5 * dot(abs(along), u.sheet.xy)), -1.0, 1.0));
        // It leaves the page gently, the turn growing with s squared, then rolls evenly up to its
        // most, then runs straight. Only the gentle start needs steps.
        // As it comes the whole loose part is that start: nearly flat by the line, curled at its end.
        float ease = u.made.x;
        float x = 0.0, z = 0.0, from = min(s, ease), step = from / 12.0;
        for (int i = 0; i < 12; i++) {
            float m = (float(i) + 0.5) * step, a = min(k * m * m / (2.0 * ease), u.curl2.x);
            x += cos(a) * step;
            z += sin(a) * step;
        }
        turn = min(k * from * from / (2.0 * ease), u.curl2.x);
        if (s > ease) {
            float even = clamp((u.curl2.x - turn) / k, 0.0, s - ease), a = turn + k * even;
            x += (sin(a) - sin(turn)) / k + cos(a) * (s - ease - even);
            z += (cos(turn) - cos(a)) / k + sin(a) * (s - ease - even);
            turn = a;
        }
        p = float3(q + d * (x - s), z);
    }
    // A finger's give.
    float2 f = q - u.touch.xy;
    p.z -= u.touch.z * exp(-dot(f, f) / 1500.0);
    float k = u.bend.z;
    if (abs(k) > 1e-5) {
        float2 b = u.bend.xy;
        float r = dot(p.xy, b), a = k * r;
        p = float3(p.xy + b * (sin(a) / k - p.z * sin(a) - r), (1.0 - cos(a)) / k + p.z * cos(a));
    }
    return float3(dot(u.row0.xyz, p) + u.row0.w, dot(u.row1.xyz, p) + u.row1.w, dot(u.row2.xyz, p) + u.row2.w);
}

// A point of the grid over the sheet and `margin` round it. Counted toward the lifted corner, so
// what rolls over is drawn after what lies under it.
static float2 onSheet(uint vid, float margin, constant Uniforms &u) {
    float2 uv = float2(vid % COLUMNS, vid / COLUMNS) / float2(COLUMNS - 1, ROWS - 1) - 0.5;
    uv *= float2(u.curl.x < 0.0 ? -1.0 : 1.0, u.curl.y < 0.0 ? -1.0 : 1.0);
    // Fading, the nearest is drawn first and hides the rest, or the words show through the back.
    if (u.light.w < 1.0) { uv = -uv; }
    return uv * (u.sheet.xy + 2.0 * margin);
}

// Distance outside the rounded outline.
static float outline(float2 q, float2 size, float r) {
    float2 a = abs(q) - 0.5 * size + r;
    return length(max(a, 0.0)) + min(max(a.x, a.y), 0.0) - r;
}

// MARK: Its shadow

struct Shade {
    float4 position [[position]];
    // Sampled inside the triangle: outside it a thin one gives any number, and a stray dark pixel.
    float2 q [[centroid_perspective]];
    float z [[centroid_perspective]];
    // How far inside the line where a roll's shadow folds back on itself.
    float fold [[centroid_perspective]];
};

// The sheet laid on the page along the light. Past its outline the nearest point of the sheet
// carries on, flat: room for the soft edge.
vertex Shade shade_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 q = onSheet(vid, u.sheet.w, u);
    float2 half_ = 0.5 * u.sheet.xy - u.sheet.z;
    float2 c = clamp(q, -half_, half_), out = q - c;
    float2 near = c + out * min(1.0, u.sheet.z / max(length(out), 1e-3));
    float turn;
    float3 p = placed(near, u, turn);
    const float3 L = float3(-0.35, -0.55, 0.75);
    float z = max(p.z, 0.0);
    // What has turned over carries on the other way.
    float2 d = u.curl.xy, rest = q - near;
    rest += d * dot(rest, d) * (cos(turn) - 1.0);
    float fold = 1000.0, lean = dot(-L.xy / L.z, d), most = atan2(1.0, -lean);
    if (u.curl.w > 0.0 && u.curl2.x > most) {
        fold = length(float2(1.0, lean)) / u.curl.w * (1.0 - cos(turn - most)) + max(u.curl.z - dot(near, d), 0.0);
    }
    float2 at = p.xy - L.xy / L.z * z + float2(dot(u.row0.xy, rest), dot(u.row1.xy, rest));
    return { float4(at.x * 2.0 / u.view.x, -at.y * 2.0 / u.view.y, 0.999, 1.0), q, z, fold };
}

// An edge as soft as `s` wide.
static float soft(float e, float s) { return smoothstep(1.7 * s, -1.7 * s, e); }

fragment float4 shade_fragment(Shade in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    // Stuck: a dark hairline on the side away from the light. Lifted: wide, soft and lighter.
    float h = in.z;
    float stuck = soft(outline(in.q - float2(0.3, 0.55), u.sheet.xy, u.sheet.z), 0.75) * exp(-0.6 * h);
    // Thinner all round: a white border keeps its edge on a white page.
    stuck = max(stuck, 0.5 * soft(outline(in.q, u.sheet.xy, u.sheet.z) - 0.35, 0.45) * exp(-0.6 * h));
    float wide = soft(outline(in.q, u.sheet.xy, u.sheet.z), 0.7 + 0.36 * h) * (1.0 - exp(-0.45 * h)) / (1.0 + 0.03 * h);
    wide *= smoothstep(0.0, 2.0 * (0.7 + 0.36 * h), in.fold);
    float a = 1.0 - (1.0 - 0.42 * stuck) * (1.0 - 0.26 * wide);
    return float4(0.0, 0.0, 0.0, a * u.light.z * u.light.w);
}

// MARK: Leaving by itself: the sheet the paper's points make

// Four weights of a smooth curve through the points round `x`, and of its slope. Past the last
// point the sheet carries on straight.
static int weights(float x, int count, thread float4 &w, thread float4 &d) {
    int i = clamp(int(floor(x)), 0, count - 2);
    float t = x - float(i), r = 1.0 - t;
    w = float4(r * r * r, 3.0 * t * t * t - 6.0 * t * t + 4.0, 3.0 * r * r * r - 6.0 * r * r + 4.0, t * t * t) / 6.0;
    d = float4(-r * r, 3.0 * t * t - 4.0 * t, -3.0 * r * r + 4.0 * r, t * t) * 0.5;
    if (t < 0.0) { w = float4(0.0, r, t, 0.0); d = float4(0.0, -1.0, 1.0, 0.0); }
    if (t > 1.0) { w = float4(0.0, r, t, 0.0); d = float4(0.0, -1.0, 1.0, 0.0); }
    if (i == 0) { w += float4(-w.x, 2.0 * w.x, -w.x, 0.0); d += float4(-d.x, 2.0 * d.x, -d.x, 0.0); }
    if (i == count - 2) { w += float4(0.0, -w.w, 2.0 * w.w, -w.w); d += float4(0.0, -d.w, 2.0 * d.w, -d.w); }
    return i;
}

static float3 paper(float2 q, constant Uniforms &u, constant float4 *points, thread float3 &dx, thread float3 &dy) {
    float2 n = float2(POINTS_X - 1, POINTS_Y - 1), g = (q / u.sheet.xy + 0.5) * n;
    float4 wx, sx, wy, sy;
    int i = weights(g.x, POINTS_X, wx, sx), j = weights(g.y, POINTS_Y, wy, sy);
    float3 p = 0.0;
    dx = 0.0;
    dy = 0.0;
    for (int b = 0; b < 4; b++) {
        int row = clamp(j - 1 + b, 0, POINTS_Y - 1) * POINTS_X;
        float3 along = 0.0, slope = 0.0;
        for (int a = 0; a < 4; a++) {
            float3 at = points[row + clamp(i - 1 + a, 0, POINTS_X - 1)].xyz;
            along += wx[a] * at;
            slope += sx[a] * at;
        }
        p += wy[b] * along;
        dx += wy[b] * slope;
        dy += sy[b] * along;
    }
    // A finger's give.
    float2 f = q - u.touch.xy;
    float give = u.touch.z * exp(-dot(f, f) / 1500.0);
    p.z -= give;
    dx.z += give * f.x / 750.0 * u.sheet.x / n.x;
    dy.z += give * f.y / 750.0 * u.sheet.y / n.y;
    float3x3 turn = transpose(float3x3(u.row0.xyz, u.row1.xyz, u.row2.xyz));
    dx = turn * dx * n.x / u.sheet.x;
    dy = turn * dy * n.y / u.sheet.y;
    return turn * p + float3(u.row0.w, u.row1.w, u.row2.w);
}

vertex Shade paper_shade_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]], constant float4 *points [[buffer(1)]]) {
    float2 q = onSheet(vid, u.sheet.w, u);
    float2 half_ = 0.5 * u.sheet.xy - u.sheet.z;
    float2 c = clamp(q, -half_, half_), out = q - c;
    float2 near = c + out * min(1.0, u.sheet.z / max(length(out), 1e-3)), rest = q - near;
    float3 dx, dy, p = paper(near, u, points, dx, dy);
    const float3 L = float3(-0.35, -0.55, 0.75);
    float z = max(p.z, 0.0);
    float2 at = p.xy - L.xy / L.z * z + dx.xy * rest.x + dy.xy * rest.y;
    // Never softer than there is room for past the outline, and gone before the drawn area ends.
    float most = (u.sheet.w / 1.7 - 0.7) / 0.36;
    return { float4(at.x * 2.0 / u.view.x, -at.y * 2.0 / u.view.y, 0.999, 1.0), q, min(z, max(most, 0.0)), 0.5 * u.view.y - at.y };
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
    // A point past the cut all round, so the outline's soft edge is whole.
    float2 q = onSheet(vid, 1.0, u);
    float turn, t;
    float3 p = placed(q, u, turn);
    const float e = 0.25;
    float3 dx = placed(q + float2(e, 0.0), u, t) - placed(q - float2(e, 0.0), u, t);
    float3 dy = placed(q + float2(0.0, e), u, t) - placed(q - float2(0.0, e), u, t);
    float D = u.view.z, w = (D - p.z) / D;
    float2 ndc = p.xy * 2.0 / u.view.xy;
    return { float4(ndc.x, -ndc.y, (0.5 - p.z / 2000.0) * w, w), q, p, normalize(cross(dx, dy)), turn };
}

vertex Sheet paper_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]], constant float4 *points [[buffer(1)]]) {
    float2 q = onSheet(vid, 1.0, u);
    float3 dx, dy, p = paper(q, u, points, dx, dy);
    float D = u.view.z, w = (D - p.z) / D;
    float2 ndc = p.xy * 2.0 / u.view.xy;
    float3 n = normalize(cross(dx, dy));
    return { float4(ndc.x, -ndc.y, (0.5 - p.z / 2000.0) * w, w), q, p, n, acos(clamp(n.z, -1.0, 1.0)) };
}

fragment float4 sheet_fragment(Sheet in [[stage_in]], bool facing_ [[front_facing]], texture2d<float> picture [[texture(0)]],
                               texture2d<float> grain [[texture(1)]], texture2d<float> before [[texture(2)]],
                               sampler s [[sampler(0)]], sampler tiled [[sampler(1)]], constant Uniforms &u [[buffer(0)]]) {
    float e = outline(in.q, u.sheet.xy, u.sheet.z);
    float a = saturate(0.5 - e / max(fwidth(e), 1e-4));
    if (a <= 0.004) { discard_fragment(); }
    // The grid runs backwards when one of its ways does.
    bool front = facing_ == ((u.curl.x < 0.0) == (u.curl.y < 0.0));
    // Real scale: fibers a fraction of a point wide, and the slow unevenness of a hand-pressed sheet.
    // Both belong to the sheet, so they bend and fall with it.
    float4 fiber = grain.sample(tiled, in.q / 128.0);
    float4 swell = grain.sample(tiled, in.q / 900.0 + 0.37);
    float3 base = normalize(in.n);
    if (base.z < 0.0) { base = -base; }
    float2 ripple = (swell.ba - 0.5) * 0.02 + (fiber.ba - 0.5) * 0.05;

    float3 n = normalize(base + float3(ripple, 0.0));
\(PaperMetal.lightSource)
    float3 color;
    if (front) {
        float2 uv = in.q / u.sheet.xy + 0.5;
        float4 ink = picture.sample(s, uv, level(0.0));
        // The old words keep their size and their place from the top, so a name that stays does not
        // move as a second line makes the sheet taller. Only within the margins, where words are:
        // the old sheet's edge never shows, and under it there was bare paper. A line the sheet no
        // longer has room for ends with the last line it has, never cut through its letters.
        float y = in.q.y + 0.5 * u.sheet.y;
        if (u.bend.w > 0.0 && abs(in.q.x) < 0.5 * u.sheet.x - 16.0) {
            float4 old = before.sample(s, float2(uv.x, min(y, u.made.w - 8.0) / u.made.w), level(0.0));
            ink = mix(ink, old, u.bend.w * (1.0 - smoothstep(u.sheet.y - 15.0, u.sheet.y - 12.0, y)));
        }
        color = ink.rgb;
        // The paper alone has a grain and dries, never the words.
        float bare = ink.a;
        color *= 1.0 + (fiber.r - 0.5) * 0.05 * bare;
        // Dry: a breath less warmth. Not yellow, not grey.
        color = mix(color, float3(dot(color, float3(0.30, 0.59, 0.11))) * float3(1.012, 1.0, 0.978), 0.30 * u.made.z * bare);
        // The white rim dulls with it.
        color *= 1.0 - 0.055 * u.made.z * smoothstep(-5.0, -3.0, e);
        // Less light, not another color: what the lamp loses the room gives back, a little cool, so
        // cream never turns khaki. More light goes toward white, or cream clips to yellow.
        float dim = 1.0 - min(lit, 1.0);
        color *= 1.0 - 0.62 * dim;
        color = mix(color, dot(color, float3(0.30, 0.59, 0.11)) * float3(0.985, 0.995, 1.02), min(1.5 * dim, 0.6) * bare);
        color = mix(color, float3(1.0), max(lit - 1.0, 0.0) * 1.6 * bare);
        // What a roll above it keeps from the light: the sheet folded back on itself, looked up
        // where it now hangs.
        if (u.curl2.x > 1.6 && u.curl.w > 0.0) {
            float R = 1.0 / u.curl.w;
            float2 at = in.q + float2(-0.35, -0.55) / 0.75 * 2.0 * R;
            float past = dot(at, u.curl.xy) - u.curl.z;
            float2 hangs = at + u.curl.xy * (M_PI_F * R - 2.0 * past);
            color *= 1.0 - 0.32 * soft(outline(hangs, u.sheet.xy, u.sheet.z), 0.5 * R) * (1.0 - smoothstep(0.2, 0.9, in.turn));
        }
        // The valley the loose part rises from keeps some light; the rise catches it.
        float valley = smoothstep(0.0, 0.16, in.turn) * (1.0 - smoothstep(0.16, 0.62, in.turn));
        color *= 1.0 - u.made.y * 0.105 * valley * float3(0.9, 1.0, 1.2);
        color *= 1.0 - u.made.y * 0.13 * smoothstep(0.85, 1.35, in.turn);
        // The room in a satin surface: a broad window, broken by the ripples, stronger where the
        // sheet turns to it.
        float3 r = reflect(float3(0.0, 0.0, -1.0), n);
        float2 w = r.xy - u.light.xy + in.p.xy * float2(0.0011, 0.0045);
        float window = exp(-dot(w * float2(1.5, 2.3), w * float2(1.5, 2.3)) * 5.0);
        float graze = pow(1.0 - saturate(n.z), 3.0);
        color += (1.0 - color) * (0.10 * window * mix(0.25, 1.0, bare) + 0.45 * graze) * u.curl2.w;
    } else {
        // The back: matte, greyer, the glue mottled on it; darkest inside the roll.
        float glue = 0.6 * swell.r + 0.4 * fiber.g;
        color = float3(0.865, 0.855, 0.825) * (0.965 + 0.07 * glue);
        color *= lit;
        color *= mix(0.86, 1.0, max(1.0 - smoothstep(0.0, 7.0, -e), smoothstep(1.7, 2.9, in.turn)));
    }
    // The cut: the sheet's own thickness, bright toward the light and dark away from it.
    float2 g = normalize(float2(dfdx(e), dfdy(e)) + 1e-6);
    float cut = smoothstep(-0.75, -0.2, e);
    float facing = dot(g, normalize(float2(-0.35, -0.55)));
    color = mix(color, color * (facing > 0.0 ? 1.0 + 0.05 * facing : 1.0 + 0.20 * facing), cut);
    // A darker room dims the same sticker, hardly more in the blue: it stays light, never beige.
    color *= mix(float3(0.926, 0.921, 0.912), float3(1.0), u.view.w);
    a *= u.light.w;
    return float4(saturate(color) * a, a);
}
"""

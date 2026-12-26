import DesignSystem
import simd

/// Mirrors `Uniforms` in `frameFoldShaderSource`, field for field.
nonisolated struct FrameFoldUniforms {
    /// The window's size (points), the eye's distance, the display scale.
    var view: SIMD4<Float>
    /// The paper's width, the opening's corner radius, the sheet's thickness (points), how far in it has come.
    var paper: SIMD4<Float>
    /// The app's flat paper, the share of the light's swing the paper takes.
    var ground: SIMD4<Float>
    /// The underside, how much more the grain shows as the light rakes over it.
    var under: SIMD4<Float>
    /// The cut edge, the sheen's strength.
    var edge: SIMD4<Float>
    /// The shadow: its strength at the start and once lifted, its softness in points and per point of height.
    var shade: SIMD4<Float>
    /// How strongly the grain shows, how far light keeps the paper's own hue (dark paper) instead of
    /// going to white.
    var tone: SIMD4<Float>
    /// Per side (`FrameFold.Side`): mean angle, curl, bow, how far open.
    var sides: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)
}

nonisolated enum FrameFoldMesh {
    /// Along a side: enough for the opening's round corners and the paper's give.
    static let columns = 34
    /// Across it: the curl.
    static let rows = 8
    /// Columns given to each round corner.
    static let corner = 8
}

/// The paper frame: four sides mitred at the corners, each turning about the window's own edge, on
/// one grid (instances 0 to 3 the sheets, 4 to 7 their cut edges), and each side's shadow on the
/// page (drawn first). The page is never read: the shadow is black over it and the rest is clear.
/// The light is Plain's one light (`PaperLight.source`), under which flat paper is exactly its
/// own color, and the grain is the app's paper tile, laid on the sheet, so it turns with it.
nonisolated let frameFoldShaderSource = """
#include <metal_stdlib>
using namespace metal;

constant uint COLS = \(FrameFoldMesh.columns);
constant uint ROWS = \(FrameFoldMesh.rows);
constant uint CORNER = \(FrameFoldMesh.corner);

struct Uniforms {
    float4 view;
    float4 paper;
    float4 ground;
    float4 under;
    float4 edge;
    float4 shade;
    float4 tone;
    float4 sides[4];
};

// A side's place: its corner on the window's edge, the way along it, the way in, its length.
struct Frame { float2 origin; float2 along; float2 in; float length; };

static Frame frameOf(uint side, constant Uniforms &u) {
    float w = u.view.x, h = u.view.y;
    if (side == 0) { return { float2(0, 0), float2(1, 0), float2(0, 1), w }; }
    if (side == 1) { return { float2(0, 0), float2(0, 1), float2(1, 0), h }; }
    if (side == 2) { return { float2(w, 0), float2(0, 1), float2(-1, 0), h }; }
    return { float2(0, h), float2(1, 0), float2(0, -1), w };
}

// Perspective about the window's middle: what lies on the page (z = 0) stays where it is.
static float4 project(float3 p, constant Uniforms &u) {
    float D = u.view.z;
    float w = (D - p.z) / D;
    float2 ndc = (p.xy - u.view.xy * 0.5) * 2.0 / u.view.xy;
    return float4(ndc.x, -ndc.y, (0.5 - p.z / 4000.0) * w, w);
}

// Along the opening's edge, corner to corner: (distance along the side, distance in from it). The
// corners are the opening's round ones, the sides meet in them at 45 degrees.
static float2 rim(uint col, float length, constant Uniforms &u) {
    float w = u.paper.x, r = u.paper.y;
    uint c = min(col, COLS - 1 - col);
    float2 at;
    if (c <= CORNER) {
        float a = M_PI_4_F * (1.0 - float(c) / float(CORNER));
        at = float2(w + r - r * sin(a), w + r - r * cos(a));
    } else {
        float span = length - 2.0 * (w + r);
        at = float2(w + r + span * float(c - CORNER) / float(COLS - 1 - 2 * CORNER), w);
    }
    if (col > COLS - 1 - col) { at.x = length - at.x; }
    return at;
}

struct PaperOut {
    float4 position [[position]];
    float2 flat;       // where this paper lies on the flat sheet (points): the grain
    float3 n;
    float3 toEye;
    float across;      // from the hinge, points
    float along;       // 0 to 1
    float side [[flat]];
    float isEdge [[flat]];
};

vertex PaperOut paper_vertex(uint vid [[vertex_id]], uint instance [[instance_id]], constant Uniforms &u [[buffer(0)]]) {
    uint side = instance & 3;
    bool isEdge = instance > 3;
    uint col = vid % COLS;
    float v = float(vid / COLS) / float(ROWS - 1);
    Frame f = frameOf(side, u);
    float2 inner = rim(col, f.length, u);
    float2 first = rim(0, f.length, u);
    float depth = inner.y;
    float share = (inner.x - first.x) / (f.length - 2.0 * first.x);
    float across = isEdge ? depth : v * depth;
    float along = mix(share * f.length, inner.x, across / depth);

    float4 pose = u.sides[side];
    float k = 2.0 * along / f.length - 1.0;
    float mean = max(pose.x - pose.z * k * k, 0.0);
    // The hinge turns last and the inner edge first; the mean stays the side's own angle.
    float hinge = max(mean - 0.5 * pose.y, 0.0);
    float turned = across / u.paper.x;
    float tip = hinge + pose.y * turned;
    float middle = hinge + pose.y * turned * 0.5;
    // The curve's length kept (Simpson's rule): paper bends, it never stretches.
    float in = across * (cos(hinge) + 4.0 * cos(middle) + cos(tip)) / 6.0;
    float up = across * (sin(hinge) + 4.0 * sin(middle) + sin(tip)) / 6.0;
    float slope = -across * cos(middle) * pose.z * 4.0 * k / f.length;

    float3 n = float3(-f.in * sin(tip), cos(tip)) - float3(f.along * slope, 0.0);
    // Not all the way in yet: the whole side stands that much past the window's edge.
    float past = u.paper.x * (1.0 - u.paper.w);
    float3 p = float3(f.origin + f.along * along + f.in * (in - past), up);
    if (isEdge) {
        p -= normalize(n) * u.paper.z * v;
        n = float3(f.in * cos(tip), sin(tip));
    }
    float3 eye = float3(u.view.xy * 0.5, u.view.z);
    return { project(p, u), f.origin + f.along * along + f.in * across, normalize(n), eye - p,
             across, along / f.length, float(side), isEdge ? 1.0 : 0.0 };
}

// Darker toward black, lighter toward white, never another hue (as the Passport card is lit).
// Dark paper keeps its own hue as it brightens: going to white is what made it look like plastic.
static float3 brighter(float3 c, float by, float own) { return c + mix(1.0 - c, c * 5.0, own) * by; }

static float3 lighted(float3 c, float lit, float share, float own) {
    lit = min(1.0 - share * (1.0 - lit), 1.08);
    return lit <= 1.0 ? c * lit : brighter(c, lit - 1.0, own);
}

fragment float4 paper_fragment(PaperOut in [[stage_in]], texture2d<float> grain [[texture(0)]],
                               sampler tiled [[sampler(0)]], constant Uniforms &u [[buffer(0)]]) {
    float3 n = normalize(in.n);
    float open = u.sides[uint(in.side)].w;
    float turn = sin(M_PI_F * open);
    bool isUnder = in.isEdge < 0.5 && dot(n, in.toEye) < 0.0;
    if (isUnder) { n = -n; }
\(PaperLight.source)
    float3 base = in.isEdge > 0.5 ? u.edge.rgb : isUnder ? u.under.rgb : u.ground.rgb;
    float3 tooth = grain.sample(tiled, in.flat * u.view.w / float(grain.get_width()), level(0.0)).rgb - u.ground.rgb;
    // Light that rakes over paper brings its grain out; flat, it is the app's own tile.
    float raking = 1.0 - n.z;
    float3 c = base + tooth * u.tone.x * (1.0 + u.under.w * raking);
    c = lighted(c, lit, u.ground.w, u.tone.y);
    if (in.isEdge < 0.5) {
        // The crease: darker the further the side has opened.
        c *= 1.0 - 0.38 * sin(min(open * 1.3, 1.0) * M_PI_2_F) * (1.0 - smoothstep(0.0, 0.5 * u.paper.x, in.across));
        // One soft sheen, passing along the side as it turns; stronger where it faces the light.
        float d = (in.along - mix(-0.15, 1.15, open)) / 0.2;
        float faces = smoothstep(0.75, 1.05, lit);
        c = brighter(c, exp(-d * d) * turn * u.edge.w * mix(0.35, 1.0, faces), u.tone.y);
    }
    return float4(saturate(c), 1.0);
}

struct ShadeOut {
    float4 position [[position]];
    float across;
    float along;
    float reach [[flat]];
    float soft [[flat]];
    float strength [[flat]];
    float ends [[flat]];
};

// Each side's shadow: a strip of the page along its edge, as far as the light can throw it.
vertex ShadeOut shade_vertex(uint vid [[vertex_id]], uint side [[instance_id]], constant Uniforms &u [[buffer(0)]]) {
    Frame f = frameOf(side, u);
    float4 pose = u.sides[side];
    float3 n = float3(0.0, 0.0, 1.0);
\(PaperLight.source)
    float w = u.paper.x;
    float up = w * sin(pose.x), in = w * cos(pose.x);
    // The inner edge's height, thrown away from the light.
    float reach = in - w * (1.0 - u.paper.w) - dot(f.in, L.xy) / L.z * up;
    float soft = u.shade.z + u.shade.w * up;
    float open = pose.w;
    // It comes in with the paper: a side past the window's edge throws none.
    float strength = mix(u.shade.x, u.shade.y, smoothstep(0.0, 0.45, open)) * u.paper.w
        * (1.0 - smoothstep(0.5, 0.95, open)) * lit;
    float across = (vid >> 1) == 0 ? 0.0 : max(reach + soft, 0.0);
    float along = (vid & 1) == 0 ? 0.0 : f.length;
    float2 p = f.origin + f.along * along + f.in * across;
    return { project(float3(p, 0.0), u), across, along / f.length, reach, soft, strength, w / f.length };
}

fragment float4 shade_fragment(ShadeOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    float a = in.strength * (1.0 - smoothstep(in.reach - in.soft, in.reach + in.soft, in.across));
    // Toward the corners it thins out, as the paper there is cut at 45 degrees.
    float end = min(in.along, 1.0 - in.along);
    a *= mix(0.35, 1.0, smoothstep(0.0, 1.5 * in.ends, end));
    return float4(0.0, 0.0, 0.0, a);
}
"""

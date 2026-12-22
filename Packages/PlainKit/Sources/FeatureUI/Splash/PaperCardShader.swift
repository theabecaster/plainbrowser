#if canImport(UIKit)
import simd

/// Mirrors `Uniforms` in `paperCardShaderSource`, field for field.
nonisolated struct PaperCardUniforms {
    /// The layer's size (points), the eye's distance, the share of the light's swing.
    var view: SIMD4<Float>
    /// The card's width, height and thickness, and its bow (points).
    var card: SIMD4<Float>
    /// cos and sin of the turn, how far the turned slab is pushed back so the face up lies on the
    /// screen's plane, unused.
    var turn: SIMD4<Float>
    /// The sheen band's centre on the card (points from its top left), cos and sin of its inverse turn.
    var sheen0: SIMD4<Float>
    /// The band's width and half height, its strength (0 is none), its blend (0 multiply, 1 plus lighter).
    var sheen1: SIMD4<Float>
    /// The glint's width (it lies where the band does), unused.
    var glint: SIMD4<Float>
    /// The front's paper color (premultiplied, opaque), and how grey the card is (the quiet state).
    var ground: SIMD4<Float>
    /// The card's edge color.
    var edge: SIMD4<Float>
    /// The front's shadow color, and the back's with how much of the back's shadow shows.
    var shadowFront: SIMD4<Float>
    var shadowBack: SIMD4<Float>
    /// The shadow picture's margin around the card, how far it falls per point of height, how high
    /// the card floats over the page, unused (points).
    var shadow: SIMD4<Float>
    /// The code's picture on the back: origin.xy, size.wh (points from the back's top left).
    var codeRect: SIMD4<Float>
    /// How much of the code shows (its fade in), unused.
    var code: SIMD4<Float>
}

/// Metal source for the Passport card's turn (docs/decisions.md, "Passport: the card turns as
/// paper"), drawn by the splash's renderer parts (`PaperMetal`). The card is a slab of paper, an ID-1
/// card's thickness, turning about its vertical axis through its centre: two faces on a
/// `vertex_id`-indexed grid (instance 0 the front, 1 the back, read unmirrored), its edge as a band
/// round the rounded outline, both lit by the dive's light (`PaperMetal.lightSource`). Under it the
/// card's own drop shadow, the same grid idea as the fold's corner shadow: each point of the card's
/// picture dropped to the page by its height, softer where it is higher (smaller mips).
///
/// At 0 and 180 degrees every vertex of the face up lands on its own pixel: the frame is the
/// pictures, texel for texel, so the swap with the live card does not show.
///
/// The front's sheen is drawn here, under the ink, from a one-pixel strip of its gradient, as the
/// live card's overlay places it for the phone's tilt.
nonisolated let paperCardShaderSource = """
#include <metal_stdlib>
using namespace metal;

constant uint FC = \(PaperCardMesh.faceColumns);
constant uint FR = \(PaperCardMesh.faceRows);
constant uint SC = \(PaperCardMesh.shadowColumns);
constant uint SR = \(PaperCardMesh.shadowRows);

struct Uniforms {
    float4 view;       // layer size.wh, eye distance, the share of the light's swing
    float4 card;
    float4 turn;
    float4 sheen0;
    float4 sheen1;
    float4 glint;
    float4 ground;
    float4 edge;
    float4 shadowFront;
    float4 shadowBack;
    float4 shadow;
    float4 codeRect;
    float4 code;
};

// Turned about the vertical axis through the card's centre (x right, y down, z toward the eye),
// then pushed back so the face up at rest lies at z = 0.
static float3 turned(float3 p, constant Uniforms &u) {
    float c = u.turn.x, s = u.turn.y;
    return float3(p.x * c + p.z * s, p.y, -p.x * s + p.z * c - u.turn.z);
}

static float3 turnedNormal(float3 n, constant Uniforms &u) {
    float c = u.turn.x, s = u.turn.y;
    return float3(n.x * c + n.z * s, n.y, -n.x * s + n.z * c);
}

// Perspective about the layer's centre (the card's), the eye `view.z` points away: z = 0 maps 1:1.
static float4 project(float3 p, constant Uniforms &u) {
    float D = u.view.z;
    float w = (D - p.z) / D;
    float2 ndc = p.xy * 2.0 / u.view.xy;
    return float4(ndc.x, -ndc.y, (0.5 - p.z / 4000.0) * w, w);
}

// The paper under the light, at `view.w` of its swing: darker toward black, lighter toward white,
// never another hue (a cream multiplied above 1 clips red and green first and turns yellow-green).
// `c` is premultiplied by `a`.
static float3 lighted(float3 c, float a, float lit, constant Uniforms &u) {
    lit = min(1.0 - u.view.w * (1.0 - lit), 1.06);
    return lit <= 1.0 ? c * lit : c + (a - c) * (lit - 1.0);
}

static float3 greyed(float3 c, constant Uniforms &u) {
    float l = dot(c, float3(0.2126, 0.7152, 0.0722));
    return mix(c, float3(l), u.ground.w);
}

struct FaceOut {
    float4 position [[position]];
    float2 uv;
    float3 n;
    float side;
};

vertex FaceOut face_vertex(uint vid [[vertex_id]], uint side [[instance_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 uv = float2(vid % FC, vid / FC) / float2(FC - 1, FR - 1);
    float w = u.card.x, h = u.card.y, t = u.card.z, bow = u.card.w;
    float k = 2.0 * uv.x - 1.0;
    float s = side == 0 ? 1.0 : -1.0;
    // The very slight bow mid-turn: the middle stands off, the long edges stay.
    float z = s * 0.5 * t + bow * (1.0 - k * k);
    float slope = -4.0 * bow * k / w;
    float3 p = float3((uv.x - 0.5) * w, (uv.y - 0.5) * h, z);
    float3 n = s * normalize(float3(-slope, 0.0, 1.0));
    // The back's picture is read from its own side, so it is never mirrored when it comes up.
    float2 tuv = side == 0 ? uv : float2(1.0 - uv.x, uv.y);
    return { project(turned(p, u), u), tuv, turnedNormal(n, u), float(side) };
}

fragment float4 face_fragment(FaceOut in [[stage_in]],
                              texture2d<float> front [[texture(0)]], texture2d<float> ink [[texture(1)]],
                              texture2d<float> sheen [[texture(2)]], texture2d<float> back [[texture(3)]],
                              texture2d<float> code [[texture(4)]], texture2d<float> glintRow [[texture(5)]],
                              sampler smooth [[sampler(0)]], constant Uniforms &u [[buffer(0)]]) {
    float3 n = normalize(in.n);
\(PaperMetal.lightSource)
    float4 c;
    if (in.side < 0.5) {
        c = front.sample(smooth, in.uv, level(0.0));
        if (u.sheen1.z > 0.0) {
            // The sheen, on the paper under the ink: as the live card's overlay places and blends it.
            float2 d = in.uv * u.card.xy - u.sheen0.xy;
            float2 q = float2(d.x * u.sheen0.z - d.y * u.sheen0.w, d.x * u.sheen0.w + d.y * u.sheen0.z);
            if (abs(q.y) <= u.sheen1.y) {
                // The hue band, then the white glint in front of it, on the paper under the ink:
                // as the live card's light composes them.
                float3 g = u.ground.rgb, lifted = g;
                float su = q.x / u.sheen1.x + 0.5;
                if (su > 0.0 && su < 1.0) {
                    float4 s = sheen.sample(smooth, float2(su, 0.5), level(0.0)) * u.sheen1.z;
                    lifted = u.sheen1.w < 0.5 ? g * (s.rgb + 1.0 - s.a) : min(g + s.rgb, 1.0);
                }
                float gu = q.x / u.glint.x + 0.5;
                if (gu > 0.0 && gu < 1.0) {
                    float4 k = glintRow.sample(smooth, float2(gu, 0.5), level(0.0)) * u.sheen1.z;
                    lifted = u.sheen1.w < 0.5 ? k.rgb + lifted * (1.0 - k.a) : min(lifted + k.rgb, 1.0);
                }
                float under = max(c.a - ink.sample(smooth, in.uv, level(0.0)).r, 0.0);
                c.rgb += (lifted - g) * under;
            }
        }
    } else {
        c = back.sample(smooth, in.uv, level(0.0));
        if (u.code.x > 0.0) {
            // The code, over the back's paper, as the live back lays its image: whole pixels.
            float2 q = (in.uv * u.card.xy - u.codeRect.xy) / u.codeRect.zw;
            if (all(q >= 0.0) && all(q <= 1.0)) {
                float4 k = code.sample(smooth, q, level(0.0)) * u.code.x;
                c = k + c * (1.0 - k.a);
            }
        }
    }
    if (c.a <= 0.002) { discard_fragment(); }
    return float4(greyed(lighted(c.rgb, c.a, lit, u), u), c.a);
}

struct EdgeOut {
    float4 position [[position]];
    float3 n;
};

// The edge: a band round the card's outline (`outline`: point.xy and outward normal.zw, from the
// card's centre), front face to back face.
vertex EdgeOut edge_vertex(uint vid [[vertex_id]], const device float4 *outline [[buffer(1)]], constant Uniforms &u [[buffer(0)]]) {
    float4 o = outline[vid / 2];
    float w = u.card.x, t = u.card.z, bow = u.card.w;
    float k = 2.0 * o.x / w;
    float z = ((vid & 1) == 0 ? 0.5 : -0.5) * t + bow * (1.0 - k * k);
    return { project(turned(float3(o.xy, z), u), u), turnedNormal(float3(o.zw, 0.0), u) };
}

fragment float4 edge_fragment(EdgeOut in [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
    float3 n = normalize(in.n);
\(PaperMetal.lightSource)
    return float4(greyed(lighted(u.edge.rgb, 1.0, lit, u), u), 1.0);
}

struct ShadowOut {
    float4 position [[position]];
    float2 uv;
    float level;
};

// The card's shadow picture, each point dropped to the page by how far the turn lifts it: down
// (away from the light) when nearer the eye, back under the card when it goes toward the page.
vertex ShadowOut shadow_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 uv = float2(vid % SC, vid / SC) / float2(SC - 1, SR - 1);
    float m = u.shadow.x, hover = u.shadow.z;
    float2 size = u.card.xy + 2.0 * m;
    float2 p = (uv - 0.5) * size;
    float z = max(-p.x * u.turn.y - u.turn.z, -0.9 * hover);
    float2 at = float2(p.x * u.turn.x, p.y + u.shadow.y * z);
    return { project(float3(at, 0.0), u), uv, log2(1.0 + max(z, 0.0) / hover) };
}

fragment float4 shadow_fragment(ShadowOut in [[stage_in]], texture2d<float> front [[texture(0)]],
                                texture2d<float> back [[texture(1)]], sampler blur [[sampler(1)]],
                                constant Uniforms &u [[buffer(0)]]) {
    float k = u.shadowBack.w;
    float a = mix(front.sample(blur, in.uv, level(in.level)).r, back.sample(blur, in.uv, level(in.level)).r, k);
    if (a <= 0.002) { discard_fragment(); }
    float3 c = mix(u.shadowFront.rgb, u.shadowBack.rgb, k);
    return float4(greyed(c, u) * a, a);
}
"""

/// The card's meshes. Constants: no card size changes what a turn costs.
nonisolated enum PaperCardMesh {
    /// The faces: enough columns for the bow's curve, few rows (it bends only across).
    static let faceColumns = 24
    static let faceRows = 4
    /// The shadow: dropped per point, so its columns follow the turn's lift.
    static let shadowColumns = 16
    static let shadowRows = 2
    /// Points round each rounded corner of the outline.
    static let cornerSegments = 8

    /// The rounded outline from the card's centre, closed (the first point again at the end): each
    /// entry the point and its outward normal.
    static func outline(width w: Float, height h: Float, radius r: Float) -> [SIMD4<Float>] {
        var out: [SIMD4<Float>] = []
        let corners: [(SIMD2<Float>, Float)] = [
            (SIMD2(w / 2 - r, -h / 2 + r), -.pi / 2), (SIMD2(w / 2 - r, h / 2 - r), 0),
            (SIMD2(-w / 2 + r, h / 2 - r), .pi / 2), (SIMD2(-w / 2 + r, -h / 2 + r), .pi),
        ]
        for (centre, start) in corners {
            for i in 0...cornerSegments {
                let a = start + Float(i) / Float(cornerSegments) * .pi / 2
                let n = SIMD2(cos(a), sin(a))
                out.append(SIMD4(centre.x + r * n.x, centre.y + r * n.y, n.x, n.y))
            }
        }
        out.append(out[0])
        return out
    }
}
#endif

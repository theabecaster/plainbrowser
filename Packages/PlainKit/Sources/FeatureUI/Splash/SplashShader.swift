/// Metal source for the launch dive, compiled at runtime with `makeLibrary(source:)` so the build
/// needs no Metal toolchain.
///
/// The splash is one flat sheet: the icon's field with the mark on it, and an opening in it (the
/// window in the P, less what the fold lies over). Nothing on the sheet moves: the camera goes
/// through the opening, everything scaling about its pivot. So the opening keeps its shape, a circle
/// with the fold's bite, all the way (docs/decisions.md, "Launch splash: one sheet of paper").
///
/// The opening's edge (the window's circle and the fold's free edge) is worked out per pixel from
/// the shapes themselves, so it stays sharp however far the camera has gone in; the pictures are
/// only sampled for their colors. Along the window the paper's own cut edge takes the light: a thin bevel,
/// a little brighter where it faces the light and a little darker where it turns away. On the still
/// first frame the pictures' own edges are used instead, so that frame is the Core Animation splash
/// to the pixel.
///
/// Under the sheet, `hole_*` draws what is in the opening: the dawn, clearing, and the sheet's
/// shadow on whatever is behind it.
///
/// `Uniforms` must match `SplashUniforms` in SplashTimeline.swift, field for field.
nonisolated let splashShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4 view;       // screen centre.xy, size.wh (points)
    float4 hole;       // ring centre.xy, window radius, unused
    float4 cam;        // pivot.xy, zoom, unused
    float4 flap;       // crease normal.xy, crease distance, ring outer radius (points)
    float4 tile;       // mark picture origin.xy, size.wh
    float4 vtile;      // dawn picture origin.xy, size.wh
    float4 shade;      // dawn opacity, dawn zoom, depth strength, 1 on the still first frame
    float4 depth;      // shadow offset.xy, shadow blur, unused
    float4 edge;       // the cut edge: width, how much of it shows, unused, unused
    float4 shadeColor; // what the paper turns to in the shade
    float4 grain;      // the paper's grain: tile origin.xy, tiles per point, strength
};

// From q (from the ring's centre) to its mirror image over the crease.
static float2 mirrored(float2 q, constant Uniforms &u) {
    return q + 2.0 * (u.flap.z - dot(q, u.flap.xy)) * u.flap.xy;
}

// How much of a pixel `px` wide the folded flap covers at q: q is on the flap when its mirror image
// is inside the ring's outer circle.
static float flapCover(float2 q, constant Uniforms &u, float px) {
    return saturate((u.flap.w - length(mirrored(q, u))) / px + 0.5) * saturate((u.flap.z - dot(q, u.flap.xy)) / px + 0.5);
}

// The camera: the flat sheet scaled about the pivot.
static float4 project(float2 at, constant Uniforms &u) {
    float2 p = u.cam.xy + (at - u.cam.xy) * u.cam.z;
    float2 ndc = (p - u.view.xy) * 2.0 / u.view.zw;
    return float4(ndc.x, -ndc.y, 0.0, 1.0);
}

struct SheetOut {
    float4 position [[position]];
    float2 at;      // the sheet's own point here (screen points while still)
};

// The part of the sheet the screen shows.
vertex SheetOut sheet_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 corner = float2(float(vid & 1), float(vid >> 1)) * u.view.zw;
    float2 at = u.cam.xy + (corner - u.cam.xy) / u.cam.z;
    return { project(at, u), at };
}

fragment float4 sheet_fragment(SheetOut in [[stage_in]],
                               texture2d<float> mark [[texture(0)]], texture2d<float> field [[texture(1)]],
                               texture2d<float> paper [[texture(2)]], sampler smooth [[sampler(0)]], sampler exact [[sampler(1)]], sampler stretch [[sampler(2)]],
                               constant Uniforms &u [[buffer(0)]]) {
    float2 q = in.at - u.hole.xy;
    float rho = length(q), r0 = u.hole.z;
    float2 muv = (in.at - u.tile.xy) / u.tile.zw;
    float3 f = field.sample(stretch, in.at / u.view.zw).rgb;
    if (u.grain.w > 0.0) {
        // The grain over the field, as Core Animation lays the same tile: its own texels while still.
        constexpr sampler texels(address::repeat, filter::nearest), between(address::repeat, filter::linear);
        float2 guv = (in.at - u.grain.xy) * u.grain.z;
        float4 g = u.shade.w > 0.5 ? paper.sample(texels, guv) : paper.sample(between, guv, level(0.0));
        f = saturate(f * (1.0 - g.a * u.grain.w) + g.rgb * u.grain.w);
    }
    if (u.shade.w > 0.5) {
        // Nothing has moved: the pictures' own texels and edges, as Core Animation composes them.
        float4 m = mark.sample(exact, muv);
        return rho < r0 + 1.5 ? m : float4(m.rgb + f * (1.0 - m.a), 1.0);
    }
    // Sheet points per pixel here, for an edge one pixel soft at any zoom.
    float px = max(0.5 * (length(dfdx(in.at)) + length(dfdy(in.at))), 1e-4);
    float cover = 1.0 - saturate((r0 - rho) / px + 0.5) * (1.0 - flapCover(q, u, px));
    if (cover <= 0.002) { discard_fragment(); }
    float4 m = mark.sample(smooth, muv, level(0.0));
    // At the opening's edge the picture's texels are part clear: take their color alone, the
    // coverage comes from the shapes.
    float3 c = rho < r0 + 1.5 ? saturate(m.rgb / max(m.a, 0.004)) : m.rgb + f * (1.0 - m.a);

    // The cut edge of the window, on the ring alone: the fold's own edge is as the icon has it.
    float bevel = u.edge.y * (1.0 - smoothstep(0.0, u.edge.x, rho - r0)) * (1.0 - flapCover(q, u, px));
    if (bevel > 0.0) {
        float3 n = normalize(float3(-q / max(rho, 1e-3) * bevel, 1.0));
    \(PaperMetal.lightSource)
        c = lit > 1.0 ? mix(c, float3(1.0), (lit - 1.0) * 1.6) : mix(c, u.shadeColor.rgb, (1.0 - lit) * 0.5);
    }
    return float4(c * cover, cover);
}

struct HoleOut {
    float4 position [[position]];
    float2 at;
};

// A square over the opening, under the sheet.
vertex HoleOut hole_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 corner = float2(float(vid & 1), float(vid >> 1)) * 2.0 - 1.0;
    float2 at = u.hole.xy + corner * (u.hole.z + 28.0);
    return { project(at, u), at };
}

fragment float4 hole_fragment(HoleOut in [[stage_in]], texture2d<float> dawn [[texture(0)]],
                              sampler smooth [[sampler(0)]], sampler exact [[sampler(1)]],
                              constant Uniforms &u [[buffer(0)]]) {
    float2 q = in.at - u.hole.xy;
    if (u.shade.w > 0.5) {
        return dawn.sample(exact, (in.at - u.vtile.xy) / u.vtile.zw);
    }
    // The dawn, a little nearer each frame, clearing.
    float2 vuv = (u.hole.xy + q / u.shade.y - u.vtile.xy) / u.vtile.zw;
    float4 v = dawn.sample(smooth, vuv, level(0.0)) * u.shade.x;
    // The sheet's shadow on what is behind it: light comes through the opening and lands down
    // and right of it, so the shade lies under the top-left edge only. No dimming elsewhere:
    // a veil over the whole opening made the page look like it sat behind dirty glass.
    float2 qs = q - u.depth.xy;
    float blur = u.depth.z;
    float lit = smoothstep(-0.5 * blur, 0.5 * blur, u.hole.z - length(qs)) * (1.0 - flapCover(qs, u, blur));
    float dim = u.shade.z * \(SplashIrisArt.shadowAlpha) * (1.0 - lit);
    return float4(v.rgb, v.a + (1.0 - v.a) * dim);
}
"""

/// Metal source for the splash's fold (docs/decisions.md, "Launch splash: one sheet of paper"),
/// compiled only for a splash that folds. Pteron's sticker peel (~/pteron, AGPL-3.0) was where it
/// began: a flat sheet bent about an axis, both sides lit by one light, its shadow from its height.
/// Here the bend is a curve worked out once a frame (`SplashFoldShape`), a row of the strip for
/// each piece of it, all rows parallel to the crease.
///
/// - `corner_*`: the corner and the narrow part of the ring that follows it, two rows' worth of
///   paper a triangle strip. Its outline is the ring's own circle, worked out per pixel in the flat
///   sheet, so it is the clean curve of the icon at every moment, however the paper lies.
///   Rows run from the ring outward, so what is drawn later is always the paper on top: no depth.
/// - `cast_*`: its one shadow on what lies under it, from each row's real height: the higher, the
///   softer, the fainter and the farther from the light.
/// - `rest_*`: the shadow of the fold at rest, the icon's own picture of it, which the cast shadow
///   turns into as the paper is pressed down.
///
/// The ring itself is the splash's own still sheet (`sheet_*` with the picture that ends where the
/// strip begins). `Uniforms` must match `SplashFoldUniforms` in SplashFold.swift, field for field.
nonisolated let splashFoldShaderSource = """
#include <metal_stdlib>
using namespace metal;

constant uint casters = \(SplashFold.casters);

struct Uniforms {
    float4 view;    // screen centre.xy, size.wh (points)
    float4 ring;    // the ring's centre.xy, outer radius, the window's radius
    float4 bend;    // crease normal.xy, crease distance, eye distance
    float4 rect;    // the corner's paper picture: origin.xy, size.wh (points)
    float4 tile;    // the resting shadow's picture: origin.xy, size.wh
    float4 shade;   // cast shadow's strength, resting shadow's, the cast one's share over the window and off the mark
    float4 span;    // half the strip's length, where the paper starts to bend, unused, unused
    float4 back0;   // the paper's underside, crease to free edge
    float4 back1;
    float4 back2;
    float4 back3;
    float4 shadow;  // the shadow's color, and the paper's in the shade
    float4 deep;    // the underside's color in the shade
};

static float2 across(constant Uniforms &u) { return float2(-u.bend.y, u.bend.x); }

// Perspective about the screen's centre with the eye a set distance away.
static float4 project(float3 pos, constant Uniforms &u) {
    float w = (u.bend.w - pos.z) / u.bend.w;
    float2 ndc = (pos.xy - u.view.xy) * 2.0 / u.view.zw;
    return float4(ndc.x, -ndc.y, 0.0, w);
}

struct CornerOut {
    float4 position [[position]];
    float2 flat;    // this bit of paper in the flat sheet: along the normal, along the crease
    float turned;
};

// `rows`: where the paper is along the normal while flat, where it is now, its height, how far it has turned.
vertex CornerOut corner_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]], constant float4 *rows [[buffer(1)]]) {
    float4 row = rows[vid >> 1];
    float side = (vid & 1) ? u.span.x : -u.span.x;
    float2 at = u.ring.xy + u.bend.xy * row.y + across(u) * side;
    return { project(float3(at, row.z), u), float2(row.x, side), row.w };
}

fragment float4 corner_fragment(CornerOut in [[stage_in]], texture2d<float> paper [[texture(0)]],
                                sampler smooth [[sampler(0)]], sampler exact [[sampler(1)]],
                                constant Uniforms &u [[buffer(0)]]) {
    float r = length(in.flat);
    float px = max(length(float2(dfdx(r), dfdy(r))), 1e-4);
    // Still flat: the picture's own texels, so the first frame is the Core Animation splash's.
    if (in.flat.x <= u.span.y) {
        return paper.sample(exact, (u.ring.xy + u.bend.xy * in.flat.x + across(u) * in.flat.y - u.rect.xy) / u.rect.zw);
    }
    float cover = saturate((u.ring.z - r) / px + 0.5);
    if (cover <= 0.002) { discard_fragment(); }
    bool front = in.turned < M_PI_F * 0.5;
    float s = sin(in.turned), k = cos(in.turned);
    float3 n = front ? float3(-u.bend.xy * s, k) : float3(u.bend.xy * s, -k);
\(PaperMetal.lightSource)
    if (front) {
        // The paper's own color, from inside its picture's soft outline.
        // Moved along the crease only: toward the middle it would leave the picture where that begins.
        float rim = sqrt(max((u.ring.z - 0.8) * (u.ring.z - 0.8) - in.flat.x * in.flat.x, 0.0));
        float2 q = float2(in.flat.x, clamp(in.flat.y, -rim, rim));
        float4 c = paper.sample(smooth, (u.ring.xy + u.bend.xy * q.x + across(u) * q.y - u.rect.xy) / u.rect.zw, level(0.0));
        float3 p = mix(saturate(c.rgb / max(c.a, 0.004)), u.shadow.rgb, \(SplashFold.paperShade) * saturate(1.0 - lit));
        return float4(p * cover, cover);
    }
    float d = saturate((in.flat.x - u.bend.z) / (u.ring.z - u.bend.z));
    float3 b = d < 0.18 ? mix(u.back0.rgb, u.back1.rgb, d / 0.18)
             : d < 0.6 ? mix(u.back1.rgb, u.back2.rgb, (d - 0.18) / 0.42)
             : mix(u.back2.rgb, u.back3.rgb, (d - 0.6) / 0.4);
    return float4(mix(b, u.deep.rgb, saturate(1.0 - lit)) * cover, cover);
}

struct QuadOut {
    float4 position [[position]];
    float2 at;
    float2 uv;
};

// The mark's own picture frame, flat on the screen.
vertex QuadOut quad_vertex(uint vid [[vertex_id]], constant Uniforms &u [[buffer(0)]]) {
    float2 corner = float2(float(vid & 1), float(vid >> 1));
    float2 at = u.tile.xy + corner * u.tile.zw;
    return { project(float3(at, 0.0), u), at, corner };
}

fragment float4 rest_fragment(QuadOut in [[stage_in]], texture2d<float> shadow [[texture(0)]],
                              sampler exact [[sampler(1)]], constant Uniforms &u [[buffer(0)]]) {
    return shadow.sample(exact, in.uv) * u.shade.y;
}

// A soft step, `w` its spread: close to a Gaussian's sum.
static float soft(float x, float w) { return 0.5 + 0.5 * tanh(clamp(1.25 * x / w, -8.0, 8.0)); }

// `rows`: where each piece's shadow falls along the normal, how far it slides along the crease, half its
// length, its softness.
fragment float4 cast_fragment(QuadOut in [[stage_in]], constant Uniforms &u [[buffer(0)]], constant float4 *rows [[buffer(1)]]) {
    float2 q = in.at - u.ring.xy;
    float x = dot(q, u.bend.xy), y = dot(q, across(u));
    float dark = 0.0;
    float before = soft(x - rows[0].x, rows[0].w);
    for (uint i = 1; i < casters; i++) {
        float4 row = rows[i];
        float now = soft(x - row.x, row.w);
        float v = y - row.y;
        dark += abs(now - before) * soft(row.z - v, row.w) * soft(row.z + v, row.w);
        before = now;
    }
    float rho = length(q);
    float window = saturate(u.ring.w - rho + 0.5), off = saturate(rho - u.ring.z + 0.5);
    float share = mix(mix(1.0, u.shade.w, off), u.shade.z, window);
    float a = u.shade.x * share * saturate(dark);
    return float4(u.shadow.rgb * a, a);
}
"""

import simd

/// Mirrors `Uniforms` in `inkFillShaderSource`, field for field.
nonisolated struct InkFillUniforms: Equatable {
    /// The band's width, the surface's place in it, the display's scale, the band's height (points).
    var view: SIMD4<Float>
    /// The main wave: height, waves per point, phase; and the rock at the sides.
    var wave: SIMD4<Float>
    /// The second wave: height, waves per point, phase; and how far behind the far edge stands.
    var second: SIMD4<Float>
    /// Strengths: the rim, the shade, the highlight; unused.
    var light: SIMD4<Float>
    var ink: SIMD4<Float>
    var lit: SIMD4<Float>
    var far: SIMD4<Float>
}

/// Metal source for the ink's surface (docs/decisions.md, "Private pours in as ink"): one pass over the
/// band of rows round it, nothing read but its uniforms. The surface is a height for every x, a sum of
/// sines as in GPU Gems 1, chapter 1 (the idea; no code is taken), so its slope is exact and its edge
/// needs no samples. No page is ever read: the light is made up, the one light from the top left.
nonisolated let inkFillShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4 view;
    float4 wave;
    float4 second;
    float4 light;
    float4 ink;
    float4 lit;
    float4 far;
};

vertex float4 ink_vertex(uint id [[vertex_id]]) {
    return float4(id == 1 ? 3 : -1, id == 2 ? 3 : -1, 0, 1);
}

// Height over the resting surface (points, up), and its slope.
static float2 surface(float x, constant Uniforms &u, float late) {
    float a = u.wave.y * x - u.wave.z + late;
    float b = u.second.y * x + u.second.z + late * 1.7;
    float half_width = u.view.x * 0.5;
    float height = u.wave.x * sin(a) + u.second.x * sin(b) + u.wave.w * (x - half_width) / half_width;
    float slope = u.wave.x * u.wave.y * cos(a) + u.second.x * u.second.y * cos(b) + u.wave.w / half_width;
    return float2(height, slope);
}

fragment half4 ink_fragment(float4 at [[position]], constant Uniforms &u [[buffer(0)]]) {
    float2 p = at.xy / u.view.z;
    float2 s = surface(p.x, u, 0);
    // How deep in the ink, square to the surface.
    float depth = (p.y - (u.view.y - s.x)) / sqrt(1 + s.y * s.y);
    half cover = half(saturate(depth * u.view.z + 0.5));

    // The light: how much this piece of the surface faces the top left.
    half facing = half(saturate(0.5 + s.y * 3.2));
    half uneven = half(0.5 + 0.5 * sin(p.x * 0.0113 + u.wave.z));
    half3 ink = half3(u.ink.rgb), lit = half3(u.lit.rgb);

    // The rim: thin, brightest where the surface turns to the light, almost gone where it turns away.
    half rim = half(exp(-max(depth, 0.0) * 1.15)) * (0.10h + 0.90h * facing * facing) * (0.55h + 0.45h * uneven);
    ink = mix(ink, lit, rim * half(u.light.x));

    // The highlight: soft and wide, a little under the crest, on the slopes that face the light.
    half under = half(exp(-pow((float(depth) - 9.0) / 6.5, 2.0)));
    ink += lit * under * facing * facing * facing * half(u.light.z);

    // What the ink casts on the page above it: dense at the edge, gone within 24 points.
    half away = half(saturate(1.0 + depth / 24.0));
    half shade = half(u.light.y) * away * away * away;
    half4 out = half4(0, 0, 0, shade);

    // The far edge of the surface, seen over the near one.
    if (u.second.w > 0) {
        float2 f = surface(p.x, u, 0.55);
        float beyond = p.y - (u.view.y - f.x - u.second.w);
        half back = half(saturate(beyond * u.view.z + 0.5));
        out = mix(out, half4(half3(u.far.rgb), 1), back);
    }
    out = mix(out, half4(ink, 1), cover);
    // Half a level of noise: soft light on black shows its steps.
    half noise = half(fract(52.9829189 * fract(dot(at.xy, float2(0.06711056, 0.00583715))))) - 0.5h;
    out.rgb += noise * cover * (rim + under * half(u.light.z) > 0.004h ? 1.0h : 0.0h) / 255.0h;
    return out;
}
"""

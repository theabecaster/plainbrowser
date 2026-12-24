import Foundation

/// The one light on Plain's paper: top left, in front of the sheet. What is drawn on the GPU (the
/// splash, the Passport card) takes `source`; pictures made ahead on the CPU (`StartReliefArt`)
/// take `lit`. The two are one formula written twice; `PaperLightTests` holds them together.
public nonisolated enum PaperLight {
    /// The light on paper whose unit normal is `n`, as Metal text; ambient and diffuse are
    /// normalized so flat paper facing the viewer gets exactly 1, so a still frame is its picture.
    /// Declares `L`, `ka`, `kd` and `lit`. Interpolated into the dive's shader where the dive had
    /// these four lines, byte for byte.
    public static let source = """
        float3 L = normalize(float3(-0.35, -0.55, 0.75));     // top left, in front
        const float ka = 0.55, kd = 0.45;
        // Normalized so the flat sheet gets exactly 1.
        float lit = (ka + kd * max(dot(n, L), 0.0)) / (ka + kd * L.z);
    """

    /// `source`'s `lit` for the paper's unit normal: 1 on flat paper, more where it turns to the
    /// light, less where it turns away.
    public static func lit(_ n: SIMD3<Float>) -> Float {
        (ambient + diffuse * max((n * toLight).sum(), 0)) / (ambient + diffuse * toLight.z)
    }

    private static let ambient: Float = 0.55, diffuse: Float = 0.45
    private static let toLight: SIMD3<Float> = {
        let l = SIMD3<Float>(-0.35, -0.55, 0.75)
        return l / (l * l).sum().squareRoot()
    }()
}

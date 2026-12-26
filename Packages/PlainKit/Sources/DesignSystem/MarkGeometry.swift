import CoreGraphics
import Foundation

/// The Stem mark's proportions, in the icon's own units (Brand/tools/gen_icon.py): the one place
/// every drawing of the mark takes its size and its fold from. The intro's animated mark
/// (`StemGeometry`, layers on the 1024 canvas) and the start screen's spinnable mark (`MarkView`, a
/// 600 x 620 box) are two drawings of it, with their own motion and gradients; they agree on the box
/// they fit into a view, so a view sized for one fits the other, and on the folded corner.
public nonisolated enum MarkGeometry {
    /// The ring's outer radius.
    public static let outer: CGFloat = 300
    /// How far the stem drops below the ring.
    public static let stemDrop: CGFloat = 20
    /// The mark's own box: the ring and the stem's drop.
    public static let box = CGSize(width: 2 * outer, height: 2 * outer + stemDrop)
    /// Width over height of the box.
    public static let aspect: CGFloat = box.width / box.height

    // MARK: The fold

    /// The crease: its normal's direction (degrees, y down) and its distance from the ring's centre.
    public static let creaseAngle: CGFloat = -45
    public static let creaseDistance: CGFloat = 222
    /// The crease's unit normal, pointing out of the ring (up and right).
    public static let creaseNormal: CGPoint = {
        let a = creaseAngle * .pi / 180
        return CGPoint(x: cos(a), y: sin(a))
    }()

    /// Where the fold's colors lie, from the crease (0) to the free edge (1).
    public static let foldStops: [CGFloat] = [0, 0.18, 0.6, 1]
    /// The flap's contact shadow on the paper, from the one light at the top left: a soft one under the
    /// lift and a tight one at the edge. Offsets and Gaussian deviations in the icon's units.
    public static let foldShadows: [(dx: CGFloat, dy: CGFloat, deviation: CGFloat, opacity: Double)] = [
        (3, 10, 12, 0.28), (1, 3, 2.5, 0.36),
    ]

    /// The corner the fold turns over, flat, as it was before: the ring's cap past the crease.
    public static func cap(center c: CGPoint, unit: CGFloat = 1) -> [CGPoint] {
        clip(circle(c, outer * unit), through: creasePoint(center: c, unit: unit), normal: creaseNormal, keepPositive: true)
    }

    /// The flap as it lies: the cap mirrored over the crease.
    public static func flap(center c: CGPoint, unit: CGFloat = 1) -> [CGPoint] {
        reflect(cap(center: c, unit: unit), through: creasePoint(center: c, unit: unit), direction: CGPoint(x: -creaseNormal.y, y: creaseNormal.x))
    }

    /// Everything past the crease: what is cut off a ring drawn whole.
    public static func beyondCrease(center c: CGPoint, unit: CGFloat = 1) -> CGPath {
        let p = creasePoint(center: c, unit: unit), n = creaseNormal, far = 2 * outer * unit
        let a = CGPoint(x: p.x - n.y * far, y: p.y + n.x * far), b = CGPoint(x: p.x + n.y * far, y: p.y - n.x * far)
        return polygon([a, b, CGPoint(x: b.x + n.x * far, y: b.y + n.y * far), CGPoint(x: a.x + n.x * far, y: a.y + n.y * far)])
    }

    /// The crease's nearest point to the ring's centre, and the free edge's.
    public static func creasePoint(center c: CGPoint, unit: CGFloat = 1) -> CGPoint {
        CGPoint(x: c.x + creaseNormal.x * creaseDistance * unit, y: c.y + creaseNormal.y * creaseDistance * unit)
    }

    public static func freeEdge(center c: CGPoint, unit: CGFloat = 1) -> CGPoint {
        let at = (2 * creaseDistance - outer) * unit
        return CGPoint(x: c.x + creaseNormal.x * at, y: c.y + creaseNormal.y * at)
    }

    // MARK: Polygons (the same as the generator's)

    public static func circle(_ c: CGPoint, _ r: CGFloat, segments: Int = 360) -> [CGPoint] {
        (0..<segments).map { k in
            let t = 2 * CGFloat.pi * CGFloat(k) / CGFloat(segments)
            return CGPoint(x: c.x + r * cos(t), y: c.y + r * sin(t))
        }
    }

    /// The part of `points` on one side of the line through `p0` with the normal `n`.
    public static func clip(_ points: [CGPoint], through p0: CGPoint, normal n: CGPoint, keepPositive: Bool) -> [CGPoint] {
        func side(_ p: CGPoint) -> CGFloat { (p.x - p0.x) * n.x + (p.y - p0.y) * n.y }
        var out: [CGPoint] = []
        for i in points.indices {
            let a = points[i], b = points[(i + 1) % points.count]
            let sa = side(a), sb = side(b)
            let inA = (sa >= 0) == keepPositive, inB = (sb >= 0) == keepPositive
            if inA { out.append(a) }
            if inA != inB {
                let k = sa / (sa - sb)
                out.append(CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k))
            }
        }
        return out
    }

    /// `points` mirrored over the line through `p0` along `d`.
    public static func reflect(_ points: [CGPoint], through p0: CGPoint, direction d: CGPoint) -> [CGPoint] {
        points.map { p in
            let t = (p.x - p0.x) * d.x + (p.y - p0.y) * d.y
            return CGPoint(x: (p0.x + d.x * t) * 2 - p.x, y: (p0.y + d.y * t) * 2 - p.y)
        }
    }

    public static func polygon(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        return path
    }
}

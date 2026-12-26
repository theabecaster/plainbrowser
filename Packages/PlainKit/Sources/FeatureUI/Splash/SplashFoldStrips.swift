#if canImport(QuartzCore)
import CoreGraphics
import DesignSystem
import QuartzCore
import simd

/// The corner's fold in Core Animation: the same sheet, bend, light and shadow as the renderer's
/// (`SplashFoldShape`), cut into narrow strips along the crease. It plays where there is no renderer: when
/// the splash's is not ready in time, and in the intro's own mark. The render server plays it whole.
///
/// `paper` lies on the ring: the sheet as far as it faces the viewer. `shadow` falls on both, and
/// `underside` hangs over them. All are placed by their owner with the ring's centre at
/// `center`, in lengths of `unit` to a canvas unit.
@MainActor final class SplashFoldStrips {
    let paper = CALayer()
    let shadow = CALayer()
    let underside = CALayer()
    private let cast = CALayer()
    private let level = CALayer(), shadowLevel = CALayer(), undersideLevel = CALayer()
    private struct Strip {
        let front: Side
        /// Only where the paper ends up past the crease: the rest never turns over.
        let back: Side?
        let middle: CGFloat
        let height: CGFloat
        /// The thinnest it is drawn, as a share of its height: half a pixel. On edge it would otherwise
        /// smear the picture's other parts along the whole of its length.
        let least: CGFloat

        /// Each side keeps its own way up, so neither is ever seen turning through nothing.
        func across(_ value: CGFloat, under: Bool) -> CGFloat { under ? min(value, -least) : max(value, least) }
    }
    /// One side of a strip, and what it turns to in the shade.
    private struct Side {
        let layer: CALayer
        let shade: CALayer
    }
    private var strips: [Strip] = []
    private let unit: CGFloat
    private let cell: (half: CGFloat, from: CGFloat, to: CGFloat)
    /// The pictures' height in pixels.
    private let rows: CGFloat

    /// Strips over the paper that can bend: each under a point high in the splash, narrower than what the
    /// bend turns in it while it is wide, and a pixel of overlap under its neighbour.
    static let count = 36
    /// Keyframes over the turn, evenly spaced in time, with the turn's own curve in their values.
    static let steps = 36

    /// `pictures`: `SplashFoldArt.drawStrips` for this `unit`; `pixel`: the length of one of its pixels.
    init(pictures: CGImage, theme: SplashTheme, unit: CGFloat, pixel: CGFloat) {
        self.unit = unit
        rows = CGFloat(pictures.height)
        cell = SplashFoldArt.stripCell(unit: unit, pixel: pixel)
        let n = SplashGeometry.normal
        // Level: x runs along the crease, up is out of the ring.
        let turn = CGAffineTransform(a: -n.y, b: n.x, c: -n.x, d: -n.y, tx: 0, ty: 0)
        for layer in [level, shadowLevel, undersideLevel] { layer.setAffineTransform(turn) }
        paper.addSublayer(level)
        underside.addSublayer(undersideLevel)
        shadow.addSublayer(shadowLevel)
        cast.shadowColor = theme.flapShade.cgColor
        cast.shadowOffset = .zero
        shadowLevel.addSublayer(cast)
        let whole = cell.to - cell.from, step = whole / CGFloat(Self.count)
        for i in 0..<Self.count {
            let from = max(cell.from + step * CGFloat(i) - (i == 0 ? 0 : 1.5 * pixel), cell.from), to = cell.from + step * CGFloat(i + 1)
            func side(_ part: Int, in parent: CALayer) -> Side {
                let side = Side(layer: CALayer(), shade: CALayer())
                side.layer.bounds = CGRect(x: 0, y: 0, width: 2 * cell.half, height: to - from)
                side.shade.frame = side.layer.bounds
                for (part, target) in [(part, side.layer), (part + 2, side.shade)] {
                    target.contents = pictures
                    target.contentsRect = rect(part, from: from, to: to)
                }
                side.layer.addSublayer(side.shade)
                parent.addSublayer(side.layer)
                return side
            }
            let middle = (from + to) / 2
            strips.append(Strip(front: side(0, in: level), back: middle > StemGeometry.creaseDistance * unit ? side(1, in: undersideLevel) : nil,
                                middle: middle, height: to - from, least: pixel / 2 / (to - from)))
        }
        show(0, eye: .zero)
    }

    /// The part of the picture a strip wears.
    private func rect(_ part: Int, from: CGFloat, to: CGFloat) -> CGRect {
        let row = rows / 4, paper = (row - CGFloat(SplashFoldArt.stripGap)) / (cell.to - cell.from)
        return CGRect(x: 0, y: (CGFloat(part) * row + (cell.to - to) * paper) / rows, width: 1, height: (to - from) * paper / rows)
    }

    /// The ring's centre in the layers' own places.
    func place(center: CGPoint, bounds: CGRect) {
        for layer in [paper, shadow, underside] { layer.frame = bounds }
        for layer in [level, shadowLevel, undersideLevel] { layer.position = center }
        // The window takes less of the shadow, as in the renderer.
        let window = CAShapeLayer(), around = CAShapeLayer(), mask = CALayer()
        let r = StemGeometry.inner * unit
        let circle = CGPath(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r), transform: nil)
        let rest = CGMutablePath()
        rest.addRect(bounds)
        rest.addPath(circle)
        around.path = rest
        around.fillRule = .evenOdd
        window.path = circle
        window.fillColor = CGColor(gray: 0, alpha: CGFloat(SplashFold.castOverWindow))
        mask.frame = bounds
        mask.addSublayer(around)
        mask.addSublayer(window)
        shadow.mask = mask
    }

    /// One moment of the turn.
    private struct Moment {
        var position: [CGPoint] = [], across: [CGFloat] = [], along: [CGFloat] = [], turned: [Bool] = [], dark: [CGFloat] = []
        var outline = CGMutablePath(), softness: CGFloat = 0, strength: Float = 0
    }

    /// `eye`: where the eye is, level with the crease and from the ring's centre.
    private func moment(_ progress: Double, eye: CGPoint) -> Moment {
        let shape = SplashFold.shape(progress, unit: unit)
        let distance = CGFloat(SplashFold.eye) * unit / SplashLayout.unit
        let n = SplashGeometry.normal, normal = SIMD3(Float(n.x), Float(n.y), 0)
        var out = Moment()
        func seen(_ along: Float, _ height: Float) -> (y: CGFloat, w: CGFloat) {
            let w = distance / (distance - CGFloat(height))
            return (eye.y + (-CGFloat(along) - eye.y) * w, w)
        }
        for strip in strips {
            let half = strip.height / 2
            let outer = shape.place(Float(strip.middle + half)), inner = shape.place(Float(strip.middle - half)), at = shape.place(Float(strip.middle))
            let a = seen(outer.along, outer.height), b = seen(inner.along, inner.height)
            let w = (a.w + b.w) / 2
            out.position.append(CGPoint(x: eye.x * (1 - w), y: (a.y + b.y) / 2))
            out.across.append((b.y - a.y) / strip.height)
            out.along.append(w)
            let under = at.turned >= .pi / 2, s = sin(at.turned), k = cos(at.turned)
            out.turned.append(under)
            let facing = under ? normal * s + SIMD3(0, 0, -k) : -normal * s + SIMD3(0, 0, k)
            out.dark.append(CGFloat(max(1 - PaperLight.lit(facing), 0) * (under ? 1 : SplashFold.paperShade)))
        }
        let casters = SplashFold.castRows(shape, unit: Float(unit))
        out.outline.addLines(between: casters.map { CGPoint(x: CGFloat($0.y + $0.z), y: -CGFloat($0.x)) }
            + casters.reversed().map { CGPoint(x: CGFloat($0.y - $0.z), y: -CGFloat($0.x)) })
        out.outline.closeSubpath()
        // The renderer's soft step as a Gaussian's radius, of the paper nearest the eye.
        out.softness = CGFloat(casters.reduce(0) { $0 + $1.w }) / CGFloat(casters.count) * 0.64
        out.strength = SplashFold.cast(progress, shape: shape, unit: Float(unit))
        return out
    }

    private func eyeLevel(_ eye: CGPoint) -> CGPoint {
        let n = SplashGeometry.normal, d = CGPoint(x: eye.x - level.position.x, y: eye.y - level.position.y)
        return CGPoint(x: -d.x * n.y + d.y * n.x, y: -(d.x * n.x + d.y * n.y))
    }

    /// Shows the corner at `progress`, still. `eye`: the point of the layers the eye is over.
    func show(_ progress: Double, eye: CGPoint) {
        let now = moment(progress, eye: eyeLevel(eye))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, strip) in strips.enumerated() {
            for (side, under) in [(strip.front, false), (strip.back, true)] {
                guard let side else { continue }
                side.layer.position = now.position[i]
                side.layer.transform = CATransform3DMakeScale(now.along[i], strip.across(now.across[i], under: under), 1)
                side.layer.opacity = now.turned[i] == under ? 1 : 0
                side.shade.opacity = Float(now.dark[i])
            }
        }
        cast.shadowPath = now.outline
        cast.shadowRadius = now.softness
        cast.shadowOpacity = now.strength
        CATransaction.commit()
    }

    /// Plays the turn from `start` over `duration`, with `progress` its curve (0 to 1 of the time to 0 to 1
    /// of the turn), and leaves the corner folded.
    func play(at start: CFTimeInterval, duration: CFTimeInterval, eye: CGPoint, rate: CAFrameRateRange, progress: (Double) -> Double) {
        let level = eyeLevel(eye)
        let moments = (0...Self.steps).map { moment(progress(Double($0) / Double(Self.steps)), eye: level) }
        func play(_ layer: CALayer, _ key: String, _ values: [Any], discrete: Bool = false) {
            let a = CAKeyframeAnimation(keyPath: key)
            // Held steps have one time more than values.
            a.values = discrete ? Array(values.dropLast()) : values
            a.calculationMode = discrete ? .discrete : .linear
            a.beginTime = start
            a.duration = duration
            a.fillMode = .backwards
            a.preferredFrameRateRange = rate
            layer.add(a, forKey: key)
        }
        show(1, eye: eye)
        for (i, strip) in strips.enumerated() {
            for (side, under) in [(strip.front, false), (strip.back, true)] {
                guard let side else { continue }
                play(side.layer, "position", moments.map { $0.position[i] })
                play(side.layer, "transform.scale.x", moments.map { $0.along[i] })
                play(side.layer, "transform.scale.y", moments.map { strip.across($0.across[i], under: under) })
                play(side.layer, "opacity", moments.map { $0.turned[i] == under ? 1 : 0 }, discrete: true)
                play(side.shade, "opacity", moments.map { $0.dark[i] })
            }
        }
        play(cast, "shadowPath", moments.map(\.outline))
        play(cast, "shadowRadius", moments.map(\.softness))
        play(cast, "shadowOpacity", moments.map(\.strength))
    }
}
#endif

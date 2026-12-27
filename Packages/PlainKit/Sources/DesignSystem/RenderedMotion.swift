#if canImport(UIKit)
import QuartzCore
import UIKit

/// Plays a `SpringDriver`'s motion in the render server, so a stall on the main thread (the
/// keyboard starting takes several frames of it) neither freezes nor skips any of it.
///
/// The caller places its views for a value as it would for a finger; this reads what that sets on
/// `layers` at samples of the spring's own curve and hands the result over as keyframes. The driver
/// stays the clock and the truth: whoever takes the motion over asks it where it is
/// (`SpringDriver.catchUp`), ends this and places that value.
///
/// Transform, opacity, position, bounds, corner radius and shadow path of the given layers only. The views are left placed at
/// the end of the motion.
public final class RenderedMotion {
    private struct Look: Equatable {
        var transform: CATransform3D
        var opacity: Float
        var position: CGPoint
        var bounds: CGRect
        var cornerRadius: CGFloat
        var shadowPath: CGPath?

        init(_ layer: CALayer) {
            transform = layer.transform
            opacity = layer.opacity
            position = layer.position
            bounds = layer.bounds
            cornerRadius = layer.cornerRadius
            shadowPath = layer.shadowPath
        }

        /// This, with the place and size a share `t` of the way from `a` to `b`.
        func sized(from a: Look, to b: Look, _ t: CGFloat) -> Look {
            func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { t == 1 ? y : x + (y - x) * t }
            func mix(_ x: CGRect, _ y: CGRect) -> CGRect {
                CGRect(
                    x: mix(x.minX, y.minX), y: mix(x.minY, y.minY), width: mix(x.width, y.width), height: mix(x.height, y.height)
                )
            }
            var look = self
            // These layers are moved, never turned or scaled.
            look.transform = CATransform3DMakeTranslation(
                mix(a.transform.m41, b.transform.m41), mix(a.transform.m42, b.transform.m42), 0
            )
            look.position = CGPoint(x: mix(a.position.x, b.position.x), y: mix(a.position.y, b.position.y))
            look.bounds = mix(a.bounds, b.bounds)
            look.cornerRadius = mix(a.cornerRadius, b.cornerRadius)
            return look
        }

        static func == (a: Look, b: Look) -> Bool {
            CATransform3DEqualToTransform(a.transform, b.transform)
                && a.opacity == b.opacity && a.position == b.position && a.bounds == b.bounds
                && a.cornerRadius == b.cornerRadius && a.shadowPath == b.shadowPath
        }
    }

    private static let keys = ["transform", "opacity", "position", "bounds", "cornerRadius", "shadowPath"]
    private static func key(_ path: String) -> String { "plain.rendered.\(path)" }

    private var playing: [CALayer] = []
    /// Whether layers still carry this motion's keyframes.
    public var isOn: Bool { !playing.isEmpty }

    public init() {}

    /// Where `layer` is drawn in its superlayer while a motion plays it, nil when none does: its
    /// own frame is the motion's end then, and a touch means what is seen.
    public static func drawnFrame(of layer: CALayer) -> CGRect? { drawn(layer)?.frame }

    /// `layer` as it is drawn now while a motion plays it, nil when none does.
    public static func drawn(_ layer: CALayer) -> CALayer? {
        guard keys.contains(where: { layer.animation(forKey: key($0)) != nil }) else { return nil }
        return layer.presentation()
    }

    /// Hands `curve` (`SpringDriver.curve`) to the render server from `start`, in media time.
    /// `place` sets the views for a value; `settle` leaves them as the motion ends.
    ///
    /// `sized` are those of `layers` whose place and size need a layout, set by `size`. They follow the
    /// value in a straight line, so they are laid out at the two ends only and not at every sample:
    /// that would hold the main thread for a frame before the motion starts.
    public func play(
        _ layers: [CALayer], sized: [CALayer] = [], along curve: [SpringDriver.CurvePoint], from start: CFTimeInterval,
        place: (CGFloat) -> Void, size: (CGFloat) -> Void = { _ in }, settle: () -> Void
    ) {
        end()
        guard let length = curve.last?.time, length > 0, let from = curve.first?.value, let to = curve.last?.value else { return settle() }
        let follows = layers.map { layer in sized.contains { $0 === layer } }
        var ends: [[Look]] = []
        for value in [from, to] where !sized.isEmpty {
            size(value)
            ends.append(layers.map { Look($0) })
        }
        let looks: [[Look]] = curve.map { point in
            place(point.value)
            guard let first = ends.first, let last = ends.last else { return layers.map { Look($0) } }
            let share = from == to ? 1 : (point.value - from) / (to - from)
            return layers.enumerated().map { index, layer in
                follows[index] ? Look(layer).sized(from: first[index], to: last[index], share) : Look(layer)
            }
        }
        settle()
        let times = curve.map { NSNumber(value: $0.time / length) }
        for (index, layer) in layers.enumerated() {
            let own = looks.map { $0[index] }
            guard let first = own.first, own.contains(where: { $0 != first }) else { continue }
            let begin = layer.convertTime(start, from: nil)
            func add(_ path: String, _ values: [Any]) {
                let animation = CAKeyframeAnimation(keyPath: path)
                animation.values = values
                animation.keyTimes = times
                animation.calculationMode = .linear
                animation.duration = length
                animation.beginTime = begin
                animation.fillMode = .both
                animation.preferredFrameRateRange = SpringDriver.fullFrameRateRange
                layer.add(animation, forKey: Self.key(path))
            }
            if own.contains(where: { !CATransform3DEqualToTransform($0.transform, first.transform) }) {
                add("transform", own.map { NSValue(caTransform3D: $0.transform) })
            }
            if own.contains(where: { $0.opacity != first.opacity }) { add("opacity", own.map(\.opacity)) }
            if own.contains(where: { $0.position != first.position }) {
                add("position", own.map { NSValue(cgPoint: $0.position) })
            }
            if own.contains(where: { $0.bounds != first.bounds }) { add("bounds", own.map { NSValue(cgRect: $0.bounds) }) }
            if own.contains(where: { $0.cornerRadius != first.cornerRadius }) { add("cornerRadius", own.map(\.cornerRadius)) }
            if own.contains(where: { $0.shadowPath != first.shadowPath }), own.allSatisfy({ $0.shadowPath != nil }) {
                add("shadowPath", own.compactMap(\.shadowPath))
            }
            playing.append(layer)
        }
    }

    /// Starts the keyframes with `other`, an animation on `layer` that belongs to the same motion and
    /// that UIKit gave its own start: at the same moment, or with it at the coming commit.
    public func start(with other: CAAnimation, of layer: CALayer) {
        let start = other.beginTime == 0 ? 0 : layer.convertTime(other.beginTime, to: nil)
        for layer in playing {
            for path in Self.keys {
                let key = Self.key(path)
                guard let copy = layer.animation(forKey: key)?.copy() as? CAAnimation else { continue }
                copy.beginTime = start == 0 ? 0 : layer.convertTime(start, from: nil)
                layer.add(copy, forKey: key)
            }
        }
    }

    /// Takes the keyframes off: the views show what they are placed at.
    public func end() {
        for layer in playing {
            for path in Self.keys { layer.removeAnimation(forKey: Self.key(path)) }
        }
        playing = []
    }
}
#endif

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
/// Transform, opacity, position and bounds of the given layers only. The views are left placed at
/// the end of the motion.
public final class RenderedMotion {
    private struct Look: Equatable {
        var transform: CATransform3D
        var opacity: Float
        var position: CGPoint
        var bounds: CGRect

        init(_ layer: CALayer) {
            transform = layer.transform
            opacity = layer.opacity
            position = layer.position
            bounds = layer.bounds
        }

        static func == (a: Look, b: Look) -> Bool {
            CATransform3DEqualToTransform(a.transform, b.transform)
                && a.opacity == b.opacity && a.position == b.position && a.bounds == b.bounds
        }
    }

    private static let keys = ["transform", "opacity", "position", "bounds"]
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
    public func play(
        _ layers: [CALayer], along curve: [SpringDriver.CurvePoint], from start: CFTimeInterval,
        place: (CGFloat) -> Void, settle: () -> Void
    ) {
        end()
        guard let length = curve.last?.time, length > 0 else { return settle() }
        let looks = curve.map { point in
            place(point.value)
            return layers.map(Look.init)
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
                animation.preferredFrameRateRange = SpringDriver.frameRateRange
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
            playing.append(layer)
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

import Foundation
import SwiftUI

/// The Passport card's turn as numbers: the angle a drag gives, where a release goes, and the
/// settle spring, in degrees. Pure: the render thread and the tests read it.
///
/// The angle is signed: positive turns the card's left edge toward the eye and right, as a
/// finger moving right does. Rest is a multiple of 180; the front is up where cos is
/// positive. A tap always turns the positive way.
nonisolated enum PaperCardMotion {
    static func frontIsUp(_ degrees: Double) -> Bool {
        cos(degrees * .pi / 180) > 0
    }

    static func nearestRest(_ degrees: Double) -> Double {
        (degrees / 180).rounded() * 180
    }

    /// Where a drag starting at `start` may go: half a turn either way from a face at rest, else
    /// between the two faces it was caught between.
    static func range(from start: Double) -> ClosedRange<Double> {
        let rest = nearestRest(start)
        if abs(start - rest) < 0.001 { return (rest - 180)...(rest + 180) }
        let low = (start / 180).rounded(.down) * 180
        return low...(low + 180)
    }

    /// The card's width is half a turn, 1:1, from the first frame.
    static func dragged(from start: Double, translation: Double, width: Double) -> Double {
        let r = range(from: start)
        return min(max(start + translation / max(width, 1) * 180, r.lowerBound), r.upperBound)
    }

    /// A drag that begins at a face at rest: the back may be held as 180 or -180, whichever lets the
    /// finger's direction turn it on without wrapping.
    static func dragStart(atRest rest: Double, translation: Double) -> Double {
        let front = frontIsUp(rest)
        if front { return 0 }
        return translation >= 0 ? -180 : 180
    }

    /// A flick: fast and far enough to mean it.
    static func isFlick(translation: Double, velocity: Double) -> Bool {
        abs(velocity) > 600 && abs(translation) > 12
    }

    /// Where a release at `angle` goes: a flick to the next face its way (within the drag's range),
    /// else the nearer face.
    static func releaseTarget(angle: Double, start: Double, translation: Double, velocity: Double) -> Double {
        let r = range(from: start)
        if isFlick(translation: translation, velocity: velocity) {
            let next = velocity > 0 ? (angle / 180).rounded(.up) * 180 : (angle / 180).rounded(.down) * 180
            let target = next == angle ? angle + (velocity > 0 ? 180 : -180) : next
            return min(max(target, r.lowerBound), r.upperBound)
        }
        return min(max(nearestRest(angle), r.lowerBound), r.upperBound)
    }

    /// The face a tap turns to, the positive way. Mid-turn, the other face from the one the turn
    /// heads for, the nearer way round.
    static func tapTarget(angle: Double, heading: Double?) -> Double {
        guard let heading else {
            let rest = nearestRest(angle)
            return rest + 180
        }
        let other = heading + 180
        let back = heading - 180
        return abs(other - angle) <= abs(back - angle) ? other : back
    }

    /// The angle a turn has travelled from the face it started from, 0 to 180: the haptic latch's
    /// measure.
    static func travelled(_ angle: Double, from origin: Double) -> Double {
        min(abs(angle - origin), 180)
    }

    static func angularVelocity(_ velocity: Double, width: Double) -> Double {
        velocity / max(width, 1) * 180
    }
}

nonisolated struct PaperCardSpring: Sendable, Equatable {
    var from: Double
    var target: Double
    /// Degrees a second at the start.
    var velocity: Double
    var flicked: Bool
    /// When it started, on `CACurrentMediaTime()`'s clock.
    var start: Double
    /// Debug frame strips run it slower (`SpringDriver.debugTimeScale`).
    var timeScale: Double = 1

    var spring: Spring { Spring(duration: 0.32, bounce: flicked ? 0.1 : 0) }

    func value(at time: Double) -> Double {
        let t = max(0, (time - start) * timeScale)
        return from + spring.value(target: target - from, initialVelocity: velocity, time: t)
    }

    func velocity(at time: Double) -> Double {
        let t = max(0, (time - start) * timeScale)
        return spring.velocity(target: target - from, initialVelocity: velocity, time: t)
    }

    /// Landed: within a hundredth of a degree and nearly still, or past the spring's settling time.
    func isSettled(at time: Double) -> Bool {
        let t = (time - start) * timeScale
        if t >= spring.settlingDuration { return true }
        return t > 0.05 && abs(value(at: time) - target) < 0.01 && abs(velocity(at: time)) < 1
    }
}

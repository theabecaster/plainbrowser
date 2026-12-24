import BrowserCore
import DesignSystem
import Foundation
import SwiftUI
import simd

/// The paper frame's shape for every point of the way, 0 (the bars) to 1 (frameless): plain numbers,
/// the same for a spring, a finger and a way back, so what is drawn depends on the progress alone.
nonisolated enum FrameFold {
    /// The frame's sides in the order they let go: from the ones nearest the light to the one
    /// farthest from it.
    enum Side: Int, CaseIterable, Sendable { case top, left, right, bottom }

    /// One side at one moment.
    struct Pose: Equatable, Sendable {
        /// How far this side is on its own way, 0 to 1.
        var open: Double
        /// The side's mean angle off the page, in radians.
        var angle: Double
        /// How much more the inner edge has turned than the hinge: stiff paper gives before it turns.
        var curl: Double
        /// How far the side's ends lag behind its middle.
        var bow: Double
    }

    /// Edge-on to the eye is about 83 degrees; past it the side is off the screen.
    static let fullAngle = 97 * Double.pi / 180
    /// The most the paper gives across its width, and along its length.
    static let mostCurl = 38 * Double.pi / 180
    static let mostBow = 11 * Double.pi / 180

    static func pose(_ side: Side, at progress: Double) -> Pose {
        let stagger = FixedChoices.framelessFoldStagger, last = stagger * Double(Side.allCases.count - 1)
        let open = min(max((progress - stagger * Double(side.rawValue)) / (1 - last), 0), 1)
        let angle = open * fullAngle, give = sin(.pi * open)
        // Never more than the side has turned: the hinge stays down while the inner edge lets go.
        return Pose(open: open, angle: angle, curl: min(mostCurl * give, 1.9 * angle), bow: min(mostBow * give, 0.6 * angle))
    }

    /// How much of the paper shows: none at both ends of the way, so nothing pops in or out.
    static func opacity(at progress: Double) -> Double {
        let t = min(max(progress / FixedChoices.framelessFoldAppears, 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func width(in size: CGSize) -> Double {
        let range = FixedChoices.framelessFoldWidths
        return min(max(min(size.width, size.height) * FixedChoices.framelessFoldWidth, range.lowerBound), range.upperBound)
    }

    // MARK: Time

    /// A move from where the frame is to one of its ends. The renderer's thread and the shell read
    /// the same numbers, so the paper and the bars never part.
    struct Move: Sendable {
        var from: Double
        var to: Double
        var velocity: Double
        var spring: Spring
        /// Media time.
        var start: Double
        /// Frame strips run it slower (`SpringDriver.debugTimeScale`).
        var pace: Double = 1

        func value(at time: Double) -> Double {
            let t = max(0, time - start) * pace
            return from + spring.value(target: to - from, initialVelocity: velocity, time: t)
        }

        /// Seconds from the start to `progress`; nil when it is not on the way.
        func time(passing progress: Double) -> TimeInterval? {
            guard to > from ? from < progress : from > progress else { return nil }
            return (0...240).lazy.map { Double($0) / 240 }.first {
                let value = self.value(at: self.start + $0 / self.pace)
                return self.to > self.from ? value >= progress : value <= progress
            }
        }
    }

    static func spring(to end: Double) -> Spring {
        Spring(duration: end > 0.5 ? FixedChoices.framelessFoldIn : FixedChoices.framelessFoldBack, bounce: 0)
    }

    // MARK: Felt

    /// In: a soft lift as the first side lets go, a crisp end as the last one clears the screen. Back:
    /// one soft landing. The moments are the motion's own; one it has behind it is not played.
    @MainActor static func figure(for move: Move) -> HapticFigure? {
        guard abs(move.to - move.from) > FixedChoices.paperHapticsMinimumWay else { return nil }
        let moments: [(Double, HapticFigure.Style, Double)] = move.to > move.from
            ? [(FixedChoices.framelessFoldAppears, .soft, FixedChoices.framelessHapticLift),
               (FixedChoices.framelessFoldClears, .rigid, FixedChoices.framelessHapticClear)]
            : [(FixedChoices.framelessFoldLands, .soft, FixedChoices.framelessHapticLand)]
        return HapticFigure(move.to > move.from ? "framelessIn" : "framelessBack", taps: moments.compactMap { at, style, intensity in
            move.time(passing: at).map { HapticFigure.Tap(time: $0, style: style, intensity: intensity) }
        })
    }

    /// Where nothing folds (Reduce Motion, Low Power Mode, a hot phone): the one tap that says it.
    @MainActor static func crossfadeFigure(in entering: Bool) -> HapticFigure {
        HapticFigure(entering ? "framelessIn" : "framelessBack", taps: [
            .init(time: 0, style: .soft, intensity: entering ? FixedChoices.framelessHapticLift : FixedChoices.framelessHapticLand),
        ])
    }
}

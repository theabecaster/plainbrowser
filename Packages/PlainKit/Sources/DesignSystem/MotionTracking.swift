#if canImport(UIKit)
import SwiftUI
import UIKit

extension Motion {
    /// A finger moving something 1:1 (a card being flicked, a page pulled toward the gallery).
    /// Each gesture update animates with it, so the spring that ends the gesture starts with the
    /// finger's velocity (WWDC24, "Enhance your UI animations and transitions"). 0.06 s (was
    /// 0.12, 2026-11-28, motion audit): the page trailed a moving finger by ~35 ms (2ζ/ω), four
    /// 120 Hz frames, which read as a rubbery pull; now ~16 ms, two frames, near the card drag's
    /// 1:1, still smoothing touch samples and still carrying the velocity into the release
    /// spring (docs/research/motion-audit.md).
    public static let tracking = Animation.interactiveSpring(duration: 0.06)

    /// `throwClose` for a property animator that starts with a gesture's velocity (pt/s) over
    /// `distance` points: a thrown card that leaves its cell and flies on as a snapshot.
    public static func throwCloseTiming(distance: CGFloat, velocity: CGFloat) -> UISpringTimingParameters {
        let relative = distance != 0 ? velocity / distance : 0
        return UISpringTimingParameters(duration: 0.3, bounce: 0.15, initialVelocity: CGVector(dx: relative, dy: 0))
    }

    /// A card swiped up and away. Started right after `tracking`, it keeps the finger's velocity;
    /// no bounce, since it ends off screen.
    public static let cardThrow = Animation.spring(duration: 0.3, bounce: 0)
    /// `cardThrow` as a value, for `SpringDriver`: a closing card flies on with the finger's
    /// release velocity, frame by frame.
    public static let cardThrowSpring = Spring(duration: 0.3, bounce: 0)
    /// `cardReturn` as a value: a lifted card that stays springs back with the release velocity
    /// (frame by frame, so a finger can grab it again mid-flight).
    public static let cardReturnSpring = Spring(duration: 0.32, bounce: 0.12)
}
#endif

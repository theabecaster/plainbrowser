import CoreGraphics
import SwiftUI

/// A finger's release into the switcher or back to the page: three springs on one clock that
/// carry the pose (`SwitcherSwipe.Pose`) from where the finger left it to an end, each starting at
/// the pace the finger gave it. The transition samples it once a frame and sets what it reads:
/// what shows is always the value last set, so nothing chases anything and a turn-around starts
/// from the place and the pace on screen (docs/research/tab-gallery-feel.md).
struct SwitcherSettle {
    let spring: Spring
    /// When the springs started, on the display link's clock.
    let start: CFTimeInterval
    let from: SwitcherSwipe.Pose
    /// The progress it ends at (0 the page, 1 the card); the offset ends at zero.
    let end: CGFloat
    /// The pose's pace at the release, per second.
    let velocity: SwitcherSwipe.Pose

    func pose(at time: CFTimeInterval) -> SwitcherSwipe.Pose {
        let t = max(0, time - start)
        return SwitcherSwipe.Pose(
            progress: from.progress
                + spring.value(target: end - from.progress, initialVelocity: velocity.progress, time: t),
            offset: CGPoint(
                x: from.offset.x + spring.value(target: -from.offset.x, initialVelocity: velocity.offset.x, time: t),
                y: from.offset.y + spring.value(target: -from.offset.y, initialVelocity: velocity.offset.y, time: t)
            )
        )
    }

    /// The pose's pace at `time`, per second: what a turn-around starts with.
    func velocity(at time: CFTimeInterval) -> SwitcherSwipe.Pose {
        let t = max(0, time - start)
        return SwitcherSwipe.Pose(
            progress: spring.velocity(target: end - from.progress, initialVelocity: velocity.progress, time: t),
            offset: CGPoint(
                x: spring.velocity(target: -from.offset.x, initialVelocity: velocity.offset.x, time: t),
                y: spring.velocity(target: -from.offset.y, initialVelocity: velocity.offset.y, time: t)
            )
        )
    }
}

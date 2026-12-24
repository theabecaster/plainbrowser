#if canImport(UIKit)
import SwiftUI
import UIKit

extension Motion {
    // A finger moving something 1:1 has no animation here: the gesture's update sets the values,
    // and the release starts its springs at the finger's pace (docs/ui-motion.md, section 3). The
    // interactive spring that used to run on every update (`tracking`, 0.06 s) trailed the finger
    // by 30-40 ms at an uneven pace (docs/research/tab-gallery-feel.md).

    /// A card swiped up and away. It keeps the finger's velocity;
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

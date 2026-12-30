#if canImport(UIKit)
import SwiftUI
import UIKit

extension Motion {
    // A finger moving something 1:1 has no animation here (docs/ui-motion.md): even a very short
    // interactive spring trails the finger by 30-40 ms.

    /// A card swiped up and away. It keeps the finger's velocity; no bounce, since it ends off
    /// screen.
    public static let cardThrow = Animation.spring(duration: 0.3, bounce: 0)
    /// `cardThrow` for `SpringDriver`.
    public static let cardThrowSpring = Spring(duration: 0.3, bounce: 0)
    /// `cardReturn` for `SpringDriver`, so a finger can grab the card again mid-flight.
    public static let cardReturnSpring = Spring(duration: 0.32, bounce: 0.12)
}
#endif

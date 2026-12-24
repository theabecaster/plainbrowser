#if canImport(UIKit)
import QuartzCore

/// When background work that must still hold the main thread for a few frames may run: not while
/// a launch animation plays (the splash, the launch picture fading to its page), and not right
/// after a touch, so a scroll, a swipe or a tap never meets it.
///
/// The one user is the content-rule compile after a first install or a format change: WebKit
/// parses each list's JSON on the main thread before it compiles on its own queue, 6 to 40 ms a
/// list on the simulator (docs/decisions.md, "Content blocking lists"). The priority list goes at
/// once, since a restored page waits for it; the others wait here.
@MainActor
public enum MainThreadQuiet {
    /// Media time (`CACurrentMediaTime`) of the last touch event in a browser window.
    public static var lastTouch: CFTimeInterval = 0
    /// Launch animations on screen now (`hold()`).
    public private(set) static var holds = 0

    /// A launch animation started: work waits until every hold is released.
    public static func hold() { holds += 1 }

    /// The animation ended (released once per `hold()`).
    public static func release() { holds = max(0, holds - 1) }

    /// True when no launch animation plays and no touch came in the last `afterTouch`.
    public static func isQuiet(afterTouch: Duration) -> Bool {
        holds == 0 && CACurrentMediaTime() - lastTouch >= Double(afterTouch.components.seconds)
            + Double(afterTouch.components.attoseconds) / 1e18
    }

    /// Returns once `isQuiet(afterTouch:)`, or after `longest` at most, so the work never waits
    /// on a hold that was not released or on endless scrolling. The values are the caller's
    /// (`FixedChoices.mainThreadQuietAfterTouch`, `mainThreadQuietLongestWait`).
    public static func wait(afterTouch: Duration, longest: Duration) async {
        let deadline = ContinuousClock.now + longest
        while !isQuiet(afterTouch: afterTouch), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
#endif

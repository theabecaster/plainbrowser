#if canImport(UIKit)
import SwiftUI
import UIKit

/// Completions that must run, for animations UIKit runs through its SwiftUI bridge
/// (`UIView.animate(_:changes:completion:)`, `Motion.animate(_:)` with an `Animation`).
///
/// The bridge has more than once never called its completion: the Share extension's card left
/// and the extension never closed; a hidden button's fade never ended; the start screen's fade at
/// a return after a long time stayed open (docs/decisions.md, "UI test idle stalls" and "Bridged
/// completions"). A completion that closes, removes a view, ends a session or an extension,
/// saves, calls back, resets state or gives input back is wrapped in `ensured`: it runs when the
/// bridge calls it back, or at the curve's end plus `ensuredMargin` if the bridge never does,
/// whichever comes first, and only once. The motion itself is the bridge's, unchanged.
///
/// `scripts/lib/bridged_completion_lint.py` fails on a bridged animation whose completion is not
/// `ensured(...)`, unless a `// cosmetic completion: <reason>` comment says nothing depends on it.
extension Motion {
    /// How long past the curve's own end the fallback waits for the bridge's call. The bridge
    /// calls back by the spring's settling time (`DesignSystemTests.MotionEnsuredTests`), so the
    /// fallback never cuts into an animation still drawing.
    public static let ensuredMargin: TimeInterval = 0.25

    /// `work` as a completion that always runs once: at the bridge's call, or `duration` plus
    /// `ensuredMargin` after this call if the bridge never calls. Pass it straight as the
    /// animation's `completion:`, so its clock starts with the animation.
    /// - Parameter duration: when the animation is at rest: its delay plus its curve's length
    ///   (a spring's `settlingDuration`).
    public static func ensured(within duration: TimeInterval, _ work: @escaping @MainActor () -> Void) -> () -> Void {
        let once = EnsuredCompletion(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + ensuredWait(within: duration)) {
            MainActor.assumeIsolated { once.run(missed: true) }
        }
        return { MainActor.assumeIsolated { once.run(missed: false) } }
    }

    /// How long `ensured(within:)` waits for the bridge before it runs the work itself.
    static func ensuredWait(within duration: TimeInterval) -> TimeInterval {
        var wait = max(0, duration) + ensuredMargin
        #if DEBUG
        // Frame strips (`-PlainAnimationSpeed`) slow the bridge's animations by this share.
        if SpringDriver.debugTimeScale > 0 { wait /= SpringDriver.debugTimeScale }
        #endif
        return wait
    }

    /// `ensured(within:)` for an animation made from `spring` (`Animation.spring(spring)`, or a
    /// token whose `Spring` twin is `spring`), started after `delay`.
    public static func ensured(
        _ spring: Spring, delay: TimeInterval = 0, _ work: @escaping @MainActor () -> Void
    ) -> () -> Void {
        ensured(within: delay + spring.settlingDuration, work)
    }

    /// How many ensured completions the bridge never called, run at their deadline instead. Tests
    /// read it.
    @_spi(Testing) public private(set) static var ensuredMissed = 0

    fileprivate static func noteMissed() { ensuredMissed += 1 }
}

/// Runs its work once, whichever caller comes first.
private final class EnsuredCompletion {
    private var work: (@MainActor () -> Void)?

    init(_ work: @escaping @MainActor () -> Void) {
        self.work = work
    }

    func run(missed: Bool) {
        guard let work else { return }
        self.work = nil
        if missed { Motion.noteMissed() }
        work()
    }
}
#endif

#if canImport(UIKit)
import SwiftUI
import UIKit

/// Completions that must run, for animations UIKit runs through its SwiftUI bridge
/// (`UIView.animate(_:changes:completion:)`, `Motion.animate(_:)` with an `Animation`).
///
/// The bridge sometimes never calls its completion (docs/decisions.md, "Bridged completions"). One
/// that closes, removes a view, ends a session, saves, calls back, resets state or gives input back
/// is wrapped in `ensured`: it runs at the bridge's call, or at the curve's end plus `ensuredMargin`,
/// and only once.
///
/// `scripts/lib/bridged_completion_lint.py` fails on a bridged completion that is not `ensured(...)`,
/// unless a `// cosmetic completion: <reason>` comment says nothing depends on it.
extension Motion {
    /// How long past the curve's own end the fallback waits. The bridge calls back by the spring's
    /// settling time, so the fallback never cuts into an animation still drawing.
    public static let ensuredMargin: TimeInterval = 0.25

    /// `work` as a completion that always runs once. Pass it straight as the animation's `completion:`,
    /// so its clock starts with the animation.
    /// - Parameter duration: when the animation is at rest: its delay plus its curve's length (a spring's
    ///   `settlingDuration`).
    public static func ensured(within duration: TimeInterval, _ work: @escaping () -> Void) -> () -> Void {
        let once = EnsuredCompletion(work)
        DispatchQueue.main.asyncAfter(deadline: .now() + ensuredWait(within: duration)) {
            MainActor.assumeIsolated { once.run(missed: true) }
        }
        return { MainActor.assumeIsolated { once.run(missed: false) } }
    }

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
        _ spring: Spring, delay: TimeInterval = 0, _ work: @escaping () -> Void
    ) -> () -> Void {
        ensured(within: delay + spring.settlingDuration, work)
    }

    /// Completions the bridge never called, run at their deadline instead (tests).
    @_spi(Testing) public private(set) static var ensuredMissed = 0

    fileprivate static func noteMissed() { ensuredMissed += 1 }
}

private final class EnsuredCompletion {
    private var work: (() -> Void)?

    init(_ work: @escaping () -> Void) {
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

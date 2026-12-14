#if canImport(UIKit)
import DesignSystem
import os
import PerfSignposts
import UIKit

/// Owns the leaving-page snapshots in flight after a tab on screen closes outside the gallery
/// (docs/ui-motion.md, "Motion tokens", "A tab closing"). Each snapshot rises, shrinks slightly
/// and fades over the next tab (or the start screen), which is already live underneath.
///
/// Uses render-server snapshots (`snapshotView(afterScreenUpdates: false)`) and animates only
/// transform and alpha, with at most two covers in flight so rapid closes never stack work.
@MainActor
final class PageCloseCovers {
    private static let maxInFlight = 2

    /// An open `tab.closeMotion` ("page") signpost interval started before snapshot capture,
    /// handed to `play(_:in:pending:)` or ended via `skip()` when the close skips the cover.
    @MainActor
    final class Pending {
        private var interval: OSSignpostIntervalState?

        /// Whether the interval is still open, exposed for tests.
        var isOpen: Bool { interval != nil }

        fileprivate init(interval: OSSignpostIntervalState) {
            self.interval = interval
        }

        /// Ends the interval as skipped when no cover is played. Calling more than once, or
        /// after `play(_:in:pending:)` has taken the interval, does nothing.
        func skip() {
            guard let interval else { return }
            self.interval = nil
            Signposts.signposter.endInterval(Signposts.tabCloseMotion, interval, "skipped")
        }

        fileprivate func take() -> OSSignpostIntervalState? {
            defer { interval = nil }
            return interval
        }

        isolated deinit {
            skip()
        }
    }

    private final class Entry {
        let view: UIView
        let interval: OSSignpostIntervalState?

        init(view: UIView, interval: OSSignpostIntervalState?) {
            self.view = view
            self.interval = interval
        }
    }

    private var entries: [Entry] = []

    /// Covers currently in flight, exposed for tests.
    var count: Int { entries.count }

    /// Begins a `tab.closeMotion` ("page") signpost interval before taking a snapshot, so the
    /// metric covers snapshot capture, tab replacement and layout as well as the motion itself.
    /// Pass the returned token to `play(_:in:pending:)`, or call `skip()` if no cover is played.
    func begin() -> Pending {
        Pending(interval: Self.beginInterval())
    }

    /// Places `cover` on top of `clip`'s subviews and animates it away. When two covers are
    /// already in flight, the oldest is removed at once with no animation before this one begins.
    /// When `pending` is supplied (from `begin()`), its open signpost interval is used instead of
    /// starting a new one.
    func play(_ cover: UIView, in clip: UIView, pending: Pending? = nil) {
        while entries.count >= Self.maxInFlight {
            let oldest = entries.removeFirst()
            interrupt(oldest)
        }
        cover.isUserInteractionEnabled = false
        clip.addSubview(cover)
        let interval: OSSignpostIntervalState?
        if let pending {
            interval = pending.take()
        } else {
            interval = Self.beginInterval()
        }
        let entry = Entry(view: cover, interval: interval)
        entries.append(entry)
        if Motion.prefersCrossfade {
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: { cover.alpha = 0 },
                completion: { [weak self] _ in self?.finish(entry) }
            )
        } else {
            Motion.animate(spring: Motion.surfaceLeaveSpring, changes: {
                cover.transform = CGAffineTransform(translationX: 0, y: -Motion.rowRise)
                    .scaledBy(x: Motion.closeScale, y: Motion.closeScale)
                cover.alpha = 0
            }, completion: { [weak self] in
                self?.finish(entry)
            })
        }
    }

    /// Removes every cover in flight at once, ending each signpost interval as interrupted.
    func removeAll() {
        guard !entries.isEmpty else { return }
        let active = entries
        entries = []
        for entry in active {
            interrupt(entry)
        }
    }

    private static func beginInterval() -> OSSignpostIntervalState {
        let signposter = Signposts.signposter
        return signposter.beginInterval(Signposts.tabCloseMotion, id: signposter.makeSignpostID(), "page")
    }

    private func finish(_ entry: Entry) {
        guard let index = entries.firstIndex(where: { $0 === entry }) else { return }
        entries.remove(at: index)
        entry.view.removeFromSuperview()
        if let interval = entry.interval {
            Signposts.signposter.endInterval(Signposts.tabCloseMotion, interval)
        }
    }

    private func interrupt(_ entry: Entry) {
        entry.view.layer.removeAllAnimations()
        entry.view.removeFromSuperview()
        if let interval = entry.interval {
            Signposts.signposter.endInterval(Signposts.tabCloseMotion, interval, "interrupted")
        }
    }

    isolated deinit {
        removeAll()
    }
}
#endif

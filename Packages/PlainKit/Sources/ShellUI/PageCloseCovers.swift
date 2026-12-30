#if canImport(UIKit)
import DesignSystem
import os
import PerfSignposts
import SwiftUI
import UIKit

/// The snapshots of pages leaving after a tab on screen closes outside the gallery (docs/ui-motion.md, "Motion tokens", "A tab closing").
/// Each rises and shrinks on an opaque card over the live incoming page. At most two stay in flight, so rapid closes never stack work.
@MainActor
final class PageCloseCovers {
    private static let maxInFlight = 2

    /// Fades only at the end, so the two pages' text never sit at mid-alpha together.
    static let pageCoverFadeShare: Double = 0.28

    /// An open `tab.closeMotion` signpost interval, started before the snapshot is taken.
    @MainActor
    final class Pending {
        private var interval: OSSignpostIntervalState?

        var isOpen: Bool { interval != nil }

        fileprivate init(interval: OSSignpostIntervalState) {
            self.interval = interval
        }

        /// No cover is played. Does nothing the second time, or after `play(_:in:pending:)` has taken the interval.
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

    @MainActor
    private final class Entry {
        let view: UIView
        let inner: UIView?
        let interval: OSSignpostIntervalState?
        var remainingCompletions: Int

        init(view: UIView, inner: UIView? = nil, interval: OSSignpostIntervalState?, completions: Int = 1) {
            self.view = view
            self.inner = inner
            self.interval = interval
            self.remainingCompletions = completions
        }
    }

    private var entries: [Entry] = []

    var count: Int { entries.count }

    /// Call before taking a snapshot, so the metric covers the snapshot, the tab's replacement and layout. Then `play(_:in:pending:)` or `skip()`.
    func begin() -> Pending {
        Pending(interval: Self.beginInterval())
    }

    /// With two covers in flight the oldest is removed at once.
    func play(_ cover: UIView, in clip: UIView, pending: Pending? = nil) {
        while entries.count >= Self.maxInFlight {
            let oldest = entries.removeFirst()
            interrupt(oldest)
        }
        cover.isUserInteractionEnabled = false
        let interval: OSSignpostIntervalState?
        if let pending {
            interval = pending.take()
        } else {
            interval = Self.beginInterval()
        }
        if Motion.prefersCrossfade {
            clip.addSubview(cover)
            let entry = Entry(view: cover, interval: interval)
            entries.append(entry)
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: { cover.alpha = 0 },
                completion: { [weak self] _ in self?.finish(entry) }
            )
        } else {
            let outer = UIView(frame: cover.frame)
            outer.isUserInteractionEnabled = false
            outer.clipsToBounds = false
            let dark = clip.traitCollection.userInterfaceStyle == .dark
            outer.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: clip.traitCollection).cgColor
            outer.layer.shadowOpacity = dark ? 0.5 : 0.16
            outer.layer.shadowRadius = 14
            outer.layer.shadowOffset = CGSize(width: 0, height: 4)
            outer.layer.shadowPath = UIBezierPath(roundedRect: outer.bounds, cornerRadius: Radius.large).cgPath

            let inner = UIView(frame: outer.bounds)
            inner.backgroundColor = Palette.surface
            inner.layer.cornerCurve = .continuous
            inner.layer.cornerRadius = 0
            inner.clipsToBounds = true
            cover.frame = inner.bounds
            inner.addSubview(cover)
            outer.addSubview(inner)
            clip.addSubview(outer)

            let entry = Entry(view: outer, inner: inner, interval: interval, completions: 2)
            entries.append(entry)

            let duration = Motion.surfaceLeaveSpring.duration
            let lead = duration * (1 - Self.pageCoverFadeShare)
            let fade = duration * Self.pageCoverFadeShare

            Motion.animate(spring: Motion.surfaceLeaveSpring, changes: {
                outer.transform = CGAffineTransform(translationX: 0, y: -Motion.rowRise)
                    .scaledBy(x: Motion.closeScale, y: Motion.closeScale)
                inner.layer.cornerRadius = Radius.large
            }, completion: { [weak self] in
                self?.animationDidComplete(entry)
            })
            UIView.animate(
                withDuration: fade, delay: lead,
                options: [.curveEaseIn, .allowUserInteraction],
                animations: { outer.alpha = 0 },
                completion: { [weak self] _ in self?.animationDidComplete(entry) }
            )
        }
    }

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

    private func animationDidComplete(_ entry: Entry) {
        guard entry.remainingCompletions > 0 else { return }
        entry.remainingCompletions -= 1
        guard entry.remainingCompletions == 0 else { return }
        finish(entry)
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
        entry.remainingCompletions = 0
        entry.view.layer.removeAllAnimations()
        entry.inner?.layer.removeAllAnimations()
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

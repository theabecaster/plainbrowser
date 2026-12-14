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

    private final class Entry {
        let view: UIView
        let interval: OSSignpostIntervalState

        init(view: UIView, interval: OSSignpostIntervalState) {
            self.view = view
            self.interval = interval
        }
    }

    private var entries: [Entry] = []

    /// Covers currently in flight, exposed for tests.
    var count: Int { entries.count }

    /// Places `cover` on top of `clip`'s subviews and animates it away. When two covers are
    /// already in flight, the oldest is removed at once with no animation before this one begins.
    func play(_ cover: UIView, in clip: UIView) {
        while entries.count >= Self.maxInFlight {
            let oldest = entries.removeFirst()
            interrupt(oldest)
        }
        cover.isUserInteractionEnabled = false
        clip.addSubview(cover)
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.tabCloseMotion, id: signposter.makeSignpostID(), "page")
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

    private func finish(_ entry: Entry) {
        guard let index = entries.firstIndex(where: { $0 === entry }) else { return }
        entries.remove(at: index)
        entry.view.removeFromSuperview()
        Signposts.signposter.endInterval(Signposts.tabCloseMotion, entry.interval)
    }

    private func interrupt(_ entry: Entry) {
        entry.view.layer.removeAllAnimations()
        entry.view.removeFromSuperview()
        Signposts.signposter.endInterval(Signposts.tabCloseMotion, entry.interval, "interrupted")
    }

    isolated deinit {
        removeAll()
    }
}
#endif

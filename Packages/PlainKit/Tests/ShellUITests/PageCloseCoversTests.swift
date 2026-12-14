#if canImport(UIKit)
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// Leaving-page covers played when a tab on screen closes outside the gallery (`PageCloseCovers`):
/// at most two covers stay in flight, interruption removes every cover and its animations at once,
/// and the leaving page animates as an opaque rounded card with a late fade.
@MainActor
struct PageCloseCoversTests {
    @Test func playingThreeCoversCapsAtTwoAndDropsTheOldest() {
        let covers = PageCloseCovers()
        let clip = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let first = UIView(frame: clip.bounds)
        let second = UIView(frame: clip.bounds)
        let third = UIView(frame: clip.bounds)

        covers.play(first, in: clip)
        #expect(covers.count <= 2)
        #expect(covers.count == 1)

        covers.play(second, in: clip)
        #expect(covers.count <= 2)
        #expect(covers.count == 2)

        covers.play(third, in: clip)
        #expect(covers.count == 2)
        #expect(clip.subviews.count == 2)
        #expect(!first.isDescendant(of: clip))
        #expect(second.isDescendant(of: clip))
        #expect(third.isDescendant(of: clip))
    }

    @Test func removeAllClearsEveryCoverFromTheClip() {
        let covers = PageCloseCovers()
        let clip = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let first = UIView(frame: clip.bounds)
        let second = UIView(frame: clip.bounds)

        covers.play(first, in: clip)
        covers.play(second, in: clip)
        #expect(covers.count == 2)

        let added = clip.subviews
        let inners = added.flatMap(\.subviews)

        covers.removeAll()
        #expect(covers.count == 0)
        #expect(clip.subviews.isEmpty)
        #expect(!first.isDescendant(of: clip))
        #expect(!second.isDescendant(of: clip))
        for view in added + inners {
            #expect((view.layer.animationKeys() ?? []).isEmpty)
        }
    }

    @Test func playWrapsSnapshotInOpaqueCardWithLateFade() throws {
        guard !Motion.prefersCrossfade else { return }

        let covers = PageCloseCovers()
        let clip = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let snapshot = UIView(frame: clip.bounds)

        covers.play(snapshot, in: clip)

        #expect(clip.subviews.count == 1)
        let outer = try #require(clip.subviews.first)
        #expect(outer !== snapshot)
        let inner = try #require(outer.subviews.first)
        #expect(inner !== snapshot)
        #expect(inner.subviews.contains { $0 === snapshot })
        #expect(snapshot.superview === inner)

        #expect(abs(outer.transform.ty - (-Motion.rowRise)) < 0.001)
        #expect(abs(outer.transform.a - Motion.closeScale) < 0.001)
        #expect(abs(outer.transform.d - Motion.closeScale) < 0.001)

        #expect(inner.clipsToBounds)
        #expect(abs(inner.layer.cornerRadius - Radius.large) < 0.001)

        #expect(outer.layer.shadowPath != nil)
        #expect(outer.layer.shadowRadius == 14)

        #expect(outer.alpha == 0)
        let keys = outer.layer.animationKeys() ?? []
        let opacityAnimation = outer.layer.animation(forKey: "opacity")
            ?? keys.compactMap { outer.layer.animation(forKey: $0) }
                .first { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" }
        let opacity = try #require(opacityAnimation)
        let moveAnimation = outer.layer.animation(forKey: "transform")
            ?? keys.compactMap { outer.layer.animation(forKey: $0) }
                .first {
                    let keyPath = ($0 as? CAPropertyAnimation)?.keyPath
                    return keyPath == "transform" || keyPath == "position"
                }
        let move = try #require(moveAnimation)
        #expect(opacity.beginTime > move.beginTime)
    }

    @Test func skippingPendingIntervalTwiceIsSafe() {
        let covers = PageCloseCovers()
        let pending = covers.begin()
        #expect(pending.isOpen)

        pending.skip()
        #expect(!pending.isOpen)

        pending.skip()
        #expect(!pending.isOpen)
        #expect(covers.count == 0)
    }

    @Test func playWithPendingIntervalAddsOneCover() {
        let covers = PageCloseCovers()
        let clip = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let cover = UIView(frame: clip.bounds)

        let pending = covers.begin()
        #expect(pending.isOpen)
        covers.play(cover, in: clip, pending: pending)

        #expect(!pending.isOpen)
        #expect(covers.count == 1)
        #expect(cover.isDescendant(of: clip))

        // Calling skip after play already consumed the interval does nothing.
        pending.skip()
        #expect(covers.count == 1)
    }
}
#endif

#if canImport(UIKit)
import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// Leaving-page covers played when a tab on screen closes outside the gallery (`PageCloseCovers`):
/// at most two covers stay in flight, interruption removes every cover at once, and the leaving
/// page animates to its rise, scale and zero-alpha target.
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
        #expect(first.superview == nil)
        #expect(second.superview === clip)
        #expect(third.superview === clip)
    }

    @Test func removeAllClearsEveryCoverFromTheClip() {
        let covers = PageCloseCovers()
        let clip = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let first = UIView(frame: clip.bounds)
        let second = UIView(frame: clip.bounds)

        covers.play(first, in: clip)
        covers.play(second, in: clip)
        #expect(covers.count == 2)

        covers.removeAll()
        #expect(covers.count == 0)
        #expect(clip.subviews.isEmpty)
        #expect(first.superview == nil)
        #expect(second.superview == nil)
    }

    @Test func playTargetsRiseScaleAndZeroAlpha() {
        let covers = PageCloseCovers()
        let clip = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let cover = UIView(frame: clip.bounds)

        covers.play(cover, in: clip)

        if Motion.prefersCrossfade {
            #expect(cover.transform == .identity)
        } else {
            #expect(abs(cover.transform.ty - (-Motion.rowRise)) < 0.001)
            #expect(abs(cover.transform.a - Motion.closeScale) < 0.001)
            #expect(abs(cover.transform.d - Motion.closeScale) < 0.001)
        }
        #expect(cover.alpha == 0)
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
        #expect(cover.superview === clip)

        // Calling skip after play already consumed the interval does nothing.
        pending.skip()
        #expect(covers.count == 1)
    }
}
#endif

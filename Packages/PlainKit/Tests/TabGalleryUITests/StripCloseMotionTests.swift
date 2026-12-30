#if canImport(UIKit)
import DesignSystem
import SwiftUI
import UIKit
import XCTest
@testable import TabGalleryUI

/// docs/ui-motion.md §3.
@MainActor
final class StripCloseMotionTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 951, height: 669))
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    /// An item replaced in place is one that combines or separates.
    func testFinalAttributesForDeletedAndNonDeletedItems() throws {
        let layout = StripFlowLayout()
        let path = IndexPath(item: 1, section: 0)
        let frame = CGRect(x: 200, y: 0, width: 180, height: TabStripViewController.touchHeight)
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let base = UICollectionViewLayoutAttributes(forCellWith: path)
        base.frame = frame

        let deleted = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: true, reducedMotion: false))
        XCTAssertEqual(deleted.center, center, "the closing tab keeps its frame size and position")
        XCTAssertEqual(deleted.size, frame.size, "the closing tab keeps its frame size and position")
        XCTAssertEqual(deleted.transform, CGAffineTransform(scaleX: Motion.closeScale, y: Motion.closeScale))
        XCTAssertEqual(deleted.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(deleted.zIndex, -1, "neighbours slide over the closing tab")
        XCTAssertEqual(base.alpha, 1, "the base attributes are copied, never mutated")

        let kept = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: false, reducedMotion: false))
        XCTAssertEqual(kept.center, center)
        XCTAssertEqual(kept.size, frame.size)
        XCTAssertEqual(kept.transform, .identity)
        XCTAssertEqual(kept.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(kept.zIndex, 0)

        layout.replaced = (before: path, after: path)
        let replaced = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: true, reducedMotion: false))
        XCTAssertEqual(replaced.center, center)
        XCTAssertEqual(replaced.size, frame.size)
        XCTAssertEqual(replaced.transform, .identity, "an entry replaced in place cross-fades without shrinking")
        XCTAssertEqual(replaced.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(replaced.zIndex, 0)
    }

    func testFinalAttributesUnderReduceMotionKeepIdentityTransform() throws {
        let layout = StripFlowLayout()
        let path = IndexPath(item: 0, section: 0)
        let frame = CGRect(x: 4, y: 0, width: 180, height: TabStripViewController.touchHeight)
        let base = UICollectionViewLayoutAttributes(forCellWith: path)
        base.frame = frame

        let deleted = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: true, reducedMotion: true))
        XCTAssertEqual(deleted.center, CGPoint(x: frame.midX, y: frame.midY))
        XCTAssertEqual(deleted.size, frame.size)
        XCTAssertEqual(deleted.transform, .identity, "Reduce Motion never scales")
        XCTAssertEqual(deleted.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(deleted.zIndex, 0)
    }

    /// The strip's real animated diffable path must not leave the collection view stuck in its
    /// update.
    func testAnimatedDiffableCloseLeavesStripResponsiveToResizeAndHoldRelease() async throws {
        XCTAssertTrue(UIView.areAnimationsEnabled, "the test exercises the animated diffable close path")
        let data = FakeSideTabs(count: 4, cached: true)
        data.focusedTabID = data.regularTabs[0].id
        let strip = TabStripViewController(dataSource: data)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(strip)
        host.view.addSubview(strip.view)
        strip.didMove(toParent: host)
        strip.view.frame = CGRect(x: 12, y: 80, width: 600, height: 34)
        strip.view.layoutIfNeeded()
        strip.collectionView.layoutIfNeeded()

        let layout = try XCTUnwrap(strip.collectionView.collectionViewLayout as? StripFlowLayout)
        let initialWidth = TabStripViewController.itemWidth(lane: 600 - Spacing.xxs * 2, tabs: 4)
        XCTAssertEqual(layout.itemSize.width, initialWidth, accuracy: 0.5)
        XCTAssertEqual(strip.collectionView.visibleCells.count, 4)

        let closed = expectation(description: "animated diffable close reload completed")
        strip.closeForTests(data.regularTabs[1].id) {
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 5)

        // Cells stuck in the update would keep their stale width.
        strip.view.frame.size.width = 700
        strip.view.layoutIfNeeded()
        strip.collectionView.layoutIfNeeded()

        let expectedAt700 = TabStripViewController.itemWidth(lane: 700 - Spacing.xxs * 2, tabs: 3)
        XCTAssertEqual(layout.itemSize.width, expectedAt700, accuracy: 0.5)
        let cellsAfterResize = strip.collectionView.visibleCells
        XCTAssertEqual(cellsAfterResize.count, 3)
        for cell in cellsAfterResize {
            XCTAssertEqual(
                cell.frame.width, layout.itemSize.width, accuracy: 0.5,
                "every visible cell shares the 700 pt row with no stale width"
            )
        }

        // The × holds the tabs' width.
        let holdClosed = expectation(description: "held close reload completed")
        strip.onReloadCompletedForTests = { [weak strip] in
            strip?.onReloadCompletedForTests = nil
            holdClosed.fulfill()
        }
        defer { strip.onReloadCompletedForTests = nil }

        let focusedCell = try XCTUnwrap(
            strip.collectionView.visibleCells.compactMap { $0 as? TabStripCell }.first { $0.showsOpaquePlate }
        )
        let closeButton = try XCTUnwrap(focusedCell.closeControls.first as? UIButton)
        let heldWidth = layout.itemSize.width
        closeButton.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(strip.heldItemWidth, heldWidth, "closing the focused tab by × holds the tabs' width")
        await fulfillment(of: [holdClosed], timeout: 5)

        let released = expectation(description: "animated hold release completed")
        strip.releaseHold(animated: true) {
            released.fulfill()
        }
        await fulfillment(of: [released], timeout: 5)
        strip.view.layoutIfNeeded()
        strip.collectionView.layoutIfNeeded()

        XCTAssertNil(strip.heldItemWidth)
        let expectedAfterRelease = TabStripViewController.itemWidth(lane: 700 - Spacing.xxs * 2, tabs: 2)
        XCTAssertEqual(layout.itemSize.width, expectedAfterRelease, accuracy: 0.5)
        let cellsAfterRelease = strip.collectionView.visibleCells
        XCTAssertEqual(cellsAfterRelease.count, 2)
        for cell in cellsAfterRelease {
            XCTAssertEqual(
                cell.frame.width, layout.itemSize.width, accuracy: 0.5,
                "every visible cell matches the layout's item width after animated hold release"
            )
        }
    }

    /// A mask already at the end width cuts the tabs there in the first frame and leaves a hole
    /// before the pane.
    func testTheMaskMovesWithTheRow() throws {
        let data = FakeSideTabs(count: 2, cached: true)
        let strip = TabStripViewController(dataSource: data)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(strip)
        host.view.addSubview(strip.view)
        strip.didMove(toParent: host)
        strip.view.frame = CGRect(x: 12, y: 80, width: 900, height: 34)
        strip.view.layoutIfNeeded()
        CATransaction.flush()

        let row = try XCTUnwrap(strip.view.subviews.first { $0.mask != nil }), mask = try XCTUnwrap(row.mask)
        XCTAssertEqual(mask.frame, row.bounds)
        UIView.animate(withDuration: 5) {
            strip.view.frame.size.width = 600
            strip.view.layoutIfNeeded()
        }
        let moving = Set(row.layer.animationKeys() ?? []).filter { $0.hasPrefix("bounds") }
        XCTAssertFalse(moving.isEmpty, "the row's width moves")
        XCTAssertTrue(moving.isSubset(of: mask.layer.animationKeys() ?? []), "and the mask's with it")
        XCTAssertEqual(mask.frame, row.bounds)

        strip.view.layer.removeAllAnimations()
        strip.view.frame.size.width = 700
        strip.view.layoutIfNeeded()
        XCTAssertEqual(mask.frame, row.bounds, "with no motion it is there at once")
    }

    #if DEBUG
    /// The closing tab must be gone before its neighbour's frame reaches it.
    func testClosingTabContentFadesAheadOfCloseSpring() async throws {
        try XCTSkipIf(Motion.prefersCrossfade, "the content fade runs on the spring path only; Reduce Motion crossfades")
        XCTAssertTrue(UIView.areAnimationsEnabled, "the test exercises the animated diffable close path")
        XCTAssertGreaterThan(TabStripViewController.closingContentFade, 0)
        XCTAssertLessThan(
            TabStripViewController.closingContentFade,
            Motion.contentSpring.duration / 2,
            "the closing tab's content must finish fading before the midpoint of the close spring"
        )

        let data = FakeSideTabs(count: 3, cached: true)
        let closingID = data.regularTabs[2].id
        data.focusedTabID = closingID
        let strip = TabStripViewController(dataSource: data)
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.addChild(strip)
        host.view.addSubview(strip.view)
        strip.didMove(toParent: host)
        strip.view.frame = CGRect(x: 12, y: 80, width: 600, height: 34)
        strip.view.layoutIfNeeded()
        strip.collectionView.layoutIfNeeded()

        XCTAssertEqual(strip.collectionView.visibleCells.count, 3)
        let closingIndexPath = try XCTUnwrap(strip.diffable.indexPath(for: closingID))
        let closingCell = try XCTUnwrap(strip.collectionView.cellForItem(at: closingIndexPath) as? TabStripCell)
        XCTAssertEqual(closingCell.contentView.alpha, 1, accuracy: 0.001)

        // The closing cell's model values right after apply, before the reload completes.
        let closed = expectation(description: "animated diffable close reload completed")
        strip.closeForTests(closingID) {
            closed.fulfill()
        }

        let fadedCells = strip.lastFadedClosingCellsForTests
        XCTAssertEqual(fadedCells.count, 1)
        let faded = try XCTUnwrap(fadedCells.first as? TabStripCell)
        XCTAssertTrue(faded === closingCell, "the closing tab's cell is faded ahead of the close spring")
        XCTAssertEqual(faded.contentView.alpha, 0, accuracy: 0.001, "closing cell's contentView fades to alpha 0")
        XCTAssertFalse(faded.showsLeadingDivider, "closing cell's divider outside contentView is hidden")
        for subview in faded.subviews where subview !== faded.contentView {
            XCTAssertEqual(subview.alpha, 0, accuracy: 0.001, "views outside contentView also fade to alpha 0")
        }
        for cell in strip.collectionView.visibleCells where cell !== faded {
            XCTAssertEqual(cell.contentView.alpha, 1, accuracy: 0.001, "surviving cells keep full content alpha")
        }

        await fulfillment(of: [closed], timeout: 5)

        faded.prepareForReuse()
        XCTAssertEqual(faded.contentView.alpha, 1, accuracy: 0.001, "prepareForReuse restores contentView alpha")
    }
    #endif
}
#endif

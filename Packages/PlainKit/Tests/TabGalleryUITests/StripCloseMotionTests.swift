#if canImport(UIKit)
import DesignSystem
import UIKit
import XCTest
@testable import TabGalleryUI

/// The wide tab strip's close motion (`StripFlowLayout`, docs/ui-motion.md §3): a deleted tab
/// keeps its frame size and position while shrinking to `Motion.closeScale` and fading behind its
/// neighbours (`zIndex = -1`), leaving non-deleted and replaced items untouched.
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

    /// A deleted item's final attributes keep its frame size and position, scale to
    /// `Motion.closeScale`, fade to zero and sit behind its neighbours; a non-deleted item and one
    /// replaced in place (combine or separate) stay untouched.
    func testFinalAttributesForDeletedAndNonDeletedItems() throws {
        let layout = StripFlowLayout()
        let path = IndexPath(item: 1, section: 0)
        let frame = CGRect(x: 200, y: 0, width: 180, height: TabStripViewController.touchHeight)
        let base = UICollectionViewLayoutAttributes(forCellWith: path)
        base.frame = frame

        let deleted = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: true, reducedMotion: false))
        XCTAssertEqual(deleted.frame, frame, "the closing tab keeps its frame size and position")
        XCTAssertEqual(deleted.size, frame.size)
        XCTAssertEqual(deleted.transform, CGAffineTransform(scaleX: Motion.closeScale, y: Motion.closeScale))
        XCTAssertEqual(deleted.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(deleted.zIndex, -1, "neighbours slide over the closing tab")
        XCTAssertEqual(base.alpha, 1, "the base attributes are copied, never mutated")

        let kept = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: false, reducedMotion: false))
        XCTAssertEqual(kept.frame, frame)
        XCTAssertEqual(kept.transform, .identity)
        XCTAssertEqual(kept.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(kept.zIndex, 0)

        layout.replaced = (before: path, after: path)
        let replaced = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: true, reducedMotion: false))
        XCTAssertEqual(replaced.frame, frame)
        XCTAssertEqual(replaced.transform, .identity, "an entry replaced in place cross-fades without shrinking")
        XCTAssertEqual(replaced.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(replaced.zIndex, 0)
    }

    /// Under Reduce Motion a deleted item keeps identity transform and fades only.
    func testFinalAttributesUnderReduceMotionKeepIdentityTransform() throws {
        let layout = StripFlowLayout()
        let path = IndexPath(item: 0, section: 0)
        let frame = CGRect(x: 4, y: 0, width: 180, height: TabStripViewController.touchHeight)
        let base = UICollectionViewLayoutAttributes(forCellWith: path)
        base.frame = frame

        let deleted = try XCTUnwrap(layout.disappearingAttributes(for: path, base: base, isDeleted: true, reducedMotion: true))
        XCTAssertEqual(deleted.frame, frame)
        XCTAssertEqual(deleted.transform, .identity, "Reduce Motion never scales")
        XCTAssertEqual(deleted.alpha, 0, accuracy: 0.001)
        XCTAssertEqual(deleted.zIndex, 0)
    }

    /// Deleting an item in a real collection view runs `StripFlowLayout.prepare(forCollectionViewUpdates:)`
    /// and applies the close attributes to the deleted cell alone while its neighbours stay
    /// untransformed and above it.
    func testBatchDeleteAppliesCloseAttributesToDeletedCellOnly() throws {
        let layout = StripFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = TabStripViewController.tabGap
        layout.minimumInteritemSpacing = TabStripViewController.tabGap
        layout.itemSize = CGSize(width: 180, height: TabStripViewController.touchHeight)

        let collectionView = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: 600, height: TabStripViewController.touchHeight),
            collectionViewLayout: layout
        )
        collectionView.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "cell")
        let source = CountDataSource(count: 3)
        collectionView.dataSource = source

        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.addSubview(collectionView)
        collectionView.layoutIfNeeded()

        let keptPath = IndexPath(item: 0, section: 0)
        let deletedPath = IndexPath(item: 1, section: 0)
        let trailingPath = IndexPath(item: 2, section: 0)
        let keptCell = try XCTUnwrap(collectionView.cellForItem(at: keptPath))
        let deletedCell = try XCTUnwrap(collectionView.cellForItem(at: deletedPath))
        let trailingCell = try XCTUnwrap(collectionView.cellForItem(at: trailingPath))
        let beforeSize = deletedCell.bounds.size
        let beforeCenter = deletedCell.center

        Motion.animate(spring: Motion.contentSpring) {
            collectionView.performBatchUpdates {
                source.count = 2
                collectionView.deleteItems(at: [deletedPath])
            }
        }

        XCTAssertEqual(deletedCell.bounds.size.width, beforeSize.width, accuracy: 0.5, "closing tab keeps its width")
        XCTAssertEqual(deletedCell.bounds.size.height, beforeSize.height, accuracy: 0.5)
        XCTAssertEqual(deletedCell.center.x, beforeCenter.x, accuracy: 0.5, "closing tab stays where it was")
        XCTAssertEqual(deletedCell.center.y, beforeCenter.y, accuracy: 0.5)
        XCTAssertEqual(deletedCell.alpha, 0, accuracy: 0.001)
        if !Motion.prefersCrossfade {
            XCTAssertEqual(deletedCell.transform.a, Motion.closeScale, accuracy: 0.001)
            XCTAssertEqual(deletedCell.transform.d, Motion.closeScale, accuracy: 0.001)
            XCTAssertEqual(deletedCell.layer.zPosition, -1, accuracy: 0.001)
        } else {
            XCTAssertEqual(deletedCell.transform, .identity)
        }

        for cell in [keptCell, trailingCell] {
            XCTAssertEqual(cell.bounds.size.width, beforeSize.width, accuracy: 0.5)
            XCTAssertEqual(cell.transform, .identity, "non-deleted cells keep identity transform")
            XCTAssertEqual(cell.alpha, 1, accuracy: 0.001)
            XCTAssertEqual(cell.layer.zPosition, 0, accuracy: 0.001)
        }
    }
}

@MainActor
private final class CountDataSource: NSObject, UICollectionViewDataSource {
    var count: Int

    init(count: Int) {
        self.count = count
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        count
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "cell", for: indexPath)
    }
}
#endif

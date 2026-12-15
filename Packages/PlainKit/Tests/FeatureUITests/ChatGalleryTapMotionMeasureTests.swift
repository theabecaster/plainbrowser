import BrowserCore
import Foundation
import Testing
@testable import FeatureUI
#if os(iOS)
import DesignSystem
import QuartzCore
import UIKit
#endif

/// Shared tap-to-first-visible-change measurement for pinning and unpinning on the large 2,400-item
/// gallery. Uses only stable `ChatInfoViewController` test hooks so the same file compiles and runs
/// against both base and head.
@MainActor @Suite(.serialized) struct ChatGalleryTapMotionMeasureTests: ChatGalleryTestSupport {
    #if os(iOS)
    /// Measures tap-to-first-visible-change across 5 alternating pin/unpin taps on the same on-screen
    /// photo in Trail Crew's 2,400-item gallery with Reduce Motion off.
    ///
    /// Shared stop rule:
    /// 1. Immediately before calling `pinForTest(_:_:)`, snapshot the tapped tile's presentation
    ///    state: `(cell.layer.presentation() ?? cell.layer)` opacity and position, plus for every
    ///    sublayer of `cell.contentView.layer` (recursively, depth <= 3) its presentation opacity
    ///    and `isHidden`.
    /// 2. Record `tapTime = CACurrentMediaTime()`, call `pinForTest(_:_:)`, and start a
    ///    `CADisplayLink` on `.main` (`.common` mode).
    /// 3. On each display-link tick, recompute the snapshot for the item's current on-screen cell
    ///    (`cellForTest(id)`; a missing cell counts as changed). The first tick whose snapshot
    ///    differs from the tap snapshot is the stop, recording `tickTime - tapTime` in ms.
    /// 4. Bound each wait at 2 s (a timeout records an issue). Between taps, wait until the item is
    ///    listed with the expected `isPinned` value plus 30 more display frames.
    @MainActor @Test func pinTapToFirstVisibleChangeOnTheLargeGallery() async throws {
        try #require(
            UIView.areAnimationsEnabled && !Motion.prefersCrossfade,
            "pin motion runs as it does in the app, Reduce Motion off"
        )

        let model = MessagesFixtureModel(.gallery)
        let chat = MessagesFixtureModel.GalleryConversation.crew
        let host = StubHost()
        host.hidesMedia = false
        await model.picturesWritten()

        let container = UIViewController()
        let controller = ChatInfoViewController(
            state: ChatInfoState(model: model, conversation: chat),
            host: host,
            onFold: nil
        )

        try await withWindow(root: container) { _ in
            embedChild(controller, in: container)
            defer { removeChild(controller) }

            try await until(controller, "the first page is listed", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.listedForTest.isEmpty
            }

            // Load every page of Trail Crew's 2,400-item media gallery.
            var pages = 0
            while controller.listedForTest.count < 2_400 {
                let before = controller.listedForTest.count
                let list = controller.collectionView!
                try await until(controller, "the next page joins", each: {
                    controller.view.layoutIfNeeded()
                    list.layoutIfNeeded()
                    if controller.listedForTest.count == before {
                        list.contentOffset.y = max(0, list.contentSize.height - list.bounds.height)
                        list.layoutIfNeeded()
                    }
                }) {
                    controller.listedForTest.count > before
                }
                pages += 1
                try #require(pages <= 40, "no more pages than the tab has")
            }
            try #require(controller.listedForTest.count >= 2_400, "the whole gallery listed")

            // Return to the top so both the Pinned section and the newest month stay on screen.
            controller.collectionView.contentOffset.y = 0
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()
            try await until(controller, "top tiles settle", each: {
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }) {
                !controller.listedForTest.contains { $0.media?.state == .loading }
            }
            await DisplayLinkWaiter().waitFrames(30)
            controller.view.layoutIfNeeded()
            controller.collectionView.layoutIfNeeded()

            // Pick the topmost unpinned on-screen photo so it stays visible whether pinned or unpinned.
            let readyPhotos = controller.listedForTest.filter {
                !$0.isPinned && $0.media?.kind == .photo && $0.media?.state == .ready
                    && controller.cellForTest($0.id) != nil
            }
            let candidates = !readyPhotos.isEmpty
                ? readyPhotos
                : controller.listedForTest.filter {
                    !$0.isPinned && $0.media?.kind == .photo && $0.media?.state != .unavailable
                        && controller.cellForTest($0.id) != nil
                }
            let photo = try #require(
                candidates.min { lhs, rhs in
                    let leftFrame = controller.cellForTest(lhs.id)?.frame ?? .null
                    let rightFrame = controller.cellForTest(rhs.id)?.frame ?? .null
                    if leftFrame.minY != rightFrame.minY { return leftFrame.minY < rightFrame.minY }
                    if leftFrame.minX != rightFrame.minX { return leftFrame.minX < rightFrame.minX }
                    return lhs.id < rhs.id
                },
                "an on-screen unpinned photo"
            )
            let photoID = photo.id

            var samples: [Double] = []
            for tap in 1...5 {
                let targetPinned = tap % 2 == 1
                let kind = targetPinned ? "pin" : "unpin"
                let beforeCell = try #require(
                    controller.cellForTest(photoID),
                    "tap \(tap) (\(kind)): photo cell on screen before tap"
                )
                let beforeSnapshot = TilePresentationSnapshot(cell: beforeCell)
                let tapTime = CACurrentMediaTime()
                controller.pinForTest(photoID, targetPinned)

                let waiter = DisplayLinkWaiter()
                if let stopTime = await waiter.waitUntil(deadline: tapTime + 2.0, changed: {
                    guard let currentCell = controller.cellForTest(photoID) else { return true }
                    return TilePresentationSnapshot(cell: currentCell).differs(from: beforeSnapshot)
                }) {
                    let ms = (stopTime - tapTime) * 1_000.0
                    samples.append(ms)
                    print("PIN-TAP-TO-VISIBLE ms=\(String(format: "%.1f", ms)) tap=\(tap) kind=\(kind)")
                } else {
                    Issue.record("tap \(tap) (\(kind)): timed out waiting 2 s for a visible change")
                }

                try await until(controller, "tap \(tap) (\(kind)) lists expected isPinned", each: {
                    controller.view.layoutIfNeeded()
                    controller.collectionView.layoutIfNeeded()
                }) {
                    controller.listedForTest.first { $0.id == photoID }?.isPinned == targetPinned
                }
                await DisplayLinkWaiter().waitFrames(30)
                controller.view.layoutIfNeeded()
                controller.collectionView.layoutIfNeeded()
            }

            if !samples.isEmpty {
                let sorted = samples.sorted()
                let mid = sorted.count / 2
                let median = sorted.count % 2 == 1
                    ? sorted[mid]
                    : (sorted[mid - 1] + sorted[mid]) / 2.0
                print("PIN-TAP-TO-VISIBLE-MEDIAN ms=\(String(format: "%.1f", median))")
            }
        }
    }
    #endif
}

#if os(iOS)
private struct TilePresentationSnapshot: Sendable {
    struct SublayerState: Sendable {
        let opacity: Float
        let isHidden: Bool

        func differs(from other: SublayerState) -> Bool {
            isHidden != other.isHidden || abs(opacity - other.opacity) > 0.001
        }
    }

    let opacity: Float
    let position: CGPoint
    let sublayers: [SublayerState]

    @MainActor
    init(cell: UICollectionViewCell) {
        let root = cell.layer.presentation() ?? cell.layer
        self.opacity = root.opacity
        self.position = root.position
        var states: [SublayerState] = []
        Self.collectSublayers(of: cell.contentView.layer, depth: 1, into: &states)
        self.sublayers = states
    }

    @MainActor
    private static func collectSublayers(
        of layer: CALayer,
        depth: Int,
        into states: inout [SublayerState]
    ) {
        guard depth <= 3, let sublayers = layer.sublayers else { return }
        for sublayer in sublayers {
            let presented = sublayer.presentation() ?? sublayer
            states.append(SublayerState(opacity: presented.opacity, isHidden: presented.isHidden))
            collectSublayers(of: sublayer, depth: depth + 1, into: &states)
        }
    }

    func differs(from other: TilePresentationSnapshot) -> Bool {
        if abs(opacity - other.opacity) > 0.001 { return true }
        if abs(position.x - other.position.x) > 0.001 || abs(position.y - other.position.y) > 0.001 {
            return true
        }
        if sublayers.count != other.sublayers.count { return true }
        for (lhs, rhs) in zip(sublayers, other.sublayers) where lhs.differs(from: rhs) {
            return true
        }
        return false
    }
}

@MainActor
private final class DisplayLinkWaiter: NSObject {
    private var link: CADisplayLink?
    private var onTick: (@MainActor (CFTimeInterval) -> Bool)?
    private var continuation: CheckedContinuation<Void, Never>?
    private var remainingFrames = 0
    private var matchedAt: CFTimeInterval?

    func waitFrames(_ count: Int) async {
        guard count > 0 else { return }
        remainingFrames = count
        await run { _ in
            self.remainingFrames -= 1
            return self.remainingFrames <= 0
        }
    }

    func waitUntil(
        deadline: CFTimeInterval,
        changed: @escaping @MainActor () -> Bool
    ) async -> CFTimeInterval? {
        matchedAt = nil
        await run { now in
            if changed() {
                self.matchedAt = now
                return true
            }
            return now >= deadline
        }
        return matchedAt
    }

    private func run(_ shouldStop: @escaping @MainActor (CFTimeInterval) -> Bool) async {
        await withCheckedContinuation { continuation in
            self.onTick = shouldStop
            self.continuation = continuation
            let displayLink = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            self.link = displayLink
            displayLink.add(to: .main, forMode: .common)
        }
    }

    @objc private func handleDisplayLink(_ sender: CADisplayLink) {
        guard let onTick else { return }
        if onTick(CACurrentMediaTime()) {
            let continuation = self.continuation
            self.link?.invalidate()
            self.link = nil
            self.onTick = nil
            self.continuation = nil
            continuation?.resume()
        }
    }
}
#endif

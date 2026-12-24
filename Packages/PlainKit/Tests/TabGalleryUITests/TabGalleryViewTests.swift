#if canImport(UIKit)
import DesignSystem
import PlainTestSupport
import UIKit
import XCTest
@testable import TabGalleryUI

/// The gallery's UIKit behavior and its scroll cost with 100 tabs. iOS simulator only:
/// `xcodebuild test -scheme PlainKit-Package -destination id=<udid> -only-testing:TabGalleryUITests`.
@MainActor
final class TabGalleryViewTests: XCTestCase {
    private var window: UIWindow!

    override func setUp() async throws {
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
    }

    override func tearDown() async throws {
        window.isHidden = true
        window = nil
    }

    private func show(_ data: any TabGalleryDataSource, size: CGSize = CGSize(width: 402, height: 874)) -> TabGalleryViewController {
        window.frame = CGRect(origin: .zero, size: size)
        let gallery = TabGalleryViewController(dataSource: data)
        window.rootViewController = gallery
        window.makeKeyAndVisible()
        gallery.view.layoutIfNeeded()
        return gallery
    }

    private func screenX(_ card: TabCardView, in gallery: TabGalleryViewController) -> CGFloat {
        card.center.x - gallery.scrollView.contentOffset.x
    }

    func testShowsTheCascadeWithTheSelectedTabInFocus() {
        let data = TabGalleryDemoData(count: 30, selectedIndex: 12)
        let gallery = show(data)
        XCTAssertEqual(gallery.metrics.style, .cascade)
        XCTAssertEqual(gallery.order.count, 30)
        let focused = gallery.cards[data.tabs[12].id]
        XCTAssertNotNil(focused)
        XCTAssertEqual(screenX(focused!, in: gallery), gallery.metrics.focusPoint.x, accuracy: 0.5)
        // A few cards around it, not all 30.
        XCTAssertLessThanOrEqual(gallery.cards.count, 8)
        XCTAssertNotNil(gallery.cards[data.tabs[11].id], "the card to the left peeks")
        XCTAssertNotNil(gallery.cards[data.tabs[13].id], "the card to the right peeks")
        // Later tabs lie on top.
        XCTAssertGreaterThan(gallery.cards[data.tabs[13].id]!.layer.zPosition, focused!.layer.zPosition)
    }

    func testScrollingMovesCardsAtTheirOwnSpeed() {
        let data = TabGalleryDemoData(count: 30, selectedIndex: 5)
        let gallery = show(data)
        let right = gallery.cards[data.tabs[6].id]!
        let left = gallery.cards[data.tabs[4].id]!
        let rightBefore = screenX(right, in: gallery)
        let leftBefore = screenX(left, in: gallery)
        gallery.scrollView.contentOffset.x -= 20
        // Scrolling back: the card right of the focus moves faster than the finger, the one to
        // the left slower (the cascade's parallax).
        XCTAssertGreaterThan(screenX(right, in: gallery) - rightBefore, 20)
        XCTAssertLessThan(screenX(left, in: gallery) - leftBefore, 20)
    }

    /// M2 (bug audit): Search Tabs needs a second card; one split card is one card, so the wide
    /// grid offers none for it (docs/state-rules.md, "More -> Search Tabs").
    func testOneSplitCardOffersNoSearch() {
        let data = SplitPairData()
        let gallery = show(data, size: CGSize(width: 951, height: 669))
        gallery.traitOverrides.horizontalSizeClass = .regular
        gallery.view.setNeedsLayout()
        gallery.view.layoutIfNeeded()
        XCTAssertEqual(gallery.metrics.style, .grid)
        XCTAssertFalse(gallery.canSearchTabs, "one split card is one card")
        // A third tab is a second card.
        data.tabs.append(TabGalleryItem(id: UUID(), title: "C", url: URL(string: "https://c.example")))
        gallery.reloadTabs(animated: false)
        gallery.view.layoutIfNeeded()
        XCTAssertTrue(gallery.canSearchTabs)
    }

    func testRegularWidthIsAGrid() {
        let data = TabGalleryDemoData(count: 30)
        let gallery = show(data, size: CGSize(width: 951, height: 669))
        gallery.traitOverrides.horizontalSizeClass = .regular
        gallery.view.setNeedsLayout()
        gallery.view.layoutIfNeeded()
        XCTAssertEqual(gallery.metrics.style, .grid)
        // The Duo's inner screen: two columns, one each side of the fold, never cards narrower
        // than `minGridCardWidth` (docs/decisions.md, "Duo inner: bigger cards"; was four).
        XCTAssertEqual(gallery.metrics.columns, 2)
        XCTAssertGreaterThanOrEqual(gallery.metrics.cardWidth, TabGalleryMetrics.minGridCardWidth)
        let first = gallery.cards[data.tabs[0].id]!.center
        let second = gallery.cards[data.tabs[1].id]!.center
        XCTAssertEqual(first.y, second.y)
        XCTAssertNil(gallery.cards[data.tabs[29].id], "only the pages near the screen have cards")
    }

    func testCloseClosesTheGapAndTheLastCloseCallsBack() async throws {
        let data = TabGalleryDemoData(count: 3, selectedIndex: 0)
        let gallery = show(data)
        var emptied = false
        gallery.onLastTabClosed = { emptied = true }
        let first = data.tabs[0].id
        let second = data.tabs[1].id
        gallery.closeTab(first)
        XCTAssertFalse(data.tabs.contains { $0.id == first })
        XCTAssertEqual(gallery.order.count, 2)
        // The next card starts where it was and springs into the gap.
        XCTAssertEqual(gallery.motion.slotOffset(second), 1)
        // Tests have no display to pace the frames: step the springs by hand.
        gallery.motion.settleForTesting()
        XCTAssertEqual(gallery.motion.slotOffset(second), 0)
        XCTAssertEqual(screenX(gallery.cards[second]!, in: gallery), gallery.metrics.focusPoint.x, accuracy: 0.5)
        XCTAssertFalse(emptied)
        gallery.closeTab(second)
        gallery.closeTab(data.tabs[0].id)
        XCTAssertTrue(emptied)
        XCTAssertTrue(data.tabs.isEmpty)
    }

    func testClosingTheLastCardSlidesTheStackOver() {
        let data = TabGalleryDemoData(count: 5, selectedIndex: 4)
        let gallery = show(data)
        let previous = data.tabs[3].id
        let before = screenX(gallery.cards[previous]!, in: gallery)
        let leaving = gallery.cards[data.tabs[4].id]!
        let leavingX = screenX(leaving, in: gallery)
        gallery.closeTab(data.tabs[4].id)
        // The closing card rises straight up: the scroll moving back does not carry it along.
        XCTAssertEqual(screenX(leaving, in: gallery), leavingX, accuracy: 0.5)
        // The scroll offset moved back one card, but the cards have not jumped.
        XCTAssertEqual(gallery.scrollView.contentOffset.x, gallery.metrics.restingOffset(for: 3), accuracy: 0.5)
        XCTAssertGreaterThan(gallery.motion.scrollShift, 0)
        XCTAssertEqual(screenX(gallery.cards[previous]!, in: gallery), before, accuracy: 0.5)
    }

    /// Closing a card shrinks and fades its body as it rises off the screen, then resets it when
    /// it returns to the pool.
    func testAClosedCardShrinksAndFadesAsItRises() throws {
        // Pure mapping across the close flight's progress.
        let atStart = CardDrag.closeLook(progress: 0)
        XCTAssertEqual(atStart.scale, 1, accuracy: 0.0001)
        XCTAssertEqual(atStart.alpha, 1, accuracy: 0.0001)
        let atMid = CardDrag.closeLook(progress: 0.5)
        XCTAssertGreaterThan(atMid.scale, Motion.closeScale)
        XCTAssertLessThan(atMid.scale, 1)
        XCTAssertGreaterThan(atMid.alpha, 0)
        XCTAssertLessThan(atMid.alpha, 1)
        let atEnd = CardDrag.closeLook(progress: 1)
        XCTAssertEqual(atEnd.scale, Motion.closeScale, accuracy: 0.0001)
        XCTAssertEqual(atEnd.alpha, 0, accuracy: 0.0001)

        // Live flight from closing a card in a 5-card gallery.
        let data = TabGalleryDemoData(count: 5, selectedIndex: 2)
        let gallery = show(data)
        let closingID = data.tabs[2].id
        let card = try XCTUnwrap(gallery.cards[closingID])
        gallery.closeTab(closingID)
        XCTAssertTrue(card.isLeaving)

        // Step the SpringDriver at 120 Hz to roughly halfway through the rise.
        var frames = 0
        while (card.closeProgressForTesting ?? 0) < 0.45, card.isSwiping, frames < 600 {
            card.stepFlightForTesting(by: 1.0 / 120)
            frames += 1
        }
        let midProgress = try XCTUnwrap(card.closeProgressForTesting)
        XCTAssertGreaterThanOrEqual(midProgress, 0.45)
        XCTAssertLessThan(midProgress, 0.8, "stepping at 120 Hz catches the card mid-fade")
        XCTAssertLessThan(card.body.transform.ty, 0, "the card is rising")
        XCTAssertGreaterThan(card.body.transform.a, Motion.closeScale)
        XCTAssertLessThan(card.body.transform.a, 1)
        XCTAssertEqual(card.body.transform.d, card.body.transform.a, accuracy: 0.0001)
        XCTAssertGreaterThan(card.body.alpha, 0)
        XCTAssertLessThan(card.body.alpha, 1)

        // Clear before the end of the flight, while still flying off screen.
        while (card.closeProgressForTesting ?? 0) < 0.85, card.isSwiping, frames < 600 {
            card.stepFlightForTesting(by: 1.0 / 120)
            frames += 1
        }
        XCTAssertTrue(card.isSwiping, "the card is still flying when it finishes fading")
        XCTAssertEqual(card.body.alpha, 0, accuracy: 0.0001)

        // Finish the flight: retired to the pool, reset for reuse.
        card.settleFlightForTesting()
        XCTAssertFalse(card.isSwiping)
        XCTAssertFalse(card.isLeaving)
        XCTAssertTrue(card.isHidden)
        XCTAssertEqual(card.body.alpha, 1, accuracy: 0.0001)
        XCTAssertEqual(card.body.transform, .identity)
    }

    /// Closing a card away from the selected tab keeps the scroll offset steady and reflows the
    /// visible cards in place without jumping back to the selected card.
    func testACloseKeepsTheScrollOffsetAndTheCardsInView() throws {
        let data = TabGalleryDemoData(count: 10, selectedIndex: 0)
        let gallery = show(data)
        gallery.scrollView.contentOffset.x = gallery.metrics.restingOffset(for: 6)
        gallery.layoutCards()

        let card5ID = data.tabs[5].id
        let card6ID = data.tabs[6].id
        let card7ID = data.tabs[7].id
        let card5 = try XCTUnwrap(gallery.cards[card5ID])
        let card6 = try XCTUnwrap(gallery.cards[card6ID])
        let card7 = try XCTUnwrap(gallery.cards[card7ID])
        let offsetBefore = gallery.scrollView.contentOffset.x
        let card5X = screenX(card5, in: gallery)
        let card6X = screenX(card6, in: gallery)
        let card7X = screenX(card7, in: gallery)
        XCTAssertGreaterThan(card7X, card6X, "card 7 starts to the right of card 6")

        gallery.closeTab(card6ID)
        gallery.motion.settleForTesting()
        gallery.settleDeparturesForTesting()

        XCTAssertEqual(gallery.scrollView.contentOffset.x, offsetBefore, accuracy: 0.5)
        let card5After = try XCTUnwrap(gallery.cards[card5ID])
        let card7After = try XCTUnwrap(gallery.cards[card7ID])
        XCTAssertEqual(screenX(card7After, in: gallery), card6X, accuracy: 0.5)
        XCTAssertEqual(screenX(card5After, in: gallery), card5X, accuracy: 0.5)
        XCTAssertTrue(card6.isHidden, "the departed card retired to the pool")
    }

    /// The `gallery.cardClose` interval stays open until both the reflow and the departing card's
    /// flight finish, even when closing the trailing card has little or no reflow of its own.
    func testTheCardCloseIntervalWaitsForTheFlight() throws {
        let data = TabGalleryDemoData(count: 5, selectedIndex: 4)
        let gallery = show(data)
        let trailing = data.tabs[4].id
        let card = try XCTUnwrap(gallery.cards[trailing])
        XCTAssertEqual(gallery.pendingCardCloses, 0)

        gallery.closeTab(trailing)
        XCTAssertEqual(gallery.pendingCardCloses, 1)

        gallery.motion.settleForTesting()
        XCTAssertFalse(gallery.motion.isRunning, "reflow finished")
        XCTAssertTrue(card.isLeaving, "the departing card is still flying")
        XCTAssertEqual(gallery.pendingCardCloses, 1, "the close waits for the card's flight")

        gallery.settleDeparturesForTesting()
        XCTAssertFalse(card.isLeaving)
        XCTAssertEqual(gallery.pendingCardCloses, 0)

        // Closing a trailing card when the scroll offset already fits the shorter list finishes
        // reflow synchronously (CardMotion has nothing to move), and still waits for the flight.
        gallery.scrollView.contentOffset.x = gallery.metrics.restingOffset(for: 2)
        gallery.layoutCards()
        let nextTrailing = data.tabs[3].id
        let nextCard = try XCTUnwrap(gallery.cards[nextTrailing])
        gallery.closeTab(nextTrailing)
        XCTAssertFalse(gallery.motion.isRunning, "no reflow to run")
        XCTAssertTrue(nextCard.isLeaving)
        XCTAssertEqual(gallery.pendingCardCloses, 1)

        gallery.settleDeparturesForTesting()
        XCTAssertFalse(nextCard.isLeaving)
        XCTAssertEqual(gallery.pendingCardCloses, 0)
    }

    /// Closing the last card empties the list without ending `gallery.cardClose` early: the
    /// interval stays open until the departing card's flight finishes.
    func testTheLastCardsCloseIntervalWaitsForItsFlight() throws {
        let data = TabGalleryDemoData(count: 1, selectedIndex: 0)
        let gallery = show(data)
        let only = data.tabs[0].id
        let card = try XCTUnwrap(gallery.cards[only])
        XCTAssertEqual(gallery.pendingCardCloses, 0)

        gallery.closeTab(only)
        XCTAssertTrue(data.tabs.isEmpty)
        XCTAssertTrue(card.isLeaving)
        XCTAssertEqual(gallery.pendingCardCloses, 1)

        gallery.settleDeparturesForTesting()
        XCTAssertFalse(card.isLeaving)
        XCTAssertEqual(gallery.pendingCardCloses, 0)
    }

    /// Leaving the window mid-flight stops the departing card's update link; `viewDidDisappear`
    /// finishes the flight at once so the card retires to the pool and `gallery.cardClose` ends.
    func testAFlightCutShortByLeavingTheWindowEndsTheClose() throws {
        let data = TabGalleryDemoData(count: 3, selectedIndex: 0)
        let gallery = show(data)
        let first = data.tabs[0].id
        let card = try XCTUnwrap(gallery.cards[first])
        XCTAssertEqual(gallery.pendingCardCloses, 0)

        gallery.closeTab(first)
        gallery.motion.settleForTesting()
        XCTAssertTrue(card.isLeaving, "the departing card is still flying")
        XCTAssertEqual(gallery.pendingCardCloses, 1)

        gallery.view.removeFromSuperview()
        gallery.viewDidDisappear(false)
        XCTAssertEqual(gallery.pendingCardCloses, 0)
        XCTAssertFalse(card.isLeaving)
        XCTAssertFalse(card.isSwiping)
        XCTAssertTrue(card.isHidden, "the departed card retired to the pool")
        XCTAssertEqual(card.body.alpha, 1, accuracy: 0.0001)
        XCTAssertEqual(card.body.transform, .identity)
    }

    func testTransitionZoomsTheGalleryAroundTheCard() async {
        let data = TabGalleryDemoData(count: 10, selectedIndex: 6)
        let gallery = show(data)
        gallery.scrollView.contentOffset.x = 0
        let id = data.tabs[6].id
        let page = UIView(frame: gallery.view.bounds)
        var ended: TabGalleryTransition.End?
        let transition = TabGalleryTransition(
            tabID: id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, from: .page
        ) { ended = $0 }
        XCTAssertEqual(transition.destination, .gallery)
        let card = gallery.cards[id]
        XCTAssertNotNil(card, "the card was brought into focus")
        // The card stays under the moving page; the later card (on top of it at rest) is held
        // above the page for the run, waiting past the full-size page's right edge.
        XCTAssertEqual(card?.thumbnailContainer.alpha, 1)
        let standIn = page.superview!
        XCTAssertTrue(standIn.superview === gallery.view)
        let later = gallery.cards[data.tabs[7].id]!
        let heldIn = later.superview!
        XCTAssertFalse(heldIn === gallery.scrollView)
        XCTAssertGreaterThan(gallery.view.subviews.firstIndex(of: heldIn)!, gallery.view.subviews.firstIndex(of: standIn)!)
        XCTAssertGreaterThanOrEqual(later.convert(later.bounds, to: gallery.view).minX, gallery.view.bounds.maxX)
        // On screen the page is exactly where the live page was.
        let shown = standIn.convert(standIn.bounds, to: gallery.view)
        XCTAssertEqual(shown.minX, 0, accuracy: 0.5)
        XCTAssertEqual(shown.minY, 0, accuracy: 0.5)
        XCTAssertEqual(shown.width, gallery.view.bounds.width, accuracy: 0.5)
        XCTAssertEqual(shown.height, gallery.view.bounds.height, accuracy: 0.5)
        // The cards hold still under the page: no scroll while it runs.
        XCTAssertFalse(gallery.scrollView.isScrollEnabled)
        // At the page end the gallery is zoomed so that the card covers the page.
        let zoomed = gallery.thumbnailFrame(for: id, in: gallery.view)!
        XCTAssertEqual(zoomed.width, gallery.view.bounds.width, accuracy: 1)
        XCTAssertEqual(zoomed.minX, 0, accuracy: 1)
        XCTAssertEqual(zoomed.minY, 0, accuracy: 1)
        transition.run()
        transition.reverse()
        XCTAssertEqual(transition.destination, .page)
        transition.cancel()
        XCTAssertEqual(ended, .page)
        XCTAssertEqual(card?.thumbnailContainer.alpha, 1)
        XCTAssertEqual(gallery.scrollView.transform, .identity)
        let rest = gallery.thumbnailFrame(for: id, in: gallery.view)!
        XCTAssertEqual(rest.midX, gallery.metrics.focusPoint.x, accuracy: 1)
        XCTAssertNil(page.superview?.superview, "the moving snapshot is gone")
        XCTAssertTrue(gallery.scrollView.isScrollEnabled)
        // Every later card is back among the others, at its resting place.
        XCTAssertTrue(gallery.cards[data.tabs[7].id]!.superview === gallery.scrollView)
        XCTAssertEqual(
            gallery.cards[data.tabs[7].id]!.center.x - gallery.scrollView.contentOffset.x,
            gallery.metrics.placement(slot: 7, offset: gallery.scrollView.contentOffset.x).center.x, accuracy: 0.5
        )
    }

    /// A card with no picture hands the zoom the face it shows: its site and title on paper, in the
    /// card's own proportions at the page's width, under the strip the page keeps for its bar.
    func testACardWithNoPictureGivesThePageItsFace() throws {
        let data = SplitPairData()
        let gallery = show(data)
        let item = data.tabs[0]
        let size = CGSize(width: 800, height: 600)
        XCTAssertNil(gallery.shownPicture(for: item.id))
        let sheet = try XCTUnwrap(gallery.siteFace(for: item.id, size: size, top: 50))
        XCTAssertEqual(sheet.bounds.size, size)
        XCTAssertNotNil(sheet.backgroundColor)
        let face = try XCTUnwrap(sheet.subviews.first { $0 is SiteFaceView })
        XCTAssertEqual(face.frame.minX, 0, accuracy: 0.01)
        XCTAssertEqual(face.frame.minY, 50, accuracy: 0.01)
        XCTAssertEqual(face.frame.width, size.width, accuracy: 0.01)
        let preview = try XCTUnwrap(gallery.cards[item.id]).thumbnailContainer.bounds
        XCTAssertEqual(face.bounds.width, preview.width, accuracy: 0.5)
        let words = face.subviews.compactMap { ($0 as? UILabel)?.text }
        XCTAssertEqual(words, ["A", "a.example"])
        let shown = try XCTUnwrap(gallery.cards[item.id]).thumbnailContainer.subviews.first { $0 is SiteFaceView }
        XCTAssertEqual(shown?.isHidden, false, "the card shows the same view")
        // Drawn for the size it is shown at, not a card's letters blown up.
        window.addSubview(sheet)
        let label = try XCTUnwrap(face.subviews.first { $0 is UILabel })
        XCTAssertGreaterThan(label.contentScaleFactor, window.traitCollection.displayScale * 1.01)
    }

    /// The face leaves its card in the card's own colours: Appearance's choice over the phone's, in
    /// both directions, wherever the zoom puts it, and a private tab's always dark.
    func testTheFaceKeepsTheCardsAppearance() throws {
        defer { window.overrideUserInterfaceStyle = .unspecified }
        for isPrivate in [false, true] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                window.overrideUserInterfaceStyle = style
                let data = SplitPairData()
                data.tabs[0] = TabGalleryItem(id: UUID(), title: "A", url: URL(string: "https://a.example"), isPrivate: isPrivate)
                let gallery = show(data)
                let id = data.tabs[0].id
                let card = try XCTUnwrap(gallery.cards[id]).thumbnailContainer
                let sheet = try XCTUnwrap(gallery.siteFace(for: id, size: CGSize(width: 400, height: 800), top: 0))
                // The zoom's own view has the other appearance: the face must not take it.
                let moving = UIView()
                moving.overrideUserInterfaceStyle = style == .light ? .dark : .light
                window.addSubview(moving)
                defer { moving.removeFromSuperview() }
                moving.addSubview(sheet)
                window.updateTraitsIfNeeded()
                sheet.updateTraitsIfNeeded()
                card.updateTraitsIfNeeded()
                let expected: UIUserInterfaceStyle = isPrivate ? .dark : style
                XCTAssertEqual(card.traitCollection.userInterfaceStyle, expected)
                XCTAssertEqual(sheet.traitCollection.userInterfaceStyle, expected)
            }
        }
    }

    func testATabWithNoPageHasNoFace() {
        let data = SplitPairData()
        data.tabs[1].url = nil
        let gallery = show(data)
        let size = CGSize(width: 400, height: 800)
        XCTAssertNotNil(gallery.siteFace(for: data.tabs[0].id, size: size, top: 0))
        XCTAssertNil(gallery.siteFace(for: data.tabs[1].id, size: size, top: 0))
    }

    /// The bar is drawn once the page has moved, never in the frame that starts the zoom (it cost a
    /// frame there); a run that ends early draws it too, and a run from a card never takes it away.
    func testTheBarIsDrawnOnceThePageMoves() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        var ended: TabGalleryTransition.End?
        func run(from start: TabGalleryTransition.End) -> TabGalleryTransition {
            TabGalleryTransition(
                tabID: data.tabs[2].id, gallery: gallery, container: gallery.view, snapshot: UIView(frame: gallery.view.bounds),
                pageFrame: gallery.view.bounds, from: start, crossfades: false
            ) { ended = $0 }
        }
        let opening = run(from: .page)
        XCTAssertTrue(gallery.bottomBar.isHeld)
        opening.run()
        XCTAssertTrue(gallery.bottomBar.isHeld, "the zoom starts without it")
        // The interval of a bounded poll: the first moved frame has no event to await.
        for _ in 0..<300 where gallery.bottomBar.isHeld { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(gallery.bottomBar.isHeld)
        XCTAssertNil(ended, "drawn while the page still moves")
        opening.cancel()

        let dropped = run(from: .page)
        dropped.cancel()
        XCTAssertFalse(gallery.bottomBar.isHeld)

        gallery.setControlsHeld(true)
        gallery.prepareToShow()
        XCTAssertFalse(gallery.bottomBar.isHeld, "a new showing starts with its bar")

        let leaving = run(from: .gallery)
        XCTAssertFalse(gallery.bottomBar.isHeld)
        leaving.cancel()
    }

    /// The card's edge has one owner while a page moves over it: the page. The card under it draws
    /// none (drawn by both, the card's edge showed through the page's edge as a sliver that
    /// flickered with every move of the finger); the page's edge depends on the progress alone,
    /// up and back down; the card takes its edge back as the run ends.
    func testTheMovingPageOwnsTheCardsEdgeForTheRun() {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        let id = data.tabs[2].id
        let card = gallery.cards[id]!
        let edge = card.restingEdge
        XCTAssertEqual(edge.width, 1, "the switcher is dark: its cards have the hairline")
        XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, 1)
        let page = UIView(frame: gallery.view.bounds)
        var ended: TabGalleryTransition.End?
        let transition = TabGalleryTransition(
            tabID: id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, from: .page, crossfades: false
        ) { ended = $0 }
        XCTAssertEqual(gallery.thumbnailBorder(for: id).width, edge.width, "the page lands with the card's edge")
        XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, 0, "the card under the page draws no edge")
        let moving = page.superview!
        let drag = Array(stride(from: 0, through: 760, by: 40)) + Array(stride(from: 760, through: 0, by: -40))
        for travel in drag {
            let progress = transition.track(translation: CGPoint(x: CGFloat(travel % 7), y: -CGFloat(travel)))
            let t = min(max(progress, 0), 1)
            // On screen: the wrapper's own width at its scale.
            XCTAssertEqual(
                moving.layer.borderWidth * moving.transform.a, edge.width * max(0, (t - 0.7) / 0.3), accuracy: 0.0001,
                "the page's edge at \(travel) pt is a function of the progress"
            )
            XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, 0, "the card never draws its edge mid-run")
        }
        XCTAssertGreaterThan(SwitcherSwipe.progress(translationY: -760, pageHeight: gallery.view.bounds.height), 1)
        transition.cancel()
        XCTAssertEqual(ended, .gallery)
        XCTAssertFalse(card.isEdgeHidden)
        XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, 1, "the card has its edge back")
    }

    /// The moving page's picture covers the page's frame to its sides on every frame a finger moves
    /// it. It used to scale apart from that frame, on springs that moved them on frames of their
    /// own: mid-drag it fell up to 0.7 pt short of a side, and the page's paper showed there as a
    /// line that came and went. Now one transform scales both: the picture is the wrapper's width
    /// in the wrapper's own points, by construction, and on screen they share their sides.
    func testTheMovingPageFillsItsFrameOnEveryFrameOfADrag() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        let page = UIView(frame: gallery.view.bounds)
        let transition = TabGalleryTransition(
            tabID: data.tabs[2].id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, contentTop: 60, from: .page, crossfades: false
        ) { _ in }
        defer { transition.cancel() }
        let moving = page.superview!
        var worst: CGFloat = 0
        var samples = 0
        var widths = Set<Int>()
        for step in 0..<60 {
            transition.track(translation: CGPoint(x: CGFloat(step % 3), y: -CGFloat(step) * 6))
            XCTAssertEqual(page.transform, .identity, "the picture has no scale of its own")
            XCTAssertEqual(page.bounds.width, moving.bounds.width, "the picture is the wrapper's width")
            XCTAssertEqual(page.center.x, moving.bounds.midX, "and centered in it")
            try await Task.sleep(for: .milliseconds(16))
            guard let shown = moving.layer.presentation(), let picture = page.layer.presentation(),
                  let root = gallery.view.layer.presentation() else { continue }
            let frame = shown.convert(shown.bounds, to: root)
            let covered = picture.convert(picture.bounds, to: root)
            worst = max(worst, covered.minX - frame.minX, frame.maxX - covered.maxX)
            samples += 1
            widths.insert(Int(frame.width.rounded()))
        }
        XCTAssertGreaterThan(samples, 50, "the drag's frames were sampled")
        XCTAssertGreaterThan(widths.count, 20, "the page moved between samples")
        XCTAssertLessThan(worst, 0.01, "the paper showed past the picture by \(worst) pt mid-drag")
    }

    /// The grid's selection ring: the page draws it for the run, and the card has it back after,
    /// both ways.
    func testTheGridRingIsThePagesForTheRunBothWays() {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 1)
        let gallery = show(data, size: CGSize(width: 951, height: 669))
        gallery.traitOverrides.horizontalSizeClass = .regular
        gallery.view.setNeedsLayout()
        gallery.view.layoutIfNeeded()
        XCTAssertEqual(gallery.metrics.style, .grid)
        let id = data.tabs[1].id
        let card = gallery.cards[id]!
        XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, TabCardView.selectionWidth)
        for start in [TabGalleryTransition.End.page, .gallery] {
            let transition = makeTransition(gallery, id, from: start)
            XCTAssertEqual(gallery.thumbnailBorder(for: id).width, TabCardView.selectionWidth)
            XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, 0, "the page draws the ring (from \(start))")
            let other = gallery.cards[data.tabs[0].id]!
            XCTAssertFalse(other.isEdgeHidden, "only the page's own card gives its edge up")
            transition.cancel()
            XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, TabCardView.selectionWidth, "back after a run from \(start)")
        }
    }

    /// Reduce Motion's crossfade moves nothing: the card under the fading page keeps its edge.
    func testACrossfadeLeavesTheCardItsEdge() {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        let card = gallery.cards[data.tabs[2].id]!
        let transition = makeTransition(gallery, data.tabs[2].id, crossfades: true)
        XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, 1)
        transition.cancel()
        XCTAssertEqual(card.thumbnailContainer.layer.borderWidth, 1)
    }

    /// The later cards held above a running page sit in stacking order (the clip's ordinary hit
    /// testing then finds the card on top), and one whose tab leaves mid-run goes back to the
    /// gallery at once: the transition no longer moves it, and the pool never hands it to
    /// another tab while it is held.
    func testHeldCardsKeepStackingOrderAndALeavingOneGoesBack() async throws {
        let data = TabGalleryDemoData(count: 10, selectedIndex: 5)
        let gallery = show(data)
        let id = data.tabs[5].id
        let transition = TabGalleryTransition(
            tabID: id, gallery: gallery, container: gallery.view, snapshot: UIView(frame: gallery.view.bounds),
            pageFrame: gallery.view.bounds, from: .page
        ) { _ in }
        let held = (6..<10).compactMap { gallery.cards[data.tabs[$0].id] }
        XCTAssertFalse(held.isEmpty, "the card after the page's is on screen")
        let clip = held[0].superview!
        XCTAssertFalse(clip === gallery.scrollView)
        let indices = held.map { clip.subviews.firstIndex(of: $0)! }
        XCTAssertEqual(indices, indices.sorted(), "later tabs lie later in the clip, on top")

        let leaving = held[0]
        // Mid-run: the held card is on the zoom's spring when its tab closes.
        transition.run()
        try await Task.sleep(for: .milliseconds(100))
        gallery.closeTab(data.tabs[6].id)
        XCTAssertTrue(leaving.superview === gallery.scrollView, "a leaving card is back in the gallery")
        let center = leaving.center
        transition.update(progress: 0.5)
        XCTAssertEqual(leaving.center, center, "the transition no longer moves it")
        try await Task.sleep(for: .milliseconds(80))
        let shown = leaving.layer.presentation()?.position ?? leaving.layer.position
        XCTAssertEqual(shown.x, leaving.layer.position.x, accuracy: 0.5, "the run's spring stopped on it")
        transition.cancel()
        XCTAssertNil(clip.superview, "the clip is gone")
        for card in gallery.cards.values { XCTAssertTrue(card.superview === gallery.scrollView) }
        XCTAssertTrue(gallery.scrollView.isScrollEnabled)
    }

    /// A run cut short mid-flight leaves nothing moving: UIKit's SwiftUI-driven springs survive
    /// `removeAllAnimations()`, so the end values are set in a zero-length animation that stops
    /// them, and the cards are at rest on the next frames.
    func testARunCutShortLeavesNothingMoving() async throws {
        let data = TabGalleryDemoData(count: 10, selectedIndex: 5)
        let gallery = show(data)
        let transition = TabGalleryTransition(
            tabID: data.tabs[5].id, gallery: gallery, container: gallery.view,
            snapshot: UIView(frame: gallery.view.bounds), pageFrame: gallery.view.bounds, from: .page
        ) { _ in }
        transition.run()
        try await Task.sleep(for: .milliseconds(120))
        transition.cancel()
        try await Task.sleep(for: .milliseconds(80))
        let stack = gallery.scrollView.layer.presentation()?.affineTransform() ?? .identity
        XCTAssertEqual(stack.a, 1, accuracy: 0.001, "the stack's zoom stopped")
        XCTAssertEqual(stack.tx, 0, accuracy: 0.5)
        for card in gallery.cards.values {
            let shown = card.layer.presentation()?.position ?? card.layer.position
            XCTAssertEqual(shown.x, card.layer.position.x, accuracy: 0.5, "a card stopped where it rests")
            XCTAssertEqual(shown.y, card.layer.position.y, accuracy: 0.5)
        }
        for view in gallery.transitionContent.dropFirst() {
            XCTAssertEqual(CGFloat(view.layer.presentation()?.opacity ?? 1), view.alpha, accuracy: 0.01, "the fades stopped")
        }
    }

    // MARK: The first-frame watch (`gallery.showFirstFrame`, `gallery.openTabFirstFrame`)

    private func makeTransition(
        _ gallery: TabGalleryViewController, _ id: UUID, from start: TabGalleryTransition.End = .page, crossfades: Bool = false,
        completion: @escaping (TabGalleryTransition.End) -> Void = { _ in }
    ) -> TabGalleryTransition {
        TabGalleryTransition(
            tabID: id, gallery: gallery, container: gallery.view, snapshot: UIView(frame: gallery.view.bounds),
            pageFrame: gallery.view.bounds, from: start, crossfades: crossfades, completion: completion
        )
    }

    /// Waits (at most `seconds`) until `condition` holds, a frame at a time.
    private func wait(_ seconds: Double = 2, until condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { try await Task.sleep(for: .milliseconds(8)) }
    }

    /// A tapped run: the watch sees the page's first move while the spring is still under way,
    /// then its rest, where the run ends and the moving page is gone (not at the spring's tail).
    func testTheWatchSeesTheFirstMoveThenTheRest() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        let page = UIView(frame: gallery.view.bounds)
        var ended: TabGalleryTransition.End?
        var movedBeforeTheEnd: Bool?
        var transition: TabGalleryTransition!
        // The run's end reads the transition, which keeps that end: let go of it afterwards.
        defer { transition = nil }
        transition = TabGalleryTransition(
            tabID: data.tabs[2].id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, from: .page, crossfades: false
        ) { end in
            ended = end
            movedBeforeTheEnd = transition.firstFrameMoved
        }
        XCTAssertNil(transition.firstFrameMoved, "nothing moved yet")
        transition.run()
        try await wait { ended != nil }
        XCTAssertEqual(ended, .gallery)
        XCTAssertEqual(movedBeforeTheEnd, true, "the first move was seen before the rest")
        XCTAssertEqual(transition.firstFrameMoved, true)
        XCTAssertNil(page.superview?.superview, "the moving page left at the rest")
        XCTAssertTrue(gallery.scrollView.isScrollEnabled)
    }

    /// A finger-driven run: the first move is the finger's, with no spring running, and the run
    /// does not end on its own.
    func testTheWatchSeesAFingersFirstMove() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        var ended: TabGalleryTransition.End?
        let transition = makeTransition(gallery, data.tabs[2].id) { ended = $0 }
        transition.track(translation: .zero)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(transition.firstFrameMoved, "a finger down that has not moved is no first frame")
        transition.track(translation: CGPoint(x: 0, y: -120))
        try await wait { transition.firstFrameMoved != nil }
        XCTAssertEqual(transition.firstFrameMoved, true)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(ended, "a held page is not a rest: only a spring's end is watched")
        XCTAssertFalse(transition.isFinished)
        transition.cancel()
    }

    /// A run dropped before the page moved ends the wait with "none", once.
    func testCancelBeforeMovingEndsTheWaitWithNone() {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        var ends = 0
        let transition = makeTransition(gallery, data.tabs[2].id) { _ in ends += 1 }
        transition.cancel()
        XCTAssertEqual(transition.firstFrameMoved, false)
        XCTAssertEqual(ends, 1)
        transition.cancel()
        XCTAssertEqual(ends, 1, "a finished run ends once")
    }

    /// Reduce Motion: nothing moves, so there is no first frame to wait for; the run still ends.
    func testReduceMotionHasNoFirstFrame() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        var ended: TabGalleryTransition.End?
        let transition = makeTransition(gallery, data.tabs[2].id, crossfades: true) { ended = $0 }
        XCTAssertEqual(transition.firstFrameMoved, false)
        XCTAssertTrue(gallery.scrollView.isScrollEnabled, "no cards are held for a crossfade")
        transition.run()
        try await wait { ended != nil }
        XCTAssertEqual(ended, .gallery)
        XCTAssertEqual(transition.firstFrameMoved, false)
    }

    /// A card's zoom turned back to the switcher right away: the shell hears of the turn at once,
    /// and the gallery bar's delayed fade-in, still under way when the page rests, runs on instead
    /// of jumping to full on the run's last frame.
    func testAQuickReversalLetsTheBarFinishItsFade() async throws {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        let bar = gallery.transitionContent[1]
        var ended: TabGalleryTransition.End?
        var shownAtEnd: Float?
        var endedAt = Date()
        let transition = makeTransition(gallery, data.tabs[2].id, from: .gallery) { end in
            ended = end
            shownAtEnd = bar.layer.presentation()?.opacity
            endedAt = Date()
        }
        var turned: (TabGalleryTransition.End, Bool)?
        transition.onReverse = { turned = ($0, $1) }
        transition.run()
        try await Task.sleep(for: .milliseconds(25))
        try XCTSkipIf(transition.isFinished, "the machine resumed too late to turn the run around")
        transition.reverse()
        XCTAssertEqual(turned?.0, .gallery)
        XCTAssertEqual(turned?.1, true, "a tapped run hands the bars over apart in time")
        try await wait { ended != nil }
        XCTAssertEqual(ended, .gallery)
        XCTAssertEqual(bar.alpha, 1, "the bar is heading for full")
        // Only when the page rested while the bar was still well on its way, and this check runs
        // right after (a loaded machine can land late, or resume late): the bar still fades, where
        // stopping it at the rest set it to full at once.
        if let shownAtEnd, shownAtEnd < 0.5 {
            try await Task.sleep(for: .milliseconds(8))
            let shown = bar.layer.presentation()?.opacity ?? 1
            if Date().timeIntervalSince(endedAt) < 0.03 {
                XCTAssertLessThan(shown, 0.999, "the fade ran on past the rest")
            }
        }
        try await wait { (bar.layer.presentation()?.opacity ?? 1) > 0.99 }
        XCTAssertEqual(bar.layer.presentation()?.opacity ?? 1, 1, accuracy: 0.02)
    }

    // MARK: Pages, menus, paper

    /// The grid says how many pages it has and which one shows; the cascade and a single page
    /// show no dots.
    func testTheGridShowsItsPagesAsDots() throws {
        let data = TabGalleryDemoData(count: 30)
        let gallery = show(data, size: CGSize(width: 951, height: 669))
        gallery.traitOverrides.horizontalSizeClass = .regular
        gallery.view.setNeedsLayout()
        gallery.view.layoutIfNeeded()
        let dots = try XCTUnwrap(gallery.transitionContent.compactMap { $0 as? GalleryPageDots }.first)
        let pages = gallery.metrics.stopCount(for: 30)
        XCTAssertGreaterThan(pages, 1)
        XCTAssertFalse(dots.isHidden)
        XCTAssertEqual(dots.pageCount, min(pages, 12))
        XCTAssertEqual(dots.currentPage, 0)
        // Between the cards and the bar, centered, clear of both.
        let bar = gallery.transitionContent[1].frame
        XCTAssertEqual(dots.frame.midX, bar.midX, accuracy: 1)
        XCTAssertLessThan(dots.frame.maxY, bar.minY)
        XCTAssertGreaterThan(dots.frame.minY, gallery.metrics.contentMinY + gallery.metrics.contentHeight)
        gallery.scrollView.contentOffset.x = gallery.metrics.pageWidth * 2
        XCTAssertEqual(dots.currentPage, 2)

        let few = show(TabGalleryDemoData(count: 3), size: CGSize(width: 951, height: 669))
        few.traitOverrides.horizontalSizeClass = .regular
        few.view.setNeedsLayout()
        few.view.layoutIfNeeded()
        XCTAssertTrue(try XCTUnwrap(few.transitionContent.compactMap { $0 as? GalleryPageDots }.first).isHidden, "one page: no dots")

        let cascade = show(TabGalleryDemoData(count: 30))
        XCTAssertTrue(try XCTUnwrap(cascade.transitionContent.compactMap { $0 as? GalleryPageDots }.first).isHidden, "the cascade has none")
    }

    /// A 13-inch screen with a few tabs: two larger columns in the middle; a fifth tab brings the
    /// four columns back.
    func testAFewTabsOnAWideScreenShowLargerInTheMiddle() {
        let data = TabGalleryDemoData(count: 4)
        let gallery = show(data, size: CGSize(width: 1366, height: 1024))
        gallery.traitOverrides.horizontalSizeClass = .regular
        gallery.view.setNeedsLayout()
        gallery.view.layoutIfNeeded()
        XCTAssertTrue(gallery.metrics.isSparse)
        XCTAssertEqual(gallery.metrics.columns, 2)
        let first = gallery.cards[data.tabs[0].id]!, second = gallery.cards[data.tabs[1].id]!
        XCTAssertEqual(
            (first.center.x + second.center.x) / 2, gallery.metrics.contentMinX + gallery.metrics.contentWidth / 2, accuracy: 1
        )
        XCTAssertEqual(first.bounds.width, gallery.metrics.cardWidth)
        let sparseWidth = gallery.metrics.cardWidth
        data.newTab()
        gallery.reloadTabs(animated: false)
        XCTAssertFalse(gallery.metrics.isSparse)
        XCTAssertEqual(gallery.metrics.columns, 4)
        XCTAssertLessThan(gallery.metrics.cardWidth, sparseWidth)
        XCTAssertEqual(gallery.cards[data.tabs[0].id]!.bounds.width, gallery.metrics.cardWidth, "the cards took the new size")
    }

    /// A long press on a card partly under its neighbours brings it to rest in the middle as the
    /// menu lifts; the focused card's menu moves nothing.
    func testACoveredCardsMenuBringsItToTheMiddle() async throws {
        let data = TabGalleryDemoData(count: 10, selectedIndex: 4)
        let gallery = show(data)
        let rest = gallery.metrics.restingOffset(for: 4)
        XCTAssertEqual(gallery.scrollView.contentOffset.x, rest, accuracy: 0.5)
        func menu(for index: Int) throws -> UIContextMenuConfiguration? {
            let card = try XCTUnwrap(gallery.cards[data.tabs[index].id])
            let interaction = try XCTUnwrap(card.body.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
            return gallery.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero)
        }
        XCTAssertNotNil(try menu(for: 4))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(gallery.scrollView.contentOffset.x, rest, accuracy: 0.5, "the focused card stays")
        let covered = try XCTUnwrap(gallery.cards[data.tabs[3].id])
        let shownAt = screenX(covered, in: gallery)
        XCTAssertNotNil(try menu(for: 3))
        let target = gallery.metrics.restingOffset(for: 3)
        // The scroll position is the card's at once; the cards ease there from where they showed.
        XCTAssertEqual(gallery.scrollView.contentOffset.x, target, accuracy: 0.5)
        XCTAssertEqual(screenX(covered, in: gallery), shownAt, accuracy: 1, "nothing jumps on the press")
        gallery.motion.settleForTesting()
        XCTAssertEqual(screenX(covered, in: gallery), gallery.metrics.focusPoint.x, accuracy: 0.5, "the card rests in the middle")
    }

    /// A new tab's card draws paper in the window's appearance, and follows it when it changes
    /// while the card is up (the card's own traits are always dark).
    func testANewTabsPaperFollowsTheWindowsAppearance() async throws {
        let data = BlankTabData()
        window.overrideUserInterfaceStyle = .light
        let gallery = show(data)
        let card = try XCTUnwrap(gallery.cards[data.tabs[0].id])
        XCTAssertEqual(card.thumbnailContainer.overrideUserInterfaceStyle, .light)
        window.overrideUserInterfaceStyle = .dark
        try await wait { card.thumbnailContainer.overrideUserInterfaceStyle == .dark }
        XCTAssertEqual(card.thumbnailContainer.overrideUserInterfaceStyle, .dark)
        window.overrideUserInterfaceStyle = .unspecified
    }

    func testSwipeUpTracksTheFingerAndReleaseDecides() {
        let data = TabGalleryDemoData(count: 10, selectedIndex: 4)
        let gallery = show(data)
        let id = data.tabs[4].id
        let page = UIView(frame: gallery.view.bounds)
        var ended: TabGalleryTransition.End?
        let transition = TabGalleryTransition(
            tabID: id, gallery: gallery, container: gallery.view, snapshot: page,
            pageFrame: gallery.view.bounds, from: .page
        ) { ended = $0 }
        let wrapper = page.superview!
        let atStart = wrapper.convert(wrapper.bounds, to: gallery.view)
        // The finger down without moving yet: nothing jumps.
        transition.track(translation: .zero)
        let still = wrapper.convert(wrapper.bounds, to: gallery.view)
        XCTAssertEqual(still.maxY, atStart.maxY, accuracy: 0.5)
        XCTAssertEqual(still.minX, atStart.minX, accuracy: 0.5)
        let progress = transition.track(translation: CGPoint(x: 30, y: -175))
        XCTAssertEqual(progress, 0.5, accuracy: 0.01)
        // The moving page's bottom edge follows the finger until the page's top would pass its own
        // top edge (the status bar); past it the page resists like a rubber band, at most 12 pt
        // (`Motion.galleryHeldTopOvershoot`). It moved sideways with the finger.
        let finger = gallery.view.bounds.height - 175
        let overshoot = max(0, wrapper.frame.height - finger)
        let resisted = SwitcherSwipe.resist(overshoot, limit: 12)
        XCTAssertEqual(wrapper.frame.maxY, finger + overshoot - resisted, accuracy: 1)
        XCTAssertGreaterThanOrEqual(wrapper.frame.minY, gallery.view.bounds.minY - 12, "the page's top stays out of the status bar")
        XCTAssertEqual(wrapper.frame.midX, gallery.view.bounds.midX + 30, accuracy: 1)
        // Titles stay hidden while the cards are zoomed in.
        XCTAssertEqual(gallery.headerFade, 0)
        XCTAssertEqual(transition.release(velocity: CGPoint(x: 0, y: -100)), .gallery)
        transition.cancel()
        XCTAssertEqual(ended, .gallery)
        XCTAssertEqual(gallery.headerFade, 1)

        // A short drag let go slowly goes back to the page.
        let back = TabGalleryTransition(
            tabID: id, gallery: gallery, container: gallery.view, snapshot: UIView(frame: gallery.view.bounds),
            pageFrame: gallery.view.bounds, from: .page
        ) { _ in }
        back.track(translation: CGPoint(x: 0, y: -40))
        XCTAssertEqual(back.release(velocity: .zero), .page)
        back.cancel()
    }

    /// An image that is not there yet is asked for again once the tab says it has one.
    func testAFaviconThatArrivesLaterShows() async throws {
        let data = LateIconData()
        let gallery = show(data)
        try await Task.sleep(for: .milliseconds(300))
        let card = gallery.cards[data.tabs[0].id]!
        XCTAssertEqual(data.faviconRequests, 1)
        XCTAssertNil(card.faviconKey, "a missing icon leaves no request behind")
        data.iconReady = true
        data.tabs[0].faviconRevision += 1
        gallery.reloadTabs(animated: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(data.faviconRequests, 2)
        XCTAssertNotNil(card.faviconKey)
    }

    func testReorderMakesRoomAndCancelPutsCardsBack() {
        let data = TabGalleryDemoData(count: 6, selectedIndex: 2)
        let gallery = show(data)
        let dragged = data.tabs[2].id
        let neighbor = data.tabs[3].id
        gallery.reorder = (dragged, 2)
        // The finger over the card to the right: it makes room by moving into slot 2.
        let target = gallery.cards[neighbor]!.thumbnailContainer
        let point = target.convert(CGPoint(x: target.bounds.width * 0.6, y: target.bounds.midY), to: gallery.view)
        XCTAssertEqual(gallery.slot(at: point), 3)
        gallery.reorder = nil
        data.moveTab(dragged, to: 3)
        gallery.reloadTabs(animated: false)
        XCTAssertEqual(gallery.order[3], dragged)
    }

    /// Main-thread cost of scrolling 100 tabs, cold: no preview is decoded yet, so images are
    /// prepared and delivered while the scroll runs. The scroll moves one 120 Hz frame (33 pt, a
    /// brisk 4000 pt/s) per step and then yields for the rest of the frame, so image deliveries and
    /// other main-actor work land between steps. Two numbers per frame:
    /// - work: the step itself (every card placed from the new offset, cards entering and leaving);
    /// - late: how far past its 8.3 ms deadline the next step started, which counts any main-thread
    ///   work that ran in between (image assignment, prefetch).
    /// Then the same with a close in flight, so every frame also moves the cards closing the gap.
    ///
    /// Wall time on a shared simulator host moves with the host's load, so one run could miss
    /// by a fraction of a millisecond with nothing wrong (2.3 and 2.9 ms against 2 ms, on
    /// unchanged code). So: a step's work is held to its budget as main-thread CPU time (a loaded
    /// host stretches wall time, not the work done) and as wall time in the best run (a step that
    /// waits on something waits in every run); the run is done three times, cold
    /// each time (a fresh gallery, nothing decoded), its lateness measured against the idle
    /// floor just before and just after it under the same load; and the median run is held to the
    /// budgets. A load spike moves one run; a real regression (a decode on the main thread adds
    /// tens of milliseconds) moves all three. The device perf gate (`scripts/perf-gate.sh`,
    /// `perf/budgets.json`) keeps its own budgets.
    func testScrollingHundredTabsFitsTheFrameBudget() async throws {
        // Wall-clock and CPU budgets in a Debug build on a shared simulator, with no perf gate
        // behind them (perf/budgets.json has none): PLAIN_SLOW_TESTS=1 (TEST_RUNNER_ for xcodebuild).
        try XCTSkipUnless(SlowTests.enabled, SlowTests.reason)
        let ms = { (d: Duration) in String(format: "%.2f", Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000) }
        var runs: [ScrollRun] = []
        var lastGallery: TabGalleryViewController?
        for index in 0..<3 {
            let run = try await measureColdScroll()
            runs.append(run.numbers)
            lastGallery = run.gallery
            let n = run.numbers
            print("[plain-measure] gallery.scroll100 run=\(index + 1) frames=\(n.frames) work cpu p95=\(ms(n.work))ms wall p95=\(ms(n.workWall))ms late p95=\(ms(n.late))ms idle-late p95=\(ms(n.floor))ms late-over-idle=\(ms(n.lateOverFloor))ms reflow cpu p95=\(ms(n.reflow))ms wall p95=\(ms(n.reflowWall))ms")
        }
        let median = { (values: [Duration]) in values.sorted()[values.count / 2] }
        let work = median(runs.map(\.work))
        let workWall = runs.map(\.workWall).min()!
        let reflow = median(runs.map(\.reflow))
        let reflowWall = runs.map(\.reflowWall).min()!
        let lateOverFloor = median(runs.map(\.lateOverFloor))
        print("[plain-measure] gallery.scroll100 median of \(runs.count): work cpu p95=\(ms(work))ms wall p95 (best run)=\(ms(workWall))ms reflow cpu p95=\(ms(reflow))ms wall p95 (best run)=\(ms(reflowWall))ms late-over-idle p95=\(ms(lateOverFloor))ms")
        XCTAssertLessThan(work, .milliseconds(4), "a frame's scroll work leaves room in 8.3 ms")
        // Wall time too, so a step that waits (a lock, a synchronous call) is caught: it waits in
        // every run, while host load stretches only some, so the best run is held to the budget.
        XCTAssertLessThan(workWall, .milliseconds(4), "a frame's scroll step, waits included, leaves room in 8.3 ms")
        XCTAssertLessThan(reflow, .milliseconds(4), "scrolling during a close stays in budget")
        XCTAssertLessThan(reflowWall, .milliseconds(4), "scrolling during a close, waits included, stays in budget")
        // Sleep wake-ups on the simulator run a few milliseconds late even when idle; a decode on
        // the main thread would add tens of milliseconds on top.
        XCTAssertLessThan(lateOverFloor, .milliseconds(2), "nothing between frames blocks the main thread")

        let gallery = lastGallery!
        let scroll = gallery.scrollView!
        let step = Self.scrollStep

        // XCTest metrics for the trend: a warm pass, stepped without pausing.
        measure(metrics: [XCTClockMetric(), XCTCPUMetric()]) {
            var x: CGFloat = 0
            let end = gallery.metrics.maxOffset(for: gallery.order.count)
            while x < end {
                x = min(end, x + step)
                scroll.contentOffset.x = x
                scroll.layoutIfNeeded()
            }
            scroll.contentOffset.x = 0
            scroll.layoutIfNeeded()
        }
    }

    /// One run's p95s: the scroll step's work, the lateness of the next step, the timer's idle
    /// lateness under the same load, and the steps during a close.
    private struct ScrollRun {
        var frames: Int
        var work: Duration
        var workWall: Duration
        var late: Duration
        var floor: Duration
        var reflow: Duration
        var reflowWall: Duration
        var lateOverFloor: Duration { late - floor }
    }

    /// One 120 Hz frame of a brisk 4000 pt/s scroll.
    private static let scrollStep: CGFloat = 4000 / 120

    /// CPU time the calling (main) thread has used: a step's own work, without the time the
    /// thread waited for a core on a busy host.
    private static func mainThreadCPU() -> Duration {
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)))
    }

    /// A fresh gallery of 100 tabs (nothing decoded yet) scrolled to its end one frame at a time,
    /// then back while cards close; the idle floor is the higher of the timer's lateness just
    /// before and just after, so it reads the load the scroll ran under.
    private func measureColdScroll() async throws -> (numbers: ScrollRun, gallery: TabGalleryViewController) {
        let data = TabGalleryDemoData(count: 100)
        let gallery = show(data)
        let scroll = gallery.scrollView!
        let maxOffset = gallery.metrics.maxOffset(for: 100)
        XCTAssertGreaterThan(maxOffset, 10_000)
        let step = Self.scrollStep
        let frame = Duration.nanoseconds(8_333_333)
        let clock = ContinuousClock()

        // The timer's own lateness with the main thread idle: the floor the scroll is held to.
        func idleLateness(frames: Int) async throws -> [Duration] {
            var idle: [Duration] = []
            var deadline = clock.now + frame
            for _ in 0..<frames {
                try await Task.sleep(until: deadline, tolerance: .zero, clock: clock)
                idle.append(max(.zero, clock.now - deadline))
                deadline = clock.now + frame
            }
            return idle
        }
        let idleBefore = try await idleLateness(frames: 60)

        var work: [Duration] = []
        var workWall: [Duration] = []
        var late: [Duration] = []
        var offset: CGFloat = 0
        var deadline = clock.now
        while offset < maxOffset {
            let start = clock.now, cpu = Self.mainThreadCPU()
            if work.count > 0 { late.append(max(.zero, start - deadline)) }
            offset = min(maxOffset, offset + step)
            scroll.contentOffset.x = offset
            scroll.layoutIfNeeded()
            work.append(Self.mainThreadCPU() - cpu)
            workWall.append(clock.now - start)
            deadline = start + frame
            try await Task.sleep(until: deadline, tolerance: .zero, clock: clock)
        }

        // Scrolling back while closed cards' neighbors spring into their gaps.
        var reflow: [Duration] = []
        var reflowWall: [Duration] = []
        for round in 0..<40 {
            if round % 8 == 0, let id = gallery.cards.keys.first { gallery.closeTab(id) }
            let start = clock.now, cpu = Self.mainThreadCPU()
            offset = max(0, offset - step)
            scroll.contentOffset.x = offset
            scroll.layoutIfNeeded()
            reflow.append(Self.mainThreadCPU() - cpu)
            reflowWall.append(clock.now - start)
            try await Task.sleep(until: start + frame, tolerance: .zero, clock: clock)
        }
        let idleAfter = try await idleLateness(frames: 60)

        func p95(_ values: [Duration]) -> Duration {
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        }
        let numbers = ScrollRun(
            frames: work.count, work: p95(work), workWall: p95(workWall), late: p95(late),
            floor: max(p95(idleBefore), p95(idleAfter)), reflow: p95(reflow), reflowWall: p95(reflowWall)
        )
        return (numbers, gallery)
    }

    /// One scroll frame's layout pass (`layoutCards`, what `scrollViewDidScroll` runs) against the
    /// number of tabs, in the cascade: the visible set is a handful of cards whatever the count, so
    /// the pass must stay flat (docs/research/motion-audit.md). Prints the medians and p95s.
    func testLayoutPassCostByTabCount() throws {
        // Wall-clock and CPU budgets in a Debug build on a shared simulator, with no perf gate
        // behind them (perf/budgets.json has none): PLAIN_SLOW_TESTS=1 (TEST_RUNNER_ for xcodebuild).
        try XCTSkipUnless(SlowTests.enabled, SlowTests.reason)
        let clock = ContinuousClock()
        var medians: [Duration] = []
        for count in [2, 10, 50, 200] {
            let gallery = show(TabGalleryDemoData(count: count, selectedIndex: count / 2))
            let scroll = gallery.scrollView!
            let end = gallery.metrics.maxOffset(for: count)
            let step = max(1, end / 240)
            var passes: [Duration] = []
            var x: CGFloat = 0
            // Warm: every card in the range made once.
            while x < end { x += step; scroll.contentOffset.x = x }
            x = 0
            for _ in 0..<240 {
                x = (x + step).truncatingRemainder(dividingBy: max(end, 1))
                let start = clock.now
                // The delegate lays the cards out, as on a scroll frame.
                scroll.contentOffset.x = x
                passes.append(clock.now - start)
            }
            let sorted = passes.sorted()
            let median = sorted[sorted.count / 2]
            let p95 = sorted[Int(Double(sorted.count) * 0.95)]
            medians.append(median)
            let us = { (d: Duration) in String(format: "%.0f", Double(d.components.attoseconds) / 1e12 + Double(d.components.seconds) * 1e6) }
            print("[plain-measure] gallery.layoutPass tabs=\(count) cards=\(gallery.cards.count) median=\(us(median))us p95=\(us(p95))us")
        }
        // Flat in the tab count: 200 tabs cost at most a little more than 10.
        XCTAssertLessThan(medians[3], medians[1] * 3 + .microseconds(200), "the layout pass grows with the tab count")
        XCTAssertLessThan(medians[3], .milliseconds(2), "a scroll frame's layout leaves room in 8.3 ms")
    }

    /// Thumbnails decode off the main thread: 100 cards' previews prepared through the pipeline.
    func testThumbnailPipelineDecodesHundredPreviews() async {
        let data = TabGalleryDemoData(count: 100)
        let pipeline = ThumbnailPipeline()
        let clock = ContinuousClock()
        let ids = data.tabs.map(\.id)
        let elapsed = await clock.measure {
            for id in ids {
                let key = ThumbnailPipeline.Key(id: id, revision: 0, pixelWidth: 1110, maxAspectPermille: 720, kind: .thumbnail)
                let image = await pipeline.image(for: key) { await data.thumbnail(for: id) }
                XCTAssertNotNil(image)
            }
        }
        print("[plain-measure] gallery.thumbnails100 \(elapsed)")
        // Only the top of each page is kept (600 x 432 px here), and the most recent stay cached.
        let key = ThumbnailPipeline.Key(id: ids[ids.count - 1], revision: 0, pixelWidth: 1110, maxAspectPermille: 720, kind: .thumbnail)
        let first = pipeline.cached(key)
        XCTAssertNotNil(first)
        XCTAssertEqual(first.map { $0.size.height / $0.size.width } ?? 0, 0.72, accuracy: 0.01)
    }
}

/// One tab with no page yet (a new tab that is loading): its card shows paper and the mark.
@MainActor
private final class BlankTabData: TabGalleryDataSource {
    var tabs = [TabGalleryItem(id: UUID(), title: "", url: nil)]
    var selectedTabID: UUID? { tabs.first?.id }
    var canReopenClosedTab: Bool { false }

    func thumbnail(for id: UUID) async -> UIImage? { nil }
    func favicon(for id: UUID) async -> UIImage? { nil }
    func selectTab(_ id: UUID) {}
    func closeTab(_ id: UUID) {}
    func closeAllTabs() {}
    func moveTab(_ id: UUID, to index: Int) {}
    func newTab() -> UUID { UUID() }
    func reopenClosedTab() -> UUID? { nil }
}

/// One tab whose icon is missing until `iconReady`.
@MainActor
private final class LateIconData: TabGalleryDataSource {
    var tabs = [TabGalleryItem(id: UUID(), title: "Late", url: URL(string: "https://example.com"))]
    var selectedTabID: UUID? { tabs.first?.id }
    var canReopenClosedTab: Bool { false }
    var iconReady = false
    var faviconRequests = 0

    func thumbnail(for id: UUID) async -> UIImage? { nil }
    func favicon(for id: UUID) async -> UIImage? {
        faviconRequests += 1
        return iconReady ? UIImage(systemName: "star") : nil
    }
    func selectTab(_ id: UUID) {}
    func closeTab(_ id: UUID) {}
    func closeAllTabs() {}
    func moveTab(_ id: UUID, to index: Int) {}
    func newTab() -> UUID { UUID() }
    func reopenClosedTab() -> UUID? { nil }
}
/// Two tabs as one split, with Search Tabs available.
@MainActor
private final class SplitPairData: TabGalleryDataSource {
    var tabs = [
        TabGalleryItem(id: UUID(), title: "A", url: URL(string: "https://a.example")),
        TabGalleryItem(id: UUID(), title: "B", url: URL(string: "https://b.example")),
    ]
    let splitID = UUID()
    var selectedTabID: UUID? { tabs.first?.id }
    var canReopenClosedTab: Bool { false }
    var canSearchTabs: Bool { true }
    var splits: [TabListSplit] {
        [TabListSplit(id: splitID, left: tabs[0].id, right: tabs[1].id, focused: 0, isOnScreen: true)]
    }

    func thumbnail(for id: UUID) async -> UIImage? { nil }
    func favicon(for id: UUID) async -> UIImage? { nil }
    func selectTab(_ id: UUID) {}
    func closeTab(_ id: UUID) {}
    func closeAllTabs() {}
    func moveTab(_ id: UUID, to index: Int) {}
    func newTab() -> UUID { UUID() }
    func reopenClosedTab() -> UUID? { nil }
}
#endif

#if canImport(UIKit)
import BrowserCore
import DesignSystem
@testable import FeatureUI
@testable import ShellUI
import Testing
import UIKit

@MainActor
@Suite struct PageStateViewTests {
    private func colour(_ view: UIView) -> UIColor? {
        view.backgroundColor?.resolvedColor(with: view.traitCollection)
    }

    /// The page state is one view for every tab: a private tab's stands on Coal with private's
    /// button, and the next regular tab's is as before.
    @Test func aPrivateTabsErrorPageIsBlackPaper() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let state = PageStateView(frame: window.bounds)
        window.addSubview(state)
        window.isHidden = false
        state.show(.init(message: "Message", button: "Button", action: {}))
        state.setPrivate(true)
        // UIKit applies an override on its next update pass.
        state.updateTraitsIfNeeded()
        #expect(state.traitCollection[PrivateLook.self])
        #expect(state.traitCollection.userInterfaceStyle == .dark)
        // The paper itself, not its colour now: its texture arrives when it is ready.
        #expect(state.backgroundColor == Paper.privateBackground)
        #expect(Palette.onAccent.resolvedColor(with: state.traitCollection) != Palette.accent.resolvedColor(with: state.traitCollection))
        let coal = colour(state)
        state.setPrivate(false)
        state.updateTraitsIfNeeded()
        #expect(!state.traitCollection[PrivateLook.self])
        #expect(state.backgroundColor == Paper.background)
        #expect(colour(state) != coal)
    }

    // MARK: The lost page

    private func page(size: CGSize = CGSize(width: 402, height: 874), category: UIContentSizeCategory = .large) -> (UIWindow, PageStateView) {
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        let state = PageStateView(frame: window.bounds)
        state.traitOverrides.preferredContentSizeCategory = category
        state.isCovered = { false }
        state.setRoom(.init(top: 62, bottom: 84, isUnderClock: true))
        window.addSubview(state)
        window.isHidden = false
        return (window, state)
    }

    private func show(_ state: PageStateView, id: Int = 1, message: String = "You're offline.", isReady: Bool = false, tried: @escaping () -> Void = {}) {
        state.show(.init(message: message, button: isReady ? "Open Page" : "Try Again", action: tried, lostPage: id, isReady: isReady))
        state.layoutIfNeeded()
    }

    /// The words on screen.
    private func lines(_ view: UIView) -> [UILabel] {
        view.isHidden ? [] : view.subviews.flatMap { ($0 as? UILabel).map { [$0] } ?? lines($0) }.filter { !$0.isHidden }
    }

    private func button(_ state: PageStateView) throws -> UIButton {
        func find(_ view: UIView) -> UIView? {
            view.accessibilityIdentifier == "pageState.button" ? view : view.subviews.lazy.compactMap(find).first
        }
        return try #require(find(state) as? UIButton)
    }

    /// Plays until the round is lost: nobody taps.
    private func lose(_ world: LostPageView) {
        world.pilotGaps = nil
        for _ in 0 ..< 1200 where world.phase == .flying { world.advance(by: 1 / 60) }
    }

    @Test func onlyAPageThatWasNotReachedHasTheWorld() throws {
        let (_, state) = page()
        state.show(.init(message: "This page stopped working.", button: "Reload", action: {}))
        state.layoutIfNeeded()
        #expect(state.lostPage == nil)
        #expect(lines(state).map(\.text).contains("This page stopped working."))
        #expect(!lines(state).contains { $0.text == "You can still play." })
        show(state)
        let world = try #require(state.lostPage)
        #expect(!world.isRunning, "nothing runs at rest")
        #expect(lines(state).contains { $0.text == "You can still play." && $0.bounds.height > 10 })
        show(state)
        #expect(state.lostPage === world, "the same failed load again changes nothing")
        show(state, id: 2)
        #expect(state.lostPage !== world)
        state.show(nil)
        #expect(state.lostPage == nil)
    }

    @Test func theLargestTextHasThePageToItself() {
        let (_, state) = page(size: CGSize(width: 320, height: 568), category: .accessibilityExtraExtraExtraLarge)
        show(state, message: "This site can't be reached. Check the address, or try again in a little while.")
        #expect(state.lostPage == nil)
    }

    @Test func theSentenceLeavesInARunAndIsBackAfterIt() throws {
        let (_, state) = page()
        var clock: TimeInterval = 100
        state.now = { clock }
        show(state)
        let world = try #require(state.lostPage), button = try button(state)
        let place = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: state)
        #expect(state.hitTest(place, with: nil) === button)
        #expect(state.hitTest(CGPoint(x: place.x, y: place.y + button.bounds.height / 2 + 8), with: nil) === button, "a tap a little beside it")
        world.start(seed: 1)
        #expect(state.isPlaying)
        #expect(world.isRunning)
        #expect(state.hitTest(place, with: nil) === state, "a tap in a run is the plane's")
        lose(world)
        #expect(world.phase == .over)
        #expect(state.hitTest(place, with: nil) === state, "the run's last tap presses nothing")
        clock += FixedChoices.lostPageRestDelay + 0.05
        #expect(state.hitTest(place, with: nil) === button)
        for _ in 0 ..< 300 { world.advance(by: 1 / 60) }
        #expect(!world.isRunning, "it lies still")
    }

    @Test func onlyACleanTapStarts() {
        #expect(PageStateView.isCleanTap(seconds: 0.1, moved: 2))
        #expect(!PageStateView.isCleanTap(seconds: 0.6, moved: 2))
        #expect(!PageStateView.isCleanTap(seconds: 0.1, moved: 20))
    }

    @Test func whatCoversThePagePausesARun() throws {
        let (_, state) = page()
        show(state)
        let world = try #require(state.lostPage)
        world.start(seed: 1)
        world.pause()
        #expect(world.isPaused)
        #expect(!world.isRunning)
        #expect(state.isPlaying)
        world.puff()
        #expect(world.isRunning)
        world.removeFromSuperview()
        #expect(!world.isRunning)
    }

    @Test func backOnlineWaitsForTheRoundToEnd() throws {
        let (_, state) = page()
        var ended = 0
        // As the browser does: what the page says now is shown again.
        state.runEnded = { [unowned state] in
            ended += 1
            show(state, message: "You're back online.", isReady: true)
        }
        show(state)
        let world = try #require(state.lostPage)
        world.start(seed: 1)
        show(state, message: "You're back online.", isReady: true)
        #expect(state.lostPage === world)
        #expect(world.phase == .flying)
        #expect(world.note == "You're back online.")
        #expect(try button(state).configuration?.title == "Try Again", "the sentence on its way out keeps its words")
        lose(world)
        #expect(ended == 1)
        #expect(try button(state).configuration?.title == "Open Page")
    }

    @Test func voiceOverReadsTheSentenceAndButtonsFirst() async throws {
        let (_, state) = page()
        show(state)
        await withCheckedContinuation { drawn in
            state.lostPage?.appeared = { drawn.resume() }
        }
        state.lostPage?.appeared = nil
        state.lostPage?.phaseChanged?(.resting)
        let elements = try #require(state.accessibilityElements)
        #expect((elements.first as? UILabel)?.text == "You're offline.")
        #expect(elements[1] as? UIButton === (try button(state)))
        #expect((elements.last as? UIAccessibilityElement)?.accessibilityIdentifier == "lostPage.plane")
    }

    /// A hundred error pages, each with a round: nothing of one is left.
    @Test func nothingStaysBehind() async throws {
        let (_, state) = page()
        var worlds: [Weak] = []
        for id in 0 ..< 100 {
            autoreleasepool {
                show(state, id: id)
                if let world = state.lostPage {
                    worlds.append(Weak(world))
                    world.start(seed: UInt64(id + 1))
                    for _ in 0 ..< 30 { world.advance(by: 1 / 60) }
                }
                state.show(nil)
            }
        }
        #expect(worlds.count == 100)
await eventually { !worlds.contains { $0.view != nil } }
        #expect(!worlds.contains { $0.view != nil })
    }

    private func eventually(_ condition: () -> Bool) async {
        for _ in 0 ..< 10_000 where !condition() { await Task.yield() }
    }

    private struct Weak {
        weak var view: LostPageView?
        init(_ view: LostPageView) { self.view = view }
    }
}
#endif

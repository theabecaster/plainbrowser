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
        state.show(.init(message: message, button: isReady ? "Open Page" : "Reload", action: tried, lostPage: id, isReady: isReady))
        state.layoutIfNeeded()
    }

    /// The words on screen.
    private func lines(_ view: UIView) -> [UILabel] {
        view.isHidden ? [] : view.subviews.flatMap { ($0 as? UILabel).map { [$0] } ?? lines($0) }.filter { !$0.isHidden }
    }

    private func button(_ state: PageStateView, _ name: String = "button") throws -> UIButton {
        func find(_ view: UIView) -> UIView? {
            view.accessibilityIdentifier == "pageState.\(name)" ? view : view.subviews.lazy.compactMap(find).first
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
        #expect(try button(state, "play").isHidden)
        show(state)
        let world = try #require(state.lostPage)
        #expect(!world.isRunning, "nothing runs at rest")
        let play = try button(state, "play")
        #expect(!play.isHidden && play.bounds.height >= 44)
        #expect(play.configuration?.title == "Play Instead")
        show(state)
        #expect(state.lostPage === world, "the same failed load again changes nothing")
        show(state, id: 2)
        #expect(state.lostPage !== world)
        state.show(nil)
        #expect(state.lostPage == nil)
    }

    @Test func theLargestTextHasThePageToItself() throws {
        let (_, state) = page(size: CGSize(width: 320, height: 568), category: .accessibilityExtraExtraExtraLarge)
        show(state, message: "This site can't be reached. Check the address, or try again in a little while.")
        #expect(state.lostPage == nil)
        #expect(try button(state, "play").isHidden)
    }

    @Test func theSentenceLeavesInARunAndIsBackAfterIt() throws {
        let (_, state) = page()
        var clock: TimeInterval = 100
        state.now = { clock }
        show(state)
        let world = try #require(state.lostPage), button = try button(state)
        let place = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: state)
        #expect(state.hitTest(place, with: nil) === button)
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

    /// Play Instead starts, a touch on the page beside it does not; after a lost round Play Again
    /// does, once the last tap has passed.
    @Test func onlyTheButtonStarts() throws {
        let (_, state) = page()
        var clock: TimeInterval = 100, reloads = 0
        state.now = { clock }
        show(state, tried: { reloads += 1 })
        let world = try #require(state.lostPage), play = try button(state, "play")
        state.touchesBegan([], with: nil)
        #expect(world.phase == .resting)
        play.sendActions(for: .primaryActionTriggered)
        #expect(world.phase == .flying)
        lose(world)
        #expect(play.configuration?.title == "Play Again")
        #expect(try button(state).configuration?.title == "Reload")
        play.sendActions(for: .primaryActionTriggered)
        try button(state).sendActions(for: .primaryActionTriggered)
        #expect(world.phase == .over && reloads == 0, "the lost round's last tap, by VoiceOver too")
        clock += FixedChoices.lostPageRestDelay + 0.05
        play.sendActions(for: .primaryActionTriggered)
        #expect(world.phase == .flying)
        #expect(world.score == 0)
        show(state, id: 2)
        #expect(play.configuration?.title == "Play Instead", "another failed load begins anew")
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
        #expect(try button(state).configuration?.title == "Reload", "the sentence on its way out keeps its words")
        lose(world)
        #expect(ended == 1)
        #expect(try button(state).configuration?.title == "Open Page")
        #expect(try button(state, "play").configuration?.title == "Play Again")
        #expect(try !button(state, "play").isHidden)
    }

    /// A fold that leaves no room ends the run, and the page says what is true by now.
    @Test func noRoomLeftInARunShowsWhatIsTrueNow() async throws {
        let (window, state) = page()
        state.runEnded = { [unowned state] in show(state, message: "You're back online.", isReady: true) }
        show(state)
        try #require(state.lostPage).start(seed: 1)
        show(state, message: "You're back online.", isReady: true)
        state.frame = CGRect(x: 0, y: 0, width: window.bounds.width, height: 300)
        state.layoutIfNeeded()
        #expect(state.lostPage == nil)
        let button = try self.button(state)
        await eventually { button.configuration?.title == "Open Page" }
        #expect(button.configuration?.title == "Open Page")
        // Other words are measured with the button back, in one more layout pass: it goes again, and stays away.
        let play = try self.button(state, "play")
        await eventually { state.layoutIfNeeded(); return play.isHidden }
        for _ in 0 ..< 3 { state.setNeedsLayout(); state.layoutIfNeeded() }
        #expect(play.isHidden)
        #expect(!state.isPlaying)
    }

    /// Pressed before a run's strips are drawn: the plane leaves the ground all the same, by its own frames.
    @Test func thePlaneLeavesWhileItsStripsAreDrawn() async throws {
        let (_, state) = page()
        show(state)
        let world = try #require(state.lostPage)
        let clock = ContinuousClock(), end = clock.now + .seconds(20)
        while !world.hasPictures.still, clock.now < end { await Task.yield() }
        // Only a start this early says anything; a very quick Mac may have drawn all by now.
        guard world.hasPictures.still, !world.hasPictures.run else { return }
        let lies = world.shownPlane.y
        world.start(seed: 1)
        while world.shownPlane.y >= lies, clock.now < end { await Task.yield() }
        #expect(world.shownPlane.y < lies)
        #expect(!world.hasPictures.run, "the plane waited for its strips")
    }

    /// The buttons start; the plane is there only while it flies.
    @Test func voiceOverHasThePlaneOnlyInARun() throws {
        let (_, state) = page()
        show(state)
        #expect(state.accessibilityElements == nil)
        let world = try #require(state.lostPage)
        world.start(seed: 1)
        let elements = try #require(state.accessibilityElements)
        #expect(elements.count == 1)
        #expect((elements.first as? UIAccessibilityElement)?.accessibilityIdentifier == "lostPage.plane")
        lose(world)
        #expect(state.accessibilityElements == nil)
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

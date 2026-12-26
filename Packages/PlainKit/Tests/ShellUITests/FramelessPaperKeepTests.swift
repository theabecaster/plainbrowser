#if os(iOS)
import BrowserCore
@testable import DesignSystem
@testable import FeatureUI
@testable import ShellUI
import Testing
import UIKit

/// The paper of frameless is there before the push: when it is made, renewed and given back.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2))) struct FramelessPaperKeepTests {
    typealias Walk = PrivateFlowWalkTests

    @Test func madeAtRestRenewedWithTheLookAndGivenBack() async throws {
        // As after an update.
        FrameFoldKit.debugForget()
        let (browser, window) = try await Self.host()
        defer { Walk.tearDown(browser, in: window) }
        let fold = browser.framelessUI.fold
        #expect(!fold.isReady && browser.framelessUI.paper.watch == nil, "no page, no paper")

        try await Self.showPage(in: browser)
        await Self.until(10) { fold.isReady }
        #expect(fold.isReady, "made with no push")
        try await Self.push(browser)
        #expect(!fold.isHidden && !fold.hasJoined, "the first push has it from its first frame")
        await Self.settle(browser)
        #expect(fold.isHidden && fold.isReady, "kept for the next one")
        browser.endFrameless(.edge)
        await Self.settle(browser)
        try #require(!browser.framelessUI.isOn)

        // A finger just now: the next look waits for it.
        window.overrideUserInterfaceStyle = window.traitCollection.userInterfaceStyle == .dark ? .light : .dark
        MainThreadQuiet.lastTouch = CACurrentMediaTime()
        await Self.until(5) { !fold.isReady }
        #expect(!fold.isReady, "the last look's goes at once")
        #expect(browser.framelessUI.paper.watch != nil, "waiting for a quiet moment")
        await Self.until(10) { fold.isReady && !fold.lacksPaper(private: false) }
        #expect(fold.isReady && !fold.lacksPaper(private: false), "the new look's")

        // The private shield has just gone, and nothing says when its half second is over.
        fold.discard()
        Motion.debugPlaysPaper = nil
        Motion.holdCrossfades(for: 0.5)
        browser.keepFramelessPaper()
        #expect(browser.framelessUI.paper.watch != nil, "waits for it")
        await Self.until(3) { !Motion.crossfadesAtOnce }
        Motion.debugPlaysPaper = true
        await Self.until(10) { fold.isReady }
        #expect(fold.isReady, "made after it")

        let center = NotificationCenter.default
        center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(!fold.isReady, "given back")
        await Self.until(FixedChoices.framelessPaperAfterWarning + 10) { fold.isReady }
        #expect(fold.isReady, "and made again")

        let scene = try #require(window.windowScene)
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        #expect(!fold.isReady && browser.framelessUI.paper.watch == nil, "none in the background")
        center.post(name: UIScene.didActivateNotification, object: scene)
        await Self.until(10) { fold.isReady }
        #expect(fold.isReady, "made again on the return")
    }

    /// The paper is made as the finger pushes and takes longer than the push: the bars leave alone, and the
    /// paper joins them from past the window's edges, where nothing shows, so nothing jumps.
    @Test func aPushThatBeatsThePaperGetsItOnItsWay() async throws {
        _ = await FrameFoldKit.load(FrameFoldLook(sheet: .day, isFlat: false))
        FrameFoldKit.debugCold.withLock { $0.takes = 0.2 }
        defer { FrameFoldKit.debugCold.withLock { $0.takes = 0 } }
        let (browser, window) = try await Self.host()
        defer { Walk.tearDown(browser, in: window) }
        let ui = browser.framelessUI, fold = ui.fold
        try await Self.showPage(in: browser)

        try await Self.push(browser)
        #expect(fold.isHidden && fold.isMoving, "the bars alone")
        await Self.until(5) { fold.hasJoined }
        let joined = try #require(fold.currentMove)
        #expect(fold.hasJoined && !fold.isHidden && joined.from == 0 && joined.velocity == 0 && joined.to == 1)
        fold.debugSprings.bars.complete()
        #expect(ui.isOn && !fold.isMoving && fold.hasJoined && !fold.isHidden, "the bars are away, and the paper goes on")
        fold.debugSprings.paper.complete()
        #expect(fold.isHidden && !fold.hasJoined, "until its own end")
        browser.endFrameless(.edge)
        await Self.settle(browser)
        try #require(!ui.isOn)

        // Turned back meanwhile: it goes back from where it is.
        fold.discard()
        try await Self.push(browser)
        await Self.until(5) { fold.hasJoined && (fold.currentMove?.value(at: CACurrentMediaTime()) ?? 0) > 0.1 }
        try #require(fold.hasJoined)
        let place = fold.currentMove?.value(at: CACurrentMediaTime()) ?? 0
        browser.endFrameless(.edge)
        let back = try #require(fold.currentMove)
        #expect(back.to == 0 && back.from >= place && back.from < 1 && !fold.hasJoined && !fold.isHidden)
        await Self.settle(browser)
        #expect(fold.isHidden && !ui.isOn)
    }

    private static func host() async throws -> (BrowserViewController, UIWindow) {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        Motion.debugPlaysPaper = true
        browser.tabsUI.isLaunchDone = true
        browser.endAddressEditing()
        // The launch's own search: its closing holds the bar until its spring ends.
        browser.sheetUI.driver.complete()
        return (browser, window)
    }

    private static func showPage(in browser: BrowserViewController) async throws {
        let address = try #require(URL(string: "https://example.com/long"))
        let tab = browser.session.tabs.newTab(url: address)
        browser.show(tab)
        let page = try #require(browser.session.pool.webView(for: tab))
        for _ in 0..<5 where !browser.mayHideControls || page.isLoading {
            page.loadHTMLString("<html><head><title>Long</title></head><body><p>One</p></body></html>", baseURL: address)
            await until(5) { browser.mayHideControls && !page.isLoading }
        }
        try #require(browser.mayHideControls)
    }

    /// A flick that lets go in the turn it began.
    private static func push(_ browser: BrowserViewController) async throws {
        await until(5) { browser.mayPushBar }
        // What a refusal is about.
        let state = """
        hides \(browser.mayHideControls) free \(browser.isBarFree) edits \(browser.isEditingAddress) sheet \(browser.sheetUI.isLaidOutOpen) \
        rules \(browser.currentRules().acceptsBarGestures) under \(browser.isUnderPresentation) snaps \(browser.isChromeSnapping) \
        rest \(browser.chromeRest) at \(browser.collapseProgress)
        """
        try #require(browser.beginFramelessPush(landedAt: browser.view.bounds.height - 60), "\(state)")
        browser.releaseFramelessPush(60, speed: 1500, ended: true)
        try #require(browser.framelessUI.isOn)
    }

    /// No spring gets a display frame in this window: each is ended by hand.
    private static func settle(_ browser: BrowserViewController) async {
        let ui = browser.framelessUI
        await until(5) {
            ui.fold.debugSprings.bars.complete()
            ui.fold.debugSprings.paper.complete()
            return !ui.showsMotion
        }
        #expect(!ui.showsMotion, "at rest")
    }

    /// A bounded poll.
    private static func until(_ seconds: Double, _ condition: () -> Bool) async {
        let limit = ContinuousClock.now + .seconds(seconds)
        while !condition(), ContinuousClock.now < limit {
            await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { next.resume() }
            }
        }
    }
}
#endif

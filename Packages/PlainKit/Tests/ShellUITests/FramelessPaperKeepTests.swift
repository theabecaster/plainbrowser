#if os(iOS)
import BrowserCore
@testable import DesignSystem
@testable import ShellUI
import Testing
import UIKit

/// The paper of frameless is there before the push: when it is made, renewed and given back.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2))) struct FramelessPaperKeepTests {
    typealias Walk = PrivateFlowWalkTests

    @Test func madeAtRestRenewedWithTheLookAndGivenBack() async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        Motion.debugPlaysPaper = true
        browser.tabsUI.isLaunchDone = true
        browser.endAddressEditing()
        let fold = browser.framelessUI.fold
        #expect(!fold.isReady && browser.framelessUI.paper.watch == nil, "no page, no paper")

        let address = try #require(URL(string: "https://example.com/long"))
        let tab = browser.session.tabs.newTab(url: address)
        browser.show(tab)
        let page = try #require(browser.session.pool.webView(for: tab))
        for _ in 0..<5 where !browser.mayHideControls || page.isLoading {
            page.loadHTMLString("<html><head><title>Long</title></head><body><p>One</p></body></html>", baseURL: address)
            await Self.until(5) { browser.mayHideControls && !page.isLoading }
        }
        try #require(browser.mayHideControls)
        await Self.until(10) { fold.isReady }
        #expect(fold.isReady, "made with no push")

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

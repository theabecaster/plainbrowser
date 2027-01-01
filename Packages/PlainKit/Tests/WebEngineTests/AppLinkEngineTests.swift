#if canImport(UIKit)
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

@MainActor
@Suite(.serialized) struct AppLinkEngineTests {
    @Sendable nonisolated static func route(_ request: TestServer.Request) -> TestServer.Response {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        func redirect(to location: String, status: Int = 302) -> TestServer.Response {
            var response = TestServer.Response.html("")
            response.status = status
            response.reason = "Found"
            response.headers["Location"] = location
            return response
        }
        switch path {
        case "/hop1": return redirect(to: "/hop2")
        case "/hop2": return redirect(to: "/b", status: 307)
        case "/schemes":
            return .html(Pages.page(title: "Schemes", body: """
                <a id=mail href='mailto:someone@example.com'>mail</a>
                <a id=app href='spotify:track:1'>app</a>
                <a id=run href='shortcuts://run-shortcut?name=x'>run</a>
                <a id=own href='plainbrowser://tabs'>own</a>
                <a id=intent href='intent://x/#Intent;scheme=app;S.browser_fallback_url=http%3A%2F%2F\(request.headers["host"] ?? "")%2Fb;end'>intent</a>
                <iframe id=frame srcdoc="<a id=app href='spotify:track:2'>app</a>"></iframe>
                """))
        default: return Pages.route(request)
        }
    }

    private func makeHarness() async throws -> (Harness, Tab) {
        let harness = try await Harness(route: Self.route)
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        return (harness, tab)
    }

    // MARK: Redirect hops

    /// Also proves that a server redirect keeps the load's `mainFrameNavigation`: were it another
    /// navigation, no hop would be offered.
    @Test func eachRedirectHopOfAnOutsideLoadIsOfferedOnceUntilThePageCommits() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        #expect(harness.host.appOffers == [harness.server.url("/hop2"), harness.server.url("/b")])
        #expect(harness.host.tabsTakenByApps.isEmpty)
        #expect(harness.pool.slot(for: tab)?.appLinks.window == nil)
        // The page is the user's now: a link in it is WebKit's, never offered by Plain.
        _ = try await harness.evaluate("location.href = '/hop1'; 0", in: tab)
        try await Task.sleep(for: .milliseconds(500))
        #expect(harness.host.appOffers.count == 2)
    }

    @Test func anOrdinaryLoadIsNeverOffered() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        tab.load(harness.server.url("/hop1"))
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        #expect(harness.host.appOffers.isEmpty)
    }

    @Test func aPrivateTabIsNeverOffered() async throws {
        let harness = try await Harness(route: Self.route)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        #expect(harness.host.appOffers.isEmpty)
    }

    @Test func anAppTakingAHopStopsTheLoadAndTellsTheShellToCloseTheTab() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        harness.host.appTakesPaths = ["/hop2"]
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await waitUntil("the handoff") { !harness.host.tabsTakenByApps.isEmpty }
        #expect(harness.host.tabsTakenByApps.first === tab)
        #expect(harness.host.appOffers == [harness.server.url("/hop2")])
        try await waitUntil("the load to stop") { !tab.isLoading }
        #expect(harness.pool.existingWebView(for: tab)?.url == nil)
        #expect(tab.loadError == nil)
    }

    @Test func aPostFramesExitKeepsItsTabWhenAnAppTakesAHop() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/a", in: tab)
        harness.host.appTakesPaths = ["/hop2"]
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: false)
        try await waitUntil("the offer") { !harness.host.appOffers.isEmpty }
        try await waitUntil("the load to stop") { !tab.isLoading }
        #expect(harness.host.tabsTakenByApps.isEmpty)
        #expect(tab.url == harness.server.url("/a"))
    }

    @Test func aStopWhileAHopWaitsAnswersWebKitAndDropsTheLateAnswer() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        harness.host.holdsAppAnswers = true
        harness.host.appTakesPaths = ["/hop2"]
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await waitUntil("the offer") { !harness.host.appOffers.isEmpty }
        #expect(tab.isLoading)
        tab.stopLoading()
        #expect(harness.pool.slot(for: tab)?.appLinks.window == nil)
        try await waitUntil("the load to stop") { !tab.isLoading }
        // The app answers late.
        harness.host.holdsAppAnswers = false
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.host.tabsTakenByApps.isEmpty)
        #expect(harness.pool.existingWebView(for: tab)?.url == nil)
        // The tab still works.
        try await harness.load("/a", in: tab)
    }

    @Test func aTapOrAnotherLoadEndsTheWindow() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        harness.host.holdsAppAnswers = true
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await waitUntil("the offer") { !harness.host.appOffers.isEmpty }
        let slot = try #require(harness.pool.slot(for: tab))
        // A finger coming down is enough (a scroll, a pinch, a long press): no tap needed.
        slot.appLinks.recognizer?.onTouch?()
        #expect(slot.appLinks.window == nil)
        #expect(slot.appLinks.lastTap == nil)
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await waitUntil("the second offer") { harness.host.appOffers.count == 2 }
        // The held hop is cancelled and the new page loads unchecked.
        harness.host.holdsAppAnswers = false
        try await harness.load("/a", in: tab)
        #expect(harness.host.tabsTakenByApps.isEmpty)
    }

    @Test func aWindowThatEndedBeforeIOSCouldBeAskedOpensNothing() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        // The check waits (the scene is not active yet); the user stops the load meanwhile.
        harness.host.holdsBeforeAsking = true
        harness.host.appTakesPaths = ["/hop2"]
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await waitUntil("the offer") { !harness.host.appOffers.isEmpty }
        tab.stopLoading()
        harness.host.holdsBeforeAsking = false
        try await waitUntil("the dropped offer") { harness.host.unwantedOffers == 1 }
        #expect(harness.host.tabsTakenByApps.isEmpty)
    }

    @Test func everyNavigationInTheTabCounts() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/a", in: tab)
        let before = tab.navigationCount
        // A script's click here; a tap is the same navigation.
        _ = try await harness.evaluate("document.getElementById('next').click(); 0", in: tab)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        #expect(tab.navigationCount > before)
    }

    @Test func aTouchDropsAHeldTabsWait() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        tab.holdForApp(harness.server.url("/a"))
        harness.pool.slot(for: tab)?.appLinks.recognizer?.onTouch?()
        #expect(!tab.isHeldForApp)
        #expect(tab.resolveAppHold(opened: true) == .dropped)
    }

    @Test func closingTheTabWhileAHopWaitsAnswersWebKit() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        harness.host.holdsAppAnswers = true
        harness.host.appTakesPaths = ["/hop2"]
        tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
        try await waitUntil("the offer") { !harness.host.appOffers.isEmpty }
        harness.pool.close(tab)
        harness.host.holdsAppAnswers = false
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.host.tabsTakenByApps.isEmpty)
    }

    /// WebKit raises (NSInternalInconsistencyException) when a decision handler goes away
    /// unanswered.
    @Test func aHeldDecisionIsAnsweredExactlyOnce() {
        var answers: [WKNavigationActionPolicy] = []
        do { _ = WebViewPool.HeldDecision { answers.append($0) } }
        #expect(answers == [.cancel])
        answers = []
        do {
            let held = WebViewPool.HeldDecision { answers.append($0) }
            held.settle(.allow)
            held.settle(.cancel)
        }
        #expect(answers == [.allow])
    }

    /// The pool goes with the window, and the late answer finds none. A handler dropped unanswered
    /// would make WebKit raise and end the app.
    @Test func losingThePoolWhileAHopWaitsAnswersWebKit() async throws {
        var harness: Harness? = try await Harness(route: Self.route)
        let host = try #require(harness?.host)
        weak var pool = harness?.pool
        do {
            let harness = try #require(harness)
            let tab = harness.pool.makeTab()
            harness.pool.attach(tab, to: harness.container)
            host.holdsAppAnswers = true
            tab.loadFromOutside(harness.server.url("/hop1"), closesTabOnHandoff: true)
            try await waitUntil("the offer") { !host.appOffers.isEmpty }
            harness.container.subviews.forEach { $0.removeFromSuperview() }
            harness.cleanUp()
        }
        harness = nil
        #expect(pool == nil)
        host.holdsAppAnswers = false
        try await Task.sleep(for: .milliseconds(300))
        #expect(host.tabsTakenByApps.isEmpty)
    }

    // MARK: A tab held for a late answer

    @Test func aHeldTabShowsTheAddressAndLoadsWhenNoAppTookIt() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        let url = harness.server.url("/hop1")
        tab.holdForApp(url)
        #expect(tab.url == url)
        #expect(tab.isLoading)
        #expect(tab.isHeldForApp)
        #expect(harness.pool.existingWebView(for: tab)?.isLoading == false)
        #expect(tab.resolveAppHold(opened: false) == .loaded)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        // Its redirects are offered like any outside load's.
        #expect(harness.host.appOffers.count == 2)
        #expect(tab.resolveAppHold(opened: true) == .dropped)
    }

    @Test func aHeldTabClosesWhenTheAppTookItAndIgnoresTheAnswerAfterAStop() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        tab.holdForApp(harness.server.url("/a"))
        #expect(tab.resolveAppHold(opened: true) == .closes)
        #expect(!tab.isLoading)

        tab.holdForApp(harness.server.url("/a"))
        tab.stopLoading()
        #expect(!tab.isLoading)
        #expect(tab.url == nil)
        #expect(!tab.isHeldForApp)
        #expect(tab.resolveAppHold(opened: false) == .dropped)

        // An address typed meanwhile wins.
        tab.holdForApp(harness.server.url("/a"))
        try await harness.load("/b", in: tab)
        #expect(tab.resolveAppHold(opened: false) == .dropped)
        #expect(tab.url == harness.server.url("/b"))
    }

    // MARK: Custom schemes

    private func click(_ id: String, in tab: Tab, _ harness: Harness, tapped: Bool) async throws {
        if tapped { harness.pool.slot(for: tab)?.appLinks.recognizer?.onTap?() }
        _ = try await harness.evaluate("document.getElementById('\(id)').click(); 0", in: tab)
    }

    @Test func mailOpensAtOnceOnARealTapAndAsksForAScriptsClick() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/schemes", in: tab)
        try await click("mail", in: tab, harness, tapped: true)
        try await waitUntil("the open") { harness.host.externalOpens.count == 1 }
        #expect(harness.host.externalOpens[0].asking == false)
        // The tap is spent: a script's click right after it asks.
        try await click("mail", in: tab, harness, tapped: false)
        try await waitUntil("the question") { harness.host.externalOpens.count == 2 }
        #expect(harness.host.externalOpens[1].asking == true)
    }

    @Test func shortcutsAndOtherSchemesAskEvenWhenTapped() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/schemes", in: tab)
        try await click("run", in: tab, harness, tapped: true)
        try await waitUntil("the question") { harness.host.externalOpens.count == 1 }
        try await click("app", in: tab, harness, tapped: true)
        try await waitUntil("the question") { harness.host.externalOpens.count == 2 }
        #expect(harness.host.externalOpens.allSatisfy { $0.asking })
    }

    @Test func afterACancelOnlyATapAsksAgainUntilTheUserNavigates() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/schemes", in: tab)
        harness.host.externalResult = .declined
        try await click("app", in: tab, harness, tapped: false)
        try await waitUntil("the question") { harness.host.externalOpens.count == 1 }
        try await waitUntil("the cancel") { harness.pool.slot(for: tab)?.appLinks.promptGate.isCancelled == true }
        // A script retry and a reload change nothing.
        try await click("app", in: tab, harness, tapped: false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.host.externalOpens.count == 1)
        tab.reload()
        try await harness.waitForLoad(of: harness.server.url("/schemes"), in: tab)
        try await click("app", in: tab, harness, tapped: false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(harness.host.externalOpens.count == 1)
        // A real tap asks again.
        try await click("app", in: tab, harness, tapped: true)
        try await waitUntil("the tapped question") { harness.host.externalOpens.count == 2 }
        // A load from Plain resets it.
        try await harness.load("/schemes", in: tab)
        // So only the gate decides.
        harness.pool.externalLimiter.reset(tab.id)
        try await click("app", in: tab, harness, tapped: false)
        try await waitUntil("the question after a load") { harness.host.externalOpens.count == 3 }
    }

    @Test func aQuestionNobodyAnsweredIsNoCancel() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/schemes", in: tab)
        harness.host.externalResult = .unanswered
        try await click("app", in: tab, harness, tapped: false)
        try await waitUntil("the question") { harness.host.externalOpens.count == 1 }
        try await click("app", in: tab, harness, tapped: false)
        try await waitUntil("the question again") { harness.host.externalOpens.count == 2 }
        let mayAskOnceMore = harness.pool.externalLimiter.allow(tab.id)
        #expect(!mayAskOnceMore, "no loop of them")
    }

    @Test func aFailedOpenIsToldOncePerPage() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/schemes", in: tab)
        harness.host.externalResult = .failed
        try await click("mail", in: tab, harness, tapped: true)
        try await waitUntil("the failure") { harness.host.openFailures == 1 }
        try await click("mail", in: tab, harness, tapped: true)
        try await waitUntil("the second open") { harness.host.externalOpens.count == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.host.openFailures == 1)
        try await harness.load("/a", in: tab)
        try await harness.load("/schemes", in: tab)
        try await click("mail", in: tab, harness, tapped: true)
        try await waitUntil("the failure on a new page") { harness.host.openFailures == 2 }
    }

    @Test func anIframeAsksOnlyFromATapAndPlainLinksAndIntentsNeedOne() async throws {
        let (harness, tab) = try await makeHarness()
        defer { harness.cleanUp() }
        try await harness.load("/schemes", in: tab)
        let frameClick = "document.getElementById('frame').contentDocument.getElementById('app').click(); 0"
        _ = try await harness.evaluate(frameClick, in: tab)
        try await click("own", in: tab, harness, tapped: false)
        try await click("intent", in: tab, harness, tapped: false)
        try await Task.sleep(for: .milliseconds(400))
        #expect(harness.host.externalOpens.isEmpty)
        #expect(harness.host.plainLinks.isEmpty)
        #expect(tab.url == harness.server.url("/schemes"))

        harness.pool.slot(for: tab)?.appLinks.recognizer?.onTap?()
        _ = try await harness.evaluate(frameClick, in: tab)
        try await waitUntil("the iframe's question") { harness.host.externalOpens.count == 1 }
        try await click("own", in: tab, harness, tapped: true)
        try await waitUntil("Plain's own link") { harness.host.plainLinks.count == 1 }
        try await click("intent", in: tab, harness, tapped: true)
        try await harness.waitForLoad(of: harness.server.url("/b"), in: tab)
        #expect(harness.host.externalOpens.count == 1)
    }
}
#endif

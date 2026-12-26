#if os(iOS)
import BrowserCore
import DesignSystem
@testable import ShellUI
import Testing
import UIKit
import WebKit

/// Escape on a frameless page. No simulator hands XCTest's Escape to the app, so the key's command is asked for and
/// performed here, as UIKit does it.
@MainActor @Suite(.serialized, .ownMotion, .timeLimit(.minutes(2))) struct FramelessKeyTests {
    typealias Walk = PrivateFlowWalkTests

    @Test func escapeBringsTheBarsBackAndIsThePagesOtherwise() async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.endAddressEditing()
        let address = try #require(URL(string: "https://example.com/long"))
        let tab = browser.session.tabs.newTab(url: address)
        browser.show(tab)
        let page = try #require(browser.session.pool.webView(for: tab))
        let text = (0..<80).map { "<p>Paragraph \($0), one of many on a long page.</p>" }.joined()
        // The tab's own load of its address may still end after this one began.
        for _ in 0..<5 where !browser.mayHideControls {
            page.loadHTMLString("<html><head><title>Long</title></head><body>\(text)</body></html>", baseURL: address)
            await Self.until(5) { browser.mayHideControls && !page.isLoading }
        }
        try #require(browser.mayHideControls, "the page can go frameless")

        let escape = try #require(browser.keyCommands?.first { $0.input == UIKeyCommand.inputEscape && $0.modifierFlags.isEmpty })
        let action = try #require(escape.action)
        #expect(!browser.canPerformAction(action, withSender: escape), "with the bars here it is the page's")

        browser.hideControls(of: tab)
        await Self.until(5) { browser.framelessUI.isOn }
        try #require(browser.framelessUI.isOn)
        #expect(browser.canPerformAction(action, withSender: escape))
        browser.perform(action, with: escape)
        #expect(!browser.framelessUI.isOn, "the bars are on their way back; their motion needs a window on a screen, and the UI tests have it")
        #expect(!browser.canPerformAction(action, withSender: escape), "and it is the page's again")
    }

    /// A touch on a toast is no use of the bars: they would stay for it.
    @Test func whatCountsAsTheBars() async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        #expect(browser.isOfTheBars(browser.pill) && browser.isOfTheBars(browser.buttonBar))
        #expect(!browser.isOfTheBars(browser.tabsUI.toast) && !browser.isOfTheBars(browser.webContainer))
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

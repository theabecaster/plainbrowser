#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
import UIKit
import WebKit
@testable import WebEngine

/// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
/// once, allowed per site"): WebKit refuses them, Plain hears of it and says so once, the notice's
/// Open opens exactly the one asked for, and a site the user allowed opens a few by itself.
@Suite(.serialized) @MainActor
struct PopupTests {
    /// The test site, as the engine keys its choices.
    private static let site = "127.0.0.1"

    /// A harness whose opened children attach at once, as the shell would show them, with a
    /// popup clock that never counts two asks inside one burst (the per-tab rate limit is not what
    /// these tests check).
    private func harness(popups: any SitePopupStore = InMemorySitePopupStore()) async throws -> Harness {
        let harness = try await Harness(popups: popups)
        harness.host.childContainer = harness.makePane(size: CGSize(width: 390, height: 780))
        var now = ContinuousClock.now
        harness.pool.popupClock = {
            now = now.advanced(by: .seconds(60))
            return now
        }
        return harness
    }

    /// Long enough for a page's script reports and any window they could open to arrive.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(600))
    }

    @Test func aPopupWithoutATapIsHeldBackAndToldOnce() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/popper?n=3&link", in: tab)

        // Three by window.open; the script-clicked link is refused silently (not watched).
        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 3 }
        try await settle()
        #expect(harness.host.opened.isEmpty, "nothing opened without a tap")
        #expect(harness.host.popupNotices == [1], "one notice for the page load")
        #expect(!harness.server.requests.contains { $0.path.hasPrefix("/child") })
    }

    @Test func aPopupFromATapOpensAsBeforeWithNoNotice() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/opener", in: tab)

        // evaluateJavaScript runs with a user gesture, like a tap.
        _ = try await harness.evaluate("window.open('/child'); 0", in: tab)
        try await waitUntil("child tab") { harness.host.opened.count == 1 }
        try await settle()
        #expect(harness.host.popupNotices.isEmpty)
        #expect(harness.pool.heldPopups(in: tab) == 0)
    }

    @Test func openOpensOnlyTheOneTheNoticeSpokeForAsAChildThatKeepsItsOpener() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/popper?n=3", in: tab)
        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 3 }

        #expect(harness.pool.openHeldPopup(in: tab))
        try await waitUntil("child tab") { harness.host.opened.count == 1 }
        let child = harness.host.opened[0].child
        #expect(child.openerID == tab.id)
        // The first one held back, which the notice spoke for; later ones never replace it.
        try await harness.waitForLoad(of: harness.server.url("/child-2"), in: child)
        // The child reached its opener through window.opener (sign-in pop-ups depend on it).
        try await waitUntil("opener got the message") { tab.title == "got hello" }

        try await settle()
        #expect(harness.host.opened.count == 1, "the others held back are let go")
        #expect(!harness.pool.openHeldPopup(in: tab), "Open opens one, once")
        #expect(harness.host.opened.count == 1)
    }

    @Test func anAllowedSiteOpensItsPopupsUpToTheCap() async throws {
        let popups = InMemorySitePopupStore()
        popups.setPopupsAllowed(true, forSite: Self.site)
        let harness = try await harness(popups: popups)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        let tries = FixedChoices.popupsOpenedPerPage + 2
        try await harness.load("/popper?n=\(tries)", in: tab)

        try await waitUntil("opened up to the cap") { harness.host.opened.count == FixedChoices.popupsOpenedPerPage }
        try await waitUntil("the rest held back") { harness.pool.heldPopups(in: tab) == 2 }
        try await settle()
        #expect(harness.host.opened.count == FixedChoices.popupsOpenedPerPage, "no more than the cap")
        #expect(harness.host.opened.allSatisfy { $0.child.openerID == tab.id })
        #expect(harness.host.popupNotices == [1], "past the cap, the notice as on any site")
    }

    @Test func anAllowedSiteInATabOutOfSightOpensNothingByItself() async throws {
        let popups = InMemorySitePopupStore()
        popups.setPopupsAllowed(true, forSite: Self.site)
        let harness = try await harness(popups: popups)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        // Never attached: a background tab loading.
        try await harness.load("/popper", in: tab)
        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 1 }
        try await settle()
        #expect(harness.host.opened.isEmpty)
    }

    @Test func anAllowedSiteDoesNotCarryAFrameOfAnotherSite() async throws {
        let popups = InMemorySitePopupStore()
        popups.setPopupsAllowed(true, forSite: Self.site)
        let harness = try await harness(popups: popups)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/popper-framed", in: tab)

        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 1 }
        try await settle()
        #expect(harness.host.opened.isEmpty, "the frame's site was never allowed")
        #expect(harness.host.popupNotices == [1])
    }

    @Test func allowingASiteIsRememberedAndTakingItBackHoldsThemAgain() async throws {
        let popups = InMemorySitePopupStore()
        let harness = try await harness(popups: popups)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/popper", in: tab)
        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 1 }
        #expect(!harness.pool.popupsAllowed(in: tab))

        harness.pool.setPopupsAllowed(true, in: tab, shown: tab.url)
        #expect(popups.popupsAllowed(forSite: Self.site), "remembered in the regular store")
        tab.reload()
        try await waitUntil("opened by itself") { harness.host.opened.count == 1 }
        #expect(harness.host.popupNotices == [1], "nothing more to say")

        harness.pool.setPopupsAllowed(false, in: tab, shown: tab.url)
        #expect(!popups.popupsAllowed(forSite: Self.site))
        tab.reload()
        try await waitUntil("held back again") { harness.pool.heldPopups(in: tab) == 1 }
        try await settle()
        #expect(harness.host.opened.count == 1)
        #expect(harness.host.popupNotices == [1, 1], "a new page load says so again")
    }

    @Test func aPrivateTabsAllowStaysInThePrivateSession() async throws {
        let popups = InMemorySitePopupStore()
        let harness = try await harness(popups: popups)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/popper", in: tab)
        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 1 }

        harness.pool.setPopupsAllowed(true, in: tab, shown: tab.url)
        #expect(harness.pool.popupsAllowed(in: tab))
        #expect(!popups.popupsAllowed(forSite: Self.site), "never written to the regular store")
        tab.reload()
        try await waitUntil("opened by itself") { harness.host.opened.count == 1 }
        #expect(harness.host.opened[0].child.isPrivate, "the private page's child is private")

        // A regular tab of the same site is not allowed.
        let regular = harness.pool.makeTab()
        harness.pool.attach(regular, to: harness.makePane(size: CGSize(width: 390, height: 780)))
        try await harness.load("/b", in: regular)
        #expect(!harness.pool.popupsAllowed(in: regular))

        // Gone with the private session.
        harness.pool.close(harness.host.opened[0].child)
        harness.pool.close(tab)
        harness.pool.endPrivateSession()
        let next = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(next, to: harness.container)
        try await harness.load("/b", in: next)
        #expect(!harness.pool.popupsAllowed(in: next))
    }

    @Test func aRegularAllowHoldsInPrivateTabsToo() async throws {
        let popups = InMemorySitePopupStore()
        popups.setPopupsAllowed(true, forSite: Self.site)
        let harness = try await harness(popups: popups)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab(isPrivate: true)
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/b", in: tab)
        #expect(harness.pool.popupsAllowed(in: tab))
        // Taken back in private: for the private session only.
        harness.pool.setPopupsAllowed(false, in: tab, shown: tab.url)
        #expect(!harness.pool.popupsAllowed(in: tab))
        #expect(popups.popupsAllowed(forSite: Self.site))
    }

    @Test func aPageThatPostsItsOwnReportCannotOpenMoreThanOne() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/opener", in: tab)
        // A page that answers its own opener's `window.open` with two more: Open still opens one.
        _ = try await harness.evaluate("""
            window.webkit.messageHandlers.plainPopup.postMessage({ url: location.origin + '/child', name: '', features: '' });
            window.addEventListener('blur', () => { window.open('/child-2'); window.open('/child-3'); });
            0
            """, in: tab)
        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 1 }
        #expect(harness.pool.openHeldPopup(in: tab))
        try await waitUntil("child tab") { harness.host.opened.count == 1 }
        try await settle()
        #expect(harness.host.opened.count == 1)
    }

    @Test func aReportNamingAWindowStillOpensANewTab() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/opener", in: tab)
        // A forged report that names the page's own window: Open must not load over the page.
        _ = try await harness.evaluate("""
            window.name = 'self';
            window.webkit.messageHandlers.plainPopup.postMessage({ url: location.origin + '/child', name: 'self', features: '' });
            0
            """, in: tab)
        try await waitUntil("held back") { harness.pool.heldPopups(in: tab) == 1 }
        #expect(harness.pool.openHeldPopup(in: tab))
        try await waitUntil("child tab") { harness.host.opened.count == 1 }
        try await settle()
        #expect(tab.url == harness.server.url("/opener"), "the page stays")
    }

    @Test func aChoiceOfferedOnOneSiteNeverChangesAnother() async throws {
        let popups = InMemorySitePopupStore()
        let harness = try await harness(popups: popups)
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/b", in: tab)
        // A menu built on another site's page, picked after the tab moved on.
        let other = try #require(URL(string: "https://elsewhere.example/page"))
        #expect(!harness.pool.setPopupsAllowed(true, in: tab, shown: other))
        #expect(!popups.popupsAllowed(forSite: Self.site))
        #expect(!popups.popupsAllowed(forSite: "elsewhere.example"))
    }

    @Test func aPopupKeepsItsNoOpenerAndNoReferrerWhereverTheyAre() {
        #expect(HeldPopup.protections(in: "") == "")
        #expect(HeldPopup.protections(in: "=") == "")
        #expect(HeldPopup.protections(in: "=noreferrer") == "noopener,noreferrer", "leading separators are skipped")
        #expect(HeldPopup.protections(in: "noopener==1") == "noopener")
        #expect(HeldPopup.protections(in: "noopener = yes") == "noopener")
        #expect(HeldPopup.protections(in: "noopener=abc") == "", "not a number: off, as in WebKit")
        #expect(HeldPopup.protections(in: "noopener=2x") == "noopener")
        #expect(HeldPopup.protections(in: "noopener noreferrer=-0") == "noopener")
        #expect(HeldPopup.protections(in: "noreferrer=0000000000000000001") == "noopener,noreferrer")
        #expect(HeldPopup.protections(in: "noreferrer=1\u{0301}") == "noopener,noreferrer", "a digit before junk counts")
        #expect(HeldPopup.protections(in: "noopener=\u{00A0}1") == "", "only ASCII whitespace is skipped")
        #expect(HeldPopup.protections(in: "=,noopener,==") == "noopener")
        #expect(HeldPopup.protections(in: "width=200,height=100") == "")
        #expect(HeldPopup.protections(in: "noopener") == "noopener")
        #expect(HeldPopup.protections(in: "NoReferrer") == "noopener,noreferrer")
        #expect(HeldPopup.protections(in: "noopener=0, noreferrer=no") == "")
        #expect(HeldPopup.protections(in: String(repeating: "width=1,", count: 65) + "noreferrer") == "noopener,noreferrer")
        #expect(HeldPopup.protections(in: String(repeating: "x", count: HeldPopup.featuresReadLimit + 1)) == "noopener,noreferrer")
    }

    @Test func aReportOfAnotherSchemeIsIgnored() async throws {
        let harness = try await harness()
        defer { harness.cleanUp() }
        let tab = harness.pool.makeTab()
        harness.pool.attach(tab, to: harness.container)
        try await harness.load("/opener", in: tab)
        _ = try await harness.evaluate("""
            window.webkit.messageHandlers.plainPopup.postMessage({ url: 'javascript:alert(1)', name: '', features: '' });
            window.webkit.messageHandlers.plainPopup.postMessage({ url: 'data:text/html,hi', name: '', features: '' });
            window.webkit.messageHandlers.plainPopup.postMessage('nonsense');
            0
            """, in: tab)
        try await settle()
        #expect(harness.pool.heldPopups(in: tab) == 0)
        #expect(harness.host.popupNotices.isEmpty)
    }
}
#endif

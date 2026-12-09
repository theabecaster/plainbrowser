import BrowserCore
import Testing

/// Pop-ups a page opens without a tap (docs/state-rules.md, "Toasts"): what happens to each, and
/// when the notice says so.
@Suite struct PagePopupsTests {
    @Test func theFirstHeldBackIsToldAndTheRestAreCountedQuietly() {
        var page = PagePopups()
        #expect(page.refused(siteAllows: false) == .tell(count: 1))
        page.didTell()
        #expect(page.refused(siteAllows: false) == .hold(count: 2))
        #expect(page.refused(siteAllows: false) == .hold(count: 3))
        #expect(page.held == 3)
        #expect(page.opened == 0)
    }

    @Test func aNoticeThatCouldNotShowIsAskedForAgain() {
        var page = PagePopups()
        #expect(page.refused(siteAllows: false) == .tell(count: 1))
        // Not shown (another tab was on screen): the next one asks again.
        #expect(page.refused(siteAllows: false) == .tell(count: 2))
    }

    @Test func theNoticeComesBackOnlyAfterATapOnThePage() {
        var page = PagePopups()
        page.userTapped()
        _ = page.refused(siteAllows: false)
        page.didTell()
        #expect(page.refused(siteAllows: false) == .hold(count: 2))
        page.userTapped()
        #expect(page.refused(siteAllows: false) == .tell(count: 3))
        page.didTell()
        #expect(page.refused(siteAllows: false) == .hold(count: 4))
    }

    @Test func anAllowedSiteOpensUpToTheCapThenIsHeldBack() {
        var page = PagePopups()
        for _ in 0..<FixedChoices.popupsOpenedPerPage {
            #expect(page.refused(siteAllows: true) == .open)
        }
        #expect(page.refused(siteAllows: true) == .tell(count: 1))
        #expect(page.opened == FixedChoices.popupsOpenedPerPage)
    }

    @Test func aRunawayPageIsDroppedPastTheCount() {
        var page = PagePopups()
        page.didTell()
        for _ in 0..<FixedChoices.popupsCountedPerPage { _ = page.refused(siteAllows: false) }
        #expect(page.refused(siteAllows: false) == .drop)
        #expect(page.held == FixedChoices.popupsCountedPerPage)
    }

    @Test func theNoticeSaysHowManyInPlainWords() {
        #expect(PagePopups.notice(count: 1) == "Pop-up blocked")
        #expect(PagePopups.notice(count: 3) == "3 pop-ups blocked")
    }

    @Test func siteSettingsShowsPopupsOnlyWhenTheSiteTriedOrIsAllowed() {
        #expect(!PagePopups.showsSiteSetting(allowed: false, heldOnPage: 0))
        #expect(PagePopups.showsSiteSetting(allowed: false, heldOnPage: 1))
        #expect(PagePopups.showsSiteSetting(allowed: true, heldOnPage: 0))
    }

    @Test func theCapsStaySmall() {
        // A sign-in or a payment needs one; no allow buys a stream of tabs.
        #expect((1...5).contains(FixedChoices.popupsOpenedPerPage))
        #expect(FixedChoices.popupsNeedATap)
    }
}

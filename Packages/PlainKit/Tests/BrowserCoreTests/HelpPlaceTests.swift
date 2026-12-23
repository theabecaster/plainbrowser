import BrowserCore
import Testing

/// The help's place catalog (docs/research/team-friend-design.md §6.2): ids, the card's words and
/// the availability rule, checked when a card shows and again at the tap.
@Suite struct HelpPlaceTests {
    /// Everything on: a regular page with every sheet item, signed in, a download listed.
    private static let everything = HelpPlaceContext(
        pageOpen: true, regularPage: true, signedIn: true,
        pageSheetItems: Set(HelpPlace.allCases.filter { $0.area == .pageSheet }), downloadsListed: true,
        appIconChangeable: true, tabLayoutApplies: true
    )

    @Test func idsRoundTripAndAreUnique() {
        for place in HelpPlace.allCases {
            #expect(HelpPlace(id: place.id) == place)
        }
        #expect(Set(HelpPlace.allCases.map(\.id)).count == HelpPlace.allCases.count)
        #expect(HelpPlace(id: "settings.nope") == nil)
        #expect(HelpPlace(id: "") == nil)
    }

    @Test func everyPlaceHasACardTitleAndGlyph() {
        for place in HelpPlace.allCases {
            #expect(!place.title.isEmpty, "\(place.id)")
            #expect(!place.glyph.isEmpty, "\(place.id)")
            #expect(place.since == HelpPlace.catalogSince)
        }
    }

    /// One symbol, one meaning (docs/ui-motion.md §2.1): the hand is private browsing, never
    /// content blocking; Messages' bubbles are Messages', never Site Comments'.
    @Test func glyphsKeepTheirMeaning() {
        #expect(HelpPlace.tabsPrivate.glyph == "plain.private")
        #expect(HelpPlace.pageContentBlocking.glyph != "plain.private")
        #expect(HelpPlace.pageComments.glyph != HelpPlace.messages.glyph)
        #expect(HelpPlace.messages.glyph == "bubble.left.and.bubble.right")
    }

    @Test func everythingOpensWhenEverythingApplies() {
        for place in HelpPlace.allCases {
            #expect(place.availability(in: Self.everything) == .available, "\(place.id)")
        }
    }

    @Test func settingsNeedNothingButTheirOwnRule() {
        let none = HelpPlaceContext()
        for place in HelpPlace.allCases where place.area == .settings {
            #expect(place.availability(in: none) == .available, "\(place.id)")
        }
        var phone = Self.everything
        phone.tabLayoutApplies = false
        #expect(HelpPlace.settingsTabLayout.availability(in: phone) == .notHere)
        phone.appIconChangeable = false
        #expect(HelpPlace.settingsAppIcon.availability(in: phone) == .notHere)
        #expect(HelpPlace.settingsSearchEngine.availability(in: phone) == .available)
    }

    @Test func pagePlacesNeedAPage() {
        let start = HelpPlaceContext(signedIn: true)
        for place in HelpPlace.allCases where [.pageSheet, .siteSettings, .pageAppearance].contains(place.area) {
            #expect(place.availability(in: start) == .needsPage, "\(place.id)")
            #expect(place.availability(in: start).line == "Open a page first.")
        }
    }

    /// The sheet's items follow docs/state-rules.md §4: one that does not show on this page says
    /// so; More itself opens on any page.
    @Test func pageSheetItemsFollowTheSheet() {
        var page = Self.everything
        page.pageSheetItems = [.pageFind, .pageShare]
        #expect(HelpPlace.pageMenu.availability(in: page) == .available)
        #expect(HelpPlace.pageFind.availability(in: page) == .available)
        #expect(HelpPlace.pageReader.availability(in: page) == .notOnThisPage)
        #expect(HelpPlace.pageReader.availability(in: page).line == "Not on this page.")
        page.pageSheetItems = []
        #expect(HelpPlace.pageMenu.availability(in: page) == .available)
        #expect(HelpPlace.pageShare.availability(in: page) == .notOnThisPage)
    }

    /// Site Settings and the page's appearance need a regular web page (not an error page, a PDF
    /// or the reader).
    @Test func siteSettingsNeedARegularPage() {
        var error = Self.everything
        error.regularPage = false
        for place in HelpPlace.allCases where place.area == .siteSettings || place.area == .pageAppearance {
            #expect(place.availability(in: error) == .notOnThisPage, "\(place.id)")
        }
        // The sheet's own items keep their own rule there.
        #expect(HelpPlace.pageShare.availability(in: error) == .available)
    }

    @Test func tabsOpenWhileTheSwitcherHasACard() {
        for place in HelpPlace.allCases where place.area == .tabs {
            #expect(place.availability(in: HelpPlaceContext()) == .available, "\(place.id)")
        }
        // No tab of the user's: the switcher and its Private side wait for a page, Archived Tabs
        // and the tabs menu still open.
        let none = HelpPlaceContext(switcherOpens: false)
        #expect(HelpPlace.tabsSwitcher.availability(in: none) == .needsPage)
        #expect(HelpPlace.tabsPrivate.availability(in: none) == .needsPage)
        #expect(HelpPlace.tabsArchived.availability(in: none) == .available)
        #expect(HelpPlace.tabsMenu.availability(in: none) == .available)
    }

    @Test func downloadsOnlyWhileListed() {
        var context = Self.everything
        context.downloadsListed = false
        #expect(HelpPlace.downloads.availability(in: context) == .notHere)
        #expect(HelpPlace.history.availability(in: context) == .available)
        #expect(HelpPlace.readingList.availability(in: HelpPlaceContext()) == .available)
        #expect(HelpPlace.favorites.availability(in: HelpPlaceContext()) == .available)
    }

    @Test func messagesAndThePassportNeedSignIn() {
        var signedOut = Self.everything
        signedOut.signedIn = false
        for place in HelpPlace.allCases where place.area == .messages {
            #expect(place.availability(in: signedOut) == .needsSignIn, "\(place.id)")
            #expect(place.availability(in: signedOut).line == "Sign in to Messages first.")
        }
    }

    @Test func onlyAvailableHasNoLine() {
        #expect(HelpPlaceAvailability.available.line == nil)
        for state in [HelpPlaceAvailability.needsPage, .notOnThisPage, .needsSignIn, .notHere] {
            #expect(state.line != nil)
        }
    }

    @Test func whereLinesNameTheContainer() {
        #expect(HelpPlace.settingsAutofill.whereLine == "Settings")
        #expect(HelpPlace.pageMenu.whereLine == nil)
        #expect(HelpPlace.pageReader.whereLine == "More")
        #expect(HelpPlace.pageZoom.whereLine == "Site Settings")
        #expect(HelpPlace.tabsSwitcher.whereLine == nil)
        #expect(HelpPlace.tabsArchived.whereLine == "Tabs")
        #expect(HelpPlace.messages.whereLine == nil)
        #expect(HelpPlace.passportSignOut.whereLine == "Passport")
    }
}

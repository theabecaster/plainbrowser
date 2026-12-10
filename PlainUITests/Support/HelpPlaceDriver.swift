import XCTest

/// Plain Team's places (docs/research/team-friend-design.md §6.2): every id opens with its mark.
/// Each id is one launch of the app with `-PlainHelpPlace <id>`: launch settles, the page of
/// `-PlainOpen` loads, Messages opens (the made-up data, `-PlainMessagesDesign`; a signed-in
/// Passport, `-PlainPassport installed`), and the place opens through Messages' own
/// `helpPlaces`, as a card's Open does. The app leaves a probe where it marked
/// (`helpPlace.mark`: value the place's id, label the target's identifier).
@MainActor
struct HelpPlaceDriver {
    let server: TestServer
    let test: XCTestCase

    /// The page a place needs, and the app's stand-ins for what the simulator can't do.
    private func setup(for id: String) -> (pages: [String], extra: [String]) {
        switch id {
        case "page.reader", "page.listen", "page.find", "page.share", "page.favorite", "page.readLater", "page.send",
             "page.menu", "page.siteSettings", "page.contentBlocking", "page.cookieBanners", "page.zoom", "page.popups",
             "page.desktopSite", "page.permissions", "page.appearance":
            return (["/article"], [])
        case "page.summarize": return (["/article"], ["-PlainTestSummaries"])
        case "page.translate": return (["/french"], ["-PlainTestTranslator", "-PlainTranslateHintShown", "YES"])
        case "page.comments":
            return (["/long"], ["-PlainTestComments", "loaded", "-PlainTestCommentsHost", "nytimes.com"])
        case "tabs.switcher", "tabs.private": return (["/a", "/b"], [])
        // A tab closed first: Reopen Closed Tab is in the menu, marked.
        case "tabs.menu": return (["/a", "/b"], ["-PlainHelpPlaceClosesTab"])
        case "downloads": return (["/dl/attachment.txt", "/a"], [])
        default: return ([], [])
        }
    }

    /// Launches the app on `id` and returns it with the mark's probe found (nil: none came).
    func open(_ id: String, timeout: TimeInterval = 30) -> (XCUIApplication, XCUIElement?) {
        let app = XCUIApplication.introSeen()
        let (pages, extra) = setup(for: id)
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainPassport", "installed", "-PlainHelpPlace", id] + extra
        if !pages.isEmpty { app.launchArguments += ["-PlainOpen", pages.map { "http://" + server.address($0) }.joined(separator: ",")] }
        app.launch()
        let probes = app.descendants(matching: .any).matching(identifier: "helpPlace.mark")
        var found: XCUIElement?
        waitUntil(timeout: timeout) {
            found = (0..<probes.count).lazy.map { probes.element(boundBy: $0) }.first { ($0.value as? String) == id }
            return found != nil
        }
        return (app, found)
    }

    /// What each id must mark, written here apart from the app's routes so a wrong route or a
    /// fallback (the control pulsing in place of its item) fails: the element's identifier (a
    /// trailing dot: any identifier that starts with it), the place's own id for a SwiftUI row,
    /// or "screen" for a place with nothing in it to mark. Several: the first is the item, the
    /// rest the fallbacks the test data can honestly need (a page with no pop-up, no permission).
    static func expectedTargets(for id: String) -> [String] {
        switch id {
        case "page.reader": ["menu.reader"]
        case "page.translate": ["menu.translate"]
        case "page.summarize": ["menu.summarize"]
        case "page.find": ["menu.find"]
        case "page.share": ["menu.share"]
        case "page.favorite": ["menu.favorite"]
        case "page.readLater": ["menu.readLater"]
        case "page.send": ["menu.sendInPlain"]
        case "page.comments": ["menu.siteComments"]
        case "page.listen": ["menu.listen", "menu.listenControls"]
        case "page.siteSettings": ["menu.siteSettings"]
        case "page.contentBlocking": ["menu.blocking"]
        case "page.cookieBanners": ["menu.cookieBanners", "menu.siteSettings"]
        case "page.zoom": ["menu.zoomReset", "menu.siteSettings"]
        case "page.popups": ["menu.popups", "menu.siteSettings"]
        case "page.desktopSite": ["menu.desktopSite"]
        case "page.permissions": ["menu.permission.", "menu.siteSettings"]
        case "page.appearance": ["pageAppearance.", "menu.pageAppearance"]
        case "tabs.private": ["galleryPrivate"]
        case "tabs.menu": ["menu.reopenClosedTab"]
        case "messages.new", "messages.addFriends": [id]
        case "page.menu", "tabs.switcher", "tabs.archived", "history", "readingList", "favorites", "downloads", "messages", "passport":
            ["screen"]
        default: [id] // Settings' and the Passport's rows: the row's own place id.
        }
    }

    /// The accessibility identifier of the SwiftUI row a Settings or Passport id marks (the mark's
    /// probe names the place, not the row): the row must be on screen too.
    static func rowIdentifier(for id: String) -> String? {
        switch id {
        case "settings.appIcon": "settingsAppIcon"
        case "settings.autofill": "settings.autoFill"
        case "settings.clearHistory": "settings.clear"
        case "passport.readReceipts": "passportEntry.messages.readReceipts"
        case "passport.notifications": "passportEntry.messages.notifications"
        case "passport.signOut": "passportSignOut"
        case "passport.deleteAccount": "passportDelete"
        default: id.hasPrefix("settings.") ? id : nil
        }
    }

    /// Opens `id` and checks it marked what it should (`expectedTargets`); where the mark is on
    /// an element with an identifier (a sheet's tile, a menu's item, a header button), that
    /// element is on screen and can take a tap.
    func expectMarked(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let (app, probe) = open(id)
        defer { app.terminate() }
        guard let probe else {
            test.attachEveryScreen("\(id)-no-mark")
            let outcome = app.descendants(matching: .any)["helpPlace.outcome"].firstMatch
            let said = outcome.exists ? (outcome.value as? String ?? "?") : "none"
            return XCTFail("\(id): no mark (outcome: \(said))", file: file, line: line)
        }
        let target = probe.label
        let expected = Self.expectedTargets(for: id)
        let matches = expected.contains { $0.hasSuffix(".") ? target.hasPrefix($0) : target == $0 }
        XCTAssertTrue(matches, "\(id): marked \(target), expected \(expected.joined(separator: " or "))", file: file, line: line)
        let shown: String? = if target.hasPrefix("menu.") || target.hasPrefix("messages.") || target.hasPrefix("gallery") || target.hasPrefix("pageAppearance.") {
            target
        } else {
            Self.rowIdentifier(for: id)
        }
        if let shown {
            // On screen: at least half its frame lies in the window. Not `isHittable`: it read
            // false for every marked target of a phone run (menu items, sheet rows, header
            // buttons) right as the mark played, while the screenshots show each one in view.
            let element = app.descendants(matching: .any)[shown].firstMatch
            let window = app.windows.firstMatch.frame
            let onScreen = element.exists && !element.frame.isEmpty && window.intersection(element.frame).height >= element.frame.height / 2
            XCTAssertTrue(onScreen, "\(id): \(shown) is on screen", file: file, line: line)
        }
        test.attachEveryScreen(id)
    }

    /// A place that does not apply on this screen opens nothing (its card says why).
    func expectNotOpened(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let (app, probe) = open(id, timeout: 8)
        defer { app.terminate() }
        XCTAssertNil(probe, "\(id) opened where it does not apply", file: file, line: line)
        // It ended as unavailable, not by a crash, a hang or a missing route.
        let outcome = app.descendants(matching: .any)["helpPlace.outcome"].firstMatch
        XCTAssertEqual(outcome.exists ? outcome.value as? String : nil, "unavailable", "\(id): how the Open ended", file: file, line: line)
    }
}

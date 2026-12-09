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
        case "tabs.switcher", "tabs.private", "tabs.menu": return (["/a", "/b"], [])
        case "downloads": return (["/dl/attachment.txt", "/a"], [])
        default: return ([], [])
        }
    }

    /// Launches the app on `id` and returns it with the mark's probe found (nil: none came).
    func open(_ id: String, timeout: TimeInterval = 30) -> (XCUIApplication, XCUIElement?) {
        let app = XCUIApplication.introSeen()
        let (pages, extra) = setup(for: id)
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainPassport", "installed", "-PlainHelpPlace", id] + extra
        if !pages.isEmpty { app.launchArguments += ["-PlainOpen", pages.map { server.address($0) }.joined(separator: ",")] }
        app.launch()
        let probes = app.descendants(matching: .any).matching(identifier: "helpPlace.mark")
        var found: XCUIElement?
        waitUntil(timeout: timeout) {
            found = (0..<probes.count).lazy.map { probes.element(boundBy: $0) }.first { ($0.value as? String) == id }
            return found != nil
        }
        return (app, found)
    }

    /// Opens `id` and checks it was marked; where the mark is on an element with an identifier
    /// (a sheet's tile, a menu's item, a header button), that element is on screen.
    func expectMarked(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let (app, probe) = open(id)
        defer { app.terminate() }
        guard let probe else {
            test.attachEveryScreen("\(id)-no-mark")
            return XCTFail("\(id): no mark", file: file, line: line)
        }
        let target = probe.label
        if target.hasPrefix("menu.") || target.hasPrefix("messages.") || target.hasPrefix("gallery") || target.hasPrefix("pageAppearance.") {
            XCTAssertTrue(app.descendants(matching: .any)[target].firstMatch.exists, "\(id): \(target) is on screen", file: file, line: line)
        }
        test.attachEveryScreen(id)
    }

    /// A place that does not apply on this screen opens nothing (its card says why).
    func expectNotOpened(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let (app, probe) = open(id, timeout: 8)
        defer { app.terminate() }
        XCTAssertNil(probe, "\(id) opened where it does not apply", file: file, line: line)
    }

    static let settings = [
        "settings.searchEngine", "settings.archiveTabs", "settings.appearance", "settings.pageAppearance",
        "settings.appIcon", "settings.import", "settings.autofill", "settings.privacyReport", "settings.clearHistory",
        "settings.about",
    ]
    static let pageSheet = [
        "page.menu", "page.reader", "page.translate", "page.summarize", "page.find", "page.share", "page.favorite",
        "page.readLater", "page.send", "page.comments", "page.listen",
    ]
    static let siteSettings = [
        "page.siteSettings", "page.contentBlocking", "page.cookieBanners", "page.zoom", "page.popups", "page.desktopSite",
        "page.permissions", "page.appearance",
    ]
    static let tabsAndLists = ["tabs.switcher", "tabs.private", "tabs.archived", "tabs.menu", "history", "readingList", "favorites", "downloads"]
    static let messages = [
        "messages", "messages.new", "messages.addFriends", "passport", "passport.readReceipts", "passport.notifications",
        "passport.signOut", "passport.deleteAccount",
    ]
}

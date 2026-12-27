import XCTest

/// Plain Team's places (docs/research/team-friend-design.md §6.2): every id opens with its mark.
/// Each id is one launch of the app with `-PlainHelpPlace <id>`: launch settles, the page of
/// `-PlainOpen` loads, Messages opens (the made-up data, `-PlainMessagesDesign`; a signed-in
/// Passport, `-PlainPassport installed`), and the place opens through Messages' own
/// `helpPlaces`, as a card's Open does. The app leaves a probe where it marked
/// (`helpPlace.mark`: value the place's id, then after `#` the mark's look and whether it came to
/// rest; label "target:" and the target's identifier).
@MainActor
struct HelpPlaceDriver {
    let server: TestServer
    let test: XCTestCase
    /// The Wide plan: Messages is the side pane, and a place on the page leaves it there,
    /// narrowed (never full width, never closed).
    var wide = false
    /// The app's stand-in for Reduce Motion (`-PlainReduceMotion`): every mark is the tint alone.
    var reduceMotion = false

    /// The place a mark's probe names (its value up to `#`).
    /// The element with exactly this accessibility identifier. Not `[identifier]`, which also
    /// matches labels: the mark's probe carries its target's name in its label.
    static func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@", identifier)).firstMatch
    }

    static func probedPlace(_ probe: XCUIElement) -> String? {
        (probe.value as? String)?.split(separator: "#").first.map(String.init)
    }

    /// The mark's state after `#`: its look ("tint+scale", "tint", "accent", "screen"), with
    /// "rested:" once it played out and came back.
    static func probedState(_ probe: XCUIElement) -> String {
        guard let value = probe.value as? String, let hash = value.firstIndex(of: "#") else { return "" }
        return String(value[value.index(after: hash)...])
    }

    /// A case of a place with its own state first: `page.popups+held` (the page's own pop-up
    /// held, so Site Settings lists Pop-ups), `page.permissions+asked` (the site was answered for
    /// the camera), `page.appearance+pill` (Dark picked for the site, so the pill shows its control).
    /// The part before `+` is the place's id.
    static func placeID(_ id: String) -> String { String(id.split(separator: "+")[0]) }

    /// The page a place needs, and the app's stand-ins for what the simulator can't do.
    private func setup(for id: String) -> (pages: [String], extra: [String]) {
        switch id {
        case "page.popups+held": return (["/popper"], ["-PlainHelpPlaceWaitsForPopup"])
        case "page.permissions+asked":
            return (["/a"], ["-PlainSystemAccess", "camera=allowed", "-PlainSeedSitePermissions", "http://localhost:\(server.port)", "camera=true"])
        case "page.appearance+pill": return (["/article"], ["-PlainHelpPlaceDarkPage"])
        case "page.reader", "page.listen", "page.find", "page.share", "page.favorite", "page.readLater", "page.send",
             "page.menu", "page.siteSettings", "page.contentBlocking", "page.cookieBanners", "page.zoom", "page.popups",
             "page.desktopSite", "page.permissions", "page.appearance":
            return (["/article"], [])
        case "page.summarize": return (["/article"], ["-PlainTestSummaries"])
        case "page.translate": return (["/french"], ["-PlainTestTranslator", "-PlainTranslateHintShown", "YES"])
        case "page.comments":
            return (["/long"], ["-PlainTestComments", "loaded", "-PlainTestCommentsHost", "nytimes.com"])
        case "tabs.switcher", "tabs.private": return (["/a", "/b"], [])
        // A private tab, then a lone empty regular tab on screen: the switcher fades in.
        case "tabs.private+fade": return ([], ["-PlainOpenPrivate", "http://" + server.address("/a"), "-PlainHelpPlaceRegularFallback"])
        // A tab closed first: Reopen Closed Tab is in the menu, marked.
        case "tabs.menu": return (["/a", "/b"], ["-PlainHelpPlaceClosesTab"])
        // The only tab closed first: the start screen, with nothing for the switcher to show.
        case "tabs.menu+alone": return (["/a"], ["-PlainHelpPlaceClosesTab"])
        case "downloads": return (["/dl/attachment.txt", "/a"], [])
        default: return ([], [])
        }
    }

    /// Launches the app on `id` and returns it with the mark's probe found (nil: none came).
    /// - Parameter hold: seconds a target in view waits unmarked, its probe "ready", before its
    ///   pulse (`-PlainHelpPlaceHold`); 0 plays at once.
    /// `timeout` bounds the whole launch: the app's hook waits up to 30 s for the page, 20 s for
    /// the place to apply and 10 s for Messages to settle before it opens the place.
    /// - Parameter fullWidth: on a wide screen, Messages takes the whole width first; false
    ///   leaves it beside the page (or the start screen, its search still open with no page).
    func open(_ id: String, timeout: TimeInterval = 75, speed: Double? = nil, hold: Double = 0, fullWidth: Bool = true) -> (XCUIApplication, XCUIElement?) {
        let app = XCUIApplication.introSeen()
        let (pages, extra) = setup(for: id)
        let place = Self.placeID(id)
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainPassport", "installed", "-PlainHelpPlace", place] + extra
        // Wide: Messages starts at the whole width, so the checks below see the page places
        // narrow it and every other place keep it (the app ends "not full width" if it could not).
        if wide, fullWidth { app.launchArguments.append("-PlainHelpPlaceFullWidth") }
        if reduceMotion { app.launchArguments.append("-PlainReduceMotion") }
        // Slowed: the mark lasts long enough to be seen in a screenshot.
        if let speed { app.launchArguments += ["-PlainAnimationSpeed", String(speed)] }
        if hold > 0 { app.launchArguments += ["-PlainHelpPlaceHold", String(hold)] }
        if !pages.isEmpty { app.launchArguments += ["-PlainOpen", pages.map { "http://" + server.address($0) }.joined(separator: ",")] }
        app.launch()
        let probes = app.descendants(matching: .any).matching(identifier: "helpPlace.mark")
        var found: XCUIElement?
        waitUntil(timeout: timeout) {
            found = (0..<probes.count).lazy.map { probes.element(boundBy: $0) }.first { Self.probedPlace($0) == place }
            return found != nil
        }
        return (app, found)
    }

    /// What each id must mark, written here apart from the app's routes so a wrong route or a
    /// fallback (the control pulsing in place of its item) fails: the element's identifier (a
    /// trailing dot: any identifier that starts with it), the place's own id for a SwiftUI row,
    /// or "screen" for a place with nothing in it to mark. One per case: where the item is not on
    /// this page (no pop-up tried, no permission asked, nothing applied to the page's colors), the
    /// Site Settings row itself, and the case with that state (`page.popups+held` and so on) marks
    /// the item.
    static func expectedTargets(for id: String) -> [String] {
        switch id {
        case "page.popups+held": ["menu.popups"]
        case "page.permissions+asked": ["menu.permission.camera"]
        case "page.appearance+pill": ["pageAppearance."]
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
        case "page.cookieBanners": ["menu.cookieBanners"]
        case "page.zoom": ["menu.zoomReset"]
        case "page.popups": ["menu.siteSettings"]
        case "page.desktopSite": ["menu.desktopSite"]
        case "page.permissions": ["menu.siteSettings"]
        case "page.appearance": ["menu.pageAppearance"]
        case "tabs.private", "tabs.private+fade": ["galleryPrivate"]
        // The closed Duo: the switcher's More, as the bar there is the system's.
        case "tabs.menu": isDuoDevice ? ["menu.reopenClosedTab", "gallery.reopenClosedTab"] : ["menu.reopenClosedTab"]
        case "tabs.menu+alone": isDuoDevice ? ["menu.reopenClosedTab", "start.reopenClosedTab"] : ["menu.reopenClosedTab"]
        case "messages.new", "messages.addFriends": [id]
        case "page.menu", "tabs.switcher", "tabs.archived", "history", "readingList", "favorites", "downloads", "messages", "passport":
            ["screen"]
        default: [id] // Settings' and the Passport's rows: the row's own place id.
        }
    }

    /// What shows for a place with nothing in it to mark: an element's identifier, or a sheet's
    /// title (`title:`).
    static func screen(for id: String) -> String? {
        switch id {
        case "page.menu": "pageSheet"
        case "tabs.switcher": "galleryDone"
        case "tabs.archived": "title:Archived Tabs"
        case "history": "title:History"
        case "readingList": "title:Reading List"
        case "favorites": "title:Favorites"
        case "downloads": "title:Downloads"
        case "messages": "messages.list"
        case "passport": "passportSheet"
        default: nil
        }
    }

    /// A place on the page or its bars: on a wide screen Messages stays beside it, narrowed.
    static func isOnThePage(_ id: String) -> Bool {
        id.hasPrefix("page.") || (id.hasPrefix("tabs.") && id != "tabs.archived")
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
    /// - Parameter then: more checks on the app once the mark has played.
    func expectMarked(_ id: String, fullWidth: Bool = true, then: ((XCUIApplication) -> Void)? = nil, file: StaticString = #filePath, line: UInt = #line) {
        let (app, probe) = open(id, fullWidth: fullWidth)
        defer { app.terminate() }
        defer { if probe != nil { then?(app) } }
        let outcome = app.descendants(matching: .any)["helpPlace.outcome"].firstMatch
        guard let probe else {
            test.attachEveryScreen("\(id)-no-mark")
            var said = outcome.exists ? (outcome.value as? String ?? "?") : "none"
            // The app's reason, where it gave one.
            let detail = Self.element("helpPlace.outcomeDetail", in: app)
            if detail.exists, let why = detail.value as? String, why != "-" { said += ", \(why)" }
            return XCTFail("\(id): no mark (outcome: \(said))", file: file, line: line)
        }
        // How the Open ended, and on a wide screen where Messages is (the outcome's label).
        XCTAssertTrue(outcome.waitFor(timeout: 10), "\(id): the Open ended", file: file, line: line)
        let ended = outcome.value as? String
        XCTAssertTrue(ended == "marked" || ended == "shown", "\(id): ended \(ended ?? "nil")", file: file, line: line)
        if wide {
            let pane = outcome.label
            if !fullWidth {
                XCTAssertEqual(pane, "messages", "\(id): Messages stayed beside", file: file, line: line)
                // The search was up at the Open (no page: the launch's search) and the place
                // closed it (the outcome's detail: the hook's steps, then " | search up" while it is).
                let detail = Self.element("helpPlace.outcomeDetail", in: app).value as? String ?? ""
                XCTAssertTrue(detail.contains("open over search"), "\(id): the search was up at the Open (\(detail))", file: file, line: line)
                XCTAssertFalse(detail.hasSuffix("search up"), "\(id): the place closed the search (\(detail))", file: file, line: line)
            } else if Self.isOnThePage(Self.placeID(id)) {
                XCTAssertEqual(pane, "messages", "\(id): Messages narrowed from the whole width to beside the page", file: file, line: line)
            } else {
                XCTAssertEqual(pane, "messages-full", "\(id): Messages kept the whole width", file: file, line: line)
            }
        }
        // The mark played and came back to rest: its tint gone and its growth undone. Under
        // Reduce Motion it is the tint alone, never a growth.
        let rests = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in Self.probedState(probe).hasPrefix("rested:") }, object: nil)
        let rested = XCTWaiter().wait(for: [rests], timeout: 10) == .completed
        let state = Self.probedState(probe)
        XCTAssertTrue(rested, "\(id): the mark came back to rest (\(state))", file: file, line: line)
        let look = state.replacingOccurrences(of: "rested:", with: "")
        XCTAssertTrue(["tint+scale", "tint", "accent", "screen"].contains(look), "\(id): the mark's look \(look)", file: file, line: line)
        if reduceMotion { XCTAssertFalse(look.contains("scale"), "\(id): Reduce Motion marks with the tint alone", file: file, line: line) }
        // The probe's label is "target:" and the identifier (never the bare identifier: a lookup
        // by identifier would match the probe's label too).
        let target = probe.label.hasPrefix("target:") ? String(probe.label.dropFirst(7)) : probe.label
        let expected = Self.expectedTargets(for: id)
        let matches = expected.contains { $0.hasSuffix(".") ? target.hasPrefix($0) : target == $0 }
        XCTAssertTrue(matches, "\(id): marked \(target), expected \(expected.joined(separator: " or "))", file: file, line: line)
        let shown: String? = if target.hasPrefix("menu.") || target.hasPrefix("messages.") || target.hasPrefix("gallery") || target.hasPrefix("pageAppearance.") {
            target
        } else {
            Self.rowIdentifier(for: id)
        }
        if target == "screen", let screen = Self.screen(for: Self.placeID(id)) {
            let element = screen.hasPrefix("title:")
                ? app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", String(screen.dropFirst(6)))).firstMatch
                : Self.element(screen, in: app)
            XCTAssertTrue(element.waitFor(timeout: 5), "\(id): \(screen) shows", file: file, line: line)
        }
        if let shown {
            // On screen: at least half its frame, across and down, lies in the window. Not
            // `isHittable` alone: it read false for every marked target of a phone run (menu
            // items, sheet rows, header buttons) right as the mark played, while the screenshots
            // show each one in view; it is asked below, after the mark.
            let element = Self.element(shown, in: app)
            let window = app.windows.firstMatch.frame
            let inside = window.intersection(element.frame)
            let onScreen = element.exists && !element.frame.isEmpty && inside.height >= element.frame.height / 2
                && inside.width >= element.frame.width / 2
            XCTAssertTrue(onScreen, "\(id): \(shown) is on screen", file: file, line: line)
            // And nothing covers it: once the mark has played out (its pulse is 0.5 s), a tap
            // there reaches it.
            let reachable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: element)
            let reached = XCTWaiter().wait(for: [reachable], timeout: 5) == .completed
            XCTAssertTrue(reached, "\(id): \(shown) takes a tap (nothing covers it)", file: file, line: line)
        }
        test.attachEveryScreen(id)
    }

    /// How long the target is held unmarked, and the longest its slowed pulse takes, in seconds.
    static let markHold = 4.0
    static let markPulse = 6.0

    /// The mark is drawn, not only played, and leaves nothing behind. The target is held in view
    /// unmarked first (`-PlainHelpPlaceHold`): that is the baseline. Slowed to a tenth (a 5 s
    /// pulse), the pulse is sampled until it rests: its tint shows (the mean color moves off the baseline), and
    /// it grows where its probe says it scales (the span of its ink widens) and never where it
    /// does not (Reduce Motion, a full-width row). At rest it looks as it did before, and a tap
    /// on it still does what it does (the screen moves on). One per way a mark is drawn (UIKit's
    /// pulse, a SwiftUI row, a SwiftUI footer): every place goes through one of them.
    /// - Parameter grows: whether this target must grow, known here apart from the app (a narrow
    ///   control grows; a full-width row and anything under Reduce Motion keep the tint alone).
    func expectVisiblyMarked(_ id: String, element identifier: String, grows: Bool, file: StaticString = #filePath, line: UInt = #line) {
        // A tenth, not a quarter: on a loaded test Mac a sample (the probe, then a screenshot)
        // took 0.4 to 0.7 s and one query 3.2 s, so the quarter's 2 s pulse got 2, 4 or no
        // samples and its tint went unseen (build/flaky.log, 2026-12-10).
        let (app, probe) = open(id, timeout: 60, speed: 0.1, hold: Self.markHold)
        defer { app.terminate() }
        guard let probe else {
            // The app's steps, as `expectMarked` reports them.
            let detail = Self.element("helpPlace.outcomeDetail", in: app)
            let why = detail.exists ? (detail.value as? String ?? "-") : "none"
            return XCTFail("\(id): no mark (\(why))", file: file, line: line)
        }
        let element = Self.element(identifier, in: app)
        XCTAssertTrue(element.waitFor(timeout: 5), "\(id): \(identifier) shows", file: file, line: line)
        XCTAssertEqual(Self.probedState(probe), "ready", "\(id): held unmarked for the baseline", file: file, line: line)
        // A margin around it: a growth reaches past its rest frame.
        let region = element.frame.insetBy(dx: -12, dy: -6)
        let window = app.windows.firstMatch
        // Asked once: each ask is a query, and a sample should cost one screenshot.
        let windowFrame = window.frame
        let baseline = Self.look(of: region, in: window, frame: windowFrame)
        var colorChange = 0.0, widest = 0.0, narrowest = Double.infinity
        var look = ""
        // How densely the pulse was seen: its samples and the longest gap between two.
        var samples = 0, lastSample: Date?, widestGap = 0.0
        // Screenshots alone through the hold and the whole pulse, no query between them: a query
        // waits for the app's animations to end, so one asked as the pulse began came back after
        // it, and the only sample was of the last of the fade.
        let played = Date().addingTimeInterval(Self.markHold + Self.markPulse)
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline {
            if Date() >= played {
                let state = Self.probedState(probe)
                if state.hasPrefix("rested:") || state.hasPrefix("unrested:") { look = state; break }
                guard state != "ready" else { continue }
            }
            let now = Self.look(of: region, in: window, frame: windowFrame)
            samples += 1
            if let lastSample { widestGap = max(widestGap, Date().timeIntervalSince(lastSample)) }
            lastSample = Date()
            colorChange = max(colorChange, zip(now.color, baseline.color).map { abs($0 - $1) }.max() ?? 0)
            if baseline.inkSpan > 0, now.inkSpan > 0 {
                widest = max(widest, now.inkSpan / baseline.inkSpan)
                narrowest = min(narrowest, now.inkSpan / baseline.inkSpan)
            }
        }
        XCTAssertTrue(look.hasPrefix("rested:"), "\(id): the mark came back to rest (\(look))", file: file, line: line)
        let seen = String(format: "%d samples, widest gap %.1f s", samples, widestGap)
        XCTAssertGreaterThan(colorChange, 0.01, "\(id): the tint showed on \(identifier) (\(seen))", file: file, line: line)
        XCTAssertGreaterThan(baseline.inkSpan, 0, "\(id): \(identifier) has ink to measure", file: file, line: line)
        XCTAssertEqual(look.contains("scale"), grows, "\(id): the mark's look \(look)", file: file, line: line)
        // A width is a count of dots: the tint can take the soft dot at a letter's edge over the ink's
        // limit, one dot more on a small tile (122 to 123 on the closed Duo). The pulse adds several.
        let still = max(0.005, 1.5 / baseline.inkSpan)
        if grows {
            XCTAssertGreaterThan(widest, 1.01, "\(id): the growth showed (widest \(widest)x)", file: file, line: line)
        } else {
            XCTAssertLessThan(widest, 1 + still, "\(id): no growth with the tint alone (widest \(widest)x)", file: file, line: line)
        }
        XCTAssertGreaterThan(narrowest, 1 - still, "\(id): never smaller than at rest", file: file, line: line)
        // Back as it was.
        let after = Self.look(of: region, in: window, frame: windowFrame)
        let left = zip(after.color, baseline.color).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(left, 0.004, "\(id): at rest it looks as before (\(baseline.color) then \(after.color))", file: file, line: line)
        XCTAssertEqual(after.inkSpan, baseline.inkSpan, accuracy: 2, "\(id): at rest its size is as before", file: file, line: line)
        test.attachEveryScreen("\(id)-drawn")
        // Still itself: a tap reaches it and the screen moves on (a pushed screen, a confirmation,
        // the sheet closing for Reader). Nothing is confirmed after it.
        XCTAssertTrue(element.isHittable, "\(id): \(identifier) takes a tap", file: file, line: line)
        element.tap()
        let movedOn = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == false"), object: element)
        XCTAssertEqual(XCTWaiter().wait(for: [movedOn], timeout: 5), .completed, "\(id): the tap on \(identifier) did what it does", file: file, line: line)
    }

    /// How `region` (window points) looks: its mean red, green and blue (0 to 1), and the width,
    /// in pixels, from its leftmost to its rightmost dark pixel (its ink: text and glyphs, which
    /// the tint does not darken) along its middle half.
    static func look(of region: CGRect, in window: XCUIElement, frame: CGRect) -> (color: [Double], inkSpan: Double) {
        let shot = window.screenshot().image
        guard let cg = shot.cgImage else { return ([0, 0, 0], 0) }
        let scale = Double(cg.width) / frame.width
        let crop = CGRect(
            x: (region.minX - frame.minX) * scale, y: (region.minY - frame.minY) * scale,
            width: region.width * scale, height: region.height * scale
        ).integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !crop.isEmpty, let part = cg.cropping(to: crop) else { return ([0, 0, 0], 0) }
        let width = part.width, height = part.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return ([0, 0, 0], 0) }
        context.draw(part, in: CGRect(x: 0, y: 0, width: width, height: height))
        var sums = [0.0, 0.0, 0.0]
        var left = width, right = -1
        for y in 0..<height {
            let middle = y >= height / 4 && y < height * 3 / 4
            for x in 0..<width {
                let i = (y * width + x) * 4
                let r = Double(pixels[i]), g = Double(pixels[i + 1]), b = Double(pixels[i + 2])
                sums[0] += r; sums[1] += g; sums[2] += b
                if middle, (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255 < 0.45 {
                    left = min(left, x)
                    right = max(right, x)
                }
            }
        }
        let count = Double(width * height) * 255
        return (sums.map { $0 / count }, right >= left ? Double(right - left + 1) : 0)
    }

    /// A place that does not apply on this screen opens nothing (its card says why).
    func expectNotOpened(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        // The app waits up to 8 s for the place to apply before it opens it anyway.
        let (app, probe) = open(id, timeout: 20)
        defer { app.terminate() }
        XCTAssertNil(probe, "\(id) opened where it does not apply", file: file, line: line)
        // It ended as unavailable, not by a crash, a hang or a missing route.
        let outcome = app.descendants(matching: .any)["helpPlace.outcome"].firstMatch
        XCTAssertTrue(outcome.waitFor(timeout: 10), "\(id): the Open ended", file: file, line: line)
        XCTAssertEqual(outcome.value as? String, "unavailable", "\(id): how the Open ended", file: file, line: line)
    }
}

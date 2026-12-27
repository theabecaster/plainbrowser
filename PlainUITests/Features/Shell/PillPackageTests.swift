import XCTest

/// The pill's package glyph (packages-from-page, owner 2026-12-19): on a carrier's tracking page
/// with a code in its address, beside Site Comments; a tap opens Add Package with the code and its
/// carrier filled in and the name focused; saved, the glyph fills. A page that is no carrier's
/// tracking page shows none. The carriers are local stand-ins (`-PlainPackagePagesTestSite`): no
/// live carrier site.
@MainActor
final class PillPackageTests: XCTestCase {
    private var server: TestServer!

    override func setUp() async throws {
        continueAfterFailure = false
        server = try startTestServer()
    }

    func testACarrierPageAddsItsPackageAndTheGlyphFills() throws {
        let app = launch()
        app.go(to: server.address("/carrier/www.ups.com/track?loc=en_US&tracknum=1Z999AA10123456784"), heading: "Carrier Tracking")
        let glyph = app.buttons["pill.package"].firstMatch
        XCTAssertTrue(glyph.waitFor(timeout: 10), "a carrier's tracking page has the package glyph")
        XCTAssertEqual(glyph.label, L("Add Package"))
        XCTAssertEqual(glyph.value as? String, "UPS")
        // Right after Site Comments, toward the host, in one row and one size.
        let comments = app.buttons["pill.comments"].firstMatch
        XCTAssertTrue(comments.waitFor(timeout: 5), "Site Comments shows (its test fixtures)")
        XCTAssertEqual(glyph.frame.midY, comments.frame.midY, accuracy: 1, "one row with Site Comments")
        XCTAssertEqual(glyph.frame.size.width, comments.frame.size.width, accuracy: 0.5, "sized as Site Comments")
        XCTAssertEqual(glyph.frame.minX, comments.frame.maxX, accuracy: 1, "right after Site Comments")
        glyph.tap()
        XCTAssertTrue(app.otherElements["packagesSheet"].waitFor(timeout: 5), "Packages opens")
        let code = app.textFields["packages.add.code"]
        XCTAssertTrue(code.waitFor(timeout: 5), "at Add Package")
        XCTAssertEqual(code.value as? String, "1Z999AA10123456784", "the page's code filled in")
        let carrier = app.descendants(matching: .any).matching(identifier: "packages.add.carrier").firstMatch
        XCTAssertTrue(carrier.waitFor(timeout: 5))
        XCTAssertTrue(carrier.label.contains("UPS"), carrier.label)
        let name = app.textFields["packages.add.name"]
        XCTAssertTrue(waitUntil(timeout: 5) { name.hasKeyboardFocus }, "the name is focused")
        name.typeText("Speakers")
        app.buttons["packages.add.save"].tap()
        XCTAssertTrue(app.otherElements["packagesSheet"].waitForAbsence(timeout: 5), "saved, the sheet closes onto the page")
        XCTAssertTrue(waitUntil(timeout: 5) { glyph.label == L("Package Saved") }, "the glyph fills: \(glyph.label)")
        XCTAssertEqual(glyph.value as? String, "Speakers")
        // Saved, a tap opens the package.
        glyph.tap()
        let detail = app.textFields["package.detail.name"]
        XCTAssertTrue(detail.waitFor(timeout: 5), "the saved package's detail")
        XCTAssertEqual(detail.value as? String, "Speakers")
    }

    func testPagesThatAreNoCarriersTrackingPageHaveNone() throws {
        let app = launch()
        let glyph = app.buttons["pill.package"].firstMatch
        app.go(to: server.address("/carrier/www.ups.com/track?tracknum=1Z999AA10123456784"), heading: "Carrier Tracking")
        XCTAssertTrue(glyph.waitFor(timeout: 10), "the tracking page has it")
        // The carrier's home page: no code, no glyph.
        app.go(to: server.address("/carrier/www.ups.com/us/en/Home.page"), heading: "Carrier Tracking")
        XCTAssertTrue(glyph.waitForAbsence(timeout: 5), "the carrier's home page has none")
        // Another site's page: back on the tracking page first, so the glyph's going is this page's.
        app.go(to: server.address("/carrier/www.ups.com/track?tracknum=1Z999AA10123456784"), heading: "Carrier Tracking")
        XCTAssertTrue(glyph.waitFor(timeout: 10))
        app.go(to: server.address("/a"), heading: "Page A")
        XCTAssertTrue(glyph.waitForAbsence(timeout: 5), "another site's page has none")
        // A private tab: Packages are the profile's, never offered there. The Site Comments glyph
        // has none there either, so the check is that the page is on screen and has no glyph; a
        // short pause first only ever lets a wrong glyph show (a slow Mac makes it pass, never fail).
        app.pickInTabsMenu("menu.newPrivateTab")
        app.go(to: server.address("/carrier/www.ups.com/track?tracknum=1Z999AA10123456784"), heading: "Carrier Tracking")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertFalse(glyph.exists, "a private tab has none")
    }

    /// Shots for the matrix (`PLAIN_CAPTURE=1`): the glyph beside Site Comments, then filled.
    func testCapturePillPackage() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAIN_CAPTURE"] == "1", "capture runs on request only")
        continueAfterFailure = true
        let app = launch()
        app.go(to: server.address("/carrier/www.ups.com/track?tracknum=1Z999AA10123456784"), heading: "Carrier Tracking")
        let glyph = app.buttons["pill.package"].firstMatch
        XCTAssertTrue(glyph.waitFor(timeout: 10))
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        attachEveryScreen("pill-package-add")
        glyph.tap()
        let name = app.textFields["packages.add.name"]
        XCTAssertTrue(name.waitFor(timeout: 5))
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        attachEveryScreen("pill-package-sheet")
        name.typeText("Speakers")
        app.buttons["packages.add.save"].tap()
        XCTAssertTrue(waitUntil(timeout: 5) { glyph.label == L("Package Saved") })
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        attachEveryScreen("pill-package-saved")
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainNoLaunchSearch", "-PlainMessagesDesign", "empty", "-PlainTestComments", "loaded",
            "-PlainPackagePagesTestSite", "http://localhost:\(server.port)",
        ]
        app.launch()
        return app
    }
}

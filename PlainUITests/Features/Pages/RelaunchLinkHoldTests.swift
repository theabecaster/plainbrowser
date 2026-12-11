import XCTest

/// A link's long press opens its menu on a launch that restores the tabs, as on the first launch.
/// B's taught swipe up test missed it on every relaunch (2026-12-11), while two other lanes saw
/// synthesized long presses open no menu under load the same morning: one hold per launch, no
/// retry, and the time each took, so a run says which it was. The cause was the launch: the app
/// was ended in the foreground, so it opened to search over the page and the sheet took the hold.
/// Each launch now leaves the foreground before it ends, as a person's app does.
@MainActor
final class RelaunchLinkHoldTests: XCTestCase {
    func testALinkHoldAfterARelaunchOpensItsMenu() throws {
        continueAfterFailure = true
        let server = try startTestServer()
        var results: [String] = []
        for launchIndex in 0..<3 {
            let first = launchIndex == 0
            let app = XCUIApplication.isolated()
            app.launchArguments += (first ? ["-PlainTestStore", "-PlainResetStore"] : ["-PlainTestStore"]) + ["-PlainUITestNoMenuDrag"]
            app.launch()
            if first {
                XCTAssertTrue(app.textFields["searchField"].waitFor(timeout: 5))
                app.submit(server.address("/a"))
            }
            app.waitForPage("Page A")
            if !first {
                // The last tab, not search over it: a search sheet would take the hold.
                XCTAssertTrue(app.textFields["searchField"].waitForNonExistence(timeout: 2),
                              "launch \(launchIndex + 1) opened to the last tab, not to search")
            }
            let link = app.webViews.links["Go to B"]
            XCTAssertTrue(link.waitFor(timeout: 5))
            let item = app.buttons["linkMenu.openInBackground"]
            let started = Date()
            link.press(forDuration: 1.2)
            let opened = item.waitFor(timeout: 6)
            results.append(String(format: "launch %d: %@, %.1f s from the press", launchIndex + 1,
                                  opened ? "menu" : "no menu", Date().timeIntervalSince(started)))
            XCTAssertTrue(opened, "launch \(launchIndex + 1): the link hold opens its menu")
            if opened { item.tap() }
            app.terminateKeepingLastTab()
        }
        let note = XCTAttachment(string: results.joined(separator: "\n"))
        note.name = "link holds per launch"
        note.lifetime = .keepAlways
        add(note)
    }
}

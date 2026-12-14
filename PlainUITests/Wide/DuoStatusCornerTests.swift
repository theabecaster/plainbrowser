import XCTest

/// Top-bar controls on the iPhone Duo's inner screen stay clear of a status region the system
/// widens for an incoming call or a Live Activity (owner report, TestFlight, Duo inner portrait:
/// Messages beside the open search field sat under the clock when the quarter-width rule dropped
/// the widened region).
///
/// Runs on the Duo inner screen class (`scripts/matrix.sh` rows `duo-inner` and
/// `duo-inner-portrait`); elsewhere it skips.
@MainActor
final class DuoStatusCornerTests: XCTestCase {
    func testControlsStayClearOfAWidenedStatusRegion() throws {
        try skipUnlessAWideWindowIsPossible()
        try XCTSkipIf(UIDevice.current.userInterfaceIdiom == .pad, "the Duo inner screen class is an iPhone")
        continueAfterFailure = false

        // Read the window's dimensions first and skip outside the Duo inner screen class.
        let probe = XCUIApplication.introSeen()
        probe.launchArguments += ["-PlainInMemoryStore"]
        probe.launch()
        XCTAssertTrue(probe.waitForFirstScreen(timeout: 8), "the first screen appeared")
        guard probe.chromeOnTop else {
            probe.terminate()
            throw XCTSkip("needs a top bar (the Duo's inner screen)")
        }
        let windowFrame = probe.windows.firstMatch.frame
        let shorter = min(windowFrame.width, windowFrame.height)
        let longer = max(windowFrame.width, windowFrame.height)
        guard shorter < 700, longer >= 900 else {
            probe.terminate()
            throw XCTSkip("needs the Duo inner screen class (window is \(Int(windowFrame.width))x\(Int(windowFrame.height)))")
        }
        let width = windowFrame.width
        probe.terminate()

        // Relaunch with a 199 pt status region at the trailing edge (widened for a call or Live Activity).
        let regionMinX = width - 199
        let minXString = regionMinX.rounded() == regionMinX ? "\(Int(regionMinX))" : "\(regionMinX)"
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainInMemoryStore", "-PlainStatusRegion", "\(minXString),0,199,82"]
        app.launch()

        // The status items' leading edge: region minX + 20 (`FixedChoices.statusRegionPadding`).
        let itemsEdge = regionMinX + 20

        let field = app.textFields["searchField"].firstMatch
        XCTAssertTrue(field.waitFor(timeout: 8), "the empty start tab opens with the search field focused")
        let messages = app.buttons["search.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 5), "Messages appears beside the open search field")
        XCTAssertTrue(field.waitForStableFrame(), "the search field settled")
        XCTAssertTrue(messages.waitForStableFrame(), "Messages settled")
        XCTAssertGreaterThan(messages.frame.width, 0, "Messages has a frame: \(messages.frame)")
        print("DUOCORNER field \(field.frame) messages \(messages.frame) itemsEdge \(itemsEdge) window \(width)")

        // The search field keeps the top bar's 44 pt row height (`FixedChoices.topBarHeight`).
        XCTAssertEqual(
            field.frame.height,
            44,
            accuracy: 0.5,
            "the search field height matches FixedChoices.topBarHeight (44): \(field.frame)"
        )
        XCTAssertTrue(app.showsInWindow(messages), "Messages beside the open search field is inside the window: \(messages.frame)")
        XCTAssertLessThanOrEqual(
            messages.frame.maxX,
            itemsEdge,
            "search.messages (\(messages.frame)) must stay clear of the widened status items (edge \(itemsEdge))"
        )

        let cancel = app.buttons["search.cancel"].firstMatch
        if cancel.exists && cancel.frame.width > 0 {
            XCTAssertLessThanOrEqual(
                cancel.frame.maxX,
                itemsEdge,
                "search.cancel (\(cancel.frame)) must stay clear of the widened status items (edge \(itemsEdge))"
            )
        }

        // End editing the same way other Wide tests close the search sheet (`SidePaneSheetTapTests`).
        let searchRows = app.descendants(matching: .any)["search.rows"].firstMatch
        if cancel.exists && app.showsInWindow(cancel) {
            app.tapMiddle(of: cancel)
        } else {
            app.closeSearchSheet()
        }
        // In portrait the dropdown card starts near x 4, so the default leading-edge outside tap
        // can land inside the card if Command-period did not close it; tap the dimmed page past
        // the card's trailing edge.
        if !waitUntil(timeout: 3, { (!field.exists || !field.hasKeyboardFocus) && !searchRows.exists }) {
            let card = app.otherElements["searchCard"].firstMatch
            let window = app.windowFrame
            let tapX = card.exists ? (card.frame.maxX + window.maxX) / 2 : window.maxX - 40
            let tapY = min(window.minY + 180, window.midY)
            app.windowPoint(.zero).withOffset(CGVector(dx: tapX - window.minX, dy: tapY - window.minY)).tap()
        }
        XCTAssertTrue(
            waitUntil(timeout: 5) { (!field.exists || !field.hasKeyboardFocus) && !searchRows.exists },
            "the search sheet closed"
        )

        let more = app.buttons["more"].firstMatch
        XCTAssertTrue(more.waitFor(timeout: 5), "the resting top bar's More button returned")
        XCTAssertTrue(
            waitUntil(timeout: 5) { more.exists && more.frame.width > 0 },
            "More is hittable after closing search"
        )
        // Read resting button frames once the close spring settles.
        XCTAssertTrue(more.waitForStableFrame(), "the resting More settled after the sheet closed")
        XCTAssertTrue(app.showsInWindow(more), "More is inside the window: \(more.frame)")

        var checked = 0
        for identifier in ["bar.messages", "tabs", "newTab", "more"] {
            let button = app.buttons[identifier].firstMatch
            guard button.exists && button.frame.width > 0 && app.showsInWindow(button) else { continue }
            print("DUOCORNER \(identifier) \(button.frame)")
            checked += 1
            XCTAssertLessThanOrEqual(
                button.frame.maxX,
                itemsEdge,
                "\(identifier) (\(button.frame)) must stay clear of the widened status items (edge \(itemsEdge))"
            )
        }
        XCTAssertGreaterThan(checked, 0, "checked at least one trailing top-bar button")
        XCTAssertLessThanOrEqual(
            more.frame.maxX,
            itemsEdge,
            "more (\(more.frame)) must stay clear of the widened status items (edge \(itemsEdge))"
        )
    }
}

#if DEBUG
import XCTest

/// A single tap on a control in the side pane while the start-page search sheet is open dismisses
/// the sheet and acts on the tapped control in the same tap (focusing a text field or activating a
/// button), instead of only closing the sheet. Wide screens only (the Duo's inner screen, an iPad);
/// elsewhere it skips.
/// Captures: scripts/matrix.sh --rows duo-inner,ipad-pro-land -only-testing:PlainUITests/SidePaneSheetTapTests
@MainActor
final class SidePaneSheetTapTests: XCTestCase {
    override func setUp() async throws {
        continueAfterFailure = false
    }

    func testOneTapOnThePaneFieldClosesTheSheetAndFocusesTheField() throws {
        let (app, searchField, searchRows, composerField) = try launchWithPaneAndStartPageSearchSheet()

        // One tap on the composer field must dismiss the search sheet and focus the field together.
        app.tapMiddle(of: composerField)

        XCTAssertTrue(
            waitUntil(timeout: 5) { composerField.exists && composerField.hasKeyboardFocus },
            "chat.composer.field did not take keyboard focus from the single tap"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "searchField still held keyboard focus after tapping chat.composer.field"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchRows.exists },
            "search.rows did not disappear after tapping chat.composer.field"
        )

        composerField.waitForStableFrame()
        shot("pane-tap-1-field")
    }

    func testOneTapOnAPaneControlClosesTheSheetAndActs() throws {
        let (app, searchField, searchRows, _) = try launchWithPaneAndStartPageSearchSheet()

        let pane = app.otherElements["sidePane"].firstMatch
        XCTAssertTrue(pane.waitFor(timeout: 5), "sidePane was not present before tapping the picker")
        let historySegment = app.buttons["sidePane.section.history"].firstMatch
        XCTAssertTrue(historySegment.waitFor(timeout: 5), "sidePane.section.history did not appear in the picker")
        XCTAssertFalse(historySegment.isSelected, "sidePane.section.history was already selected before the tap")
        historySegment.waitForStableFrame()

        // One tap on History must dismiss the search sheet and switch the side pane to History.
        app.tapMiddle(of: historySegment)

        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "searchField still held keyboard focus after tapping sidePane.section.history"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchRows.exists },
            "search.rows did not disappear after tapping sidePane.section.history"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { historySegment.isSelected },
            "sidePane.section.history did not become selected from the single tap"
        )
        let historyEmpty = pane.descendants(matching: .any)["sheetEmptyState"].firstMatch
        let historySearch = pane.textFields["Search History"].firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 5) { historyEmpty.exists || historySearch.exists },
            "History content did not appear in the side pane from the single tap"
        )

        historySegment.waitForStableFrame()
        shot("pane-tap-2-control")
    }

    func testATapOnThePaneWhileTheSheetOpensClosesItAndActs() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += [
            "-PlainMessagesDesign", "standard",
            "-PlainMessagesOpen", "conversation:0",
            "-PlainSheetPaneTapAfter", "60",
            "-PlainAnimationSpeed", "0.25",
        ]
        app.launch()

        let messages = app.descendants(matching: .any)["chat.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 30), "chat.messages did not open on launch")

        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        guard picker.waitFor(timeout: 5) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }

        let historySegment = app.buttons["sidePane.section.history"].firstMatch
        XCTAssertTrue(historySegment.waitFor(timeout: 5), "sidePane.section.history did not appear in the picker")
        XCTAssertFalse(historySegment.isSelected, "sidePane.section.history was already selected before the tap")
        historySegment.waitForStableFrame()

        // Close the launch search sheet first so tapping addressPill drives an animated open.
        let searchField = app.textFields["searchField"].firstMatch
        let searchRows = app.descendants(matching: .any)["search.rows"].firstMatch
        if (searchField.exists && searchField.hasKeyboardFocus) || searchRows.exists {
            let cancel = app.buttons["search.cancel"].firstMatch
            if cancel.exists && app.showsInWindow(cancel) {
                app.tapMiddle(of: cancel)
            } else {
                app.closeSearchSheet()
            }
        }
        XCTAssertTrue(
            waitUntil(timeout: 10) { (!searchField.exists || !searchField.hasKeyboardFocus) && !searchRows.exists },
            "the launch search sheet did not close before tapping addressPill"
        )

        let addressPill = app.buttons["addressPill"].firstMatch
        XCTAssertTrue(addressPill.waitFor(timeout: 5), "addressPill did not appear after closing the launch sheet")
        addressPill.waitForStableFrame()
        app.tapMiddle(of: addressPill)

        let report = app.descendants(matching: .any)["debug.sheetPaneTap"].firstMatch
        let finished = waitUntil(timeout: 30) { report.exists && (report.label == "rest" || report.label == "timeout") }
        XCTAssertTrue(
            finished,
            "debug.sheetPaneTap did not finish (exists=\(report.exists), label=\(report.exists ? report.label : "none"), value=\(report.exists ? (report.value as? String ?? "nil") : "nil"))"
        )

        let line = report.value as? String ?? ""
        XCTAssertEqual(report.label, "rest", "debug.sheetPaneTap did not reach rest: \(line)")
        let parts = line.split(separator: " ")
        func field(_ key: String) -> String? {
            parts.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }

        let progress = field("progress").flatMap(Double.init)
        XCTAssertTrue(
            progress.map { $0 > 0 && $0 < 1 } ?? false,
            "tap did not land mid-open (0 < progress < 1), so the test proves nothing: \(line)"
        )
        XCTAssertEqual(field("hit"), "segment", "hit-test mid-open did not hit the History segment: \(line)")
        XCTAssertEqual(field("editing"), "0", "search sheet stayed in editing mode: \(line)")
        XCTAssertEqual(field("laidOutOpen"), "0", "search sheet stayed laid out open: \(line)")
        XCTAssertEqual(field("sheetHidden"), "1", "search sheet was not hidden after settling: \(line)")
        XCTAssertEqual(field("final"), "0.00", "search sheet driver did not settle at 0.00: \(line)")
        XCTAssertEqual(field("reopened"), "0", "search sheet reopened after the mid-open pane tap: \(line)")
        XCTAssertEqual(field("section"), "history", "side pane did not switch to history: \(line)")
        XCTAssertEqual(field("dismissal"), "messages", "dismissal reason was not messages: \(line)")

        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchRows.exists },
            "search.rows did not disappear after the mid-open pane tap"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { historySegment.isSelected },
            "sidePane.section.history did not become selected from the mid-open tap"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "searchField still held keyboard focus after the mid-open pane tap"
        )

        historySegment.waitForStableFrame()
        shot("pane-tap-3-mid-open")
    }

    func testOneTapOnFullWidthWithTheSheetUpActs() throws {
        let (app, searchField, searchRows, _) = try launchWithPaneAndStartPageSearchSheet()

        let pane = app.otherElements["sidePane"].firstMatch
        XCTAssertTrue(pane.waitFor(timeout: 5), "sidePane was not present before tapping Full Width")
        let expand = app.buttons["sidePane.expand"].firstMatch
        XCTAssertTrue(expand.waitFor(timeout: 5), "sidePane.expand did not appear in the side pane header")
        XCTAssertEqual(expand.label, "Full Width", "sidePane.expand was not in Full Width state before the tap")
        pane.waitForStableFrame()
        expand.waitForStableFrame()

        let window = app.windows.firstMatch.frame
        XCTAssertLessThan(
            pane.frame.width,
            window.width - 10,
            "sidePane was already full width before tapping sidePane.expand (\(pane.frame), window \(window))"
        )

        // One tap on Full Width must dismiss the search sheet and expand the side pane to full width.
        app.tapMiddle(of: expand)

        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "searchField still held keyboard focus after tapping sidePane.expand"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchRows.exists },
            "search.rows did not disappear after tapping sidePane.expand"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { expand.exists && expand.label == "Show Page" },
            "sidePane.expand did not switch to Show Page from the single tap (label=\(expand.exists ? expand.label : "missing"))"
        )
        XCTAssertTrue(
            waitUntil(timeout: 5) { abs(pane.frame.width - window.width) <= 1 && abs(pane.frame.minX - window.minX) <= 1 },
            "sidePane did not expand to the window's width from the single tap (pane=\(pane.frame), window=\(window))"
        )

        pane.waitForStableFrame()
        expand.waitForStableFrame()
        shot("pane-tap-4-full-width")
    }

    /// The side pane back open at launch beside the launch search (no Cancel on the iPad mini):
    /// one tap on a chat row in the pane's list ends the search AND opens the chat (ship-gaps-2,
    /// 2026-12-16: the first tap only ended the search).
    func testOneTapOnAChatRowWithTheLaunchSearchUpOpensTheChat() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        guard picker.waitFor(timeout: 10) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }
        let searchField = app.textFields["searchField"].firstMatch
        try XCTSkipUnless(
            waitUntil(timeout: 5) { searchField.exists && searchField.hasKeyboardFocus },
            "launch opened no search here"
        )
        let row = app.descendants(matching: .any).matching(identifier: "messages.row").firstMatch
        XCTAssertTrue(row.waitFor(timeout: 10), "the pane lists the chats")
        row.waitForStableFrame()
        shot("pane-launch-0-search-up")

        app.tapMiddle(of: row)

        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "the launch search did not end on the tap"
        )
        let chat = app.descendants(matching: .any)["chat.messages"].firstMatch
        XCTAssertTrue(chat.waitFor(timeout: 5), "the tap did not open the chat: it only ended the search")
        chat.waitForStableFrame()
        shot("pane-launch-1-chat-open")
    }

    /// The same with the list's Start Fresh (a phone without the account key): one tap ends the
    /// launch search AND opens the Passport with its question (ship-gaps-2, 2026-12-16: "the
    /// Passport did not open on its ask").
    func testOneTapOnStartFreshWithTheLaunchSearchUpOpensThePassport() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "setup-fresh", "-PlainMessagesOpen", "list", "-PlainPassport", "setup-list"]
        app.launch()
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        guard picker.waitFor(timeout: 10) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }
        let searchField = app.textFields["searchField"].firstMatch
        try XCTSkipUnless(
            waitUntil(timeout: 5) { searchField.exists && searchField.hasKeyboardFocus },
            "launch opened no search here"
        )
        let startFresh = app.buttons.matching(identifier: "messages.setup.startFresh").allElementsBoundByIndex
            .first { $0.exists && $0.isHittable }
        let button = try XCTUnwrap(startFresh, "no Start Fresh on the pane's list")
        button.waitForStableFrame()
        shot("pane-launch-2-start-fresh-search-up")

        app.tapMiddle(of: button)

        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "the launch search did not end on the tap"
        )
        XCTAssertTrue(
            app.buttons["passportStartFresh"].firstMatch.waitFor(timeout: 10),
            "the Passport did not open on the one tap: it only ended the search"
        )
        shot("pane-launch-3-passport")
    }

    /// The baseline for the one-tap test above: with the launch search ended first (Escape), Start
    /// Fresh opens the Passport with its question. Tells a tap the search swallowed from a
    /// Passport that does not open on this screen at all.
    func testStartFreshWithTheSearchEndedOpensThePassport() throws {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "setup-fresh", "-PlainMessagesOpen", "list", "-PlainPassport", "setup-list"]
        app.launch()
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        guard picker.waitFor(timeout: 10) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }
        let searchField = app.textFields["searchField"].firstMatch
        if waitUntil(timeout: 5, { searchField.exists && searchField.hasKeyboardFocus }) {
            let cancel = app.buttons["search.cancel"].firstMatch
            XCTAssertTrue(cancel.waitFor(timeout: 3), "no Cancel beside the launch search")
            app.tapMiddle(of: cancel)
            XCTAssertTrue(waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus }, "Cancel did not end the search")
        }
        let startFresh = app.buttons.matching(identifier: "messages.setup.startFresh").allElementsBoundByIndex
            .first { $0.exists && $0.isHittable }
        let button = try XCTUnwrap(startFresh, "no Start Fresh on the pane's list")
        button.waitForStableFrame()
        app.tapMiddle(of: button)
        XCTAssertTrue(app.buttons["passportStartFresh"].firstMatch.waitFor(timeout: 10), "the Passport did not open from Start Fresh")
        shot("pane-launch-6-passport-baseline")
    }

    /// The launch search beside the side pane has a visible way out: Cancel, and a tap on it ends
    /// the search (ship-gaps-2, 2026-12-16: on the Duo's inner screen a keyboard and no Cancel).
    func testTheLaunchSearchBesideThePaneHasCancel() throws {
        let (app, searchField) = try launchWithPaneAndTheLaunchSearch()
        let cancel = app.buttons["search.cancel"].firstMatch
        XCTAssertTrue(cancel.waitFor(timeout: 3), "no Cancel beside the launch search")
        searchField.waitForStableFrame()
        shot("pane-launch-4-cancel")
        app.tapMiddle(of: cancel)
        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "Cancel did not end the launch search"
        )
        shot("pane-launch-5-ended")
    }

    /// Command-period ends the launch search beside the side pane, as everywhere else.
    func testCommandPeriodEndsTheLaunchSearchBesideThePane() throws {
        let (app, searchField) = try launchWithPaneAndTheLaunchSearch()
        app.typeKey(".", modifierFlags: .command)
        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "Command-period did not end the launch search"
        )
    }

    private func launchWithPaneAndTheLaunchSearch() throws -> (XCUIApplication, XCUIElement) {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "list"]
        app.launch()
        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        guard picker.waitFor(timeout: 10) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }
        let searchField = app.textFields["searchField"].firstMatch
        try XCTSkipUnless(
            waitUntil(timeout: 5) { searchField.exists && searchField.hasKeyboardFocus },
            "launch opened no search here"
        )
        return (app, searchField)
    }

    /// A drag on the divider's handle with the sheet up closes the sheet as it starts and moves
    /// the pane in the same drag (the handle sits outside the pane's view, so the sheet lets it
    /// through by itself).
    func testOneDragOnTheDividerWithTheSheetUpMovesThePane() throws {
        let (app, searchField, searchRows, _) = try launchWithPaneAndStartPageSearchSheet()

        let pane = app.otherElements["sidePane"].firstMatch
        XCTAssertTrue(pane.waitFor(timeout: 5), "sidePane was not present before the drag")
        let divider = app.descendants(matching: .any)["sidePane.divider"].firstMatch
        XCTAssertTrue(divider.waitFor(timeout: 5), "sidePane.divider did not show on the seam")
        divider.waitForStableFrame()
        pane.waitForStableFrame()
        let widthBefore = pane.frame.width
        let window = app.windows.firstMatch.frame
        // Far into the page: past every rest's line, so the pane ends at Full Width (or its
        // widest rest) whatever rests this width has, never back where it was.
        let paneAtTrailing = abs(pane.frame.maxX - window.maxX) <= 1
        let travel = (window.width - widthBefore) * 0.9
        let dx: CGFloat = paneAtTrailing ? -travel : travel

        let start = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0)),
                    withVelocity: XCUIGestureVelocity(600), thenHoldForDuration: 0.25)

        XCTAssertTrue(
            waitUntil(timeout: 5) { !searchField.exists || !searchField.hasKeyboardFocus },
            "searchField still held keyboard focus after the drag on sidePane.divider"
        )
        XCTAssertTrue(waitUntil(timeout: 5) { !searchRows.exists }, "search.rows did not disappear after the drag")
        // At rest, not a frame of the motion: the pane stays wider.
        pane.waitForStableFrame()
        XCTAssertGreaterThan(
            pane.frame.width, widthBefore + 20,
            "the pane did not end wider from the one drag (before \(widthBefore), now \(pane.frame.width))"
        )
        pane.waitForStableFrame()
        shot("pane-tap-5-divider-drag")
    }

    private func launchWithPaneAndStartPageSearchSheet() throws -> (
        app: XCUIApplication,
        searchField: XCUIElement,
        searchRows: XCUIElement,
        composerField: XCUIElement
    ) {
        let app = XCUIApplication.introSeen()
        app.launchArguments += ["-PlainMessagesDesign", "standard", "-PlainMessagesOpen", "conversation:0"]
        app.launch()

        let messages = app.descendants(matching: .any)["chat.messages"].firstMatch
        XCTAssertTrue(messages.waitFor(timeout: 30), "chat.messages did not open on launch")

        let picker = app.descendants(matching: .any)["sidePane.picker"].firstMatch
        guard picker.waitFor(timeout: 5) else {
            app.terminate()
            throw XCTSkip("no side pane on this screen")
        }

        let composerField = app.textViews["chat.composer.field"].firstMatch
        XCTAssertTrue(composerField.waitFor(timeout: 10), "chat.composer.field did not appear in the side pane")

        // A fresh launch opens on the start screen of an empty tab, usually with searchField focused.
        let searchField = app.textFields["searchField"].firstMatch
        if !(searchField.exists && searchField.hasKeyboardFocus) {
            let pill = app.buttons["addressPill"].firstMatch
            if pill.exists {
                app.tapMiddle(of: pill)
            }
        }

        XCTAssertTrue(
            waitUntil(timeout: 5) { searchField.exists && searchField.hasKeyboardFocus },
            "searchField did not take keyboard focus before tapping the side pane"
        )
        let searchRows = app.descendants(matching: .any)["search.rows"].firstMatch
        XCTAssertTrue(
            searchRows.waitFor(timeout: 5),
            "search.rows did not appear in the search sheet before tapping the side pane"
        )

        searchField.waitForStableFrame()
        composerField.waitForStableFrame()
        shot("pane-tap-0-sheet-up")
        return (app, searchField, searchRows, composerField)
    }

    private func shot(_ name: String) {
        for screen in XCUIScreen.screens {
            let image = screen.screenshot()
            let size = image.image.size
            let suffix = XCUIScreen.screens.count > 1 ? "-\(Int(size.width))x\(Int(size.height))" : ""
            let attachment = XCTAttachment(screenshot: image)
            attachment.name = "\(name)\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
}
#endif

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

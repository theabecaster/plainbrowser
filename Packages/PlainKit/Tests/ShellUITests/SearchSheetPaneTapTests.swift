#if os(iOS)
@testable import ShellUI
import Storage
import Testing
import UIKit

/// Tapping the visible side pane while the search sheet is open passes through the sheet's
/// background to the pane and records `.messages` dismissal once, whichever order editing end and
/// the pane touch watcher's action run in. The mid-open case is covered by
/// `PlainUITests/SidePaneSheetTapTests/testATapOnThePaneWhileTheSheetOpensClosesItAndActs` through
/// the `-PlainSheetPaneTapAfter` script, because the package test host gives the spring no display
/// ticks.
@MainActor
struct SearchSheetPaneTapTests {
    // MARK: Pass-through decision

    @Test func passesToPaneOnlyInsideANonEmptyPaneFrame() {
        let paneFrame = CGRect(x: 700, y: 0, width: 332, height: 800)

        #expect(SearchSheetGeometry.passesToPane(CGPoint(x: 860, y: 400), paneFrame: paneFrame))
        #expect(SearchSheetGeometry.passesToPane(CGPoint(x: 700, y: 0), paneFrame: paneFrame))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 699, y: 400), paneFrame: paneFrame))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 100, y: 200), paneFrame: paneFrame))

        // Phone or hidden pane: no pane frame passes nothing through.
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 860, y: 400), paneFrame: nil))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 0, y: 0), paneFrame: .zero))
        #expect(!SearchSheetGeometry.passesToPane(CGPoint(x: 700, y: 200), paneFrame: CGRect(x: 700, y: 0, width: 0, height: 800)))
    }

    // MARK: SearchSheet hit testing

    @Test func searchSheetHitTestPassesOnlyBackgroundPointsInPane() {
        let sheet = SearchSheet(frame: CGRect(x: 0, y: 0, width: 1032, height: 800))
        let paneFrame = CGRect(x: 700, y: 0, width: 332, height: 800)
        sheet.passesTouch = { SearchSheetGeometry.passesToPane($0, paneFrame: paneFrame) }
        sheet.place(SheetPlacement(
            style: .dropdown,
            card: CGRect(x: 80, y: 12, width: 560, height: 788),
            field: CGRect(x: 88, y: 20, width: 460, height: 44),
            travel: 0,
            closedHeight: 60,
            showsCancel: true
        ))
        sheet.setProgress(1)
        sheet.layoutIfNeeded()

        // Background over the side pane lets the touch reach the pane underneath.
        #expect(sheet.hitTest(CGPoint(x: 860, y: 400), with: nil) == nil)
        // Background outside the side pane stays with the sheet as an outside tap.
        #expect(sheet.hitTest(CGPoint(x: 30, y: 400), with: nil) === sheet)
        #expect(sheet.hitTest(CGPoint(x: 670, y: 400), with: nil) === sheet)
        // The card itself never passes touches through, even if `passesTouch` would allow the point.
        #expect(!sheet.card.frame.isEmpty)
        let cardCenter = CGPoint(x: sheet.card.frame.midX, y: sheet.card.frame.midY)
        #expect(sheet.hitTest(cardCenter, with: nil) != nil)
        sheet.passesTouch = { _ in true }
        #expect(sheet.hitTest(cardCenter, with: nil) != nil)
    }

    @Test func touchWatcherNeverInterferesWithPaneGestures() {
        let watcher = SidePaneTouchWatcher(target: nil, action: nil)
        let other = UIPanGestureRecognizer()

        #expect(!watcher.cancelsTouchesInView)
        #expect(!watcher.delaysTouchesBegan)
        #expect(!watcher.delaysTouchesEnded)
        #expect(!watcher.canPrevent(other))
        #expect(!watcher.canBePrevented(by: other))
        #expect(watcher.gestureRecognizer(watcher, shouldRecognizeSimultaneouslyWith: other))
    }

    // MARK: Headless routing (no window or WebKit)

    @Test func paneTouchPathDoesNothingWhileNotEditing() throws {
        let browser = try Self.makeBrowser()
        browser.applyEditingLayout(false, animated: false)
        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)

        browser.paneTouchedWhileSearching()
        browser.dismissSearchSheet(.messages)
        #expect(!browser.searchSheetPassesTouchToSidePane(at: CGPoint(x: 860, y: 400)))
        #expect(!browser.isEditingAddress)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func paneTouchRecordsMessagesOnceWhenWatcherRunsBeforeEndEditing() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        browser.sheetUI.paneTouchPending = true
        browser.paneTouchedWhileSearching()
        browser.textFieldDidEndEditing(browser.pill.textField)

        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == .messages)
        // Pending token is consumed, so a repeat callback records nothing.
        browser.sheetUI.debugLastDismissal = nil
        browser.paneTouchedWhileSearching()
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func paneTouchRecordsMessagesOnceWhenEndEditingRunsBeforeWatcher() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        // Pane's text field takes first responder before touch-up: editing ends first, then the
        // watcher's lift records `.messages` once from the pending token.
        browser.sheetUI.paneTouchPending = true
        browser.textFieldDidEndEditing(browser.pill.textField)
        #expect(!browser.isEditingAddress)
        #expect(browser.sheetUI.paneTouchPending)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif

        browser.paneTouchedWhileSearching()
        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == .messages)
        // Pending token is consumed, so a repeat callback records nothing.
        browser.sheetUI.debugLastDismissal = nil
        browser.paneTouchedWhileSearching()
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    @Test func explicitDismissalConsumesPendingPaneTouch() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        browser.sheetUI.paneTouchPending = true
        browser.dismissSearchSheet(.escape)
        #expect(!browser.isEditingAddress)
        #expect(!browser.sheetUI.paneTouchPending)

        // A later lift from that pane touch cannot overwrite the explicit dismissal reason.
        browser.paneTouchedWhileSearching()
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == .escape)
        #endif
    }

    // MARK: Helpers

    private static func makeBrowser() throws -> BrowserViewController {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        browser.loadViewIfNeeded()
        return browser
    }
}
#endif

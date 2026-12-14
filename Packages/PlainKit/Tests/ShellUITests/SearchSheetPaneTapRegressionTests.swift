#if os(iOS)
@testable import ShellUI
import Storage
import Testing
import UIKit

/// Regression for the review's hardware-keyboard case (fix-sheet-pane-tap, Codex round 1).
@MainActor
struct SearchSheetPaneTapRegressionTests {
    @Test func aHardwareKeyboardSubmitWhileAFingerRestsOnThePaneIsNotAMessagesClose() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        browser.sheetUI.paneTouchPending = true
        browser.textFieldDidEndEditing(browser.pill.textField)
        #expect(!browser.isEditingAddress)

        browser.paneTouchedWhileSearching()
        #expect(!browser.sheetUI.paneTouchPending)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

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

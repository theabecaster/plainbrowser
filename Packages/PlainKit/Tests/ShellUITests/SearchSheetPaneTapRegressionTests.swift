#if os(iOS)
@testable import ShellUI
import Storage
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass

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

    @Test func aHardwareKeyboardSubmitThenTheFieldTakingFocusIsStillNotAMessagesClose() throws {
        let browser = try Self.makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1032, height: 800))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        let field = UITextField(frame: CGRect(x: 720, y: 80, width: 280, height: 44))
        browser.view.addSubview(field)
        defer {
            browser.sheetUI.driver.stop()
            field.resignFirstResponder()
            field.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.view.layoutIfNeeded()
        #expect(browser.isEditingAddress)

        browser.paneTouchDidBegin(on: field)
        #expect(browser.sheetUI.paneTouchPending)
        #expect(browser.sheetUI.pendingPaneTextInput === field)

        // Return runs `textFieldShouldReturn` -> `load(_:kind:typed:)`, which loads in WebKit and
        // closes the field with `endEditing()`; call `endEditing()` directly to avoid WebKit.
        browser.endEditing()
        #expect(!browser.isEditingAddress)

        // Worst case: focus moves to the pane's field before the finger lifts.
        #expect(field.becomeFirstResponder())
        #expect(field.isFirstResponder)

        browser.paneTouchedWhileSearching()
        #expect(!browser.sheetUI.paneTouchPending)
        #if DEBUG
        #expect(browser.sheetUI.debugLastDismissal == nil)
        #endif
    }

    // Codex round 1 (fix-sheet-pane-tap): a second finger or a drag on the pane acted while the
    // sheet was still open, because the close waited for the last lift.
    @Test func aTouchBeginningOnThePaneClosesTheSheetBeforeAnyFingerLifts() throws {
        let browser = try Self.makeBrowser()
        #expect(browser.isEditingAddress)

        _ = browser.makeSidePaneIfNeeded()
        let watcher = try #require(
            browser.sidePaneUI.controller?.view.gestureRecognizers?.first { $0 is SidePaneTouchWatcher }
        )
        watcher.touchesBegan([], with: UIEvent())
        #expect(!browser.isEditingAddress, "the sheet closes as the touch begins, before any lift")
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

#if os(iOS)
@testable import FeatureUI
@testable import Messages
@testable import ShellUI
import Storage
import Testing
import UIKit

/// A late launch step must not focus the address field under a full-screen surface: the hidden
/// field would bring the keyboard back over it.
@MainActor
@Suite(.ownMessages) struct CoveredBarKeyboardTests {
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

    private static func narrowLayout() -> DuoLayout {
        DuoLayout(DuoLayoutInput(
            pageArea: CGRect(x: 0, y: 0, width: 390, height: 844),
            isRegularWidth: false, isRegularHeight: true, tabLayout: .above, requestedSidebar: .hidden,
            paneCount: 1, tabCount: 1, division: nil, isDivisionActive: false,
            sidePaneOpen: false, sidePaneWidth: .narrow, sidePaneTakesOver: false
        ))
    }

    /// The late step is the restore's fallback search.
    @Test func theFieldNeverTakesTheKeyboardUnderTheFullScreenMessages() async throws {
        let model = MessagesFixtureModel(.standard)
        let previousModel = MessagesEntry.debugModelOverride
        let previousService = MessagesEntry.service
        MessagesEntry.debugModelOverride = model
        MessagesEntry.service = nil
        defer {
            MessagesEntry.debugModelOverride = previousModel
            MessagesEntry.service = previousService
        }
        let browser = try Self.makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        defer {
            browser.pill.textField.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.view.bounds = window.bounds
        browser.duo.layout = Self.narrowLayout()
        _ = await browser.session.tabs.restoreSession()

        // Messages opens through its own way in (a notification, a link, the button).
        browser.beginAddressEditing()
        #expect(browser.pill.textField.isFirstResponder)
        _ = browser.showMessages(opening: nil, cause: .user)
        #expect(browser.isMessagesSurfaceOpen)
        #expect(!browser.pill.textField.isFirstResponder, "Messages over the search ends it")
        #expect(browser.addressBarIsCovered)

        // `beginAddressEditing`: the restore's fallback search, or a return after time away.
        browser.beginAddressEditing()
        #expect(!browser.pill.textField.isFirstResponder, "no hidden field holds the keyboard")
        #expect(!browser.isEditingAddress)

        // Messages closes: the field may take it again.
        browser.setMessagesOpen(false, motion: .instant, cause: .user)
        #expect(!browser.addressBarIsCovered)
        browser.beginAddressEditing()
        #expect(browser.pill.textField.isFirstResponder)
    }

    /// The field stays out of it while the sheet is up.
    @Test func aSheetOverTheSearchEndsItAndKeepsItEnded() throws {
        let browser = try Self.makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        defer {
            browser.dismiss(animated: false)
            browser.pill.textField.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.beginAddressEditing()
        #expect(browser.pill.textField.isFirstResponder)
        browser.present(UIViewController(), animated: false)
        #expect(!browser.pill.textField.isFirstResponder, "the sheet ends the search")
        #expect(!browser.isEditingAddress)
        browser.beginAddressEditing()
        #expect(!browser.pill.textField.isFirstResponder, "no field under the sheet takes the keyboard")
    }

    /// An alert over the field and a popover beside it do not.
    @Test func aCoveringPresentationEndsTheEditingAnAlertDoesNot() {
        let sheet = UIViewController()
        #expect(BrowserViewController.coversTheBar(sheet))
        let full = UIViewController()
        full.modalPresentationStyle = .fullScreen
        #expect(BrowserViewController.coversTheBar(full))
        let alert = UIAlertController(title: "x", message: nil, preferredStyle: .alert)
        #expect(!BrowserViewController.coversTheBar(alert))
        let popover = UIViewController()
        popover.modalPresentationStyle = .popover
        #expect(!BrowserViewController.coversTheBar(popover))
    }
}
#endif

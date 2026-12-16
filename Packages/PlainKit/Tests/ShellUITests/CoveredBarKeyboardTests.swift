#if os(iOS)
@testable import FeatureUI
@testable import Messages
@testable import ShellUI
import Storage
import Testing
import UIKit

/// fix-hold-keyboard (2026-12-16): nothing out of sight keeps the keyboard. A late launch step
/// focused the address field under the full-screen Messages a notification or a link had opened;
/// the hidden field then brought the keyboard back over a held message's menu. Now the field never
/// takes the keyboard while a surface covers the bar, and a covering presentation ends the editing.
@MainActor
struct CoveredBarKeyboardTests {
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

    /// Messages full screen over the open launch search, then a late step asks for the field
    /// (the restore's fallback search): the field stays out of it, so no keyboard can come back.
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

        // The launch search has the keyboard; Messages opens over it through its own way in (a
        // notification, a link, the button) and ends it.
        browser.beginAddressEditing()
        #expect(browser.pill.textField.isFirstResponder)
        _ = browser.showMessages(opening: nil, cause: .user)
        #expect(browser.isMessagesSurfaceOpen)
        #expect(!browser.pill.textField.isFirstResponder, "Messages over the search ends it")
        #expect(browser.addressBarIsCovered)

        // A late step asks for the field (`beginAddressEditing`, the restore's fallback search, a
        // return after time away): nothing takes the keyboard under Messages.
        browser.beginAddressEditing()
        #expect(!browser.pill.textField.isFirstResponder, "no hidden field holds the keyboard")
        #expect(!browser.isEditingAddress)

        // Messages closes: the field may take it again.
        browser.setMessagesOpen(false, motion: .instant, cause: .user)
        #expect(!browser.addressBarIsCovered)
        browser.beginAddressEditing()
        #expect(browser.pill.textField.isFirstResponder)
    }

    /// A real sheet presented over the open search ends it; the field then stays out of it while
    /// the sheet is up.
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

    /// The search lost its keyboard while the app was away, and a child put a sheet over the bar
    /// (a child's sheet does not pass through the browser's `present`): the return does not give
    /// the hidden field the keyboard back.
    @Test func theReturnDoesNotFocusTheSearchUnderAChildsSheet() throws {
        let browser = try Self.makeBrowser()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        let child = UIViewController()
        browser.addChild(child)
        browser.view.addSubview(child.view)
        child.didMove(toParent: browser)
        defer {
            browser.dismiss(animated: false)
            child.willMove(toParent: nil)
            child.view.removeFromSuperview()
            child.removeFromParent()
            browser.pill.textField.resignFirstResponder()
            window.isHidden = true
            window.rootViewController = nil
        }
        browser.beginAddressEditing()
        browser.pill.textField.resignFirstResponder()
        #expect(browser.isEditingAddress, "the search is still open, without its keyboard")
        child.present(UIViewController(), animated: false)
        #expect(browser.presentedViewController != nil)
        #expect(browser.addressBarIsCovered)
        browser.restoreLaunchSearchFocus()
        #expect(!browser.pill.textField.isFirstResponder, "no field under the sheet takes the keyboard")
        browser.dismiss(animated: false)
        browser.restoreLaunchSearchFocus()
        #expect(browser.pill.textField.isFirstResponder, "with the sheet gone the search has it again")
    }

    /// A presentation that covers the bar ends the editing; an alert over the field and a popover
    /// beside it do not.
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

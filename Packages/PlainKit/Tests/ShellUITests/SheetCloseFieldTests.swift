#if os(iOS)
@testable import ShellUI
import Storage
import Testing
import UIKit

/// The search field after a sheet opened from it (ci-green-3, 2026-12-16). Since
/// fix-hold-keyboard-guard the field never takes the keyboard under a covering sheet, so the
/// Favorites sheet opened from the field brings the field back once it has closed, never under it
/// or under a sheet that took its place; and a sheet's close action runs only for that sheet.
@MainActor @Suite(.timeLimit(.minutes(1)))
struct SheetCloseFieldTests {
    private static func makeBrowser() throws -> (BrowserViewController, UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        sheets.attach(database)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = browser
        window.makeKeyAndVisible()
        browser.view.bounds = window.bounds
        return (browser, window)
    }

    private static func close(_ window: UIWindow, _ browser: BrowserViewController) {
        browser.pill.textField.resignFirstResponder()
        browser.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    /// Returns as soon as `condition` holds; the deadline only guards against a hang (UIKit's
    /// own sheet animations, a loaded Mac).
    private static func until(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw Timeout(what: what) }
            // A poll's interval, inside a bounded wait that ends as soon as the condition holds.
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private struct Timeout: Error, CustomStringConvertible {
        let what: String
        var description: String { "timed out waiting for \(what)" }
    }

    /// Favorites opened from the field, then its Done: the field comes back once the sheet has
    /// gone (the favorite test of FeatureSheetTests, at the shell's level).
    @Test func theFavoritesSheetsDoneBringsTheFieldBack() async throws {
        let (browser, window) = try Self.makeBrowser()
        defer { Self.close(window, browser) }
        _ = await browser.session.tabs.restoreSession()
        browser.beginAddressEditing()
        try #require(browser.pill.textField.isFirstResponder)
        browser.showFavoritesEditor(editing: true)
        let editor = try #require(browser.presentedViewController, "no Favorites sheet")
        try await Self.until("the sheet on screen") { !editor.isBeingPresented && editor.view.window != nil }
        #expect(!browser.pill.textField.isFirstResponder, "a field under the sheet holds the keyboard")
        browser.closeSheet()
        try await Self.until("the sheet to close") { browser.presentedViewController == nil && editor.view.window == nil }
        try await Self.until("the field to come back") { browser.pill.textField.isFirstResponder }
    }

    /// The tile's menu ended the editing before its Edit Favorites ran (a covering presentation
    /// ends it, fix-hold-keyboard): the field still comes back after the sheet.
    @Test func favoritesFromTheTilesMenuBringTheFieldBackAfterTheMenuEndedIt() async throws {
        let (browser, window) = try Self.makeBrowser()
        defer { Self.close(window, browser) }
        _ = await browser.session.tabs.restoreSession()
        browser.beginAddressEditing()
        try #require(browser.pill.textField.isFirstResponder)
        browser.endAddressEditing()
        browser.showFavoritesEditor(editing: true, fromField: true)
        let editor = try #require(browser.presentedViewController, "no Favorites sheet")
        try await Self.until("the sheet on screen") { !editor.isBeingPresented && editor.view.window != nil }
        browser.closeSheet()
        try await Self.until("the sheet to close") { browser.presentedViewController == nil && editor.view.window == nil }
        try await Self.until("the field to come back") { browser.pill.textField.isFirstResponder }
    }

    /// Favorites opened from the field, closed for another sheet (a link's Site Comments): the
    /// field stays closed under the new sheet.
    @Test func aSheetThatTakesTheFavoritesPlaceKeepsTheFieldClosed() async throws {
        let (browser, window) = try Self.makeBrowser()
        defer { Self.close(window, browser) }
        _ = await browser.session.tabs.restoreSession()
        browser.beginAddressEditing()
        try #require(browser.pill.textField.isFirstResponder)
        browser.showFavoritesEditor(editing: true)
        let editor = try #require(browser.presentedViewController, "no Favorites sheet")
        try await Self.until("the sheet on screen") { !editor.isBeingPresented && editor.view.window != nil }
        let next = UIViewController()
        browser.closeSheet { browser.present(next, animated: false) }
        try await Self.until("the next sheet") { browser.presentedViewController === next }
        #expect(!browser.pill.textField.isFirstResponder, "the field took the keyboard under the next sheet")
    }

    /// A sheet dismissed another way, another sheet in its place: closing that one runs nothing
    /// of the first one's.
    @Test func aSheetsCloseActionRunsOnlyForThatSheet() async throws {
        let (browser, window) = try Self.makeBrowser()
        defer { Self.close(window, browser) }
        var ran = false
        let first = UIViewController()
        browser.present(first, signpost: "test.sheet", onClose: { ran = true })
        try await Self.until("the first sheet") { browser.presentedViewController === first && !first.isBeingPresented }
        browser.dismiss(animated: false)
        try await Self.until("the first sheet to go") { browser.presentedViewController == nil }
        let other = UIViewController()
        browser.present(other, animated: false)
        try await Self.until("the other sheet") { browser.presentedViewController === other && !other.isBeingPresented }
        let presentation = try #require(other.presentationController)
        presentation.delegate = browser
        browser.presentationControllerDidDismiss(presentation)
        #expect(!ran, "the first sheet's close action ran for another sheet")
    }
}
#endif

#if canImport(UIKit)
import FeatureUI
@testable import ShellUI
import Testing
import UIKit

/// A Plain Team card's mark on Settings or the Passport plays only while the sheet that Open put up
/// is on top: never under an alert or another sheet, and never on a sheet on its way out.
@MainActor
struct HelpPlaceSheetMarkTests {
    private typealias Screen = BrowserViewController.PresentedScreen
    private let sheet = UIViewController()
    private let alert = UIViewController()

    @Test func theSheetOnTopTakesTheMark() {
        #expect(BrowserViewController.isOnTopAndStaying(ObjectIdentifier(sheet), chain: [screen(sheet)]))
    }

    @Test func somethingOverTheSheetStopsIt() {
        // The check has no memory of what was on top.
        #expect(!BrowserViewController.isOnTopAndStaying(ObjectIdentifier(sheet), chain: [screen(sheet), screen(alert)]))
    }

    @Test func aCoveringScreenIsNeverTakenForTheSheet() {
        // The sheet is not up yet: the alert is not the destination.
        #expect(!BrowserViewController.isOnTopAndStaying(ObjectIdentifier(sheet), chain: [screen(alert)]))
    }

    @Test func aSheetOnItsWayOutStopsIt() {
        #expect(!BrowserViewController.isOnTopAndStaying(ObjectIdentifier(sheet), chain: [screen(sheet, leaving: true)]))
        #expect(!BrowserViewController.isOnTopAndStaying(ObjectIdentifier(sheet), chain: [screen(alert, leaving: true), screen(sheet)]))
    }

    @Test func noSheetNoMark() {
        #expect(!BrowserViewController.isOnTopAndStaying(nil, chain: [screen(sheet)]))
        #expect(!BrowserViewController.isOnTopAndStaying(ObjectIdentifier(sheet), chain: []))
    }

    /// The mark is cancelled and never plays later.
    @Test func aWindowGoneMidOpenEndsItsMark() {
        let request = PlaceMarkRequest(target: "settings.searchEngine")
        var state: HelpPlacesUIState? = HelpPlacesUIState()
        state?.placeMark = request
        #expect(!request.isEnded)
        state = nil
        #expect(request.isEnded)
    }

    private func screen(_ controller: UIViewController, leaving: Bool = false) -> Screen {
        Screen(id: ObjectIdentifier(controller), isLeaving: leaving)
    }
}
#endif

#if os(iOS)
import BrowserCore
import Foundation
@testable import ShellUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// VoiceOver never reaches the page behind the open search sheet, and always reaches it again.
/// Inside `PaneGateTests`, so they run one at a time.
extension PaneGateTests {
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct SearchSheetVoiceOverTests {
    typealias Walk = PrivateFlowWalkTests
    typealias World = SwitcherNoPaneTests.World

    enum WayOut: CaseIterable { case escape, outside, page, swipe, switcher, fieldEnds }

    @Test(arguments: WayOut.allCases)
    func thePageIsBackAfterEveryWayOut(_ way: WayOut) async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.show(browser.session.tabs.newTab(url: try #require(URL(string: "https://example.invalid/")), isPrivate: false))
        browser.endAddressEditing()
        browser.sheetUI.driver.complete()
        try #require(!browser.isEditingAddress && !browser.sheetUI.isLaidOutOpen)
        #expect(!Self.pagesAreHidden(browser))

        browser.beginAddressEditing()
        try #require(browser.isEditingAddress)
        #expect(Self.pagesAreHidden(browser), "from the start of the open")
        browser.sheetUI.driver.complete()
        #expect(Self.pagesAreHidden(browser))
        for view in [browser.pill, browser.sheet, browser.chromeGlass] as [UIView] {
            #expect(Self.isReachable(view, in: browser), "\(type(of: view))")
        }

        switch way {
        case .escape: browser.dismissSearchSheet(.escape)
        case .outside: browser.dismissSearchSheet(.outside)
        case .page: browser.load(try #require(URL(string: "https://example.invalid/next")), kind: .typed, typed: "next")
        case .swipe: Self.drag(browser, letGo: .ended)
        case .switcher: browser.closeFieldForSwitcher()
        case .fieldEnds: browser.pill.textField.resignFirstResponder()
        }
        try #require(!browser.isEditingAddress)
        #expect(!Self.pagesAreHidden(browser), "as the close starts")
        browser.sheetUI.driver.complete()
        browser.view.layoutIfNeeded()
        #expect(!browser.sheetUI.isLaidOutOpen && !Self.pagesAreHidden(browser))
    }

    /// The sheet is still there, so the page stays out of reach until it closes.
    @Test func aCancelledDragAndTheBackgroundKeepItOutOfReachUntilTheClose() async throws {
        let (browser, window) = try await Walk.makeHost(width: .phone, layout: .above)
        defer { Walk.tearDown(browser, in: window) }
        browser.endAddressEditing()
        browser.beginAddressEditing()
        browser.sheetUI.driver.complete()
        Self.drag(browser, letGo: .cancelled)
        browser.sheetUI.driver.complete()
        #expect(browser.isEditingAddress && Self.pagesAreHidden(browser))
        // A package test's window has no scene to leave: these are the steps of `sidePaneSceneDidEnterBackground`.
        browser.dropStaleTouches()
        browser.settleSidePane()
        browser.settleMessagesSurface()
        browser.view.setNeedsLayout()
        browser.view.layoutIfNeeded()
        #expect(Self.pagesAreHidden(browser) == browser.isEditingAddress)
        browser.endAddressEditing()
        browser.sheetUI.driver.complete()
        #expect(!Self.pagesAreHidden(browser))
    }

    /// Neither the side pane nor the sheet gives back what the other still covers.
    @Test func theSidePaneAndTheSheetShareTheCondition() async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        try world.openPane(.history, width: .narrow)
        #expect(!Self.pagesAreHidden(browser), "a pane beside the page covers nothing")
        browser.applyEditingLayout(true, animated: false)
        browser.updateDuoLayout()
        #expect(Self.pagesAreHidden(browser), "a layout pass of the pane keeps it")
        browser.applyEditingLayout(false, animated: false)
        #expect(!Self.pagesAreHidden(browser))

        browser.sidePaneUI.set(takesOver: true, cause: .user)
        browser.updateDuoLayout()
        try #require(browser.duo.layout?.sidePaneTakesOver == true)
        #expect(Self.pagesAreHidden(browser))
        browser.applyEditingLayout(true, animated: false)
        browser.applyEditingLayout(false, animated: false)
        #expect(Self.pagesAreHidden(browser), "the pane still lies over them")
        browser.sidePaneUI.set(takesOver: false, cause: .user)
        browser.updateDuoLayout()
        #expect(!Self.pagesAreHidden(browser))
    }

    @Test(arguments: [false, true])
    func aFoldWhileItIsOpenLeavesNothingHidden(withPane: Bool) async throws {
        let world = try await World.make()
        defer { world.end() }
        let browser = world.browser
        if withPane { try world.openPane(.history, width: .narrow) }
        browser.applyEditingLayout(true, animated: false)
        world.fold()
        #expect(Self.pagesAreHidden(browser) == browser.isEditingAddress)
        world.unfold(CGSize(width: 834, height: 1194))
        #expect(Self.pagesAreHidden(browser) == browser.isEditingAddress)
        browser.applyEditingLayout(false, animated: false)
        #expect(!Self.pagesAreHidden(browser))
        world.fold()
        #expect(!Self.pagesAreHidden(browser))
    }

    private static func pagesAreHidden(_ browser: BrowserViewController) -> Bool { browser.panes.view.accessibilityElementsHidden }

    private static func isReachable(_ view: UIView, in browser: BrowserViewController) -> Bool {
        var next: UIView? = view
        while let current = next {
            if current.accessibilityElementsHidden || current.isHidden || current === browser.panes.view { return false }
            next = current.superview
        }
        return view.window != nil
    }

    /// Moved by hand.
    private final class Finger: UIPanGestureRecognizer {
        var stage = UIGestureRecognizer.State.possible, down: CGFloat = 0, speed: CGFloat = 0
        override var state: UIGestureRecognizer.State { get { stage } set { stage = newValue } }
        override func translation(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: down) }
        override func velocity(in view: UIView?) -> CGPoint { CGPoint(x: 0, y: speed) }
    }

    private static func drag(_ browser: BrowserViewController, letGo: UIGestureRecognizer.State) {
        let finger = Finger()
        finger.stage = .began
        browser.searchSheetPanned(finger)
        finger.stage = .changed
        finger.down = browser.sheetUI.travel * 0.6
        browser.searchSheetPanned(finger)
        #expect(pagesAreHidden(browser), "under the finger")
        finger.stage = letGo
        finger.speed = 2000
        browser.searchSheetPanned(finger)
    }
}
}
#endif

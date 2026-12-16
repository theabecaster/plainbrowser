#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
@testable import Storage
import Testing
import UIKit

/// A tap on the side pane while it slides changes nothing (b91 iPad: a tap on Reader as the pane
/// came in opened Messages). The pane is caught mid-slide, its offset fixed, and the window is
/// asked what a touch at the place of Reader as drawn would reach.
@MainActor
@Suite(.serialized) struct SidePaneSlideTapTests {
    @Test func aTouchMidSlideReachesNoControlAndOneAtRestReachesTheSegmentDrawn() async throws {
        let (browser, window) = try Self.makeBrowserInWindow()
        defer {
            browser.sidePaneUI.slideDriver.stop()
            browser.settleSidePane()
            window.isHidden = true
            window.rootViewController = nil
        }
        // Opened and shut once without a slide, so the pane exists and the next open slides.
        #expect(browser.openSidePane(.find, cause: .user))
        browser.settleSidePane()
        browser.closeSidePane(animated: false, cause: .user)

        let controller = try #require(browser.sidePaneUI.controller)
        var caught = false
        for _ in 0..<5 {
            #expect(browser.openSidePane(.find, cause: .user))
            if browser.sidePaneUI.isAnimating { caught = true; break }
            browser.closeSidePane(animated: false, cause: .user)
            await Task.yield()
        }
        try #require(caught, "an animated open was caught in flight within 5 tries")

        // Mid-slide: the pane 120 pt short of its place, held there.
        browser.sidePaneUI.slideDriver.stop()
        browser.placeSidePaneSlide(controller, at: 120)
        window.layoutIfNeeded()
        let reader = try #require(Self.segment(controller, .reader))
        let drawn = reader.convert(CGPoint(x: reader.bounds.midX, y: reader.bounds.midY), to: window)

        // Without the shield the touch goes where the eye sees it: the Reader segment as drawn
        // (hit testing follows the slide's transform, so the b91 tap did not land by the pane's
        // final place; XCUITest pressed the point it had read before the pane moved on).
        browser.unshieldSidePane()
        #expect(Self.owningSegment(of: window.hitTest(drawn, with: nil)) === reader)

        // With the shield, as every slide has it: the touch reaches no control, and the section
        // stays.
        browser.shieldSidePane(controller)
        let reached = window.hitTest(drawn, with: nil)
        #expect(reached is SidePaneSlideShield)
        #expect(Self.owningSegment(of: reached) == nil)
        #expect(!(reached is UIControl))
        #expect(controller.section == .find)

        // At rest everything takes touches again at once.
        browser.settleSidePane()
        #expect(!browser.sidePaneUI.isAnimating)
        #expect(browser.sidePaneUI.slideShield == nil)
        let rested = reader.convert(CGPoint(x: reader.bounds.midX, y: reader.bounds.midY), to: window)
        #expect(Self.owningSegment(of: window.hitTest(rested, with: nil)) === reader)
    }

    @Test func aSlideTurnedAroundStaysShieldedUntilItsOwnEnd() async throws {
        let (browser, window) = try Self.makeBrowserInWindow()
        defer {
            browser.sidePaneUI.slideDriver.stop()
            browser.settleSidePane()
            window.isHidden = true
            window.rootViewController = nil
        }
        #expect(browser.openSidePane(.find, cause: .user))
        browser.settleSidePane()
        browser.closeSidePane(animated: false, cause: .user)

        var caught = false
        for _ in 0..<5 {
            #expect(browser.openSidePane(.find, cause: .user))
            guard browser.sidePaneUI.isAnimating else {
                browser.closeSidePane(animated: false, cause: .user)
                await Task.yield()
                continue
            }
            // Turned around mid-way: closing from where it is.
            #expect(browser.closeSidePane(animated: true, cause: .user))
            if browser.sidePaneUI.isAnimating { caught = true; break }
        }
        try #require(caught, "an open turned into a close was caught in flight within 5 tries")
        #expect(browser.sidePaneUI.slideShield != nil, "a turned-around slide keeps the shield")
        browser.settleSidePane()
        #expect(browser.sidePaneUI.slideShield == nil, "its end takes the shield away")
    }

    // MARK: Helpers

    private static func segment(_ controller: SidePaneController, _ section: SidePaneSection) -> UIView? {
        guard let index = controller.picker.sections.firstIndex(of: section) else { return nil }
        let segments = (controller.picker.accessibilityElements ?? []).compactMap { $0 as? UIView }
        return segments.indices.contains(index) ? segments[index] : nil
    }

    /// The picker segment a hit-tested view is, or is inside.
    private static func owningSegment(of view: UIView?) -> UIView? {
        var current = view
        while let v = current {
            if v is SidePanePickerSegment { return v }
            current = v.superview
        }
        return nil
    }

    private static func makeBrowserInWindow() throws -> (BrowserViewController, UIWindow) {
        let database = try AppDatabase.inMemory()
        let stores = AppStores(database: { database }, profileData: ProfileDataLocation(directory: nil))
        let session = BrowserSession(database: { database }, stores: stores, tabStates: nil)
        let data = LiveAddressBarData()
        let sheets = FeatureSheets(addressBar: data)
        let browser = BrowserViewController(session: session, data: data, sheets: sheets, launch: .search, onLaunchReady: {})
        browser.loadViewIfNeeded()
        let frame = CGRect(x: 0, y: 0, width: 1194, height: 834)
        let window: BrowserWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = BrowserWindow(windowScene: scene)
            window.frame = frame
        } else {
            window = BrowserWindow(frame: frame)
        }
        browser.traitOverrides.horizontalSizeClass = .regular
        browser.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = browser
        window.isHidden = false
        browser.updateTraitsIfNeeded()
        browser.updateDuoLayout()
        browser.view.layoutIfNeeded()
        return (browser, window)
    }
}
#endif

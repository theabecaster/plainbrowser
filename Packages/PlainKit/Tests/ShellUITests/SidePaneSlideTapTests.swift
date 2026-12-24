#if canImport(UIKit)
import BrowserCore
@testable import ShellUI
@testable import Storage
import Testing
import UIKit

/// A touch on the side pane while it slides lands on what the eye sees there: the slide moves the
/// pane by its transform frame by frame (`placeSidePaneSlide`), and hit testing follows it. A
/// person's early tap on the drawn Reader opens Reader. (b91 iPad: a UI test's tap during the slide
/// opened Messages because XCUITest pressed a point it had read before the pane moved on.)
@MainActor
@Suite(.serialized) struct SidePaneSlideTapTests {
    @Test func aTouchMidSlideReachesTheSegmentAsDrawn() async throws {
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
        for section in [SidePaneSection.reader, .history] {
            let segment = try #require(Self.segment(controller, section))
            let drawn = segment.convert(CGPoint(x: segment.bounds.midX, y: segment.bounds.midY), to: window)
            #expect(Self.owningSegment(of: window.hitTest(drawn, with: nil)) === segment, "\(section) as drawn mid-slide")
        }

        // At rest, the same.
        browser.settleSidePane()
        #expect(!browser.sidePaneUI.isAnimating)
        let reader = try #require(Self.segment(controller, .reader))
        let rested = reader.convert(CGPoint(x: reader.bounds.midX, y: reader.bounds.midY), to: window)
        #expect(Self.owningSegment(of: window.hitTest(rested, with: nil)) === reader)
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

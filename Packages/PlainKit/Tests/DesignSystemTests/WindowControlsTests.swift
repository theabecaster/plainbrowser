#if canImport(UIKit)
@testable import DesignSystem
import Testing
import UIKit

/// An iPad window's controls and the top inset that clears them (`WindowControls`).
@MainActor
struct WindowControlsRuleTests {
    private func inset(clearTop: CGFloat = 53, left: CGFloat = 0, right: CGFloat = 0, iPad: Bool = true) -> CGFloat {
        WindowControls.topInset(safeTop: 10, clearTop: clearTop, leftReach: left, rightReach: right, hasControls: iPad, limit: 60)
    }

    /// The numbers an iPad mini's narrow window reports: 66 pt in from the controls' side, 9.5 pt
    /// from the other.
    @Test func anIPadWindowClearsItsControlsOnEitherSide() {
        #expect(inset(left: 66, right: 9.5) == 43)
        #expect(inset(left: 9.5, right: 66) == 43, "an iPad in Arabic or Hebrew")
        #expect(inset(clearTop: 90, left: 66) == 60, "never past the limit")
    }

    /// The tab sidebar at one edge clears only controls that are over it.
    @Test func onlyTheControlsSideCountsForAColumn() {
        func inset(left: CGFloat, right: CGFloat, onRight: Bool, iPad: Bool = true) -> CGFloat {
            WindowControls.topInset(
                safeTop: 10, clearTop: 53, leftReach: left, rightReach: right, hasControls: iPad, onRight: onRight, limit: 60
            )
        }
        #expect(inset(left: 66, right: 9.5, onRight: false) == 43)
        #expect(inset(left: 66, right: 9.5, onRight: true) == 0)
        #expect(inset(left: 9.5, right: 66, onRight: true) == 43, "an iPad in Arabic or Hebrew")
        #expect(inset(left: 9.5, right: 66, onRight: false) == 0)
        #expect(inset(left: 66, right: 9.5, onRight: false, iPad: false) == 0)
    }

    @Test func noCornerNoInset() {
        #expect(inset() == 0)
        #expect(inset(left: 9.5, right: 9.5) == 0, "both corners the same: the window's own rounding")
        #expect(inset(clearTop: 10, left: 66) == 0)
    }

    @Test func theDuosStatusItemsAreNotControls() {
        #expect(inset(right: 120, iPad: false) == 0)
        #expect(inset(left: 120, iPad: false) == 0)
    }

    /// The regions read in iPad windows (narrow-ipad and wide-ipad, 2026-12-25), and the Duo's, which stay.
    @Test func onlyAStatusBarTurnedOnItsSideIsDropped() {
        func turned(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, in view: CGFloat = 980) -> Bool {
            WindowControls.isTurnedStatusBar(CGRect(x: x, y: y, width: width, height: height), height: view)
        }
        #expect(turned(0, -52, 32, 1032), "440 x 980 on a 13-inch iPad, one way up")
        #expect(turned(408, 0, 32, 1032), "the other way up")
        #expect(turned(0, 0, 32, 1032, in: 1032), "a 13-inch iPad's full screen, one way up")
        #expect(turned(1344, 0, 32, 1032, in: 1032), "the other way up")
        #expect(turned(0, -380, 32, 1032, in: 652), "a short window lower down")
        #expect(!turned(0, 0, 1032, 32), "a status bar across the window")
        #expect(!turned(21, 43, 41, 22), "the window controls")
        #expect(!turned(43, 378, 22, 41), "the window controls, reported turned")
        #expect(!turned(382, 0, 84, 174, in: 678), "the Duo's side column")
        #expect(!turned(399.7, 29.3, 37, 37, in: 678), "the Duo's camera")
    }

    /// The window controls as reported in a 684 x 980 window after the iPad is turned over, and right.
    @Test func controlsLeftBehindByATurnGoBackToTheirCorner() {
        let window = CGSize(width: 684, height: 980)
        let controls = CGRect(x: 21, y: 43, width: 41, height: 22)
        #expect(WindowControls.turnedBack(CGRect(x: 622, y: 915, width: 41, height: 22), in: window) == controls)
        #expect(WindowControls.turnedBack(controls, in: window) == controls)
        let rightToLeft = CGRect(x: 622, y: 43, width: 41, height: 22)
        #expect(WindowControls.turnedBack(CGRect(x: 21, y: 915, width: 41, height: 22), in: window) == rightToLeft)
        #expect(WindowControls.turnedBack(rightToLeft, in: window) == rightToLeft)
        let across = CGRect(x: 0, y: 0, width: 1032, height: 32)
        #expect(WindowControls.turnedBack(across, in: window) == across, "the status bar")
    }

    /// What was added before never changes the answer: the rule reads the window, and a view
    /// controller's own inset does not reach it. Fed back until it would settle, it stays put.
    @Test func whatWasAddedNeverChangesTheAnswer() throws {
        let controller = UIViewController()
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow()
        }
        window.frame = CGRect(x: 0, y: 0, width: 392, height: 600)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        let safe = window.safeAreaInsets
        let clear = window.edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        let side = window.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal))
        let first = WindowControls.topInset(in: controller.view, limit: 60)
        for added in [first, 52, 0, 60, first] {
            controller.additionalSafeAreaInsets.top = added
            window.layoutIfNeeded()
            #expect(controller.view.safeAreaInsets.top == safe.top + added, "the view has the inset")
            #expect(window.safeAreaInsets == safe)
            #expect(window.edgeInsets(for: .safeArea(cornerAdaptation: .vertical)) == clear)
            #expect(window.edgeInsets(for: .safeArea(cornerAdaptation: .horizontal)) == side)
            #expect(WindowControls.topInset(in: controller.view, limit: 60) == first)
        }
    }
}
#endif

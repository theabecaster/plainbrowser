#if canImport(UIKit)
@testable import DesignSystem
import Testing
import UIKit

/// An iPad window's controls and the top inset that clears them (`WindowControls`).
@MainActor
struct WindowControlsRuleTests {
    private func inset(clearTop: CGFloat = 52, left: CGFloat = 0, right: CGFloat = 0, leftToRight: Bool = true) -> CGFloat {
        WindowControls.topInset(
            safeTop: 0, clearTop: clearTop, leftReach: left, rightReach: right, leftToRight: leftToRight, limit: 60
        )
    }

    @Test func theControlsCornerMovesTheTopDown() {
        #expect(inset(left: 76) == 52)
        #expect(inset(right: 76, leftToRight: false) == 52)
        // An app shown right to left on a left-to-right system: the controls stay on the left.
        #expect(inset(left: 76, leftToRight: false) == 52)
        #expect(inset(clearTop: 90, left: 76) == 60)
    }

    @Test func theStatusItemsCornerOrNoneDoesNot() {
        #expect(inset(right: 76) == 0)
        #expect(inset(left: 9.5, right: 9.5) == 0)
        #expect(inset() == 0)
        #expect(inset(clearTop: 0, left: 76) == 0)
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

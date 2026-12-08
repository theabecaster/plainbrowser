#if os(iOS)
import SwiftUI
import UIKit

/// Back by touch in a navigation stack that hides its bar (docs/research/gestures-audit.md).
///
/// UIKit turns off a navigation controller's swipe back while its bar is hidden, and Plain's
/// sheets hide it for their pinned header (`sheetTitle`), as Messages does for its own headers.
/// So the stack's two pop gestures, the leading edge (`interactivePopGestureRecognizer`) and the
/// full-width swipe (`interactiveContentPopGestureRecognizer`, iOS 26), get this delegate: they
/// begin wherever there is a screen to go back to and no transition runs, as with a visible bar.
/// Each stack keeps one, for as long as it lives.
@MainActor
public final class SwipeBack: NSObject, UIGestureRecognizerDelegate {
    private weak var navigation: UINavigationController?
    private static var key: UInt8 = 0

    private init(_ navigation: UINavigationController) {
        self.navigation = navigation
    }

    /// Gives `navigation`'s pop gestures their swipe back again. Repeat calls are free.
    public static func keep(_ navigation: UINavigationController) {
        let keeper: SwipeBack
        if let existing = objc_getAssociatedObject(navigation, &key) as? SwipeBack {
            keeper = existing
        } else {
            keeper = SwipeBack(navigation)
            objc_setAssociatedObject(navigation, &key, keeper, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        for pop in [navigation.interactivePopGestureRecognizer, navigation.interactiveContentPopGestureRecognizer] {
            guard let pop, pop.delegate !== keeper else { continue }
            pop.delegate = keeper
            pop.isEnabled = true
        }
    }

    /// The rule both pops follow: a screen to go back to, and none arriving or leaving.
    public static func mayPop(_ navigation: UINavigationController) -> Bool {
        navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let navigation else { return false }
        return Self.mayPop(navigation)
    }

    /// A touch the top screen keeps for its own swipe (a message's reply) never reaches the
    /// full-width pop; every other touch does, and Back follows it with no wait. The edge pop is
    /// never asked: the edge always goes back.
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let navigation, gestureRecognizer === navigation.interactiveContentPopGestureRecognizer,
              let content = navigation.topViewController as? SwipeBackContent else { return true }
        return !content.keepsContentSwipe(for: touch)
    }

    /// The edge goes to the edge pop: the full-width swipe waits for it to fail.
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer
    ) -> Bool {
        guard let navigation else { return false }
        return gestureRecognizer === navigation.interactiveContentPopGestureRecognizer
            && other === navigation.interactivePopGestureRecognizer
    }
}

/// A screen with its own swipe toward the trailing edge on some of its content (a conversation's
/// reply on a message): the full-width swipe back leaves those touches to it (`SwipeBack`).
@MainActor
protocol SwipeBackContent: AnyObject {
    /// Whether the swipe that starts with `touch` is the screen's, not Back's. Asked as the finger
    /// comes down, so it must be cheap (frames only).
    func keepsContentSwipe(for touch: UITouch) -> Bool
}

extension View {
    /// The swipe back for the stack this screen is in, while its bar is hidden (`SwipeBack`).
    func keepsSwipeBack() -> some View {
        background { SwipeBackProbe().frame(width: 0, height: 0).accessibilityHidden(true) }
    }
}

/// A zero-size view that finds its navigation controller once it is in a window.
private struct SwipeBackProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var responder: UIResponder? = self
            while let current = responder {
                if let navigation = current as? UINavigationController {
                    SwipeBack.keep(navigation)
                    return
                }
                responder = current.next
            }
        }
    }
}
#endif

#if os(iOS)
import BrowserCore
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
    private weak var contentPop: UIGestureRecognizer?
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
        keeper.contentPop = navigation.interactiveContentPopGestureRecognizer
        keeper.placeContentPop()
    }

    /// A screen of `navigation`'s stack came or went, or its width changed: the full-width
    /// pop goes where it belongs now.
    static func place(_ navigation: UINavigationController) {
        (objc_getAssociatedObject(navigation, &key) as? SwipeBack)?.placeContentPop()
    }

    /// The stack is gone and the sheet may stay: its pop leaves the sheet's container too.
    isolated deinit {
        if let contentPop, navigation == nil { contentPop.view?.removeGestureRecognizer(contentPop) }
    }

    /// Where the full-width pop listens. In a compact width a sheet can stand a few points in from
    /// the screen's edge (the closed iPhone Duo: 8 pt), and a finger coming in over the glass edge
    /// lands beside the card. UIKit takes that swipe only when the presented controller is itself
    /// the navigation controller; a SwiftUI stack is a child of its host, so the swipe was lost.
    /// There the full-width pop moves to the sheet's container, which has the strip beside the card
    /// too (`shouldReceive` keeps it to that strip). Not the edge pop: on the container it begins
    /// only within some 4 pt of the screen's edge, and the rest of the strip stayed dead. In a
    /// regular width the card is centered, far from the edge, and the pop is on the stack's own
    /// view, as it is again once the sheet has closed.
    func placeContentPop() {
        guard let navigation else { return }
        var presented: UIViewController = navigation
        while let parent = presented.parent { presented = parent }
        let isSheetsChild = presented !== navigation && presented.presentingViewController != nil
        placeContentPop(sheet: isSheetsChild ? presented.presentationController?.containerView : nil)
    }

    /// `sheet` is the container of the sheet the stack is a child in, nil when there is none.
    func placeContentPop(sheet: UIView?) {
        guard let navigation, let pop = navigation.interactiveContentPopGestureRecognizer else { return }
        // The window's width, not the stack's: a form sheet stays compact inside a wide window.
        let isCompact = navigation.view.window?.traitCollection.horizontalSizeClass == .compact
        let place: UIView = isCompact ? sheet ?? navigation.view : navigation.view
        if pop.view !== place { place.addGestureRecognizer(pop) }
    }

    /// Whether a touch at `point` is on the sheet's card, or beside it within the strip a sheet
    /// leaves at the screen's edge.
    nonisolated static func takesTouch(at point: CGPoint, card: CGRect) -> Bool {
        card.insetBy(dx: -FixedChoices.sheetEdgeSwipeReach, dy: 0).contains(point)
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
    /// never asked: the edge always goes back. On a sheet's container the full-width pop takes the
    /// card and the strip beside it only (`placeContentPop`).
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let navigation, gestureRecognizer === navigation.interactiveContentPopGestureRecognizer else { return true }
        if let place = gestureRecognizer.view, let card = navigation.view, place !== card,
           !Self.takesTouch(at: touch.location(in: place), card: card.convert(card.bounds, to: place)) { return false }
        guard let content = navigation.topViewController as? SwipeBackContent else { return true }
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
struct SwipeBackProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> ProbeView { ProbeView() }
    func updateUIView(_ view: ProbeView, context: Context) {}

    final class ProbeView: UIView {
        private weak var navigation: UINavigationController?
        private weak var watched: UIWindow?
        private var widthChange: (any UITraitChangeRegistration)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            watchWidth()
            keep()
        }

        /// Folding or unfolding moves the card to the screen's edge or away from it. Only the
        /// window's width tells: the sheet's own can stay compact.
        private func watchWidth() {
            guard window !== watched else { return }
            if let widthChange { watched?.unregisterForTraitChanges(widthChange) }
            watched = window
            widthChange = window?.registerForTraitChanges([UITraitHorizontalSizeClass.self]) { [weak self] (_: UIWindow, _: UITraitCollection) in
                self?.keep()
            }
        }

        private func keep() {
            guard window != nil else {
                if let navigation { SwipeBack.place(navigation) }
                return
            }
            var responder: UIResponder? = self
            while let current = responder {
                if let navigation = current as? UINavigationController {
                    self.navigation = navigation
                    SwipeBack.keep(navigation)
                    return
                }
                responder = current.next
            }
        }
    }
}
#endif

#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Hears of each touch before UIKit picks the view the touch goes to, so anything Plain shows on its own over the page can get out of
/// the way in that frame. It changes nothing about where a touch goes.
final class BrowserRootView: UIView {
    var touchLanding: (() -> Void)?

    struct Lessons: OptionSet {
        let rawValue: Int
        static let swipeUp = Lessons(rawValue: 1), dip = Lessons(rawValue: 2)
    }

    /// Empty, every hit test costs this one check.
    var lessons: Lessons = []

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !lessons.isEmpty, event?.type == .touches { touchLanding?() }
        return super.hitTest(point, with: event)
    }
}

/// Knows whether a finger is anywhere on the browser's screen. It only watches: it never recognizes, delays or takes a touch.
final class ScreenTouchTracker: UIGestureRecognizer, UIGestureRecognizerDelegate, TouchWatching {
    private var touches = Set<UITouch>()
    var isDown: Bool { !touches.isEmpty }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        self.touches.formUnion(touches)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ ended: Set<UITouch>) {
        touches.subtract(ended)
        // Back to possible for the next touch.
        if touches.isEmpty { state = .failed }
    }

    override func reset() {
        super.reset()
        touches.removeAll()
    }
}
#endif

#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The browser's own view. It hears of each touch before UIKit picks the view the touch goes to,
/// so anything Plain shows on its own over the page (the taught swipe up) can get out of the way
/// in that frame and leave the touch to what is under it at rest (`SwitcherHint.touchLanding`).
/// It changes nothing about where a touch goes.
final class BrowserRootView: UIView {
    var touchLanding: (() -> Void)?
    /// On only while something of that kind is waiting or on screen (`SwitcherHint`). Off, every
    /// hit test costs this one bool check and nothing else: no call, no allocation.
    var watchesTouches = false

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if watchesTouches, event?.type == .touches { touchLanding?() }
        return super.hitTest(point, with: event)
    }
}

/// Knows whether a finger is anywhere on the browser's screen. It only watches: it never
/// recognizes, never delays a touch and never takes one from the page, a button or a gesture.
final class ScreenTouchTracker: UIGestureRecognizer, UIGestureRecognizerDelegate, TouchWatching {
    private var touches = Set<UITouch>()
    /// A finger landed, and the last one lifted (frameless's icon waits for a pause).
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?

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
        onDown?()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ ended: Set<UITouch>) {
        touches.subtract(ended)
        // Nothing to recognize: back to possible for the next touch.
        if touches.isEmpty {
            state = .failed
            onUp?()
        }
    }

    override func reset() {
        super.reset()
        touches.removeAll()
    }
}
#endif

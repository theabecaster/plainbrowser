#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Sees a finger come down on the history and the last one lift, whether or not the touch becomes
/// a drag, a tap, a swipe or a menu. UIKit's own drag begins only some way into the move; until it
/// does, the conversation knows nothing of the finger, and a message coming in moved the history
/// under it (Codex review on 32adceb57). It never recognizes, never cancels or delays a touch, and
/// no other gesture stops it seeing the lift.
final class ChatTouchWatch: UIGestureRecognizer {
    var onDown: (() -> Void)?
    var onUp: (() -> Void)?
    private var down = false

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !down else { return }
        down = true
        onDown?()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches, event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lifted(touches, event) }

    /// The last finger is off: the watch is done with this touch.
    private func lifted(_ touches: Set<UITouch>, _ event: UIEvent) {
        let left = event.touches(for: self)?.filter { !touches.contains($0) && $0.phase != .ended && $0.phase != .cancelled }
        guard left?.isEmpty ?? true else { return }
        state = .failed
    }

    override func reset() {
        super.reset()
        guard down else { return }
        down = false
        onUp?()
    }
}
#endif

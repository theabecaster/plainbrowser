#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Sees a finger come down on the history and the last one lift, whatever the touch becomes.
/// UIKit's drag begins only some way into the move; until then an incoming message would move the
/// history under the finger. It never recognizes, and never cancels or delays a touch.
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

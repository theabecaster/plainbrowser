#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Watches touches on the side pane while the search sheet is open so one tap on the pane closes
/// the sheet and reaches the pane's control in the same tap. It never prevents, delays or cancels
/// any touch or gesture in the pane (swipe, divider, list swipes, scrolling, text view taps), and
/// fails at once in `touchesBegan` when the search sheet is closed.
final class SidePaneTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    /// True while the search sheet is open and a pane touch should be tracked.
    var shouldTrack: () -> Bool = { false }
    /// Called once when a tracked touch begins on the pane while searching.
    var onBegin: () -> Void = {}
    /// Called if a tracked touch cancels or resets without recognizing.
    var onCancel: () -> Void = {}

    private var isTracking = false
    private var didRecognize = false
    private var touchCount = 0

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool { true }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if !isTracking {
            guard shouldTrack() else {
                state = .failed
                return
            }
            isTracking = true
            didRecognize = false
            onBegin()
        }
        touchCount += touches.count
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        touchCount = max(0, touchCount - touches.count)
        guard isTracking, touchCount == 0 else { return }
        didRecognize = true
        state = .recognized
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        touchCount = max(0, touchCount - touches.count)
        guard touchCount == 0 else { return }
        if isTracking {
            isTracking = false
            onCancel()
        }
        // Discrete gesture still in `.possible`: UIKit expects `.failed` there, `.cancelled` only
        // from an active state.
        state = state == .possible ? .failed : .cancelled
    }

    override func reset() {
        super.reset()
        if isTracking, !didRecognize { onCancel() }
        isTracking = false
        didRecognize = false
        touchCount = 0
    }
}
#endif

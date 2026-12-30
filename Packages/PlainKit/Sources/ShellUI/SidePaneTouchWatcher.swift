#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Watches touches on the side pane while the search sheet is open, so one tap closes the sheet and reaches the pane's control. A touch on
/// an editable text input waits for the lift, so that input can take the keys without dropping the keyboard. It never prevents, delays or
/// cancels a touch.
final class SidePaneTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var shouldTrack: () -> Bool = { false }
    var onTextInputBegin: (UIView) -> Void = { _ in }
    /// The watcher does not track further.
    var onNonTextBegin: () -> Void = {}
    var onCancel: () -> Void = {}

    private(set) weak var trackedTextInput: UIView?
    /// A touch on a control is tracked to its lift, and the sheet closes just after the control acts: closing
    /// earlier takes the keyboard away under the finger, the pane lays out again, and a control that moves with it
    /// sees its touch end outside and does nothing.
    var onControlLift: () -> Void = {}
    private var trackingControl = false
    private var isTracking = false
    private var didRecognize = false
    private var touchCount = 0

    static func editableTextInput(for view: UIView?) -> UIView? {
        var current = view
        while let candidate = current {
            if let textView = candidate as? UITextView {
                if textView.isEditable, textView.isUserInteractionEnabled { return textView }
            } else if let textField = candidate as? UITextField {
                if textField.isEnabled, textField.isUserInteractionEnabled { return textField }
            }
            current = candidate.superview
        }
        return nil
    }

    static func isTextInput(_ view: UIView?) -> Bool {
        editableTextInput(for: view) != nil
    }

    static func isControl(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if let control = candidate as? UIControl { return control.isEnabled }
            current = candidate.superview
        }
        return false
    }

    /// The first editable text input, only when every view in `views` is one: in a mixed batch the tapped control
    /// closes the sheet and acts at once.
    private static func editableTextInput(in views: [UIView?]) -> UIView? {
        var firstInput: UIView?
        for view in views {
            guard let input = editableTextInput(for: view) else { return nil }
            if firstInput == nil { firstInput = input }
        }
        return firstInput
    }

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

    /// True while tracking a touch until its lift; false when the gesture should fail.
    @discardableResult
    func began(on views: [UIView?]) -> Bool {
        let textInput = Self.editableTextInput(in: views)
        if !isTracking {
            guard shouldTrack() else { return false }
            guard let textInput else {
                if views.count == 1, Self.isControl(views[0]) {
                    // Closed at the lift (`onControlLift`), before the control's own action.
                    isTracking = true
                    trackingControl = true
                    didRecognize = false
                    touchCount += 1
                    return true
                }
                onNonTextBegin()
                return false
            }
            isTracking = true
            didRecognize = false
            trackedTextInput = textInput
            onTextInputBegin(textInput)
        } else if textInput == nil, shouldTrack() {
            isTracking = false
            trackingControl = false
            trackedTextInput = nil
            touchCount = 0
            onNonTextBegin()
            return false
        }
        touchCount += views.count
        return true
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if !began(on: touches.map(\.view)) {
            state = .failed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        touchCount = max(0, touchCount - touches.count)
        guard isTracking, touchCount == 0 else { return }
        if trackingControl {
            // Recognizers see the lift before the control does: the sheet closes on the main loop's next turn.
            liftControl()
            state = .failed
            return
        }
        didRecognize = true
        trackedTextInput = nil
        state = .recognized
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        touchCount = max(0, touchCount - touches.count)
        guard touchCount == 0 else { return }
        if isTracking {
            isTracking = false
            trackedTextInput = nil
            if trackingControl {
                // A drag that became a scroll: no tap, the sheet stays.
                trackingControl = false
            } else {
                onCancel()
            }
        }
        // UIKit expects `.failed` from `.possible`, `.cancelled` only from an active state.
        state = state == .possible ? .failed : .cancelled
    }

    private func liftControl() {
        trackingControl = false
        isTracking = false
        touchCount = 0
        guard shouldTrack() else { return }
        let lift = onControlLift
        DispatchQueue.main.async { lift() }
    }

    #if DEBUG
    /// For tests that route a touch without a `UITouch` (`-PlainSheetPaneTapAfter`).
    func debugLiftControl() {
        guard trackingControl else { return }
        liftControl()
    }
    #endif

    override func reset() {
        super.reset()
        if isTracking, !didRecognize, !trackingControl { onCancel() }
        trackingControl = false
        isTracking = false
        didRecognize = false
        touchCount = 0
        trackedTextInput = nil
    }
}
#endif

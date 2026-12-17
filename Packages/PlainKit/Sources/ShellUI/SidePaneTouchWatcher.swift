#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Watches touches on the side pane while the search sheet is open so one tap on the pane closes
/// the sheet and reaches the pane's control in the same tap. Non-text touches close the sheet on
/// touch-down so pane controls checking editing state can act; touches on an editable text input
/// wait for lift so that input can take first responder without dropping the keyboard. It never
/// prevents, delays or cancels any touch or gesture in the pane, and fails at once when the search
/// sheet is closed.
final class SidePaneTouchWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    /// True while the search sheet is open and a pane touch should be handled.
    var shouldTrack: () -> Bool = { false }
    /// Called when the first touch begins on an editable text input in the pane while searching.
    var onTextInputBegin: (UIView) -> Void = { _ in }
    /// Called when a touch begins on a non-text view in the pane while searching: the shell closes
    /// the sheet at once and the watcher does not track further.
    var onNonTextBegin: () -> Void = {}
    /// Called if a tracked text-input touch cancels or resets without recognizing.
    var onCancel: () -> Void = {}

    /// The editable text input this gesture is currently tracking until lift, if any.
    private(set) weak var trackedTextInput: UIView?
    /// A touch on a control (a button, a segment) is tracked to its lift too, and the sheet closes
    /// just after the control acts: closing at touch-down (or at the lift, before the control)
    /// took the keyboard away under the finger, the pane laid out again, and a control that moved
    /// with it (Start Fresh, centred in the empty list) saw its touch end outside and did nothing
    /// (ship-gaps-2, 2026-12-16).
    var onControlLift: () -> Void = {}
    private var trackingControl = false
    private var isTracking = false
    private var didRecognize = false
    private var touchCount = 0

    /// The editable `UITextView` or `UITextField` at or enclosing `view`, if any.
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

    /// True when `view` is (or lies inside) an editable `UITextView` or `UITextField`.
    static func isTextInput(_ view: UIView?) -> Bool {
        editableTextInput(for: view) != nil
    }

    /// True when `view` is (or lies inside) an enabled `UIControl`.
    static func isControl(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if let control = candidate as? UIControl { return control.isEnabled }
            current = candidate.superview
        }
        return false
    }

    /// Returns the first editable text input only when every view in `views` is one; a mixed batch
    /// with any non-text view returns nil so a tapped control can close the sheet and act at once.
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

    /// Handles a touch-down batch on `views`. Returns true while tracking a text-input touch until
    /// lift; returns false when the gesture should fail (not searching, or a non-text touch closed
    /// the sheet).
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
            // Gesture recognizers see the lift before the control does, so the sheet closes just
            // after it, on the next turn of the main loop: closed here, the keyboard left at once,
            // the pane laid out again under the finger, and a control that moved with it (Start
            // Fresh, centred above the keyboard) saw its touch end outside and did nothing
            // (ship-gaps-2, 2026-12-16). The control acts first, where the finger left it.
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
        // Discrete gesture still in `.possible`: UIKit expects `.failed` there, `.cancelled` only
        // from an active state.
        state = state == .possible ? .failed : .cancelled
    }

    /// The tracked control's touch lifted: the search closes on the next turn of the main loop,
    /// after the control's own action (`touchesEnded`).
    private func liftControl() {
        trackingControl = false
        isTracking = false
        touchCount = 0
        guard shouldTrack() else { return }
        let lift = onControlLift
        DispatchQueue.main.async { lift() }
    }

    #if DEBUG
    /// The lift of a control touch begun with `began(on:)`, for scripts and tests that route a
    /// touch without a `UITouch` (`-PlainSheetPaneTapAfter`).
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

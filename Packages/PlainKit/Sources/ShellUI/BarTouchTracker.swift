#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Knows whether a finger is on the phone bar (the pill or a capsule), so a change of the bar's
/// shape can wait for the lift: Forward joining or leaving Back's capsule moves the pill's end,
/// and nothing may change width under a touch (docs/research/phone-bar.md). It only watches: it
/// never recognizes, never takes a touch from a button, a menu or the bar's swipes, and no other
/// recognizer can end it early.
final class BarTouchTracker: UIGestureRecognizer, UIGestureRecognizerDelegate {
    /// The views whose touches count.
    var tracked: [UIView] = []
    /// Which touches count, where they are not a tracked view's (the grabber's zone over the page,
    /// whose touches belong to the page's views). Nil: the tracked views decide.
    var accepts: ((UITouch) -> Bool)?
    /// The last finger lifted (or its touch was cancelled: a menu took it).
    var onLift: (() -> Void)?
    /// The first finger came down, and moved: the swipe up's first points (`TabSwipe.preLift`).
    var onDown: ((UITouch) -> Void)?
    var onMove: ((UITouch) -> Void)?
    private var touches = Set<UITouch>()

    var isDown: Bool { !touches.isEmpty }

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if let accepts { return accepts(touch) }
        guard let view = touch.view else { return false }
        return tracked.contains { view.isDescendant(of: $0) }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let first = self.touches.isEmpty
        if first { BarLog.record("down") }
        self.touches.formUnion(touches)
        if first, self.touches.count == 1, let touch = touches.first { onDown?(touch) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        // One finger only: the swipe up is a one-finger gesture.
        guard self.touches.count == 1, let touch = touches.first else { return }
        onMove?(touch)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }

    private func lift(_ ended: Set<UITouch>) {
        touches.subtract(ended)
        guard touches.isEmpty else { return }
        // Nothing to recognize: back to possible for the next touch.
        state = .failed
        onLift?()
    }

    override func reset() {
        super.reset()
        let wasDown = isDown
        touches.removeAll()
        if wasDown { onLift?() }
    }
}
#endif

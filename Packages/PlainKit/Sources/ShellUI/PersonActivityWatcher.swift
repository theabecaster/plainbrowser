#if canImport(UIKit)
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Counts what the person starts in a window, so a mention row's tap waiting meanwhile gives way
/// (docs/research/comment-mentions-design.md §3): a tap or a press anywhere in the window, a sheet
/// included, and a drag outside a page (the bar's swipes, a sheet pulled down). A page's own
/// scroll, zoom and edge swipe are reading, not starting something; the pool counts the swipe's
/// Back or Forward. Like `BarTouchTracker` it only watches: it never recognizes, never takes a
/// touch from anything, and nothing can end it early.
final class PersonActivityWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate {
    /// A touch that ended this far from where it began is a drag (points).
    static let slop: CGFloat = 10

    /// Called once for each lift of a touch that counts.
    var onAction: (() -> Void)?
    private var starts: [ObjectIdentifier: (point: CGPoint, inPage: Bool)] = [:]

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
        for touch in touches {
            let inPage = touch.view.map { view in sequence(first: view, next: \.superview).contains { $0 is WKWebView } } ?? false
            starts[ObjectIdentifier(touch)] = (touch.location(in: nil), inPage)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        var counts = false
        for touch in touches {
            guard let start = starts.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
            let end = touch.location(in: nil)
            let moved = hypot(end.x - start.point.x, end.y - start.point.y) > Self.slop
            if !moved || !start.inPage { counts = true }
        }
        if counts { onAction?() }
        settle()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches { starts[ObjectIdentifier(touch)] = nil }
        settle()
    }

    /// Every finger lifted: nothing to recognize, back to possible for the next touch.
    private func settle() {
        guard starts.isEmpty else { return }
        state = .failed
    }

    override func reset() {
        super.reset()
        starts.removeAll()
    }
}
#endif

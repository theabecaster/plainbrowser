#if canImport(UIKit)
import FeatureUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Counts what the person starts in a window, so a mention row's tap waiting meanwhile gives way: a tap or a press anywhere, a drag outside
/// a page, a key going down and an edit in any field. A page's own scroll, zoom and edge swipe are reading; the pool counts the swipe's
/// Back or Forward. It only watches: it never recognizes or takes a touch, and nothing can end it early.
final class PersonActivityWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate, TouchWatching {
    /// A touch that ended this far from where it began is a drag (points).
    static let slop: CGFloat = 10

    var onAction: (() -> Void)?
    private var starts: [ObjectIdentifier: (point: CGPoint, inPage: Bool)] = [:]

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
        // UIKit posts these for the person's edits only, never for `text` set in code.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(textChanged(_:)), name: UITextField.textDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(textChanged(_:)), name: UITextView.textDidChangeNotification, object: nil)
    }

    /// Its touches here, its keys through the window when it is a browser window.
    func watch(_ window: UIWindow) {
        window.addGestureRecognizer(self)
        (window as? BrowserWindow)?.activityWatcher = self
    }

    /// From `BrowserWindow.sendEvent`. Only a key going down counts: the key that made the tap lifts after it.
    func notePresses(_ event: UIPressesEvent) {
        guard event.allPresses.contains(where: { $0.phase == .began }) else { return }
        onAction?()
    }

    /// Plain's own changes do not count (`OwnTextEdit`).
    @objc private func textChanged(_ note: NSNotification) {
        guard !OwnTextEdit.isRunning, let window = view, let field = note.object as? UIView, field.window === window else { return }
        onAction?()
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

    /// Back to possible for the next touch.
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

#if canImport(UIKit)
import FeatureUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Counts what the person starts in a window, so a mention row's tap waiting meanwhile gives way
/// (docs/research/comment-mentions-design.md §3): a tap or a press anywhere in the window, a sheet
/// included, and a drag outside a page (the bar's swipes, a sheet pulled down). A page's own
/// scroll, zoom and edge swipe are reading, not starting something; the pool counts the swipe's
/// Back or Forward. A key going down (`BrowserWindow` hands each press to `notePresses`, whatever
/// has the keys: a field, a page, a sheet) and an edit the person makes in any field of the window
/// (typed on either keyboard, pasted, dictated) count too, so no feature has to remember to. Like
/// `BarTouchTracker` it only watches: it never recognizes, never takes a touch from anything, and
/// nothing can end it early.
final class PersonActivityWatcher: UIGestureRecognizer, UIGestureRecognizerDelegate, TouchWatching {
    /// A touch that ended this far from where it began is a drag (points).
    static let slop: CGFloat = 10

    /// Called once for each lift of a touch that counts, each key event with a key going down, and
    /// each edit of the person's.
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

    /// Watches `window`: its touches here, its keys through the window when it is a browser window.
    func watch(_ window: UIWindow) {
        window.addGestureRecognizer(self)
        (window as? BrowserWindow)?.activityWatcher = self
    }

    /// A key event reached the window (`BrowserWindow.sendEvent`), before anything in it handles
    /// it. A key going down counts; its release does not (the key that made the tap lifts after).
    func notePresses(_ event: UIPressesEvent) {
        guard event.allPresses.contains(where: { $0.phase == .began }) else { return }
        onAction?()
    }

    /// The person changed a field's text in this window (`OwnTextEdit`: Plain's changes do not count).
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

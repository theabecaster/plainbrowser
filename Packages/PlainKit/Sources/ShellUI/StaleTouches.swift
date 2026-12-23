#if canImport(UIKit)
import BrowserCore
import OSLog
import PerfSignposts
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// A recognizer of Plain's that only watches touches and keeps its own count of them. A touch
/// whose end it never hears of would stay in that count for ever.
protocol TouchWatching: UIGestureRecognizer {}

extension TouchWatching {
    /// Forgets every touch. The watcher's own `reset()` empties its count, and is called here too:
    /// UIKit calls it only for a recognizer it knows has touches.
    func letGo() {
        cancelTouches()
        reset()
    }
}

/// Lets go of touches whose end never came. A gesture that began
/// and never hears its touch end stays active, and UIKit lets no other gesture under the same view
/// begin: one stuck swipe on the browser's view stops every scroll and tap of the page. Leaving the app
/// does not end it (docs/decisions.md, "Touches whose end never comes").
///
/// Off the screen no finger is on Plain, so whatever still holds one then is stale. Turning a
/// recognizer off and on is UIKit's own way to cancel it: it takes its cancelled path and is ready
/// for the next touch.
@MainActor
enum StaleTouches {
    private static let logger = Logger(subsystem: Signposts.subsystem, category: "gestures")

    /// Resets every recognizer in `window` that is still in a gesture or holds a touch, and every
    /// watcher. Call it only while the window's scene is in the background or on its way back.
    /// - Returns: the stuck ones it reset, the watchers left out.
    @discardableResult
    static func drop(in window: UIWindow) -> [UIGestureRecognizer] {
        // Collected first: a cancelled gesture's handler may change the views.
        var stuck: [UIGestureRecognizer] = []
        var watchers: [any TouchWatching] = []
        var views: [UIView] = [window]
        while let view = views.popLast() {
            for recognizer in view.gestureRecognizers ?? [] where recognizer.isEnabled {
                if let watcher = recognizer as? any TouchWatching {
                    watchers.append(watcher)
                } else if isStuck(recognizer) {
                    stuck.append(recognizer)
                }
            }
            views.append(contentsOf: view.subviews)
        }
        (window as? BrowserWindow)?.forgetFingers()
        watchers.forEach { $0.letGo() }
        for recognizer in stuck {
            logger.notice("stale gesture reset: \(describe(recognizer), privacy: .public)")
            recognizer.cancelTouches()
        }
        return stuck
    }

    /// The last line written, so a freeze writes one and not one for every touch in it.
    private static var lastLine: String?

    /// A finger comes down (`BrowserWindow.sendEvent`, before any gesture hears of it): writes one
    /// line when an older touch still holds something, so the next freeze names its cause. It only
    /// looks, at the views under the finger. Kinds of gestures and views, never a page or a text.
    static func noteHeld(at event: UIEvent) {
        guard let touches = event.allTouches, let down = touches.first(where: { $0.phase == .began }) else { return }
        let older = touches.filter { $0.phase != .began && $0.phase != .ended && $0.phase != .cancelled }
        let silence = older.map { event.timestamp - $0.timestamp }.max()
        var held: [UIGestureRecognizer] = []
        if older.isEmpty || (silence ?? 0) > silentTouch {
            held = heldGestures(over: down.view)
        }
        let line = heldLine(held, silence: silence)
        defer { lastLine = line }
        guard let line, line != lastLine else { return }
        logger.notice("\(line, privacy: .public)")
        #if DEBUG
        TestIsolation.note("heldTouch")
        #endif
    }

    /// A finger this long without a move or a lift, while another comes down, is worth a line. A
    /// thumb at rest can do that too, so nothing is reset for it.
    private static let silentTouch: TimeInterval = 10

    /// The gestures on `view` and the views it is in that an older touch still holds: in a gesture, or
    /// over but waiting for that touch's end. A trackpad's scroll or pinch is in a gesture with no
    /// touch at all: the line's `touches 0` tells it apart.
    static func heldGestures(over view: UIView?) -> [UIGestureRecognizer] {
        guard let view else { return [] }
        return sequence(first: view, next: \.superview).flatMap { $0.gestureRecognizers ?? [] }.filter {
            $0.isEnabled && !($0 is UIHoverGestureRecognizer) && !($0 is any TouchWatching)
                && ($0.state == .began || $0.state == .changed || ($0.state != .possible && $0.numberOfTouches > 0))
        }
    }

    /// The line for `held` and the older finger's `silence`; nil when there is nothing to tell. The
    /// active ones come first, then the rest, at most `lineLimit` in all.
    static func heldLine(_ held: [UIGestureRecognizer], silence: TimeInterval?) -> String? {
        let finger = silence.flatMap { $0 > silentTouch ? "an older finger silent for over \(Int(silentTouch)) s" : nil }
        guard finger != nil || !held.isEmpty else { return nil }
        let active = held.filter { $0.state == .began || $0.state == .changed }
        let rest = held.filter { $0.state != .began && $0.state != .changed }
        let names = (active + rest).prefix(lineLimit).map(describe)
        return "touch down over a held touch: \(finger ?? "no older finger"); "
            + (names.isEmpty ? "no gesture held" : "\(held.count) held: " + names.joined(separator: "; "))
    }

    private static let lineLimit = 8

    private static func describe(_ recognizer: UIGestureRecognizer) -> String {
        let name = recognizer.name.map { " \"\($0)\"" } ?? ""
        let view = recognizer.view.map { String(describing: type(of: $0)) } ?? "-"
        return "\(type(of: recognizer))\(name) on \(view), state \(recognizer.state.rawValue), touches \(recognizer.numberOfTouches)"
    }

    /// A pointer's hover is no touch, and is left alone.
    private static func isStuck(_ recognizer: UIGestureRecognizer) -> Bool {
        guard !(recognizer is UIHoverGestureRecognizer) else { return false }
        return recognizer.state == .began || recognizer.state == .changed || recognizer.numberOfTouches > 0
    }
}

extension UIGestureRecognizer {
    /// Drops every touch the recognizer has, as UIKit documents it: disabled, then enabled again.
    func cancelTouches() {
        guard isEnabled else { return }
        isEnabled = false
        isEnabled = true
    }
}
#endif

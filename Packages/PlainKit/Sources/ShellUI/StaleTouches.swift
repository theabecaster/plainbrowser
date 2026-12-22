#if canImport(UIKit)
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

/// Lets go of touches whose end never came (owner, 2026-12-17 and 12-22, iPhone Duo: after a fold
/// and a lock no page scrolled or took a tap, in any tab, until a restart). A gesture that began
/// and never hears its touch end stays active, and UIKit lets no other gesture under the same view
/// begin: one stuck edge swipe on the browser's view stops every scroll and tap in every tab and in
/// Messages, while buttons, which are not gestures, still work. Leaving the app does not end it.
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
            logger.notice("stale gesture reset: \(String(describing: type(of: recognizer)), privacy: .public) on \(recognizer.view.map { String(describing: type(of: $0)) } ?? "-", privacy: .public), state \(recognizer.state.rawValue)")
            recognizer.cancelTouches()
        }
        return stuck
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

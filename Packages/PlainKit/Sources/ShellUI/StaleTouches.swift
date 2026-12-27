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
/// Off the screen no finger is on Plain, so whatever still holds one then is stale (`drop`). On the
/// screen it is once a new finger comes down and iOS knows of no other (`touchesBegan`). Turning a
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
    /// line when an older touch still holds something, so the next freeze names its cause (kinds of
    /// gestures and views, never a page or a text), and frees what no finger can be behind.
    ///
    /// That is only the clear case: a finger went without its end, and every touch iOS knows of comes
    /// down now and is a finger's, so a scroll, swipe or pinch still active with a touch has the lost
    /// one. After a lift the window did hear of, a gesture still active is only on its way to its end:
    /// UIKit does not say when it gets there, and a reset would take a quick scroll's glide. An older finger,
    /// however long silent, may be a thumb at rest, and a pointer or a Pencil may come in events of its
    /// own: with either about, only the line.
    /// - Parameter known: the touches on `window`, this event's included.
    static func touchesBegan(in event: UIEvent, of window: UIWindow, known: WindowTouches) {
        guard let found = held(at: event, of: window) else { return }
        note(heldLine(found.gestures, silence: found.silence))
        let leftBehind = found.gestures.filter(isLeftBehind)
        guard !leftBehind.isEmpty, found.silence == nil, known.hasLostFinger, !known.hasOthers,
              event.allTouches?.allSatisfy({ $0.type == .direct }) == true, !trackpadIsMoving(window) else { return }
        // Asked again: one's cancelled path may turn another off.
        for recognizer in leftBehind where isLeftBehind(recognizer) {
            logger.notice("stale gesture reset: \(describe(recognizer), privacy: .public)")
            recognizer.cancelTouches()
        }
    }

    /// Active, with a touch. Other kinds are left alone: the system's drag may go on under a finger
    /// the app no longer hears of.
    private static func isLeftBehind(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer.isEnabled && (recognizer is UIPanGestureRecognizer || recognizer is UIPinchGestureRecognizer)
            && (recognizer.state == .began || recognizer.state == .changed) && recognizer.numberOfTouches > 0
    }

    /// A trackpad's scroll, pinch or turn is under way in `window`: active without a touch. Looks at
    /// the whole window, so it is asked last, when something is left behind.
    private static func trackpadIsMoving(_ window: UIWindow) -> Bool {
        var views: [UIView] = [window]
        while let view = views.popLast() {
            for recognizer in view.gestureRecognizers ?? [] where recognizer.isEnabled && recognizer.numberOfTouches == 0 {
                guard recognizer is UIPanGestureRecognizer || recognizer is UIPinchGestureRecognizer
                    || recognizer is UIRotationGestureRecognizer else { continue }
                if recognizer.state == .began || recognizer.state == .changed { return true }
            }
            views.append(contentsOf: view.subviews)
        }
        return false
    }

    /// What older touches hold under the fingers that come down on `window` in `event`, and how long
    /// the most silent older finger has been so (nil without one). Nil when no finger comes down.
    static func held(at event: UIEvent, of window: UIWindow) -> (gestures: [UIGestureRecognizer], silence: TimeInterval?)? {
        // An event can have touches of several windows: an older finger counts in any of them.
        guard let touches = event.allTouches, touches.contains(where: { $0.phase == .began }) else { return nil }
        let down = touches.filter { $0.phase == .began && $0.window === window }
        guard !down.isEmpty else { return nil }
        // One that lifts in this very event is still a finger to its gesture.
        let silence = touches.filter { $0.phase != .began }.map { event.timestamp - $0.timestamp }.max()
        // A second finger soon after the first: what the first holds is its own.
        if let silence, silence <= silentTouch { return ([], silence) }
        return (heldGestures(over: down.compactMap(\.view)), silence)
    }

    private static func note(_ line: String?) {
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

    /// The gestures on `views` and the views they are in that an older touch still holds: in a
    /// gesture, or over but waiting for that touch's end. A trackpad's scroll or pinch is in a gesture
    /// with no touch at all: the line's `touches 0` tells it apart.
    static func heldGestures(over views: [UIView]) -> [UIGestureRecognizer] {
        var seen: Set<UIView> = []
        let chain = views.flatMap { sequence(first: $0, next: \.superview).prefix { seen.insert($0).inserted } }
        return chain.flatMap { $0.gestureRecognizers ?? [] }.filter {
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

/// The touches down on one window, by kind, as its events tell of them. A gesture does not tell what
/// kind of touch it holds, nor whether that touch is still there.
struct WindowTouches {
    private var down: [UITouch.TouchType: Set<ObjectIdentifier>] = [:]
    /// A finger's touch is gone and the window never heard its end. Stays so until Plain is left.
    private(set) var hasLostFinger = false
    /// The same of a pointer or a Pencil: what a gesture holds may be its touch.
    private var hasLostOther = false

    /// A pointer (a click held down) or a Pencil is on the window, or one's end never came.
    var hasOthers: Bool { hasLostOther || down.contains { $0.key != .direct && !$0.value.isEmpty } }

    /// Every touch event of `window` goes through here, read once: whether a touch is down in it
    /// (in any window), and whether one comes down.
    mutating func follow(_ event: UIEvent, in window: UIWindow) -> (isDown: Bool, begins: Bool) {
        guard let touches = event.allTouches else { return (false, false) }
        var isDown = false, begins = false, ends = false
        for touch in touches {
            switch touch.phase {
            case .began: (isDown, begins) = (true, true)
            case .ended, .cancelled: ends = true
            default: isDown = true
            }
        }
        if begins || ends { note(touches, on: window) }
        return (isDown, begins)
    }

    /// An event tells of every touch of the kinds it has; a pointer's or a Pencil's may come without
    /// the fingers'. So one known before that it does not tell of, or whose object it hands to a new
    /// touch, is gone without an end.
    private mutating func note(_ touches: Set<UITouch>, on window: UIWindow) {
        for kind in Set(touches.map(\.type)) {
            let ofKind = touches.filter { $0.type == kind }
            let told = Set(ofKind.filter { $0.phase != .began }.map(ObjectIdentifier.init))
            if let before = down[kind], !before.isSubset(of: told) {
                if kind == .direct { hasLostFinger = true } else { hasLostOther = true }
            }
            down[kind] = Set(ofKind.filter { $0.window === window && $0.phase != .ended && $0.phase != .cancelled }
                .map(ObjectIdentifier.init))
        }
    }

    mutating func forget() { self = WindowTouches() }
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

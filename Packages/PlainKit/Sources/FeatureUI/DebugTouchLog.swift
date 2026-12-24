#if DEBUG
import OSLog
#if os(iOS)
import UIKit
#endif

/// Debug's touch log for a UI test (`-PlainTouchLog`, the Plain Team end-to-end run): where each
/// touch lands, what the list and the report card do with it, and each time they redraw, so a tap
/// that opens nothing can be told from a tap that never arrived. Quiet unless the argument is
/// given; the run reads it with `log stream --predicate 'subsystem == "plain.touchlog"'`.
public enum DebugTouchLog {
    public static let isOn = ProcessInfo.processInfo.arguments.contains("-PlainTouchLog")
    private static let log = Logger(subsystem: "plain.touchlog", category: "touch")

    public static func note(_ line: @autoclosure () -> String) {
        guard isOn else { return }
        let text = line()
        log.notice("\(text, privacy: .public)")
    }
}

#if os(iOS)
extension DebugTouchLog {
    @MainActor private static var observer: (any NSObjectProtocol)?

    /// Watches every window that becomes key: a recognizer that only looks, never takes a touch.
    @MainActor public static func attach() {
        guard isOn, observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: UIWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let window = object as? UIWindow,
                      !(window.gestureRecognizers ?? []).contains(where: { $0 is Watcher }) else { return }
                window.addGestureRecognizer(Watcher())
            }
        }
    }

    /// Logs each touch's start and end with the view under it, and fails at its end: it never
    /// recognizes, prevents or delays anything.
    private final class Watcher: UIGestureRecognizer {
        override init(target: Any? = nil, action: Selector? = nil) {
            super.init(target: target, action: action)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            for touch in touches { DebugTouchLog.note("touch began \(Self.describe(touch))") }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            for touch in touches { DebugTouchLog.note("touch ended \(Self.describe(touch))") }
            state = .failed
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            for touch in touches { DebugTouchLog.note("touch cancelled \(Self.describe(touch))") }
            state = .failed
        }

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

        /// The point, the view hit and its nearest identified ancestor.
        private static func describe(_ touch: UITouch) -> String {
            let point = touch.location(in: nil)
            var named = touch.view
            while let view = named, view.accessibilityIdentifier == nil { named = view.superview }
            let hit = touch.view.map { String(describing: type(of: $0)) } ?? "none"
            return "at (\(Int(point.x)), \(Int(point.y))) view=\(hit) in=\(named?.accessibilityIdentifier ?? "-")"
        }
    }
}
#endif
#endif

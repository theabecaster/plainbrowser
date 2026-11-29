#if canImport(UIKit)
import BrowserCore
import UIKit

/// The UI tests' record of how the phone bar placed Forward (StateRulesTests): whether a change
/// waited for a finger on the bar, and when Forward came in or left. A test cannot look at the bar
/// while it holds a finger on it, so it reads what happened after the lift. Off in a normal launch.
public enum BarLog {
    /// The launch argument that turns the log on, in an isolated test run only.
    static let argument = "-PlainBarLog"
    /// The hidden element each window carries: value `"<count> <event>,<event>,…"`, the last 8,
    /// oldest first. Events: `down` (the first finger on the bar), `held` (a change waited for the
    /// lift), `in`, `out`.
    static let identifier = "plainBarLog"

    private static let views = NSHashTable<UIView>.weakObjects()
    private static var log: [String] = []
    private static var count = 0
    private(set) static var isOn = false

    /// With `-PlainBarLog` in an isolated run: a tiny accessibility element in `window`.
    public static func install(in window: UIWindow, arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard TestIsolation.isActive, arguments.contains(argument) else { return }
        isOn = true
        let view = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = identifier
        view.accessibilityLabel = "Bar log"
        view.accessibilityValue = value
        window.addSubview(view)
        views.add(view)
    }

    static func record(_ event: String) {
        guard isOn else { return }
        // A repeated `held` (each update while the finger stays) is one event.
        if event == "held", log.last == "held" { return }
        count += 1
        log.append(event)
        if log.count > 32 { log.removeFirst(log.count - 32) }
        for view in views.allObjects { view.accessibilityValue = value }
    }

    private static var value: String { "\(count) " + log.suffix(8).joined(separator: ",") }
}
#endif

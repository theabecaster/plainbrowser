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
    /// lift), `in`, `out`; the swipe up's first points (`TabSwipe`): `lift` (the page began to
    /// follow), `swipe` (the swipe took it over), `rest-<why>` (it went back: `lift`, `sideways`,
    /// `state`, `touch`, `down`, `bump`, `pan`, `hold`); the taught swipe up: `hint`, then `rest-shown`,
    /// or `hint-touch-<ms into it>` and `rest-touch` when a touch took the page back; `hint-skip-<why>`
    /// when its moment was not quiet (`SwitcherHintMoment.Skip`, or `touch`), or `hint-skip-state-<why>`
    /// when the swipe up itself could not start (`TabSwipe.playHint`).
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

    // MARK: Back and Forward as drawn

    /// While the log is on: every frame, Back and Forward as drawn (their presentation layers, in
    /// the window) while both show in the bar's split shape (the top bar, the phone bar's row).
    /// Back must lead Forward (left of it in left-to-right, right of it in right-to-left) and the
    /// two must share a center line, in every frame of every transition: a frame that breaks
    /// either records `swap` or `misaligned` once, until the two are right again (owner,
    /// 2026-12-02: "the back and forward buttons were swapped for a second and misaligned").
    static func watchOrder(of bar: ButtonBar) {
        guard isOn, orderWatch == nil else { return }
        let watch = OrderWatch(bar: bar)
        orderWatch = watch
        let link = CADisplayLink(target: watch, selector: #selector(OrderWatch.tick))
        link.add(to: .main, forMode: .common)
    }

    private static var orderWatch: OrderWatch?

    private final class OrderWatch: NSObject {
        weak var bar: ButtonBar?
        private var fault: String?

        init(bar: ButtonBar) { self.bar = bar }

        @objc func tick(_ link: CADisplayLink) {
            guard let bar else {
                link.invalidate()
                BarLog.orderWatch = nil
                return
            }
            let now = BarLog.orderFault(in: bar)
            guard now != fault else { return }
            fault = now
            if let now { BarLog.record(now) }
        }
    }

    /// `swap`, `misaligned` or nil (right, or not both showing) for the bar as drawn now.
    static func orderFault(in bar: ButtonBar) -> String? {
        guard bar.isSplit, let window = bar.window?.layer.presentation() ?? bar.window?.layer else { return nil }
        let back = bar.button(.back), forward = bar.button(.forward)
        func drawn(_ view: UIView) -> CGRect? {
            guard !view.isHidden, view.superview != nil else { return nil }
            let layer = view.layer.presentation() ?? view.layer
            guard layer.opacity > 0.05, !layer.bounds.isEmpty, layer.bounds.width > 8 else { return nil }
            var ancestor: CALayer? = layer
            while let current = ancestor {
                if current.isHidden || current.opacity <= 0.05 { return nil }
                ancestor = current.superlayer
            }
            return layer.convert(layer.bounds, to: window)
        }
        guard let b = drawn(back), let f = drawn(forward) else { return nil }
        let leftToRight = bar.effectiveUserInterfaceLayoutDirection == .leftToRight
        if leftToRight ? b.midX >= f.midX - 1 : b.midX <= f.midX + 1 { return "swap" }
        if abs(b.midY - f.midY) > 1 { return "misaligned" }
        return nil
    }
}
#endif

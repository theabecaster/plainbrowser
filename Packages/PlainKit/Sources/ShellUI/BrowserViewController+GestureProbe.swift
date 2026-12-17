#if canImport(UIKit) && DEBUG
import UIKit

// MARK: - What can take a drag, on demand (`-PlainGestureProbe`)

/// The element `gesture.probe`: its value, read by a UI test, says what in the window could keep
/// a drag from working: the shell's gesture-related state, the views a touch at a few points lands
/// on, every gesture recognizer that is disabled or not at rest, every scroll view that cannot
/// scroll, and every animation still on a layer. Built when read, Debug builds only.
@MainActor
final class GestureProbe: UIView {
    weak var controller: BrowserViewController?

    override var accessibilityValue: String? {
        get { controller?.gestureProbeSummary() }
        set {}
    }
}

extension BrowserViewController {
    /// `-PlainGestureProbe`: the element `gesture.probe` (`GestureProbe`).
    func installGestureProbe() {
        guard ProcessInfo.processInfo.arguments.contains("-PlainGestureProbe") else { return }
        let probe = GestureProbe(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "gesture.probe"
        probe.isUserInteractionEnabled = false
        probe.controller = self
        view.addSubview(probe)
    }

    func gestureProbeSummary() -> String {
        var lines: [String] = []
        lines.append("shell gallery=\(isShowingGallery) editing=\(isEditingAddress) sheetOpen=\(sheetUI.isLaidOutOpen) "
            + "presented=\(presentedViewController.map { String(describing: type(of: $0)) } ?? "-") "
            + "messages=\(isMessagesSurfaceOpen) collapsed=\(isChromeCollapsed) barGestures=\(acceptsBarGestures) "
            + "swipeActive=\(tabsUI.swipe.isActive) transition=\(tabsUI.galleryTransition != nil)"
           )
        guard let window = view.window else { return (lines + ["no window"]).joined(separator: "\n") }
        let bounds = window.bounds
        for (name, point) in [
            ("mid", CGPoint(x: bounds.midX, y: bounds.midY)), ("upper", CGPoint(x: bounds.midX, y: bounds.height * 0.3)),
            ("lower", CGPoint(x: bounds.midX, y: bounds.height * 0.75)),
        ] {
            let hit = window.hitTest(point, with: nil)
            lines.append("hit \(name) \(Self.probeChain(hit))")
        }
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            stack.append(contentsOf: view.subviews)
            let name = Self.probeName(view)
            for recognizer in view.gestureRecognizers ?? [] where !recognizer.isEnabled || recognizer.state != .possible {
                lines.append("gr \(type(of: recognizer)) on \(name) enabled=\(recognizer.isEnabled) state=\(recognizer.state.rawValue)")
            }
            if let scroll = view as? UIScrollView, !view.isHidden, view.window != nil,
               !scroll.isScrollEnabled || !scroll.panGestureRecognizer.isEnabled || !scroll.isUserInteractionEnabled {
                lines.append("scroll \(name) scrollEnabled=\(scroll.isScrollEnabled) pan=\(scroll.panGestureRecognizer.isEnabled) "
                    + "interaction=\(scroll.isUserInteractionEnabled)")
            }
            if let keys = view.layer.animationKeys(), !keys.isEmpty {
                lines.append("anim \(name) \(keys.joined(separator: "|"))")
            }
            if !view.isUserInteractionEnabled, view.subviews.count > 0, view.bounds.width * view.bounds.height > bounds.width * bounds.height * 0.3 {
                lines.append("off \(name) \(view.frame)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func probeName(_ view: UIView) -> String {
        let id = view.accessibilityIdentifier.map { "#\($0)" } ?? ""
        return "\(type(of: view))\(id)"
    }

    /// The hit view and its ancestors up to the window, innermost first, short.
    private static func probeChain(_ view: UIView?) -> String {
        guard let view else { return "nil" }
        return sequence(first: view, next: \.superview).prefix(8).map { probeName($0) }.joined(separator: " < ")
    }
}
#endif

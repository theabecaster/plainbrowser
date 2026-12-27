#if DEBUG && canImport(UIKit)
import BrowserCore
import UIKit

/// `-PlainReliefLog`, in an isolated UI test run only: what the screen really drew of each motion
/// into and out of the paper, read from the Search button's drawn layer on the display's own frames.
/// A hidden element carries it, valued one motion after another, the last four:
/// `"<count> under first=1.00 last=0.00 between=5 left=0;up …"`. `between` counts frames drawn on
/// the way, `left` the animations still on the layer once it is over.
@MainActor
final class StartReliefLog {
    static let shared = ProcessInfo.processInfo.arguments.contains("-PlainReliefLog") && TestIsolation.isActive ? StartReliefLog() : nil

    private let element = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private var link: CADisplayLink?
    private weak var layer: CALayer?
    private var isOver: () -> Bool = { true }
    private var up = false
    private var drawn: [Float] = []
    private var lines: [String] = []
    private var count = 0
    private var framesOver = 0

    private init() {
        element.isUserInteractionEnabled = false
        element.isAccessibilityElement = true
        element.accessibilityIdentifier = "plainReliefLog"
        element.accessibilityLabel = "Relief log"
        element.accessibilityValue = "0"
    }

    /// A motion of `layer` starts, or takes over from the one before it.
    func watch(_ layer: CALayer, up: Bool, in host: UIView, isOver: @escaping () -> Bool) {
        guard let window = host.window else { return }
        if element.superview !== window { window.addSubview(element) }
        self.layer = layer
        self.up = up
        self.isOver = isOver
        // What is on screen as it starts: the keyboard's arrival can hold this thread past the first
        // frames, which the render server draws all the same.
        drawn = [layer.presentation()?.opacity ?? layer.opacity]
        framesOver = 0
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func frame() {
        guard let layer else { return stop() }
        // A few frames more than the motion has: Core Animation takes its animations off by then,
        // and what is drawn at rest is the last word.
        framesOver = isOver() ? framesOver + 1 : 0
        drawn.append(layer.presentation()?.opacity ?? -1)
        guard framesOver > 5 else { return }
        let between = Set(drawn.filter { $0 > 0.02 && $0 < 0.98 }).count
        let left = (layer.animationKeys() ?? []).filter { $0.hasPrefix("plain.relief") }.count
        count += 1
        lines.append(String(
            format: "%@ first=%.2f last=%.2f between=%d left=%d", up ? "up" : "under", drawn.first ?? -1, drawn.last ?? -1, between, left
        ))
        element.accessibilityValue = "\(count) " + lines.suffix(4).joined(separator: ";")
        stop()
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }
}
#endif

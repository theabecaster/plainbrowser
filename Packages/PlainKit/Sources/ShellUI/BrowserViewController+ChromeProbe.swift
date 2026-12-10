#if canImport(UIKit) && DEBUG
import QuartzCore
import UIKit
import WebKit

// MARK: - The bar as the screen draws it, frame by frame (`-PlainChromeProbe`)

/// What a screenshot cannot show and a UI test cannot sample: the bottom bar's drawn place on
/// every display frame while the page scrolls. Each frame it notes the page's offset, whether a
/// finger is on it, the bar's collapse progress, the pill's glass as drawn (the presentation
/// layers) and as set (the model layers, which the drawn one must follow with no animation of
/// its own), the button bar's drawn top, the animations attached to the bar's views, and the
/// page's bottom inset. `BarScrollMotionTests` reads the last frames from the element
/// `chrome.probe`, whose value is one sample per frame, `;`-separated. Debug builds, on request.
@MainActor
final class ChromeProbe: UIView {
    struct Sample {
        var time: CFTimeInterval
        var offset: CGFloat
        var tracking: Bool
        var progress: CGFloat
        var drawn: CGRect
        var model: CGRect
        var barTop: CGFloat
        var barAlpha: CGFloat
        var animations: Int
        var inset: CGFloat
        /// The animations' keys, `|`-separated, when there are any.
        var keys: String
    }

    /// About 25 s of frames at 60 Hz, 12 s at 120 Hz.
    private static let capacity = 1500
    private var samples: [Sample] = []
    private var cursor = 0
    private var link: CADisplayLink?
    weak var controller: BrowserViewController?

    /// Notes frames while the probe is in a window; the link (which retains the probe) goes when
    /// it leaves one, so a closed window leaves nothing ticking.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            link?.invalidate()
            link = nil
        } else if link == nil {
            samples.reserveCapacity(Self.capacity)
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.add(to: .main, forMode: .common)
            self.link = link
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let controller, let sample = controller.chromeProbeSample(at: link.timestamp) else { return }
        if samples.count < Self.capacity {
            samples.append(sample)
        } else {
            samples[cursor] = sample
        }
        cursor = (cursor + 1) % Self.capacity
    }

    override var accessibilityValue: String? {
        get {
            let ordered = samples.count < Self.capacity ? samples : Array(samples[cursor...] + samples[..<cursor])
            return ordered.map { s in
                func f(_ v: CGFloat) -> String { String(format: "%.2f", v) }
                return [String(format: "%.4f", s.time), f(s.offset), s.tracking ? "1" : "0", String(format: "%.4f", s.progress),
                        f(s.drawn.minX), f(s.drawn.minY), f(s.drawn.width), f(s.drawn.height),
                        f(s.model.minX), f(s.model.minY), f(s.model.width), f(s.model.height),
                        f(s.barTop), f(s.barAlpha), "\(s.animations)", f(s.inset), s.keys].joined(separator: ",")
            }.joined(separator: ";")
        }
        set {}
    }
}

extension BrowserViewController {
    /// `-PlainChromeProbe`: the element `chrome.probe` (see `ChromeProbe`).
    func installChromeProbe() {
        guard ProcessInfo.processInfo.arguments.contains("-PlainChromeProbe") else { return }
        let probe = ChromeProbe(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "chrome.probe"
        probe.isUserInteractionEnabled = false
        probe.controller = self
        view.addSubview(probe)
    }

    /// One frame's sample: nil without a page on screen.
    func chromeProbeSample(at time: CFTimeInterval) -> ChromeProbe.Sample? {
        guard let scrollView = pageScrollView, let glass = pill.subviews.first(where: { $0 is UIVisualEffectView }) else { return nil }
        let root = view.layer
        // The glass as set this frame: a collapse step already applied sets its sides by
        // constraints, laid out here (the same pass the frame's commit would run) so the model is
        // whole, not this frame's transform over the last frame's width.
        pill.layoutIfNeeded()
        // The glass as set, and as drawn: the presentation tree is what the frame shows.
        let model = glass.layer.convert(glass.layer.bounds, to: root)
        var drawn = model
        if let presented = glass.layer.presentation(), let rootPresented = root.presentation() {
            drawn = presented.convert(presented.bounds, to: rootPresented)
        }
        let bar = buttonBar.layer.presentation() ?? buttonBar.layer
        let barTop = buttonBar.superview == nil ? 0 : bar.convert(bar.bounds, to: root.presentation() ?? root).minY
        // UIKit animations on the bar's moving parts: the frame-driven collapse must have none.
        let layers = [pill.layer, glass.layer, pill.hostLabelView.layer, buttonBar.layer]
        let keys = layers.flatMap { layer in layer.animationKeys() ?? [] }
        let inset = (scrollView.superview as? WKWebView)?.obscuredContentInsets.bottom ?? 0
        return ChromeProbe.Sample(
            time: time, offset: scrollView.contentOffset.y, tracking: scrollView.isTracking, progress: collapseProgress,
            drawn: drawn, model: model, barTop: barTop, barAlpha: bar.opacity.cgFloat, animations: keys.count, inset: inset,
            keys: keys.joined(separator: "|")
        )
    }
}

private extension Float {
    var cgFloat: CGFloat { CGFloat(self) }
}
#endif

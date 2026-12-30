#if canImport(UIKit) && DEBUG
import QuartzCore
import UIKit
import WebKit

// MARK: - The bar as the screen draws it, frame by frame (`-PlainChromeProbe`)

/// Records the bottom bar's drawn place on every display frame while the page scrolls, for
/// `BarScrollMotionTests`: the pill's glass as drawn (presentation layers) and as set (model layers), and
/// every place set since the last sample, as a commit held up by a stall draws a place set between two.
///
/// Tests read `chrome.probe` once a gesture is over (one sample per frame, `;`-separated) and wait on
/// `chrome.probe.state`. Debug builds, on request. Observes only: it lays nothing out.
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
        /// The resting host label as drawn, its opacity, and the small pill's (zero when none).
        var host: CGRect
        var hostAlpha: CGFloat
        var wideHost: CGRect
        var wideHostAlpha: CGFloat
        var hostText: String
        var wideHostText: String
        var morphing: Bool
        var sets: [(time: CFTimeInterval, rect: CGRect)] = []
    }

    /// About 50 s of frames at 60 Hz, 25 s at 120 Hz.
    private static let capacity = 3000
    private var samples: [Sample] = []
    private var cursor = 0
    private var link: CADisplayLink?
    private var pendingSets: [(time: CFTimeInterval, rect: CGRect)] = []
    weak var controller: BrowserViewController?

    func noteSet(_ rect: CGRect) {
        guard link != nil else { return }
        if pendingSets.count >= 64 { pendingSets.removeFirst() }
        pendingSets.append((CACurrentMediaTime(), rect))
    }

    /// The display link retains the probe: it goes with the window.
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
        guard let controller, var sample = controller.chromeProbeSample(at: link.timestamp) else { return }
        sample.sets = pendingSets
        pendingSets.removeAll(keepingCapacity: true)
        if samples.count < Self.capacity {
            samples.append(sample)
        } else {
            samples[cursor] = sample
        }
        cursor = (cursor + 1) % Self.capacity
    }

    private var ordered: [Sample] {
        samples.count < Self.capacity ? samples : Array(samples[cursor...] + samples[..<cursor])
    }

    override var accessibilityValue: String? {
        get {
            ordered.map { s in
                func f(_ v: CGFloat) -> String { String(format: "%.2f", v) }
                func r(_ v: CGRect) -> [String] { [f(v.minX), f(v.minY), f(v.width), f(v.height)] }
                return ([String(format: "%.4f", s.time), f(s.offset), s.tracking ? "1" : "0", String(format: "%.4f", s.progress)]
                    + r(s.drawn) + r(s.model)
                    + [f(s.barTop), f(s.barAlpha), "\(s.animations)", f(s.inset), Self.clean(s.keys)]
                    + r(s.host) + [f(s.hostAlpha)] + r(s.wideHost) + [f(s.wideHostAlpha), Self.clean(s.hostText), Self.clean(s.wideHostText), s.morphing ? "1" : "0"]
                    // The places set since the last sample: "time x y w h", `|`-separated.
                    + [s.sets.map { ([String(format: "%.4f", $0.time)] + r($0.rect)).joined(separator: " ") }.joined(separator: "|")])
                    .joined(separator: ",")
            }.joined(separator: ";")
        }
        set {}
    }

    private static func clean(_ text: String) -> String {
        String(text.map { $0 == "," || $0 == ";" ? "_" : $0 })
    }

    /// "<time>,<still seconds>,<progress>": the last frame's time, and how long the bar, the page and the finger
    /// have been still. A test waits on this, not on the whole record.
    var stateSummary: String {
        let frames = ordered
        guard let last = frames.last else { return "0,0,0" }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 0.1 && abs(a.maxX - b.maxX) < 0.1 && abs(a.minY - b.minY) < 0.1 && abs(a.maxY - b.maxY) < 0.1
        }
        var since = last.time
        for s in frames.reversed() {
            guard !s.tracking, s.animations == 0, near(s.drawn, last.drawn), s.progress == last.progress,
                  abs(s.offset - last.offset) < 0.5 else { break }
            since = s.time
        }
        return String(format: "%.4f,%.3f,%.4f", last.time, last.time - since, last.progress)
    }
}

@MainActor
final class ChromeProbeState: UIView {
    weak var probe: ChromeProbe?
    override var accessibilityValue: String? {
        get { probe?.stateSummary }
        set {}
    }
}

extension BrowserViewController {
    func installChromeProbe() {
        guard ProcessInfo.processInfo.arguments.contains("-PlainChromeProbe") else { return }
        let probe = ChromeProbe(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        chromeProbe = probe
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "chrome.probe"
        probe.isUserInteractionEnabled = false
        probe.controller = self
        view.addSubview(probe)
        let state = ChromeProbeState(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        state.isAccessibilityElement = true
        state.accessibilityIdentifier = "chrome.probe.state"
        state.isUserInteractionEnabled = false
        state.probe = probe
        view.addSubview(state)
    }

    func noteChromeSet() {
        guard let probe = chromeProbe else { return }
        let glass = pill.glassView
        probe.noteSet(glass.layer.convert(glass.layer.bounds, to: view.layer))
    }

    func chromeProbeSample(at time: CFTimeInterval) -> ChromeProbe.Sample? {
        guard let scrollView = pageScrollView else { return nil }
        let glass = pill.glassView
        let root = view.layer
        // The collapse places the glass by frame, so the model is whole without a layout here.
        let model = glass.layer.convert(glass.layer.bounds, to: root)
        func presented(_ layer: CALayer) -> CGRect {
            guard let shown = layer.presentation(), let rootShown = root.presentation() else { return layer.convert(layer.bounds, to: root) }
            return shown.convert(shown.bounds, to: rootShown)
        }
        let drawn = presented(glass.layer)
        let hostLabel = pill.hostLabelView
        // Mid-crossover a copy of the resting drawing stands in for the label (`restingLead`).
        let restingDrawing = pill.restingHostDrawingView
        let wideHost = pill.wideHostView
        let smallDrawing = pill.smallHostDrawingView
        let bar = buttonBar.layer.presentation() ?? buttonBar.layer
        let barTop = buttonBar.superview == nil ? 0 : bar.convert(bar.bounds, to: root.presentation() ?? root).minY
        // UIKit animations on the bar's moving parts: the frame-driven collapse must have none.
        let layers = [pill.layer, glass.layer, hostLabel.layer, buttonBar.layer, pill.grabber.layer] + (wideHost.map { [$0.layer] } ?? [])
        let keys = layers.flatMap { layer in layer.animationKeys() ?? [] }
        let inset = (scrollView.superview as? WKWebView)?.obscuredContentInsets.bottom ?? 0
        return ChromeProbe.Sample(
            time: time, offset: scrollView.contentOffset.y, tracking: scrollView.isTracking, progress: collapseProgress,
            drawn: drawn, model: model, barTop: barTop, barAlpha: bar.opacity.cgFloat, animations: keys.count, inset: inset,
            keys: keys.joined(separator: "|"),
            host: presented(hostLabel.layer), hostAlpha: CGFloat((restingDrawing.layer.presentation() ?? restingDrawing.layer).opacity),
            wideHost: wideHost.map { presented($0.layer) } ?? .zero,
            wideHostAlpha: smallDrawing.map { CGFloat(($0.layer.presentation() ?? $0.layer).opacity) } ?? 0,
            hostText: hostLabel.attributedText?.string ?? "", wideHostText: wideHost?.attributedText?.string ?? "",
            morphing: pill.isSheetMorphing
        )
    }
}

private extension Float {
    var cgFloat: CGFloat { CGFloat(self) }
}
#endif

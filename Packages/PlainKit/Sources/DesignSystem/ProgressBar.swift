#if canImport(UIKit)
import UIKit

/// Plain's progress bar (Brand/identity.md): mint to blue, ending in a coral tip; in a private
/// tab leaf green to Pine's ink. The page's load wears it along the URL pill's bottom edge, only
/// while the page loads (docs/ui-reference.md, Chrome). With a `track` it is a transfer's bar: the whole length shows from the start, empty.
///
/// Progress moves a full-width gradient with a transform, so an update never relayouts. Each move
/// is a Core Animation spring (`Motion.quickSpring`): the render server draws it, and a new load's
/// `removeAllAnimations` ends it with its stop reported. As a SwiftUI `Animation` UIKit stepped
/// it on the main thread, and a move cut that way never reported its stop: UIKit kept it as
/// running, and UI tests waited 60 s after a Back or a new tab (ci-green-2, 2026-12-15).
public final class ProgressBar: UIView {
    /// How the bar moves by itself while nothing is reported: checked every `interval` seconds,
    /// once `quiet` seconds passed without a report, each time `step` of the way to `ceiling`.
    public struct Creep: Sendable {
        public var interval: TimeInterval
        public var quiet: TimeInterval
        public var ceiling: Double
        public var step: Double

        public init(interval: TimeInterval, quiet: TimeInterval, ceiling: Double, step: Double) {
            self.interval = interval
            self.quiet = quiet
            self.ceiling = ceiling
            self.step = step
        }
    }

    private let fill = GradientView()
    public private(set) var progress: Double = 0
    /// Bumped by every new load, so a fade from the previous load cannot hide this one.
    private var generation = 0
    /// Moves the bar on its own while the engine reports nothing, so a page that waits on its
    /// server never looks stuck (`creep`).
    private var creepTimer: Timer?
    private var lastReport = Date.distantPast

    /// Nil for a bar that shows only what really happened (a transfer).
    private let creep: Creep?
    private let hasTrack: Bool

    /// - Parameters:
    ///   - track: the color of the part still to come. Nil draws only the fill.
    ///   - creep: nil keeps the bar where the last report left it.
    public init(track: UIColor? = nil, creep: Creep? = nil) {
        self.creep = creep
        hasTrack = track != nil
        super.init(frame: .zero)
        backgroundColor = track
        isUserInteractionEnabled = false
        clipsToBounds = true
        alpha = 0
        resolveColors()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (bar: ProgressBar, _) in bar.resolveColors() }
        fill.gradient.locations = [0, 0.82, 1]
        fill.gradient.startPoint = CGPoint(x: 0, y: 0.5)
        fill.gradient.endPoint = CGPoint(x: 1, y: 0.5)
        addSubview(fill)
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    // The run loop keeps a timer alive: it must not outlive the bar.
    isolated deinit {
        creepTimer?.invalidate()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        fill.transform = .identity
        fill.frame = bounds
        applyProgress()
    }

    private func resolveColors() {
        let colors = traitCollection[PrivateLook.self] ? Palette.privateProgress : Palette.progress
        fill.gradient.colors = colors.map { $0.resolvedColor(with: traitCollection).cgColor }
    }

    /// Shows the bar and moves it to `value` (0...1). Progress never runs backwards within a load.
    /// - Parameter animated: false puts the bar there at once (a row that comes back on screen).
    public func setProgress(_ value: Double, animated: Bool = true) {
        let clamped = min(max(value, 0), 1)
        guard clamped > progress else { return }
        lastReport = Date()
        if let creep, clamped < creep.ceiling { startCreep(creep) }
        move(to: clamped, animated: animated)
    }

    private func move(to clamped: Double, animated: Bool = true) {
        progress = clamped
        if !animated { fill.layer.removeAllAnimations() }
        if alpha < 1 || !animated {
            alpha = 1
            applyProgress()
        } else {
            Motion.animate(spring: Motion.quickSpring, changes: { self.applyProgress() })
        }
    }

    /// Starts a new load: empties the bar, cancelling the previous load's fill and fade. A bar with
    /// a track shows it at once, still empty; one without shows with its first progress.
    public func begin() {
        reset()
        if hasTrack { alpha = 1 }
    }

    /// Fills the bar, then fades it out (the load finished).
    public func finish() {
        stopCreep()
        guard alpha > 0 else { return }
        progress = 1
        let load = generation
        Motion.animate(spring: Motion.quickSpring, changes: { self.applyProgress() }) {
            guard load == self.generation else { return }
            UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction]) {
                self.alpha = 0
            } completion: { _ in
                if load == self.generation { self.reset() }
            }
        }
    }

    /// Hides the bar at once and empties it, ready for the next load. A fill or a fade under way
    /// ends with it.
    public func reset() {
        generation += 1
        stopCreep()
        layer.removeAllAnimations()
        fill.layer.removeAllAnimations()
        progress = 0
        alpha = 0
        applyProgress()
    }

    /// While the engine is quiet (the server has not answered yet, a slow connection), the bar
    /// eases toward the creep's ceiling by itself, as Safari's does. Monotonic: the engine's next
    /// report only ever moves it further.
    private func startCreep(_ creep: Creep) {
        guard creepTimer == nil else { return }
        let timer = Timer(timeInterval: creep.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.creepOn(creep) }
        }
        timer.tolerance = creep.interval / 2
        RunLoop.main.add(timer, forMode: .common)
        creepTimer = timer
    }

    /// Runs the creep's next step now. False when the bar has none.
    func creepForTest() -> Bool {
        guard let creepTimer else { return false }
        creepTimer.fire()
        return true
    }

    private func stopCreep() {
        creepTimer?.invalidate()
        creepTimer = nil
    }

    private func creepOn(_ creep: Creep) {
        // The ease never quite reaches the ceiling: stop just short of it.
        guard alpha > 0, progress < creep.ceiling - 0.01 else { return stopCreep() }
        guard Date().timeIntervalSince(lastReport) >= creep.quiet else { return }
        move(to: progress + (creep.ceiling - progress) * creep.step)
    }

    private func applyProgress() {
        fill.transform = CGAffineTransform(translationX: -(1 - progress) * bounds.width, y: 0)
    }
}

/// A view backed by a gradient layer, so the layer follows the view's frame and transform.
public final class GradientView: UIView {
    public override class var layerClass: AnyClass { CAGradientLayer.self }
    public var gradient: CAGradientLayer { layer as! CAGradientLayer }
}
#endif

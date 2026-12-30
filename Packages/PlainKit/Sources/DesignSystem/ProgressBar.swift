#if canImport(UIKit)
import UIKit

/// Plain's progress bar (Brand/identity.md): the page's load along the URL pill's bottom edge or,
/// with a `track`, a transfer's.
///
/// Progress moves a full-width gradient with a transform, so an update never relayouts. Each move
/// is a Core Animation spring: a SwiftUI `Animation` cut by the next load never reports its stop,
/// and UIKit keeps it as running.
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
    /// Moves the bar while the engine reports nothing, so a page that waits on its server never
    /// looks stuck.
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

    /// Starts a new load, cancelling the previous one's fill and fade. A bar without a track shows
    /// with its first progress.
    public func begin() {
        reset()
        if hasTrack { alpha = 1 }
    }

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

    /// Hides the bar at once and empties it.
    public func reset() {
        generation += 1
        stopCreep()
        layer.removeAllAnimations()
        fill.layer.removeAllAnimations()
        progress = 0
        alpha = 0
        applyProgress()
    }

    /// Eases toward the creep's ceiling while the engine is quiet; its next report only ever moves
    /// the bar further.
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
        guard alpha > 0, progress < creep.ceiling - 0.01 else { return stopCreep() }
        guard Date().timeIntervalSince(lastReport) >= creep.quiet else { return }
        move(to: progress + (creep.ceiling - progress) * creep.step)
    }

    private func applyProgress() {
        fill.transform = CGAffineTransform(translationX: -(1 - progress) * bounds.width, y: 0)
    }
}

public final class GradientView: UIView {
    public override class var layerClass: AnyClass { CAGradientLayer.self }
    public var gradient: CAGradientLayer { layer as! CAGradientLayer }
}
#endif

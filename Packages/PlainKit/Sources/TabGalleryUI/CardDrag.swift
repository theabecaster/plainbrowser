#if canImport(UIKit)
import BrowserCore
@_spi(Testing) import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit

/// A gallery card lifted by a finger: the swipe up that closes a tab. The card stays under the
/// finger, can be grabbed again mid-flight, and its release springs on with the finger's velocity
/// (`SpringDriver`).
///
/// It moves `body` (the card's content view) with its transform; the gallery owns the card's own
/// center and transform. Offsets are in the card's coordinates (the card may be scaled).
@MainActor
final class CardDrag: NSObject, UIGestureRecognizerDelegate {
    let lift = LiftGestureRecognizer()
    var onClose: (() -> Void)?

    private weak var body: UIView?
    private let closeHeight: () -> CGFloat
    /// The body's vertical offset on screen, in the card's coordinates (negative is up).
    private let driver = SpringDriver(spring: Motion.cardReturnSpring, restDistance: CGFloat(Signposts.visualSettle))
    /// Where the card was when the finger caught it, as finger travel (a card below its place is
    /// rubber-banded), and the finger's travel when the lift began (the direction lock's few
    /// points, paid back over `CardSwipe.takeUp` so the card does not jump).
    private var startOffset: CGFloat = 0
    private var takeUp: CGFloat = 0
    /// The last release's velocity in pt/s (negative up), for a throw that follows it.
    private var releaseVelocity: CGFloat = 0
    /// Nil while at rest, under a finger, or springing back, so those keep full size and opacity.
    private var closeFlight: (start: CGFloat, target: CGFloat)?
    /// Held so `finishFlight()` can end the flight if the card leaves the window before its update
    /// link settles.
    private var closeCompletion: (() -> Void)?
    /// The close line, measured up: `.threshold` lifting past it, `.selection` dragging back under
    /// it (docs/ui-reference.md, "Haptics", rule 4). The close itself plays `.close`.
    private var closeLatch = ThresholdLatch(threshold: .infinity, hysteresis: FixedChoices.hapticThresholdHysteresis)

    init(body: UIView, closeHeight: @escaping () -> CGFloat) {
        self.body = body
        self.closeHeight = closeHeight
        super.init()
        lift.delegate = self
        // Measured in the body's own coordinates, the finger would seem to move as the body follows
        // it.
        lift.space = body.superview
        lift.addTarget(self, action: #selector(handle(_:)))
        body.addGestureRecognizer(lift)
    }

    var isActive: Bool { lift.state == .began || lift.state == .changed || driver.isRunning }
    var isFlying: Bool { driver.isRunning }
    var closeProgress: CGFloat? {
        guard let flight = closeFlight else { return nil }
        let span = flight.target - flight.start
        return span == 0 ? 1 : ((driver.value - flight.start) / span).clamped(to: 0...1)
    }

    /// The scale and opacity a closing card takes at `progress` (0 at the throw's start, 1 at its
    /// target): it fades clear slightly before it clears the screen.
    static func closeLook(progress: CGFloat) -> (scale: CGFloat, alpha: CGFloat) {
        let p = progress.clamped(to: 0...1)
        let scale = 1 - (1 - Motion.closeScale) * p
        let alpha = 1 - min(1, p / 0.8)
        return (scale, alpha)
    }

    func reset() {
        closeFlight = nil
        closeCompletion = nil
        driver.jump(to: 0)
        releaseVelocity = 0
        apply(0)
        if let body, body.alpha != 1 { body.alpha = 1 }
    }

    /// Sends the body to `offset` with `spring`, carrying the last release's velocity, then calls
    /// `completion`.
    func fly(to offset: CGFloat, spring: Spring, completion: @escaping () -> Void) {
        guard let body else { return completion() }
        let velocity = releaseVelocity
        releaseVelocity = 0
        closeFlight = (start: driver.value, target: offset)
        closeCompletion = completion
        driver.animate(
            to: offset, velocity: velocity, spring: spring, in: body,
            onFrame: { [weak self] in self?.apply($0) },
            completion: { [weak self] in
                guard let self else { return }
                let completion = closeCompletion
                closeFlight = nil
                closeCompletion = nil
                completion?()
            }
        )
    }

    /// Ends an active close flight when the card leaves the window: its update link stops firing.
    func finishFlight() {
        guard let flight = closeFlight else { return }
        driver.jump(to: flight.target)
        apply(flight.target)
        let completion = closeCompletion
        closeFlight = nil
        closeCompletion = nil
        completion?()
    }

    func stepForTesting(by delta: TimeInterval = 1.0 / 120) {
        driver.stepForTesting(by: delta)
    }

    // MARK: Gesture

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    @objc private func handle(_ gesture: LiftGestureRecognizer) {
        let translation = gesture.translation.y
        switch gesture.state {
        case .began:
            closeFlight = nil
            closeCompletion = nil
            // Grabbed where it is on screen, even mid-spring.
            startOffset = CardSwipe.translation(forOffset: driver.stop(), cardHeight: closeHeight())
            takeUp = translation
            Haptic.threshold.prepare(in: body)
            Haptic.close.prepare(in: body)
            let offset = offset(for: translation)
            set(offset)
            // Grabbed mid-flight past the line: no threshold of its own.
            closeLatch.threshold = CardSwipe.closeFraction * closeHeight()
            closeLatch.sync(-offset)
        case .changed:
            let offset = offset(for: translation)
            set(offset)
            closeLatch.update(-offset)?.play(in: body)
        case .ended:
            release(at: offset(for: translation), velocity: gesture.velocity.y, canClose: true)
        case .cancelled, .failed:
            // Interrupted (a call, a system gesture): the card goes back, it never closes.
            release(at: offset(for: translation), velocity: 0, canClose: false)
        default:
            break
        }
    }

    /// The finger's travel as the card's offset: 1:1 up, rubber-banded down.
    private func offset(for translation: CGFloat) -> CGFloat {
        let travel = translation - takeUp * max(0, 1 - abs(translation - takeUp) / CardSwipe.takeUp)
        let raw = startOffset + travel
        return raw > 0 ? CardSwipe.offset(translation: raw, cardHeight: closeHeight()) : raw
    }

    private func set(_ offset: CGFloat) {
        driver.jump(to: offset)
        apply(offset)
    }

    private func release(at offset: CGFloat, velocity: CGFloat, canClose: Bool) {
        guard let body else { return }
        releaseVelocity = velocity
        let wasArmed = closeLatch.isArmed
        closeLatch.reset()
        if canClose, CardSwipe.shouldClose(translation: offset, velocity: velocity, cardHeight: closeHeight()) {
            onClose?()
            return
        }
        // Armed, then sent back by a flick down: it crossed back out as the spring starts.
        if wasArmed { Haptic.selection.play(in: body) }
        Signposts.signposter.emitEvent(Signposts.galleryCardKept)
        releaseVelocity = 0
        let back = { [weak self] in
            guard let self else { return }
            driver.animate(to: 0, velocity: velocity, in: body, onFrame: { [weak self] in self?.apply($0) })
        }
        if Motion.prefersCrossfade { Motion.crossfade(body, changes: back) } else { back() }
    }

    private func apply(_ offset: CGFloat) {
        guard let body else { return }
        if let flight = closeFlight {
            let span = flight.target - flight.start
            let progress: CGFloat = span == 0 ? 1 : (offset - flight.start) / span
            let look = Self.closeLook(progress: progress)
            let transform = CGAffineTransform(translationX: 0, y: offset).scaledBy(x: look.scale, y: look.scale)
            if body.transform != transform { body.transform = transform }
            if body.alpha != look.alpha { body.alpha = look.alpha }
            return
        }
        let transform = CGAffineTransform(translationX: 0, y: offset)
        if body.transform != transform { body.transform = transform }
    }
}
#endif

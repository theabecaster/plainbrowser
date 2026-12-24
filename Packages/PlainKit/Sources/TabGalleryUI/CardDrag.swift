#if canImport(UIKit)
import BrowserCore
@_spi(Testing) import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit

/// A gallery card lifted by a finger: the swipe up that closes a tab
/// (docs/research/tab-drag-feel.md).
///
/// Like the app switcher's cards: the card stays under the finger from the first frame it moves,
/// with no smoothing spring between them; it can be grabbed again mid-flight from where it is on
/// screen; the release is projected with the scroll view's deceleration and springs on with the
/// finger's velocity (`SpringDriver`, frame by frame).
///
/// It moves `body` (the card's content view) with its transform; the gallery owns the card's own
/// center and transform. Offsets are in the card's coordinates (the card may be scaled), so the
/// body moves exactly as far as the finger on screen.
@MainActor
final class CardDrag: NSObject, UIGestureRecognizerDelegate {
    let lift = LiftGestureRecognizer()
    /// The card was lifted far or fast enough to close.
    var onClose: (() -> Void)?

    private weak var body: UIView?
    /// The height a close is measured against: the card's page preview.
    private let closeHeight: () -> CGFloat
    /// The body's vertical offset on screen, in the card's coordinates (negative is up).
    private let driver = SpringDriver(spring: Motion.cardReturnSpring, restDistance: CGFloat(Signposts.visualSettle))
    /// Where the card was when the finger caught it, as finger travel (a card below its place is
    /// rubber-banded, so its offset is turned back into the travel that shows it), and the
    /// finger's travel when the lift began (the direction lock's few points, paid back over
    /// `CardSwipe.takeUp` so the card does not jump).
    private var startOffset: CGFloat = 0
    private var takeUp: CGFloat = 0
    /// The last release's velocity in pt/s (negative up), for a throw that follows it.
    private var releaseVelocity: CGFloat = 0
    /// Start and target offsets of an active close flight (`fly(to:spring:completion:)`), nil while
    /// at rest, under a finger, or springing back so those keep full size and opacity.
    private var closeFlight: (start: CGFloat, target: CGFloat)?
    /// The active close flight's completion, held so `finishFlight()` can end it if the card
    /// leaves the window before its update link settles.
    private var closeCompletion: (() -> Void)?
    /// The close line (`CardSwipe.closeFraction` of the card, measured up): `.threshold` lifting
    /// past it, `.selection` dragging back under it (docs/ui-reference.md, "Haptics", rule 4).
    /// The close itself plays `.close` as the card starts flying (the gallery's `closeTab`).
    private var closeLatch = ThresholdLatch(threshold: .infinity, hysteresis: FixedChoices.hapticThresholdHysteresis)

    init(body: UIView, closeHeight: @escaping () -> CGFloat) {
        self.body = body
        self.closeHeight = closeHeight
        super.init()
        lift.delegate = self
        // The card's coordinates, which the body moves in: measured in the body's own, the
        // finger would seem to move as the body follows it.
        lift.space = body.superview
        lift.addTarget(self, action: #selector(handle(_:)))
        body.addGestureRecognizer(lift)
    }

    /// A finger is moving the card, or it is still springing back.
    var isActive: Bool { lift.state == .began || lift.state == .changed || driver.isRunning }
    /// A throw or return spring is currently running.
    var isFlying: Bool { driver.isRunning }
    /// Progress of an active close flight in 0...1, or nil when not closing (tests).
    var closeProgress: CGFloat? {
        guard let flight = closeFlight else { return nil }
        let span = flight.target - flight.start
        return span == 0 ? 1 : ((driver.value - flight.start) / span).clamped(to: 0...1)
    }

    /// The scale and opacity a closing card takes at `progress` (0 at the throw's start, 1 at its
    /// target): it shrinks toward `Motion.closeScale` and fades clear slightly before it clears the
    /// screen, keeping one close language across Plain (docs/ui-motion.md §3).
    static func closeLook(progress: CGFloat) -> (scale: CGFloat, alpha: CGFloat) {
        let p = progress.clamped(to: 0...1)
        let scale = 1 - (1 - Motion.closeScale) * p
        let alpha = 1 - min(1, p / 0.8)
        return (scale, alpha)
    }

    /// Back at rest with nothing running (the card goes back to the pool).
    func reset() {
        closeFlight = nil
        closeCompletion = nil
        driver.jump(to: 0)
        releaseVelocity = 0
        apply(0)
        if let body, body.alpha != 1 { body.alpha = 1 }
    }

    /// Sends the body to `offset` with `spring`, carrying the last release's velocity, then calls
    /// `completion` (a closing card flying off the screen, shrinking and fading as it rises).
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

    /// Ends an active close flight at once when the card leaves the window and its update link
    /// stops firing, applying the target state and running the flight's completion once.
    func finishFlight() {
        guard let flight = closeFlight else { return }
        driver.jump(to: flight.target)
        apply(flight.target)
        let completion = closeCompletion
        closeFlight = nil
        closeCompletion = nil
        completion?()
    }

    /// Advances a running flight by `delta` seconds without a display (tests).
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
            // After the frame is applied, from the card's on-screen offset.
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

    /// The finger's travel, with the lock's few points taken up, as the card's offset: 1:1 up,
    /// rubber-banded down.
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

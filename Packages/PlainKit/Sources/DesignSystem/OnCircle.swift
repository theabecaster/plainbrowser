#if canImport(UIKit)
import UIKit

/// How a round icon button that toggles in place shows that it is on (docs/ui-motion.md, "On is
/// a circle"): the search field's microphone and Browse for Me, the bars' Messages.
///
/// Turning on is one thing, not three: a circle grows out of the glyph from where the finger is.
/// Inside it the glyph is filled and in the accent, outside it the outline is untouched. At rest
/// that circle is the disc, with clear room around the glyph at every side. Turning off runs the
/// same circle back to the same point. Two Core Animation masks on one spring, nothing per frame.
///
/// A view its button lays over its whole bounds. It draws the outline itself, or takes the one
/// the button already draws (`outline`), which then stays exactly as it was while off.
///
/// It is felt too, here and nowhere else (owner, 2026-12-22): a turn a person's tap asked for plays
/// one haptic as the circle's edge passes the glyph's: `tap` on, `selection`, lighter, off. The
/// button says when a finger comes down (`pressed`); a turn with no press behind it is silent.
@available(iOSApplicationExtension, unavailable)
public final class OnCircle: UIView {
    /// The disc in a 44 pt target. A bar's glyphs keep their size at every text size, and so does
    /// their disc.
    public static let side: CGFloat = 40

    /// The outline drawn here; nil when the button draws its own.
    private let glyph: UIImageView?
    private let onLook = UIView()
    private let onGlyph = UIImageView()
    /// Around the filled glyph, which keeps its own scale (`onScale`) at all times: a turn moves
    /// this one, from or to the outline's size.
    private let onGlyphHost = UIView()
    private let circle = CALayer()
    /// What `circle` leaves of the outline: a ring whose hole is the circle.
    private let ring = CALayer()
    private static let ringRadius: CGFloat = 60
    /// Holds `ring`, and undoes the outline's own scale during a turn: the hole stays the circle's.
    private let ringHost = CALayer()
    /// The outline's view: `ring` masks it.
    private let offLook: UIView

    public private(set) var isOn = false
    /// Where the circle starts, and ends when it goes: from the middle.
    public private(set) var origin = CGPoint.zero
    /// The press a turn answers: where it came down, and whether it was a tap to feel (a finger
    /// or VoiceOver, never the pointer).
    private var press: (point: CGPoint?, isFelt: Bool, time: CFTimeInterval)?
    /// A turn later than this after the finger lifts is not the press's: a refused tap never lends its
    /// place or its haptic to a change that comes by itself.
    private static let pressLasts: CFTimeInterval = 1
    /// The turn on screen: when it began, how long it lasts and its parts, to go on with if the
    /// button leaves the window and comes back meanwhile (`didMoveToWindow`).
    private var turning: (began: CFTimeInterval, lasts: CFTimeInterval, parts: [(layer: CALayer, key: String, animation: CAAnimation)])?
    private var feeling: DispatchWorkItem?
    /// The haptic on its way, for the tests.
    public private(set) var pendingHaptic: Haptic?

    /// The disc's side.
    public var discSide: CGFloat = OnCircle.side { didSet { if discSide != oldValue { stand() } } }
    public var symbolConfiguration: UIImage.SymbolConfiguration? {
        didSet {
            glyph?.preferredSymbolConfiguration = symbolConfiguration
            onGlyph.preferredSymbolConfiguration = symbolConfiguration
        }
    }
    /// The filled glyph's size in the disc against the outline's: under 1 for a wide glyph that
    /// would come too close to the edge. Both shrink with the circle, so its edge never splits them.
    public var onScale: CGFloat = 1 { didSet { if onScale != oldValue { stand() } } }
    /// Moves the filled glyph onto an outline the button draws, where their boxes differ.
    public var glyphOffset: CGFloat = 0 { didSet { if glyphOffset != oldValue { setNeedsLayout() } } }
    /// The outline's color, when it is drawn here.
    public var offColor: UIColor = Palette.textSecondary { didSet { glyph?.tintColor = offColor } }
    /// The filled glyph's color, and at a fifth the disc's.
    public var onColor: UIColor = Palette.accentOnGlass { didSet { if onColor != oldValue { applyOnColor() } } }

    /// `outline`: the view that shows the glyph while off, when the button has one of its own.
    public init(outline: UIView? = nil) {
        glyph = outline == nil ? UIImageView() : nil
        offLook = outline ?? UIView()
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        onGlyph.contentMode = .center
        circle.backgroundColor = UIColor.black.cgColor
        ring.borderColor = UIColor.black.cgColor
        ring.bounds.size = CGSize(width: 2 * Self.ringRadius, height: 2 * Self.ringRadius)
        ring.cornerRadius = Self.ringRadius
        onLook.layer.mask = circle
        ringHost.addSublayer(ring)
        offLook.layer.mask = ringHost
        if let glyph {
            glyph.contentMode = .center
            glyph.tintColor = offColor
            offLook.addSubview(glyph)
            addSubview(offLook)
        }
        onGlyphHost.addSubview(onGlyph)
        onLook.addSubview(onGlyphHost)
        addSubview(onLook)
        applyOnColor()
        stand()
        NotificationCenter.default.addObserver(
            self, selector: #selector(motionSettingChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    @objc private func motionSettingChanged() { settle() }

    /// The system's bar takes its items out and puts them back when it ranks them again, as Messages
    /// comes and goes; out of a window, a layer loses its animations. The turn goes on from the
    /// moment it had come to.
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, let turning, CACurrentMediaTime() < turning.began + turning.lasts else { return }
        for part in turning.parts {
            part.animation.beginTime = part.layer.convertTime(turning.began, from: nil)
            part.layer.add(part.animation, forKey: part.key)
        }
    }

    /// At once as `isOn` says, whatever was moving.
    private func settle() {
        turning = nil
        for layer in [circle, ring] { layer.removeAllAnimations() }
        for layer in [onGlyphHost.layer, offLook.layer, ringHost] { layer.removeAnimation(forKey: "turnScale") }
        for view in [onLook, offLook] { view.layer.removeAnimation(forKey: "opacity") }
        UIView.performWithoutAnimation(stand)
    }

    private func applyOnColor() {
        onLook.backgroundColor = onColor.withAlphaComponent(0.2)
        onGlyph.tintColor = onColor
    }

    /// The outline and the filled form.
    public func setImages(off: UIImage?, on: UIImage?) {
        glyph?.image = off
        onGlyph.image = on ?? off
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let middle = CGPoint(x: bounds.midX, y: bounds.midY)
        let views: [UIView] = (glyph.map { [offLook, $0] } ?? []) + [onLook, onGlyphHost, onGlyph]
        for view in views {
            let center = view === onGlyphHost ? CGPoint(x: middle.x, y: middle.y + glyphOffset) : middle
            // Not the frame: the nudge scales a glyph.
            if view.bounds.size != bounds.size { view.bounds.size = bounds.size }
            if view.center != center { view.center = center }
        }
        stand()
    }

    /// The disc and the glyphs as they stand on, for the tests.
    public var discFrame: CGRect {
        CGRect(x: bounds.midX - discSide / 2, y: bounds.midY - discSide / 2, width: discSide, height: discSide)
    }
    public var glyphSizes: [CGSize] {
        let on = onGlyph.intrinsicContentSize
        return [glyph?.intrinsicContentSize, CGSize(width: on.width * onScale, height: on.height * onScale)].compactMap { $0 }
    }
    /// The circle's radius and the hole's it leaves, as they stand, for the tests.
    public var radii: [CGFloat] { [circle.bounds.width / 2, Self.ringRadius - ring.borderWidth] }

    /// A finger, or the pointer, came down on the button. Readies the haptic its turn would end on.
    public func pressed(_ touch: UITouch) {
        pressed(at: touch.location(in: self), isFelt: touch.type != .indirectPointer)
    }

    /// `point` nil: VoiceOver's tap, which has no place.
    public func pressed(at point: CGPoint?, isFelt: Bool) {
        press = (point, isFelt, CACurrentMediaTime())
        if isFelt { Self.haptic(on: !isOn).prepare(in: self) }
    }

    /// The finger lifted, however long it was down: the turn it asks for comes now.
    public func pressEnded() { press?.time = CACurrentMediaTime() }

    /// The press ended as no tap.
    public func pressCancelled() { press = nil }

    /// On, the commit; off, the tick, the lightest there is, as a gesture that takes its outcome back.
    private static func haptic(on: Bool) -> Haptic { on ? .tap : .selection }

    /// The haptic of a turn that starts now, `Motion.optionTurnFelt` into it (Reduce Motion: into
    /// the fade). A turn the other way takes this one's place.
    private func feel(_ on: Bool) {
        let haptic = Self.haptic(on: on)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingHaptic = nil
            if window != nil { haptic.play(in: self) }
        }
        feeling = work
        pendingHaptic = haptic
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.optionTurnFelt, execute: work)
    }

    /// Turns on or off where it stands, from the press it answers where there was one.
    public func setOn(_ on: Bool, animated: Bool) {
        // The same state again, as the bars set it on every update, leaves a press under way alone.
        guard on != isOn else { return }
        let press = press.flatMap { CACurrentMediaTime() - $0.time < Self.pressLasts ? $0 : nil }
        self.press = nil
        let touch = press?.point
        feeling?.cancel()
        pendingHaptic = nil
        let moves = animated && window != nil && UIView.areAnimationsEnabled
        // One transaction for where the turn ends and the way there. `stand` has its own, and with
        // none open around it that one went to the screen at once: the outline showed for a frame or
        // two as Messages turned off beside a page, until the animations came with the pane's layout.
        CATransaction.begin()
        defer { CATransaction.commit() }
        let isTurning = circle.animation(forKey: "bounds") != nil
        if on, !isTurning {
            // Out of the glyph's own ink, not from beside it, however far off the finger is.
            let ink = (glyph ?? onGlyph).intrinsicContentSize
            let reach = CGSize(width: ink.width * 0.3, height: ink.height * 0.3)
            let from = touch.map { CGPoint(x: $0.x - bounds.midX, y: $0.y - bounds.midY) } ?? .zero
            origin = CGPoint(x: min(max(from.x, -reach.width), reach.width), y: min(max(from.y, -reach.height), reach.height))
            stand()
        }
        isOn = on
        guard moves else { return settle() }
        if press?.isFelt == true { feel(on) }
        if Motion.prefersCrossfade {
            fade()
        } else {
            turn(from: isTurning)
        }
    }

    /// Reduce Motion: the two looks, from what is on screen to where they stand.
    private func fade() {
        let looks = [offLook.layer, onLook.layer]
        let starts = looks.map { ($0.animation(forKey: "opacity") == nil ? $0 : $0.presentation() ?? $0).opacity }
        UIView.performWithoutAnimation(stand)
        turning = (CACurrentMediaTime(), Motion.crossfadeDuration, [])
        for (layer, start) in zip(looks, starts) { add("opacity", [start, layer.opacity], to: layer) }
    }

    /// The circle from what is on screen to where it stands, both masks and the glyph by one spring.
    private func turn(from isTurning: Bool) {
        let starts = [circle, ring].map { drawn($0, isTurning) }.map { ($0.bounds.width / 2, $0.borderWidth, $0.position) }
        let startScale = isTurning
            ? drawn(onGlyphHost.layer, true).transform.m11 * onScale
            : isOn ? 1 : onScale
        stand()
        turning = (CACurrentMediaTime(), Self.turnLasts, [])
        let radii = Self.values(from: starts[0].0, to: circle.bounds.width / 2)
        add("bounds", radii.map { NSValue(cgRect: CGRect(x: 0, y: 0, width: 2 * $0, height: 2 * $0)) }, to: circle)
        add("cornerRadius", radii, to: circle)
        add("borderWidth", Self.values(from: starts[1].1, to: ring.borderWidth), to: ring)
        for (layer, start) in zip([circle, ring], starts) {
            let x = Self.values(from: start.2.x, to: layer.position.x), y = Self.values(from: start.2.y, to: layer.position.y)
            add("position", zip(x, y).map { NSValue(cgPoint: CGPoint(x: $0, y: $1)) }, to: layer)
        }
        guard onScale != 1 else { return }
        // The layers' own scale never changes: on, the outline is wholly masked; off, the filled one.
        let scales = Self.values(from: startScale, to: isOn ? onScale : 1)
        // The filled glyph's own scale stays out of it: animated on the image view itself, by either
        // key path, a turn was drawn times the 0.8 it already had, and jumped at both its ends
        // (recorded on iOS 27.2).
        for (layer, values) in [(onGlyphHost.layer, scales.map { $0 / onScale }), (offLook.layer, scales), (ringHost, scales.map { 1 / $0 })] {
            add("transform", values.map { NSValue(caTransform3D: CATransform3DMakeScale($0, $0, 1)) }, to: layer, as: "turnScale")
        }
    }

    private func drawn(_ layer: CALayer, _ isTurning: Bool) -> CALayer {
        isTurning ? layer.presentation() ?? layer : layer
    }

    /// How long `optionTurn` takes to come to rest.
    private static let turnLasts = CASpringAnimation(perceptualDuration: Motion.optionTurn.duration, bounce: 0).settlingDuration

    /// What `optionTurn` takes from `start` to `end`, in even steps.
    static func values(from start: CGFloat, to end: CGFloat) -> [CGFloat] {
        (0...60).map { step in
            start + (end - start) * CGFloat(Motion.optionTurn.value(target: 1.0, time: turnLasts * Double(step) / 60))
        }
    }

    /// The spring's values as keyframes, so the hole can undo a scale exactly, from the turn's own
    /// moment, which `didMoveToWindow` goes on from.
    private func add(_ keyPath: String, _ values: [Any], to layer: CALayer, as key: String? = nil) {
        let turn = CAKeyframeAnimation(keyPath: keyPath)
        turn.values = values
        turn.duration = turning?.lasts ?? Self.turnLasts
        turn.fillMode = .backwards
        turn.beginTime = layer.convertTime(turning?.began ?? CACurrentMediaTime(), from: nil)
        turn.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        layer.add(turn, forKey: key ?? keyPath)
        turning?.parts.append((layer, key ?? keyPath, turn))
    }

    /// Everything as `isOn` says. Reduce Motion: the circle is whole, and the two looks fade.
    private func stand() {
        let fades = Motion.prefersCrossfade
        offLook.alpha = fades && isOn ? 0 : 1
        onLook.alpha = fades && !isOn ? 0 : 1
        onGlyph.transform = CGAffineTransform(scaleX: onScale, y: onScale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let isWhole = fades || isOn
        let radius = isWhole ? discSide / 2 : 0
        let middle = CGPoint(x: bounds.midX + (isWhole ? 0 : origin.x), y: bounds.midY + (isWhole ? 0 : origin.y))
        circle.bounds = CGRect(x: 0, y: 0, width: 2 * radius, height: 2 * radius)
        circle.cornerRadius = radius
        circle.position = middle
        ring.borderWidth = Self.ringRadius - (fades ? 0 : radius)
        ringHost.frame = offLook.bounds
        // The button's own outline has its own place in the button.
        ring.position = glyph == nil && offLook.superview != nil ? convert(middle, to: offLook) : middle
        CATransaction.commit()
    }

    /// The glyph swells once inside its disc: it still listens. Reduce Motion: it dims and comes back.
    public func nudge() {
        let reduced = Motion.prefersCrossfade
        UIView.animateKeyframes(
            withDuration: Motion.micNudgeDuration, delay: 0, options: [.allowUserInteraction, .calculationModeCubic]
        ) {
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.4) {
                if reduced { self.onGlyph.alpha = 0.35 } else { self.onGlyph.transform = self.onGlyph.transform.scaledBy(x: 1.45, y: 1.45) }
            }
            UIView.addKeyframe(withRelativeStartTime: 0.4, relativeDuration: 0.6) {
                self.onGlyph.alpha = 1
                self.onGlyph.transform = CGAffineTransform(scaleX: self.onScale, y: self.onScale)
            }
        }
    }
}
#endif

#if canImport(UIKit)
import DesignSystem
import UIKit

/// The search field's trailing end: Copy, the microphone, Browse for Me and the clear button, each
/// always the same button in the same place (docs/state-rules.md, "The field's options"). It is
/// the field's one right view for good, so a change is only a change of what shows in it, and it
/// moves in order: what leaves fades and shrinks a little, what stays slides to its place, what is
/// new arrives (docs/ui-motion.md, "The field's options changing").
final class FieldOptions: UIView {
    /// From the trailing end inward.
    enum Option: Int, CaseIterable { case copy, clear, browse, mic }

    /// How a button is drawn: the glyph, and whether it is on (the disc behind it, the accent).
    struct Face: Equatable {
        var symbol: String
        var isOn = false
        var isAccent = false
    }

    /// The most options that show at once.
    static let most = 2
    static let size = CGSize(width: CGFloat(most) * Metrics.tapTarget, height: Metrics.tapTarget)

    let copyLink = FieldOptionButton(face: Face(symbol: "link", isAccent: true))
    let clearText = FieldOptionButton(face: Face(symbol: "xmark.circle.fill"))
    let browse = FieldOptionButton(face: Face(symbol: "binoculars"), turnsOn: true)
    let mic = FieldOptionButton(face: Face(symbol: "mic"), turnsOn: true)
    /// What shows, from the trailing end inward.
    private(set) var shown: [Option] = []
    /// The field's height: the discs keep the same room inside its round end at every height.
    var fieldHeight: CGFloat = Metrics.tapTarget {
        didSet {
            guard fieldHeight != oldValue else { return }
            for option in Option.allCases { button(option).fieldHeight = fieldHeight }
        }
    }
    /// The room the options take from the field's text.
    var room: CGFloat { CGFloat(shown.count) * Metrics.tapTarget }

    init() {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        for option in Option.allCases {
            let button = button(option)
            button.frame.size = CGSize(width: Metrics.tapTarget, height: Metrics.tapTarget)
            Self.setInk(button, shown: false)
            addSubview(button)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func button(_ option: Option) -> FieldOptionButton {
        switch option {
        case .copy: copyLink
        case .clear: clearText
        case .browse: browse
        case .mic: mic
        }
    }

    /// Only a button that is seen takes a touch, where it is seen: during a change one that is
    /// still to arrive stands at its place already. The rest of the view is the field's text.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        seen(at: point) != nil
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        return seen(at: point)
    }

    private func seen(at point: CGPoint) -> FieldOptionButton? {
        shown.lazy.map(button).first {
            let drawn = $0.layer.presentation() ?? $0.layer
            let half = Metrics.tapTarget / 2
            return drawn.opacity > 0.4 && abs(point.x - drawn.position.x) <= half && abs(point.y - drawn.position.y) <= half
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (place, option) in shown.enumerated() where button(option).center != center(at: place) {
            button(option).center = center(at: place)
        }
    }

    private func center(at place: Int) -> CGPoint {
        let inset = (CGFloat(place) + 0.5) * Metrics.tapTarget
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        return CGPoint(x: isRTL ? inset : bounds.width - inset, y: bounds.midY)
    }

    private static func setInk(_ button: UIView, shown: Bool) {
        button.alpha = shown ? 1 : 0
        button.transform = shown || Motion.prefersCrossfade ? .identity : CGAffineTransform(scaleX: Motion.closeScale, y: Motion.closeScale)
    }

    /// Shows `next`, from the trailing end inward. Every part starts from what is on screen, so a
    /// change in the middle of another turns it around.
    /// `delay`: what leaves waits this long, for a button that turns off first.
    func show(_ next: [Option], animated: Bool, after delay: TimeInterval = 0) {
        guard next != shown else { return }
        let leaving = shown.filter { !next.contains($0) }
        let arriving = next.filter { !shown.contains($0) }
        let sliding = next.enumerated().filter { shown.contains($0.element) && button($0.element).center != center(at: $0.offset) }
        shown = next
        for option in Option.allCases { button(option).isUserInteractionEnabled = next.contains(option) }
        let place = {
            for (offset, option) in sliding { self.button(option).center = self.center(at: offset) }
        }
        guard animated, window != nil, UIView.areAnimationsEnabled else {
            UIView.performWithoutAnimation {
                leaving.forEach { Self.setInk(button($0), shown: false) }
                place()
                for (offset, option) in next.enumerated() where arriving.contains(option) {
                    button(option).center = center(at: offset)
                    Self.setInk(button(option), shown: true)
                }
            }
            return
        }
        // Reduce Motion: what stays takes its place inside the same fade.
        if Motion.prefersCrossfade, !sliding.isEmpty, delay == 0 {
            return Motion.crossfade(self) {
                leaving.forEach { Self.setInk(self.button($0), shown: false) }
                place()
                for (offset, option) in next.enumerated() where arriving.contains(option) {
                    self.button(option).center = self.center(at: offset)
                    Self.setInk(self.button(option), shown: true)
                }
            }
        }
        let options: UIView.AnimationOptions = [.beginFromCurrentState, .allowUserInteraction]
        var start = delay
        if !leaving.isEmpty {
            UIView.animate(withDuration: Motion.stepFadeOut, delay: start, options: [options, .curveLinear]) {
                leaving.forEach { Self.setInk(self.button($0), shown: false) }
            }
            start += Motion.stepFadeOut
        }
        if !sliding.isEmpty {
            UIView.animate(
                springDuration: Motion.quickSpring.duration, bounce: 0, initialSpringVelocity: 0, delay: start, options: options,
                animations: place
            )
            start += Motion.stepFadeOut
        }
        guard !arriving.isEmpty else { return }
        for (offset, option) in next.enumerated() where arriving.contains(option) {
            let button = button(option)
            // Out of sight it is put where it arrives; still on its way out, it comes back from there.
            let ink = button.layer.presentation()?.opacity ?? 0
            if ink < 0.05 { UIView.performWithoutAnimation { button.center = center(at: offset) } }
        }
        UIView.animate(withDuration: Motion.suggestionFade, delay: start, options: [options, .curveEaseOut]) {
            for (offset, option) in next.enumerated() where arriving.contains(option) {
                self.button(option).center = self.center(at: offset)
                Self.setInk(self.button(option), shown: true)
            }
        }
    }
}

/// One option: a glyph, and the disc behind it while it is on. Both come from one rule
/// (`side(for:)`), so Browse for Me armed and the microphone listening are a pair, and the widest
/// glyph (the binoculars) sits inside the disc with clear room at every side.
///
/// Turning on is one thing, not three: a circle grows out of the glyph from where the finger is.
/// Inside it the glyph is filled and in the accent, outside it the outline is untouched. At rest
/// that circle is the disc. Turning off runs the same circle back to the same point.
final class FieldOptionButton: UIButton {
    /// The glyph's two looks, dimmed together under a finger.
    private let art = UIView()
    private let glyph = UIImageView()
    /// The on look: the disc's color and the filled glyph, seen through `circle`.
    private let onLook = UIView()
    private let onGlyph = UIImageView()
    private let circle = CALayer()
    /// What `circle` leaves of the outline: a ring whose hole is the circle.
    private let offLook = UIView()
    private let ring = CALayer()
    private static let ringRadius: CGFloat = 60
    private(set) var face: FieldOptions.Face
    /// The microphone and Browse for Me: a tap turns them on or off.
    private let turnsOn: Bool
    /// Where the finger came down, for the circle to start from.
    private var touch: CGPoint?
    /// Where the circle starts, and ends when it goes: from the button's middle.
    private(set) var origin = CGPoint.zero

    /// The room between a disc and the field's round end, all around.
    static let edgeRoom: CGFloat = 4
    var fieldHeight: CGFloat = Metrics.tapTarget {
        didSet { if fieldHeight != oldValue { fit() } }
    }
    private var side: CGFloat = 40

    /// The disc's side: by the user's text size, never closer to the field's edge than `edgeRoom`,
    /// and with a gap to the disc in the next 44 pt target.
    static func side(for traits: UITraitCollection, fieldHeight: CGFloat) -> CGFloat {
        let scaled = UIFontMetrics(forTextStyle: .body).scaledValue(for: 40, compatibleWith: traits)
        return min(max(scaled.rounded(), 34), 40, max(fieldHeight - 2 * edgeRoom, 28))
    }

    /// The glyphs' point size in a disc of `side`: the binoculars, one and a half times as wide as
    /// the type they are set in, then fill under two thirds of it.
    static func pointSize(inDisc side: CGFloat) -> CGFloat { side * 0.41 }

    init(face: FieldOptions.Face, turnsOn: Bool = false) {
        self.face = face
        self.turnsOn = turnsOn
        super.init(frame: .zero)
        maximumContentSizeCategory = .extraExtraExtraLarge
        art.isUserInteractionEnabled = false
        addSubview(art)
        for image in [glyph, onGlyph] { image.contentMode = .center }
        onLook.backgroundColor = Palette.accentOnGlass.withAlphaComponent(0.2)
        onGlyph.tintColor = Palette.accentOnGlass
        circle.backgroundColor = UIColor.black.cgColor
        ring.borderColor = UIColor.black.cgColor
        ring.bounds.size = CGSize(width: 2 * Self.ringRadius, height: 2 * Self.ringRadius)
        ring.cornerRadius = Self.ringRadius
        onLook.layer.mask = circle
        offLook.layer.mask = ring
        offLook.addSubview(glyph)
        onLook.addSubview(onGlyph)
        art.addSubview(offLook)
        art.addSubview(onLook)
        setSymbol()
        fit()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (button: Self, _) in button.fit() }
        NotificationCenter.default.addObserver(
            self, selector: #selector(motionSettingChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func motionSettingChanged() { stand() }

    private func setSymbol() {
        glyph.image = UIImage(systemName: face.symbol)
        onGlyph.image = UIImage(systemName: face.symbol + ".fill") ?? glyph.image
    }

    private func fit() {
        side = Self.side(for: traitCollection, fieldHeight: fieldHeight)
        let symbol = UIImage.SymbolConfiguration(pointSize: Self.pointSize(inDisc: side), weight: .regular)
        glyph.preferredSymbolConfiguration = symbol
        onGlyph.preferredSymbolConfiguration = symbol
        stand()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for view in [art, offLook, glyph, onLook, onGlyph] where view.bounds.size != bounds.size {
            // Not the frame: the nudge scales a glyph.
            view.bounds.size = bounds.size
            view.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        stand()
    }

    /// The disc and the glyphs as they stand on, in the button, for the tests.
    var discFrame: CGRect { CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side) }
    var glyphSizes: [CGSize] { [glyph, onGlyph].map(\.intrinsicContentSize) }
    /// The circle's radius and the hole's it leaves, as they stand, for the tests.
    var radii: [CGFloat] { [circle.bounds.width / 2, Self.ringRadius - ring.borderWidth] }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        self.touch = touch.location(in: self)
        return super.beginTracking(touch, with: event)
    }

    override func cancelTracking(with event: UIEvent?) {
        touch = nil
        super.cancelTracking(with: event)
    }

    /// Turns the button to `next` where it stands.
    func setFace(_ next: FieldOptions.Face, animated: Bool) {
        guard next != face else { return }
        let previous = face
        let moves = animated && window != nil && alpha > 0 && UIView.areAnimationsEnabled
        let turns = next.isOn != previous.isOn
        let isTurning = circle.animation(forKey: "bounds") != nil
        if turns, next.isOn, !isTurning {
            // Out of the glyph's own ink, not from beside it, however far off the finger is.
            let ink = glyph.intrinsicContentSize
            let reach = CGSize(width: ink.width * 0.3, height: ink.height * 0.3)
            let from = touch.map { CGPoint(x: $0.x - bounds.midX, y: $0.y - bounds.midY) } ?? .zero
            origin = CGPoint(x: min(max(from.x, -reach.width), reach.width), y: min(max(from.y, -reach.height), reach.height))
            stand()
        }
        touch = nil
        face = next
        if next.symbol != previous.symbol {
            // The glyph itself changes (Copy to its check mark).
            if moves { Motion.crossfade(art, changes: { self.setSymbol() }) } else { setSymbol() }
        }
        guard moves, turns else {
            if turns { for layer in [circle, ring] { layer.removeAllAnimations() } }
            return stand()
        }
        if Motion.prefersCrossfade {
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                animations: stand
            )
        } else {
            turn(from: isTurning)
        }
    }

    /// The circle from what is on screen to `face`, both masks by one spring.
    private func turn(from isTurning: Bool) {
        let starts = [circle, ring].map { layer -> [String: Any] in
            let drawn = isTurning ? layer.presentation() ?? layer : layer
            return [
                "bounds": NSValue(cgRect: drawn.bounds), "cornerRadius": drawn.cornerRadius,
                "borderWidth": drawn.borderWidth, "position": NSValue(cgPoint: drawn.position),
            ]
        }
        stand()
        for (layer, start) in zip([circle, ring], starts) {
            for key in layer === circle ? ["bounds", "cornerRadius", "position"] : ["borderWidth", "position"] {
                let spring = CASpringAnimation(perceptualDuration: Motion.optionTurn.duration, bounce: 0)
                spring.keyPath = key
                spring.fromValue = start[key]
                spring.duration = spring.settlingDuration
                spring.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
                layer.add(spring, forKey: key)
            }
        }
    }

    /// Everything as `face` says. Reduce Motion: the circle is whole, and the two looks fade.
    private func stand() {
        let fades = Motion.prefersCrossfade
        glyph.tintColor = face.isAccent ? Palette.accentOnGlass : Palette.textSecondary
        offLook.alpha = fades && face.isOn ? 0 : 1
        onLook.alpha = fades && !face.isOn ? 0 : 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let isWhole = fades || face.isOn
        let radius = isWhole ? side / 2 : 0
        let middle = CGPoint(x: bounds.midX + (isWhole ? 0 : origin.x), y: bounds.midY + (isWhole ? 0 : origin.y))
        circle.bounds = CGRect(x: 0, y: 0, width: 2 * radius, height: 2 * radius)
        circle.cornerRadius = radius
        ring.borderWidth = Self.ringRadius - (fades ? 0 : radius)
        for layer in [circle, ring] { layer.position = middle }
        CATransaction.commit()
    }

    override var isHighlighted: Bool {
        didSet {
            // One that turns on and off answers with its circle: a dimmed glyph before it would
            // read as one button leaving and another coming.
            guard isHighlighted != oldValue, !turnsOn else { return }
            UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.art.alpha = self.isHighlighted ? 0.5 : 1
            }
        }
    }

    /// The glyph swells once inside its disc: it still listens. Reduce Motion: it dims and comes back.
    func nudge() {
        let reduced = Motion.prefersCrossfade
        UIView.animateKeyframes(
            withDuration: Motion.micNudgeDuration, delay: 0, options: [.allowUserInteraction, .calculationModeCubic]
        ) {
            UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.4) {
                if reduced { self.onGlyph.alpha = 0.35 } else { self.onGlyph.transform = CGAffineTransform(scaleX: 1.45, y: 1.45) }
            }
            UIView.addKeyframe(withRelativeStartTime: 0.4, relativeDuration: 0.6) {
                self.onGlyph.alpha = 1
                self.onGlyph.transform = .identity
            }
        }
    }
}
#endif

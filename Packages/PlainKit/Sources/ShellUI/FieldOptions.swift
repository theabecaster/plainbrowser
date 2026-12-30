#if canImport(UIKit)
import DesignSystem
import UIKit

/// The search field's trailing end (docs/state-rules.md, "The field's options"). It is the field's one right view for good, so a change moves
/// in order: what leaves fades, what stays slides, what is new arrives (docs/ui-motion.md, "The field's options changing").
final class FieldOptions: UIView {
    /// From the trailing end inward.
    enum Option: Int, CaseIterable { case copy, clear, browse, mic }

    struct Face: Equatable {
        var symbol: String
        var isOn = false
        var isAccent = false
    }

    /// The most options that show at once.
    static let most = 2
    static let size = CGSize(width: CGFloat(most) * Metrics.tapTarget, height: Metrics.tapTarget)

    var copyLink: FieldOptionButton { button(.copy) }
    var clearText: FieldOptionButton { button(.clear) }
    var browse: FieldOptionButton { button(.browse) }
    var mic: FieldOptionButton { button(.mic) }
    /// Made when first asked for: one the launch's first frame doesn't show would only hold that frame up.
    private var made: [Option: FieldOptionButton] = [:]
    /// Gives a new button its name and what it does.
    private let setUp: (Option, FieldOptionButton) -> Void
    private(set) var shown: [Option] = []
    /// The discs keep the same room inside the field's round end at every height.
    var fieldHeight: CGFloat = Metrics.tapTarget {
        didSet {
            guard fieldHeight != oldValue else { return }
            for button in made.values { button.fieldHeight = fieldHeight }
        }
    }
    var room: CGFloat { CGFloat(shown.count) * Metrics.tapTarget }

    init(setUp: @escaping (Option, FieldOptionButton) -> Void = { _, _ in }) {
        self.setUp = setUp
        super.init(frame: CGRect(origin: .zero, size: Self.size))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func button(_ option: Option) -> FieldOptionButton {
        made[option] ?? make(option)
    }

    func madeButton(_ option: Option) -> FieldOptionButton? { made[option] }

    private func make(_ option: Option) -> FieldOptionButton {
        let button = switch option {
        case .copy: FieldOptionButton(face: Face(symbol: "link", isAccent: true))
        case .clear: FieldOptionButton(face: Face(symbol: "xmark.circle.fill"))
        case .browse: FieldOptionButton(face: Face(symbol: "binoculars"), turnsOn: true)
        case .mic: FieldOptionButton(face: Face(symbol: "mic"), turnsOn: true)
        }
        made[option] = button
        // Also when first asked for inside an animation.
        UIView.performWithoutAnimation {
            button.frame.size = CGSize(width: Metrics.tapTarget, height: Metrics.tapTarget)
            button.fieldHeight = fieldHeight
            button.isUserInteractionEnabled = false
            Self.setInk(button, shown: false)
            setUp(option, button)
            addSubview(button)
            button.layoutIfNeeded()
        }
        return button
    }

    /// One a turn of the main thread.
    func makeTheRest() {
        guard let next = Option.allCases.first(where: { made[$0] == nil }) else { return }
        _ = button(next)
        DispatchQueue.main.async { [weak self] in self?.makeTheRest() }
    }

    /// During a change, a button still to arrive stands at its place already.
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

    /// `next`: from the trailing end inward. Every part starts from what is on screen, so a change in the middle of another turns it around.
    /// `delay`: what leaves waits this long, for a button that turns off first.
    func show(_ next: [Option], animated: Bool, after delay: TimeInterval = 0) {
        guard next != shown else { return }
        let leaving = shown.filter { !next.contains($0) }
        let arriving = next.filter { !shown.contains($0) }
        let sliding = next.enumerated().filter { shown.contains($0.element) && button($0.element).center != center(at: $0.offset) }
        shown = next
        arriving.forEach { _ = button($0) }
        for (option, button) in made { button.isUserInteractionEnabled = next.contains(option) }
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
            // Still on its way out, it comes back from there.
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

/// A glyph, and the disc behind it while it is on (`OnCircle`).
final class FieldOptionButton: UIButton {
    private let art = OnCircle()
    private(set) var face: FieldOptions.Face
    /// The microphone and Browse for Me: a tap turns them on or off.
    private let turnsOn: Bool
    /// Where the circle starts and ends.
    var origin: CGPoint { art.origin }

    static let edgeRoom: CGFloat = 4
    var fieldHeight: CGFloat = Metrics.tapTarget {
        didSet { if fieldHeight != oldValue { fit() } }
    }

    /// By the user's text size, never closer to the field's edge than `edgeRoom`, and with a gap to the next disc.
    static func side(for traits: UITraitCollection, fieldHeight: CGFloat) -> CGFloat {
        let scaled = UIFontMetrics(forTextStyle: .body).scaledValue(for: OnCircle.side, compatibleWith: traits)
        return min(max(scaled.rounded(), 34), OnCircle.side, max(fieldHeight - 2 * edgeRoom, 28))
    }

    /// The binoculars, one and a half times as wide as their type, then fill under two thirds of the disc.
    static func pointSize(inDisc side: CGFloat) -> CGFloat { side * 0.41 }

    init(face: FieldOptions.Face, turnsOn: Bool = false) {
        self.face = face
        self.turnsOn = turnsOn
        super.init(frame: .zero)
        maximumContentSizeCategory = .extraExtraExtraLarge
        addSubview(art)
        setSymbol()
        applyColor()
        fit()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (button: Self, _) in button.fit() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setSymbol() {
        art.setImages(off: UIImage(systemName: face.symbol), on: UIImage(systemName: face.symbol + ".fill"))
    }

    private func applyColor() { art.offColor = face.isAccent ? Palette.accentOnGlass : Palette.textSecondary }

    private func fit() {
        art.discSide = Self.side(for: traitCollection, fieldHeight: fieldHeight)
        art.symbolConfiguration = UIImage.SymbolConfiguration(pointSize: Self.pointSize(inDisc: art.discSide), weight: .regular)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if art.frame != bounds { art.frame = bounds }
        art.layoutIfNeeded()
    }

    /// For the tests.
    var discFrame: CGRect { art.discFrame }
    var glyphSizes: [CGSize] { art.glyphSizes }
    var radii: [CGFloat] { art.radii }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        if turnsOn { art.pressed(touch) }
        return super.beginTracking(touch, with: event)
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        art.pressEnded()
        super.endTracking(touch, with: event)
    }

    override func cancelTracking(with event: UIEvent?) {
        art.pressCancelled()
        super.cancelTracking(with: event)
    }

    override func accessibilityActivate() -> Bool {
        if turnsOn, UIAccessibility.isVoiceOverRunning { art.pressed(at: nil, isFelt: true) }
        return super.accessibilityActivate()
    }

    func setFace(_ next: FieldOptions.Face, animated: Bool) {
        guard next != face else { return }
        let previous = face
        let moves = animated && window != nil && alpha > 0 && UIView.areAnimationsEnabled
        face = next
        if next.symbol != previous.symbol {
            if moves { Motion.crossfade(art, changes: { self.setSymbol() }) } else { setSymbol() }
        }
        applyColor()
        art.setOn(next.isOn, animated: moves)
    }

    override var isHighlighted: Bool {
        didSet {
            // A dimmed glyph before the circle would read as one button leaving and another coming.
            guard isHighlighted != oldValue, !turnsOn else { return }
            UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.art.alpha = self.isHighlighted ? 0.5 : 1
            }
        }
    }

    /// It still listens.
    func nudge() { art.nudge() }
}
#endif

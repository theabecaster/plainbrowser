#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The frameless icon: a round glass button that comes up at the page's bottom trailing corner as
/// the bar goes away while reading (docs/research/frameless-plan.md). Made like Messages' Jump to
/// Latest, at the bar's button size.
final class FramelessButton: UIControl {
    private let glass = Glass.makeView(shape: .capsule, interactive: true)
    private let glyph = UIImageView(image: UIImage(glyph: .frameless))
    private(set) var isShowing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.isUserInteractionEnabled = false
        glyph.tintColor = Palette.ink
        // The bar's own glyphs (`ButtonBar`).
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        glyph.contentMode = .center
        for view in [glass, glyph] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        let size = CGFloat(FixedChoices.framelessButtonSize)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glyph.centerXAnchor.constraint(equalTo: centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = String(localized: "Hide Controls")
        accessibilityIdentifier = "framelessButton"
        LargeContent.show(self, title: accessibilityLabel, image: UIImage(glyph: .frameless))
        Pointer.highlight(self)
        place(shown: false)
        isHidden = true
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The glyph's frame in `view`: where the brackets start.
    func glyphFrame(in view: UIView) -> CGRect { convert(glyph.frame, to: view) }

    /// Comes up, or goes: a rise of 12 pt with a fade, as the toast's and Jump to Latest's.
    func setShowing(_ shows: Bool, animated: Bool = true) {
        guard shows != isShowing else { return }
        isShowing = shows
        isUserInteractionEnabled = shows
        if shows { isHidden = false }
        guard animated else {
            isHidden = !shows
            return UIView.performWithoutAnimation { place(shown: shows) }
        }
        Motion.animate(Motion.quick, changes: { self.place(shown: shows) }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            guard let self, !isShowing else { return }
            isHidden = true
        })
    }

    private func place(shown: Bool) {
        alpha = shown ? 1 : 0
        transform = shown || Motion.prefersCrossfade ? .identity : CGAffineTransform(translationX: 0, y: 12)
    }

    /// The glass tint: Paper, or the private tint over a private tab.
    func setPrivate(_ isPrivate: Bool) {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        effect.isInteractive = true
        glass.effect = effect
        setPrivateLook(isPrivate)
    }

    /// The tap's own motion, `progress` 0 to 1: the glass is gone early, while its brackets fly.
    func applyFlight(_ progress: CGFloat) {
        glyph.isHidden = progress > 0
        glass.alpha = max(0, 1 - progress * 3)
    }
}

/// The icon's four corner brackets on their way to the screen's corners and off it: each a view of
/// its own, moved by transform alone.
final class FramelessCorners: UIView {
    /// The brackets, by corner: top left, top right, bottom left, bottom right.
    private let brackets: [UIView]
    private var start = CGRect.zero

    private static let arm: CGFloat = 8
    /// How far past the corner a bracket ends, so none of it is left on screen.
    private static let beyond: CGFloat = 16

    override init(frame: CGRect) {
        let arm = Self.arm
        brackets = (0..<4).map { corner in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 1, y: arm))
            path.addLine(to: CGPoint(x: 1, y: 3))
            path.addQuadCurve(to: CGPoint(x: 3, y: 1), controlPoint: CGPoint(x: 1, y: 1))
            path.addLine(to: CGPoint(x: arm, y: 1))
            // One shape, mirrored for its corner.
            path.apply(CGAffineTransform(translationX: -arm / 2, y: -arm / 2))
            path.apply(CGAffineTransform(scaleX: corner % 2 == 0 ? 1 : -1, y: corner < 2 ? 1 : -1))
            path.apply(CGAffineTransform(translationX: arm / 2, y: arm / 2))
            let view = BracketView(frame: CGRect(x: 0, y: 0, width: arm, height: arm))
            view.shape.path = path.cgPath
            return view
        }
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        isHidden = true
        for bracket in brackets { addSubview(bracket) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Sets the brackets out from the icon's glyph, in this view's coordinates.
    func begin(from glyph: CGRect) {
        start = glyph
        isHidden = false
        apply(0)
    }

    /// `progress` 0 in the icon, 1 past the corners; they fade over the last fifth.
    func apply(_ progress: CGFloat) {
        guard !isHidden else { return }
        let half = Self.arm / 2
        for (corner, bracket) in brackets.enumerated() {
            let left = corner % 2 == 0, top = corner < 2
            let from = CGPoint(x: left ? start.minX + half : start.maxX - half, y: top ? start.minY + half : start.maxY - half)
            let to = CGPoint(
                x: left ? -Self.beyond : bounds.width + Self.beyond, y: top ? -Self.beyond : bounds.height + Self.beyond
            )
            bracket.transform = CGAffineTransform(
                translationX: from.x + (to.x - from.x) * progress - half, y: from.y + (to.y - from.y) * progress - half
            )
        }
        alpha = min(1, max(0, (1 - progress) * 5))
    }

    private final class BracketView: UIView {
        override static var layerClass: AnyClass { CAShapeLayer.self }
        var shape: CAShapeLayer { layer as! CAShapeLayer }

        override init(frame: CGRect) {
            super.init(frame: frame)
            shape.fillColor = nil
            shape.lineWidth = 2
            shape.lineCap = .round
            resolveColors()
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: BracketView, _) in view.resolveColors() }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        private func resolveColors() { shape.strokeColor = Palette.ink.resolvedColor(with: traitCollection).cgColor }
    }
}
#endif

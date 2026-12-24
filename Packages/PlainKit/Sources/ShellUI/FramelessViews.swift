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
}
#endif

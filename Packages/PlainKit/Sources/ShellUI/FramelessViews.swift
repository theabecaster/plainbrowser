#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The frameless icon: a round glass button that comes up at the page's bottom trailing corner as
/// the reader pauses with the bar away (docs/research/frameless-plan.md). Made like Messages' Jump to
/// Latest, at the bar's button size. Until it was used once it says what it is: a pill, with its words.
final class FramelessButton: UIControl {
    private let glass = Glass.makeView(shape: .capsule, interactive: true)
    private let glyph = UIImageView(image: UIImage(glyph: .frameless))
    private(set) var isShowing = false
    private var isPrivateGlass = false
    /// Made for the first offer with words.
    private var words: UILabel?
    private var width, height, glyphCenter: NSLayoutConstraint?

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.isUserInteractionEnabled = false
        glyph.tintColor = Palette.ink
        // The bar's own glyphs (`ButtonBar`).
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        glyph.contentMode = .center
        // In the glass, not over it: they come and go as one.
        for (view, parent) in [(glass, self), (glyph, glass.contentView)] as [(UIView, UIView)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(view)
        }
        let size = CGFloat(FixedChoices.framelessButtonSize)
        let width = widthAnchor.constraint(equalToConstant: size), height = heightAnchor.constraint(equalToConstant: size)
        // The circle's middle, which the glyph keeps as the pill grows from there.
        let glyphCenter = glyph.centerXAnchor.constraint(equalTo: leadingAnchor, constant: size / 2)
        (self.width, self.height, self.glyphCenter) = (width, height, glyphCenter)
        NSLayoutConstraint.activate([
            width, height, glyphCenter,
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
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

    /// With its words, in no more than `room` points, or as the circle: also where they do not fit at the
    /// size the person reads at by default.
    func setWords(_ shows: Bool, room: CGFloat) {
        let side = CGFloat(FixedChoices.framelessButtonSize)
        words?.isHidden = true
        width?.constant = side
        height?.constant = side
        guard shows else { return }
        let label = words ?? makeWords()
        let text = label.text ?? "", trailing = Spacing.l
        func wide(_ size: CGFloat) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: .semibold)]).width.rounded(.up)
        }
        let base = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        var size = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection).pointSize
        let space = room - side - trailing
        while size > base, wide(size) > space { size -= 1 }
        guard wide(size) <= space else { return }
        label.font = .systemFont(ofSize: size, weight: .semibold)
        label.isHidden = false
        width?.constant = side + wide(size) + trailing
        height?.constant = max(side, (label.font.lineHeight + 2 * Spacing.m).rounded(.up))
    }

    /// Where it stands once shown, in its superview: without the rise it comes with.
    var restingFrame: CGRect { CGRect(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2, width: bounds.width, height: bounds.height) }

    var hasWords: Bool { words?.isHidden == false }

    private func makeWords() -> UILabel {
        let label = UILabel()
        label.text = accessibilityLabel
        label.textColor = Palette.ink
        // Until it is known to fit.
        label.isHidden = true
        label.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: CGFloat(FixedChoices.framelessButtonSize)),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        words = label
        return label
    }

    /// Comes up, or goes: a rise of 12 pt with a fade, as the toast's and Jump to Latest's.
    /// `onRest`: it is all there, or gone.
    func setShowing(_ shows: Bool, animated: Bool = true, onRest: (() -> Void)? = nil) {
        guard shows != isShowing else { return }
        isShowing = shows
        isUserInteractionEnabled = shows
        if shows { isHidden = false }
        guard animated else {
            isHidden = !shows
            return UIView.performWithoutAnimation { place(shown: shows) }
        }
        let rest: () -> Void = { [weak self] in
            guard let self, isShowing == shows else { return }
            if !shows { isHidden = true }
            onRest?()
        }
        guard !Motion.prefersCrossfade else {
            let done = Motion.ensured(within: Motion.crossfadeDuration, rest)
            return UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction],
                animations: { self.place(shown: shows) }, completion: { _ in done() }
            )
        }
        Motion.animate(Motion.quick, changes: { self.place(shown: shows) }, completion: Motion.ensured(Motion.quickSpring, rest))
    }

    private func place(shown: Bool) {
        alpha = shown ? 1 : 0
        transform = shown || Motion.prefersCrossfade ? .identity : CGAffineTransform(translationX: 0, y: 12)
    }

    /// The glass tint: Paper, or the private tint over a private tab.
    func setPrivate(_ isPrivate: Bool) {
        // A new effect starts from nothing again.
        guard isPrivate != isPrivateGlass else { return }
        isPrivateGlass = isPrivate
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        effect.isInteractive = true
        glass.effect = effect
        setPrivateLook(isPrivate)
    }
}
#endif

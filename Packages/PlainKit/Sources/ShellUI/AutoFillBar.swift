#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The AutoFill suggestions: a glass capsule over the keyboard's top edge while a recognized
/// field of the page is focused (docs/ui-reference.md, "AutoFill"). One suggestion per saved
/// address or card, each a glyph and a few words; a tap fills the form. It floats over the page
/// and never replaces the keyboard's own bar (Previous, Next, Done, the system's password
/// AutoFill). It arrives and leaves as the toast does.
final class AutoFillBar: UIView {
    /// One thing to tap.
    struct Suggestion: Equatable {
        enum Action: Equatable {
            case address(UUID)
            case card(UUID)
            /// No card saved yet: add one (by camera where there is one).
            case addCard
        }

        let action: Action
        let glyph: Glyph
        let title: String
        /// Quieter words after the title: the street under a name shared by two addresses, the
        /// other site a card goes to.
        var detail: String?
        let accessibilityLabel: String
    }

    var onPick: (Suggestion.Action) -> Void = { _ in }
    /// Runs once a hide finishes without a newer show interrupting it (so the host releases the
    /// keyboard-guide ties only after the fade completes).
    var didHide: (() -> Void)?
    private let glass = Glass.makeView(shape: .capsule, interactive: true)
    private let scroll = UIScrollView()
    private let row = UIStackView()
    private(set) var suggestions: [Suggestion] = []
    private(set) var isShowing = false
    /// Counts show/hide turns so an older hide animation's completion never fires for a newer one.
    private var hideToken = 0
    /// While a card waits for Face ID: the suggestions don't take a second tap.
    var isBusy = false {
        didSet {
            row.isUserInteractionEnabled = !isBusy
            Motion.animate(Motion.quick) { self.row.alpha = self.isBusy ? 0.5 : 1 }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        glass.contentView.addSubview(scroll)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.alignment = .center
        row.spacing = Spacing.xxs
        scroll.addSubview(row)
        // The capsule hugs its suggestions and scrolls them when they are wider than the screen.
        let hug = scroll.widthAnchor.constraint(equalTo: row.widthAnchor)
        hug.priority = .defaultHigh
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: Spacing.xs),
            scroll.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -Spacing.xs),
            row.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            row.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            hug,
            heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        accessibilityIdentifier = "autoFill.bar"
        alpha = 0
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The glass tint: Paper, or the private tint over a private tab (as the toast's).
    func setPrivate(_ isPrivate: Bool) {
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        effect.isInteractive = true
        glass.effect = effect
        Glass.setPrivateEdge(isPrivate, on: glass)
        setPrivateLook(isPrivate)
    }

    func set(_ suggestions: [Suggestion]) {
        guard suggestions != self.suggestions else { return }
        self.suggestions = suggestions
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, suggestion) in suggestions.enumerated() {
            row.addArrangedSubview(button(for: suggestion, index: index))
        }
        scroll.contentOffset = .zero
    }

    private func button(for suggestion: Suggestion, index: Int) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: suggestion.glyph.rawValue)
        configuration.preferredSymbolConfigurationForImage = GlyphSize.inline(.subheadline).configuration
        configuration.imagePadding = Spacing.xs
        configuration.baseForegroundColor = Palette.textPrimary
        configuration.contentInsets = .init(top: 0, leading: Spacing.m, bottom: 0, trailing: Spacing.m)
        var title = AttributedString(suggestion.title)
        title.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(.medium)
        if let detail = suggestion.detail {
            var more = AttributedString("  " + detail)
            more.font = UIFont.preferredFont(forTextStyle: .subheadline)
            more.foregroundColor = Palette.textSecondary
            title.append(more)
        }
        configuration.attributedTitle = title
        configuration.titleLineBreakMode = .byClipping
        let button = UIButton(configuration: configuration)
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.maximumContentSizeCategory = .accessibilityMedium
        button.accessibilityLabel = suggestion.accessibilityLabel
        button.accessibilityIdentifier = "autoFill.suggestion.\(index)"
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).isActive = true
        // Each suggestion keeps its own width, so a card always shows its last four digits;
        // more than fit are reached by scrolling the row.
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addAction(UIAction { [weak self] _ in self?.onPick(suggestion.action) }, for: .primaryActionTriggered)
        Pointer.highlight(button, .capsule)
        return button
    }

    /// One line in place of the suggestions: a fill that could not happen, said where the user
    /// tapped. Nothing to tap; the shell puts the bar away after a toast's time.
    func say(_ message: String) {
        isBusy = false
        suggestions = []
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let label = UILabel()
        label.text = message
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        // A line to read, at any text size: it wraps and the capsule grows.
        label.numberOfLines = 0
        label.textColor = Palette.textPrimary
        label.accessibilityIdentifier = "autoFill.note"
        let inset = UIView()
        inset.widthAnchor.constraint(equalToConstant: Spacing.m - Spacing.xxs).isActive = true
        let trailing = UIView()
        trailing.widthAnchor.constraint(equalToConstant: Spacing.m - Spacing.xxs).isActive = true
        [inset, label, trailing].forEach(row.addArrangedSubview)
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    /// Arrives as the toast does, rising into place. `alongside` runs in the same animation (the
    /// page moving up clear of the bar): the bar then rises by as much as the page moves, out
    /// from behind the keyboard, so it never passes over what the page moved clear of it.
    func show(rising lift: CGFloat = 0, alongside: (() -> Void)? = nil) {
        guard !isShowing else { return }
        hideToken &+= 1
        isShowing = true
        isHidden = false
        Signposts.signposter.emitEvent(Signposts.autoFillBar, "show")
        if !Motion.prefersCrossfade { transform = CGAffineTransform(translationX: 0, y: max(12, lift)) }
        Motion.animate(Motion.reflow) {
            self.alpha = 1
            self.transform = .identity
            alongside?()
        }
    }

    func hide(animated: Bool = true) {
        isBusy = false
        guard isShowing || (!animated && !isHidden) else { return }
        let wasShowing = isShowing
        isShowing = false
        hideToken &+= 1
        let token = hideToken
        if wasShowing { Signposts.signposter.emitEvent(Signposts.autoFillBar, "hide") }
        let finish = { [weak self] in
            guard let self, !isShowing, self.hideToken == token else { return }
            isHidden = true
            didHide?()
        }
        guard animated else {
            alpha = 0
            return finish()
        }
        // Leaves as the toast does: a fade with a short drop toward the keyboard.
        Motion.animate(Motion.quick, changes: {
            self.alpha = 0
            if !Motion.prefersCrossfade { self.transform = CGAffineTransform(translationX: 0, y: 8) }
        }, completion: Motion.ensured(Motion.quickSpring, finish))
    }
}
#endif

#if canImport(UIKit)
extension UIFont {
    fileprivate func withWeight(_ weight: UIFont.Weight) -> UIFont {
        UIFont(descriptor: fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]]), size: pointSize)
    }
}
#endif

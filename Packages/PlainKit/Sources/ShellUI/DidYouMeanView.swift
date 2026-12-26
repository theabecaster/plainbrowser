#if canImport(UIKit)
import DesignSystem
import UIKit

/// What covers the page when a typed address can't be found but a site it likely meant can
/// (`HostCorrection.Outcome.suggest`): one quiet line about the address, a New York "Did you mean"
/// and the sites as large rows, then a search for what was typed and Try Again
/// (docs/decisions.md, "An address that can't be found: correct, suggest or search").
final class DidYouMeanView: UIView {
    struct Content: Equatable {
        /// The host that can't be found, as typed (`developer.apple.co`).
        var tried: String
        /// The sites to offer, best first: their host, and the address a tap opens.
        var suggestions: [Suggestion]
        /// What a search looks for: what the person typed.
        var query: String
    }

    struct Suggestion: Equatable {
        var host: String
        var url: URL
    }

    var onPick: (URL) -> Void = { _ in }
    var onSearch: () -> Void = {}
    var onTryAgain: () -> Void = {}

    private let scroll = UIScrollView()
    private let caption = UILabel()
    private let headline = UILabel()
    private let suggestionCard = DidYouMeanView.card()
    private let suggestionRows = UIStackView()
    private let actionCard = DidYouMeanView.card()
    private let searchRow = DidYouMeanRow()
    private let tryAgainRow = DidYouMeanRow()
    private(set) var content: Content?

    override init(frame: CGRect) {
        super.init(frame: frame)
        Paper.apply(to: self)
        accessibilityIdentifier = "didYouMean"
        isHidden = true

        caption.font = .preferredFont(forTextStyle: .subheadline)
        caption.adjustsFontForContentSizeCategory = true
        caption.textColor = Palette.inkSecondary
        caption.numberOfLines = 0
        caption.accessibilityIdentifier = "didYouMean.caption"

        headline.font = Self.headlineFont()
        headline.adjustsFontForContentSizeCategory = true
        headline.textColor = Palette.ink
        headline.numberOfLines = 0
        headline.text = String(localized: "Did you mean")
        headline.accessibilityTraits = .header

        suggestionRows.axis = .vertical
        Self.fill(suggestionCard, with: suggestionRows)

        searchRow.configure(glyph: .search, title: "", isAction: true)
        searchRow.accessibilityIdentifier = "didYouMean.search"
        searchRow.addAction(UIAction { [weak self] _ in self?.onSearch() }, for: .touchUpInside)
        tryAgainRow.configure(glyph: .retry, title: String(localized: "Try Again"), isAction: true)
        tryAgainRow.accessibilityIdentifier = "didYouMean.tryAgain"
        tryAgainRow.addAction(UIAction { [weak self] _ in self?.onTryAgain() }, for: .touchUpInside)
        let actions = UIStackView(arrangedSubviews: [searchRow, Self.separator(), tryAgainRow])
        actions.axis = .vertical
        Self.fill(actionCard, with: actions)

        let stack = UIStackView(arrangedSubviews: [caption, headline, suggestionCard, actionCard])
        stack.axis = .vertical
        stack.spacing = Spacing.m
        stack.setCustomSpacing(Spacing.xs, after: caption)
        stack.setCustomSpacing(Spacing.l, after: headline)
        stack.setCustomSpacing(Spacing.xl, after: suggestionCard)
        stack.translatesAutoresizingMaskIntoConstraints = false

        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .always
        addSubview(scroll)
        scroll.addSubview(stack)
        let content = scroll.contentLayoutGuide, frame = scroll.frameLayoutGuide
        // Centered a little above the middle where it fits; it scrolls where it doesn't (an
        // accessibility text size on a phone on its side).
        let lift = stack.centerYAnchor.constraint(equalTo: frame.centerYAnchor, constant: -Spacing.xl * 3)
        lift.priority = .defaultLow
        let width = stack.widthAnchor.constraint(equalToConstant: Self.maximumWidth)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: Spacing.xl),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -Spacing.xl),
            content.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
            lift,
            stack.centerXAnchor.constraint(equalTo: frame.centerXAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: readableContentGuide.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: readableContentGuide.trailingAnchor),
            width,
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
        ])

        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (view: DidYouMeanView, _) in
            for card in [view.suggestionCard, view.actionCard] {
                card.layer.borderColor = Palette.paperHairline.resolvedColor(with: view.traitCollection).cgColor
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The column's width at most: rows a thumb's sweep wide, never a banner across the inner
    /// screen.
    static let maximumWidth: CGFloat = 440

    /// Shows `content`, or hides the view for nil. New content crossfades in: the place stays,
    /// what is in it changes (docs/ui-motion.md §4.2).
    func show(_ content: Content?, animated: Bool) {
        guard let content else {
            self.content = nil
            layer.removeAllAnimations()
            alpha = 1
            isHidden = true
            return
        }
        let arriving = isHidden
        if content != self.content { apply(content) }
        isHidden = false
        guard arriving, animated else { return }
        // Over the page the load left: a crossfade, the same under Reduce Motion (nothing moves).
        alpha = 0
        UIView.animate(
            withDuration: Motion.crossfadeDuration, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]
        ) { self.alpha = 1 }
    }

    /// The tab's paper: private's Coal with its own ink, or the regular one.
    func setPrivate(_ isPrivate: Bool) {
        guard traitOverrides.contains(PrivateLook.self) != isPrivate else { return }
        setPrivateLook(isPrivate)
        Paper.apply(to: self, private: isPrivate)
    }

    private func apply(_ content: Content) {
        self.content = content
        // Quoted, so the sentence's period never reads as part of the address.
        caption.text = String(localized: "Plain can't find \u{201C}\(content.tried)\u{201D}.")
        for row in suggestionRows.arrangedSubviews {
            suggestionRows.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        for (index, suggestion) in content.suggestions.enumerated() {
            if index > 0 { suggestionRows.addArrangedSubview(Self.separator()) }
            let row = DidYouMeanRow()
            row.configure(host: suggestion.host, tried: content.tried)
            row.accessibilityIdentifier = "didYouMean.suggestion.\(index)"
            let url = suggestion.url
            row.addAction(UIAction { [weak self] _ in self?.onPick(url) }, for: .touchUpInside)
            suggestionRows.addArrangedSubview(row)
        }
        searchRow.setTitle(String(localized: "Search for \u{201C}\(content.query)\u{201D}"))
    }

    // MARK: Parts

    /// New York at the title size, semibold: the sheets' screen titles (`SummaryView`).
    private static func headlineFont() -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: .title2)
        let descriptor = base.fontDescriptor.withDesign(.serif) ?? base.fontDescriptor
        let weighted = descriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]])
        return UIFont(descriptor: weighted, size: 0)
    }

    /// A paper card, as the page sheet's: a hair lighter than the ground, with an ink hairline.
    private static func card() -> UIView {
        let card = UIView()
        card.backgroundColor = Palette.paperCard
        card.layer.cornerRadius = Radius.large
        card.layer.cornerCurve = .continuous
        card.layer.borderColor = Palette.paperHairline.cgColor
        card.layer.borderWidth = 0.5
        card.clipsToBounds = true
        return card
    }

    private static func fill(_ card: UIView, with stack: UIStackView) {
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
    }

    private static func separator() -> UIView {
        let line = UIView()
        line.backgroundColor = Palette.paperHairline
        line.isUserInteractionEnabled = false
        let hairline = UIView()
        hairline.addSubview(line)
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hairline.heightAnchor.constraint(equalToConstant: 0.5),
            line.topAnchor.constraint(equalTo: hairline.topAnchor),
            line.bottomAnchor.constraint(equalTo: hairline.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: hairline.leadingAnchor, constant: Spacing.l),
            line.trailingAnchor.constraint(equalTo: hairline.trailingAnchor),
        ])
        return hairline
    }
}

/// One row of the "Did you mean" page: a site (its host, with what Plain changed in the accent,
/// and a disclosure chevron), or an action (its glyph and title in the accent).
final class DidYouMeanRow: UIControl {
    private let glyph = UIImageView()
    private let title = UILabel()
    private let chevron = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        title.font = .preferredFont(forTextStyle: .body)
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0
        title.lineBreakMode = .byCharWrapping
        glyph.preferredSymbolConfiguration = GlyphSize.row.configuration
        glyph.tintColor = Palette.accentOnPaper
        // One width for every action's glyph, so their titles line up (`magnifyingglass` is wider
        // than `arrow.clockwise`).
        glyph.contentMode = .center
        glyph.widthAnchor.constraint(equalToConstant: UIFontMetrics(forTextStyle: .body).scaledValue(for: 26)).isActive = true
        glyph.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        chevron.image = UIImage(glyph: .disclosure, size: .disclosure)
        chevron.tintColor = .tertiaryLabel
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        let stack = UIStackView(arrangedSubviews: [glyph, title, chevron])
        stack.spacing = Spacing.m
        stack.alignment = .center
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.rowHeight),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.m),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.m),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.l),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A site row: the host in the ink, semibold, with the characters Plain changed from what
    /// was typed in the accent, so the fix reads at a glance.
    func configure(host: String, tried: String) {
        glyph.isHidden = true
        chevron.isHidden = false
        let text = NSMutableAttributedString(string: host, attributes: [
            .font: Self.semibold(.body), .foregroundColor: Palette.ink,
        ])
        if let changed = Self.changedRange(from: tried, to: host) {
            text.addAttribute(.foregroundColor, value: Palette.accentOnPaper, range: changed)
        }
        title.attributedText = text
        accessibilityLabel = host
    }

    /// An action row: its glyph in the accent, its title in the ink (a sheet's row), so the
    /// site offered above stays the first thing the eye lands on.
    func configure(glyph symbol: Glyph, title text: String, isAction: Bool) {
        glyph.image = UIImage(glyph: symbol)
        glyph.isHidden = false
        chevron.isHidden = true
        title.font = .preferredFont(forTextStyle: .body)
        title.textColor = Palette.ink
        setTitle(text)
    }

    func setTitle(_ text: String) {
        title.text = text
        accessibilityLabel = text
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            Motion.animate(Motion.quick) {
                self.backgroundColor = self.isHighlighted ? Palette.pressed : .clear
            }
        }
    }

    private static func semibold(_ style: UIFont.TextStyle) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: style)
        let descriptor = base.fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]])
        return UIFont(descriptor: descriptor, size: 0)
    }

    /// The span of `host` that differs from `tried`: what lies between their shared start and
    /// their shared end. Nil when nothing differs.
    static func changedRange(from tried: String, to host: String) -> NSRange? {
        let a = Array(tried.utf16), b = Array(host.utf16)
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        var end = 0
        while end < a.count - start, end < b.count - start, a[a.count - 1 - end] == b[b.count - 1 - end] { end += 1 }
        let length = b.count - start - end
        return length > 0 ? NSRange(location: start, length: length) : nil
    }
}
#endif

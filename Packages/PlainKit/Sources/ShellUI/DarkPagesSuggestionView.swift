#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// The one suggestion to choose a page appearance (docs/research/dark-pages-optin.md, "The
/// suggestion"): a small glass card by the address bar, above the pill at the bottom and under it
/// in the top bar. It asks a question with two answers, so it has a title, one sentence and two
/// worded buttons, like a TipKit tip, rather than the one-line toast. It never blocks the page.
/// It suggests Dark on a light page in dark colors and Light on a dark page in light colors
/// (`theme`), in the same words.
///
/// The shell decides when it shows (`DarkPagesSuggestion`) and hides it the moment its page is no
/// longer the one on screen; the card only lays itself out, times itself out and reports.
final class DarkPagesSuggestionView: UIView {
    /// How the card went away.
    enum Outcome {
        case turnOn, noThanks, timedOut, hidden
    }

    /// Called once per showing, after it starts leaving.
    var onFinish: (Outcome) -> Void = { _ in }
    /// Called when it has left the screen, after its fade.
    var onHidden: () -> Void = {}

    private let glass = Glass.makeView(shape: .rounded(22), interactive: true, tint: Palette.cardGlassTint)
    private let icon = UIImageView()
    private let title = UILabel()
    private let message = UILabel()
    private let noThanks = UIButton(type: .system)
    private let turnOn = UIButton(type: .system)
    private let buttons = UIStackView()
    private let buttonsSpacer = UIView()
    private var timeout: Task<Void, Never>?
    private(set) var isShowing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Past this size the question and its answers would cover the page on the smallest phone,
        // and not fit at all on one on its side; the card never blocks the page.
        maximumContentSizeCategory = .accessibilityExtraLarge
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        icon.image = UIImage(systemName: "circle.lefthalf.filled")
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .large)
        icon.tintColor = Palette.accentOnGlass
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        icon.isAccessibilityElement = false

        title.text = String(localized: "Page Appearance")
        title.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: .init(preferredContentSizeCategory: .large)).pointSize, weight: .semibold)
        )
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Palette.textPrimary
        title.numberOfLines = 0
        message.font = .preferredFont(forTextStyle: .subheadline)
        message.adjustsFontForContentSizeCategory = true
        // The ink, not the secondary grey: on glass the grey read as disabled. The title's weight
        // carries the hierarchy.
        message.textColor = Palette.textPrimary
        message.numberOfLines = 0
        // The words wrap in the width the card is given; they never ask for a wider one.
        for label in [title, message] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }

        configure(noThanks, title: String(localized: "No Thanks"), color: Palette.textPrimary, weight: .regular, id: "darkPagesSuggestion.noThanks")
        configure(turnOn, title: "", color: Palette.accentTextOnGlass, weight: .semibold, id: "darkPagesSuggestion.turnOn")
        noThanks.addAction(UIAction { [weak self] _ in self?.finish(.noThanks) }, for: .primaryActionTriggered)
        turnOn.addAction(UIAction { [weak self] _ in self?.finish(.turnOn) }, for: .primaryActionTriggered)

        let words = UIStackView(arrangedSubviews: [title, message])
        words.axis = .vertical
        words.spacing = Spacing.xxs
        let top = UIStackView(arrangedSubviews: [icon, words])
        top.alignment = .firstBaseline
        top.spacing = Spacing.s
        for view in [buttonsSpacer, noThanks, turnOn] { buttons.addArrangedSubview(view) }
        buttons.spacing = Spacing.xs
        let column = UIStackView(arrangedSubviews: [top, buttons])
        column.axis = .vertical
        column.spacing = Spacing.xs
        column.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(column)

        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            column.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: Spacing.m),
            column.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -Spacing.xs),
            column.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: Spacing.l),
            column.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -Spacing.s),
        ])

        // A swipe that lands on the card is meant for the page: the card goes, as it does when the
        // bar collapses. At the large text sizes it covers the page's middle, and it kept every
        // swipe there, so the page stood still under it.
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(swiped)))

        wordsElement = UIAccessibilityElement(accessibilityContainer: self)
        accessibilityIdentifier = "darkPagesSuggestion"
        alpha = 0
        isHidden = true
        applyTheme()
        fitTextSize()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (card: DarkPagesSuggestionView, _) in
            card.fitTextSize()
        }
    }

    /// The narrowest it is under a top bar, where the pill can be a third of this (beside a side
    /// pane on the open Duo, upright): the question in two lines, its answers whole.
    static let narrowest: CGFloat = 360

    /// At the accessibility sizes the words take the icon's room (beside it they broke mid-word).
    private func fitTextSize() {
        icon.isHidden = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        for button in [noThanks, turnOn] { button.setNeedsUpdateConfiguration() }
        setNeedsLayout()
    }

    /// The buttons stand one over the other where they don't fit whole side by side, at any size.
    private func stackButtonsIfNeeded() {
        // Two gaps: the spacer before them has one too.
        let open = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        let needed = noThanks.sizeThatFits(open).width + turnOn.sizeThatFits(open).width + 2 * buttons.spacing
        let stacked = needed > bounds.width - Spacing.l - Spacing.s
        let axis: NSLayoutConstraint.Axis = stacked ? .vertical : .horizontal
        guard buttons.axis != axis else { return }
        buttons.axis = axis
        // Stacked, each has the card's whole width: hugging its title, a button kept the width it
        // was squeezed to side by side and went on wrapping.
        for button in [noThanks, turnOn] { button.contentHorizontalAlignment = stacked ? .trailing : .center }
        buttonsSpacer.isHidden = stacked
    }

    /// What it suggests: Dark or Light (never Off). Set before `show()`.
    var theme = PageAppearance.dark {
        didSet { if theme != oldValue { applyTheme() } }
    }

    private func applyTheme() {
        let light = theme == .light
        let question = light
            ? String(localized: "Show every website light, even ones made only in dark?")
            : String(localized: "Show every website dark, even ones made only in light?")
        message.text = question
        turnOn.configuration?.title = light ? String(localized: "Use Light") : String(localized: "Use Dark")
        // VoiceOver reads the card as one sentence, then its two buttons.
        wordsElement?.accessibilityLabel = String(localized: "Page Appearance. \(question)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var wordsElement: UIAccessibilityElement?

    override func layoutSubviews() {
        stackButtonsIfNeeded()
        super.layoutSubviews()
        var elements: [Any] = []
        if let wordsElement, let words = title.superview {
            wordsElement.accessibilityFrameInContainerSpace = words.convert(words.bounds, to: self)
            elements.append(wordsElement)
        }
        accessibilityElements = elements + [noThanks, turnOn]
    }

    private func configure(_ button: UIButton, title: String, color: UIColor, weight: UIFont.Weight, id: String) {
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.baseForegroundColor = color
        configuration.contentInsets = .init(top: 0, leading: Spacing.s, bottom: 0, trailing: Spacing.s)
        // One line, always: a title that may wrap kept the width of an earlier, narrower layout and
        // stayed on two lines where it had room for one. Without room the answers stack.
        configuration.titleLineBreakMode = .byTruncatingTail
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { [weak button] attributes in
            var attributes = attributes
            // The button's own size, which the card caps.
            let font = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: button?.traitCollection)
            attributes.font = weight == .regular ? font : font.bold()
            return attributes
        }
        button.configuration = configuration
        button.accessibilityIdentifier = id
        // Under every width the card may be given: the answers stack, they never widen it.
        button.setContentCompressionResistancePriority(.init(650), for: .horizontal)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).isActive = true
    }

    /// Shows the card and starts its clock (none while VoiceOver runs: it stays until answered or
    /// the page changes).
    func show() {
        guard !isShowing else { return }
        isShowing = true
        Signposts.signposter.emitEvent(Signposts.darkPagesSuggestion, "shown")
        isHidden = false
        superview?.layoutIfNeeded()
        if !Motion.prefersCrossfade { transform = CGAffineTransform(translationX: 0, y: slideOffset) }
        Motion.animate(Motion.reflow) {
            self.alpha = 1
            self.transform = .identity
        }
        UIAccessibility.post(notification: .screenChanged, argument: wordsElement)
        timeout?.cancel()
        guard !UIAccessibility.isVoiceOverRunning else { return }
        timeout = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.darkPagesSuggestionDuration)
            guard !Task.isCancelled else { return }
            self?.finish(.timedOut)
        }
    }

    /// Which way it slides in: up from the pill below it, down from the bar above it.
    var slideOffset: CGFloat = 12

    /// Takes the card away without an answer (its page left the screen, something else needs the
    /// place). Counts as ignored.
    func hide() {
        finish(.hidden)
    }

    @objc private func swiped(_ pan: UIPanGestureRecognizer) {
        if pan.state == .began { hide() }
    }

    private func finish(_ outcome: Outcome) {
        guard isShowing else { return }
        isShowing = false
        timeout?.cancel()
        timeout = nil
        Signposts.signposter.emitEvent(Signposts.darkPagesSuggestion, "\(String(describing: outcome), privacy: .public)")
        Motion.animate(Motion.quick, changes: {
            self.alpha = 0
            if !Motion.prefersCrossfade { self.transform = CGAffineTransform(translationX: 0, y: self.slideOffset * 0.66) }
        }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            guard let self, !self.isShowing else { return }
            self.isHidden = true
            self.onHidden()
        })
        onFinish(outcome)
    }
}

extension UIFont {
    fileprivate func bold() -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}
#endif

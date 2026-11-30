#if canImport(UIKit)
import DesignSystem
import PerfSignposts
import UIKit

/// What an empty tab shows (and the gallery when a list is empty): the mark in the space above the
/// keyboard and the search field, one sentence, and one main button while the keyboard is down
/// (docs/ui-reference.md: an empty state is one sentence and one main button). Spin the mark and
/// it turns; nothing else moves on its own.
public final class EmptyTabView: UIView {
    /// The sentence under the mark.
    public var message: String {
        get { label.text ?? "" }
        set { label.text = newValue }
    }

    /// An empty private tab: the screen is drawn dark on Night, and "Private" with the
    /// private mark heads the sentence (docs/decisions.md, "Private mode you can't miss"). One
    /// background and one label's visibility change; nothing is laid out anew besides the title.
    public private(set) var isPrivate = false

    public func setPrivate(_ isPrivate: Bool) {
        guard isPrivate != self.isPrivate else { return }
        self.isPrivate = isPrivate
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        if isPrivate {
            backgroundColor = Palette.privateBackground
        } else {
            Paper.apply(to: self)
        }
        privateTitle.isHidden = !isPrivate
        applyGlow()
    }

    /// The main button's title; nil hides it.
    public var buttonTitle: String? {
        didSet { applyButton() }
    }

    /// The main button was tapped.
    public var onAction: (() -> Void)?

    /// The search field is open (Editing mode): the main button and the shortcuts step aside, as
    /// they do for the keyboard, even when a hardware keyboard keeps the software one down.
    public var isSearchFieldActive = false {
        didSet {
            guard isSearchFieldActive != oldValue else { return }
            applyButton()
        }
    }

    /// A small shortcut under the main button: a private tab, Reopen Closed Tab, Archived Tabs.
    public struct Shortcut {
        public let id: String
        /// The short caption under the symbol, the one the page menu's captioned row uses
        /// ("Reopen Tab"), so every shortcut fits one line.
        public let title: String
        /// The full name for VoiceOver ("Reopen Closed Tab"); the caption when nil.
        public let accessibilityLabel: String?
        public let symbol: String
        public let action: () -> Void

        public init(
            id: String, title: String, accessibilityLabel: String? = nil, symbol: String,
            action: @escaping () -> Void
        ) {
            self.id = id
            self.title = title
            self.accessibilityLabel = accessibilityLabel
            self.symbol = symbol
            self.action = action
        }
    }

    /// Room kept free above the keyboard (or the bottom edge) for the controls that sit there: the
    /// search field and the favorites strip.
    public var bottomReserve: CGFloat = 0 {
        didSet { applyReserve() }
    }

    /// A resting copy (`init(resting:)`): drawn off screen for a card, so it lays out at rest (the
    /// keyboard down, the field closed) whatever the keyboard does, inside `restingInsets`.
    public let isRestingCopy: Bool

    /// A resting copy's stand-in for the safe area the live start screen has in the window: the
    /// copy is never in it.
    public var restingInsets: UIEdgeInsets = .zero {
        didSet {
            guard restingInsets != oldValue, isRestingCopy, restingEdges.count == 3 else { return }
            restingEdges[0].constant = restingInsets.top
            restingEdges[1].constant = restingInsets.left
            restingEdges[2].constant = -restingInsets.right
            applyReserve()
        }
    }

    public let mark = MarkView()
    /// "Private" with the private mark, over the sentence of an empty private tab.
    private let privateTitle = UILabel()
    private let label = UILabel()
    private let button = UIButton(type: .system)
    /// The shortcuts, side by side; like the main button, only while the keyboard is down.
    private let shortcutRow = UIStackView()
    private let stack = UIStackView()
    private let region = UILayoutGuide()
    private var reserve: NSLayoutConstraint!
    /// A resting copy's region edges: top, leading, trailing (`restingInsets`).
    private var restingEdges: [NSLayoutConstraint] = []
    private var keyboardUp = false
    private let glow = CAGradientLayer()
    private var accessory: UIView?

    /// The mark's width: large, the one thing on the screen (Arc's start screen shows its logo the
    /// same way).
    public static let markSize: CGFloat = 132

    override public convenience init(frame: CGRect) {
        self.init(frame: frame, resting: false)
    }

    /// A resting copy of the start screen, for drawing an empty tab's card off screen: it follows
    /// no keyboard and no safe area, only `restingInsets` and `bottomReserve`.
    public convenience init(resting: Bool) {
        self.init(frame: .zero, resting: resting)
    }

    private init(frame: CGRect, resting: Bool) {
        isRestingCopy = resting
        super.init(frame: frame)
        accessibilityIdentifier = resting ? nil : "emptyTab"
        // Opaque: an empty tab's blank web view is under it. Paper warming toward Lagoon at the
        // bottom, a quiet dawn behind the mark.
        Paper.apply(to: self)
        glow.locations = [0.35, 1]
        layer.addSublayer(glow)
        applyGlow()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: EmptyTabView, _) in view.applyGlow() }
        mark.isSpinnable = true
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.isAccessibilityElement = true
        mark.accessibilityTraits = .image
        mark.accessibilityLabel = "Plain"
        mark.accessibilityIdentifier = "startMark"

        label.text = String(localized: "Start with a search or an address.")
        label.font = UIFont.preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        // Plain's own secondary ink: the system's secondary label is 3.35:1 on day paper, below
        // 4.5:1 for body text; the ink keeps it on the textured paper, its glow and private paper.
        label.textColor = Palette.inkSecondary
        label.textAlignment = .center
        label.numberOfLines = 0

        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = Palette.accent
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .init(top: Spacing.m, leading: Spacing.xl, bottom: Spacing.m, trailing: Spacing.xl)
        button.configuration = configuration
        button.accessibilityIdentifier = "emptyTabAction"
        button.addAction(UIAction { [weak self] _ in self?.onAction?() }, for: .primaryActionTriggered)

        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.l
        stack.translatesAutoresizingMaskIntoConstraints = false
        shortcutRow.axis = .horizontal
        shortcutRow.alignment = .top
        // Equal columns: the row stays centered under the main button whatever the captions.
        shortcutRow.distribution = .fillEqually
        shortcutRow.spacing = Spacing.s
        shortcutRow.accessibilityIdentifier = "startShortcuts"
        let title = NSMutableAttributedString()
        let headline = UIFont.preferredFont(forTextStyle: .title3).withWeight(.semibold)
        if let symbol = UIImage(systemName: "hand.raised.fill", withConfiguration: UIImage.SymbolConfiguration(font: headline, scale: .medium))?
            .withTintColor(Palette.privateAccent, renderingMode: .alwaysOriginal) {
            let attachment = NSTextAttachment(image: symbol)
            attachment.bounds = CGRect(
                x: 0, y: ((headline.capHeight - symbol.size.height) / 2).rounded(), width: symbol.size.width, height: symbol.size.height
            )
            title.append(NSAttributedString(attachment: attachment))
            title.append(NSAttributedString(string: " "))
        }
        title.append(NSAttributedString(string: String(localized: "Private"), attributes: [.font: headline, .foregroundColor: Palette.textPrimary]))
        privateTitle.attributedText = title
        privateTitle.textAlignment = .center
        privateTitle.accessibilityLabel = String(localized: "Private")
        privateTitle.accessibilityTraits = .header
        privateTitle.accessibilityIdentifier = "start.privateTitle"
        privateTitle.isHidden = true
        for view in [mark, privateTitle, label, button, shortcutRow] { stack.addArrangedSubview(view) }
        stack.setCustomSpacing(Spacing.xl, after: mark)
        stack.setCustomSpacing(Spacing.s, after: privateTitle)
        addSubview(stack)
        addLayoutGuide(region)

        let centered = stack.centerYAnchor.constraint(equalTo: region.centerYAnchor)
        centered.priority = .defaultHigh
        let edges: [NSLayoutConstraint]
        if resting {
            // The keyboard's guide rests on the safe area's bottom while the keyboard is down.
            reserve = region.bottomAnchor.constraint(equalTo: bottomAnchor)
            restingEdges = [
                region.topAnchor.constraint(equalTo: topAnchor),
                region.leadingAnchor.constraint(equalTo: leadingAnchor),
                region.trailingAnchor.constraint(equalTo: trailingAnchor),
            ]
            edges = restingEdges
        } else {
            reserve = region.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor)
            edges = [
                region.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor),
                region.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
                region.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            ]
        }
        NSLayoutConstraint.activate(edges + [
            reserve,
            centered,
            stack.topAnchor.constraint(greaterThanOrEqualTo: region.topAnchor, constant: Spacing.l),
            stack.centerXAnchor.constraint(equalTo: region.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: region.widthAnchor, constant: -Spacing.xl * 2),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            mark.widthAnchor.constraint(equalToConstant: Self.markSize),
            mark.heightAnchor.constraint(equalToConstant: (Self.markSize / MarkView.aspect).rounded()),
        ])
        // The button only while the keyboard is down: with it up, the field is the action. A
        // resting copy always shows it.
        if !resting {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillShow), name: UIResponder.keyboardWillShowNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil)
        }
        applyButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Replaces the shortcuts under the main button: only the ones that apply (the shell decides,
    /// from docs/state-rules.md). Each is a symbol over a short caption, quiet next to the main
    /// button, at least a full tap target.
    public func setShortcuts(_ shortcuts: [Shortcut]) {
        shortcutRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for shortcut in shortcuts {
            var configuration = UIButton.Configuration.plain()
            configuration.image = UIImage(systemName: shortcut.symbol)
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
            configuration.imagePlacement = .top
            configuration.imagePadding = Spacing.xs
            configuration.title = shortcut.title
            configuration.titleAlignment = .center
            configuration.baseForegroundColor = Palette.textSecondary
            configuration.imageColorTransformer = UIConfigurationColorTransformer { _ in Palette.accent }
            configuration.contentInsets = .init(top: Spacing.s, leading: Spacing.s, bottom: Spacing.s, trailing: Spacing.s)
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var attributes = attributes
                // A caption under a symbol in a 108 pt cell: past the largest standard size it broke
                // mid-word ("Pri-vate Tab"), so it stops there, as the page sheet's captions do.
                let category = UITraitCollection.current.preferredContentSizeCategory
                let limit = UIContentSizeCategory.extraExtraExtraLarge
                attributes.font = UIFont.preferredFont(
                    forTextStyle: .footnote,
                    compatibleWith: UITraitCollection(preferredContentSizeCategory: category > limit ? limit : category)
                )
                return attributes
            }
            let item = UIButton(configuration: configuration)
            item.maximumContentSizeCategory = .extraExtraExtraLarge
            item.accessibilityIdentifier = shortcut.id
            item.accessibilityLabel = shortcut.accessibilityLabel ?? shortcut.title
            item.titleLabel?.numberOfLines = 2
            item.addAction(UIAction { _ in shortcut.action() }, for: .primaryActionTriggered)
            item.widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).isActive = true
            item.widthAnchor.constraint(lessThanOrEqualToConstant: 108).isActive = true
            item.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).isActive = true
            shortcutRow.addArrangedSubview(item)
        }
        shortcutRow.isHidden = shortcuts.isEmpty
    }

    /// Steps the mark, the sentence and the shortcuts back while suggestions take the space (they
    /// fade, shrink a little and drift up with the shell's snappy spring), or brings them back.
    /// Reduce Motion: a plain crossfade. Receded, they take no touches.
    public func setReceded(_ receded: Bool, animated: Bool) {
        guard receded != isReceded else { return }
        isReceded = receded
        stack.isUserInteractionEnabled = !receded
        stack.accessibilityElementsHidden = receded
        let changes = {
            self.stack.alpha = receded ? 0 : 1
            self.stack.transform = receded && !Motion.prefersCrossfade
                ? CGAffineTransform(translationX: 0, y: -Spacing.l).scaledBy(x: 0.94, y: 0.94)
                : .identity
        }
        guard animated, window != nil else {
            UIView.performWithoutAnimation(changes)
            return
        }
        Motion.animate(Motion.reflow, crossfading: self, changes: changes)
    }

    /// The mark and its company stepped back for typed suggestions.
    public private(set) var isReceded = false

    /// A card that sits under the sentence, above the search field (a "Set as Default Browser"
    /// offer, say). One at most; nil removes it.
    public func setAccessory(_ view: UIView?) {
        accessory?.removeFromSuperview()
        accessory = view
        guard let view else { return }
        // Above the main button (the shortcuts stay last, under it).
        stack.insertArrangedSubview(view, at: stack.arrangedSubviews.firstIndex(of: button) ?? stack.arrangedSubviews.count)
        stack.setCustomSpacing(Spacing.xl, after: label)
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        if glow.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glow.frame = bounds
            CATransaction.commit()
        }
    }

    private func applyReserve() {
        reserve.constant = -bottomReserve - (isRestingCopy ? restingInsets.bottom : 0)
    }

    private func applyGlow() {
        // Private: the screen is drawn dark on Night, and the glow is a low Horizon, the dawn
        // before it breaks.
        let color = isPrivate ? Palette.privateGlow : Palette.startGlow.resolvedColor(with: traitCollection)
        glow.colors = [UIColor.clear.cgColor, color.cgColor]
    }

    @objc private func keyboardWillShow() {
        keyboardUp = true
        applyButton()
    }

    @objc private func keyboardWillHide() {
        keyboardUp = false
        applyButton()
    }

    private func applyButton() {
        button.configuration?.title = buttonTitle
        let aside = keyboardUp || isSearchFieldActive
        let hidden = buttonTitle == nil || aside
        // The shortcuts follow the field too: while it is open, the search sheet takes the touches.
        shortcutRow.isUserInteractionEnabled = !aside
        shortcutRow.accessibilityElementsHidden = aside
        guard button.alpha != (hidden ? 0 : 1) || shortcutRow.alpha != (aside ? 0 : 1) else { return }
        let changes = {
            self.button.alpha = hidden ? 0 : 1
            self.shortcutRow.alpha = aside ? 0 : 1
        }
        // Every start screen hears the keyboard, the ones off screen too (another window's, one
        // drawn for a card's picture). Off screen a fade has nothing to show and never ends:
        // UIKit's animation, started outside a window, never reports its stop, and XCUITest
        // waits for that stop before every step (docs/decisions.md, "UI test idle stalls").
        if isOnScreen { Motion.animate(Motion.quick, changes: changes) } else { changes() }
        button.isUserInteractionEnabled = !hidden
    }

    /// In a window, with nothing above it hidden or clear.
    private var isOnScreen: Bool {
        guard window != nil else { return false }
        var view: UIView? = self
        while let current = view {
            if current.isHidden || current.alpha == 0 { return false }
            view = current.superview
        }
        return true
    }
}
#endif

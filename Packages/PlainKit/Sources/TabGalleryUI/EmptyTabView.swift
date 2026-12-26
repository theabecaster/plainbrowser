#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// What an empty tab shows (and the gallery when a list is empty): the mark in the space above the
/// keyboard and the search field, one sentence, and one main button while the keyboard is down
/// (docs/ui-reference.md: an empty state is one sentence and one main button). Spin the mark and
/// it turns; nothing else moves on its own.
public final class EmptyTabView: UIView {
    /// The sentence under the mark (an offer's, while one shows, takes its place on screen).
    public var message: String = EmptyTabView.defaultMessage {
        didSet { applyOffer() }
    }

    /// An offer the start screen makes in place of its sentence and main button: one sentence,
    /// one button and a close button beside the mark (the empty-tab default-browser card). The
    /// shell decides when one shows.
    public struct Offer {
        public let message: String
        public let buttonTitle: String
        /// The offer's button's accessibility identifier.
        public let buttonID: String
        /// The close button's accessibility identifier.
        public let closeID: String
        public let action: () -> Void
        /// The close button was tapped: the shell remembers it and removes the offer.
        public let close: () -> Void

        public init(
            message: String, buttonTitle: String, buttonID: String, closeID: String,
            action: @escaping () -> Void, close: @escaping () -> Void
        ) {
            self.message = message
            self.buttonTitle = buttonTitle
            self.buttonID = buttonID
            self.closeID = closeID
            self.action = action
            self.close = close
        }
    }

    /// The offer on show, if any (`setOffer`).
    public private(set) var offer: Offer?

    /// Shows `offer` in place of the sentence and the main button, or takes it away. `animated`:
    /// a crossfade, on screen only (off screen a fade never ends; see `applyButton`).
    public func setOffer(_ offer: Offer?, animated: Bool) {
        guard offer != nil || self.offer != nil else { return }
        // Another screen than the paper took.
        loseImprint()
        let changes = {
            self.offer = offer
            self.applyOffer()
            self.layoutIfNeeded()
        }
        if animated, isOnScreen { Motion.crossfade(self, changes: changes) } else { changes() }
    }

    /// An empty private tab: the screen is drawn dark on Coal, and "Private" with the
    /// private mark heads the sentence (docs/decisions.md, "Private mode you can't miss"). One
    /// background and one label's visibility change; nothing is laid out anew besides the title.
    public private(set) var isPrivate = false

    public func setPrivate(_ isPrivate: Bool) {
        guard isPrivate != self.isPrivate else { return }
        self.isPrivate = isPrivate
        setPrivateLook(isPrivate)
        Paper.apply(to: self, private: isPrivate)
        privateTitle.isHidden = !isPrivate
        mark.isPrivate = isPrivate
        applyGlow()
    }

    /// The screen's flat ground for what continues beside it (the Duo outer screen's system
    /// column, `VerticalBarGround`): the private Coal, drawn dark. Nil on Paper, whose texture
    /// the column's own veil already is.
    public var groundColor: UIColor? {
        isPrivate ? Palette.privateBackground.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)) : nil
    }

    /// The main button's title; nil hides it.
    public var buttonTitle: String? {
        didSet { applyButton() }
    }

    /// The main button was tapped.
    public var onAction: (() -> Void)?
    /// A finger came down on a shortcut.
    public var onPressShortcut: ((_ id: String) -> Void)?

    /// The search field is open (Editing mode): the main button and the shortcuts step aside, as
    /// they do for the keyboard, even when a hardware keyboard keeps the software one down.
    public var isSearchFieldActive = false {
        didSet {
            guard isSearchFieldActive != oldValue else { return }
            if isSearchFieldActive { endStanding() }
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
        /// A red count over the symbol ("3"), as an app icon's badge: Messages' unread.
        public var badge: String?
        /// What VoiceOver reads after the name ("3 unread").
        public var accessibilityValue: String?
        public let action: () -> Void

        public init(
            id: String, title: String, accessibilityLabel: String? = nil, symbol: String,
            badge: String? = nil, accessibilityValue: String? = nil, action: @escaping () -> Void
        ) {
            self.id = id
            self.title = title
            self.accessibilityLabel = accessibilityLabel
            self.symbol = symbol
            self.badge = badge
            self.accessibilityValue = accessibilityValue
            self.action = action
        }
    }

    /// Room kept free above the keyboard (or the bottom edge) for the controls that sit there: the
    /// search field and the favorites strip.
    public var bottomReserve: CGFloat = 0 {
        didSet { applyReserve() }
    }

    /// How far the resting bar covers the screen from its top and bottom edges: the top bar and its
    /// strip, or the phone's bar. The safe area knows nothing of either. The mark and its company
    /// keep between them, and the mark gives up size where they would not fit (a phone on its side).
    public var chromeInsets: UIEdgeInsets = .zero {
        didSet {
            guard chromeInsets != oldValue else { return }
            applyChrome()
        }
    }

    /// A resting copy (`init(resting:)`): drawn off screen for a card, so it lays out at rest (the
    /// keyboard down, the field closed) whatever the keyboard does, inside `restingInsets`.
    public let isRestingCopy: Bool

    /// A resting copy's stand-in for the safe area the live start screen has in the window: the
    /// copy is never in it.
    public var restingInsets: UIEdgeInsets = .zero {
        didSet {
            guard restingInsets != oldValue, isRestingCopy, restingEdges.count == 3 else { return }
            applyChrome()
            restingEdges[1].constant = restingInsets.left
            restingEdges[2].constant = -restingInsets.right
            applyReserve()
        }
    }

    public let mark = MarkView()
    /// "Private", under the private mark and over the sentence of an empty private tab.
    private let privateTitle = UILabel()
    private let label = UILabel()
    private let button = UIButton(type: .system)
    /// An offer's close button, at the top trailing corner of the column it fills.
    private let closeButton = UIButton(type: .system)
    /// The shortcuts, side by side; like the main button, only while the keyboard is down.
    private let shortcutRow = UIStackView()
    private let stack = UIStackView()
    private let region = UILayoutGuide()
    private var reserve: NSLayoutConstraint!
    /// The region's top under the bar, and the column's bottom above it (`chromeInsets`).
    private var chromeTop: NSLayoutConstraint!
    private var chromeBottom: NSLayoutConstraint!
    /// A resting copy's region edges: top, leading, trailing (`restingInsets`).
    private var restingEdges: [NSLayoutConstraint] = []
    /// The keyboard covers the screen's foot, read from where it is on each layout. Never kept from
    /// `keyboardWillShow` and `keyboardWillHide`: on iPhone Duo a show can come with no hide after
    /// it, which left the private start screen without its buttons until the app came back
    /// (owner, 2026-12-22; docs/research/tabs-private-flow.md).
    private var keyboardCovers = false
    /// The region's bottom at its resting place, whatever the keyboard does (`holdsPlace`).
    private var restingReserve: NSLayoutConstraint?
    /// Follows the keyboard's guide while the column does not, so its every move still lays this out.
    private let keyboardFollower = UIView()
    private lazy var relief = StartRelief(host: self, content: stack)
    private lazy var reliefHaptics = HapticFigurePlayer()
    /// The paper has the column (`takeImprint`): the opacities are the relief's, and the column keeps
    /// its place.
    public private(set) var isImprinted = false
    /// The paper let go of the column before its time (`loseImprint`): what waited for it waits no more.
    public var onPaperLost: (() -> Void)?
    /// A finger pulls the search sheet off this screen, which is whole under it (`stand`), until the
    /// sheet covers it again (`cover`), the keyboard is gone too or the field opens anew.
    public private(set) var stands = false
    /// Blank paper, about to be made or on the way (`takeImprint(blank:)`).
    private var isMaking = false
    /// The tap that began this was one to answer by feel (`Haptic.isSuppressed`).
    private var imprintFeels = true
    /// Going under is felt (`sinksUnfelt`).
    private var sinkFeels = true
    /// When a new tab's start screen has said all it says (`make(at:)`).
    private var madeFelt: TimeInterval?
    private var laidOutSize = CGSize.zero
    private let glow = CAGradientLayer()

    /// The mark's width: large, the one thing on the screen (Arc's start screen shows its logo the
    /// same way).
    public static let markSize: CGFloat = 132

    /// The narrowest the mark gets in a short window, where the column would run under the bar.
    static let smallestMarkSize: CGFloat = 56

    /// The sentence of a regular start screen that names no profile.
    public static let defaultMessage = String(localized: "Start with a search or an address.")

    /// The largest text an offer's sentence and its button take (`applyOffer`).
    static let offerSentenceLimit = UIContentSizeCategory.accessibilityLarge
    static let offerButtonLimit = UIContentSizeCategory.accessibilityMedium

    /// The offer's close button sits this far trailing of the column's center: half the
    /// sentence's 320 pt measure less half a tap target, so its edge lines up with the sentence's.
    static let offerCloseOffset: CGFloat = 160 - Metrics.tapTarget / 2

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
        glow.locations = Self.glowLocations
        layer.addSublayer(glow)
        applyGlow()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: EmptyTabView, _) in view.applyGlow() }
        mark.isSpinnable = true
        mark.translatesAutoresizingMaskIntoConstraints = false
        mark.isAccessibilityElement = true
        mark.accessibilityTraits = .image
        mark.accessibilityLabel = "Plain"
        mark.accessibilityIdentifier = "startMark"

        label.text = message
        label.font = UIFont.preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        // Plain's own secondary ink: the system's secondary label is 3.35:1 on day paper, below
        // 4.5:1 for body text; the ink keeps it on the textured paper, its glow and private paper.
        label.textColor = Palette.inkSecondary
        label.textAlignment = .center
        label.numberOfLines = 0

        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = Palette.accent
        configuration.baseForegroundColor = Palette.onAccent
        configuration.cornerStyle = .capsule
        configuration.contentInsets = .init(top: Spacing.m, leading: Spacing.xl, bottom: Spacing.m, trailing: Spacing.xl)
        button.configuration = configuration
        button.accessibilityIdentifier = "emptyTabAction"
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if let offer { offer.action() } else { onAction?() }
        }, for: .primaryActionTriggered)

        var close = UIButton.Configuration.plain()
        close.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
        close.baseForegroundColor = Palette.inkSecondary
        closeButton.configuration = close
        closeButton.accessibilityLabel = String(localized: "Close")
        closeButton.isHidden = true
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addAction(UIAction { [weak self] _ in self?.offer?.close() }, for: .primaryActionTriggered)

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
        privateTitle.text = String(localized: "Private")
        privateTitle.font = UIFont.preferredFont(forTextStyle: .title3).withWeight(.semibold)
        privateTitle.textColor = Palette.textPrimary
        privateTitle.textAlignment = .center
        privateTitle.accessibilityLabel = String(localized: "Private")
        privateTitle.accessibilityTraits = .header
        privateTitle.accessibilityIdentifier = "start.privateTitle"
        privateTitle.isHidden = true
        for view in [mark, privateTitle, label, button, shortcutRow] { stack.addArrangedSubview(view) }
        stack.setCustomSpacing(Spacing.xl, after: mark)
        stack.setCustomSpacing(Spacing.s, after: privateTitle)
        addSubview(stack)
        // In the stack, not arranged: it recedes and fades with the mark.
        stack.addSubview(closeButton)
        addLayoutGuide(region)

        let centered = stack.centerYAnchor.constraint(equalTo: region.centerYAnchor)
        // Where the height is short the mark gives way first, then the centering; the words and the
        // buttons (their own compression, 750) never do.
        centered.priority = UILayoutPriority(700)
        let markWidth = mark.widthAnchor.constraint(equalToConstant: Self.markSize)
        markWidth.priority = UILayoutPriority(740)
        chromeBottom = stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor)
        chromeBottom.priority = UILayoutPriority(749)
        // Under the bar or the safe area, whichever reaches lower.
        chromeTop = region.topAnchor.constraint(greaterThanOrEqualTo: topAnchor)
        let regionTop = region.topAnchor.constraint(equalTo: topAnchor)
        regionTop.priority = UILayoutPriority(999)
        // Gives way to the region's edge on a narrow screen.
        let closeCenter = closeButton.centerXAnchor.constraint(equalTo: stack.centerXAnchor, constant: Self.offerCloseOffset)
        closeCenter.priority = .defaultHigh
        let edges: [NSLayoutConstraint]
        if resting {
            // The keyboard's guide rests on the safe area's bottom while the keyboard is down.
            reserve = region.bottomAnchor.constraint(equalTo: bottomAnchor)
            restingEdges = [
                region.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
                region.leadingAnchor.constraint(equalTo: leadingAnchor),
                region.trailingAnchor.constraint(equalTo: trailingAnchor),
            ]
            edges = restingEdges
        } else {
            reserve = region.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor)
            // Where the keyboard's guide rests while the keyboard is down.
            restingReserve = region.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor)
            keyboardFollower.isHidden = true
            keyboardFollower.translatesAutoresizingMaskIntoConstraints = false
            addSubview(keyboardFollower)
            edges = [
                keyboardFollower.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
                keyboardFollower.leadingAnchor.constraint(equalTo: leadingAnchor),
                keyboardFollower.widthAnchor.constraint(equalToConstant: 0),
                keyboardFollower.heightAnchor.constraint(equalToConstant: 0),
                region.topAnchor.constraint(greaterThanOrEqualTo: safeAreaLayoutGuide.topAnchor),
                region.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
                region.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            ]
        }
        NSLayoutConstraint.activate(edges + [
            reserve,
            chromeTop,
            regionTop,
            chromeBottom,
            centered,
            stack.topAnchor.constraint(greaterThanOrEqualTo: region.topAnchor, constant: Spacing.l),
            stack.centerXAnchor.constraint(equalTo: region.centerXAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: region.widthAnchor, constant: -Spacing.xl * 2),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            markWidth,
            mark.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.smallestMarkSize),
            mark.heightAnchor.constraint(equalTo: mark.widthAnchor, multiplier: 1 / MarkView.aspect),
            // The offer's column: as wide as the sentence may be, the close button at its corner,
            // level with the mark's top.
            closeButton.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            closeButton.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            closeButton.topAnchor.constraint(equalTo: mark.topAnchor, constant: -Spacing.s),
            closeButton.trailingAnchor.constraint(lessThanOrEqualTo: region.trailingAnchor, constant: -Spacing.s),
            closeCenter,
        ])
        applyChrome()
        applyButton()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Replaces the shortcuts under the main button: only the ones that apply (the shell decides,
    /// from docs/state-rules.md). Each is a symbol over a short caption, quiet next to the main
    /// button, at least a full tap target.
    public func setShortcuts(_ shortcuts: [Shortcut]) {
        loseImprint()
        shortcutRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for shortcut in shortcuts {
            var configuration = UIButton.Configuration.plain()
            configuration.image = UIImage(symbol: shortcut.symbol)
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
            configuration.imagePlacement = .top
            configuration.imagePadding = Spacing.xs
            configuration.title = shortcut.title
            configuration.titleAlignment = .center
            // Ink secondary: the system's secondary label read lighter than the symbols over it.
            configuration.baseForegroundColor = Palette.inkSecondary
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
                // A caption on two lines (large text) stays under its symbol.
                let centered = NSMutableParagraphStyle()
                centered.alignment = .center
                attributes.paragraphStyle = centered
                return attributes
            }
            let item = ShortcutButton(configuration: configuration)
            item.maximumContentSizeCategory = .extraExtraExtraLarge
            item.accessibilityIdentifier = shortcut.id
            item.accessibilityLabel = shortcut.accessibilityLabel ?? shortcut.title
            item.setBadge(shortcut.badge, spoken: shortcut.accessibilityValue)
            item.titleLabel?.numberOfLines = 2
            item.addAction(UIAction { _ in shortcut.action() }, for: .primaryActionTriggered)
            item.addAction(UIAction { [weak self] _ in self?.onPressShortcut?(shortcut.id) }, for: .touchDown)
            item.widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).isActive = true
            // Columns side by side stay narrow; one alone has the row, so its caption keeps one line.
            if shortcuts.count > 1 { item.widthAnchor.constraint(lessThanOrEqualToConstant: 108).isActive = true }
            item.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).isActive = true
            shortcutRow.addArrangedSubview(item)
        }
        shortcutRow.isHidden = shortcuts.isEmpty
    }

    /// Changes one shortcut's badge in place (Messages' unread count arriving), without building
    /// the row again.
    public func setShortcutBadge(id: String, badge: String?, spoken: String?) {
        for case let item as ShortcutButton in shortcutRow.arrangedSubviews where item.accessibilityIdentifier == id {
            // A count that comes or goes is not among what the paper took.
            if item.hasBadge != (badge != nil) { loseImprint() }
            item.setBadge(badge, spoken: spoken)
        }
    }

    /// Steps the mark, the sentence and the shortcuts back while suggestions take the space (they
    /// fade, shrink a little and drift up with the shell's snappy spring), or brings them back.
    /// Reduce Motion: a plain crossfade. Receded, they take no touches.
    public func setReceded(_ receded: Bool, animated: Bool) {
        guard receded != isReceded else { return }
        isReceded = receded
        defer { if !receded { endImprintIfFree() } }
        applyTouches()
        if isImprinted, receded || riseFromPaper(animated: animated) { return }
        let changes = {
            self.stack.alpha = receded ? 0 : 1
            self.stack.transform = receded && !Motion.prefersCrossfade
                ? CGAffineTransform(translationX: 0, y: -Motion.startRecedeDrift)
                    .scaledBy(x: Motion.startRecedeScale, y: Motion.startRecedeScale)
                : .identity
        }
        guard animated, window != nil else {
            UIView.performWithoutAnimation(changes)
            return
        }
        Motion.animate(Motion.even(Motion.reflowSpring), crossfading: self, changes: changes)
    }

    /// The mark and its company stepped back for typed suggestions, or gone into the paper.
    public private(set) var isReceded = false

    /// The main button and the shortcuts are on screen (not stepped aside for the field or the keyboard).
    var showsButtons: Bool {
        !stack.isHidden && stack.alpha == 1 && [button, shortcutRow].allSatisfy { $0.alpha == 1 && !$0.isHidden && $0.window != nil }
    }
    var takesTouches: Bool { stack.isUserInteractionEnabled && button.isUserInteractionEnabled && shortcutRow.isUserInteractionEnabled }
    /// The shortcuts in the row, by identifier.
    var shortcutIDs: [String] { shortcutRow.arrangedSubviews.compactMap(\.accessibilityIdentifier) }

    override public func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil { endPaperMotion() }
    }

    override public var isHidden: Bool {
        didSet { if isHidden, !oldValue { endPaperMotion() } }
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        followKeyboard()
        if laidOutSize != bounds.size {
            laidOutSize = bounds.size
            // A fold or a rotation: the motion ends where it was going.
            // Its pictures lie where the parts were.
            endPaperMotion()
            loseImprint()
        }
        endImprintIfFree()
        if glow.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glow.frame = bounds
            CATransaction.commit()
        }
    }

    private func applyReserve() {
        reserve.constant = -bottomReserve - (isRestingCopy ? restingInsets.bottom : 0)
        restingReserve?.constant = reserve.constant
    }

    private func applyChrome() {
        chromeTop.constant = chromeInsets.top
        chromeBottom.constant = -chromeInsets.bottom - Spacing.s
        if isRestingCopy { restingEdges[0].constant = restingInsets.top }
    }

    private func applyGlow() {
        // At once: a bare layer fades by itself, and the regular glow showed green under private's.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.colors = Self.glowColors(private: isPrivate, traits: traitCollection)
        CATransaction.commit()
    }

    /// The wash toward the bottom: clear down to `glowLocations[0]` of the height, then rising to
    /// the glow color at the bottom edge. The shell carries it under the system's vertical bar.
    public static let glowLocations: [NSNumber] = [0.35, 1]

    /// The wash's colors. Private: the screen is drawn dark on Coal, and the glow is Coal's
    /// ink, low at the bottom.
    public static func glowColors(private isPrivate: Bool, traits: UITraitCollection) -> [CGColor] {
        let color = isPrivate ? Palette.privateGlow : Palette.startGlow.resolvedColor(with: traits)
        return [UIColor.clear.cgColor, color.cgColor]
    }

    private func applyOffer() {
        label.text = offer?.message ?? message
        // An offer's sentence and button both have to clear the bar on the smallest phone at the
        // largest sizes: the button stops where the intro's does, the sentence a little later.
        label.maximumContentSizeCategory = offer == nil ? nil : Self.offerSentenceLimit
        button.maximumContentSizeCategory = offer == nil ? nil : Self.offerButtonLimit
        button.accessibilityIdentifier = offer?.buttonID ?? "emptyTabAction"
        closeButton.accessibilityIdentifier = offer?.closeID
        closeButton.isHidden = offer == nil
        applyButton()
    }

    /// The buttons only while the keyboard is down: with it up, the field is the action. A resting
    /// copy always shows them. The guide moves the column, so its every move lays this out. A
    /// hardware keyboard's shortcuts bar is far lower than a keyboard and covers nothing.
    private func followKeyboard() {
        guard !isRestingCopy else { return }
        // Out of a window the guide says nothing.
        let covers = window != nil && bounds.maxY - safeAreaInsets.bottom - keyboardLayoutGuide.layoutFrame.minY > Metrics.tapTarget * 3
        guard covers != keyboardCovers else { return }
        keyboardCovers = covers
        applyButton()
    }

    private func applyButton() {
        button.configuration?.title = offer?.buttonTitle ?? buttonTitle
        let covered = keyboardCovers || isSearchFieldActive
        let aside = covered && !stands
        let hidden = (offer?.buttonTitle ?? buttonTitle) == nil || aside
        button.isUserInteractionEnabled = !hidden
        // The shortcuts follow the field too: while it is open, the search sheet takes the touches.
        shortcutRow.isUserInteractionEnabled = !aside
        shortcutRow.accessibilityElementsHidden = aside
        applyTouches()
        let wasImprinted = isImprinted
        endImprintIfFree()
        if wasImprinted { return }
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
    }

    /// None while it is stepped back, nor where only a finger has uncovered it: the sheet's still.
    private func applyTouches() {
        let takes = !isReceded && !(stands && (keyboardCovers || isSearchFieldActive))
        stack.isUserInteractionEnabled = takes
        stack.accessibilityElementsHidden = !takes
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

// MARK: - Pressed into the paper

extension EmptyTabView {
    /// The smallest mark whose imprint still reads as one.
    static let smallestImprint: CGFloat = 80

    /// The start screen as `StartRelief` presses it, laid out as it is now. Nil where it plays the
    /// plain motion instead: an offer or a turned or small mark, accessibility text, flat paper
    /// (Increase Contrast, Reduce Transparency). Regular and private alike.
    func reliefScene() -> StartRelief.Scene? {
        let traits = traitCollection
        guard offer == nil, buttonTitle != nil, mark.isUpright, mark.bounds.width >= Self.smallestImprint,
              !traits.preferredContentSizeCategory.isAccessibilityCategory,
              traits.accessibilityContrast != .high, !UIAccessibility.isReduceTransparencyEnabled else { return nil }
        let scale = traits.displayScale > 0 ? traits.displayScale : 3
        let mark = mark, markFrame = mark.convert(mark.bounds, to: self)
        var shapes: [StartReliefMotion.Part: StartRelief.Shape] = [:], frames = [markFrame]
        shapes[.mark] = StartRelief.Shape(
            art: { .init(frame: markFrame, stamps: mark.reliefStamps, wall: .mark) }, tracks: mark.reliefTracks
        )
        let search = button.convert(button.bounds, to: self)
        let capsule = UIBezierPath(roundedRect: button.bounds, cornerRadius: button.bounds.height / 2).cgPath
        let inner = search.insetBy(dx: 5, dy: 5)
        var searchTracks = [StartRelief.Track.color(button.layer, rank: 0.6)]
        if let title = button.titleLabel { searchTracks.append(StartRelief.Track(layer: title.layer) { $0.words }) }
        shapes[.button] = StartRelief.Shape(
            art: { .init(frame: search, stamps: [.fill(capsule, level: 1)], wall: .button) }, tracks: searchTracks,
            fill: (UIBezierPath(roundedRect: inner, cornerRadius: inner.height / 2).cgPath, Palette.accent.resolvedColor(with: traits).cgColor)
        )
        frames.append(search)
        var captions: [CALayer] = [], names: [String] = []
        if !shortcutRow.isHidden, let row = reliefSymbols(scale: scale) {
            shapes[.shortcuts] = row.shape
            frames.append(row.box)
            captions = row.captions
            names = row.names
        }
        // Whole pixels: the resting copy the pictures are made from has other rounding than the live view.
        let places = frames.map { f in [f.minX, f.minY, f.width, f.height].map { "\(Int(($0 * scale).rounded()))" }.joined(separator: " ") }
        let look = isPrivate ? "private" : "\(traits.userInterfaceStyle.rawValue)"
        return StartRelief.Scene(
            shapes: shapes, words: [.sentence: [label.layer, privateTitle.layer], .captions: captions], look: reliefLook, scale: scale,
            isPrivate: isPrivate, key: ([look, "\(scale)", "\(traits.legibilityWeight.rawValue)"] + places + names).joined(separator: "|")
        )
    }

    private var reliefLook: StartReliefArt.Look {
        isPrivate ? .coal : traitCollection.userInterfaceStyle == .dark ? .night : .day
    }

    /// The shortcuts' symbols as one shape: their picture, drawn only to make the relief's.
    private func reliefSymbols(scale: CGFloat) -> (shape: StartRelief.Shape, box: CGRect, captions: [CALayer], names: [String])? {
        let items = shortcutRow.arrangedSubviews.compactMap { $0 as? UIButton }
        let symbols = items.compactMap { item in item.imageView.map { ($0, $0.convert($0.bounds, to: self)) } }.filter { !$0.1.isEmpty }
        guard let first = symbols.first else { return nil }
        let box = symbols.reduce(first.1) { $0.union($1.1) }
        let art = { () -> StartReliefArt.Part? in
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = false
            let ink = UIGraphicsImageRenderer(size: box.size, format: format).image { _ in
                for (view, frame) in symbols { view.image?.draw(in: frame.offsetBy(dx: -box.minX, dy: -box.minY)) }
            }
            return ink.cgImage.map { StartReliefArt.Part(frame: box, stamps: [.ink($0)], wall: .symbols) }
        }
        // The words alone: a view of the button's that holds its symbol too would keep the color back
        // until the captions' turn.
        let captions = items.compactMap { $0.titleLabel?.layer }
        return (
            StartRelief.Shape(art: art, tracks: symbols.map { .color($0.0.layer, rank: 0.9) }), box,
            captions, items.map { $0.accessibilityIdentifier ?? "" }
        )
    }

    // MARK: The motion, for the shell

    /// Whether the paper moves at all: not under Reduce Motion, in Low Power Mode or on a hot phone.
    public static var imprintPlays: Bool {
        Motion.playsPaper
    }

    /// Makes the imprint's pictures from `copy`, a resting copy of this screen in either mode
    /// (`BrowserViewController.prepareImprints`), at idle.
    public func prepareImprint(from copy: EmptyTabView) {
        guard Self.imprintPlays, let scene = copy.reliefScene() else { return }
        relief.prepare(scene, placing: false) { [weak self] in
            // The layers wait on this screen; the pictures are the copy's, the same to the pixel.
            guard let self, scene.isPrivate == isPrivate, let own = reliefScene(), own.key == scene.key, !isImprinted, !isReceded, !relief.isPlaying else { return }
            _ = relief.take(own)
        }
    }

    /// The background: the start screen is out of the paper, and its pictures stay where they take none
    /// of Plain's memory. False when they went (`dropImprints`) and have to be made again.
    public func restImprints() -> Bool {
        guard !isRestingCopy, relief.isOnDisk else {
            dropImprints()
            return false
        }
        loseImprint()
        return true
    }

    /// Lets the pictures go (a memory warning, the background).
    public func dropImprints() {
        guard !isRestingCopy else { return }
        loseImprint()
        relief.drop()
    }

    /// The search sheet is about to open over the resting start screen: from here the column is the
    /// paper's, and `sink(at:)` presses it in. False where the plain motion plays.
    /// `blank`: a new tab, whose start screen is made here (`make(at:)`): blank paper until then.
    @discardableResult
    public func takeImprint(blank: Bool = false) -> Bool {
        // A new tab's, blank or on its way up: its own already.
        if isImprinted, isMaking, relief.isPlaying || relief.isUnder { return true }
        guard !isRestingCopy, isOnScreen, !isReceded, !isSearchFieldActive, Self.imprintPlays else { return false }
        holdsPlace(true)
        layoutIfNeeded()
        // Before the keyboard: under one already up the column has moved and its buttons are gone.
        guard isImprinted || !keyboardCovers, let scene = reliefScene(), relief.take(scene) else {
            loseImprint()
            holdsPlace(false)
            return false
        }
        isImprinted = true
        isMaking = blank
        madeFelt = nil
        imprintFeels = !Haptic.isSuppressed
        sinkFeels = true
        if blank { relief.settle(up: false) }
        reliefHaptics.prepare([.soft, .light], in: self)
        return true
    }

    /// Under the paper as the sheet comes, from `start` (media time, the sheet's own). Asked again
    /// with another start, the last one counts.
    public func sink(at start: TimeInterval) {
        guard isImprinted, !stands else { return }
        guard !isHidden else { return sinkAtOnce() }
        // A start screen just made has been felt twice; its going under is the sheet's. Asked under
        // before it was all there (a key), what it has not said yet is off.
        if isMaking, let madeFelt, start < madeFelt { reliefHaptics.cancel() }
        relief.play(up: false, from: start)
        guard !isMaking, sinkFeels else { return }
        feel("startIn", [(relief.felt(.shortcuts), .soft, FixedChoices.imprintHapticSoft)])
    }

    /// This time it goes under without a tap: another motion has just been felt.
    public func sinksUnfelt() {
        guard isImprinted else { return }
        sinkFeels = false
        if !isMaking { reliefHaptics.cancel() }
    }

    /// Only the ground shows: search comes with a change of mode, and the mark and the buttons on their way
    /// into the paper would ghost through its ink. Their own state goes on under it.
    public var isBare = false {
        didSet {
            guard isBare != oldValue else { return }
            if !isBare, window != nil {
                let fade = CATransition()
                fade.duration = Motion.startStandsFade
                layer.add(fade, forKey: "plain.bare")
            }
            // A mask with nothing in it: the opacities are the motions' own.
            stack.layer.mask = isBare ? CALayer() : nil
            relief.isOutOfSight = isBare
        }
    }

    /// The parts are on their way into the paper or out of it: no picture of the screen at rest.
    public var isPaperMoving: Bool { relief.isPlaying }

    /// Out of sight, or laid out anew: the motion ends where it was going, and nothing is felt later.
    private func endPaperMotion() {
        guard !isRestingCopy, relief.isPlaying else { return }
        reliefHaptics.cancel()
        relief.finish()
    }


    /// Under the paper at once: a sheet that opens without a motion.
    public func sinkAtOnce() {
        guard isImprinted else { return }
        settleAtOnce(up: false)
    }

    private func settleAtOnce(up: Bool) {
        reliefHaptics.cancel()
        relief.settle(up: up)
    }

    /// The blank paper of a new tab becomes its start screen, from `start`.
    public func make(at start: TimeInterval) {
        guard isImprinted, isMaking else { return }
        relief.play(up: true, from: start)
        madeFelt = relief.felt(.shortcuts)
        feel("startMade", [
            (relief.felt(.mark), .soft, FixedChoices.imprintHapticSoft), (relief.felt(.shortcuts), .light, FixedChoices.imprintHapticLight),
        ])
    }

    /// Whole at once, unseen and unfelt: what covers it came first.
    public func makeUnseen() {
        guard isImprinted, isMaking else { return }
        reliefHaptics.cancel()
        relief.settle(up: true)
        isMaking = false
        // The sheet may still follow.
        sinkFeels = false
        endImprintIfFree()
    }

    /// A finger takes the sheet: the start screen is whole and at rest from here, whatever played, and
    /// nothing is felt later. The top of the mark can show over an open sheet (the Duo's outer
    /// screen), so the change is a short crossfade, never a pop.
    public func stand() {
        guard !stands, !isHidden else { return }
        stands = true
        crossfadeStanding {
            isMaking = false
            // Where it rests, not above the keyboard: it does not move as the keyboard leaves either.
            holdsPlace(true)
            setReceded(false, animated: false)
            if isImprinted { settleAtOnce(up: true) }
            applyButton()
            layoutIfNeeded()
        }
    }

    /// The sheet is over it again: under the paper, unseen and unfelt.
    public func cover() {
        guard stands else { return }
        crossfadeStanding {
            endStanding()
            setReceded(true, animated: false)
            sinkAtOnce()
            applyButton()
        }
    }

    private func endStanding() {
        guard stands else { return }
        stands = false
        if !isImprinted { holdsPlace(false) }
    }

    private func crossfadeStanding(_ changes: () -> Void) {
        let fade = CATransition()
        fade.duration = Motion.startStandsFade
        layer.add(fade, forKey: "plain.stands")
        UIView.performWithoutAnimation(changes)
    }

    /// Up out of the paper as the sheet leaves. False: the paper has let go of a column out of sight,
    /// which comes back the plain way.
    private func riseFromPaper(animated: Bool) -> Bool {
        isMaking = false
        guard animated else {
            settleAtOnce(up: true)
            return true
        }
        // Turned, folded or dressed otherwise since: these are not its pictures any more.
        // So may the wish for less motion have come while the sheet was open.
        guard Self.imprintPlays, let scene = reliefScene(), scene.key == relief.key else {
            loseImprint()
            UIView.performWithoutAnimation { stack.alpha = 0 }
            return false
        }
        relief.play(up: true, from: CACurrentMediaTime())
        feel("startOut", [(relief.felt(.shortcuts), .light, FixedChoices.imprintHapticLight)])
        return true
    }

    /// The paper lets go of the column at once, as it stands: at rest, or stepped back the plain way.
    private func loseImprint() {
        guard !isRestingCopy else { return }
        reliefHaptics.cancel()
        if relief.isPlaying || isImprinted { relief.settle(up: true) }
        guard isImprinted else { return }
        isImprinted = false
        isMaking = false
        UIView.performWithoutAnimation {
            stack.alpha = isReceded ? 0 : 1
            holdsPlace(stands)
        }
        applyButton()
        onPaperLost?()
    }

    /// The column is the views' own again, once nothing covers it.
    private func endImprintIfFree() {
        guard isImprinted || stands, !isReceded, !isSearchFieldActive, !(isMaking && relief.isUnder) else { return }
        // A hardware keyboard's bar covers nothing, but it holds the guide up: the column would move.
        guard !keyboardCovers, window == nil || bounds.maxY - safeAreaInsets.bottom - keyboardLayoutGuide.layoutFrame.minY < 1 else { return }
        isImprinted = false
        isMaking = false
        stands = false
        holdsPlace(false)
    }

    /// An imprint can't slide over the paper: the column stays where it rests while the keyboard
    /// comes and goes.
    private func holdsPlace(_ holds: Bool) {
        guard let restingReserve, restingReserve.isActive != holds else { return }
        if holds {
            reserve.isActive = false
            restingReserve.isActive = true
        } else {
            restingReserve.isActive = false
            reserve.isActive = true
        }
    }

    private func feel(_ name: String, _ taps: [(time: TimeInterval?, style: HapticFigure.Style, intensity: Double)]) {
        let due = taps.compactMap { tap in tap.time.map { HapticFigure.Tap(time: $0, style: tap.style, intensity: tap.intensity) } }
        guard imprintFeels, let first = due.first else { return reliefHaptics.cancel() }
        let begin = first.time
        reliefHaptics.play(HapticFigure(name, taps: due.map { .init(time: $0.time - begin, style: $0.style, intensity: $0.intensity) }), in: self, from: begin)
    }

    #if DEBUG
    /// Tests: what is felt, as it is played.
    var imprintFigures: ((HapticFigure?) -> Void)? {
        get { reliefHaptics.recorder }
        set { reliefHaptics.recorder = newValue }
    }
    var reliefForTests: StartRelief { relief }
    #endif
}

/// A start screen shortcut that can wear a red count at its symbol's top trailing corner.
private final class ShortcutButton: UIButton {
    private var badge: UnreadCountBadge?
    private var badgeX: NSLayoutConstraint?
    private var badgeY: NSLayoutConstraint?

    var hasBadge: Bool { badge?.text != nil }

    func setBadge(_ text: String?, spoken: String?) {
        if text != nil, badge == nil {
            let made = UnreadCountBadge()
            made.translatesAutoresizingMaskIntoConstraints = false
            addSubview(made)
            let x = made.centerXAnchor.constraint(equalTo: leftAnchor)
            let y = made.centerYAnchor.constraint(equalTo: topAnchor)
            NSLayoutConstraint.activate([x, y])
            badge = made
            badgeX = x
            badgeY = y
        }
        badge?.text = text
        accessibilityValue = spoken
        setNeedsLayout()
    }

    /// The badge's center on the symbol's top trailing corner, as iOS sets an app icon's.
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let badge, !badge.isHidden, let image = imageView?.frame, !image.isEmpty else { return }
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let x = (rtl ? image.minX : image.maxX).rounded()
        let y = image.minY.rounded()
        if badgeX?.constant != x || badgeY?.constant != y {
            badgeX?.constant = x
            badgeY?.constant = y
            super.layoutSubviews()
        }
        bringSubviewToFront(badge)
    }
}
#endif

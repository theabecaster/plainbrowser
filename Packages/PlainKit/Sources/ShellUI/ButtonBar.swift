#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The page's buttons: Back, Forward, Tabs (the gallery; a long press for the tab menu), New Tab (a
/// long press for a tab of the other kind) and More (the page menu, which holds Share).
///
/// Where the system has a vertical bar (the iPhone Duo's outer screen), they are the navigation
/// controller's toolbar items with `.verticalPreferred`, so the system places them in its side
/// column (docs/plan.md, section 6). Elsewhere they are this glass bar under the URL pill, which
/// collapses with the pill as the page scrolls. A system toolbar would change the page's safe
/// area as it hides, which relayouts the page; this bar moves by transform only.
enum PageButton: CaseIterable {
    case back, forward, tabs, newTab, more

    var symbol: String {
        switch self {
        case .back: "chevron.backward"
        case .forward: "chevron.forward"
        case .tabs: "square.on.square"
        case .newTab: "plus"
        case .more: "ellipsis"
        }
    }

    var title: String {
        switch self {
        case .back: "Back"
        case .forward: "Forward"
        case .tabs: "Tabs"
        case .newTab: "New Tab"
        case .more: "More"
        }
    }

    var identifier: String {
        switch self {
        case .back: "back"
        case .forward: "forward"
        case .tabs: "tabs"
        case .newTab: "newTab"
        case .more: "more"
        }
    }
}

/// The glass button bar under the pill on iPhones without a vertical bar.
final class ButtonBar: UIView {
    private let glass = Glass.makeView(shape: .capsule)
    /// The soft paper glow under the glass shapes, so the symbols read over any page.
    private let scrim = ChromeScrim()
    private(set) var stack = UIStackView()
    private(set) var buttons: [PageButton: UIButton] = [:]
    /// Beside the pill on the start screen: only the buttons that show, each a round glass slot.
    private(set) var isBesidePill = false
    /// A prototype phone bar (`PhoneBarVariant`): a hidden button gives up its slot under the pill
    /// too, so the buttons that show share the row evenly.
    var packsHidden = false
    private var stackLeading: NSLayoutConstraint!
    private var stackTrailing: NSLayoutConstraint!
    /// The bar's width while beside the pill: one `ChromeGeometry.barHeight` per button.
    private(set) var besideWidth: NSLayoutConstraint!

    /// The split shape (the top bar of a wide screen, and a phone's one bottom row on its side):
    /// Back and Forward in a group at the row's leading end, Tabs, New Tab and More in one at its
    /// trailing end, the pill between them, where Safari has them on the Duo's inner screen and
    /// on iPad. In the top bar Back and Forward are always there (`ControlRules.back`), and the
    /// trailing group holds only what shows and grows away from More (Tabs and New Tab come in to
    /// its left), so More never moves. The pill keeps its place either way.
    private(set) var isSplit = false
    /// The top bar's look (owner, 2026-11-29: "I'd like the buttons around the search bar to not
    /// have that bubble-like background; the bare button glyphs are better"): no glass behind the
    /// two groups, only the glyphs in ink on the band's glass, each in its 44 pt slot with the
    /// pointer's highlight and the button's own press dimming. The pill keeps its glass.
    private(set) var isBare = false
    private var isPrivate = false
    /// The split shape's leading capsule holds only the buttons that show (the top bar, as Safari
    /// has it); off, it keeps both slots and Forward hides in place (the one bottom row in compact
    /// height, so the capsule never changes shape under the thumb inside a mode).
    private(set) var packsLeading = true
    private let trailingGlass = Glass.makeView(shape: .capsule)
    private let trailingStack = UIStackView()
    private var glassTrailing: NSLayoutConstraint!
    private var splitConstraints: [NSLayoutConstraint] = []
    private var leadingWidth: NSLayoutConstraint?
    private var trailingWidth: NSLayoutConstraint?
    /// The buttons in the trailing capsule of the split shape.
    static let trailingKinds: [PageButton] = [.tabs, .newTab, .more]
    /// The width of each capsule of the split shape: one 44 pt slot per button.
    static var splitLeadingWidth: CGFloat { slot * CGFloat(PageButton.allCases.count - trailingKinds.count) }
    static var splitTrailingWidth: CGFloat { slot * CGFloat(trailingKinds.count) }
    private static var slot: CGFloat { CGFloat(FixedChoices.topBarHeight) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        scrim.frame = bounds
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(scrim)
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(stack)
        for kind in PageButton.allCases {
            var configuration = UIButton.Configuration.plain()
            configuration.image = UIImage(systemName: kind.symbol)
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
            let button = BarButton(configuration: configuration)
            button.accessibilityLabel = kind.title
            button.accessibilityIdentifier = kind.identifier
            button.isEnabled = false
            Pointer.highlight(button)
            buttons[kind] = button
            stack.addArrangedSubview(button)
        }
        // A long press shows a button large at the biggest text sizes, as a toolbar does.
        addInteraction(UILargeContentViewerInteraction())
        stackLeading = stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: Spacing.s)
        stackTrailing = stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -Spacing.s)
        besideWidth = widthAnchor.constraint(equalToConstant: ChromeGeometry.barHeight)
        glassTrailing = glass.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            stackLeading, stackTrailing,
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassTrailing,
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])

        // The split shape's trailing capsule: built once, in the view only while split.
        trailingStack.axis = .horizontal
        trailingStack.distribution = .fillEqually
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingGlass.translatesAutoresizingMaskIntoConstraints = false
        trailingGlass.contentView.addSubview(trailingStack)
        trailingStack.topAnchor.constraint(equalTo: trailingGlass.contentView.topAnchor).isActive = true
        trailingStack.bottomAnchor.constraint(equalTo: trailingGlass.contentView.bottomAnchor).isActive = true
        trailingStack.leadingAnchor.constraint(equalTo: trailingGlass.contentView.leadingAnchor).isActive = true
        trailingStack.trailingAnchor.constraint(equalTo: trailingGlass.contentView.trailingAnchor).isActive = true
    }

    /// Between the bar under the pill (or beside it) and the top bar's two capsules. The buttons
    /// move between the capsules and keep their actions and menus. The caller owns the constraints
    /// that place the bar: in the split shape it spans the row, and the pill sits between the
    /// capsules. Call inside the layout's animation.
    func setSplit(_ split: Bool, packsLeading packs: Bool = true) {
        if split, isSplit, packs != packsLeading {
            packsLeading = packs
            return updateCapsules()
        }
        packsLeading = packs
        guard split != isSplit else { return }
        if split { setBesidePill(false) }
        isSplit = split
        if split {
            addSubview(trailingGlass)
            for kind in Self.trailingKinds {
                let button = button(kind)
                stack.removeArrangedSubview(button)
                trailingStack.addArrangedSubview(button)
            }
            glassTrailing.isActive = false
            stackLeading.constant = 0
            stackTrailing.constant = 0
            let leading = glass.widthAnchor.constraint(equalToConstant: Self.splitLeadingWidth)
            leadingWidth = leading
            let trailing = trailingGlass.widthAnchor.constraint(equalToConstant: Self.splitTrailingWidth)
            trailingWidth = trailing
            splitConstraints = [
                leading,
                trailingGlass.topAnchor.constraint(equalTo: topAnchor),
                trailingGlass.bottomAnchor.constraint(equalTo: bottomAnchor),
                trailingGlass.trailingAnchor.constraint(equalTo: trailingAnchor),
                trailing,
            ]
            NSLayoutConstraint.activate(splitConstraints)
        } else {
            NSLayoutConstraint.deactivate(splitConstraints)
            splitConstraints = []
            leadingWidth = nil
            trailingWidth = nil
            for case let button as UIButton in stack.arrangedSubviews {
                let removed = (isBesidePill || packsHidden) && !button.isUserInteractionEnabled
                if button.isHidden != removed { button.isHidden = removed }
            }
            for kind in Self.trailingKinds {
                let button = button(kind)
                trailingStack.removeArrangedSubview(button)
                stack.addArrangedSubview(button)
                let removed = (isBesidePill || packsHidden) && !button.isUserInteractionEnabled
                if button.isHidden != removed { button.isHidden = removed }
            }
            trailingGlass.removeFromSuperview()
            glassTrailing.isActive = true
            stackLeading.constant = Spacing.s
            stackTrailing.constant = -Spacing.s
        }
        updateCapsules()
    }

    /// The glass behind the buttons: Plain's tint, or none in the top bar (`isBare`). The glass
    /// views stay as the groups' containers either way, so nothing is moved between views.
    func setBare(_ bare: Bool) {
        guard bare != isBare else { return }
        isBare = bare
        applyLook()
    }

    /// A group of the split shape with no button showing (Back and Forward on a phone's start
    /// screen) leaves no empty glass behind.
    private func updateCapsules() {
        let leadingShown = stack.arrangedSubviews.filter { $0.isUserInteractionEnabled }
        if isSplit {
            // Back and Forward: only what shows, packed from Back; or both slots, kept.
            for view in stack.arrangedSubviews {
                let hidden = packsLeading && !view.isUserInteractionEnabled
                if view.isHidden != hidden { view.isHidden = hidden }
            }
            let slots = packsLeading ? max(1, leadingShown.count) : stack.arrangedSubviews.count
            let width = Self.slot * CGFloat(slots)
            if leadingWidth?.constant != width { leadingWidth?.constant = width }
            // Tabs, New Tab and More: only what shows, packed toward More.
            var trailingShown = 0
            for view in trailingStack.arrangedSubviews {
                // Only the top bar packs (`packsLeading`): a phone's one bottom row keeps its slots.
                let hidden = packsLeading && !view.isUserInteractionEnabled
                if !hidden { trailingShown += 1 }
                if view.isHidden != hidden { view.isHidden = hidden }
            }
            let trailing = packsLeading ? Self.slot * CGFloat(max(1, trailingShown)) : Self.splitTrailingWidth
            if trailingWidth?.constant != trailing { trailingWidth?.constant = trailing }
        }
        let showsLeading = !isSplit || !leadingShown.isEmpty
        if glass.isHidden == showsLeading { glass.isHidden = !showsLeading }
        let showsTrailing = trailingStack.arrangedSubviews.contains { $0.isUserInteractionEnabled }
        if trailingGlass.isHidden == showsTrailing { trailingGlass.isHidden = !showsTrailing }
        setNeedsLayout()
    }

    /// In the split shape only the two capsules take touches: the pill sits in the gap.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard isSplit else { return super.point(inside: point, with: event) }
        return glass.frame.contains(point) || trailingGlass.frame.contains(point)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func button(_ kind: PageButton) -> UIButton { buttons[kind]! }

    /// Shows, dims or hides a button in place (docs/state-rules.md, principle 5). A hidden button
    /// keeps its slot, so the others never move under the thumb, and leaves the accessibility tree.
    func setVisibility(_ visibility: ControlVisibility, for kind: PageButton) {
        let button = button(kind)
        button.isEnabled = visibility.isEnabled
        let alpha: CGFloat = visibility.isVisible ? 1 : 0
        button.isUserInteractionEnabled = visibility.isVisible
        button.accessibilityElementsHidden = !visibility.isVisible
        button.isAccessibilityElement = visibility.isVisible
        // Beside the pill a hidden button gives up its slot: the bar is only what it shows. So
        // does Back or Forward in the top bar's leading capsule.
        let packs = isBesidePill || (packsHidden && !isSplit) || (isSplit && packsLeading && button.superview === stack)
            || (isSplit && packsLeading && button.superview === trailingStack)
        let removed = packs && !visibility.isVisible
        if button.isHidden != removed { button.isHidden = removed }
        if isBesidePill { updateBesideWidth() }
        if isSplit { updateCapsules() }
        guard button.alpha != alpha else { return }
        if window == nil || UIView.inheritedAnimationDuration > 0 {
            button.alpha = alpha
        } else {
            Motion.animate(Motion.quick) { button.alpha = alpha }
        }
    }

    /// Between the full-width bar (a page) and the round glass button beside the pill (the start
    /// screen, `ControlRules.barBesidePill`). The caller owns the constraints that place the bar;
    /// this sets its own width and packs the buttons that show. Call inside the layout's animation.
    func setBesidePill(_ beside: Bool) {
        guard beside != isBesidePill, !(beside && isSplit) else { return }
        isBesidePill = beside
        for button in buttons.values {
            let removed = (beside || packsHidden) && !button.isUserInteractionEnabled
            if button.isHidden != removed { button.isHidden = removed }
        }
        let inset = beside ? 0 : Spacing.s
        stackLeading.constant = inset
        stackTrailing.constant = -inset
        updateBesideWidth()
        besideWidth.isActive = beside
    }

    private func updateBesideWidth() {
        let shown = buttons.values.count { !$0.isHidden }
        let width = ChromeGeometry.barHeight * CGFloat(max(1, shown))
        if besideWidth.constant != width { besideWidth.constant = width }
    }

    /// What VoiceOver reads as a button's value (the tabs slot: how many tabs are open).
    func setAccessibilityValue(_ value: String?, for kind: PageButton) {
        button(kind).accessibilityValue = value
    }

    /// The glass tint: Paper, or Night while a private tab is on screen, drawn dark
    /// so the glyphs stay light on it (as the pill).
    func setPrivate(_ isPrivate: Bool) {
        self.isPrivate = isPrivate
        applyLook()
    }

    /// The glass and the glyphs for the mode (private or not) and the look (bare or on glass).
    private func applyLook() {
        let isPrivate = isPrivate
        var effect: UIGlassEffect?
        if !isBare {
            effect = UIGlassEffect(style: .regular)
            effect?.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        }
        glass.effect = effect
        trailingGlass.effect = effect
        scrim.isPrivate = isPrivate
        for case let button as BarButton in buttons.values { button.isPrivate = isPrivate }
        overrideUserInterfaceStyle = isPrivate ? .dark : .unspecified
        // Glass picks its content's style from what is behind it unless told (AddressPill).
        glass.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        trailingGlass.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        for button in buttons.values {
            if isPrivate {
                // Over a white page the glass still drew the glyphs dark on Night.
                button.configurationUpdateHandler = { button in
                    button.configuration?.baseForegroundColor = button.isEnabled ? .white : UIColor(white: 1, alpha: 0.45)
                }
            } else if isBare {
                // Bare, on the band: ink, and the system's disabled weight of it when dimmed.
                button.configurationUpdateHandler = { button in
                    button.configuration?.baseForegroundColor = button.isEnabled ? Palette.ink : Palette.inkDisabled
                }
            } else {
                button.configurationUpdateHandler = nil
                button.configuration?.baseForegroundColor = nil
            }
            button.setNeedsUpdateConfiguration()
        }
    }

    /// The soft ground under the capsules: off on the top band, whose glass already keeps the
    /// symbols legible, so the capsules there show the glass's own refraction (design review).
    func setScrimShown(_ shown: Bool) {
        if scrim.isHidden == shown { scrim.isHidden = !shown }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateScrim()
    }

    /// The glow follows the glass shapes that show: one capsule, the round slot beside the pill,
    /// or the split shape's two. None under bare buttons.
    private func updateScrim() {
        let shown = isBare ? [] : [glass, trailingGlass].filter { $0.superview === self && !$0.isHidden }
        // Only under the glass: the page shows in the gaps, so the capsules float apart.
        scrim.shapes = shown.map(\.frame)
    }
}

/// A bar button whose long-press menu (Tabs, New Tab, Back and Forward) lifts only the button's own
/// round slot of glass, on the ground the bar's glass shows (Paper, or Night in a private tab).
/// Left to UIKit, the lift took a blurred rectangle with the soft glow under the glass
/// (`ChromeScrim`) in it.
final class BarButton: UIButton {
    /// The private tint's ground in place of Paper (`ButtonBar.setPrivate`).
    var isPrivate = false

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        slotPreview() ?? super.contextMenuInteraction(interaction, previewForHighlightingMenuWithConfiguration: configuration)
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        slotPreview() ?? super.contextMenuInteraction(interaction, previewForDismissingMenuWithConfiguration: configuration)
    }

    /// The slot: a circle as tall as the bar, centered on the symbol, as the glass beside the pill
    /// draws one.
    private func slotPreview() -> UITargetedPreview? {
        guard window != nil, !bounds.isEmpty else { return nil }
        let side = min(bounds.width, bounds.height)
        let slot = UIBezierPath(ovalIn: CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side))
        let parameters = UIPreviewParameters()
        parameters.visiblePath = slot
        parameters.shadowPath = slot
        let ground = isPrivate ? Palette.privateBackground : Palette.background
        parameters.backgroundColor = ground.resolvedColor(with: traitCollection)
        return UITargetedPreview(view: self, parameters: parameters)
    }
}
#endif

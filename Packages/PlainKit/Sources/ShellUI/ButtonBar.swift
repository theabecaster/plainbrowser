#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The page's buttons: Back, Forward, Tabs (the gallery; a long press for the tab menu), New Tab (a
/// long press for a tab of the other kind) and More (the page menu, which holds Share).
///
/// Where the system has a vertical bar (the iPhone Duo's outer screen), they are the navigation
/// controller's toolbar items with `.verticalPreferred`, so the system places them in its side
/// column (docs/plan.md, section 6). Elsewhere they are this glass bar: two capsules at the ends of
/// the pill's row (a phone's bottom row without New Tab, the top bar with it), which collapse
/// with the pill as the page scrolls. A system toolbar would change the page's safe
/// area as it hides, which relayouts the page; this bar moves by transform only.
enum PageButton: CaseIterable {
    case back, forward, messages, tabs, newTab, more

    var symbol: String {
        switch self {
        case .back: "chevron.backward"
        case .forward: "chevron.forward"
        case .messages: Glyph.messages.rawValue
        case .tabs: "square.on.square"
        case .newTab: "plus"
        case .more: "ellipsis"
        }
    }

    var title: String {
        switch self {
        case .back: String(localized: "Back")
        case .forward: String(localized: "Forward")
        case .messages: String(localized: "Messages")
        case .tabs: String(localized: "Tabs")
        case .newTab: String(localized: "New Tab")
        case .more: String(localized: "More")
        }
    }

    var identifier: String {
        switch self {
        case .back: "back"
        case .forward: "forward"
        case .messages: "bar.messages"
        case .tabs: "tabs"
        case .newTab: "newTab"
        case .more: "more"
        }
    }
}

/// The glass button bar beside the pill on iPhones without a vertical bar.
final class ButtonBar: UIView {
    private let glass = Glass.makeView(shape: .capsule)
    /// The soft paper glow under the glass shapes, so the symbols read over any page.
    private let scrim = ChromeScrim(
        feather: FixedChoices.chromeGlowFeather, inset: FixedChoices.chromeGlowInset, opacity: FixedChoices.chromeGlowOpacity
    )
    private(set) var stack = UIStackView()
    private(set) var buttons: [PageButton: UIButton] = [:]
    /// Beside the pill on the start screen: only the buttons that show, each a round glass slot.
    private(set) var isBesidePill = false
    /// The phone bar: a dimmed glyph on the private (Coal) glass is drawn in
    /// `Palette.privateGlyphDimmed`, whatever UIKit would dim it to. There a dimmed Back sits
    /// alone in its capsule and must still read as a chevron. Off in the top bar, as it was.
    var keepsDimmedGlyphReadable = false {
        didSet {
            guard keepsDimmedGlyphReadable != oldValue else { return }
            for button in buttons.values { button.setNeedsUpdateConfiguration() }
        }
    }
    private var stackLeading: NSLayoutConstraint!
    private var stackTrailing: NSLayoutConstraint!
    /// The bar's width while beside the pill: one `ChromeGeometry.barHeight` per button.
    private(set) var besideWidth: NSLayoutConstraint!

    /// The split shape, the top bar's (a wide screen) and the phone bar's one bottom row: Back and
    /// Forward in a group at the row's leading end, Tabs, New Tab and More in one at its trailing
    /// end, the pill between them, where Safari has them. Each group holds only what shows. In the
    /// top bar Back and Forward are always there (`ControlRules.back`, `.forward`), so its leading
    /// group never changes; in the phone bar it grows away from Back (Forward comes in to its
    /// right), so Back never moves. The trailing group grows away from More (Tabs and New Tab come
    /// in to its left), so More never moves and the start screen has no empty glass beside it
    /// (clarity audit: "the inner start screen shows an empty trailing capsule"). The pill keeps
    /// its place either way.
    private(set) var isSplit = false
    /// The top bar's look (owner, 2026-11-29: "I'd like the buttons around the search bar to not
    /// have that bubble-like background; the bare button glyphs are better"): no glass behind the
    /// two groups, only the glyphs in ink on the band's glass, each in its 44 pt slot with the
    /// pointer's highlight and the button's own press dimming. The pill keeps its glass.
    private(set) var isBare = false
    private var isPrivate = false
    private let trailingGlass = Glass.makeView(shape: .capsule)
    private let trailingStack = UIStackView()
    private var glassTrailing: NSLayoutConstraint!
    private var splitConstraints: [NSLayoutConstraint] = []
    private var leadingWidth: NSLayoutConstraint?
    private var trailingWidth: NSLayoutConstraint?
    /// Where the status items keep to a corner of the row (the Duo's inner screen), Messages and Tabs
    /// stand as a pair of their own against the pill, on its side away from that corner, so the row
    /// reads as even pairs around a pill in the middle of the screen: Back and Forward, Messages and
    /// Tabs, the pill, New Tab and More, the clock (docs/research/duo-bar-composition.md). Nil: they
    /// are in the trailing group, as on iPad.
    private(set) var pairSide: PairSide?
    enum PairSide: Equatable {
        case leading, trailing
    }
    /// The pair's buttons; whoever places the bar ties its inner end to the pill. A plain view, not a
    /// stack: both buttons always have their slot, and a stack view that takes in a hidden button as
    /// the fold opens can keep laying it out as hidden after it shows (Messages took the whole pair
    /// and Tabs stood over the pill, 2026-12-23).
    let pairGroup = UIView()
    static let pairKinds: [PageButton] = [.messages, .tabs]
    /// The pair's buttons in their slots, one at each end of the pair.
    private var pairSlots: [NSLayoutConstraint] = []
    /// The buttons in the trailing capsule of the split shape.
    /// Messages leads them, by the pill (owner, 2026-12-07: a Messages button in Plain's own bar on
    /// every screen).
    static let trailingKinds: [PageButton] = [.messages, .tabs, .newTab, .more]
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
            // Two bubbles are wider than the other glyphs: a size smaller, so the row reads even.
            configuration.preferredSymbolConfigurationForImage = kind == .messages
                ? BarButton.messagesSymbolConfiguration
                : UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)
            let button = BarButton(configuration: configuration)
            button.accessibilityLabel = kind.title
            button.accessibilityIdentifier = kind.identifier
            button.isEnabled = false
            if kind == .messages {
                button.turnsOn = true
                button.configurationUpdateHandler = { button in ButtonBar.applyGlassButtonLook(button) }
            }
            // The glyphs keep their size at every text size: a long press shows them large, each
            // with its own viewer while it has no menu (`BarButton.menu`).
            LargeContent.show(button, title: kind.title, image: UIImage(systemName: kind.symbol))
            Pointer.highlight(button)
            buttons[kind] = button
            stack.addArrangedSubview(button)
        }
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

        pairGroup.translatesAutoresizingMaskIntoConstraints = false
        // A little air inside the pair, so the gap before it reads as one of the row's gaps and not
        // as a missing button. Where the pill needs the room (upright beside the side pane) it goes:
        // the pill's own width comes first.
        let slots = Self.slot * CGFloat(Self.pairKinds.count)
        let airy = pairGroup.widthAnchor.constraint(equalToConstant: slots + CGFloat(FixedChoices.topBarPairGap))
        airy.priority = .defaultHigh - 5
        NSLayoutConstraint.activate([airy, pairGroup.widthAnchor.constraint(greaterThanOrEqualToConstant: slots)])
    }

    /// Takes Messages and Tabs out of the trailing group into the pair by the pill, or puts them
    /// back. Only in the split shape with Tabs in its usual place (no sidebar toggle).
    func setPair(_ side: PairSide?) {
        let side = isSplit && sidebarToggle == nil ? side : nil
        guard side != pairSide else { return }
        let had = pairSide != nil
        pairSide = side
        if side != nil, !had {
            addSubview(pairGroup)
            NSLayoutConstraint.activate([
                pairGroup.topAnchor.constraint(equalTo: topAnchor),
                pairGroup.bottomAnchor.constraint(equalTo: bottomAnchor),
                // Never over the groups at the row's ends.
                pairGroup.leadingAnchor.constraint(greaterThanOrEqualTo: stack.trailingAnchor),
                pairGroup.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor),
            ])
            for kind in Self.pairKinds {
                trailingStack.removeArrangedSubview(button(kind))
                pairGroup.addSubview(button(kind))
            }
            placePairButtons()
        } else if side == nil {
            NSLayoutConstraint.deactivate(pairSlots)
            pairSlots = []
            for (index, kind) in Self.pairKinds.enumerated() {
                trailingStack.insertArrangedSubview(button(kind), at: index)
            }
            pairGroup.removeFromSuperview()
        }
        updateCapsules()
    }

    /// Messages at the pair's leading end, Tabs at its trailing end. They start there too: inside an
    /// animation they would otherwise come from the frames they had in the group they left.
    private func placePairButtons() {
        let (messages, tabs) = (button(.messages), button(.tabs))
        pairSlots = [
            messages.leadingAnchor.constraint(equalTo: pairGroup.leadingAnchor),
            tabs.trailingAnchor.constraint(equalTo: pairGroup.trailingAnchor),
        ] + [messages, tabs].flatMap {
            [
                $0.widthAnchor.constraint(equalToConstant: Self.slot),
                $0.topAnchor.constraint(equalTo: pairGroup.topAnchor),
                $0.bottomAnchor.constraint(equalTo: pairGroup.bottomAnchor),
            ]
        }
        NSLayoutConstraint.activate(pairSlots)
        let far = Self.slot + CGFloat(FixedChoices.topBarPairGap)
        let leftToRight = effectiveUserInterfaceLayoutDirection == .leftToRight
        UIView.performWithoutAnimation {
            messages.frame = CGRect(x: leftToRight ? 0 : far, y: 0, width: Self.slot, height: Self.slot)
            tabs.frame = CGRect(x: leftToRight ? far : 0, y: 0, width: Self.slot, height: Self.slot)
        }
    }

    /// Between the bar under the pill (or beside it) and the top bar's two capsules. The buttons
    /// move between the capsules and keep their actions and menus. The caller owns the constraints
    /// that place the bar: in the split shape it spans the row, and the pill sits between the
    /// capsules. Call inside the layout's animation.
    func setSplit(_ split: Bool) {
        guard split != isSplit else { return }
        if split { setBesidePill(false) } else { setPair(nil) }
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
                let removed = isBesidePill && !button.isUserInteractionEnabled
                if button.isHidden != removed { button.isHidden = removed }
            }
            for kind in Self.trailingKinds {
                let button = button(kind)
                trailingStack.removeArrangedSubview(button)
                stack.addArrangedSubview(button)
                let removed = isBesidePill && !button.isUserInteractionEnabled
                if button.isHidden != removed { button.isHidden = removed }
            }
            trailingGlass.removeFromSuperview()
            glassTrailing.isActive = true
            stackLeading.constant = Spacing.s
            stackTrailing.constant = -Spacing.s
        }
        placeTabsSlot()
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
        if pairSide != nil {
            // Every button keeps its slot, shown or not: nothing beside the pill moves as a tab
            // opens or closes or a button comes and goes.
            for button in buttons.values where button.isHidden { button.isHidden = false }
            let leading = Self.slot * CGFloat(stack.arrangedSubviews.count)
            if leadingWidth?.constant != leading { leadingWidth?.constant = leading }
            let trailing = Self.slot * CGFloat(trailingStack.arrangedSubviews.count)
            if trailingWidth?.constant != trailing { trailingWidth?.constant = trailing }
            if glass.isHidden { glass.isHidden = false }
            if trailingGlass.isHidden { trailingGlass.isHidden = false }
            setNeedsLayout()
            return
        }
        let leadingShown = stack.arrangedSubviews.filter { $0.isUserInteractionEnabled }
        if isSplit {
            // Back and Forward: only what shows, packed from Back.
            for view in stack.arrangedSubviews {
                let hidden = !view.isUserInteractionEnabled
                if view.isHidden != hidden { view.isHidden = hidden }
            }
            let width = Self.slot * CGFloat(max(1, leadingShown.count))
            if leadingWidth?.constant != width { leadingWidth?.constant = width }
            // Tabs, New Tab and More: only what shows, packed toward More.
            var trailingShown = 0
            for view in trailingStack.arrangedSubviews {
                let hidden = !view.isUserInteractionEnabled
                if !hidden { trailingShown += 1 }
                if view.isHidden != hidden { view.isHidden = hidden }
            }
            let trailing = Self.slot * CGFloat(max(1, trailingShown))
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
            || (pairSide != nil && pairGroup.frame.contains(point))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func button(_ kind: PageButton) -> UIButton { buttons[kind]! }

    /// One of the bar's buttons shows its menu, or the menu is still shrinking away.
    var showsMenu: Bool { buttons.values.contains { ($0 as? MenuReportingButton)?.showsMenu == true } }

    /// The tabs slot as the sidebar's toggle (the skinny bar beside the sidebar, Tab Layout Left
    /// or Right; owner, 2026-12-01): its glyph is the sidebar's, and in the split shape it sits at
    /// the row's end on the sidebar's side, before Back for Left, after the pill for Right. Nil:
    /// the Tabs button in its usual place. `sidebar.leading` and `sidebar.trailing` mirror in
    /// right-to-left, as Left and Right do.
    private(set) var sidebarToggle: SidebarToggleSide?

    enum SidebarToggleSide: Equatable {
        case leading, trailing
    }

    /// Sets the tabs slot's face: Tabs, or the sidebar's toggle on `side`, named for what a tap
    /// does ("Show Sidebar" while it is hidden). Call inside the layout's animation.
    func setSidebarToggle(_ side: SidebarToggleSide?, sidebarShown: Bool) {
        let button = button(.tabs)
        let symbol = switch side {
        case .leading: "sidebar.leading"
        case .trailing: "sidebar.trailing"
        case nil: PageButton.tabs.symbol
        }
        if button.configuration?.image != UIImage(systemName: symbol) {
            button.configuration?.image = UIImage(systemName: symbol)
        }
        let label = side == nil ? PageButton.tabs.title
            : sidebarShown ? String(localized: "Hide Sidebar") : String(localized: "Show Sidebar")
        if button.accessibilityLabel != label { button.accessibilityLabel = label }
        LargeContent.set(button, title: label, image: UIImage(systemName: symbol))
        guard side != sidebarToggle else { return }
        if side != nil { setPair(nil) }
        sidebarToggle = side
        placeTabsSlot()
    }

    /// The tabs slot in the stack its face puts it in: the leading group's first for a leading
    /// toggle in the split shape, else its own place among the trailing kinds.
    private func placeTabsSlot() {
        let tabs = button(.tabs)
        if isSplit, sidebarToggle == .leading {
            guard stack.arrangedSubviews.first !== tabs else { return }
            trailingStack.removeArrangedSubview(tabs)
            stack.insertArrangedSubview(tabs, at: 0)
        } else if isSplit {
            guard tabs.superview !== trailingStack else { return }
            stack.removeArrangedSubview(tabs)
            // After Messages, before New Tab and More (`trailingKinds`).
            let after = trailingStack.arrangedSubviews.firstIndex(of: button(.messages)).map { $0 + 1 } ?? 0
            trailingStack.insertArrangedSubview(tabs, at: after)
        } else {
            // One stack: the kinds in their order (Back, Forward, Messages, Tabs, ...).
            let place = PageButton.allCases.firstIndex(of: .tabs) ?? 2
            guard let index = stack.arrangedSubviews.firstIndex(of: tabs), index != place else { return }
            stack.removeArrangedSubview(tabs)
            stack.insertArrangedSubview(tabs, at: min(place, stack.arrangedSubviews.count))
        }
        updateCapsules()
    }

    /// The buttons of each group of the split shape that show, in their order on screen (the
    /// whole bar in the leading one outside the split shape), for VoiceOver's reading order.
    var shownLeadingButtons: [UIView] {
        shown(stack) + (pairSide == .leading ? shownPair : [])
    }
    var shownTrailingButtons: [UIView] {
        guard isSplit else { return [] }
        return (pairSide == .trailing ? shownPair : []) + shown(trailingStack)
    }
    private var shownPair: [UIView] {
        Self.pairKinds.map { button($0) }.filter(\.isUserInteractionEnabled)
    }
    /// Beside the pair a hidden button keeps its slot, so it is the button that says it shows.
    private func shown(_ group: UIStackView) -> [UIView] {
        group.arrangedSubviews.filter { !$0.isHidden && (pairSide == nil || $0.isUserInteractionEnabled) }
    }

    /// The room each group of the split shape takes at most, for the pill's clearance: one slot
    /// per button that can show there (Back and Forward always; the toggle on its side; Tabs, New
    /// Tab and More beside the pill except on the skinny bar).
    func splitReserves(skinny: Bool) -> (leading: CGFloat, trailing: CGFloat) {
        guard skinny else {
            let pair = pairSide == .leading ? Self.slot * CGFloat(Self.pairKinds.count) : 0
            return (Self.splitLeadingWidth + pair, Self.splitTrailingWidth - pair)
        }
        let toggleLeading = sidebarToggle == .leading
        // Messages by the pill on the trailing side, wherever the app has it.
        let messages: CGFloat = button(.messages).isUserInteractionEnabled ? 1 : 0
        return (Self.slot * (toggleLeading ? 3 : 2), Self.slot * ((toggleLeading ? 0 : 1) + messages))
    }

    /// Fades `view` to `alpha` on `Motion.quickSpring` as a layer animation, from what shows now.
    static func fade(_ view: UIView, to alpha: CGFloat) {
        let layer = view.layer
        let from = layer.presentation()?.opacity ?? layer.opacity
        UIView.performWithoutAnimation { view.alpha = alpha }
        guard !Motion.prefersCrossfade else { return layer.removeAnimation(forKey: fadeKey) }
        let spring = CASpringAnimation(perceptualDuration: Motion.quickSpring.duration, bounce: Motion.quickSpring.bounce)
        spring.keyPath = "opacity"
        spring.fromValue = from
        spring.toValue = Float(alpha)
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: fadeKey)
    }

    static let fadeKey = "plain.barFade"

    /// The view or any view above it is hidden: nothing on it is drawn or animated.
    static func isHiddenInHierarchy(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let v = current {
            if v.isHidden { return true }
            current = v.superview
        }
        return false
    }

    /// Shows, dims or hides a button (docs/state-rules.md, principle 5). A hidden button leaves
    /// the accessibility tree and gives up its slot: each capsule holds what shows, growing away
    /// from its anchored button (Back, More), which never moves. `animatesAlpha` off inside the
    /// caller's own animation, which then carries the fade.
    func setVisibility(_ visibility: ControlVisibility, for kind: PageButton, animatesAlpha: Bool = true) {
        let button = button(kind)
        button.isEnabled = visibility.isEnabled
        let alpha: CGFloat = visibility.isVisible ? 1 : 0
        button.isUserInteractionEnabled = visibility.isVisible
        button.accessibilityElementsHidden = !visibility.isVisible
        button.isAccessibilityElement = visibility.isVisible
        // Beside the pill and in the split shape a hidden button gives up its slot: the bar is
        // only what it shows.
        let removed = (isBesidePill || (isSplit && pairSide == nil)) && !visibility.isVisible
        // A button coming back inside an animation starts in the slot it lands in, never from the
        // frame it had when it was last laid out (owner, 2026-12-02: Back and Forward "swapped for
        // a second and misaligned" as Forward joined on the unfold). Placed in the next layout
        // pass (`placeArrivals`), once every button's visibility for this change is set: Back and
        // Forward arriving together (an unfold from the start screen) land in order.
        if button.isHidden, !removed {
            arrivals.append(button)
            setNeedsLayout()
        }
        if button.isHidden != removed { button.isHidden = removed }
        if isBesidePill { updateBesideWidth() }
        if isSplit { updateCapsules() }
        // A button that gives up its slot is hidden, and so is a bar whose row is hidden: Core
        // Animation never runs, and so never ends, an animation on a hidden layer, and UIKit's
        // animation state stayed open until the button came back. XCUITest then waited 60 s
        // before every step (iPad, the launch search beside the side pane, -PlainIdleProbe
        // 2026-12-16). Hidden or off screen, the alpha is set at once, outside any caller's
        // animation too, and a fade still running ends.
        if window == nil || Self.isHiddenInHierarchy(button) {
            button.layer.removeAnimation(forKey: Self.fadeKey)
            if button.alpha != alpha { UIView.performWithoutAnimation { button.alpha = alpha } }
            return
        }
        guard button.alpha != alpha else { return }
        if UIView.inheritedAnimationDuration > 0 || !animatesAlpha {
            // The caller's animation carries the fade; a fade of ours still running gives way.
            button.layer.removeAnimation(forKey: Self.fadeKey)
            button.alpha = alpha
        } else {
            // A plain Core Animation spring on the layer, outside UIKit's animation blocks: as a
            // SwiftUI animation UIKit stepped it and kept its state open when a tab change cut it
            // (ci-green-2), and as a UIView spring its state still stayed open on the iPad with
            // the launch search beside the side pane, holding XCUITest 60 s before each step
            // (-PlainIdleProbe, 2026-12-16). A layer animation keeps no UIKit state, so nothing
            // waits on it; the next change starts from what is on screen.
            Self.fade(button, to: alpha)
        }
    }

    /// Before a hidden button joins the leading capsule inside an animation: it starts in the slot
    /// it will take, beside the last button showing, clear, so it fades in where it lands while
    /// the capsule grows over it (never sliding in from a stale frame).
    func prepareArrival(of kind: PageButton) {
        let button = button(kind)
        guard isSplit, button.superview === stack, button.isHidden else { return }
        UIView.performWithoutAnimation { button.alpha = 0 }
        placeInLandingSlot(button)
    }

    /// Buttons that came back since the last layout pass (`setVisibility`).
    private var arrivals: [UIView] = []

    /// Puts each button that came back in its landing slot, in its stack's order, so one arriving
    /// before another (Back before Forward) is already in place when the later one is measured
    /// from it. Runs at the top of the bar's layout pass, before its stacks lay out (and inside
    /// the same animation, which then moves them from there).
    private func placeArrivals() {
        guard !arrivals.isEmpty else { return }
        let arrived = arrivals
        arrivals = []
        for group in [stack, trailingStack] {
            for view in group.arrangedSubviews where !view.isHidden && arrived.contains(where: { $0 === view }) {
                placeInLandingSlot(view)
            }
        }
    }

    /// A hidden button about to show, put where its stack will lay it out: beside the nearest
    /// button before it that shows, on that button's line (or at the stack's leading end), one
    /// slot wide. A hidden arranged view keeps whatever frame it last had (zero if it never
    /// showed, at the stack's top-leading corner), and inside an animation the stack would move
    /// it from there: Forward grew out of Back's corner, over it and off its line, as the top bar
    /// came in on the unfold. Without an animation the layout pass places it anyway.
    private func placeInLandingSlot(_ button: UIView) {
        guard let stack = button.superview as? UIStackView,
              let index = stack.arrangedSubviews.firstIndex(of: button) else { return }
        let leftToRight = effectiveUserInterfaceLayoutDirection == .leftToRight
        let before = stack.arrangedSubviews[..<index].last { !$0.isHidden && $0.bounds.width > 0 }
        let width = before?.frame.width ?? Self.slot
        let height = before?.frame.height ?? max(stack.bounds.height, Self.slot)
        let x: CGFloat
        if let before {
            x = leftToRight ? before.frame.maxX : before.frame.minX - width
        } else {
            x = leftToRight ? 0 : stack.bounds.width - width
        }
        let frame = CGRect(x: x, y: before?.frame.minY ?? 0, width: width, height: height)
        UIView.performWithoutAnimation {
            button.frame = frame
            button.layoutIfNeeded()
        }
    }

    /// Between the split shape (a page) and the round glass button beside the pill (the start
    /// screen, `ControlRules.barBesidePill`). The caller owns the constraints that place the bar;
    /// this sets its own width and packs the buttons that show. Call inside the layout's animation.
    func setBesidePill(_ beside: Bool) {
        guard beside != isBesidePill, !(beside && isSplit) else { return }
        isBesidePill = beside
        for button in buttons.values {
            let removed = beside && !button.isUserInteractionEnabled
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

    /// The Messages button's face: bubbles, in the accent's circle while Messages is on screen
    /// (`ControlRules.messagesButtonSelected`, `OnCircle`); its red dot while something is unread, and
    /// VoiceOver's value ("3 unread").
    func setMessages(selected: Bool, unread: MessagesUnread) {
        guard let button = buttons[.messages] as? BarButton else { return }
        button.applyMessagesFace(selected: selected, unread: unread)
    }

    /// The glass tint: Paper, or Coal while a private tab is on screen, drawn dark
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
        for glass in [glass, trailingGlass] { Glass.setPrivateEdge(isPrivate && !isBare, on: glass) }
        scrim.isPrivate = isPrivate
        for case let button as BarButton in buttons.values { button.isPrivate = isPrivate }
        setPrivateLook(isPrivate)
        // Glass picks its content's style from what is behind it unless told (AddressPill).
        glass.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        trailingGlass.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        for button in buttons.values {
            if isPrivate {
                // Over a white page the glass still drew the glyphs dark on Coal.
                button.configurationUpdateHandler = { [weak self] button in
                    guard self?.keepsDimmedGlyphReadable == true else {
                        button.configuration?.baseForegroundColor = button.isEnabled ? Palette.privateGlyph : UIColor(white: 1, alpha: 0.45)
                        button.configuration?.imageColorTransformer = nil
                        return
                    }
                    let color: UIColor = button.isEnabled ? Palette.privateGlyph : Palette.privateGlyphDimmed
                    button.configuration?.baseForegroundColor = color
                    // A disabled button dims its color again on its own: on Coal that left a
                    // lone Back as an empty capsule. The transformer has the last word.
                    button.configuration?.imageColorTransformer = UIConfigurationColorTransformer { _ in color }
                }
            } else if isBare {
                // Bare, on the band: ink, and the system's disabled weight of it when dimmed.
                button.configurationUpdateHandler = { button in
                    button.configuration?.baseForegroundColor = button.isEnabled ? Palette.ink : Palette.inkDisabled
                    button.configuration?.imageColorTransformer = nil
                }
            } else {
                button.configurationUpdateHandler = { button in ButtonBar.applyGlassButtonLook(button) }
            }
            button.setNeedsUpdateConfiguration()
        }
    }

    /// The glass's own tint.
    private static func applyGlassButtonLook(_ button: UIButton) {
        guard var configuration = button.configuration else { return }
        configuration.baseForegroundColor = nil
        configuration.imageColorTransformer = nil
        button.configuration = configuration
    }

    /// The soft ground under the capsules: off on the top band, whose glass already keeps the
    /// symbols legible, so the capsules there show the glass's own refraction (design review).
    func setScrimShown(_ shown: Bool) {
        if scrim.isHidden == shown { scrim.isHidden = !shown }
    }

    override func layoutSubviews() {
        placeArrivals()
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

extension BarButton {
    /// Messages in the Duo's vertical bar: the same button as in Plain's own bars, as its item's
    /// custom view. The system draws the capsule around it; the glyph takes the bar's ink, and grows
    /// with the text as its neighbours there do. The view has the size of the system's own buttons,
    /// so the capsule and every place in it stay as they were; the disc and the target reach past it.
    static func forVerticalBar() -> BarButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(glyph: .messages)
        configuration.preferredSymbolConfigurationForImage = messagesSymbolConfiguration
        configuration.contentInsets = .zero
        configuration.baseForegroundColor = .label
        let button = BarButton(configuration: configuration)
        button.turnsOn = true
        button.accessibilityLabel = PageButton.messages.title
        button.accessibilityIdentifier = PageButton.messages.identifier
        LargeContent.show(button, title: PageButton.messages.title, image: configuration.image)
        Pointer.highlight(button, .circle)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(equalToConstant: systemButtonSide).isActive = true
        button.heightAnchor.constraint(equalToConstant: systemButtonSide).isActive = true
        button.isInSystemBar = true
        button.applyTextSize()
        button.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (button: BarButton, _) in button.applyTextSize() }
        return button
    }

    /// A button's side in the system's vertical bar (iOS 27.2: 38 pt in a slot of 48; a larger view
    /// makes its slot, and the capsule, as much longer).
    private static let systemButtonSide: CGFloat = 38

    /// The system's bar draws its symbols by the text size, up to Extra Extra Large and no further.
    private func applyTextSize() {
        let size = UIFontMetrics(forTextStyle: .body).scaledValue(for: 17, compatibleWith: traitCollection)
        glyphSize = min(max(size.rounded(), 17), 21)
    }
}

/// A bar button whose long-press menu (Tabs, New Tab, Back and Forward) lifts only the button's own
/// round slot of glass, on the ground the bar's glass shows (Paper, or Coal in a private tab).
/// Left to UIKit, the lift took a blurred rectangle with the soft glow under the glass
/// (`ChromeScrim`) in it.
final class BarButton: MenuReportingButton {
    /// The private tint's ground in place of Paper (`ButtonBar.setPrivate`).
    var isPrivate = false { didSet { onCircle?.onColor = onColor } }
    /// Messages' unread dot (`ButtonBar.setMessages`), made the first time it shows.
    private var dot: UnreadDot?
    /// Messages: a tap turns it on or off.
    var turnsOn = false
    /// In the system's vertical bar (`forVerticalBar`).
    fileprivate var isInSystemBar = false
    /// Called as the button comes into a window: the system makes its vertical bar anew after a fold.
    var onJoiningWindow: (() -> Void)?
    /// Messages' symbol size.
    fileprivate var glyphSize: CGFloat = 17 {
        didSet {
            guard glyphSize != oldValue else { return }
            configuration?.preferredSymbolConfigurationForImage = Self.messagesSymbol(glyphSize)
            sizeCircle()
            setNeedsLayout()
        }
    }
    /// Messages on screen: the circle, made at the first press or turn. The button's own image
    /// stays the outline in every state; the circle covers it where it has come.
    private(set) var onCircle: OnCircle?
    private var onColor: UIColor { isPrivate ? Palette.privateAccent : Palette.accentOnGlass }

    /// The button's bounds, a whole target at the least where the system's bar gives it less.
    private var target: CGRect {
        guard isInSystemBar else { return bounds }
        return bounds.insetBy(dx: min(0, (bounds.width - Metrics.tapTarget) / 2), dy: min(0, (bounds.height - Metrics.tapTarget) / 2))
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) || target.contains(point)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { onJoiningWindow?() }
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        if turnsOn { makeCircle()?.pressed(touch) }
        return super.beginTracking(touch, with: event)
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        onCircle?.pressEnded()
        super.endTracking(touch, with: event)
    }

    override func cancelTracking(with event: UIEvent?) {
        onCircle?.pressCancelled()
        super.cancelTracking(with: event)
    }

    override func accessibilityActivate() -> Bool {
        if turnsOn, UIAccessibility.isVoiceOverRunning { makeCircle()?.pressed(at: nil, isFelt: true) }
        return super.accessibilityActivate()
    }

    private func setOn(_ on: Bool) {
        guard on != (onCircle?.isOn ?? false) else { return }
        makeCircle()?.setOn(on, animated: alpha > 0)
    }

    private func makeCircle() -> OnCircle? {
        if let onCircle { return onCircle }
        guard let imageView else { return nil }
        let circle = OnCircle(outline: imageView)
        circle.setImages(off: UIImage(glyph: .messages), on: UIImage(glyph: .messagesShown))
        circle.onColor = onColor
        onCircle = circle
        sizeCircle()
        UIView.performWithoutAnimation {
            addSubview(circle)
            if let dot { bringSubviewToFront(dot) }
            setNeedsLayout()
            layoutIfNeeded()
        }
        return circle
    }

    private func sizeCircle() {
        guard let onCircle else { return }
        let symbol = Self.messagesSymbol(glyphSize)
        onCircle.symbolConfiguration = symbol
        onCircle.glyphOffset = Self.offset(of: UIImage(glyph: .messagesShown), onto: UIImage(glyph: .messages), symbol)
        // Two bubbles are wide: on, they come down to about the width of Tabs beside them, a little
        // further where the text size makes them larger than the disc has room for.
        onCircle.onScale = 0.8 - 0.02 * (glyphSize - 17)
    }

    /// How far down the filled glyph moves so its baseline is the outline's: the two images are
    /// centered, and the filled one is taller.
    private static func offset(of filled: UIImage?, onto outline: UIImage?, _ symbol: UIImage.SymbolConfiguration) -> CGFloat {
        func baseline(_ image: UIImage?) -> CGFloat? {
            guard let image = image?.applyingSymbolConfiguration(symbol),
                  let up = image.baselineOffsetFromBottom else { return nil }
            return image.size.height / 2 - up
        }
        guard let filled = baseline(filled), let outline = baseline(outline) else { return 0 }
        return outline - filled
    }

    /// A button whose hold opens a menu (Back with history, Forward, Tabs, New Tab) has no
    /// large-content viewer, neither its own nor one on the bar: at the accessibility
    /// sizes any viewer interaction on it or above it held the menu back until about 1.5 s into the
    /// hold, even one that found no item there, so an ordinary hold never reached it. Without it
    /// the menu opens at a second, as at every size (fix-page-sheet-landscape, 2026-12-11). The
    /// menu's own words grow with the text size. Without a menu the button carries its own viewer.
    override var menu: UIMenu? {
        didSet { updateViewer() }
    }

    private func updateViewer() {
        let shows = menu == nil
        if showsLargeContentViewer != shows { showsLargeContentViewer = shows }
        let viewer = interactions.first { $0 is UILargeContentViewerInteraction }
        if shows, viewer == nil {
            addInteraction(UILargeContentViewerInteraction())
        } else if !shows, let viewer {
            removeInteraction(viewer)
        }
    }

    /// The Messages glyph's symbol configuration: two bubbles are wider than the other bar glyphs,
    /// so a step smaller keeps every row balanced. The scale is a button's own default, said here so
    /// the circle's glyph, drawn outside the button, is the same size.
    static let messagesSymbolConfiguration = messagesSymbol(17)
    private static func messagesSymbol(_ size: CGFloat) -> UIImage.SymbolConfiguration {
        UIImage.SymbolConfiguration(pointSize: size, weight: .medium, scale: .large)
    }

    /// Its disc is its whole target: a bar has no field's edge to keep clear of, and the wide glyph
    /// needs the room (owner, 2026-12-22: "the circle is also too small").
    static let messagesDisc = Metrics.tapTarget

    /// Draws Messages' face on this button: the outline bubbles, or the accent's circle with the
    /// filled ones while Messages is on screen; the unread red dot, the large-content image and
    /// VoiceOver's value ("3 unread").
    func applyMessagesFace(selected: Bool, unread: MessagesUnread) {
        LargeContent.set(self, title: PageButton.messages.title, image: UIImage(glyph: selected ? .messagesShown : .messages))
        setOn(selected)
        let traits: UIAccessibilityTraits = selected ? [.button, .selected] : .button
        if accessibilityTraits != traits { accessibilityTraits = traits }
        setDot(unread.showsDot && !selected)
        if accessibilityValue != unread.spoken { accessibilityValue = unread.spoken }
    }

    /// The red dot at the symbol's top trailing corner while Messages has something unread.
    func setDot(_ shown: Bool) {
        if shown, dot == nil {
            let made = UnreadDot(diameter: CGFloat(FixedChoices.messagesDotDiameter))
            addSubview(made)
            dot = made
            setNeedsLayout()
            layoutIfNeeded()
        }
        dot?.setShown(shown, animated: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let onCircle {
            if onCircle.frame != target { onCircle.frame = target }
            onCircle.discSide = min(Self.messagesDisc, target.width, target.height)
            onCircle.setNeedsLayout()
            onCircle.layoutIfNeeded()
        }
        if let dot, let image = imageView { UnreadDot.place(dot, on: image.frame, in: self) }
    }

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

/// The bar's row: the button bar and the pill in a plain view of their own inside the chrome's
/// glass container, so VoiceOver reads the row in its order, not by place. The glass container
/// exposes its content by place, and an `accessibilityElements` set on it or on its content view
/// is not followed; the pill sits a point higher than the buttons, so the address came before
/// Back. Here the split row (the phone bar, the top bar) reads Back, Forward, the address, Tabs,
/// New Tab, More (what shows of them); a bar under or beside the pill, the address first. Only
/// the buttons and the pill take touches; its empty area passes them to the page.
final class ChromeRowView: UIView {
    weak var buttonBar: ButtonBar?
    weak var pill: UIView?
    /// The bar slides under the finger with the side pane; while it moves (`isSliding`), only the
    /// control that started the slide takes touches until rest, and any other bar control's hit is
    /// swallowed here so it neither fires nor falls through to the page.
    ///
    /// Set by a bar control's action only for the duration of its synchronous call, then copied to
    /// `slideStarter` when an animated slide starts.
    weak var armedStarter: UIView?
    /// The bar control that started the current slide, or `nil` when the slide began elsewhere.
    weak var slideStarter: UIView?
    /// Whether the side pane's slide is currently running.
    var isSliding: () -> Bool = { false }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "chromeRow"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = hitAsDrawn(point, with: event)
        guard let hit, hit !== self else { return nil }
        if isSliding() {
            if let starter = slideStarter, hit.isDescendant(of: starter) { return hit }
            return self
        }
        return hit
    }

    /// While the search sheet opens or closes (`RenderedMotion`) the pill and the bar already stand
    /// where they end: a touch takes what is drawn under it, and what has faded takes none.
    private func hitAsDrawn(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard subviews.contains(where: { RenderedMotion.drawn($0.layer) != nil }) else { return super.hitTest(point, with: event) }
        guard isUserInteractionEnabled, !isHidden, self.point(inside: point, with: event) else { return nil }
        for view in subviews.reversed() {
            var place = view.convert(point, from: self)
            if let drawn = RenderedMotion.drawn(view.layer) {
                guard drawn.opacity > 0.01 else { continue }
                place = drawn.convert(point, from: layer.presentation() ?? layer)
            }
            if let hit = view.hitTest(place, with: event) { return hit }
        }
        return nil
    }

    override var accessibilityElements: [Any]? {
        get {
            var elements: [Any] = []
            // The pill as it is: its own flags say whether VoiceOver reaches it (a sinking pill
            // hides its elements, a collapsed one stays the address to tap).
            let pill = pill.flatMap { $0.superview === self ? $0 : nil }
            guard let bar = buttonBar, bar.superview === self, !bar.isHidden else { return pill.map { [$0] } ?? [] }
            // In the order on screen: the sidebar's toggle comes first on the skinny bar with Left.
            if bar.isSplit {
                elements = bar.shownLeadingButtons + (pill.map { [$0] } ?? []) + bar.shownTrailingButtons
            } else {
                elements = (pill.map { [$0] } ?? []) + bar.shownLeadingButtons
            }
            return elements
        }
        set { _ = newValue }
    }
}
#endif

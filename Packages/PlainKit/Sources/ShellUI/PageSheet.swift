#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// What the page sheet shows (docs/decisions.md, "Address focus and the page sheet"), built by
/// the shell from the same actions the page menu had, so every item keeps its rule, title and
/// identifier. Only what applies now is in it (state rules §4).
struct PageSheetModel {
    /// The address row: Back, Forward, the host (a tap edits the address), Copy Link, Reload.
    struct Address {
        var host: String
        var notSecure: Bool
        /// The window's profile, named once there are two or more ("Work"), so a sign-in never
        /// happens in the wrong one unnoticed.
        var profile: String? = nil
        var back: UIAction?
        var forward: UIAction?
        var copy: UIAction
        var reload: UIAction?
    }

    enum Row {
        /// One action, full width. `stays` keeps the sheet open (it answers in place).
        case action(UIAction, stays: Bool = false)
        /// A row that opens a menu (Site Settings).
        case menu(UIMenu)
        /// Small captioned buttons in one card (the page's chips, the window's, the places).
        case chips([UIMenuElement])
    }

    var address: Address?
    /// Actions that start as the sheet starts to go rather than after (their bar takes its
    /// place: Hide Distracting Items), by accessibility identifier.
    var handsOver: Set<String> = []
    /// Choices that keep their menu open and whose menu the sheet redraws from a new model after
    /// them (Zoom's steps: the percent is the answer), by accessibility identifier. Other choices
    /// that keep their menu open (Listen's) are redrawn by their owner.
    var redrawsInPlace: Set<String> = []
    /// Big captioned tiles for the most used page actions, at most four.
    var tiles: [UIAction] = []
    var rows: [Row] = []
}

/// The page sheet's space above, between and under its rows: the regular one, or closed up as far
/// as the rows need to show in a room too short for them. One rule for the popover and the bottom
/// sheet; the rows themselves never change.
struct PageSheetSpacing: Equatable {
    var top = Spacing.xl
    var gap = Spacing.m
    var bottom = Spacing.l

    static let regular = PageSheetSpacing()

    func height(rows: CGFloat, gaps: Int) -> CGFloat { top + rows + CGFloat(gaps) * gap + bottom }

    /// The popover's spacing for rows `rows` high in all, with `gaps` gaps between them, in `room`:
    /// the regular one wherever it fits, else closed up. Past the narrowest gap the rows scroll.
    static func popover(rows: CGFloat, gaps: Int, room: CGFloat) -> PageSheetSpacing {
        guard regular.height(rows: rows, gaps: gaps) > room + 0.5 else { return .regular }
        return closed(rows: rows, gaps: gaps, room: room, bottom: FixedChoices.pageSheetTightSpacing.bottom)
    }

    /// The bottom sheet's, `height` high down to its edge: closed up, the last row ends as far above
    /// the edge as the rows are from the sides (the home indicator lies nearer the edge). Where the
    /// last row would be cut even so, the sheet scrolls anyway and keeps the regular spacing (a
    /// phone on its side).
    static func sheet(rows: CGFloat, gaps: Int, height: CGFloat) -> PageSheetSpacing {
        guard regular.height(rows: rows, gaps: gaps) > height + 0.5 else { return .regular }
        let spacing = closed(rows: rows, gaps: gaps, room: height, bottom: Spacing.l)
        return spacing.height(rows: rows, gaps: gaps) > height ? .regular : spacing
    }

    /// The tight top (`FixedChoices.pageSheetTightSpacing`) and the widest gap that fits, the same
    /// between all rows, never under its minimum.
    private static func closed(rows: CGFloat, gaps: Int, room: CGFloat, bottom: CGFloat) -> PageSheetSpacing {
        let tight = FixedChoices.pageSheetTightSpacing
        let gap = floor((room - rows - tight.top - bottom) / CGFloat(max(1, gaps)))
        return PageSheetSpacing(top: tight.top, gap: min(regular.gap, max(tight.minimumRows, gap)), bottom: bottom)
    }
}

/// The page sheet: the page's address and what can be done with it, over the page (Arc's page
/// sheet, in Plain's paper). A bottom sheet sized to its content on narrow screens, a popover
/// under More on the Duo's inner screen.
final class PageSheetController: UIViewController {
    /// Builds the model again (after a zoom step, or when the page changes under it).
    private let build: () -> PageSheetModel
    /// The host was tapped: the field takes the page's address.
    var onEditAddress: () -> Void = {}
    /// The sheet is gone, by a choice or a swipe (the shell's sheet lifecycle: a waiting toast
    /// shows then).
    var onDismissed: () -> Void = {}
    /// The shell presents the popover without the system's fade and it grows out of its button
    /// instead (`PagePopoverMotion`). Off under Reduce Motion: the system's crossfade stays.
    var growsFromSource = false
    /// What the popover points from now: asked again when a window that turned compact and wide
    /// brings the popover back.
    var currentSource: () -> (any UIPopoverPresentationControllerSourceItem)? = { nil }
    /// The popover's window turned compact: UIKit shows it as the bottom sheet.
    private var isAdaptedToSheet = false
    /// The popover's growth is at rest (the shell's `pageSheet.show` interval ends).
    var onRest: () -> Void = {}
    private var hasGrown = false
    private var hasAppeared = false
    /// The bottom sheet's presentation (`fit`), and the room under the system's items it was last
    /// laid out with (`followSystemItems`).
    private weak var fittedSheet: UISheetPresentationController?
    private var systemRoom: CGFloat?
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private var stackTop: NSLayoutConstraint?
    private var stackBottom: NSLayoutConstraint?
    /// The space around the rows: closed up where the sheet has less height than the regular one
    /// needs. Set before the sheet's first frame.
    private var spacing = PageSheetSpacing.regular {
        didSet {
            guard spacing != oldValue else { return }
            stack.spacing = spacing.gap
            stackTop?.constant = spacing.top
            stackBottom?.constant = -spacing.bottom
        }
    }
    /// The popover size `fitPopover` last measured against: a layout at the same size measures
    /// nothing again.
    private var checkedSize: CGSize?
    private var copyToken = 0
    /// The buttons whose menu is on screen, by the menu's accessibility identifier: a choice
    /// that keeps its menu open (Zoom's steps) redraws that menu from a new model.
    private var menuButtons: [String: UIButton] = [:]
    /// The current model's hand-overs (`PageSheetModel.handsOver`).
    private var handsOver: Set<String> = []
    /// The current model's in-place redraws (`PageSheetModel.redrawsInPlace`).
    private var redrawsInPlace: Set<String> = []

    /// Closes the sheet and runs `action`: after the sheet has gone, or, for a hand-over (a mode
    /// whose own bar takes the sheet's place), as it starts to go, so the two pass in one motion.
    private func close(then action: UIAction) {
        if let id = action.accessibilityIdentifier, handsOver.contains(id) {
            dismiss(animated: true)
            action.performWithSender(nil, target: nil)
        } else {
            dismiss(animated: true) { action.performWithSender(nil, target: nil) }
        }
    }
    private weak var copyButton: UIButton?

    /// Opened over a private page: the sheet is Coal, drawn dark, as the page's chrome is.
    let isPrivate: Bool

    init(isPrivate: Bool = false, build: @escaping () -> PageSheetModel) {
        self.build = build
        self.isPrivate = isPrivate
        super.init(nibName: nil, bundle: nil)
        if isPrivate { setPrivateLook(true) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        Signposts.signposter.emitEvent(Signposts.pageSheetFirstFrame)
        hasAppeared = true
        fitPopover()
        guard growsFromSource, !hasGrown else { return }
        hasGrown = true
        grow()
    }

    /// The popover's arrival: it grows out of its button, or, when the system's popover views are
    /// not the shape the motion expects, fades in as the system's would (it was presented without
    /// the system's fade).
    func grow() {
        let container = presentationController?.containerView
        if let parts = PagePopoverMotion.parts(of: view, in: container) {
            PagePopoverMotion.open(card: parts.card.layer, content: view.layer, tip: parts.tip, rest: onRest)
        } else {
            PagePopoverMotion.fadeIn(PagePopoverMotion.fallbackView(of: view, in: container).layer)
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.crossfadeDuration) { [weak self] in self?.onRest() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard animated, growsFromSource, isBeingDismissed, !Motion.prefersCrossfade,
              let parts = PagePopoverMotion.parts(of: view, in: presentationController?.containerView) else { return }
        Signposts.signposter.emitEvent(Signposts.pageSheetClose)
        PagePopoverMotion.close(card: parts.card.layer, content: view.layer, tip: parts.tip)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onDismissed() }
    }

    /// `menu` with every choice closing the sheet first: a toggle's title was captured when the
    /// sheet opened, so choosing it twice from one open sheet would repeat it. A choice that keeps
    /// its menu open (Zoom's steps) keeps the sheet too, and the menu shows its new value.
    private func dismissing(_ menu: UIMenu) -> UIMenu {
        menu.replacingChildren(menu.children.map { element in
            if let submenu = element as? UIMenu { return dismissing(submenu) }
            guard let action = element as? UIAction else { return element }
            if action.attributes.contains(.keepsMenuPresented) {
                // Listen's Pause and skips: the shell redraws their menu itself (`refreshMenu`).
                guard let id = action.accessibilityIdentifier, redrawsInPlace.contains(id) else { return element }
                // Zoom's steps: the sheet redraws its menus from a new model.
                let stays = UIAction(
                    title: action.title, subtitle: action.subtitle, image: action.image,
                    attributes: action.attributes, state: action.state
                ) { [weak self] _ in
                    action.performWithSender(nil, target: nil)
                    self?.refreshMenus()
                }
                stays.accessibilityIdentifier = action.accessibilityIdentifier
                stays.accessibilityLabel = action.accessibilityLabel
                return stays
            }
            let wrapped = UIAction(
                title: action.title, subtitle: action.subtitle, image: action.image,
                attributes: action.attributes, state: action.state
            ) { [weak self] _ in
                guard let self else { return action.performWithSender(nil, target: nil) }
                self.close(then: action)
            }
            wrapped.accessibilityIdentifier = action.accessibilityIdentifier
            wrapped.accessibilityLabel = action.accessibilityLabel
            return wrapped
        })
    }

    /// Every menu on screen again from a new model, the open one too, after a choice that kept
    /// it open: Zoom's percentage and its ends' dimming are the answer.
    private func refreshMenus() {
        let model = build()
        var menus: [String: UIMenu] = [:]
        for row in model.rows {
            switch row {
            case .menu(let menu): if let id = menu.accessibilityIdentifier { menus[id] = menu }
            case .chips(let elements):
                for case let menu as UIMenu in elements { if let id = menu.accessibilityIdentifier { menus[id] = menu } }
            case .action: break
            }
        }
        for (id, button) in menuButtons {
            guard let menu = menus[id] else { continue }
            let fresh = dismissing(menu)
            button.menu = fresh
            // Only the menu that is open, never a submenu the user went into since.
            button.contextMenuInteraction?.updateVisibleMenu { visible in
                visible.title == fresh.title ? fresh : visible
            }
        }
    }

    /// Gives the row menu `identifier` new choices and a new subtitle, the open menu too (Listen's
    /// Pause turning into Play in place, the row saying Paused); its choices still close the sheet.
    func refreshMenu(identified identifier: String, subtitle: String?, children: [UIMenuElement]) {
        guard isViewLoaded, let button = Self.button(identified: identifier, in: view), let menu = button.menu else { return }
        button.menu = dismissing(menu.replacingChildren(children))
        button.contextMenuInteraction?.updateVisibleMenu { [weak self] visible in
            guard let self else { return visible }
            return dismissing(Self.updated(visible, root: menu, children: children))
        }
        guard let subtitle, button.configuration?.attributedSubtitle.map({ String($0.characters) }) != subtitle else { return }
        button.configuration?.attributedSubtitle = AttributedString(subtitle, attributes: AttributeContainer([
            .font: Self.gridFont(.footnote), .foregroundColor: Palette.inkSecondary,
        ]))
        button.accessibilityLabel = [menu.title, subtitle].joined(separator: ", ")
        button.largeContentTitle = [menu.title, subtitle].joined(separator: "\n")
    }

    /// The visible menu with new choices: when the person went into a submenu (Listen's Speed,
    /// found by its fixed `UIMenu.Identifier` at any depth), that submenu's new choices; the root
    /// (`root`, by identifier or title), the root's; any other menu stays as it is, never the
    /// root's choices in its place.
    static func updated(_ visible: UIMenu, root: UIMenu, children: [UIMenuElement]) -> UIMenu {
        if let submenu = submenu(visible.identifier, in: children) { return visible.replacingChildren(submenu.children) }
        guard visible.identifier == root.identifier || visible.title == root.title else { return visible }
        return visible.replacingChildren(children)
    }

    private static func submenu(_ identifier: UIMenu.Identifier, in elements: [UIMenuElement]) -> UIMenu? {
        for case let menu as UIMenu in elements {
            if menu.identifier == identifier { return menu }
            if let found = submenu(identifier, in: menu.children) { return found }
        }
        return nil
    }

    /// The row menu `identifier` is gone from the shell's state (Listen ended): its open menu
    /// closes and the row `replacement` from a new model takes its place (Listen to Page), so it
    /// never offers dead choices and a menu open elsewhere in the sheet (Site Settings) stays.
    func retireMenu(identified identifier: String, replacement: String) {
        guard isViewLoaded, let button = Self.button(identified: identifier, in: view) else { return }
        button.contextMenuInteraction?.dismissMenu()
        guard let index = stack.arrangedSubviews.firstIndex(where: { $0 === button || button.isDescendant(of: $0) }) else {
            return reload()
        }
        let model = build()
        UIView.performWithoutAnimation {
            stack.arrangedSubviews[index].removeFromSuperview()
            menuButtons[identifier] = nil
            if let row = model.rows.first(where: { Self.identifier(of: $0) == replacement }) {
                stack.insertArrangedSubview(view(for: row), at: index)
            }
            view.layoutIfNeeded()
        }
        let width = view.bounds.width > 0 ? view.bounds.width : 360
        preferredContentSize = CGSize(width: 360, height: fittingHeight(width: width))
    }

    /// A full-width row's accessibility identifier (chips have none of their own).
    private static func identifier(of row: PageSheetModel.Row) -> String? {
        switch row {
        case .action(let action, _): action.accessibilityIdentifier
        case .menu(let menu): menu.accessibilityIdentifier
        case .chips: nil
        }
    }

    private static func button(identified identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in view.subviews {
            if let found = button(identified: identifier, in: subview) { return found }
        }
        return nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view, private: isPrivate)
        updateSurface()
        view.accessibilityIdentifier = "pageSheet"
        view.addInteraction(UILargeContentViewerInteraction())
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = false
        view.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = spacing.gap
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        let guide = scroll.contentLayoutGuide
        let top = stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: spacing.top)
        let bottom = stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -spacing.bottom)
        stackTop = top
        stackBottom = bottom
        NSLayoutConstraint.activate([
            top, bottom,
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -Spacing.l),
        ])
        reload()
    }

    /// In the popover the paper is `PaperPopoverBackground`'s, arrow and card in one piece, so the
    /// content draws none and clips to the card's corner; as a bottom sheet, the popover's in a
    /// window that turned compact too, the content is the paper.
    private func updateSurface() {
        let popover = isPresentedAsPopover
        view.backgroundColor = popover ? .clear : isPrivate ? Paper.privateBackground : Paper.background
        view.layer.cornerRadius = popover ? PaperPopoverBackground.cornerRadius : 0
        view.clipsToBounds = popover
    }

    /// The content's height at `width`: the sheet's detent and the popover's size.
    func fittingHeight(width: CGFloat) -> CGFloat {
        loadViewIfNeeded()
        let size = stack.systemLayoutSizeFitting(
            CGSize(width: width - 2 * Spacing.l, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        return ceil(size.height + spacing.top + spacing.bottom)
    }

    /// Takes the spacing `rule` gives these rows.
    private func space(width: CGFloat, _ rule: (_ rows: CGFloat, _ gaps: Int) -> PageSheetSpacing) {
        let gaps = max(0, stack.arrangedSubviews.count - 1)
        let rows = fittingHeight(width: width) - spacing.height(rows: 0, gaps: gaps)
        spacing = rule(rows, gaps)
    }

    /// Presented as the popover under More (a wide screen). Read from the presentation, not the
    /// size class: a popover's content is compact even in a regular window.
    private var isPresentedAsPopover: Bool {
        modalPresentationStyle == .popover && !isAdaptedToSheet
            && popoverPresentationController?.popoverBackgroundViewClass is PaperPopoverBackground.Type
    }

    /// A popover shorter than its rows (UIKit keeps it inside the window, under its button)
    /// closes them up so every item shows without scrolling (`PageSheetSpacing`). Runs before the
    /// first frame and the popover's growth, so the sheet never shows at the regular spacing first.
    private func fitPopover() {
        guard isPresentedAsPopover, spacing == .regular, view.bounds.height > 0, view.bounds.size != checkedSize else { return }
        checkedSize = view.bounds.size
        let width = view.bounds.width
        space(width: width) { .popover(rows: $0, gaps: $1, room: view.bounds.height) }
        guard spacing != .regular else { return }
        preferredContentSize = CGSize(width: 360, height: fittingHeight(width: width))
        view.layoutIfNeeded()
    }

    /// The regular spacing again: a popover that had closed its rows up is a sheet now, or is
    /// measured again as a popover.
    private func loosen() {
        checkedSize = nil
        spacing = .regular
        scroll.contentInsetAdjustmentBehavior = .automatic
        guard isViewLoaded else { return }
        // The height it asks for as a popover again: not a closed-up one, kept from the sheet too.
        preferredContentSize = CGSize(width: 360, height: fittingHeight(width: 360))
    }

    fileprivate func setAdaptedToSheet(_ adapted: Bool) {
        guard adapted != isAdaptedToSheet else { return }
        isAdaptedToSheet = adapted
        loosen()
        updateSurface()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A backstop for a popover that took its size after it appeared.
        if hasAppeared { fitPopover() }
        followSystemItems()
    }

    /// The sheet's height again when the system's items over the window change while it is open (a
    /// fold reports them late). Reading the regions here makes UIKit run this pass on a change.
    private func followSystemItems() {
        let room = UISheetPresentationController.roomBelowSystemItems(in: view.window)
        guard room != systemRoom else { return }
        systemRoom = room
        if hasAppeared { fittedSheet?.invalidateDetents() }
    }

    /// Rebuilds the content from the shell's current state, without animation: it changes only
    /// after a tap that acts in place (zoom), where the new value is the answer.
    func reload() {
        let model = build()
        UIView.performWithoutAnimation {
            stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            menuButtons = [:]
            if let address = model.address { stack.addArrangedSubview(addressRow(address)) }
            handsOver = model.handsOver
            redrawsInPlace = model.redrawsInPlace
            if !model.tiles.isEmpty { stack.addArrangedSubview(tilesRow(model.tiles)) }
            for row in model.rows { stack.addArrangedSubview(view(for: row)) }
            view.layoutIfNeeded()
        }
        let width = view.bounds.width > 0 ? view.bounds.width : 360
        preferredContentSize = CGSize(width: 360, height: fittingHeight(width: width))
    }

    // MARK: Pieces

    private func addressRow(_ address: PageSheetModel.Address) -> UIView {
        let card = Self.card()
        card.layer.cornerRadius = Metrics.rowHeight / 2
        var items: [UIView] = []
        for action in [address.back, address.forward] {
            guard let action else { continue }
            items.append(iconButton(action, dismisses: true))
        }
        var host = UIButton.Configuration.plain()
        host.attributedTitle = AttributedString(address.host, attributes: AttributeContainer([
            .font: Self.gridFont(.headline), .foregroundColor: Palette.ink,
        ]))
        // Under the host: the profile, then "Not Secure", in one quiet line.
        let notes = [address.profile, address.notSecure ? String(localized: "Not Secure") : nil].compactMap { $0 }
        if !notes.isEmpty {
            host.attributedSubtitle = AttributedString(notes.joined(separator: " · "), attributes: AttributeContainer([
                .font: Self.gridFont(.caption1), .foregroundColor: Palette.inkSecondary,
            ]))
            host.titleAlignment = .center
        }
        host.titleLineBreakMode = .byTruncatingHead
        // The buttons beside it have their own room around their glyphs.
        host.contentInsets = NSDirectionalEdgeInsets(top: Spacing.xs, leading: Spacing.xs, bottom: Spacing.xs, trailing: Spacing.xs)
        let hostButton = UIButton(configuration: host, primaryAction: UIAction { [weak self] _ in
            self?.onEditAddress()
        })
        // A long host shrinks a little before its front is cut (the popover's narrow header).
        hostButton.titleLabel?.adjustsFontSizeToFitWidth = true
        hostButton.titleLabel?.minimumScaleFactor = FixedChoices.pageSheetHostScale
        hostButton.accessibilityIdentifier = "pageSheet.address"
        Pointer.highlight(hostButton, .rounded(Radius.large))
        hostButton.accessibilityLabel = ([address.host] + notes).joined(separator: ", ")
        hostButton.accessibilityHint = String(localized: "Edits the address")
        hostButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hostButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        items.append(hostButton)
        let copy = iconButton(address.copy, dismisses: false, reloads: false)
        copy.addAction(UIAction { [weak self] _ in self?.showCopied() }, for: .touchUpInside)
        copyButton = copy
        items.append(copy)
        if let reload = address.reload { items.append(iconButton(reload, dismisses: true)) }
        let row = UIStackView(arrangedSubviews: items)
        row.alignment = .center
        row.spacing = 0
        row.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(row)
        NSLayoutConstraint.activate([
            card.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.rowHeight),
            row.topAnchor.constraint(equalTo: card.topAnchor),
            row.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.xs),
            row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.xs),
        ])
        card.maximumContentSizeCategory = Self.gridLimit
        return card
    }

    private func tilesRow(_ actions: [UIAction]) -> UIView {
        let row = UIStackView(arrangedSubviews: actions.map { tile($0) })
        row.maximumContentSizeCategory = Self.gridLimit
        row.axis = .horizontal
        row.distribution = .fillEqually
        // One height for every tile, so a tile with a second caption line doesn't stand taller.
        row.alignment = .fill
        row.spacing = Spacing.s
        return row
    }

    /// A tile: the symbol on a card, the caption under it.
    private func tile(_ action: UIAction) -> UIView {
        var configuration = UIButton.Configuration.filled()
        // A mode that is on (the reader open, the page translated) shows in the accent, so the
        // sheet says which mode the page is in; the tile turns it off.
        let isOn = action.state == .on
        configuration.baseBackgroundColor = Palette.paperCard
        configuration.baseForegroundColor = isOn ? Palette.accentOnPaper : Palette.ink
        configuration.background.cornerRadius = Radius.large
        configuration.background.strokeColor = isOn ? Palette.accentOnPaper : Palette.paperHairline
        configuration.background.strokeWidth = (isOn ? 1.5 : 1) / max(1, traitCollection.displayScale)
        configuration.image = action.image
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .title2)
        configuration.imagePlacement = .top
        configuration.imagePadding = Spacing.s
        // While the first translated text is on its way the tile says so ("Translating…").
        let caption = (isOn ? action.subtitle : nil) ?? Self.caption(action)
        configuration.attributedTitle = AttributedString(caption, attributes: AttributeContainer([
            .font: Self.gridFont(.footnote),
            .foregroundColor: isOn ? Palette.accentOnPaper : Palette.inkSecondary,
        ]))
        configuration.titleLineBreakMode = .byTruncatingTail
        // Off with a subtitle (Translate Page's "French to English", state rules §4): a second,
        // quieter line under the caption, wrapping at its words on a narrow tile.
        if !isOn, let detail = action.subtitle {
            configuration.attributedSubtitle = AttributedString(detail, attributes: AttributeContainer([
                .font: Self.gridFont(.caption2), .foregroundColor: Palette.inkSecondary,
            ]))
            configuration.subtitleLineBreakMode = .byWordWrapping
            configuration.titleAlignment = .center
            configuration.titlePadding = Spacing.xxs
        }
        configuration.contentInsets = NSDirectionalEdgeInsets(top: Spacing.m, leading: Spacing.xs, bottom: Spacing.s, trailing: Spacing.xs)
        let button = UIButton(configuration: configuration, primaryAction: perform(action, dismisses: true))
        // Tiles share the row's height (one may have a second line): content stays at the top.
        button.contentVerticalAlignment = .top
        Self.identify(button, as: action)
        button.isEnabled = !action.attributes.contains(.disabled)
        Pointer.lift(button, .rounded(Radius.large))
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
        if isOn { button.accessibilityTraits.insert(.selected) }
        Self.showLarge(button, title: action.title, image: action.image)
        return button
    }

    private func view(for row: PageSheetModel.Row) -> UIView {
        switch row {
        case .action(let action, let stays):
            let button = rowButton(title: action.title, subtitle: action.subtitle, image: action.image, chevron: false)
            button.addAction(perform(action, dismisses: !stays), for: .primaryActionTriggered)
            Self.identify(button, as: action)
            button.isEnabled = !action.attributes.contains(.disabled)
            if action.attributes.contains(.destructive) { button.configuration?.baseForegroundColor = .systemRed }
            // A mode that is on (a lone Hide Side Pane, a kept favorite) reads as a chip's would.
            if action.state == .on {
                button.configuration?.imageColorTransformer = UIConfigurationColorTransformer { _ in Palette.accentOnPaper }
                button.accessibilityTraits.insert(.selected)
            }
            return button
        case .menu(let menu):
            let button = rowButton(title: menu.title, subtitle: menu.subtitle, image: menu.image, chevron: true)
            // A choice closes the sheet: the next opening reads the new value (a toggle never repeats).
            button.menu = dismissing(menu)
            button.showsMenuAsPrimaryAction = true
            button.accessibilityIdentifier = menu.accessibilityIdentifier
            button.accessibilityLabel = [menu.title, menu.subtitle].compactMap { $0 }.joined(separator: ", ")
            if let id = menu.accessibilityIdentifier { menuButtons[id] = button }
            return button
        case .chips(let actions):
            let card = Self.card()
            let chips = actions.map { chip($0) }
            let row = UIStackView(arrangedSubviews: chips)
            row.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(row)
            Self.pin(row, in: card, inset: Spacing.xs)
            if chips.count > 4 {
                // Five places do not fit as equal cells ("Reading List" alone needs 74 pt of
                // each): every cell takes its caption's width and an equal share of what is
                // left, so the narrowest (History) still clears 44 pt
                // (`messages-placement.md`, "Five places chips: measured").
                row.distribution = .fill
                row.spacing = Spacing.xs
                let share = UILayoutGuide()
                card.addLayoutGuide(share)
                for (chip, action) in zip(chips, actions) {
                    let caption = (Self.caption(action) as NSString).size(withAttributes: [.font: Self.gridFont(.footnote)]).width
                    let width = chip.widthAnchor.constraint(equalTo: share.widthAnchor, constant: ceil(caption))
                    width.priority = .init(999)
                    width.isActive = true
                }
            } else {
                row.distribution = .fillEqually
            }
            card.maximumContentSizeCategory = Self.gridLimit
            return card
        }
    }

    private func rowButton(title: String, subtitle: String?, image: UIImage?, chevron: Bool) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = Palette.paperCard
        configuration.baseForegroundColor = Palette.ink
        configuration.background.cornerRadius = Radius.large
        configuration.background.strokeColor = Palette.paperHairline
        configuration.background.strokeWidth = 1 / max(1, traitCollection.displayScale)
        configuration.image = image
        configuration.imagePadding = Spacing.m
        // The grids' size, words and symbol: beside tiles that keep theirs, a row that grew alone
        // took three lines and read as another sheet. A long press shows it large, as a tile's.
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(font: Self.gridFont(.body))
        configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([
            .font: Self.gridFont(.body), .foregroundColor: Palette.ink,
        ]))
        if let subtitle {
            configuration.attributedSubtitle = AttributedString(subtitle, attributes: AttributeContainer([
                .font: Self.gridFont(.footnote), .foregroundColor: Palette.inkSecondary,
            ]))
        }
        configuration.titleAlignment = .leading
        configuration.contentInsets = NSDirectionalEdgeInsets(top: Spacing.m, leading: Spacing.l, bottom: Spacing.m, trailing: Spacing.l)
        let mark = chevron ? UIImageView(image: UIImage(glyph: .disclosure, size: .disclosure)) : nil
        // Words that reach the chevron (a long language) wrap short of it.
        if let mark { configuration.contentInsets.trailing += mark.intrinsicContentSize.width + Spacing.m }
        let button = UIButton(configuration: configuration)
        button.maximumContentSizeCategory = Self.gridLimit
        button.contentHorizontalAlignment = .leading
        Self.showLarge(button, title: [title, subtitle].compactMap(\.self).joined(separator: "\n"), image: image)
        Pointer.highlight(button, .rounded(Radius.large))
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget + Spacing.xs).isActive = true
        if let mark {
            // `chevron.forward`, which turns around in right-to-left languages.
            mark.tintColor = Palette.inkSecondary
            mark.preferredSymbolConfiguration = GlyphSize.disclosure.configuration
            mark.translatesAutoresizingMaskIntoConstraints = false
            mark.isUserInteractionEnabled = false
            button.addSubview(mark)
            NSLayoutConstraint.activate([
                mark.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -Spacing.l),
                mark.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            ])
        }
        return button
    }

    /// A small captioned button inside a card (Favorite, Read Later; History, Settings).
    private func chip(_ element: UIMenuElement) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = element.image
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        configuration.imagePlacement = .top
        configuration.imagePadding = Spacing.xs
        // Kept (a favorite, saved for later) or shown (the side pane): in the accent, as the tiles
        // show a mode that is on.
        let isOn = (element as? UIAction)?.state == .on
        configuration.baseForegroundColor = isOn ? Palette.accentOnPaper : Palette.ink
        configuration.attributedTitle = AttributedString(Self.caption(element), attributes: AttributeContainer([
            .font: Self.gridFont(.footnote),
            .foregroundColor: isOn ? Palette.accentOnPaper : Palette.inkSecondary,
        ]))
        configuration.titleLineBreakMode = .byTruncatingTail
        // A second line says what waits there ("2 new" under Messages), in the accent.
        if let subtitle = (element as? UIAction)?.subtitle {
            configuration.attributedSubtitle = AttributedString(subtitle, attributes: AttributeContainer([
                .font: Self.gridFont(.caption2), .foregroundColor: Palette.accentOnPaper,
            ]))
            configuration.titleAlignment = .center
        }
        // No side insets: four chips share the popover's 320 pt, and "Site Settings" (77 pt in the
        // caption's font) needs all of its 80 pt beside Hide Items (it was cut to "Site Settin…").
        configuration.contentInsets = NSDirectionalEdgeInsets(top: Spacing.s, leading: 0, bottom: Spacing.s, trailing: 0)
        let button = UIButton(configuration: configuration)
        Pointer.highlight(button, .rounded(Radius.large))
        if let menu = element as? UIMenu {
            // A chip that opens a menu (Site Settings); a choice there closes the sheet.
            button.menu = dismissing(menu)
            button.showsMenuAsPrimaryAction = true
            button.accessibilityIdentifier = menu.accessibilityIdentifier
            button.accessibilityLabel = [menu.title, menu.subtitle].compactMap { $0 }.joined(separator: ", ")
            if let id = menu.accessibilityIdentifier { menuButtons[id] = button }
        } else if let action = element as? UIAction {
            button.addAction(perform(action, dismisses: true), for: .primaryActionTriggered)
            Self.identify(button, as: action)
            if isOn { button.accessibilityTraits.insert(.selected) }
            button.isEnabled = !action.attributes.contains(.disabled)
        }
        // The full name, as VoiceOver hears it: a caption ("Send", "Side Pane") can drop what it does.
        Self.showLarge(button, title: element.title, image: element.image)
        return button
    }

    private func iconButton(_ action: UIAction, dismisses: Bool, reloads: Bool = true) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = action.image
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
        configuration.baseForegroundColor = Palette.ink
        let button = UIButton(configuration: configuration, primaryAction: perform(action, dismisses: dismisses, reloads: reloads))
        Self.identify(button, as: action)
        button.isEnabled = !action.attributes.contains(.disabled)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
        ])
        button.setContentHuggingPriority(.required, for: .horizontal)
        // Icon only, in a grid capped at the default text size: a long press shows it large.
        Self.showLarge(button, title: action.title, image: action.image)
        return button
    }

    /// Copy Link answers in place: a check mark for a moment.
    private func showCopied() {
        copyToken += 1
        let token = copyToken
        copyButton?.configuration?.image = UIImage(systemName: "checkmark")
        UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.copiedConfirmation) { [weak self] in
            guard let self, self.copyToken == token else { return }
            self.copyButton?.configuration?.image = UIImage(systemName: "link")
        }
    }

    /// Runs `action`: after the sheet has gone for actions that lead elsewhere (a sheet, the find
    /// bar, another page), at once for ones that answer in place.
    private func perform(_ action: UIAction, dismisses: Bool, reloads: Bool = true) -> UIAction {
        UIAction { [weak self] _ in
            guard let self else { return }
            guard dismisses else {
                action.performWithSender(nil, target: nil)
                // The new value is the answer (zoom's percentage).
                if reloads { self.reload() }
                return
            }
            self.close(then: action)
        }
    }

    private static func card() -> UIView {
        let card = UIView()
        card.backgroundColor = Palette.paperCard
        card.layer.cornerRadius = Radius.large
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 0.5
        // A layer's color is fixed when it is set: again where the card lands, dark or private.
        let edge = { (card: UIView, _: UITraitCollection) in
            card.layer.borderColor = Palette.paperHairline.resolvedColor(with: card.traitCollection).cgColor
        }
        edge(card, card.traitCollection)
        card.registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self], handler: edge)
        return card
    }

    private static func pin(_ view: UIView, in card: UIView, inset: CGFloat) {
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: card.topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -inset),
            view.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -inset),
        ])
    }

    /// The largest text size of the sheet (the address row, the tiles, the chips and the rows
    /// between them): three or four cells share the width, so as the text grew their captions were
    /// cut ("Summar…" at Extra Large on the narrowest iPhone, "Rea…" and "Su…" at the accessibility
    /// sizes) and the address row's buttons ran into each other. They keep the default size, as a
    /// tab bar's items do, and a long press shows a cell large (the large content viewer). The
    /// full-width rows keep to it too, so the sheet has one text size.
    private static let gridLimit = UIContentSizeCategory.large

    /// A cell of a fixed grid in the large content viewer, at the accessibility text sizes.
    private static func showLarge(_ button: UIButton, title: String, image: UIImage?) {
        button.showsLargeContentViewer = true
        button.largeContentTitle = title
        button.largeContentImage = image
    }

    private static func gridFont(_ style: UIFont.TextStyle) -> UIFont {
        let category = UITraitCollection.current.preferredContentSizeCategory
        let capped = category > gridLimit ? gridLimit : category
        return .preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: capped))
    }

    /// The short caption a tile or chip shows; VoiceOver keeps the full name. Picked by the
    /// action's identifier (and whether it is on), never by its words: a translation can't change
    /// which caption an action gets.
    private static func caption(_ element: UIMenuElement) -> String {
        let isOn = (element as? UIAction)?.state == .on
        switch element.accessibilityIdentifier {
        case "menu.translate": return isOn ? Captions.translated : Captions.translate
        // Off, it reads its title ("Read Later"); on, "Saved".
        case "menu.readLater": return isOn ? Captions.saved : element.title
        case let id?: return Captions.byIdentifier[id] ?? element.title
        case nil: return element.title
        }
    }

    /// Made once: a change of language relaunches the app, and the sheet's layout asks for a
    /// caption per cell.
    private enum Captions {
        static let translate = String(localized: "Translate")
        static let translated = String(localized: "Translated")
        static let saved = String(localized: "Saved")
        static let byIdentifier: [String: String] = [
            "menu.find": String(localized: "Find"),
            "menu.reader": String(localized: "Reader"),
            "menu.favorite": String(localized: "Favorite"),
            "menu.summarize": String(localized: "Summarize"),
            "menu.sendInPlain": String(localized: "Send"),
            "menu.siteComments": String(localized: "Comments"),
            "menu.otherPane": String(localized: "Other Pane"),
            "menu.swapPanes": String(localized: "Swap"),
            "menu.sidePane": String(localized: "Side Pane"),
            "menu.otherWindows": String(localized: "Windows"),
            "more.allTabs": String(localized: "All Tabs"),
        ]
    }

    private static func identify(_ button: UIButton, as action: UIAction) {
        button.accessibilityIdentifier = action.accessibilityIdentifier
        button.accessibilityLabel = action.accessibilityLabel
            ?? [action.title, action.subtitle].compactMap { $0 }.joined(separator: ", ")
    }
}

// MARK: - The popover in a window that turns compact

/// The Duo folded, an iPad window made narrow (card-side-close, 2026-12-21): UIKit then shows a
/// popover over the whole window with no handle and nothing outside it to tap, unless its delegate
/// names another form. Here it becomes the bottom sheet every narrow window has, and the popover
/// again when the window is wide again.
extension PageSheetController: UIPopoverPresentationControllerDelegate {
    /// A popover fits only a window regular both ways (docs/ui-reference.md).
    static func fitsPopover(_ traits: UITraitCollection) -> Bool {
        traits.horizontalSizeClass == .regular && traits.verticalSizeClass == .regular
    }

    /// The bottom sheet's form: sized to its content, on the bottom edge on a phone on its side
    /// too (`fitContent`), its rows closed up where that makes them all show.
    func fit(_ sheet: UISheetPresentationController) {
        fittedSheet = sheet
        sheet.preferredCornerRadius = Radius.large * 2
        sheet.fitContent { [weak self, weak sheet] room in
            guard let self else { return nil }
            loadViewIfNeeded()
            // UIKit adds the bottom safe area to the room.
            let strip = sheet?.containerView?.window?.safeAreaInsets.bottom ?? 0
            space(width: view.bounds.width) { .sheet(rows: $0, gaps: $1, height: room + strip) }
            // Closed up, the rows reach into that strip and all show: nothing is left to scroll.
            scroll.contentInsetAdjustmentBehavior = spacing == .regular ? .automatic : .never
            return fittingHeight(width: view.bounds.width)
        }
    }

    func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle {
        Self.fitsPopover(traitCollection) ? .none : .pageSheet
    }

    func presentationController(
        _ presentationController: UIPresentationController, willPresentWithAdaptiveStyle style: UIModalPresentationStyle,
        transitionCoordinator: (any UIViewControllerTransitionCoordinator)?
    ) {
        setAdaptedToSheet(style != .none)
    }

    /// The button it hung from may have left the screen meanwhile (the bar moved with the window),
    /// and UIKit ends the app on a popover from anything not on screen.
    func prepareForPopoverPresentation(_ popover: UIPopoverPresentationController) {
        if let source = currentSource() { popover.sourceItem = source }
    }
}
#endif

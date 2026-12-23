#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// What a split's entry sends back, in the strip and in the sidebar.
struct SplitEntryActions {
    var separate: () -> Void
    var swap: () -> Void
    /// Close the left (0) or the right (1) half.
    var closeHalf: (Int) -> Void
    /// Close Split: both halves as one close (one Reopen brings the split back).
    var closeSplit: () -> Void
}

/// The two halves of a split's entry share these rules, whichever list draws them.
enum SplitEntryLook {
    /// A half's own close button: each half closes its own tab, focused or not (owner,
    /// 2026-11-30: "I cant even close the other pane, only one is closable").
    static func closeButton(textStyle: UIFont.TextStyle, action: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(textStyle: textStyle, scale: .small)),
            for: .normal
        )
        button.tintColor = Palette.textSecondary
        button.accessibilityLabel = String(localized: "Close Tab")
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        Pointer.highlight(button, .circle)
        return button
    }

    /// The split's one close button (strip and sidebar): Close Split, both tabs as one close.
    static func closeSplitButton(textStyle: UIFont.TextStyle, action: @escaping () -> Void) -> UIButton {
        let button = closeButton(textStyle: textStyle, action: action)
        button.accessibilityLabel = String(localized: "Close Split")
        button.accessibilityIdentifier = "splitEntry.closeButton"
        return button
    }

    /// A half's opacity: the half without the focus steps back while the split is on screen, the
    /// same language as the dim over the unfocused pane. Off screen neither half is ahead.
    /// In dark the step back is smaller (`FixedChoices.splitEntryUnfocusedAlphaDark`): a dimmed
    /// tile's letter fades into a dark plate much sooner.
    static func alpha(half: Int, of split: TabListSplit, dark: Bool) -> CGFloat {
        guard split.isOnScreen, split.focused != half else { return 1 }
        return dark ? FixedChoices.splitEntryUnfocusedAlphaDark : FixedChoices.splitEntryUnfocusedAlpha
    }



    static func customActions(
        left: TabGalleryItem, right: TabGalleryItem, actions: @escaping () -> SplitEntryActions?
    ) -> [UIAccessibilityCustomAction] {
        [
            UIAccessibilityCustomAction(name: String(localized: "Separate Tabs")) { _ in
                actions()?.separate()
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Swap Sides")) { _ in
                actions()?.swap()
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Close Split")) { _ in
                actions()?.closeSplit()
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Close \(left.displayTitle)")) { _ in
                actions()?.closeHalf(0)
                return true
            },
            UIAccessibilityCustomAction(name: String(localized: "Close \(right.displayTitle)")) { _ in
                actions()?.closeHalf(1)
                return true
            },
        ]
    }

    /// The entry's menu: Separate Tabs, Swap Sides, then Close for each half by its title, Close
    /// Split (docs/research/tab-model-2026-11-30.md, section 5: the switcher's card has the same
    /// menu) and, with other tabs in the list, Close Other Tabs, which keeps both halves.
    static func menu(left: TabGalleryItem, right: TabGalleryItem, actions: SplitEntryActions, closeOthers: UIAction? = nil) -> UIMenu {
        let separate = UIAction(
            title: String(localized: "Separate Tabs"), image: UIImage(systemName: "rectangle.split.2x1.slash")
        ) { _ in actions.separate() }
        separate.accessibilityIdentifier = "splitEntry.separate"
        let swap = UIAction(
            title: String(localized: "Swap Sides"), image: UIImage(systemName: "arrow.left.arrow.right")
        ) { _ in actions.swap() }
        swap.accessibilityIdentifier = "splitEntry.swap"
        let closes = [left, right].enumerated().map { half, item in
            let close = UIAction(
                title: String(localized: "Close “\(TabListEntries.menuTitle(item))”"), image: UIImage(systemName: "xmark"),
                attributes: .destructive
            ) { _ in actions.closeHalf(half) }
            close.accessibilityIdentifier = half == 0 ? "splitEntry.closeLeft" : "splitEntry.closeRight"
            return close
        }
        let closeSplit = UIAction(
            title: String(localized: "Close Split"), image: UIImage(systemName: "xmark.square"), attributes: .destructive
        ) { _ in actions.closeSplit() }
        closeSplit.accessibilityIdentifier = "splitEntry.closeSplit"
        return UIMenu(children: [separate, swap, UIMenu(options: .displayInline, children: closes + [closeSplit] + [closeOthers].compactMap { $0 })])
    }
}

/// A split in the row: one tab's width, as every entry (owner, 2026-12-01: "the tab bar tabs
/// should also only take one tab space on the bar on top"). The two sites' icons side by side,
/// joined (the split's mark), then the focused half's title, and on screen one close button that
/// closes the split. On screen it is the one lifted plate, ringed in Lagoon; parked it is flat on
/// the band like any tab not on screen. A tap shows the split with the half used last focused.
final class SplitStripCell: UICollectionViewCell, TabDragHeldCell, StripDividing {
    static let reuseID = "SplitStripCell"
    var actions: SplitEntryActions?

    private let highlight = UIView()
    private let leadingDivider = StripLook.makeDivider()
    /// Parked, a small plate under the two icons ties them into one mark, as the sidebar's split
    /// row's plate does (design review, 2026-12-01: flat on the band they read as two badges). On
    /// screen the entry's own plate holds them, and this one steps out.
    private let iconPlate = UIView()
    private let icons = SplitIcons(side: SplitStripCell.tileSize, iconSide: SplitStripCell.iconSize)
    private let title = UILabel()
    /// The focused half's title when it doesn't fit: the short form a tab's own title gets
    /// (`ShortTitleBinding`).
    private lazy var titleBinding = ShortTitleBinding(label: title)
    private lazy var closeButton = SplitEntryLook.closeSplitButton(textStyle: .caption2) { [weak self] in self?.actions?.closeSplit() }
    var closeControls: [UIView] { [closeButton] }
    private var split: TabListSplit?
    private var isPrivate = false
    var showsLeadingDivider = false {
        didSet { leadingDivider.alpha = showsLeadingDivider ? 1 : 0 }
    }
    static let tileSize: CGFloat = 18
    private static let iconSize: CGFloat = 14
    /// How far the icons' plate reaches past them.
    private static let iconPlateInset: CGFloat = 3

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The divider before the entry sits in the gap, outside the cell; the entry's own content
        // clips to it, so an entry growing in from no width shows nothing past its edge.
        addSubview(leadingDivider)
        contentView.clipsToBounds = true
        highlight.layer.cornerRadius = Radius.large
        highlight.layer.cornerCurve = .continuous
        contentView.addSubview(highlight)
        iconPlate.layer.cornerCurve = .continuous
        iconPlate.layer.borderWidth = TabPlateEdge.hairline
        iconPlate.isUserInteractionEnabled = false
        contentView.addSubview(iconPlate)
        contentView.addSubview(icons)
        title.font = StripLook.font(.footnote)
        title.lineBreakMode = .byTruncatingTail
        contentView.addSubview(title)
        contentView.addSubview(closeButton)
        Pointer.highlight(self, .rounded(Radius.large))
        isAccessibilityElement = true
        accessibilityIdentifier = "stripSplit"
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (cell: SplitStripCell, _) in cell.resolveBorder() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        split = nil
        showsLeadingDivider = false
        setSeparation(0)
        StripLook.restoreAfterLeaving(self)
        setEdgeFade(1)
    }

    /// A pinch spreading the entry apart (`TabStripCombine`): the two icons part by `spread`
    /// points, and the title steps back as they cross it. 0 puts them back.
    func setSeparation(_ spread: CGFloat) {
        icons.setParting(spread)
        let progress = min(1, max(0, spread / CGFloat(FixedChoices.sidebarSeparateTravel)))
        title.alpha = 1 - progress
        parting = progress
        applyIconPlateAlpha()
    }

    /// How far a pinch has parted the icons (0 to 1), and how much of the icons the row's cut
    /// edge leaves (`setEdgeFade`).
    private var parting: CGFloat = 0
    private var edgeFade: CGFloat = 1

    private func applyIconPlateAlpha() {
        iconPlate.alpha = split?.isOnScreen == true ? 0 : (1 - parting) * edgeFade
    }

    /// Under the "+N" chip at a cut edge the joined icons and their plate fade (`StripEdgeFading`).
    func setEdgeFade(_ alpha: CGFloat) {
        guard alpha != edgeFade else { return }
        edgeFade = alpha
        icons.alpha = alpha
        applyIconPlateAlpha()
    }

    var edgeIconFrame: CGRect { iconPlate.frame }

    /// A press on a parked split shows a faint plate.
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue, split?.isOnScreen == false else { return }
            highlight.backgroundColor = isHighlighted ? (isPrivate ? Palette.privateTabPlate : Palette.tabPlate) : .clear
        }
    }

    func configure(
        split: TabListSplit, left: TabGalleryItem, right: TabGalleryItem, icons source: any SideTabsDataSource,
        shortTitles: ShortTitles? = nil
    ) {
        self.split = split
        isPrivate = left.isPrivate
        let focused = split.focused == 1 ? right : left
        title.font = Self.titleFont(onScreen: split.isOnScreen)
        titleBinding.show(
            full: focused.compactTitle, title: focused.title, url: focused.url, isPrivate: focused.isPrivate, shortTitles: shortTitles
        )
        title.textColor = split.isOnScreen ? Palette.textPrimary : (left.isPrivate ? Palette.privateInactiveTitle : StripLook.flatTitle)
        icons.show(split: split, left: left, right: right, from: source)
        UIView.performWithoutAnimation {
            highlight.backgroundColor = split.isOnScreen ? StripLook.plateFill(private: left.isPrivate) : .clear
            highlight.layer.borderWidth = split.isOnScreen ? TabPlateEdge.onScreen : 0
            iconPlate.backgroundColor = left.isPrivate ? Palette.privateTabPlate : Palette.tabPlate
            applyIconPlateAlpha()
        }
        resolveBorder()
        closeButton.isHidden = !split.isOnScreen
        accessibilityLabel = TabListEntries.accessibilityLabel(left: left, right: right, isPrivate: left.isPrivate)
        accessibilityValue = TabListEntries.accessibilityValue(split, left: left, right: right)
        accessibilityTraits = split.isOnScreen ? [.button, .selected] : .button
        accessibilityCustomActions = SplitEntryLook.customActions(left: left, right: right) { [weak self] in self?.actions }
        setNeedsLayout()
    }

    private func resolveBorder() {
        let color = split?.isOnScreen == true ? Palette.accentOnGlass : Palette.tabPlateEdge
        highlight.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
        // The tabs' stronger hairline: a plate's own edge nearly vanished around the joined icons
        // on the light band (design review).
        iconPlate.layer.borderColor = StripLook.hairline.resolvedColor(with: traitCollection).cgColor
    }

    /// A tap on the entry focuses the half used last (owner, 2026-12-01): nothing to read.
    func takeTouchedHalf() -> Int? { nil }

    /// The joined icons' and the title's frames in an entry of `bounds`: as a tab's tile and title
    /// (`StripTabContent`), the joined icons standing for the tile; mirrored in right to left (the
    /// close at the leading, left, end, the icons at the trailing one).
    static func contentFrames(
        in bounds: CGRect, closeWidth: CGFloat, titleWidth: CGFloat, rightToLeft: Bool
    ) -> (icons: CGRect, title: CGRect) {
        let groupWidth = tileSize * 2 + SplitIcons.joint
        let frames = StripTabContent.frames(in: bounds, closeWidth: closeWidth, titleWidth: titleWidth, tile: groupWidth)
        var icons = CGRect(x: frames.tile.minX, y: (bounds.height - tileSize) / 2, width: groupWidth, height: tileSize)
        var title = frames.title
        if rightToLeft {
            icons.origin.x = bounds.width - frames.tile.maxX
            title.origin.x = bounds.width - frames.title.maxX
        }
        return (icons, title)
    }

    /// The title's font: semibold while the split is on screen.
    static func titleFont(onScreen: Bool, compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        StripLook.font(.footnote, compatibleWith: traits).withWeight(onScreen ? .semibold : .regular)
    }

    /// The widest the title can be in an entry of `bounds` (`StripTabContent.titleRoom`, the
    /// joined icons standing for the tile).
    static func titleRoom(in bounds: CGRect, closeWidth: CGFloat) -> CGFloat {
        StripTabContent.titleRoom(in: bounds, closeWidth: closeWidth, tile: tileSize * 2 + SplitIcons.joint)
    }

    /// Where the right icon of an entry of `bounds` showing `focused`'s title stands, in its
    /// coordinates: a combine's drop lands there before the entry's cell has laid out. The title
    /// is the one the cell will show: the short form from `shortTitles` when the full one is cut.
    static func rightIconFrame(
        in bounds: CGRect, focused: TabGalleryItem?, shortTitles: ShortTitles?, onScreen: Bool, rightToLeft: Bool
    ) -> CGRect {
        let font = titleFont(onScreen: onScreen)
        let closeWidth = onScreen ? Metrics.tapTarget : 0
        let title = focused.map {
            ShortTitleBinding.shown(
                full: $0.compactTitle, title: $0.title, url: $0.url, isPrivate: $0.isPrivate, shortTitles: shortTitles,
                room: titleRoom(in: bounds, closeWidth: closeWidth), font: font
            )
        } ?? ""
        let width = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        let icons = contentFrames(in: bounds, closeWidth: closeWidth, titleWidth: width, rightToLeft: rightToLeft).icons
        return CGRect(x: icons.maxX - tileSize, y: icons.minY, width: tileSize, height: tileSize)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
        leadingDivider.frame = StripLook.dividerFrame(in: self.bounds, rightToLeft: rightToLeft)
        highlight.frame = bounds.insetBy(dx: 0, dy: max(0, (bounds.height - TabStripViewController.tabHeight) / 2))
        let closeWidth: CGFloat = split?.isOnScreen == true ? Metrics.tapTarget : 0
        closeButton.frame = CGRect(x: rightToLeft ? 0 : bounds.width - closeWidth, y: 0, width: closeWidth, height: bounds.height)
        titleBinding.fit(animated: false, room: Self.titleRoom(in: bounds, closeWidth: closeWidth))
        let fitted = title.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: bounds.height)).width
        let frames = Self.contentFrames(in: bounds, closeWidth: closeWidth, titleWidth: fitted, rightToLeft: rightToLeft)
        icons.frame = frames.icons
        title.frame = frames.title
        title.textAlignment = rightToLeft ? .right : .left
        icons.semanticContentAttribute = .forceLeftToRight
        iconPlate.frame = icons.frame.insetBy(dx: -Self.iconPlateInset, dy: -Self.iconPlateInset)
        // Concentric with the tiles' own corners.
        iconPlate.layer.cornerRadius = (Self.tileSize * CGFloat(FixedChoices.siteIconCornerShare)).rounded() + Self.iconPlateInset
    }

    /// A short title changed somewhere: the entry refits, crossfading its text, and its icons
    /// and title center again around the new text.
    func refitTitle() {
        guard titleBinding.fit(animated: true) else { return }
        setNeedsLayout()
        if window != nil {
            Motion.animate(Motion.quick) { self.layoutIfNeeded() }
        }
    }
}

/// A split's two site icons side by side, joined: the left pane's, then the right one's (in either
/// writing direction, as the panes), the half without the focus stepped back while the split is
/// on screen. The split's mark wherever a split is one tab's space.
final class SplitIcons: UIView {
    private let tiles: [SiteIconView]
    private let side: CGFloat
    /// The gap between the two icons.
    static let joint: CGFloat = 2

    init(side: CGFloat, iconSide: CGFloat) {
        self.side = side
        tiles = [0, 1].map { _ in SiteIconView(side: side, iconSide: iconSide) }
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        for tile in tiles { addSubview(tile) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (icons: SplitIcons, _) in icons.applyAlpha() }
    }

    /// The split shown, for the halves' opacity in the current mode.
    private var split: TabListSplit?

    private func applyAlpha() {
        guard let split else { return }
        let dark = traitCollection.userInterfaceStyle == .dark
        for (half, tile) in tiles.enumerated() { tile.alpha = SplitEntryLook.alpha(half: half, of: split, dark: dark) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var width: CGFloat { side * 2 + Self.joint }
    var height: CGFloat { side }

    func show(split: TabListSplit, left: TabGalleryItem, right: TabGalleryItem, from source: any SideTabsDataSource) {
        self.split = split
        for (half, item) in [left, right].enumerated() { tiles[half].show(item, from: source) }
        applyAlpha()
    }

    /// The two icons `points` apart beyond their joint, each moving half (a pinch on the strip's
    /// entry, `SplitStripCell.setSeparation`); 0 joins them again.
    func setParting(_ points: CGFloat) {
        tiles[0].transform = CGAffineTransform(translationX: -points / 2, y: 0)
        tiles[1].transform = CGAffineTransform(translationX: points / 2, y: 0)
    }

    /// The two tiles' frames as they show now, transforms included.
    var tileFrames: [CGRect] { tiles.map(\.frame) }

    /// A pinch spreading the split apart (`SideTabsCombine`): at `progress` 1 the right icon
    /// stands on the row below, in a tab's tile place, and the left one in its row's; past 1 the
    /// right one keeps going (the caller rubber-bands it). 0 puts both back.
    func setSeparation(_ progress: CGFloat, rowHeight: CGFloat) {
        let step = (side + Self.joint) / 2
        let along = min(max(progress, 0), 1)
        tiles[0].transform = CGAffineTransform(translationX: step * along, y: 0)
        tiles[1].transform = CGAffineTransform(translationX: -step * along, y: rowHeight * max(progress, 0))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (half, tile) in tiles.enumerated() {
            let transform = tile.transform
            tile.transform = .identity
            tile.frame = CGRect(x: CGFloat(half) * (side + Self.joint), y: (bounds.height - side) / 2, width: side, height: side)
            tile.transform = transform
        }
    }
}

/// A sidebar row that follows the sidebar's width (`SideTabsViewController.visibleWidth`).
protocol SideRowWidthFollowing: AnyObject {
    func setVisibleWidth(_ width: CGFloat)
}

extension SideTabCell: SideRowWidthFollowing {}

/// A split in the sidebar: one row, as tall as any row (owner, 2026-12-01: "the side view tabs
/// should also only take the same space as a single tab"), built as the strip's split: the two
/// sites' icons side by side, joined, then the focused half's title and one close button that
/// closes the split. Each half still closes from the row's menu. As `SideTabCell`, the row is as
/// wide as the titled sidebar and the sidebar clips it, so the rail shows the joined icons alone.
final class SplitSideCell: UICollectionViewCell, SideRowWidthFollowing, TabDragHeldCell {
    static let reuseID = "SplitSideCell"
    var actions: SplitEntryActions?

    private let mark = UIView()
    private let icons = SplitIcons(side: SplitSideCell.tileSize, iconSide: SplitSideCell.iconSize)
    private let title = UILabel()
    private lazy var closeButton = SplitEntryLook.closeSplitButton(textStyle: .footnote) { [weak self] in self?.actions?.closeSplit() }
    var closeControls: [UIView] { [closeButton] }
    private var split: TabListSplit?
    private var isPrivate = false
    private var visibleWidth = SideTabMetrics.rail
    /// A pinch has spread the row past the line: letting go separates it (`setSeparateArmed`).
    private(set) var isSeparateArmed = false
    /// Where the right tab's row will be once the pinch lets go: the plate's outline, parted
    /// from the row onto the row below.
    private let partedPlate = CAShapeLayer()
    /// Two icons and their joint stand inside the rail's plate with room around them, so the
    /// plate shows as the row's (design review, 2026-12-01: at 22 pt they filled the rail). The
    /// strip's joined icons' size.
    static let tileSize: CGFloat = 18
    static let iconSize: CGFloat = 14

    override init(frame: CGRect) {
        super.init(frame: frame)
        mark.layer.cornerRadius = Radius.large
        mark.layer.cornerCurve = .continuous
        mark.isUserInteractionEnabled = false
        contentView.addSubview(mark)
        contentView.addSubview(icons)
        partedPlate.fillColor = UIColor.clear.cgColor
        partedPlate.lineWidth = 1.5
        partedPlate.lineDashPattern = [3, 2]
        partedPlate.opacity = 0
        contentView.layer.addSublayer(partedPlate)
        title.font = UIFont.preferredFont(forTextStyle: .subheadline)
        title.adjustsFontForContentSizeCategory = true
        title.maximumContentSizeCategory = .extraExtraExtraLarge
        title.lineBreakMode = .byTruncatingTail
        contentView.addSubview(title)
        Pointer.highlight(self, .rounded(Radius.large))
        // As a tab's ×: it stops growing at the largest standard size.
        SideTabMetrics.capCloseGlyph(of: closeButton)
        contentView.addSubview(closeButton)
        isAccessibilityElement = true
        accessibilityIdentifier = "sideSplit"
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (cell: SplitSideCell, _) in cell.resolveBorder() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        split = nil
        isSeparateArmed = false
        setSeparation(0)
        partedPlate.removeAllAnimations()
        partedPlate.opacity = 0
    }

    /// Where the two icons stand now (a pinch may have moved them), in `view`'s coordinates.
    func iconFrames(in view: UIView) -> (left: CGRect, right: CGRect) {
        let frames = icons.tileFrames
        return (icons.convert(frames[0], to: view), icons.convert(frames[1], to: view))
    }

    /// A pinch spreading this row apart: the right icon follows toward the row below
    /// (`SplitIcons.setSeparation`); 0 puts it back.
    func setSeparation(_ progress: CGFloat) {
        separation = progress
        icons.setSeparation(progress, rowHeight: bounds.height)
        updateZPosition()
    }

    /// How far the pinch has spread the row (`setSeparation`).
    private var separation: CGFloat = 0

    /// Above the rows below while its icon crosses them, or its parted plate shows there.
    private func updateZPosition() {
        layer.zPosition = separation > 0 || isSeparateArmed ? 1 : 0
    }

    /// The pinch crossed the line (or came back over it): armed, the plate's outline parts from
    /// the row onto the row below, where the right tab's own row will stand, so the row says what
    /// letting go does before the fingers lift. A fade only, so Reduce Motion keeps it.
    func setSeparateArmed(_ armed: Bool) {
        guard armed != isSeparateArmed else { return }
        isSeparateArmed = armed
        layoutPartedPlate()
        updateZPosition()
        // The layer's own implicit fade, as the combine's slot.
        partedPlate.opacity = armed ? 1 : 0
    }

    private func layoutPartedPlate() {
        let below = contentView.sideRowPlaced(
            SideTabMetrics.markFrame(rowHeight: contentView.bounds.height, visibleWidth: visibleWidth)
        ).offsetBy(dx: 0, dy: contentView.bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        partedPlate.path = UIBezierPath(roundedRect: below, cornerRadius: Radius.large).cgPath
        CATransaction.commit()
    }

    func configure(
        split: TabListSplit, left: TabGalleryItem, right: TabGalleryItem, visibleWidth: CGFloat, icons source: any SideTabsDataSource
    ) {
        self.split = split
        isPrivate = left.isPrivate
        let focused = split.focused == 1 ? right : left
        title.text = focused.compactTitle
        title.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(split.isOnScreen ? .semibold : .regular)
        title.textColor = Palette.textPrimary
        icons.show(split: split, left: left, right: right, from: source)
        UIView.performWithoutAnimation {
            applyMark()
            setVisibleWidth(visibleWidth)
        }
        accessibilityLabel = TabListEntries.accessibilityLabel(left: left, right: right, isPrivate: left.isPrivate)
        accessibilityValue = TabListEntries.accessibilityValue(split, left: left, right: right)
        accessibilityTraits = split.isOnScreen ? [.button, .selected] : .button
        accessibilityCustomActions = SplitEntryLook.customActions(left: left, right: right) { [weak self] in self?.actions }
        setNeedsLayout()
    }

    private func applyMark() {
        if split?.isOnScreen == true {
            mark.backgroundColor = isPrivate ? Palette.pineLifted : Palette.pressed
            mark.layer.borderWidth = TabPlateEdge.onScreen
        } else {
            // Not on screen: a plate that holds the two icons together, so the pair reads as one
            // row in the rail too.
            mark.backgroundColor = isPrivate ? Palette.privateTabPlate : Palette.tabPlate
            mark.layer.borderWidth = TabPlateEdge.hairline
        }
        resolveBorder()
    }

    private func resolveBorder() {
        // Parked, the tabs' stronger hairline: with a plate's own edge the pair's plate read too
        // faint on light paper to hold the two icons as one row (design review).
        let color = split?.isOnScreen == true ? Palette.accentOnGlass : StripLook.hairline
        mark.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
        partedPlate.strokeColor = Palette.accentOnGlass.resolvedColor(with: traitCollection).cgColor
    }

    func setVisibleWidth(_ width: CGFloat) {
        visibleWidth = width
        mark.frame = contentView.sideRowPlaced(SideTabMetrics.markFrame(rowHeight: contentView.bounds.height, visibleWidth: width))
        let alpha = SideTabMetrics.titleAlpha(visibleWidth: width)
        title.alpha = alpha
        closeButton.alpha = alpha
        closeButton.isUserInteractionEnabled = alpha > 0.5
    }

    /// A tap on the row focuses the half used last (owner, 2026-12-01): nothing to read.
    func takeTouchedHalf() -> Int? { nil }

    /// Where VoiceOver and UI tests touch the row: its icons, which show in the rail too.
    override var accessibilityActivationPoint: CGPoint {
        get { UIAccessibility.convertToScreenCoordinates(icons.frame, in: self).center }
        set {}
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        // Laid out left to right, then placed for the writing direction (mirrored in right-to-left;
        // the two icons keep the panes' order).
        mark.frame = contentView.sideRowPlaced(SideTabMetrics.markFrame(rowHeight: bounds.height, visibleWidth: visibleWidth))
        let rail = SideTabMetrics.rail
        icons.frame = contentView.sideRowPlaced(CGRect(
            x: ((rail - icons.width) / 2).rounded(), y: ((bounds.height - icons.height) / 2).rounded(),
            width: icons.width, height: icons.height
        ))
        let closeSize = Metrics.tapTarget
        let closeX = bounds.width - closeSize - SideTabMetrics.markInset.width
        closeButton.frame = contentView.sideRowPlaced(CGRect(x: closeX, y: (bounds.height - closeSize) / 2, width: closeSize, height: closeSize))
        title.frame = contentView.sideRowPlaced(CGRect(x: rail, y: 0, width: max(0, closeX - rail), height: bounds.height))
        if isSeparateArmed { layoutPartedPlate() }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
#endif

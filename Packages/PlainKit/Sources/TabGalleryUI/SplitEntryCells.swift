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

enum SplitEntryLook {
    /// Each half closes its own tab, focused or not.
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

    static func closeSplitButton(textStyle: UIFont.TextStyle, action: @escaping () -> Void) -> UIButton {
        let button = closeButton(textStyle: textStyle, action: action)
        button.accessibilityLabel = String(localized: "Close Split")
        button.accessibilityIdentifier = "splitEntry.closeButton"
        return button
    }

    /// The half without the focus steps back while the split is on screen. In dark the step is
    /// smaller: a dimmed tile's letter fades into a dark plate much sooner.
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

    /// Close Other Tabs keeps both halves.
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

/// A split in the row, one tab's width: the two sites' icons joined, then the focused half's title,
/// and on screen one close button that closes the split. A tap shows the split with the half used
/// last focused.
final class SplitStripCell: UICollectionViewCell, TabDragHeldCell, StripDividing {
    static let reuseID = "SplitStripCell"
    var actions: SplitEntryActions?

    private let highlight = UIView()
    private let leadingDivider = StripLook.makeDivider()
    /// Parked, a small plate under the two icons ties them into one mark. On screen the entry's own
    /// plate holds them.
    private let iconPlate = UIView()
    private let icons = SplitIcons(side: SplitStripCell.tileSize, iconSide: SplitStripCell.iconSize)
    private let title = UILabel()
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
    private static let iconPlateInset: CGFloat = 3

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The divider sits in the gap, outside the cell; the entry's own content clips to it, so an
        // entry growing in from no width shows nothing past its edge.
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
    /// points. 0 puts them back.
    func setSeparation(_ spread: CGFloat) {
        icons.setParting(spread)
        let progress = min(1, max(0, spread / CGFloat(FixedChoices.sidebarSeparateTravel)))
        title.alpha = 1 - progress
        parting = progress
        applyIconPlateAlpha()
    }

    /// How far a pinch has parted the icons (0 to 1), and how much of them the row's cut edge
    /// leaves.
    private var parting: CGFloat = 0
    private var edgeFade: CGFloat = 1

    private func applyIconPlateAlpha() {
        iconPlate.alpha = split?.isOnScreen == true ? 0 : (1 - parting) * edgeFade
    }

    func setEdgeFade(_ alpha: CGFloat) {
        guard alpha != edgeFade else { return }
        edgeFade = alpha
        icons.alpha = alpha
        applyIconPlateAlpha()
    }

    var edgeIconFrame: CGRect { iconPlate.frame }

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
        // A plate's own edge nearly vanishes around the joined icons on the light band.
        iconPlate.layer.borderColor = StripLook.hairline.resolvedColor(with: traitCollection).cgColor
    }

    /// A tap on the entry focuses the half used last.
    func takeTouchedHalf() -> Int? { nil }

    /// As a tab's tile and title (`StripTabContent`), the joined icons standing for the tile;
    /// mirrored in right to left.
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

    static func titleFont(onScreen: Bool, compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        StripLook.font(.footnote, compatibleWith: traits).withWeight(onScreen ? .semibold : .regular)
    }

    /// The widest the title can be in an entry of `bounds`.
    static func titleRoom(in bounds: CGRect, closeWidth: CGFloat) -> CGFloat {
        StripTabContent.titleRoom(in: bounds, closeWidth: closeWidth, tile: tileSize * 2 + SplitIcons.joint)
    }

    /// Where the right icon of an entry of `bounds` showing `focused`'s title stands: a combine's
    /// drop lands there before the entry's cell has laid out.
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

    func refitTitle() {
        guard titleBinding.fit(animated: true) else { return }
        setNeedsLayout()
        if window != nil {
            Motion.animate(Motion.quick) { self.layoutIfNeeded() }
        }
    }
}

/// A split's two site icons side by side: the left pane's, then the right one's (in either writing
/// direction, as the panes).
final class SplitIcons: UIView {
    private let tiles: [SiteIconView]
    private let side: CGFloat
    static let joint: CGFloat = 2

    init(side: CGFloat, iconSide: CGFloat) {
        self.side = side
        tiles = [0, 1].map { _ in SiteIconView(side: side, iconSide: iconSide) }
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        for tile in tiles { addSubview(tile) }
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (icons: SplitIcons, _) in icons.applyAlpha() }
    }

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

    /// The two icons `points` apart beyond their joint, each moving half; 0 joins them again.
    func setParting(_ points: CGFloat) {
        tiles[0].transform = CGAffineTransform(translationX: -points / 2, y: 0)
        tiles[1].transform = CGAffineTransform(translationX: points / 2, y: 0)
    }

    /// The two tiles' frames as they show now, transforms included.
    var tileFrames: [CGRect] { tiles.map(\.frame) }

    /// A pinch spreading the split apart: at `progress` 1 the right icon stands on the row below,
    /// in a tab's tile place, and the left one in its row's; past 1 the right one keeps going. 0
    /// puts both back.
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

protocol SideRowWidthFollowing: AnyObject {
    func setVisibleWidth(_ width: CGFloat)
}

extension SideTabCell: SideRowWidthFollowing {}

/// A split in the sidebar: one row, as tall as any row, built as the strip's split. As
/// `SideTabCell`, the row is as wide as the titled sidebar and the sidebar clips it, so the rail
/// shows the joined icons alone.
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
    private(set) var isSeparateArmed = false
    /// Where the right tab's row will be once the pinch lets go: an outline on the row below.
    private let partedPlate = CAShapeLayer()
    /// Two icons and their joint stand inside the rail's plate with room around them, so the plate
    /// shows as the row's.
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

    func iconFrames(in view: UIView) -> (left: CGRect, right: CGRect) {
        let frames = icons.tileFrames
        return (icons.convert(frames[0], to: view), icons.convert(frames[1], to: view))
    }

    func setSeparation(_ progress: CGFloat) {
        separation = progress
        icons.setSeparation(progress, rowHeight: bounds.height)
        updateZPosition()
    }

    private var separation: CGFloat = 0

    private func updateZPosition() {
        layer.zPosition = separation > 0 || isSeparateArmed ? 1 : 0
    }

    /// Armed, the plate's outline parts onto the row below, where the right tab's own row will
    /// stand. A fade only, so Reduce Motion keeps it.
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
            mark.backgroundColor = isPrivate ? Palette.coalLifted : Palette.pressed
            mark.layer.borderWidth = TabPlateEdge.onScreen
        } else {
            // A plate that holds the two icons together, so the pair reads as one row in the rail
            // too.
            mark.backgroundColor = isPrivate ? Palette.privateTabPlate : Palette.tabPlate
            mark.layer.borderWidth = TabPlateEdge.hairline
        }
        resolveBorder()
    }

    private func resolveBorder() {
        // Parked, the tabs' stronger hairline: a plate's own edge is too faint on light paper.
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

    /// A tap on the row focuses the half used last.
    func takeTouchedHalf() -> Int? { nil }

    /// Where VoiceOver and UI tests touch the row: its icons, which show in the rail too.
    override var accessibilityActivationPoint: CGPoint {
        get { UIAccessibility.convertToScreenCoordinates(icons.frame, in: self).center }
        set {}
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        // Placed for the writing direction; the two icons keep the panes' order.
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

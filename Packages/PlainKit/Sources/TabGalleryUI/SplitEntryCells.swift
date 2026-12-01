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

    /// A half's opacity: the half without the focus steps back while the split is on screen, the
    /// same language as the dim over the unfocused pane. Off screen neither half is ahead.
    static func alpha(half: Int, of split: TabListSplit) -> CGFloat {
        split.isOnScreen && split.focused != half ? FixedChoices.splitEntryUnfocusedAlpha : 1
    }

    /// A half's close button: the unfocused half's a step stronger than its tile and title, so it
    /// reads as working.
    static func closeAlpha(half: Int, of split: TabListSplit) -> CGFloat {
        split.isOnScreen && split.focused != half ? FixedChoices.splitEntryUnfocusedCloseAlpha : 1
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

/// A split in the row: as wide as two tabs, the left pane's tile and title, a hairline, the right
/// pane's. On screen it is the one lifted plate, ringed in Lagoon around both halves, and the half
/// without the focus steps back; each half has its own close button, dimmed with its half. Parked,
/// it is flat on the band like any tab not on screen (docs/research/tab-model-2026-11-30.md, 1.3.6).
final class SplitStripCell: UICollectionViewCell, TabDragHeldCell, StripDividing {
    static let reuseID = "SplitStripCell"
    var actions: SplitEntryActions?

    private let highlight = UIView()
    private let divider = UIView()
    private let leadingDivider = StripLook.makeDivider()
    private let tiles = [0, 1].map { _ in
        SiteIconView(side: SplitStripCell.tileSize, iconSide: SplitStripCell.iconSize)
    }
    private let titles = [UILabel(), UILabel()]
    private lazy var closeButtons = [0, 1].map { half in
        SplitEntryLook.closeButton(textStyle: .caption2) { [weak self] in self?.actions?.closeHalf(half) }
    }
    var closeControls: [UIView] { closeButtons }
    private var split: TabListSplit?
    private var isPrivate = false
    var showsLeadingDivider = false {
        didSet { leadingDivider.alpha = showsLeadingDivider ? 1 : 0 }
    }
    /// The half the last touch went down on; the strip reads it once when the entry is tapped.
    private var touchedHalf: Int?
    private static let tileSize: CGFloat = 22
    private static let iconSize: CGFloat = 16

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The divider before the entry sits in the gap, outside the cell; the entry's own content
        // clips to it, so an entry growing in from no width shows nothing past its edge.
        addSubview(leadingDivider)
        contentView.clipsToBounds = true
        highlight.layer.cornerRadius = Radius.large
        highlight.layer.cornerCurve = .continuous
        contentView.addSubview(highlight)
        divider.backgroundColor = Palette.tabPlateEdge
        divider.isUserInteractionEnabled = false
        contentView.addSubview(divider)
        for half in 0...1 {
            contentView.addSubview(tiles[half])
            titles[half].font = UIFont.preferredFont(forTextStyle: .footnote)
            titles[half].lineBreakMode = .byTruncatingTail
            contentView.addSubview(titles[half])
        }
        for button in closeButtons { contentView.addSubview(button) }
        Pointer.highlight(self, .rounded(Radius.large))
        isAccessibilityElement = true
        accessibilityIdentifier = "stripSplit"
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: SplitStripCell, _) in cell.resolveBorder() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        split = nil
        touchedHalf = nil
        showsLeadingDivider = false
    }

    /// A press on a parked split shows a faint plate under both halves.
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue, split?.isOnScreen == false else { return }
            highlight.backgroundColor = isHighlighted ? (isPrivate ? Palette.privateTabPlate : Palette.tabPlate) : .clear
        }
    }

    func configure(split: TabListSplit, left: TabGalleryItem, right: TabGalleryItem, icons: any SideTabsDataSource) {
        let sameSplit = self.split?.id == split.id
        let wasOnScreen = self.split?.isOnScreen
        let oldFocus = self.split?.focused
        self.split = split
        isPrivate = left.isPrivate
        let items = [left, right]
        for half in 0...1 {
            titles[half].text = items[half].compactTitle
            let leads = split.isOnScreen && split.focused == half
            titles[half].font = UIFont.preferredFont(forTextStyle: .footnote).withWeight(leads ? .semibold : .regular)
            titles[half].textColor = split.isOnScreen
                ? Palette.textPrimary : (left.isPrivate ? Palette.privateInactiveTitle : Palette.textSecondary)
            tiles[half].show(items[half], from: icons)
        }
        let changes = {
            self.highlight.backgroundColor = split.isOnScreen ? StripLook.plateFill(private: left.isPrivate) : .clear
            self.highlight.layer.borderWidth = split.isOnScreen ? TabPlateEdge.onScreen : 0
            for half in 0...1 {
                let alpha = SplitEntryLook.alpha(half: half, of: split)
                self.tiles[half].alpha = alpha
                self.titles[half].alpha = alpha
                self.closeButtons[half].alpha = split.isOnScreen ? SplitEntryLook.closeAlpha(half: half, of: split) : 0
            }
            self.divider.alpha = split.isOnScreen ? 1 : 0.6
        }
        // The emphasis fades from one half to the other; nothing moves.
        if sameSplit, wasOnScreen != split.isOnScreen || oldFocus != split.focused, window != nil {
            Motion.animate(Motion.quick, changes: changes)
        } else {
            UIView.performWithoutAnimation(changes)
        }
        resolveBorder()
        for button in closeButtons { button.isHidden = !split.isOnScreen }
        accessibilityLabel = TabListEntries.accessibilityLabel(left: left, right: right, isPrivate: left.isPrivate)
        accessibilityValue = TabListEntries.accessibilityValue(split, left: left, right: right)
        accessibilityTraits = split.isOnScreen ? [.button, .selected] : .button
        accessibilityCustomActions = SplitEntryLook.customActions(left: left, right: right) { [weak self] in self?.actions }
        setNeedsLayout()
    }

    private func resolveBorder() {
        let color = split?.isOnScreen == true ? Palette.accentOnGlass : Palette.tabPlateEdge
        highlight.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
    }

    /// The half under the last touch, read once: a tap on the entry focuses the half it landed
    /// on. Nil for an activation without a touch (VoiceOver, the keyboard).
    func takeTouchedHalf() -> Int? {
        defer { touchedHalf = nil }
        return touchedHalf
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // The left pane's half is on the left in either writing direction (`layoutSubviews`).
        if let x = touches.first?.location(in: contentView).x { touchedHalf = x < contentView.bounds.midX ? 0 : 1 }
        super.touchesBegan(touches, with: event)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let rightToLeft = effectiveUserInterfaceLayoutDirection == .rightToLeft
        leadingDivider.frame = StripLook.dividerFrame(in: self.bounds, rightToLeft: rightToLeft)
        let visible = bounds.insetBy(dx: 0, dy: max(0, (bounds.height - TabStripViewController.tabHeight) / 2))
        highlight.frame = visible
        let halfWidth = bounds.width / 2
        divider.frame = CGRect(x: bounds.midX - TabPlateEdge.hairline / 2, y: visible.minY + 7, width: 1, height: max(0, visible.height - 14))
        let size = Self.tileSize
        for half in 0...1 {
            // The left pane's half is on the left in either writing direction: it mirrors the panes.
            let originX = half == 0 ? 0 : halfWidth
            let closeWidth: CGFloat = split?.isOnScreen == true ? Metrics.tapTarget : 0
            let tileX = rightToLeft ? originX + halfWidth - Spacing.s - size : originX + Spacing.s
            tiles[half].frame = CGRect(x: tileX, y: (bounds.height - size) / 2, width: size, height: size)
            closeButtons[half].frame = CGRect(
                x: rightToLeft ? originX : originX + halfWidth - closeWidth, y: 0, width: closeWidth, height: bounds.height
            )
            let trailingPad = max(closeWidth, Spacing.s)
            let titleWidth = max(0, halfWidth - Spacing.s - size - Spacing.s - trailingPad)
            let titleX = rightToLeft ? originX + trailingPad : tiles[half].frame.maxX + Spacing.s
            titles[half].frame = CGRect(x: titleX, y: 0, width: titleWidth, height: bounds.height)
            titles[half].textAlignment = rightToLeft ? .right : .left
            if !rightToLeft {
                // Each half's tile and title centered in it, as a tab's are (`StripTabContent`).
                let fitted = titles[half].sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: bounds.height)).width
                let frames = StripTabContent.frames(
                    in: CGRect(x: originX, y: 0, width: halfWidth, height: bounds.height), closeWidth: closeWidth,
                    titleWidth: fitted, tile: size
                )
                tiles[half].frame = frames.tile
                titles[half].frame = frames.title
            }
        }
    }
}

/// A sidebar row that follows the sidebar's width (`SideTabsViewController.visibleWidth`).
protocol SideRowWidthFollowing: AnyObject {
    func setVisibleWidth(_ width: CGFloat)
}

extension SideTabCell: SideRowWidthFollowing {}

/// A split in the sidebar: one row two tabs tall, the left pane's tab above the right one's, one
/// mark around both. As `SideTabCell`, the row is as wide as the titled sidebar and the sidebar
/// clips it, so the rail shows the two tiles alone.
final class SplitSideCell: UICollectionViewCell, SideRowWidthFollowing, TabDragHeldCell {
    static let reuseID = "SplitSideCell"
    var actions: SplitEntryActions?

    private let mark = UIView()
    private let tiles = [0, 1].map { _ in
        SiteIconView(side: SideTabMetrics.tileSize, iconSide: SideTabMetrics.iconSize)
    }
    private let titles = [UILabel(), UILabel()]
    private lazy var closeButtons = [0, 1].map { half in
        SplitEntryLook.closeButton(textStyle: .footnote) { [weak self] in self?.actions?.closeHalf(half) }
    }
    var closeControls: [UIView] { closeButtons }
    private var split: TabListSplit?
    private var isPrivate = false
    private var visibleWidth = SideTabMetrics.rail
    private var touchedHalf: Int?

    override init(frame: CGRect) {
        super.init(frame: frame)
        mark.layer.cornerRadius = Radius.large
        mark.layer.cornerCurve = .continuous
        mark.isUserInteractionEnabled = false
        contentView.addSubview(mark)
        for half in 0...1 {
            contentView.addSubview(tiles[half])
            titles[half].font = UIFont.preferredFont(forTextStyle: .subheadline)
            titles[half].adjustsFontForContentSizeCategory = true
            titles[half].maximumContentSizeCategory = .extraExtraExtraLarge
            titles[half].lineBreakMode = .byTruncatingTail
            contentView.addSubview(titles[half])
        }
        Pointer.highlight(self, .rounded(Radius.large))
        for button in closeButtons { contentView.addSubview(button) }
        isAccessibilityElement = true
        accessibilityIdentifier = "sideSplit"
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: SplitSideCell, _) in cell.resolveBorder() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        split = nil
        touchedHalf = nil
    }

    func configure(
        split: TabListSplit, left: TabGalleryItem, right: TabGalleryItem, visibleWidth: CGFloat, icons: any SideTabsDataSource
    ) {
        let sameSplit = self.split?.id == split.id
        let changed = self.split?.isOnScreen != split.isOnScreen || self.split?.focused != split.focused
        self.split = split
        isPrivate = left.isPrivate
        let items = [left, right]
        for half in 0...1 {
            titles[half].text = items[half].compactTitle
            let leads = split.isOnScreen && split.focused == half
            titles[half].font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(leads ? .semibold : .regular)
            titles[half].textColor = Palette.textPrimary
            tiles[half].show(items[half], from: icons)
        }
        let changes = {
            self.applyMark()
            for half in 0...1 { self.tiles[half].alpha = SplitEntryLook.alpha(half: half, of: split) }
            self.setVisibleWidth(visibleWidth)
        }
        if sameSplit, changed, window != nil {
            Motion.animate(Motion.quick, changes: changes)
        } else {
            UIView.performWithoutAnimation(changes)
        }
        accessibilityLabel = TabListEntries.accessibilityLabel(left: left, right: right, isPrivate: left.isPrivate)
        accessibilityValue = TabListEntries.accessibilityValue(split, left: left, right: right)
        accessibilityTraits = split.isOnScreen ? [.button, .selected] : .button
        accessibilityCustomActions = SplitEntryLook.customActions(left: left, right: right) { [weak self] in self?.actions }
        setNeedsLayout()
    }

    private func applyMark() {
        if split?.isOnScreen == true {
            mark.backgroundColor = Palette.pressed
            mark.layer.borderWidth = TabPlateEdge.onScreen
        } else {
            // Not on screen: a plate that holds the two tiles together, so the pair reads as one
            // row in the rail too.
            mark.backgroundColor = isPrivate ? Palette.privateTabPlate : Palette.tabPlate
            mark.layer.borderWidth = TabPlateEdge.hairline
        }
        mark.alpha = 1
        resolveBorder()
    }

    private func resolveBorder() {
        let color = split?.isOnScreen == true ? Palette.accentOnGlass : Palette.tabPlateEdge
        mark.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
    }

    func setVisibleWidth(_ width: CGFloat) {
        visibleWidth = width
        mark.frame = SideTabMetrics.markFrame(rowHeight: contentView.bounds.height, visibleWidth: width)
        let alpha = SideTabMetrics.titleAlpha(visibleWidth: width)
        for half in 0...1 {
            let halfAlpha = alpha * (split.map { SplitEntryLook.alpha(half: half, of: $0) } ?? 1)
            titles[half].alpha = halfAlpha
            // Each half has its close, as every row has one (`SideTabCell`), stepped back with its half.
            closeButtons[half].alpha = alpha * (split.map { SplitEntryLook.closeAlpha(half: half, of: $0) } ?? 1)
            closeButtons[half].isUserInteractionEnabled = alpha > 0.5
        }
    }

    func takeTouchedHalf() -> Int? {
        defer { touchedHalf = nil }
        return touchedHalf
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let y = touches.first?.location(in: contentView).y { touchedHalf = y < contentView.bounds.midY ? 0 : 1 }
        super.touchesBegan(touches, with: event)
    }

    /// Where VoiceOver and UI tests touch the row: the focused half's tile, which shows in the
    /// rail too (as `SideTabCell`).
    override var accessibilityActivationPoint: CGPoint {
        get { UIAccessibility.convertToScreenCoordinates(tiles[split?.focused == 1 ? 1 : 0].frame, in: self).center }
        set {}
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let rowHeight = bounds.height / 2
        mark.frame = SideTabMetrics.markFrame(rowHeight: bounds.height, visibleWidth: visibleWidth)
        let closeSize = Metrics.tapTarget
        let closeX = bounds.width - closeSize - SideTabMetrics.markInset.width
        for half in 0...1 {
            let top = CGFloat(half) * rowHeight
            // The two tiles lean toward each other, so the pair reads as one thing in the rail.
            let lean: CGFloat = half == 0 ? Spacing.xxs : -Spacing.xxs
            tiles[half].frame = SideTabMetrics.tileFrame(rowHeight: rowHeight).offsetBy(dx: 0, dy: top + lean)
            // Each close keeps to its own half of the row (no lean), so the two targets never overlap.
            closeButtons[half].frame = CGRect(x: closeX, y: top + (rowHeight - closeSize) / 2, width: closeSize, height: closeSize)
            let titleX = SideTabMetrics.rail
            let titleEnd = closeX
            titles[half].frame = CGRect(x: titleX, y: top + lean, width: max(0, titleEnd - titleX), height: rowHeight)
        }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
#endif

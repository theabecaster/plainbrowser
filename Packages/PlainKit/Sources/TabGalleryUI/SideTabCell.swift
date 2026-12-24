#if canImport(UIKit)
import BrowserCore
import DesignSystem
import UIKit

/// The sidebar's row geometry, shared by its tab rows and its own rows (New Tab, Show Titles), so
/// every tile stands in one column and every label starts on one line.
enum SideTabMetrics {
    /// A row: one 44 pt target.
    static let rowHeight: CGFloat = Metrics.tapTarget
    /// A tab's tile.
    static let tileSize: CGFloat = 32
    /// The site icon inside the tile.
    static let iconSize: CGFloat = 20
    /// The selection mark's inset from the sidebar's edges and from the rows above and below.
    static let markInset = CGSize(width: Spacing.xs, height: Spacing.xxs)
    /// The rail's width: where the tiles' column ends and the titles begin.
    static var rail: CGFloat { SidebarState.rail.width }
    static var expanded: CGFloat { SidebarState.expanded.width }

    /// The tile's frame in a row of `height`.
    static func tileFrame(rowHeight height: CGFloat) -> CGRect {
        CGRect(x: (rail - tileSize) / 2, y: (height - tileSize) / 2, width: tileSize, height: tileSize)
    }

    /// The selection mark's frame while the sidebar shows `visibleWidth` of the row: it spans what
    /// shows, so the sidebar's clip never cuts its edge, from the rail to Expanded.
    static func markFrame(rowHeight height: CGFloat, visibleWidth: CGFloat) -> CGRect {
        let width = min(max(visibleWidth, rail), expanded)
        return CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: markInset.width, dy: markInset.height)
    }

    /// How far the titles and close buttons have come in (0 in the rail and over the first third
    /// of the way, 1 from four fifths): they fade in together once there is room for a few words,
    /// not as clipped fragments behind the edge, and are gone before the rail closes over them.
    static func titleAlpha(visibleWidth: CGFloat) -> CGFloat {
        let progress = (visibleWidth - rail) / max(1, expanded - rail)
        return min(max((progress - 0.35) / 0.45, 0), 1)
    }

    /// `frame`, laid out from a row's left end, placed for the writing direction. The frames above
    /// read left to right; in right-to-left the sidebar stands on the right and its rail shows the
    /// rows' right end, so each row mirrors: the tile at the right end, the title to its left,
    /// the close button at the far end.
    static func placed(_ frame: CGRect, inRowWidth width: CGFloat, rightToLeft: Bool) -> CGRect {
        guard rightToLeft else { return frame }
        return CGRect(x: width - frame.maxX, y: frame.minY, width: frame.width, height: frame.height)
    }

    /// A row's ×: the footnote glyph, small, growing with the text size only up to the largest
    /// standard size, as the title (at an accessibility size it grew as tall as the row and
    /// crowded the title). Set now and again whenever the text size changes.
    static func capCloseGlyph(of button: UIButton) {
        func apply(_ button: UIButton) {
            let size = min(button.traitCollection.preferredContentSizeCategory, .extraExtraExtraLarge)
            let traits = UITraitCollection(preferredContentSizeCategory: size)
            let font = UIFont.preferredFont(forTextStyle: .footnote, compatibleWith: traits)
            let glyph = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(font: font, scale: .small))
            button.setImage(glyph, for: .normal)
        }
        apply(button)
        button.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (button: UIButton, _) in apply(button) }
    }
}

extension MenuPresence {
    /// A menu's end, once its dismissal has finished: until then the menu still holds the keys,
    /// and whatever waits for it (the browser taking the keys back, the Page Appearance offer)
    /// would find it still there.
    static func ended(_ token: AnyObject, after animator: (any UIContextMenuInteractionAnimating)?) {
        guard let animator else { return ended(token) }
        animator.addCompletion { MainActor.assumeIsolated { ended(token) } }
    }
}

extension UIView {
    /// A sidebar row's `frame` (left to right, in this row's coordinates) placed for the row's
    /// writing direction (`SideTabMetrics.placed`).
    func sideRowPlaced(_ frame: CGRect) -> CGRect {
        SideTabMetrics.placed(frame, inRowWidth: bounds.width, rightToLeft: effectiveUserInterfaceLayoutDirection == .rightToLeft)
    }
}

/// The words a tab's row or strip cell sets each time it is configured, looked up once: cells are
/// configured while the list scrolls. A change of language relaunches the app.
enum TabCellWords {
    static let closeTab = String(localized: "Close Tab")
    static let selected = String(localized: "Selected")
    static let inOtherPane = String(localized: "In other pane")

    /// "Private, <title>": the sentence is looked up once and each title put in its place.
    static func privateTab(_ title: String) -> String { privateFormat.replacingOccurrences(of: slot, with: title) }
    private static let slot = "\u{FFFC}"
    private static let privateFormat = String(localized: "Private, \(slot)")
}

/// One tab in the sidebar: its site icon on a tile, then its title and a close button. The cell is
/// always as wide as the expanded sidebar; the sidebar clips it, so the rail shows the tile alone
/// and a resize never lays a cell out again. Only the selection mark's width and the title's
/// opacity follow the sidebar's width (`setVisibleWidth`).
final class SideTabCell: UICollectionViewCell, TabDragHeldCell {
    static let reuseID = "SideTabCell"

    /// The close button was tapped.
    var onClose: (() -> Void)?
    /// VoiceOver's Split With: offer the tabs this one can become one split with. Nil where a
    /// split can't show.
    var onSplitWith: (() -> Void)? {
        didSet { updateAccessibilityActions() }
    }
    /// A dragged tab is onto this row and armed to combine (`setCombineArmed`).
    private(set) var isCombineArmed = false
    /// Where the dragged tab's icon will join: the trailing half of the split's joined icons.
    private let joinSlot = CAShapeLayer()

    private let mark = UIView()
    private let tile = SiteIconView(side: SideTabMetrics.tileSize, iconSide: SideTabMetrics.iconSize)
    private let titleLabel = UILabel()
    /// The title's text when it doesn't fit the row (`ShortTitleBinding`).
    private lazy var titleBinding = ShortTitleBinding(label: titleLabel)
    private let closeButton = UIButton(type: .system)
    var closeControls: [UIView] { [closeButton] }

    private enum Mark { case none, focused, otherPane }
    private var markState = Mark.none
    private var isPrivate = false
    private var visibleWidth = SideTabMetrics.rail
    /// The tab the cell shows: a change of its mark animates only for the same tab.
    private var shownID: UUID?

    override init(frame: CGRect) {
        super.init(frame: frame)
        mark.layer.cornerRadius = Radius.large
        mark.layer.cornerCurve = .continuous
        mark.alpha = 0
        mark.isUserInteractionEnabled = false
        contentView.addSubview(mark)
        contentView.addSubview(tile)
        joinSlot.fillColor = UIColor.clear.cgColor
        joinSlot.lineWidth = 1.5
        joinSlot.lineDashPattern = [3, 2]
        joinSlot.opacity = 0
        contentView.layer.addSublayer(joinSlot)

        titleLabel.font = UIFont.preferredFont(forTextStyle: .subheadline)
        titleLabel.adjustsFontForContentSizeCategory = true
        // The row is one 44 pt line: the title stops growing at the largest standard size.
        titleLabel.maximumContentSizeCategory = .extraExtraExtraLarge
        titleLabel.textColor = Palette.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)

        SideTabMetrics.capCloseGlyph(of: closeButton)
        closeButton.tintColor = Palette.textSecondary
        closeButton.accessibilityLabel = TabCellWords.closeTab
        closeButton.accessibilityIdentifier = "sideTab.close"
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)
        Pointer.highlight(closeButton, .circle)
        Pointer.highlight(self, .rounded(Radius.large))
        contentView.addSubview(closeButton)

        isAccessibilityElement = true
        accessibilityIdentifier = "sideTab"
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (cell: SideTabCell, _) in
            cell.resolveBorder()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
        tile.transform = .identity
        isCombineArmed = false
        joinSlot.opacity = 0
    }

    /// Shows `item`. `isFocused`: the focused pane shows it (the Lagoon mark); `isInOtherPane`: the
    /// split's other pane does (a quiet outline); `visibleWidth`: how much of the row the sidebar
    /// shows now.
    func configure(
        item: TabGalleryItem, isFocused: Bool, isInOtherPane: Bool, visibleWidth: CGFloat, icons: any SideTabsDataSource,
        shortTitles: ShortTitles? = nil
    ) {
        let sameTab = shownID == item.id
        shownID = item.id
        titleLabel.font = UIFont.preferredFont(forTextStyle: .subheadline).withWeight(isFocused ? .semibold : .regular)
        titleBinding.show(
            full: item.compactTitle, title: item.title, url: item.url, isPrivate: item.isPrivate, shortTitles: shortTitles
        )
        tile.show(item, from: icons)

        let state: Mark = isFocused ? .focused : (isInOtherPane ? .otherPane : .none)
        let wasPrivate = isPrivate
        isPrivate = item.isPrivate
        if state != markState || wasPrivate != isPrivate || !sameTab {
            let changes = {
                self.markState = state
                self.applyMark()
            }
            // The mark fades from the tab left to the tab chosen; nothing moves.
            if sameTab, window != nil {
                Motion.fade([mark.layer], on: Motion.quickSpring, changes: changes)
            } else {
                Motion.fade([mark.layer], on: Motion.quickSpring, animated: false, changes: changes)
            }
        }
        setVisibleWidth(visibleWidth)

        accessibilityLabel = item.displayTitle
        accessibilityValue = isFocused ? TabCellWords.selected : (isInOtherPane ? TabCellWords.inOtherPane : nil)
        accessibilityTraits = isFocused ? [.button, .selected] : .button
        updateAccessibilityActions()
    }

    private func updateAccessibilityActions() {
        var actions = [
            UIAccessibilityCustomAction(name: TabCellWords.closeTab) { [weak self] _ in
                self?.onClose?()
                return true
            },
        ]
        // The drag onto another row, for VoiceOver and Switch Control (owner, 2026-12-02).
        if onSplitWith != nil {
            actions.append(UIAccessibilityCustomAction(name: String(localized: "Split with…")) { [weak self] _ in
                self?.onSplitWith?()
                return true
            })
        }
        accessibilityCustomActions = actions
    }

    // MARK: Combine (a dragged tab onto this row)

    /// The tile's place and size as the left half of a split's joined icons (`SplitSideCell`):
    /// armed, the tile moves there and the dragged tab's slot shows beside it, so the row
    /// previews the split it becomes and the drop lands where its icon will be.
    static func joinedTileFrames(rowHeight: CGFloat) -> (left: CGRect, right: CGRect) {
        let side = SplitSideCell.tileSize
        let width = side * 2 + SplitIcons.joint
        let x = ((SideTabMetrics.rail - width) / 2).rounded()
        let y = ((rowHeight - side) / 2).rounded()
        return (CGRect(x: x, y: y, width: side, height: side), CGRect(x: x + side + SplitIcons.joint, y: y, width: side, height: side))
    }

    /// Puts the tile where `frame` is (in the cell's coordinates), scaled to it, or home with nil:
    /// a split's icon handed to this row (`SideTabsCombine.separate`) springs home from there.
    func setTileStart(_ frame: CGRect?) {
        guard let frame else {
            tile.transform = .identity
            return
        }
        let home = sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: bounds.height))
        let scale = frame.width / home.width
        tile.transform = CGAffineTransform(translationX: frame.midX - home.midX, y: frame.midY - home.midY)
            .scaledBy(x: scale, y: scale)
    }

    /// `joinedTileFrames` placed in this row: in right-to-left the pair stands at the row's right
    /// end, still the left pane's icon first, as the panes.
    private var placedJoinedFrames: (left: CGRect, right: CGRect) {
        let frames = Self.joinedTileFrames(rowHeight: bounds.height)
        let pair = frames.left.union(frames.right)
        let shift = sideRowPlaced(pair).minX - pair.minX
        return (frames.left.offsetBy(dx: shift, dy: 0), frames.right.offsetBy(dx: shift, dy: 0))
    }

    /// Where the dragged tab lands in this row when it combines, in the cell's coordinates.
    var joinSlotFrame: CGRect { placedJoinedFrames.right }

    /// A dragged tab is onto this row and will combine on release: the row takes the on-screen
    /// mark's Lagoon edge, its tile steps into the left half of a split's joined icons and an
    /// empty slot shows where the dragged one will join. Under Reduce Motion it cross-fades.
    func setCombineArmed(_ armed: Bool) {
        guard armed != isCombineArmed else { return }
        isCombineArmed = armed
        let frames = placedJoinedFrames
        let home = sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: bounds.height))
        let scale = frames.left.width / home.width
        let joined = CGAffineTransform(translationX: frames.left.midX - home.midX, y: 0).scaledBy(x: scale, y: scale)
        joinSlot.path = UIBezierPath(roundedRect: frames.right, cornerRadius: Radius.small).cgPath
        let changes = {
            self.tile.transform = armed ? joined : .identity
            self.mark.alpha = armed ? 1 : (self.markState == .none ? SideTabMetrics.titleAlpha(visibleWidth: self.visibleWidth) : 1)
            self.mark.layer.borderWidth = armed ? TabPlateEdge.onScreen : self.restingBorderWidth
            self.resolveBorder()
        }
        // The slot fades with the layer's own implicit fade.
        joinSlot.opacity = armed ? 1 : 0
        Motion.animate(Motion.sidePaneArm, crossfading: contentView, changes: changes)
    }

    private var restingBorderWidth: CGFloat {
        switch markState {
        case .none: TabPlateEdge.hairline
        case .focused: TabPlateEdge.onScreen
        case .otherPane: TabPlateEdge.otherPane
        }
    }

    private func applyMark() {
        switch markState {
        case .none:
            // A tab not on screen: in the rail its tile is its shape; with titles, the row gets
            // a plate of its own (`setVisibleWidth` fades it in with the title).
            mark.backgroundColor = isPrivate ? Palette.privateTabPlate : Palette.tabPlate
            mark.layer.borderWidth = TabPlateEdge.hairline
            mark.alpha = SideTabMetrics.titleAlpha(visibleWidth: visibleWidth)
        case .focused:
            // The tab on screen: Lagoon, tinted with the pane ring's color around it.
            mark.backgroundColor = isPrivate ? Palette.pineLifted : Palette.pressed
            mark.layer.borderWidth = TabPlateEdge.onScreen
            mark.alpha = 1
        case .otherPane:
            mark.backgroundColor = .clear
            mark.layer.borderWidth = TabPlateEdge.otherPane
            mark.alpha = 1
        }
        resolveBorder()
    }

    private func resolveBorder() {
        let color: UIColor = switch markState {
        case _ where isCombineArmed: Palette.accentOnGlass
        case .focused: Palette.accentOnGlass
        case .otherPane: .separator
        case .none: Palette.tabPlateEdge
        }
        mark.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
        joinSlot.strokeColor = Palette.accentOnGlass.resolvedColor(with: traitCollection).cgColor
    }

    /// The sidebar shows `width` of the row now. Sets a frame and two opacities; inside an
    /// animation they follow the sidebar's spring.
    func setVisibleWidth(_ width: CGFloat) {
        visibleWidth = width
        mark.frame = contentView.sideRowPlaced(SideTabMetrics.markFrame(rowHeight: contentView.bounds.height, visibleWidth: width))
        let alpha = SideTabMetrics.titleAlpha(visibleWidth: width)
        if markState == .none, !isCombineArmed { mark.alpha = alpha }
        titleLabel.alpha = alpha
        closeButton.alpha = alpha
        // Behind the clip in the rail: no taps there.
        closeButton.isUserInteractionEnabled = alpha > 0.5
    }

    /// Where VoiceOver, Switch Control and UI tests touch the row: its tile, which shows in the
    /// rail too. The row is as wide as the titled sidebar, so its middle is under the page while
    /// the rail clips it, and a touch there went to the page.
    override var accessibilityActivationPoint: CGPoint {
        get {
            let tile = sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: bounds.height))
            return UIAccessibility.convertToScreenCoordinates(tile, in: self).center
        }
        set {}
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            // The tile gives under the finger.
            let scale: CGFloat = isHighlighted ? 0.92 : 1
            Motion.animate(Motion.quick) {
                self.tile.transform = CGAffineTransform(scaleX: scale, y: scale)
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        // Laid out left to right, then placed for the writing direction (mirrored in right-to-left).
        mark.frame = contentView.sideRowPlaced(SideTabMetrics.markFrame(rowHeight: bounds.height, visibleWidth: visibleWidth))
        let transform = tile.transform
        tile.transform = .identity
        tile.frame = contentView.sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: bounds.height))
        tile.transform = transform
        let closeSize = Metrics.tapTarget
        let close = CGRect(
            x: bounds.width - closeSize - SideTabMetrics.markInset.width, y: (bounds.height - closeSize) / 2,
            width: closeSize, height: closeSize
        )
        closeButton.frame = contentView.sideRowPlaced(close)
        let titleX = SideTabMetrics.rail
        titleLabel.frame = contentView.sideRowPlaced(CGRect(x: titleX, y: 0, width: max(0, close.minX - titleX), height: bounds.height))
        titleBinding.fit(animated: false)
    }

    /// A short title changed somewhere: the row refits, crossfading when its text changes.
    func refitTitle() {
        titleBinding.fit(animated: true)
    }
}

/// One of the sidebar's own rows (New Tab, Show Titles): a symbol where the tabs' tiles stand and
/// its name where their titles start, so it reads as a button in the rail and as a row in Expanded.
final class SideActionRow: UIControl {
    private let tile = UIView()
    private let symbol = UIImageView()
    private let label = UILabel()

    /// - Parameter prominent: the row's symbol sits on a Lagoon-tinted tile (New Tab).
    init(symbolName: String, title: String, prominent: Bool) {
        super.init(frame: .zero)
        tile.layer.cornerRadius = Radius.medium
        tile.layer.cornerCurve = .continuous
        tile.backgroundColor = prominent ? Palette.pressed : .clear
        tile.isUserInteractionEnabled = false
        addSubview(tile)
        symbol.contentMode = .center
        symbol.tintColor = prominent ? Palette.accentOnPaper : Palette.inkSecondary
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body, scale: prominent ? .medium : .small)
        // The row is one 44 pt line with a 32 pt tile, as a tab's: the glyph stops growing with
        // the title, at the largest standard size, so an accessibility size never runs it out of
        // its tile (the Large Content Viewer shows it big on a long press).
        symbol.maximumContentSizeCategory = .extraExtraExtraLarge
        tile.addSubview(symbol)
        label.font = UIFont.preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.maximumContentSizeCategory = .extraExtraExtraLarge
        // One line, cut at its end, as a tab's title.
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.textColor = prominent ? Palette.accentOnPaper : Palette.inkSecondary
        label.isUserInteractionEnabled = false
        addSubview(label)
        isAccessibilityElement = true
        accessibilityTraits = .button
        showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
        // A plain control sends no primary action of its own (only UIButton does): a touch that
        // ends inside is the row's action. Without this New Tab and Show Titles took no taps.
        addAction(UIAction { [weak self] _ in self?.sendActions(for: .primaryActionTriggered) }, for: .touchUpInside)
        set(symbolName: symbolName, title: title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Where a popover from the row points: its tile, which shows in the rail too.
    var anchor: UIView { tile }

    /// A long press offers this menu (New Tab: New Private Tab).
    var menu: UIMenu? {
        didSet { isContextMenuInteractionEnabled = menu != nil }
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let menu else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in menu })
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        MenuPresence.opened(configuration)
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        MenuPresence.ended(configuration, after: animator)
    }

    func set(symbolName: String, title: String) {
        symbol.image = UIImage(symbol: symbolName)
        label.text = title
        accessibilityLabel = title
        largeContentTitle = title
        largeContentImage = symbol.image
    }

    func setVisibleWidth(_ width: CGFloat) {
        label.alpha = SideTabMetrics.titleAlpha(visibleWidth: width)
    }

    /// A switch row (the sidebar's Private): on, its tile fills in Pine's ink with the glyph in ink,
    /// as the switcher's filled Private side, and the glyph takes its filled form, so on is told by
    /// shape too, not colour alone. VoiceOver hears a toggle button with its state.
    func setOn(_ on: Bool, symbolName: String, onSymbolName: String) {
        symbol.image = UIImage(symbol: on ? onSymbolName : symbolName)
        largeContentImage = symbol.image
        tile.backgroundColor = on ? Palette.privateSelection : .clear
        symbol.tintColor = on ? Palette.privateSelectionInk : Palette.inkSecondary
        // The toggle trait reads on or off from `.selected`.
        accessibilityTraits = on ? [.button, .toggleButton, .selected] : [.button, .toggleButton]
    }

    /// Where VoiceOver, Switch Control and UI tests touch the row: its tile, which shows in the
    /// rail too. The row is as wide as the titled sidebar, so its middle is under the page while
    /// the rail clips it, and a touch there went to the page.
    override var accessibilityActivationPoint: CGPoint {
        get {
            let tile = sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: bounds.height))
            return UIAccessibility.convertToScreenCoordinates(tile, in: self).center
        }
        set {}
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let scale: CGFloat = isHighlighted ? 0.92 : 1
            Motion.animate(Motion.quick) {
                self.tile.transform = CGAffineTransform(scaleX: scale, y: scale)
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let transform = tile.transform
        tile.transform = .identity
        tile.frame = sideRowPlaced(SideTabMetrics.tileFrame(rowHeight: bounds.height))
        tile.transform = transform
        symbol.frame = tile.bounds
        let x = SideTabMetrics.rail
        label.frame = sideRowPlaced(CGRect(x: x, y: 0, width: max(0, bounds.width - x - Spacing.m), height: bounds.height))
    }
}
#endif

#if canImport(UIKit)
private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
#endif

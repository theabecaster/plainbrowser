#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import SwiftUI
import UIKit

/// Tab Layout: Above. The row of tabs under the top bar's controls, on the bar's own glass band, as
/// Safari's Separate Tab Bar on the Duo's inner screen and on iPad (docs/research/tab-model-2026-11-30.md,
/// section 1): no surface of its own. The tabs share the row's whole width equally (a split two
/// shares), down to `FixedChoices.tabStripItemWidth`, and past that the row scrolls sideways; the
/// focused pane's tab is the one lifted plate, with its close button, the others flat on the band.
/// New Tab is the top bar's "+" right above the row, the one New Tab button on screen
/// (docs/research/new-tab.md). Tap a tab to show it, long press for Open in Other Pane and Close
/// Tab, drag to reorder. It shows one mode's tabs, the regular ones or the private ones, never
/// both: the tab switcher's Private | Tabs moves between them (docs/research/private-mode-edges.md,
/// revision 2: no switch on the row), and while private the band behind it is Coal. It tucks
/// under the band with the bar; the host moves it.
/// Two tabs side by side are one entry, as wide as two tabs (`SplitStripCell`,
/// docs/research/split-tab-entry.md): it stays while another tab is on screen, a tap brings the
/// split back, and its menu separates, swaps or closes its halves.
///
/// It reads the same `SideTabsDataSource` as the sidebar (the shell's `TabStore`), and never owns
/// tab state.
public final class TabStripViewController: UIViewController, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout,
    UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    let dataSource: any SideTabsDataSource
    private(set) var collectionView: UICollectionView!
    private(set) var diffable: UICollectionViewDiffableDataSource<Int, UUID>!
    /// The entries shown, by id: a tab's id, or a split's.
    private(set) var items: [UUID: TabListEntry] = [:]
    /// The tab a dragged tab is onto now, to become one split with it (`TabStripCombine`), and
    /// the drag's session, to check the finger is still on it when the dwell ends.
    var combineTarget: SidebarCombineTarget?
    var combineSession: (any UIDropSession)?
    /// The tab the last drag held, whole and as its icon alone (an armed combine holds the icon,
    /// `TabStripCombine`); each drag sets its own, and a combine's drop lets it go.
    var heldLanding: HeldTab?
    /// The drag's last x along the row and which way it last moved (1 right, -1 left).
    var combineLastX: CGFloat?
    var combineDirection: CGFloat = 0
    /// The split entry a pinch is spreading apart now (`TabStripCombine`).
    var separatePinch: SidebarSeparatePinch?
    var separatePinchGate: SeparatePinchGate?
    /// The next reload shows the entry holding `tab` in `old`'s place in one cross-fade, rather
    /// than `old` narrowing away and the new entry growing in: a combine or a separate in place.
    var crossfadeEntry: (old: UUID, tab: UUID)?
    /// Tabs the entries stand for: a split counts two, so the tabs' share of the row never changes
    /// when two tabs merge or separate.
    private var tabCount = 0
    /// The entry holding the focused pane's tab.
    private var focusedID: UUID?
    private var focusedTabID: UUID?
    private var otherID: UUID?
    private var flow: StripFlowLayout!
    /// Holds the tabs and fades the edge a scrolled tab leaves under, so a cut-off tab reads as
    /// "more this way" rather than a broken fragment.
    private let fade = UIView()
    /// A view, so a width change that moves (the side pane opening) moves the mask with the row; a
    /// bare layer's frame was at its end in the first frame and cut the tabs there (2026-12-22).
    private let fadeMaskView = StripMaskView()
    private var fadeMask: CAGradientLayer { fadeMaskView.gradient }
    private var fadedEdges: (leading: Bool, trailing: Bool) = (false, false) {
        didSet { showReloadCounts() }
    }
    private static let fadeLength: CGFloat = 40
    /// The closing tab is gone before its neighbour's frame reaches it, so two titles, outlines or
    /// ×s never overlap; design lead 2026-12-14.
    static let closingContentFade: TimeInterval = 0.35 * Motion.contentSpring.duration
    /// The clear room at a fading edge, under its "+N" chip: the chip's inset and a two-digit
    /// count's width.
    private static let countRoom: CGFloat = 32
    /// The focused tab has not been scrolled into view since the strip was laid out.
    private var needsFocusScroll = true

    private static let regularSection = 0
    /// A tab's visible height: Safari's compact tab.
    static let tabHeight: CGFloat = 30
    /// The tabs' touch height: their cells are a full 44 pt target, reaching 5 pt past the
    /// row's 34 pt above and below (`StripView`).
    static var touchHeight: CGFloat { Metrics.tapTarget }
    public static var touchOutset: CGFloat { max(0, (touchHeight - CGFloat(FixedChoices.tabStripHeight)) / 2) }
    /// The gap between two entries, and between a split's halves: the divider between two flat
    /// tabs sits in its middle.
    static let tabGap: CGFloat = Spacing.xs + Spacing.xxs
    /// The same at both ends: nothing follows the last tab since the mode switch left the strip.
    private static let sectionInset = UIEdgeInsets(top: 0, left: Spacing.xxs, bottom: 0, right: Spacing.xxs)
    /// The mode the tabs shown belong to.
    private var showsPrivate = false
    /// The entries' order as last shown, and whether anything has been shown yet: a reload that
    /// finds the same order, entries, focus and mode applies nothing (`reloadTabs`).
    private var shownOrder: [UUID] = []
    private var hasShownTabs = false
    /// The next reload configures every tab again, changed or not (a new text size).
    private var reconfiguresAll = false
    /// Reloads asked for and reloads applied, for tests and the strip's perf check (one action
    /// asks twice: the strip's own handler and the shell's tabs-changed pass).
    private(set) var reloadRequests = 0 {
        didSet { showReloadCounts() }
    }
    private(set) var reloadApplies = 0 {
        didSet { showReloadCounts() }
    }
    /// How many reloads swapped the whole list for the other mode's in a crossfade (tests: a close
    /// that keeps the window's mode never does).
    private(set) var modeSwaps = 0
    /// Unit tests only: called after an applied reload finishes.
    var onReloadCompletedForTests: (() -> Void)?
    #if DEBUG
    private struct WeakCell {
        weak var cell: UICollectionViewCell?
    }
    private var lastFadedClosingCells: [WeakCell] = []
    /// Unit tests only: the visible cells whose content faded ahead of the close spring on the last
    /// animated close reload.
    var lastFadedClosingCellsForTests: [UICollectionViewCell] {
        lastFadedClosingCells.compactMap(\.cell)
    }
    #endif

    /// Debug builds: the counts and the faded edges on the strip's view, for the UI tests
    /// (`StripCaptureTests`, `StripEdgeTests`). The view is a container, not an accessibility
    /// element, so VoiceOver never reads it.
    private func showReloadCounts() {
        #if DEBUG
        let edges = [fadedEdges.leading ? "leading" : nil, fadedEdges.trailing ? "trailing" : nil].compactMap { $0 }
        view.accessibilityValue = "reloads \(reloadApplies) of \(reloadRequests); faded \(edges.isEmpty ? "none" : edges.joined(separator: " "))"
        #endif
    }
    /// "+N" at an edge the tabs continue past: how many tabs are out of view that way. The edge
    /// fade alone did not say there were more (polish backlog).
    private let moreLeading = UILabel()
    private let moreTrailing = UILabel()
    private(set) var hiddenCounts = (leading: 0, trailing: 0)
    /// Entries before each entry, the last one the total: `tabPrefix[i]` entries come before
    /// entry `i`. A split is one entry, one tab's width (owner, 2026-12-01: "the tab bar tabs
    /// should also only take one tab space on the bar on top").
    private var tabPrefix: [Int] = [0]

    /// The tabs' width held after a close by ×, so the next tab slides under the finger
    /// (`holdWidths`); nil while the tabs share the row.
    private(set) var heldItemWidth: CGFloat?
    /// Ends the hold `FixedChoices.tabStripCloseHold` after the last × (touch).
    private var holdRelease: DispatchWorkItem?
    /// Ends the hold at a touch outside the row, on the window.
    private var outsideTouch: OutsideTouchRecognizer?
    /// A pointer is over the row: the hold lasts until it leaves.
    private var pointerInside = false
    /// The row's width the tabs' share was last worked out for.
    private var sharedWidth: CGFloat = 0
    /// The in-flight `Signposts.tabCloseMotion` interval, with a token per close so a second close
    /// retargets the first and an earlier completion never ends the newer close's interval.
    private struct CloseMotion {
        let id: UInt64
        let state: OSSignpostIntervalState
        var attachedToApply = false
    }
    private var closeMotion: CloseMotion?
    private var nextCloseMotionID: UInt64 = 0

    /// The row's look follows the window's mode: the band behind it is Coal while private
    /// (`TopBand.setPrivate`), and the tabs resolve their dark colors on it.
    public func setPrivate(_ isPrivate: Bool) {
        loadViewIfNeeded()
        view.setPrivateLook(isPrivate)
    }

    public init(dataSource: any SideTabsDataSource) {
        self.dataSource = dataSource
        super.init(nibName: nil, bundle: nil)
    }

    /// Short forms for the titles the tabs cut, the gallery's and the sidebar's own (one
    /// `ShortTitles` per window; docs/decisions.md, "Short tab titles"); nil shows every title
    /// cut. Set by the shell.
    public var shortTitles: ShortTitles? {
        didSet {
            if let shortTitleObserver { NotificationCenter.default.removeObserver(shortTitleObserver) }
            shortTitleObserver = shortTitles.map { titles in
                NotificationCenter.default.addObserver(forName: ShortTitles.didChange, object: titles, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.shortTitleRefresh.changed() }
                }
            }
        }
    }
    private var shortTitleObserver: (any NSObjectProtocol)?
    /// Refits the tabs' titles when a short title arrives, never under a finger (a scroll, a
    /// drag to reorder or combine, a separate pinch).
    private lazy var shortTitleRefresh = ShortTitleRefresh(isTouching: { [weak self] in
        guard let self, isViewLoaded else { return false }
        return collectionView.isTracking || collectionView.isDecelerating || collectionView.hasActiveDrag
            || combineTarget != nil || separatePinch != nil
    }) { [weak self] in
        guard let self, isViewLoaded else { return }
        for cell in collectionView.visibleCells {
            (cell as? TabStripCell)?.refitTitle()
            (cell as? SplitStripCell)?.refitTitle()
        }
    }

    isolated deinit {
        if let shortTitleObserver { NotificationCenter.default.removeObserver(shortTitleObserver) }
        if let closeMotion { Signposts.signposter.endInterval(Signposts.tabCloseMotion, closeMotion.state) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func loadView() {
        view = StripView()
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        // The close buttons' glyph takes its size from the traits.
        view.maximumContentSizeCategory = StripLook.largestText
        view.accessibilityIdentifier = "tabStrip"
        // No surface of its own: the tabs sit on the top bar's band (owner, 2026-11-30: "that
        // darker container shouldnt be there the tabs should be on the bar and thats it").
        view.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(pointerMoved(_:))))

        let layout = StripFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = Self.tabGap
        layout.minimumInteritemSpacing = Self.tabGap
        layout.sectionInset = Self.sectionInset
        layout.itemSize = CGSize(width: CGFloat(FixedChoices.tabStripItemWidth), height: Self.touchHeight)
        flow = layout
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.alwaysBounceHorizontal = true
        collectionView.delegate = self
        collectionView.dragDelegate = self
        collectionView.dropDelegate = self
        collectionView.dragInteractionEnabled = !TestIsolation.disablesMenuDrag
        collectionView.register(TabStripCell.self, forCellWithReuseIdentifier: TabStripCell.reuseID)
        collectionView.register(SplitStripCell.self, forCellWithReuseIdentifier: SplitStripCell.reuseID)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        fade.translatesAutoresizingMaskIntoConstraints = false
        fadeMask.startPoint = CGPoint(x: 0, y: 0.5)
        fadeMask.endPoint = CGPoint(x: 1, y: 0.5)
        // Solid until the first layout says which edges fade: a gradient with no colors hides all.
        fadeMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor]
        fade.mask = fadeMaskView
        view.addSubview(fade)
        fade.addSubview(collectionView)
        for label in [moreLeading, moreTrailing] {
            label.textColor = Palette.textPrimary
            label.backgroundColor = Palette.surface
            label.layer.cornerCurve = .continuous
            label.layer.masksToBounds = true
            label.layer.borderWidth = TabPlateEdge.hairline
            label.textAlignment = .center
            label.alpha = 0
            label.isUserInteractionEnabled = false
            // The strip scrolls for VoiceOver; the count is for the eye.
            label.isAccessibilityElement = false
            view.addSubview(label)
        }
        applyCountFont()
        // The view's own: private's look is set on it, not on the controller (`setPrivate`).
        view.registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { [weak self] (_: UIView, _) in self?.applyCountFont() }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (strip: TabStripViewController, previous) in
            strip.applyCountFont()
            // The first text size the strip learns (it joined a window) is no change: the tabs
            // were configured at it already, and a reload in that layout pass held their widths.
            guard previous.preferredContentSizeCategory != .unspecified else { return }
            // The new text size: every tab configured again (a reload of the same tabs would
            // otherwise skip it).
            strip.hasShownTabs = false
            strip.reconfiguresAll = true
            strip.reloadTabs()
        }

        // No Private | Tabs switch here (owner, 2026-11-28: keep the main interface plain): the
        // tab switcher's is the mode control; the strip lists the shown mode's tabs only.
        NSLayoutConstraint.activate([
            fade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            fade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            fade.topAnchor.constraint(equalTo: view.topAnchor, constant: -Self.touchOutset),
            fade.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: Self.touchOutset),
            collectionView.leadingAnchor.constraint(equalTo: fade.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: fade.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: fade.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: fade.bottomAnchor),
        ])

        diffable = UICollectionViewDiffableDataSource<Int, UUID>(collectionView: collectionView) { [weak self] collectionView, indexPath, id in
            if let self, case .split(let split, let left, let right) = items[id] {
                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: SplitStripCell.reuseID, for: indexPath)
                if let cell = cell as? SplitStripCell {
                    cell.configure(split: split, left: left, right: right, icons: dataSource, shortTitles: shortTitles)
                    cell.actions = splitActions(split)
                }
                return cell
            }
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TabStripCell.reuseID, for: indexPath)
            if let self, let cell = cell as? TabStripCell, case .tab(let item) = items[id] {
                cell.configure(
                    item: item, isFocused: id == focusedTabID, isInOtherPane: id == otherID && id != focusedTabID, icons: dataSource,
                    shortTitles: shortTitles
                )
                cell.onClose = { [weak self] in Motion.afterDebugCloseDelay { [weak self] in self?.closeHolding(id) } }
            }
            return cell
        }
        diffable.reorderingHandlers.canReorderItem = { _ in true }
        diffable.reorderingHandlers.didReorder = { [weak self] transaction in
            guard let self else { return }
            let moves = TabListReorder.moves(in: transaction)
            for move in moves {
                Signposts.signposter.emitEvent(Signposts.galleryReorder, "strip")
                dataSource.moveEntry(move.id, to: move.index)
            }
            // A held width belongs to the order it was held in.
            releaseHold(animated: false)
            // One drop for the landing, however many moves the transaction holds.
            if !moves.isEmpty { Haptic.drop.play(in: view) }
            // The list now shows the dragged order: the reload below compares with that, so a
            // move the store refused is put back.
            shownOrder = transaction.finalSnapshot.itemIdentifiers
            updateDividers()
            tabPrefix = shownOrder.reduce(into: [0]) { prefix, _ in prefix.append(prefix[prefix.count - 1] + 1) }
            // After the reorder has been committed: a snapshot applied inside this handler
            // raises in UIKit (a crash on TestFlight while dragging a tab in the strip).
            DispatchQueue.main.async { [weak self] in self?.reloadTabs() }
        }
        installSeparatePinch()
        reloadTabs()
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A new row width (a rotation, a fold, a side pane): the tabs share the new row at once.
        if heldItemWidth != nil, abs(view.bounds.width - sharedWidth) > 0.5 { releaseHold(animated: false) }
        updateItemWidth()
        collectionView.layoutIfNeeded()
        updateSnapInset()
        if fadeMaskView.frame != fade.bounds {
            fadeMaskView.frame = fade.bounds
            updateFade(force: true)
        } else {
            // The tabs' width may have changed (a tab opened or closed).
            updateFade(force: false)
        }
        layoutOverflowCue()
        updateOverflowCue()
        updateDividers()
        updateEdgeIcons()
        // The first layout with tabs: the focused one comes into view (a strip built while the
        // twentieth tab is on screen shows it, not the first).
        if needsFocusScroll, collectionView.bounds.width > 0, let focusedID, let indexPath = diffable.indexPath(for: focusedID) {
            needsFocusScroll = false
            collectionView.layoutIfNeeded()
            scrollToFocused(indexPath, animated: false)
        }
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateFade(force: false)
        updateOverflowCue()
        updateEdgeIcons()
    }

    /// A row that scrolls comes to rest with a whole entry at its leading edge, never a sliver of
    /// one or half a split (a cut plate read as a broken, empty tab; design review).
    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let stops = snapStops
        guard !stops.isEmpty else { return }
        targetContentOffset.pointee.x = snapped(targetContentOffset.pointee.x, to: stops)
    }

    /// The offsets that put an entry's start at the row's leading edge, where the row scrolls;
    /// empty otherwise (it fits). Every entry is one width, a split too, so entry `i` starts
    /// `tabPrefix[i]` steps in. Left to right only: in right to left the
    /// leading edge is the physical right, which these offsets don't measure from.
    private var snapStops: [CGFloat] {
        guard view.effectiveUserInterfaceLayoutDirection == .leftToRight,
              collectionView.contentSize.width > collectionView.bounds.width + 1 else { return [] }
        let step = flow.itemSize.width + Self.tabGap
        guard step > 0 else { return [] }
        return tabPrefix.dropLast().map { CGFloat($0) * step }
    }

    /// `x` on the nearest entry's offset, within the scroll range.
    private func snapped(_ x: CGFloat, to stops: [CGFloat]) -> CGFloat {
        let maxX = max(0, collectionView.contentSize.width + collectionView.contentInset.right - collectionView.bounds.width)
        let nearest = stops.min { abs($0 - x) < abs($1 - x) } ?? x
        return min(max(nearest, 0), maxX)
    }

    /// The end of the scroll range on an entry's offset too: a little clear band after the last
    /// tab, at most one entry's width, so the row can rest with an entry whole at either end.
    private func updateSnapInset() {
        var extra: CGFloat = 0
        let stops = snapStops
        if !stops.isEmpty {
            let maxX = collectionView.contentSize.width - collectionView.bounds.width
            extra = max(0, (stops.first { $0 >= maxX - 0.5 } ?? maxX) - maxX)
        }
        if abs(collectionView.contentInset.right - extra) > 0.5 { collectionView.contentInset.right = extra }
    }

    /// Scrolls the focused entry into view, centered as near as entry offsets allow, and whole: a
    /// split shown comes in with both halves.
    private func scrollToFocused(_ indexPath: IndexPath, animated: Bool) {
        guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return }
        updateSnapInset()
        let stops = snapStops
        guard !stops.isEmpty else {
            collectionView.scrollToItem(at: indexPath, at: .centeredHorizontally, animated: animated)
            return
        }
        let width = collectionView.bounds.width
        var x = snapped(frame.midX - width / 2, to: stops)
        if frame.maxX > x + width, let later = stops.first(where: { frame.maxX <= $0 + width }) { x = snapped(later, to: stops) }
        if frame.minX < x { x = snapped(stops.last { $0 <= frame.minX } ?? 0, to: stops) }
        collectionView.setContentOffset(CGPoint(x: x, y: collectionView.contentOffset.y), animated: animated)
    }

    /// Fades an edge only while tabs continue past it. Changes the mask's colors only when an
    /// edge flips, not per scroll frame.
    private func updateFade(force: Bool) {
        let width = fade.bounds.width
        guard width > 0 else { return }
        let offset = collectionView.contentOffset.x
        let edges = (leading: offset > 1, trailing: offset + width < collectionView.contentSize.width - 1)
        guard force || edges != fadedEdges else { return }
        fadedEdges = edges
        // A fading edge is clear first under its "+N" chip, then fades in: the cut tab's tile never
        // shows beside the chip (design review: the two read as one crowded cluster).
        let room = min(0.25, Self.countRoom / width)
        let stop = min(0.5, room + Self.fadeLength / width)
        let clear = UIColor.clear.cgColor
        let solid = UIColor.black.cgColor
        let leading = edges.leading ? clear : solid
        let trailing = edges.trailing ? clear : solid
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fadeMask.colors = [leading, leading, solid, solid, trailing, trailing]
        fadeMask.locations = [0, room, stop, 1 - stop, 1 - room, 1].map { NSNumber(value: Double($0)) }
        CATransaction.commit()
    }

    /// A tab the faded edge cuts showed a sliver of its icon beside the "+N" chip (flat tabs have
    /// no tile under their icons; design review, 2026-12-01). Each icon fades on its own as it
    /// nears a faded edge, gone before it reaches the clear room under the chip, so the chip
    /// stands alone there and the cut tab's title alone trails into the fade. Per scroll frame:
    /// a few rects for the cells in view.
    private func updateEdgeIcons() {
        guard let collectionView else { return }
        for case let cell as StripDividing in collectionView.visibleCells { applyEdgeFade(to: cell) }
    }

    private func applyEdgeFade(to cell: StripDividing) {
        let icon = cell.contentView.convert(cell.edgeIconFrame, to: fade)
        // The mask's edges, physical: left, then right (`updateFade`).
        cell.setEdgeFade(Self.edgeFade(icon: icon, width: fade.bounds.width, left: fadedEdges.leading, right: fadedEdges.trailing))
    }

    /// How much of an icon at `icon` (in the strip's coordinates) shows with the left or right edge
    /// faded: none while any of it is in the clear room under a chip, all once it is a fade's
    /// length clear of that room, linear between.
    static func edgeFade(icon: CGRect, width: CGFloat, left: Bool, right: Bool) -> CGFloat {
        var alpha: CGFloat = 1
        if left { alpha = min(alpha, (icon.minX - countRoom) / fadeLength) }
        if right { alpha = min(alpha, (width - countRoom - icon.maxX) / fadeLength) }
        return min(1, max(0, alpha))
    }

    /// The two counts sit in the faded edges, centered in the strip's height.
    private func layoutOverflowCue() {
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        for (label, atLeading) in [(moreLeading, true), (moreTrailing, false)] {
            // A small chip as tall as the caption and a little wider than its digits, just inside
            // the edge: on the faded tab's tile it reads as its own thing, not a smudge on it.
            let text = label.intrinsicContentSize
            let height = ceil(text.height) + Spacing.xxs * 2
            let width = max(height, ceil(text.width) + Spacing.s)
            let atLeft = atLeading != rtl
            let x = atLeft ? Spacing.xs : view.bounds.width - Spacing.xs - width
            label.frame = CGRect(x: x, y: ((view.bounds.height - height) / 2).rounded(), width: width, height: height)
            label.layer.cornerRadius = height / 2
        }
    }

    /// How many tabs are out of view past each edge, a tab the edge cuts included (a split counts
    /// its two halves, each on its own: a half the edge cuts counts, the half in view does not).
    /// Shown as "+N" in that edge's fade, which fades in and out with the count.
    private func updateOverflowCue() {
        // Only while the tabs scroll: otherwise every tab is in view.
        guard collectionView.bounds.width > 0, tabPrefix.count > 1,
              collectionView.contentSize.width > collectionView.bounds.width + 1 else { return setHiddenCounts((0, 0)) }
        // Arithmetic, not the layout: it runs per scroll frame and in scrolls the collection view
        // makes inside its own layout pass, where asking the layout held the tabs at their old
        // widths. Every entry is one width, a split too, so entry `j` starts `j` steps in; "+N"
        // counts entries, as the switcher's count does.
        let step = flow.itemSize.width + Self.tabGap
        guard step > 0 else { return }
        let start = Self.sectionInset.left
        // The visible range from the content's leading edge (the physical right in right to
        // left, where the leading count sits too, `layoutOverflowCue`).
        let bounds = collectionView.bounds
        let content = collectionView.contentSize.width
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let low = (rtl ? content - bounds.maxX : bounds.minX) - 0.5
        let high = (rtl ? content - bounds.minX : bounds.maxX) + 0.5
        let total = tabPrefix[tabPrefix.count - 1]
        var counts = (leading: 0, trailing: 0)
        for tab in 0..<total {
            let minX = start + CGFloat(tab) * step
            if minX < low {
                counts.leading = tab + 1
            } else if minX + flow.itemSize.width > high {
                counts.trailing = total - tab
                break
            }
        }
        setHiddenCounts(counts)
    }

    private func applyCountFont() {
        let size = StripLook.font(.caption2, compatibleWith: traitCollection).pointSize
        for label in [moreLeading, moreTrailing] {
            label.font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            label.layer.borderColor = Palette.tabPlateEdge.resolvedColor(with: view.traitCollection).cgColor
        }
    }

    private func setHiddenCounts(_ counts: (leading: Int, trailing: Int)) {
        guard counts != hiddenCounts else { return }
        let old = hiddenCounts
        hiddenCounts = counts
        for (label, count, was) in [(moreLeading, counts.leading, old.leading), (moreTrailing, counts.trailing, old.trailing)] {
            if count > 0, label.text != "+\(count)" {
                label.text = "+\(count)"
                layoutOverflowCue()
            }
            guard (count > 0) != (was > 0) else { continue }
            let changes = { label.alpha = count > 0 ? 1 : 0 }
            if view.window != nil { Motion.animate(Motion.quick, changes: changes) } else { changes() }
        }
    }

    /// The row's width for tabs: the strip's own, less the ends. From the strip's view, not the
    /// tabs': the tabs' view is laid out a pass later, so its bounds are still the old ones when
    /// the row has just changed width.
    private var laneWidth: CGFloat {
        view.bounds.width - (Self.sectionInset.left + Self.sectionInset.right)
    }

    /// One entry's share of the row: the whole row's width in equal units (a split one), never under
    /// `FixedChoices.tabStripItemWidth`, past which the row scrolls. No widest: one tab spans the
    /// row, as Safari's does (docs/research/tab-model-2026-11-30.md, 1.3.3).
    static func itemWidth(lane: CGFloat, tabs: Int) -> CGFloat {
        let count = CGFloat(max(1, tabs))
        let share = (lane - (count - 1) * tabGap) / count
        return floor(max(share, CGFloat(FixedChoices.tabStripItemWidth)))
    }

    /// The tabs share the row, unless a close by × holds their width (`holdWidths`).
    private func updateItemWidth() {
        let available = laneWidth
        guard available > 0 else { return }
        sharedWidth = view.bounds.width
        let width = heldItemWidth ?? Self.itemWidth(lane: available, tabs: tabCount)
        let size = CGSize(width: width, height: Self.touchHeight)
        guard flow.itemSize != size else { return }
        flow.itemSize = size
        // The sizes come from the delegate (`sizeForItemAt`), which the flow layout caches: a new
        // width with no change of tabs (a held width let go, a new row width) asks for them again.
        let context = UICollectionViewFlowLayoutInvalidationContext()
        context.invalidateFlowLayoutDelegateMetrics = true
        flow.invalidateLayout(with: context)
    }

    /// Every entry is one tab's width, a split too (owner, 2026-12-01), so every entry boundary
    /// stays on a whole step (`snapStops`, `updateOverflowCue`).
    public func collectionView(
        _ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        flow.itemSize
    }

    // MARK: Width hold after a close

    /// A close by × keeps the tabs' width, so the next tab slides under the finger and the next ×
    /// is where the last one was (Safari on the Mac; docs/research/tab-model-2026-11-30.md, 1.3.4).
    /// Not for the trailing entry or a split's half: the selection moves left, or the entry
    /// narrows, so no × would stay under the finger; those share the row at once.
    private func closeHolding(_ id: UUID) {
        guard let index = shownOrder.firstIndex(of: id), index < shownOrder.count - 1, case .tab = items[id] else {
            return close(id)
        }
        heldItemWidth = flow.itemSize.width
        scheduleHoldRelease()
        watchForOutsideTouch()
        close(id, holding: true)
        // The store may hand the screen to the closed tab's opener rather than its neighbour:
        // then no × is under the finger, and the row shares out at once.
        if shownOrder.indices.contains(index), focusedID != shownOrder[index] { releaseHold(animated: true) }
    }

    /// Off screen (removed with Tab Layout, or the window gone) the hold ends, and its watch on
    /// the window with it.
    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        releaseHold(animated: false)
    }

    override public func willMove(toParent parent: UIViewController?) {
        super.willMove(toParent: parent)
        if parent == nil { releaseHold(animated: false) }
    }

    /// The hold ends `FixedChoices.tabStripCloseHold` after the last × (each × starts it again),
    /// unless a pointer is over the row: then when it leaves.
    private func scheduleHoldRelease() {
        holdRelease?.cancel()
        let release = DispatchWorkItem { [weak self] in
            guard let self, !pointerInside else { return }
            releaseHold(animated: true)
        }
        holdRelease = release
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.tabStripCloseHold, execute: release)
    }

    private func watchForOutsideTouch() {
        guard outsideTouch == nil, let window = view.window else { return }
        let watch = OutsideTouchRecognizer(inside: view) { [weak self] in self?.releaseHold(animated: true) }
        window.addGestureRecognizer(watch)
        outsideTouch = watch
    }

    /// The tabs share the row again, in one spring (`Motion.quick`) when `animated`. `completion`,
    /// when given, runs once the spring finishes (or at once if no animation runs).
    func releaseHold(animated: Bool, completion: (() -> Void)? = nil) {
        holdRelease?.cancel()
        holdRelease = nil
        if let outsideTouch {
            outsideTouch.view?.removeGestureRecognizer(outsideTouch)
            self.outsideTouch = nil
        }
        guard heldItemWidth != nil else {
            completion?()
            return
        }
        heldItemWidth = nil
        guard animated, view.window != nil else {
            view.setNeedsLayout()
            completion?()
            return
        }
        Motion.animate(Motion.quick, crossfading: fade, changes: { [weak self] in
            guard let self else { return }
            updateItemWidth()
            collectionView.layoutIfNeeded()
            updateSnapInset()
        }, completion: Motion.ensured(Motion.quickSpring) { [weak self] in
            self?.updateFade(force: false)
            self?.updateOverflowCue()
            completion?()
        })
    }

    @objc private func pointerMoved(_ recognizer: UIHoverGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            pointerInside = true
        default:
            pointerInside = false
            releaseHold(animated: true)
        }
    }

    private func splitActions(_ split: TabListSplit) -> SplitEntryActions {
        SplitEntryActions(
            separate: { [weak self] in
                Haptic.selection.play()
                self?.separateInPlace(split.id)
            },
            swap: { [weak self] in
                Haptic.selection.play()
                self?.dataSource.swapSplit(split.id)
                self?.reloadTabs()
            },
            closeHalf: { [weak self] half in self?.close(half == 1 ? split.right : split.left) },
            closeSplit: { [weak self] in
                guard let self else { return }
                releaseHold(animated: false)
                let token = beginCloseMotion()
                Haptic.close.play()
                dataSource.closeSplit(split.id)
                finishCloseReload(token)
            }
        )
    }

    /// Reads the tabs again and shows what changed; the focused tab scrolls into view when the
    /// focus moved. A change of mode swaps the whole list in one crossfade: the other mode's tabs
    /// never slide in among these.
    public func reloadTabs() {
        reloadTabs(completion: nil)
    }

    func reloadTabs(completion: (() -> Void)?) {
        guard isViewLoaded else {
            completion?()
            return
        }
        reloadRequests += 1
        let modeChanged = dataSource.showsPrivate != showsPrivate
        // As the strip draws them: it shows no thumbnails, so a new one (taken of the tab just
        // left, at every switch) is no change here.
        let shown = dataSource.entries.map(Self.asDrawn)
        var next: [UUID: TabListEntry] = [:]
        for entry in shown { next[entry.id] = entry }
        let focusedTab = dataSource.focusedTabID
        let focused = focusedTab.flatMap { tab in shown.first { $0.contains(tab) }?.id }
        let other = dataSource.otherPaneTabID
        let order = shown.map(\.id)
        // One action reaches the strip twice (its own handler, then the shell's tabs-changed
        // pass): the second finds nothing new, and a snapshot of the same tabs is skipped.
        if hasShownTabs, !modeChanged, order == shownOrder, next == items, focusedTab == focusedTabID, other == otherID {
            Signposts.signposter.emitEvent(Signposts.tabListReload, "strip.skip")
            completion?()
            return
        }
        Signposts.signposter.emitEvent(Signposts.tabListReload, "strip")
        reloadApplies += 1
        hasShownTabs = true
        shownOrder = order
        tabPrefix = shown.reduce(into: [0]) { prefix, _ in prefix.append(prefix[prefix.count - 1] + 1) }
        showsPrivate = dataSource.showsPrivate
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([Self.regularSection])
        snapshot.appendItems(shown.map(\.id), toSection: Self.regularSection)
        let old = diffable.snapshot()
        let marked = Set([focusedID, otherID, focused, other].compactMap { $0 })
        let all = reconfiguresAll
        reconfiguresAll = false
        snapshot.reconfigureItems(next.keys.filter {
            old.indexOfItem($0) != nil && (all || items[$0] != next[$0] || marked.contains($0))
        })
        let focusMoved = focused != focusedID
        // Entries share the row: a split is one (one tab's width).
        let count = shown.count
        let countChanged = count != tabCount
        let opened = count > tabCount
        // The other mode's list: a held width was for this one's.
        if modeChanged, heldItemWidth != nil {
            releaseHold(animated: false)
            updateItemWidth()
        }
        items = next
        tabCount = count
        focusedID = focused
        focusedTabID = focusedTab
        otherID = other
        if countChanged {
            // A tab opened (or the other mode's list came in): a held width was for the tabs
            // that were; the row shares out again in this change's own spring.
            if opened { releaseHold(animated: false) }
            updateItemWidth()
        }
        let animated = old.numberOfItems > 0 && view.window != nil && !modeChanged
        // Once the new tabs are laid out: before that the focused tab has no place to scroll to
        // (a restored session arrives after the strip's first layout).
        if let swap = crossfadeEntry, let before = old.indexOfItem(swap.old),
           let after = shown.firstIndex(where: { $0.contains(swap.tab) }), shown[after].id != swap.old {
            flow.replaced = (IndexPath(item: before, section: Self.regularSection), IndexPath(item: after, section: Self.regularSection))
        }
        var onDone = completion
        if let motion = closeMotion, !motion.attachedToApply {
            closeMotion?.attachedToApply = true
            if onDone == nil {
                onDone = { [weak self] in self?.endCloseMotion(motion.id) }
            }
        }
        if let testCompletion = onReloadCompletedForTests {
            let base = onDone
            onDone = {
                base?()
                testCompletion()
            }
        }
        let structural = Set(old.itemIdentifiers) != Set(order)
        let crossfadeStructural = animated && structural && Motion.prefersCrossfade
        let animateDiff = animated && !crossfadeStructural
        let callCompletionInApply = !crossfadeStructural
        let apply: () -> Void = { [weak self] in
            guard let self else {
                if callCompletionInApply { onDone?() }
                return
            }
            defer { flow.replaced = nil }
            diffable.apply(snapshot, animatingDifferences: animateDiff) { [weak self] in
                defer { if callCompletionInApply { onDone?() } }
                guard let self else { return }
                // The edges from the tabs as they now stand: a close that leaves the tabs fitting
                // lifts the fade it set while they overflowed. Without this a strip shrunk to one
                // tab kept the trailing fade (the last layout pass still saw the closing tab), and
                // the lone tab read as a smear with no close button (owner, 2026-11-30: "a weird
                // gradient on the single tab bar").
                updateFade(force: false)
                updateOverflowCue()
                updateDividers()
                updateEdgeIcons()
                guard focusMoved || countChanged || modeChanged else { return }
                scrollFocusedIntoViewIfNeeded(animated: animated && !Motion.prefersCrossfade)
            }
            updateDividers()
        }
        if modeChanged, view.window != nil {
            // The tabs of the mode left go in one quick fade, the new ones come in with it.
            modeSwaps += 1
            Motion.crossfadeMode(fade, changes: apply)
        } else if crossfadeStructural {
            // Reduce Motion: a 0.2 s cross-dissolve with no movement; the diff applies at once
            // inside the transition.
            Motion.crossfade(fade, changes: apply, completion: onDone)
        } else if animated, structural {
            // A tab opened grows in from nothing at its place and the others narrow; a tab closed
            // shrinks to `Motion.closeScale` and fades behind its neighbours while they slide over
            // its place (`StripFlowLayout`). Fade the closing cell's own content ahead of the
            // spring (`closingContentFade`) so it is gone before its neighbour's frame reaches it.
            // Run the diff inside `Motion.animate(spring:)` (the classic Core Animation
            // `UIView.animate(springDuration:...)` path, NOT UIKit's SwiftUI-animation bridge,
            // which left the collection view stuck in its update so later width changes — the
            // hold's release, a rotation — never laid out): the classic CA spring completes its
            // transaction cleanly around a diffable apply, starts in the render server on the
            // commit frame, and puts the closing tab and its neighbours on one spring.
            fadeOutLeaving(from: old, to: order)
            Motion.animate(spring: Motion.contentSpring, changes: apply)
        } else {
            apply()
        }
    }

    /// Fades each visible closing cell's content (and its leading divider outside `contentView`)
    /// over `closingContentFade` so the tab is gone before its neighbour slides into its slot.
    /// Leaves each cell's own `alpha` and `transform` to `StripFlowLayout.disappearingAttributes`.
    private func fadeOutLeaving(from old: NSDiffableDataSourceSnapshot<Int, UUID>, to newOrder: [UUID]) {
        let leaving = Set(old.itemIdentifiers).subtracting(newOrder)
        guard !leaving.isEmpty else { return }
        let replaced = flow.replaced?.before
        #if DEBUG
        var faded: [WeakCell] = []
        #endif
        for cell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell),
                  indexPath != replaced,
                  let id = diffable.itemIdentifier(for: indexPath),
                  leaving.contains(id) else { continue }
            #if DEBUG
            faded.append(WeakCell(cell: cell))
            #endif
            UIView.animate(
                withDuration: Self.closingContentFade,
                delay: 0,
                options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
                animations: {
                    cell.contentView.alpha = 0
                    if let dividing = cell as? StripDividing {
                        dividing.showsLeadingDivider = false
                    }
                }
            )
        }
        #if DEBUG
        lastFadedClosingCells = faded
        #endif
    }

    /// The hairline between two flat tabs, none beside a plate (the tab on screen, a split on
    /// screen, the other pane's tab): set on the cells in view after each change.
    private func updateDividers() {
        guard let collectionView else { return }
        for case let cell as StripDividing in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell) else { continue }
            cell.showsLeadingDivider = showsDivider(before: indexPath.item)
        }
    }

    private func showsDivider(before index: Int) -> Bool {
        guard FixedChoices.tabStripDividers, index > 0, index < shownOrder.count else { return false }
        return !hasPlate(shownOrder[index]) && !hasPlate(shownOrder[index - 1])
    }

    private func hasPlate(_ id: UUID) -> Bool {
        if id == focusedID || id == otherID { return true }
        if case .split(let split, _, _) = items[id] { return split.isOnScreen }
        return false
    }

    public func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let cell = cell as? StripDividing else { return }
        cell.showsLeadingDivider = showsDivider(before: indexPath.item)
        applyEdgeFade(to: cell)
    }

    /// `entry` without what the strip never draws (the thumbnail's revision).
    private static func asDrawn(_ entry: TabListEntry) -> TabListEntry {
        func drawn(_ item: TabGalleryItem) -> TabGalleryItem {
            var item = item
            item.thumbnailRevision = 0
            return item
        }
        switch entry {
        case .tab(let item): return .tab(drawn(item))
        case .split(let split, let left, let right): return .split(split, left: drawn(left), right: drawn(right))
        }
    }

    /// Brings the focused tab into view when any of it is outside the strip.
    private func scrollFocusedIntoViewIfNeeded(animated: Bool) {
        guard let focusedID, let indexPath = diffable.indexPath(for: focusedID), collectionView.bounds.width > 0 else {
            needsFocusScroll = true
            return
        }
        collectionView.layoutIfNeeded()
        updateSnapInset()
        if let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame, collectionView.bounds.contains(frame) { return }
        scrollToFocused(indexPath, animated: animated)
    }

    /// Begins a `Signposts.tabCloseMotion` interval for the strip; a second close while one is
    /// still running ends the earlier interval with "retargeted" first.
    private func beginCloseMotion() -> UInt64 {
        let signposter = Signposts.signposter
        if let previous = closeMotion {
            signposter.endInterval(Signposts.tabCloseMotion, previous.state, "retargeted")
            closeMotion = nil
        }
        nextCloseMotionID &+= 1
        let id = nextCloseMotionID
        let state = signposter.beginInterval(Signposts.tabCloseMotion, id: signposter.makeSignpostID(), "strip")
        closeMotion = CloseMotion(id: id, state: state)
        return id
    }

    /// Ends `Signposts.tabCloseMotion` when `id` is still the active close.
    private func endCloseMotion(_ id: UInt64) {
        guard let current = closeMotion, current.id == id else { return }
        closeMotion = nil
        Signposts.signposter.endInterval(Signposts.tabCloseMotion, current.state)
    }

    /// Reloads after a close, ending `token`'s interval when the animated apply finishes (or at
    /// once if the reload is skipped or does not animate). If the store already reloaded the strip
    /// synchronously during the close, that apply owns `token`'s completion.
    private func finishCloseReload(_ token: UInt64, completion: (() -> Void)? = nil) {
        if closeMotion?.id == token, closeMotion?.attachedToApply == true {
            reloadTabs(completion: completion)
        } else {
            reloadTabs { [weak self] in
                self?.endCloseMotion(token)
                completion?()
            }
        }
    }

    /// Closes the tab `id`. Unless `holding` (a close by ×, `closeHolding`), the tabs share the
    /// row again at once, in the close's own spring.
    private func close(_ id: UUID, holding: Bool = false, completion: (() -> Void)? = nil) {
        if !holding { releaseHold(animated: false) }
        let token = beginCloseMotion()
        Haptic.close.play()
        dataSource.closeTab(id)
        finishCloseReload(token, completion: completion)
    }

    /// Unit tests only: closes `id` through the strip's close path and calls `completion` when its
    /// reload finishes.
    func closeForTests(_ id: UUID, completion: (() -> Void)? = nil) {
        close(id, completion: completion)
    }

    // MARK: UICollectionViewDelegate

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let id = diffable.itemIdentifier(for: indexPath), let entry = items[id] else { return }
        if case .split(let split, _, _) = entry {
            // The half under the finger gets the focus; without a touch, the half that had it.
            let half = (collectionView.cellForItem(at: indexPath) as? SplitStripCell)?.takeTouchedHalf() ?? split.focused
            dataSource.selectTab(half == 1 ? split.right : split.left)
        } else {
            dataSource.selectTab(id)
        }
        reloadTabs()
    }

    public func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard indexPaths.count == 1, let indexPath = indexPaths.first, let id = diffable.itemIdentifier(for: indexPath)
        else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            let others = closeOthersAction(keeping: id, at: indexPath)
            if case .split(let split, let left, let right) = items[id] {
                return SplitEntryLook.menu(left: left, right: right, actions: splitActions(split), closeOthers: others)
            }
            var top: [UIMenuElement] = []
            if dataSource.canOpenInOtherPane, id != focusedTabID || otherID != nil {
                top.append(UIAction(title: String(localized: "Open in Other Pane"), image: UIImage(systemName: "rectangle.split.2x1")) { [weak self] _ in
                    self?.dataSource.openInOtherPane(id)
                    self?.reloadTabs()
                })
            }
            let close = UIAction(title: String(localized: "Close Tab"), image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
                self?.close(id)
            }
            return UIMenu(children: top + [UIMenu(options: .displayInline, children: [close] + [others].compactMap { $0 })])
        }
    }

    /// A tab's menu shows and ends: what pops up on its own (the Page Appearance offer) waits
    /// while it is open (`MenuPresence`), as for the sidebar's rows.
    public func collectionView(
        _ collectionView: UICollectionView, willDisplayContextMenu configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        MenuPresence.opened(configuration)
    }

    public func collectionView(
        _ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        MenuPresence.ended(configuration, after: animator)
    }

    /// Close Other Tabs for the tab or split at `indexPath` (a split's: both halves stay), asking
    /// first from the tab when it would close more than one.
    private func closeOthersAction(keeping id: UUID, at indexPath: IndexPath) -> UIAction? {
        let kept = items[id].map { $0.primaryTabID } ?? id
        let targets = dataSource.closeOthersTargets(keeping: kept)
        let count = targets.count
        return CloseOthersPrompt.action(count: count, isPrivate: dataSource.showsPrivate) { [weak self] in
            guard let self else { return }
            CloseOthersPrompt.confirm(
                count: count, isPrivate: dataSource.showsPrivate, from: self,
                source: collectionView.cellForItem(at: indexPath)
            ) { [weak self] in
                self?.releaseHold(animated: false)
                self?.dataSource.closeOtherTabs(keeping: kept, targets: targets)
                self?.reloadTabs()
            }
        }
    }

    // MARK: Drag to reorder (within a list)

    public func collectionView(
        _ collectionView: UICollectionView, itemsForBeginning session: any UIDragSession, at indexPath: IndexPath
    ) -> [UIDragItem] {
        guard let id = diffable.itemIdentifier(for: indexPath), let entry = items[id] else { return [] }
        dragDestination = nil
        combineLastX = nil
        combineDirection = 0
        Haptic.selection.prepare(in: collectionView)
        Haptic.drop.prepare(in: collectionView)
        // A split moves as one; outside the list it carries its focused half's page.
        let tab = entry.tabs.first { $0.id == entry.primaryTabID }
        let item = TabDrag.item(id: id, tab: tab, newWindow: dataSource.newWindowActivity(for: entry.primaryTabID))
        let held = heldTab(at: indexPath)
        heldLanding = held
        item.previewProvider = held?.whole
        return [item]
    }

    public func collectionView(
        _ collectionView: UICollectionView, dropSessionDidUpdate session: any UIDropSession,
        withDestinationIndexPath destinationIndexPath: IndexPath?
    ) -> UICollectionViewDropProposal {
        if TabDrag.isLinkDrop(session, ownTab: { [diffable] in diffable?.indexPath(for: $0) != nil }) {
            return UICollectionViewDropProposal(operation: .copy, intent: .unspecified)
        }
        guard let id = session.localDragSession?.items.first?.localObject as? UUID,
              let source = diffable.snapshot().sectionIdentifier(containingItem: id)
        else { return UICollectionViewDropProposal(operation: .forbidden) }
        // Onto a tab's middle: one split with it (`TabStripCombine`); the tabs hold still.
        if let onto = combineProposal(for: session, dragged: id) { return onto }
        guard let destination = destinationIndexPath, destination.section == source
        else { return UICollectionViewDropProposal(operation: .forbidden) }
        // A tick as the dragged tab reaches each new place (not the one it started from).
        if destination != dragDestination {
            if dragDestination != nil { Haptic.selection.play(in: collectionView, at: session.location(in: collectionView)) }
            dragDestination = destination
        }
        return UICollectionViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
    }

    /// Where the tab being dragged would land now, to tick once per new place.
    private var dragDestination: IndexPath?

    /// The diffable data source performs local moves itself (`reorderingHandlers`).
    /// Links from another app or window open in new tabs.
    public func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: any UICollectionViewDropCoordinator) {
        if coordinator.proposal.intent == .insertIntoDestinationIndexPath, let id = TabDrag.localTab(coordinator.session),
           items[id] != nil {
            return performCombine(coordinator, dragged: id)
        }
        guard TabDrag.isLinkDrop(coordinator.session, ownTab: { [diffable] in diffable?.indexPath(for: $0) != nil }) else { return }
        let isPrivate = dataSource.dropsOpenPrivate
        let ticket = dataSource.paneTicket()
        TabDrag.loadLinks(coordinator.session) { [weak self] urls in
            self?.dataSource.openDropped(urls, private: isPrivate, ticket: ticket)
        }
    }

    public func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: any UIDropSession) {
        clearCombineTarget()
    }

    public func collectionView(_ collectionView: UICollectionView, dropSessionDidEnd session: any UIDropSession) {
        clearCombineTarget()
    }
}

/// The strip's view: 34 pt high, it takes touches 5 pt above and below too, so each tab is a
/// 44 pt target. A touch there goes to what is at the same x inside the strip.
private final class StripView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: 0, dy: -TabStripViewController.touchOutset).contains(point)
    }
}

/// The row's mask: solid, clear at an edge the tabs continue past (`updateFade`).
final class StripMaskView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    var gradient: CAGradientLayer { layer as! CAGradientLayer }
}

/// The row's flow layout: a tab opened grows in from no width at its place, and a tab closed
/// shrinks to `Motion.closeScale` and fades behind its neighbours (`zIndex = -1`) at its frame
/// while they slide over its place on `Motion.contentSpring` (docs/ui-motion.md §3). Under Reduce
/// Motion a closing tab keeps identity transform and fades only.
final class StripFlowLayout: UICollectionViewFlowLayout {
    private var inserted: Set<IndexPath> = []
    private var deleted: Set<IndexPath> = []
    /// An entry that takes another's place (a combine, a separate in place): the two cross-fade
    /// at full width there instead (`TabStripViewController.crossfadeEntry`).
    var replaced: (before: IndexPath, after: IndexPath)?

    override func prepare(forCollectionViewUpdates updateItems: [UICollectionViewUpdateItem]) {
        super.prepare(forCollectionViewUpdates: updateItems)
        inserted = Set(updateItems.compactMap { $0.updateAction == .insert ? $0.indexPathAfterUpdate : nil })
        deleted = Set(updateItems.compactMap { $0.updateAction == .delete ? $0.indexPathBeforeUpdate : nil })
    }

    override func finalizeCollectionViewUpdates() {
        super.finalizeCollectionViewUpdates()
        inserted = []
        deleted = []
    }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = super.initialLayoutAttributesForAppearingItem(at: itemIndexPath)
        guard inserted.contains(itemIndexPath), itemIndexPath != replaced?.after, let start = attributes?.copy() as? UICollectionViewLayoutAttributes else {
            return attributes
        }
        start.frame.size.width = 0
        start.alpha = 0
        return start
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
        return disappearingAttributes(
            for: itemIndexPath, base: attributes,
            isDeleted: deleted.contains(itemIndexPath), reducedMotion: Motion.prefersCrossfade
        )
    }

    /// Computes the disappearing attributes for `itemIndexPath` from UIKit's `base`: a deleted
    /// entry (not `replaced`) keeps its frame size and position, fades to zero, and — unless
    /// `reducedMotion` — shrinks to `Motion.closeScale` at `zIndex = -1` so its neighbours slide
    /// over it.
    func disappearingAttributes(
        for itemIndexPath: IndexPath, base attributes: UICollectionViewLayoutAttributes?,
        isDeleted: Bool, reducedMotion: Bool
    ) -> UICollectionViewLayoutAttributes? {
        guard isDeleted, itemIndexPath != replaced?.before, let end = attributes?.copy() as? UICollectionViewLayoutAttributes else {
            return attributes
        }
        end.alpha = 0
        if reducedMotion {
            end.transform = .identity
        } else {
            end.transform = CGAffineTransform(scaleX: Motion.closeScale, y: Motion.closeScale)
            end.zIndex = -1
        }
        return end
    }
}

/// Watches the window for a touch outside the row while a close holds the tabs' width
/// (`TabStripViewController.closeHolding`). It never recognizes, so it takes no touch from
/// anything.
final class OutsideTouchRecognizer: UIGestureRecognizer {
    private weak var inside: UIView?
    private let onOutside: () -> Void

    init(inside: UIView, onOutside: @escaping () -> Void) {
        self.inside = inside
        self.onOutside = onOutside
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let inside, let touch = touches.first, !inside.point(inside: touch.location(in: inside), with: event) {
            onOutside()
        }
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

/// A row's cell with the hairline between two flat tabs at its leading edge, in the gap before it.
protocol StripDividing: UICollectionViewCell {
    var showsLeadingDivider: Bool { get set }
    /// The site icon (a split's joined icons with their plate), in the cell's coordinates.
    var edgeIconFrame: CGRect { get }
    /// How much of the icon shows at a cut edge, under its "+N" chip (1 everywhere else).
    func setEdgeFade(_ alpha: CGFloat)
}

/// What the row's tab and split cells draw alike.
enum StripLook {
    /// The strip's largest text size: its tabs are fixed-height chrome, so their words and glyphs
    /// stop at the largest non-accessibility size, as the address pill's do (docs/ui-reference.md).
    static let largestText = UIContentSizeCategory.extraExtraExtraLarge

    /// The font for `style` at the app's text size (or `traits`'), no larger than at `largestText`.
    static func font(_ style: UIFont.TextStyle, compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        let font = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        let largest = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: largestText))
        return font.pointSize > largest.pointSize ? largest : font
    }

    /// The lifted plate's fill: Paper's solid card (`FixedChoices.tabStripPlateSolid`), or the
    /// veil the sidebar's rows use.
    static func plateFill(private isPrivate: Bool) -> UIColor {
        FixedChoices.tabStripPlateSolid ? (isPrivate ? Palette.coalLifted : Palette.surface) : (isPrivate ? Palette.privateTabPlate : Palette.tabPlate)
    }

    /// A flat tab's title: one step over the secondary ink (`FixedChoices.tabStripFlatTitleInk`).
    static let flatTitle = UIColor { @Sendable traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 1, alpha: FixedChoices.tabStripFlatTitleInk.dark)
            : UIColor(white: 0, alpha: FixedChoices.tabStripFlatTitleInk.light)
    }

    /// The hairlines that tell flat tabs apart (`FixedChoices.tabListHairlineInk`): the plates'
    /// edge color (`Palette.tabPlateEdge`: 0A2133 light, FFF6E6 dark, F4F4F4 private) at a
    /// stronger opacity.
    static let hairline = UIColor { @Sendable traits in
        traits[PrivateLook.self] ? UIColor(white: 244 / 255, alpha: FixedChoices.tabListHairlineInk.dark)
            : traits.userInterfaceStyle == .dark
            ? UIColor(red: 1, green: 246 / 255, blue: 230 / 255, alpha: FixedChoices.tabListHairlineInk.dark)
            : UIColor(red: 10 / 255, green: 33 / 255, blue: 51 / 255, alpha: FixedChoices.tabListHairlineInk.light)
    }

    /// The hairline between two flat tabs, hidden until the row asks for it.
    static func makeDivider() -> UIView {
        let divider = UIView()
        divider.backgroundColor = hairline
        divider.isUserInteractionEnabled = false
        divider.alpha = 0
        return divider
    }

    /// A cell taken back from a close's leaving fade (`fadeOutLeaving`) shows its content again.
    static func restoreAfterLeaving(_ cell: UICollectionViewCell) {
        cell.contentView.layer.removeAllAnimations()
        cell.contentView.alpha = 1
        for subview in cell.subviews where subview !== cell.contentView {
            subview.layer.removeAllAnimations()
        }
    }

    /// In the middle of the gap before the cell (its leading side: the right in right to left),
    /// a little over half the tab's height.
    static func dividerFrame(in bounds: CGRect, rightToLeft: Bool) -> CGRect {
        let height = (TabStripViewController.tabHeight * 0.55).rounded()
        let gap = TabStripViewController.tabGap / 2 + TabPlateEdge.hairline / 2
        let x = rightToLeft ? bounds.maxX + gap - TabPlateEdge.hairline : bounds.minX - gap
        return CGRect(x: x, y: bounds.midY - height / 2, width: TabPlateEdge.hairline, height: height)
    }
}

/// One tab in the row: the site tile and the title, centered in the tab, and on the tab on screen
/// the close button at its trailing end. The tab on screen is the one lifted plate, ringed in
/// Lagoon; the others are flat on the band, with a faint plate under a press.
final class TabStripCell: UICollectionViewCell, TabDragHeldCell, StripDividing {
    static let reuseID = "TabStripCell"
    var onClose: (() -> Void)?

    private let highlight = UIView()
    private let tile = SiteIconView(side: TabStripCell.tileSize, iconSide: TabStripCell.iconSize)
    private let titleLabel = UILabel()
    /// The title's text when it doesn't fit the tab: the gallery's and the sidebar's short form,
    /// from the same `ShortTitles` (`ShortTitleBinding`).
    private lazy var titleBinding = ShortTitleBinding(label: titleLabel)
    private let closeButton = UIButton(type: .system)
    private let divider = StripLook.makeDivider()
    var closeControls: [UIView] { [closeButton] }
    var landingIcon: UIView? { tile }
    private var isInOtherPane = false
    private var isOnScreen = false
    private var isPrivate = false
    /// The cell shows the tab on screen: a solid card ringed in Lagoon (its lift cuts outside
    /// the ring, `TabDragPreview.parameters(ringedPlate:)`).
    var showsOpaquePlate: Bool { isOnScreen }
    /// The tab the cell shows: a change of its mark animates only for the same tab.
    private var shownID: UUID?
    private static let tileSize: CGFloat = 22
    private static let iconSize: CGFloat = 16
    /// A dragged tab is onto this one and armed to combine (`setCombineArmed`).
    private(set) var isCombineArmed = false
    /// Where the dragged tab's icon will join: the right half of the split's joined icons.
    private let joinSlot = CAShapeLayer()

    var showsLeadingDivider = false {
        didSet { divider.alpha = showsLeadingDivider ? 1 : 0 }
    }

    /// Under the "+N" chip at a cut edge the tile fades (`StripEdgeFading`).
    func setEdgeFade(_ alpha: CGFloat) {
        if tile.alpha != alpha { tile.alpha = alpha }
    }

    var edgeIconFrame: CGRect { tile.frame }

    /// The title's font: semibold on the tab on screen.
    static func titleFont(focused: Bool, compatibleWith traits: UITraitCollection? = nil) -> UIFont {
        StripLook.font(.footnote, compatibleWith: traits).withWeight(focused ? .semibold : .regular)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The divider sits in the gap before the cell, outside its bounds; the tab's own content
        // clips to the tab, so a tab growing in from no width shows nothing past its edge.
        addSubview(divider)
        contentView.clipsToBounds = true
        highlight.layer.cornerRadius = Radius.large
        highlight.layer.cornerCurve = .continuous
        contentView.addSubview(highlight)
        contentView.addSubview(tile)
        joinSlot.fillColor = UIColor.clear.cgColor
        joinSlot.lineWidth = 1.5
        joinSlot.lineDashPattern = [3, 2]
        joinSlot.opacity = 0
        contentView.layer.addSublayer(joinSlot)
        titleLabel.font = StripLook.font(.footnote)
        titleLabel.textColor = Palette.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        closeButton.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small)),
            for: .normal
        )
        closeButton.tintColor = Palette.textSecondary
        closeButton.accessibilityLabel = TabCellWords.closeTab
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)
        Pointer.highlight(closeButton, .circle)
        contentView.addSubview(closeButton)
        Pointer.highlight(self, .rounded(Radius.large))
        isAccessibilityElement = true
        accessibilityIdentifier = "stripTab"
        registerForTraitChanges([UITraitUserInterfaceStyle.self, PrivateLook.self]) { (cell: TabStripCell, _) in cell.resolveBorder() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
        StripLook.restoreAfterLeaving(self)
        showsLeadingDivider = false
        isCombineArmed = false
        joinSlot.opacity = 0
        setEdgeFade(1)
    }

    /// A press on a flat tab shows a faint plate under it (the system's pointer highlight does
    /// the same for hover).
    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue, !isOnScreen, !isInOtherPane, !isCombineArmed else { return }
            highlight.backgroundColor = isHighlighted ? flatPressPlate : .clear
        }
    }

    private var flatPressPlate: UIColor { isPrivate ? Palette.privateTabPlate : Palette.tabPlate }

    func configure(
        item: TabGalleryItem, isFocused: Bool, isInOtherPane: Bool, icons: any SideTabsDataSource, shortTitles: ShortTitles? = nil
    ) {
        let sameTab = shownID == item.id
        shownID = item.id
        isPrivate = item.isPrivate
        // The font first: the binding measures with it (the tab on screen is semibold).
        titleLabel.font = Self.titleFont(focused: isFocused)
        titleBinding.show(
            full: item.compactTitle, title: item.title, url: item.url, isPrivate: item.isPrivate, shortTitles: shortTitles
        )
        tile.show(item, from: icons)
        let changes = {
            self.applyPlate(focused: isFocused, otherPane: isInOtherPane)
            self.closeButton.alpha = isFocused ? 1 : 0
        }
        // The card fades from the tab left to the tab chosen; nothing moves. The close button fades
        // in only: the tab left hides it below, and a hidden layer never ends an animation.
        if sameTab, isFocused != isOnScreen, window != nil {
            Motion.fade([highlight.layer], on: Motion.quickSpring) {
                Motion.fade([closeButton.layer], on: Motion.quickSpring, animated: isFocused, changes: changes)
            }
        } else if !sameTab || isInOtherPane != self.isInOtherPane {
            Motion.fade([highlight.layer, closeButton.layer], on: Motion.quickSpring, animated: false, changes: changes)
        } else {
            UIView.performWithoutAnimation(changes)
        }
        isOnScreen = isFocused
        self.isInOtherPane = isInOtherPane
        // On Coal a tab not on screen is a step brighter than the secondary ink, so a crowded
        // private row still scans (design review, round 2).
        titleLabel.textColor = isFocused
            ? Palette.textPrimary : (item.isPrivate ? Palette.privateInactiveTitle : StripLook.flatTitle)
        resolveBorder()
        closeButton.isHidden = !isFocused
        // No hand on each tab: the row lists one mode, the band says which (design review,
        // round 2: the marks cost the titles their room).
        accessibilityLabel = item.isPrivate ? TabCellWords.privateTab(item.displayTitle) : item.displayTitle
        accessibilityValue = isFocused ? TabCellWords.selected : (isInOtherPane ? TabCellWords.inOtherPane : nil)
        accessibilityTraits = isFocused ? [.button, .selected] : .button
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: TabCellWords.closeTab) { [weak self] _ in
                self?.onClose?()
                return true
            },
        ]
        setNeedsLayout()
    }

    /// One plate: the tab on screen, a solid card ringed in Lagoon, and a tab armed to combine,
    /// which shows the split's entry it becomes. The split's other pane's tab keeps a veil with a
    /// quiet outline; every other tab is flat on the band (docs/research/tab-model-2026-11-30.md, 1.3.5).
    private func applyPlate(focused: Bool, otherPane: Bool) {
        let lifted = focused || isCombineArmed
        highlight.backgroundColor = lifted ? StripLook.plateFill(private: isPrivate) : (otherPane ? flatPressPlate : .clear)
        highlight.layer.borderWidth = lifted ? TabPlateEdge.onScreen : (otherPane ? TabPlateEdge.otherPane : 0)
    }

    private func resolveBorder() {
        let color = isOnScreen || isCombineArmed ? Palette.accentOnGlass : UIColor.separator
        highlight.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
        joinSlot.strokeColor = Palette.accentOnGlass.resolvedColor(with: traitCollection).cgColor
    }

    // MARK: Combine (a dragged tab onto this one)

    /// The joined icons' two places, as the split's entry draws them (`SplitStripCell`), for a
    /// group starting at `x`.
    private func joinedFrames(x: CGFloat) -> (left: CGRect, right: CGRect) {
        let side = SplitStripCell.tileSize
        let y = (contentView.bounds.midY - side / 2).rounded()
        let left = CGRect(x: x, y: y, width: side, height: side)
        return (left, left.offsetBy(dx: side + SplitIcons.joint, dy: 0))
    }

    /// Where the dragged tab lands in this tab when it combines, in the cell's coordinates.
    private(set) var joinSlotFrame: CGRect = .zero

    /// A dragged tab is onto this one and will combine on release: the tab takes the on-screen
    /// plate's Lagoon ring, its tile steps into the left half of a split's joined icons and an
    /// empty slot shows where the dragged one will join, so it previews the split's entry. The
    /// sidebar's armed row (`SideTabCell.setCombineArmed`). Under Reduce Motion it cross-fades.
    func setCombineArmed(_ armed: Bool) {
        guard armed != isCombineArmed else { return }
        isCombineArmed = armed
        // The slot fades with the layer's own implicit fade.
        joinSlot.opacity = armed ? 1 : 0
        Motion.animate(Motion.sidePaneArm, crossfading: contentView) {
            self.applyPlate(focused: self.isOnScreen, otherPane: self.isInOtherPane)
            self.resolveBorder()
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        divider.frame = StripLook.dividerFrame(in: self.bounds, rightToLeft: effectiveUserInterfaceLayoutDirection == .rightToLeft)
        // The cell is the 44 pt touch target; the tab shows 30 pt high in its middle.
        let visible = bounds.insetBy(dx: 0, dy: max(0, (bounds.height - TabStripViewController.tabHeight) / 2))
        highlight.frame = visible
        let closeWidth: CGFloat = closeButton.isHidden ? 0 : Metrics.tapTarget
        closeButton.frame = CGRect(x: bounds.width - closeWidth, y: 0, width: closeWidth, height: bounds.height)
        // Armed, the joined icons stand for the tile, as in the split's entry.
        let joinedWidth = SplitStripCell.tileSize * 2 + SplitIcons.joint
        let tileWidth = isCombineArmed ? joinedWidth : Self.tileSize
        // The title's text for the room it has once the group starts at the leading edge, then
        // the group is centered around what it shows.
        titleBinding.fit(
            animated: false,
            room: StripTabContent.titleRoom(in: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height), closeWidth: closeWidth, tile: tileWidth)
        )
        let frames = StripTabContent.frames(
            in: CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height), closeWidth: closeWidth,
            titleWidth: titleLabel.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: bounds.height)).width,
            tile: tileWidth
        )
        // Bounds and center, so the tile's scale (armed) never bends its frame.
        tile.bounds = CGRect(x: 0, y: 0, width: Self.tileSize, height: Self.tileSize)
        let joined = joinedFrames(x: isCombineArmed ? frames.tile.minX : frames.tile.midX - joinedWidth / 2)
        if isCombineArmed {
            tile.center = CGPoint(x: joined.left.midX, y: joined.left.midY)
            let scale = SplitStripCell.tileSize / Self.tileSize
            tile.transform = CGAffineTransform(scaleX: scale, y: scale)
        } else {
            tile.center = CGPoint(x: frames.tile.midX, y: frames.tile.midY)
            tile.transform = .identity
        }
        joinSlotFrame = joined.right
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The site tile's own rounded square, not a ring (design review: a round slot read as a spinner).
        let slotRadius = (joined.right.width * CGFloat(FixedChoices.siteIconCornerShare)).rounded()
        joinSlot.path = UIBezierPath(roundedRect: joined.right, cornerRadius: slotRadius).cgPath
        CATransaction.commit()
        titleLabel.frame = frames.title
    }

    /// A short title changed somewhere: the tab refits, crossfading its text, and its tile and
    /// title center again around the new text.
    func refitTitle() {
        guard titleBinding.fit(animated: true) else { return }
        setNeedsLayout()
        if window != nil {
            Motion.animate(Motion.quick) { self.layoutIfNeeded() }
        }
    }
}

/// Where a tab's tile and title go in the row: as one group centered in the tab while the title
/// fits, as Safari's tabs are (`FixedChoices.tabStripTitlesCentered`), else from the leading edge
/// with the title truncated before the close button's room.
enum StripTabContent {
    static func frames(
        in area: CGRect, closeWidth: CGFloat, titleWidth: CGFloat, tile: CGFloat
    ) -> (tile: CGRect, title: CGRect) {
        let pad = Spacing.s
        // The close button's room at the trailing end (or a pad), the same pad at the leading one.
        let trailing = max(closeWidth, pad)
        let room = max(0, area.width - pad - trailing)
        let group = tile + pad + ceil(titleWidth)
        var start = area.minX + pad
        if FixedChoices.tabStripTitlesCentered, group < room {
            // Centered in the whole tab, kept clear of the close button.
            start = min(max(area.midX - group / 2, area.minX + pad), area.maxX - trailing - group)
        }
        let titleX = start + tile + pad
        let titleW = max(0, min(ceil(titleWidth), area.maxX - trailing - titleX))
        return (
            CGRect(x: start, y: area.midY - tile / 2, width: tile, height: tile),
            CGRect(x: titleX, y: area.minY, width: titleW, height: area.height)
        )
    }

    /// The widest a title can be in a tab of `area`: the title's frame when the group starts at
    /// the leading edge (`frames` for a title too long to center). A title that fits this shows
    /// whole, centered or not; the short title is chosen against it.
    static func titleRoom(in area: CGRect, closeWidth: CGFloat, tile: CGFloat) -> CGFloat {
        let pad = Spacing.s
        return max(0, area.width - pad - tile - pad - max(closeWidth, pad))
    }
}
#endif

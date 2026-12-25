#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

/// Side tabs: the window's tabs in a sidebar (docs/decisions.md, "Duo inner screen: the sidebar").
///
/// A rail of site icons that widens to show titles: New Tab on top, the tabs, and Show Titles at
/// the bottom. The content is always laid out at the expanded width and the host sizes the view:
/// at the rail's width the view clips it to the tiles, so resizing between Hidden, Rail and
/// Expanded moves one edge and never lays the rows out again; the selection mark and the titles'
/// opacity follow the width (`visibleWidth`). The host owns the width: a horizontal drag anywhere
/// on the sidebar reports through `onResize`, the bottom row through `onToggleTitles`, and the
/// host springs it to a state.
///
/// Rows come from `SideTabsDataSource` (the shell's `TabStore`): tap to show a tab in the focused
/// pane, drag to reorder, close from the row (Expanded) or its menu, New Tab on top (a long press
/// offers the other kind).
///
/// Private is a mode (docs/decisions.md, "Private as a clear mode on wide screens"): the list shows
/// the shown mode's tabs only, and while private the whole column is Pine, drawn dark. The mode
/// changes in the tab switcher (its Private | Tabs) or from a menu; the sidebar has no switch of
/// its own (owner, 2026-11-28: keep the main interface plain).
public final class SideTabsViewController: UIViewController, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout,
    UICollectionViewDragDelegate, UICollectionViewDropDelegate, UIGestureRecognizerDelegate {
    public enum ResizePhase {
        case began, changed, ended
    }

    let dataSource: any SideTabsDataSource
    /// A horizontal drag on the sidebar: its phase, the finger's travel since it began and its
    /// velocity (points per second, positive widens).
    public var onResize: ((ResizePhase, CGFloat, CGFloat) -> Void)?

    private(set) var collectionView: UICollectionView!
    var diffable: UICollectionViewDiffableDataSource<Int, UUID>!
    private let header = UIStackView()
    private let newTabButton = SideActionRow(symbolName: "plus", title: String(localized: "New Tab"), prominent: true)
    private let titlesButton = SideActionRow(symbolName: "sidebar.left", title: String(localized: "Show Titles"), prominent: false)
    private let separator = UIView()
    /// The footer (owner, 2026-12-01: "the side menus can be used for all tab management"): the
    /// mode switch, the switcher and the page sheet, which left the skinny bar. Under a hairline,
    /// above Show Titles.
    private let footer = UIStackView()
    private let footerRule = UIView()
    private let privateButton = SideActionRow(symbolName: Glyph.privateBrowsing.rawValue, title: GalleryModeSwitch.privateTitle, prominent: false)
    private let allTabsButton = SideActionRow(symbolName: "square.on.square", title: String(localized: "All Tabs"), prominent: false)
    private let moreButton = SideActionRow(symbolName: "ellipsis", title: String(localized: "More"), prominent: false)
    /// Show Titles (or Hide Titles) was tapped: the host widens the rail or brings it back.
    public var onToggleTitles: (() -> Void)?
    /// The Private switch was tapped: the host shows the other mode (the switcher's other side).
    public var onTogglePrivate: (() -> Void)?
    /// A finger came down on it.
    public var onPressPrivate: (() -> Void)?
    /// All Tabs was tapped: the host opens the switcher.
    public var onShowAllTabs: (() -> Void)?
    /// More was tapped: the host opens the page sheet from this row.
    public var onMore: ((UIView) -> Void)?
    /// All Tabs' long press: the tabs menu, as the tabs button's.
    public var allTabsMenu: UIMenu? {
        didSet { allTabsButton.menu = allTabsMenu }
    }
    /// The context menu interaction backing `allTabsMenu`, so the shell can refresh it while open.
    public var allTabsMenuInteraction: UIContextMenuInteraction? {
        allTabsButton.contextMenuInteraction
    }
    /// The rows shown, by id: a tab's id, or a split's (one row two tabs tall).
    var items: [UUID: TabListEntry] = [:]
    /// The row a dragged tab is onto now, to become one split with it (`SideTabsCombine`).
    var combineTarget: SidebarCombineTarget?
    /// The split row a pinch is spreading apart now, to separate it (`SideTabsCombine`).
    var separatePinch: SidebarSeparatePinch?
    /// The separate pinch's delegate, kept alive here (a recognizer holds its delegate weakly).
    var separatePinchGate: SeparatePinchGate?
    /// `reloadTabs` applies the rows without the diffable animation: the caller moves them.
    var rowsMoveThemselves = false
    /// The row holding the focused pane's tab.
    private var focusedID: UUID?
    private var focusedTabID: UUID?
    private var otherID: UUID?
    /// The mode the rows shown belong to.
    private(set) var showsPrivate = false
    /// How many reloads swapped the whole list for the other mode's in a crossfade (tests: a close
    /// that keeps the window's mode never does).
    private(set) var modeSwaps = 0
    /// The in-flight `Signposts.tabCloseMotion` interval, with a token per close so a second close
    /// retargets the first and an earlier completion never ends the newer close's interval.
    private struct CloseMotion {
        let id: UInt64
        let state: OSSignpostIntervalState
        var attachedToApply = false
    }
    private var closeMotion: CloseMotion?
    private var nextCloseMotionID: UInt64 = 0

    private static let regularSection = 0

    /// How much of the rows the host shows now (the sidebar's width): the rail's shows tiles
    /// only, more brings the titles and close buttons in. Set inside an animation, the selection
    /// mark and the titles follow the sidebar's spring; under a finger they follow it 1:1. Sets
    /// frames and opacities on the rows on screen; nothing is laid out again.
    public var visibleWidth: CGFloat = SidebarState.rail.width {
        didSet {
            guard visibleWidth != oldValue, isViewLoaded else { return }
            applyVisibleWidth()
        }
    }

    /// The sidebar rests showing titles (Expanded): the bottom row offers to hide them.
    public var showsTitles = false {
        didSet {
            guard showsTitles != oldValue, isViewLoaded else { return }
            updateTitlesButton()
        }
    }

    /// The rail may widen here (not during a split or a book pose): the bottom row shows.
    public var canShowTitles = true {
        didSet {
            guard canShowTitles != oldValue, isViewLoaded else { return }
            titlesButton.isHidden = !canShowTitles
        }
    }

    private func applyVisibleWidth() {
        let width = visibleWidth
        for case let cell as any SideRowWidthFollowing in collectionView.visibleCells { cell.setVisibleWidth(width) }
        newTabButton.setVisibleWidth(width)
        titlesButton.setVisibleWidth(width)
        for row in [privateButton, allTabsButton, moreButton] { row.setVisibleWidth(width) }
    }

    private func updateTitlesButton() {
        titlesButton.set(
            symbolName: isOnRight ? "sidebar.right" : "sidebar.left",
            title: showsTitles ? String(localized: "Hide Titles") : String(localized: "Show Titles")
        )
    }

    /// Expanded floats over the page (the page would be too narrow beside it): it casts a shadow.
    public var floats = false {
        didSet { view.layer.shadowOpacity = floats ? 0.18 : 0 }
    }

    /// The sidebar came to rest: its shadow takes the shape it has now as a path, so a scroll of
    /// the list no longer redraws it. On its way it has none and follows the moving edge.
    public func restShadow() {
        view.layer.shadowPath = floats ? UIBezierPath(rect: view.bounds).cgPath : nil
    }

    /// Tab Layout: Right. The sidebar sits on the trailing side: its edge with the page (and the
    /// hairline) is its leading one, and it widens toward the page. Rows keep the tile first.
    public var isOnRight = false {
        didSet {
            guard isViewLoaded, isOnRight != oldValue else { return }
            updateTitlesButton()
            // The outgoing edge lets go first.
            (isOnRight ? separatorOnTrailing : separatorOnLeading)?.isActive = false
            (isOnRight ? separatorOnLeading : separatorOnTrailing)?.isActive = true
        }
    }
    private var separatorOnTrailing: NSLayoutConstraint!
    private var separatorOnLeading: NSLayoutConstraint!
    /// The tabs start under the safe area, or with the first row centered on `firstRowCenter`.
    private var contentUnderSafeArea: NSLayoutConstraint!
    private var contentFromTop: NSLayoutConstraint!

    /// Where the first row (New Tab) is centered, from this view's top, or nil for just under the
    /// safe area. The column runs from the screen's top edge; beside an empty status zone (the
    /// Duo's inner screen, status items in the other corner) its first row sits on the top bar's
    /// row, so no empty paper stands above it. `controlsInset`: how much lower the tabs start under
    /// the safe area, past an iPad window's controls over this column (`WindowControls.topInset`).
    public func setFirstRowCenter(_ center: CGFloat?, controlsInset: CGFloat = 0) {
        loadViewIfNeeded()
        if contentUnderSafeArea.constant != controlsInset { contentUnderSafeArea.constant = controlsInset }
        if let center {
            let top = center - SideTabMetrics.rowHeight / 2 - Spacing.xs
            if contentFromTop.constant != top { contentFromTop.constant = top }
        }
        let fromTop = center != nil
        guard contentFromTop.isActive != fromTop else { return }
        // The outgoing one lets go first.
        if fromTop {
            contentUnderSafeArea.isActive = false
            contentFromTop.isActive = true
        } else {
            contentFromTop.isActive = false
            contentUnderSafeArea.isActive = true
        }
    }

    /// Short forms for the titles rows cut (docs/decisions.md, "Short tab titles"); nil shows
    /// every title cut. Set by the shell.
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
    /// Refits the rows' titles when a short title arrives, never under a finger (a scroll, a
    /// drag to reorder or combine, a separate pinch).
    private lazy var shortTitleRefresh = ShortTitleRefresh(isTouching: { [weak self] in
        guard let self, isViewLoaded else { return false }
        return collectionView.isTracking || collectionView.isDecelerating || collectionView.hasActiveDrag
            || combineTarget != nil || separatePinch != nil
    }) { [weak self] in
        guard let self, isViewLoaded else { return }
        for case let cell as SideTabCell in collectionView.visibleCells { cell.refitTitle() }
    }

    isolated deinit {
        if let shortTitleObserver { NotificationCenter.default.removeObserver(shortTitleObserver) }
        if let closeMotion { Signposts.signposter.endInterval(Signposts.tabCloseMotion, closeMotion.state) }
    }

    public init(dataSource: any SideTabsDataSource) {
        self.dataSource = dataSource
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.clipsToBounds = false
        view.layer.shadowColor = Palette.floatingShadow.cgColor
        view.layer.shadowRadius = 12
        view.layer.shadowOffset = .zero
        view.accessibilityIdentifier = "sideTabs"

        // The content keeps the expanded width; this view clips it.
        let content = UIView()
        content.clipsToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)

        newTabButton.accessibilityIdentifier = "sideTabs.newTab"
        newTabButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            dataSource.newTab(private: showsPrivate)
        }, for: .primaryActionTriggered)
        // The other kind, which a tap does not open.
        newTabButton.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                guard let self else { return completion([]) }
                let toPrivate = !showsPrivate
                completion([UIAction(
                    title: toPrivate ? String(localized: "New Private Tab") : String(localized: "New Tab"),
                    image: UIImage(symbol: toPrivate ? Glyph.privateBrowsing.rawValue : "plus")
                ) { [weak self] _ in self?.dataSource.newTab(private: toPrivate) }])
            },
        ])
        // No Private and Tabs rows (owner, 2026-11-28: keep the main interface plain): the tab
        // switcher's Private | Tabs is the mode control, and the column's Pine says private.
        titlesButton.accessibilityIdentifier = "sideTabs.titles"
        titlesButton.addAction(UIAction { [weak self] _ in self?.onToggleTitles?() }, for: .primaryActionTriggered)
        titlesButton.translatesAutoresizingMaskIntoConstraints = false
        titlesButton.isHidden = !canShowTitles
        updateTitlesButton()
        privateButton.accessibilityIdentifier = "sideTabs.private"
        privateButton.addAction(UIAction { [weak self] _ in self?.onTogglePrivate?() }, for: .primaryActionTriggered)
        privateButton.addAction(UIAction { [weak self] _ in self?.onPressPrivate?() }, for: .touchDown)
        allTabsButton.accessibilityIdentifier = "sideTabs.allTabs"
        allTabsButton.addAction(UIAction { [weak self] _ in self?.onShowAllTabs?() }, for: .primaryActionTriggered)
        moreButton.accessibilityIdentifier = "sideTabs.more"
        moreButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            onMore?(moreButton.anchor)
        }, for: .primaryActionTriggered)
        footer.axis = .vertical
        footer.translatesAutoresizingMaskIntoConstraints = false
        // Show Titles last, under the three: the stack closes its room while it is hidden.
        for row in [privateButton, allTabsButton, moreButton, titlesButton] {
            row.translatesAutoresizingMaskIntoConstraints = false
            row.heightAnchor.constraint(equalToConstant: SideTabMetrics.rowHeight).withPriority(.required - 1).isActive = true
            footer.addArrangedSubview(row)
        }
        content.addSubview(footer)
        footerRule.backgroundColor = Palette.paperHairline
        footerRule.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(footerRule)
        header.axis = .vertical
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addArrangedSubview(newTabButton)
        content.addSubview(header)

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: Self.makeLayout())
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.dragDelegate = self
        collectionView.dropDelegate = self
        collectionView.dragInteractionEnabled = !TestIsolation.disablesMenuDrag
        collectionView.alwaysBounceVertical = true
        collectionView.showsVerticalScrollIndicator = false
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.register(SideTabCell.self, forCellWithReuseIdentifier: SideTabCell.reuseID)
        collectionView.register(SplitSideCell.self, forCellWithReuseIdentifier: SplitSideCell.reuseID)
        content.addSubview(collectionView)

        separator.backgroundColor = Palette.paperHairline
        separator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(separator)

        let width = SidebarState.expanded.width
        contentUnderSafeArea = content.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        contentFromTop = content.topAnchor.constraint(equalTo: view.topAnchor)
        NSLayoutConstraint.activate([
            // The column (its paper, separator and shadow) runs to the screen's top edge; the
            // tabs start under the status bar, the safe area this view gets from its parent, or on
            // the top bar's row (`setFirstRowCenter`).
            contentUnderSafeArea,
            content.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: Spacing.xs),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.widthAnchor.constraint(equalToConstant: width),
            // Below required: the stack collapses the row to zero while it is hidden.
            newTabButton.heightAnchor.constraint(equalToConstant: SideTabMetrics.rowHeight).withPriority(.required - 1),
            collectionView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Spacing.xs),
            collectionView.bottomAnchor.constraint(equalTo: footerRule.topAnchor, constant: -Spacing.xs),
            footerRule.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -Spacing.xs),
            footerRule.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Spacing.s),
            footerRule.widthAnchor.constraint(equalToConstant: width - 2 * Spacing.s),
            footerRule.heightAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            footer.widthAnchor.constraint(equalToConstant: width),
            // The bottom row stands clear of the home indicator.
            footer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.xs),
            collectionView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            collectionView.widthAnchor.constraint(equalToConstant: width),
            separator.topAnchor.constraint(equalTo: view.topAnchor),
            separator.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            separator.widthAnchor.constraint(equalToConstant: 1 / max(1, traitCollection.displayScale)),
        ])
        separatorOnTrailing = separator.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        separatorOnLeading = separator.leadingAnchor.constraint(equalTo: view.leadingAnchor)
        separatorOnTrailing.isActive = !isOnRight
        separatorOnLeading.isActive = isOnRight

        diffable = UICollectionViewDiffableDataSource<Int, UUID>(collectionView: collectionView) { [weak self] collectionView, indexPath, id in
            if let self, case .split(let split, let left, let right) = items[id] {
                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: SplitSideCell.reuseID, for: indexPath)
                if let cell = cell as? SplitSideCell {
                    cell.configure(split: split, left: left, right: right, visibleWidth: visibleWidth, icons: dataSource)
                    cell.actions = splitActions(split)
                }
                return cell
            }
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: SideTabCell.reuseID, for: indexPath)
            if let self, let cell = cell as? SideTabCell { self.configure(cell, id: id) }
            return cell
        }
        diffable.reorderingHandlers.canReorderItem = { _ in true }
        diffable.reorderingHandlers.didReorder = { [weak self] transaction in
            self?.didReorder(transaction)
        }

        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        installSeparatePinch()

        reloadTabs()
        applyVisibleWidth()
    }

    /// Rows stacked with no gap, each as wide as the titled sidebar. A flow layout, so a row's
    /// height comes from the row itself (`sizeForItemAt`): a split's row is two tabs tall, and
    /// stays so while it is dragged to another place.
    private static func makeLayout() -> UICollectionViewLayout {
        let layout = SideTabsFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.sectionInset = .zero
        layout.itemSize = CGSize(width: SidebarState.expanded.width, height: SideTabMetrics.rowHeight)
        return layout
    }

    public func collectionView(
        _ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        // Every entry is one row, a split too (owner, 2026-12-01: "the side view tabs should
        // also only take the same space as a single tab").
        CGSize(width: SidebarState.expanded.width, height: SideTabMetrics.rowHeight)
    }

    // MARK: Tabs

    /// The header's New Tab: there with any number of tabs, none too, and hidden only while the bar
    /// has its own (docs/state-rules.md, principle 8). The shell decides from its state rules.
    public func setNewTabShown(_ shown: Bool) {
        loadViewIfNeeded()
        newTabButton.isHidden = !shown
    }

    /// The column's look: Paper, or Pine drawn dark while private, as the top bar's glass, so the
    /// whole screen says which mode it is in. Set inside the chrome's mode change (`Motion.quick`).
    public func setPrivate(_ isPrivate: Bool) {
        loadViewIfNeeded()
        let style: UIUserInterfaceStyle = isPrivate ? .dark : .unspecified
        guard view.overrideUserInterfaceStyle != style else { return }
        view.setPrivateLook(isPrivate)
        Paper.apply(to: view, private: isPrivate)
    }

    /// Reads the tabs again (a title, a selection, a close elsewhere) and shows what changed. A
    /// change of mode swaps the whole list in one crossfade.
    public func reloadTabs(completion: (() -> Void)? = nil) {
        guard isViewLoaded else {
            completion?()
            return
        }
        let modeChanged = dataSource.showsPrivate != showsPrivate
        showsPrivate = dataSource.showsPrivate
        let shown = dataSource.entries
        var next: [UUID: TabListEntry] = [:]
        for entry in shown { next[entry.id] = entry }
        let focusedTab = dataSource.focusedTabID
        let focused = focusedTab.flatMap { tab in shown.first { $0.contains(tab) }?.id }
        let other = dataSource.otherPaneTabID

        newTabButton.set(
            symbolName: "plus", title: showsPrivate ? String(localized: "New Private Tab") : String(localized: "New Tab")
        )
        privateButton.setOn(showsPrivate, symbolName: Glyph.privateBrowsing.rawValue, onSymbolName: Glyph.privateMark.rawValue)

        let order = shown.map(\.id)
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([Self.regularSection])
        snapshot.appendItems(order, toSection: Self.regularSection)
        let old = diffable.snapshot()
        let marked = Set([focusedID, otherID, focused, other].compactMap { $0 })
        let changed = next.keys.filter { id in
            old.indexOfItem(id) != nil && (items[id] != next[id] || marked.contains(id))
        }
        snapshot.reconfigureItems(changed)
        let focusMoved = focused != focusedID || modeChanged
        items = next
        focusedID = focused
        focusedTabID = focusedTab
        otherID = other
        // A caller that moves the rows itself (the pinch's separation) takes the new rows at once.
        let animated = old.numberOfItems > 0 && view.window != nil && !rowsMoveThemselves
        let structural = Set(old.itemIdentifiers) != Set(order)
        if focusMoved { needsFocusScroll = true }
        var onDone = completion
        if let motion = closeMotion, !motion.attachedToApply {
            closeMotion?.attachedToApply = true
            if onDone == nil {
                onDone = { [weak self] in self?.endCloseMotion(motion.id) }
            }
        }
        if modeChanged, view.window != nil {
            // The rows of the mode left go in one quick fade, the new ones come in with it.
            modeSwaps += 1
            Motion.crossfadeMode(collectionView) {
                self.diffable.apply(snapshot, animatingDifferences: false, completion: onDone)
            }
        } else if animated, structural, Motion.prefersCrossfade {
            // Reduce Motion: a 0.2 s crossfade with no movement; the diff applies at once inside
            // the transition.
            Motion.crossfade(collectionView, changes: {
                self.diffable.apply(snapshot, animatingDifferences: false)
            }, completion: onDone)
        } else if animated, structural {
            // A closed row shrinks to `Motion.closeScale` and fades behind its neighbours while
            // the rows below rise into its place (`SideTabsFlowLayout`), all on one Core Animation
            // spring (`Motion.animate(spring:)`, never UIKit's SwiftUI-animation bridge around a
            // diffable apply).
            Motion.animate(spring: Motion.contentSpring, changes: {
                self.diffable.apply(snapshot, animatingDifferences: true, completion: onDone)
            })
        } else if animated {
            diffable.apply(snapshot, animatingDifferences: animated, completion: onDone)
        } else {
            diffable.apply(snapshot, animatingDifferences: false)
            onDone?()
        }
        scrollFocusedIntoViewIfNeeded(animated: animated && !modeChanged && !Motion.prefersCrossfade)
    }

    /// The tab on screen has not been brought into view since the focus moved (or the list was
    /// built: a rail made while the twentieth tab shows starts on it, not on the first).
    private var needsFocusScroll = true

    /// Brings the focused tab's row into view when it is not fully there; a row already in view
    /// stays where it is, so picking a tab never moves the list under the finger.
    private func scrollFocusedIntoViewIfNeeded(animated: Bool) {
        guard needsFocusScroll, collectionView.bounds.height > 0, let focusedID,
              let indexPath = diffable.indexPath(for: focusedID) else { return }
        collectionView.layoutIfNeeded()
        // No geometry yet (a row just inserted): the next layout pass tries again.
        guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame, frame.height > 0 else {
            view.setNeedsLayout()
            return
        }
        needsFocusScroll = false
        guard !collectionView.bounds.contains(frame) else { return }
        collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: animated)
    }

    override public func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.restShadow() }
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let path = view.layer.shadowPath, path.boundingBox != view.bounds { view.layer.shadowPath = nil }
        scrollFocusedIntoViewIfNeeded(animated: false)
    }

    private func configure(_ cell: SideTabCell, id: UUID) {
        guard case .tab(let item) = items[id] else { return }
        cell.configure(
            item: item, isFocused: id == focusedTabID, isInOtherPane: id == otherID, visibleWidth: visibleWidth, icons: dataSource,
            shortTitles: shortTitles
        )
        cell.onClose = { [weak self] in Motion.afterDebugCloseDelay { [weak self] in self?.close(id) } }
        cell.onSplitWith = dataSource.canOpenInOtherPane ? { [weak self] in self?.offerSplitWith(id) } : nil
    }

    private func splitActions(_ split: TabListSplit) -> SplitEntryActions {
        SplitEntryActions(
            separate: { [weak self] in
                Haptic.selection.play()
                self?.dataSource.separateSplit(split.id)
                self?.reloadTabs()
            },
            swap: { [weak self] in
                Haptic.selection.play()
                self?.dataSource.swapSplit(split.id)
                self?.reloadTabs()
            },
            closeHalf: { [weak self] half in self?.close(half == 1 ? split.right : split.left) },
            closeSplit: { [weak self] in
                guard let self else { return }
                let token = beginCloseMotion()
                Haptic.close.play()
                dataSource.closeSplit(split.id)
                finishCloseReload(token)
            }
        )
    }

    /// Begins a `Signposts.tabCloseMotion` interval for the sidebar; a second close while one is
    /// still running ends the earlier interval with "retargeted" first.
    private func beginCloseMotion() -> UInt64 {
        let signposter = Signposts.signposter
        if let previous = closeMotion {
            signposter.endInterval(Signposts.tabCloseMotion, previous.state, "retargeted")
            closeMotion = nil
        }
        nextCloseMotionID &+= 1
        let id = nextCloseMotionID
        let state = signposter.beginInterval(Signposts.tabCloseMotion, id: signposter.makeSignpostID(), "sidebar")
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
    /// once if the reload does not animate). If the store already reloaded the sidebar
    /// synchronously during the close, that apply owns `token`'s completion.
    private func finishCloseReload(_ token: UInt64) {
        if closeMotion?.id == token, closeMotion?.attachedToApply == true {
            reloadTabs()
        } else {
            reloadTabs { [weak self] in self?.endCloseMotion(token) }
        }
    }

    private func close(_ id: UUID) {
        let token = beginCloseMotion()
        Haptic.close.play()
        dataSource.closeTab(id)
        finishCloseReload(token)
    }

    private func didReorder(_ transaction: NSDiffableDataSourceTransaction<Int, UUID>) {
        let moves = TabListReorder.moves(in: transaction)
        for move in moves {
            Signposts.signposter.emitEvent(Signposts.galleryReorder, "sidebar")
            dataSource.moveEntry(move.id, to: move.index)
        }
        // One drop for the landing, however many moves the transaction holds.
        if !moves.isEmpty { Haptic.drop.play(in: view) }
        // The store may keep pinned tabs first: show its order. After the reorder has been
        // committed: a snapshot applied inside the handler raises in UIKit (the strip crashed so
        // on TestFlight).
        DispatchQueue.main.async { [weak self] in self?.reloadTabs() }
    }

    // MARK: UICollectionViewDelegate

    public func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let id = diffable.itemIdentifier(for: indexPath), let entry = items[id] else { return }
        if case .split(let split, _, _) = entry {
            // The half under the finger gets the focus; without a touch, the half that had it.
            let half = (collectionView.cellForItem(at: indexPath) as? SplitSideCell)?.takeTouchedHalf() ?? split.focused
            dataSource.selectTab(half == 1 ? split.right : split.left)
        } else {
            dataSource.selectTab(id)
        }
        reloadTabs()
    }

    public func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        // Two fingers spreading a split's row apart: no menu lifts out from under them.
        guard separatePinch == nil, indexPaths.count == 1, let indexPath = indexPaths.first,
              let id = diffable.itemIdentifier(for: indexPath)
        else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            let others = closeOthersAction(keeping: id, at: indexPath)
            if case .split(let split, let left, let right) = items[id] {
                return SplitEntryLook.menu(left: left, right: right, actions: splitActions(split), closeOthers: others)
            }
            var top: [UIMenuElement] = []
            if dataSource.canOpenInOtherPane, id != focusedTabID || otherID != nil {
                let other = UIAction(title: String(localized: "Open in Other Pane"), image: UIImage(systemName: "rectangle.split.2x1")) { [weak self] _ in
                    self?.dataSource.openInOtherPane(id)
                    self?.reloadTabs()
                }
                other.accessibilityIdentifier = "sideTabs.otherPane"
                top.append(other)
            }
            let close = UIAction(title: String(localized: "Close Tab"), image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
                self?.close(id)
            }
            return UIMenu(children: top + [UIMenu(options: .displayInline, children: [close] + [others].compactMap { $0 })])
        }
    }

    /// A row's menu shows and ends: what pops up on its own (the Page Appearance offer) waits
    /// while it is open (`MenuPresence`).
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

    /// Close Other Tabs for the row at `indexPath` (a split's: both halves stay), asking first
    /// from the row when it would close more than one tab.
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
                self?.dataSource.closeOtherTabs(keeping: kept, targets: targets)
                self?.reloadTabs()
            }
        }
    }

    // MARK: Drag to reorder

    public func collectionView(
        _ collectionView: UICollectionView, itemsForBeginning session: any UIDragSession, at indexPath: IndexPath
    ) -> [UIDragItem] {
        guard let id = diffable.itemIdentifier(for: indexPath), let entry = items[id] else { return [] }
        dragDestination = nil
        Haptic.selection.prepare(in: collectionView)
        Haptic.drop.prepare(in: collectionView)
        // A split moves as one; outside the list it carries its focused half's page.
        let tab = entry.tabs.first { $0.id == entry.primaryTabID }
        let item = TabDrag.item(id: id, tab: tab, newWindow: dataSource.newWindowActivity(for: entry.primaryTabID))
        item.previewProvider = heldTab(at: indexPath)
        return [item]
    }

    public func collectionView(
        _ collectionView: UICollectionView, dropSessionDidUpdate session: any UIDropSession,
        withDestinationIndexPath destinationIndexPath: IndexPath?
    ) -> UICollectionViewDropProposal {
        if TabDrag.isLinkDrop(session, ownTab: { [diffable] in diffable?.indexPath(for: $0) != nil }) {
            return UICollectionViewDropProposal(operation: .copy, intent: .unspecified)
        }
        // Local moves within the shown list only: the other mode's tabs are never in it, so a
        // regular tab never becomes private.
        guard let id = session.localDragSession?.items.first?.localObject as? UUID,
              let source = diffable.snapshot().sectionIdentifier(containingItem: id)
        else { return UICollectionViewDropProposal(operation: .forbidden) }
        // Onto a row's middle: one split with it (`SideTabsCombine`); the rows hold still.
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

    // MARK: Resize

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: view)
        return abs(velocity.x) > abs(velocity.y) * 1.2
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        let travel = pan.translation(in: view.superview).x
        let velocity = pan.velocity(in: view.superview).x
        switch pan.state {
        case .began: onResize?(.began, travel, velocity)
        case .changed: onResize?(.changed, travel, velocity)
        case .ended, .cancelled, .failed: onResize?(.ended, travel, pan.state == .ended ? velocity : 0)
        default: break
        }
    }
}

/// The sidebar's flow layout: a closed row shrinks to `Motion.closeScale` and fades behind its
/// neighbours (`zIndex = -1`) at its frame while the rows below rise into its place on
/// `Motion.contentSpring` (docs/ui-motion.md §3). Under Reduce Motion a closed row keeps identity
/// transform and fades only.
final class SideTabsFlowLayout: UICollectionViewFlowLayout {
    private(set) var deleted: Set<IndexPath> = []
    /// Unit tests only: receives the final disappearing attributes returned for each index path
    /// during a collection view update.
    var onDisappearingAttributesForTests: ((IndexPath, UICollectionViewLayoutAttributes?) -> Void)?

    override func prepare(forCollectionViewUpdates updateItems: [UICollectionViewUpdateItem]) {
        super.prepare(forCollectionViewUpdates: updateItems)
        deleted = Set(updateItems.compactMap { $0.updateAction == .delete ? $0.indexPathBeforeUpdate : nil })
    }

    override func finalizeCollectionViewUpdates() {
        super.finalizeCollectionViewUpdates()
        deleted = []
    }

    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        let attributes = super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
        let result = disappearingAttributes(
            base: attributes,
            isDeleted: deleted.contains(itemIndexPath),
            reducedMotion: Motion.prefersCrossfade
        )
        onDisappearingAttributesForTests?(itemIndexPath, result)
        return result
    }

    /// Computes the disappearing attributes for a row from UIKit's `base`: a deleted row keeps its
    /// frame size and position, fades to zero, and sits behind its neighbours (`zIndex = -1`);
    /// unless `reducedMotion`, it also shrinks to `Motion.closeScale` while the rows below rise
    /// over it.
    func disappearingAttributes(
        base attributes: UICollectionViewLayoutAttributes?,
        isDeleted: Bool,
        reducedMotion: Bool
    ) -> UICollectionViewLayoutAttributes? {
        guard isDeleted, let end = attributes?.copy() as? UICollectionViewLayoutAttributes else {
            return attributes
        }
        end.alpha = 0
        end.zIndex = -1
        end.transform = reducedMotion
            ? .identity
            : CGAffineTransform(scaleX: Motion.closeScale, y: Motion.closeScale)
        return end
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
#endif

#if canImport(UIKit)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit

/// Tab Layout: Above. A compact strip of tabs under the top bar, as Safari has on the Duo's inner
/// screen and on iPad: the tabs share the row's width (`FixedChoices.tabStripItemWidth`), and past
/// the narrowest it scrolls sideways; the focused pane's tab is marked. New Tab is the top bar's
/// "+" right above the strip's end, the one New Tab button on screen (docs/research/new-tab.md).
/// Tap a tab to show it, long press for Open in Other Pane
/// and Close Tab, drag to reorder; the focused tab also has a close button. It shows one mode's tabs,
/// the regular ones or the private ones, never both: the tab switcher's Private | Tabs moves
/// between them (docs/research/private-mode-edges.md, revision 2: no switch on the strip), and while private
/// its glass is Night. It floats over the page with the bar; the host hides it with the bar.
/// Two tabs side by side are one entry, as wide as two tabs (`SplitStripCell`,
/// docs/research/split-tab-entry.md): it stays while another tab is on screen, a tap brings the
/// split back, and its menu separates, swaps or closes its halves.
///
/// It reads the same `SideTabsDataSource` as the sidebar (the shell's `TabStore`), and never owns
/// tab state.
public final class TabStripViewController: UIViewController, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout,
    UICollectionViewDragDelegate, UICollectionViewDropDelegate {
    private let dataSource: any SideTabsDataSource
    private(set) var collectionView: UICollectionView!
    private var diffable: UICollectionViewDiffableDataSource<Int, UUID>!
    /// The entries shown, by id: a tab's id, or a split's.
    private var items: [UUID: TabListEntry] = [:]
    /// Tabs the entries stand for: a split counts two, so the strip's width and the tabs' share
    /// of it never change when two tabs merge or separate.
    private var tabCount = 0
    /// The entry holding the focused pane's tab.
    private var focusedID: UUID?
    private var focusedTabID: UUID?
    private var otherID: UUID?
    private var flow: UICollectionViewFlowLayout!
    /// Holds the tabs and fades the edge a scrolled tab leaves under, so a cut-off tab reads as
    /// "more this way" rather than a broken fragment.
    private let fade = UIView()
    private let glass = Glass.makeView(shape: .rounded(Radius.large))
    private let fadeMask = CAGradientLayer()
    private var fadedEdges: (leading: Bool, trailing: Bool) = (false, false) {
        didSet { showReloadCounts() }
    }
    private static let fadeLength: CGFloat = 40
    /// The clear room at a fading edge, under its "+N" chip: the chip's inset and a two-digit
    /// count's width.
    private static let countRoom: CGFloat = 32
    /// The focused tab has not been scrolled into view since the strip was laid out.
    private var needsFocusScroll = true

    private static let regularSection = 0
    /// A tab's visible height: Safari's compact tab.
    static let tabHeight: CGFloat = 30
    /// The tabs' touch height: their cells are a full 44 pt target, reaching 5 pt past the
    /// strip's 34 pt glass above and below (`StripView`).
    static var touchHeight: CGFloat { Metrics.tapTarget }
    public static var touchOutset: CGFloat { max(0, (touchHeight - CGFloat(FixedChoices.tabStripHeight)) / 2) }
    /// The gap between two tabs' plates: clear glass, so each plate reads as one tab.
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

    /// Debug builds: the counts and the faded edges on the strip's view, for the UI tests
    /// (`StripCaptureTests`, `StripEdgeTests`). The view is a container, not an accessibility
    /// element, so VoiceOver never reads it.
    private func showReloadCounts() {
        #if DEBUG
        let edges = [fadedEdges.leading ? "leading" : nil, fadedEdges.trailing ? "trailing" : nil].compactMap { $0 }
        view.accessibilityValue = "reloads \(reloadApplies) of \(reloadRequests); faded \(edges.isEmpty ? "none" : edges.joined(separator: " "))"
        #endif
    }
    /// A tab's width while the strip is narrower than its lane: wide enough for the longest
    /// title, from the resting width (`FixedChoices.tabStripRestingItemWidth`) up to the widest a
    /// tab may be, so a wide window shows whole titles before the tabs share the lane.
    private(set) var restingItemWidth = CGFloat(FixedChoices.tabStripRestingItemWidth)
    /// Measured title widths, by title, at the current text size.
    private var titleWidths: [String: CGFloat] = [:]
    /// "+N" at an edge the tabs continue past: how many tabs are out of view that way. The edge
    /// fade alone did not say there were more (polish backlog).
    private let moreLeading = UILabel()
    private let moreTrailing = UILabel()
    private(set) var hiddenCounts = (leading: 0, trailing: 0)
    /// Tabs before each entry, the last one the total: `tabPrefix[i]` tabs come before entry `i`
    /// (a split counts two).
    private var tabPrefix: [Int] = [0]

    /// The strip's width with its tabs at their resting width (`restingItemWidth`): the host
    /// makes the strip this wide, up to its lane, so the strip grows with its tabs. New Tab is the top bar's "+", not the strip's.
    public var preferredWidth: CGFloat {
        let inset = Self.sectionInset.left + Self.sectionInset.right
        let count = CGFloat(tabCount)
        // Gaps between tabs only, none after the last.
        return inset + count * restingItemWidth + max(0, count - 1) * Self.tabGap
    }

    /// The number of tabs changed, so `preferredWidth` did: the host resizes the strip (inside
    /// its spring) before the tabs' own change is shown.
    public var onPreferredWidthChange: (() -> Void)?

    /// The strip's glass: Paper, or Night drawn dark while a private tab is on
    /// screen, as the top bar's capsules and band are, so the top reads as one private context
    /// (the private mode lane's look; the plates resolve their dark colors on it).
    public func setPrivate(_ isPrivate: Bool) {
        loadViewIfNeeded()
        let effect = UIGlassEffect(style: .regular)
        effect.tintColor = isPrivate ? Palette.privateGlassTint : Palette.glassTint
        glass.effect = effect
        let style: UIUserInterfaceStyle = isPrivate ? .dark : .unspecified
        view.overrideUserInterfaceStyle = style
        glass.overrideUserInterfaceStyle = style
    }

    public init(dataSource: any SideTabsDataSource) {
        self.dataSource = dataSource
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func loadView() {
        view = StripView()
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "tabStrip"
        // One glass surface under the tabs: it floats over the page with the top bar.
        glass.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: view.topAnchor),
            glass.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = Self.tabGap
        layout.minimumInteritemSpacing = Self.tabGap
        layout.sectionInset = Self.sectionInset
        layout.itemSize = CGSize(width: CGFloat(FixedChoices.tabStripItemWidth.minimum), height: Self.touchHeight)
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
        fade.layer.mask = fadeMask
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
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (strip: TabStripViewController, _) in strip.applyCountFont() }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (strip: TabStripViewController, previous) in
            strip.applyCountFont()
            // The first text size the strip learns (it joined a window) is no change: the tabs
            // were configured at it already, and a reload in that layout pass held their widths.
            guard previous.preferredContentSizeCategory != .unspecified else { return }
            // The new text size: the titles measured again, and every tab configured again (a
            // reload of the same tabs would otherwise skip it).
            strip.titleWidths = [:]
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
                    cell.configure(split: split, left: left, right: right, icons: dataSource)
                    cell.actions = splitActions(split)
                }
                return cell
            }
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: TabStripCell.reuseID, for: indexPath)
            if let self, let cell = cell as? TabStripCell, case .tab(let item) = items[id] {
                cell.configure(
                    item: item, isFocused: id == focusedTabID, isInOtherPane: id == otherID && id != focusedTabID, icons: dataSource
                )
                cell.onClose = { [weak self] in self?.close(id) }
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
            // One drop for the landing, however many moves the transaction holds.
            if !moves.isEmpty { Haptic.drop.play(in: view) }
            // The list now shows the dragged order: the reload below compares with that, so a
            // move the store refused is put back.
            shownOrder = transaction.finalSnapshot.itemIdentifiers
            tabPrefix = shownOrder.reduce(into: [0]) { $0.append($0[$0.count - 1] + (items[$1]?.tabs.count ?? 1)) }
            // After the reorder has been committed: a snapshot applied inside this handler
            // raises in UIKit (a crash on TestFlight while dragging a tab in the strip).
            DispatchQueue.main.async { [weak self] in self?.reloadTabs() }
        }
        reloadTabs()
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateItemWidth()
        collectionView.layoutIfNeeded()
        updateSnapInset()
        if fadeMask.frame != fade.bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fadeMask.frame = fade.bounds
            CATransaction.commit()
            updateFade(force: true)
        } else {
            // The tabs' width may have changed (a tab opened or closed).
            updateFade(force: false)
        }
        layoutOverflowCue()
        updateOverflowCue()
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
    }

    /// A strip that scrolls comes to rest with a whole tab at its leading edge, never a sliver of
    /// one (a cut plate read as a broken, empty tab; design review).
    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        guard let step = snapStep else { return }
        targetContentOffset.pointee.x = snapped(targetContentOffset.pointee.x, step: step)
    }

    /// One tab and the gap after it, where the strip scrolls; nil otherwise (it fits). The strip
    /// holds one mode's tabs, one section, so the steps are always even. Left to right only: in right to
    /// left the leading edge is the physical right, which these offsets don't measure from.
    private var snapStep: CGFloat? {
        guard view.effectiveUserInterfaceLayoutDirection == .leftToRight,
              collectionView.contentSize.width > collectionView.bounds.width + 1 else { return nil }
        let step = flow.itemSize.width + Self.tabGap
        return step > 0 ? step : nil
    }

    /// `x` on the nearest whole-tab offset, within the scroll range.
    private func snapped(_ x: CGFloat, step: CGFloat) -> CGFloat {
        let maxX = max(0, collectionView.contentSize.width + collectionView.contentInset.right - collectionView.bounds.width)
        return min(max((x / step).rounded() * step, 0), maxX)
    }

    /// The end of the scroll range on a whole-tab offset too: a little clear glass after the last
    /// tab, at most one tab's width, so the strip can rest with its first tab whole at either end.
    private func updateSnapInset() {
        var extra: CGFloat = 0
        if let step = snapStep {
            let maxX = collectionView.contentSize.width - collectionView.bounds.width
            extra = (maxX / step).rounded(.up) * step - maxX
        }
        if abs(collectionView.contentInset.right - extra) > 0.5 { collectionView.contentInset.right = extra }
    }

    /// Scrolls the focused tab into view, centered as near as whole-tab offsets allow.
    private func scrollToFocused(_ indexPath: IndexPath, animated: Bool) {
        guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return }
        updateSnapInset()
        guard let step = snapStep else {
            collectionView.scrollToItem(at: indexPath, at: .centeredHorizontally, animated: animated)
            return
        }
        let width = collectionView.bounds.width
        var x = snapped(frame.midX - width / 2, step: step)
        if frame.maxX > x + width { x = snapped(x + step, step: step) }
        if frame.minX < x { x = snapped(x - step, step: step) }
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
    /// its two). Shown as "+N" in that edge's fade, which fades in and out with the count.
    private func updateOverflowCue() {
        // Only while the tabs scroll: otherwise every tab is in view.
        guard collectionView.bounds.width > 0, tabPrefix.count > 1,
              collectionView.contentSize.width > collectionView.bounds.width + 1 else { return setHiddenCounts((0, 0)) }
        // Arithmetic, not the layout: it runs per scroll frame and in scrolls the collection view
        // makes inside its own layout pass, where asking the layout held the tabs at their old
        // widths. Every tab is one width and a split two and the gap between them, so entry `i`
        // starts `tabPrefix[i]` steps in.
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
        for index in 0..<(tabPrefix.count - 1) {
            let minX = start + CGFloat(tabPrefix[index]) * step
            let maxX = start + CGFloat(tabPrefix[index + 1]) * step - Self.tabGap
            if minX < low {
                counts.leading = tabPrefix[index + 1]
            } else if maxX > high {
                counts.trailing = total - tabPrefix[index]
                break
            }
        }
        setHiddenCounts(counts)
    }

    private func applyCountFont() {
        let size = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection).pointSize
        for label in [moreLeading, moreTrailing] {
            label.font = UIFont.monospacedDigitSystemFont(ofSize: size, weight: .semibold)
            label.layer.borderColor = Palette.tabPlateEdge.resolvedColor(with: traitCollection).cgColor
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

    /// Measures the entries' titles: the resting width becomes the widest any of them needs,
    /// between `FixedChoices.tabStripRestingItemWidth` and the widest a tab may be. Returns
    /// whether it changed.
    @discardableResult
    private func updateRestingItemWidth() -> Bool {
        let font = TabStripCell.titleFont(focused: true)
        let maximum = CGFloat(FixedChoices.tabStripItemWidth.maximum)
        var needed = CGFloat(FixedChoices.tabStripRestingItemWidth)
        for entry in items.values {
            for tab in entry.tabs where needed < maximum {
                let title = tab.compactTitle
                let width: CGFloat
                if let known = titleWidths[title] {
                    width = known
                } else {
                    width = ceil((title as NSString).size(withAttributes: [.font: font]).width)
                    titleWidths[title] = width
                }
                needed = max(needed, TabStripCell.width(fittingTitle: width))
            }
        }
        // Titles change as pages load: keep the cache near the tabs' own.
        if titleWidths.count > 2 * tabCount + 32 { titleWidths = [:] }
        let width = min(needed, maximum)
        guard width != restingItemWidth else { return false }
        restingItemWidth = width
        return true
    }

    /// The tabs share the strip's width, between the narrowest and the widest a tab may be.
    private func updateItemWidth() {
        let count = max(1, tabCount)
        // From the strip's own width: the tabs' view is laid out a pass later than the strip, so
        // its bounds are still the old ones when the strip has just grown.
        let available = view.bounds.width - (Self.sectionInset.left + Self.sectionInset.right)
        guard available > 0 else { return }
        let share = (available - CGFloat(count - 1) * Self.tabGap) / CGFloat(count)
        let limits = FixedChoices.tabStripItemWidth
        let width = floor(min(max(share, CGFloat(limits.minimum)), CGFloat(limits.maximum)))
        let size = CGSize(width: width, height: Self.touchHeight)
        guard flow.itemSize != size else { return }
        flow.itemSize = size
    }

    /// A split's entry is as wide as its two tabs and the gap between them.
    public func collectionView(
        _ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        let size = flow.itemSize
        guard let id = diffable.itemIdentifier(for: indexPath), case .split = items[id] else { return size }
        return CGSize(width: size.width * 2 + Self.tabGap, height: size.height)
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
            closeHalf: { [weak self] half in self?.close(half == 1 ? split.right : split.left) }
        )
    }

    /// Reads the tabs again and shows what changed; the focused tab scrolls into view when the
    /// focus moved. A change of mode swaps the whole list in one crossfade: the other mode's tabs
    /// never slide in among these.
    public func reloadTabs() {
        guard isViewLoaded else { return }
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
            return
        }
        Signposts.signposter.emitEvent(Signposts.tabListReload, "strip")
        reloadApplies += 1
        hasShownTabs = true
        shownOrder = order
        tabPrefix = shown.reduce(into: [0]) { $0.append($0[$0.count - 1] + $1.tabs.count) }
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
        let count = shown.reduce(0) { $0 + $1.tabs.count }
        let countChanged = count != tabCount
        items = next
        tabCount = count
        focusedID = focused
        focusedTabID = focusedTab
        otherID = other
        let restingChanged = updateRestingItemWidth()
        if countChanged || restingChanged {
            // The bar takes its new width first (the host lays it out), so the tabs keep theirs.
            onPreferredWidthChange?()
            updateItemWidth()
        }
        let animated = old.numberOfItems > 0 && view.window != nil && !modeChanged
        // Once the new tabs are laid out: before that the focused tab has no place to scroll to
        // (a restored session arrives after the strip's first layout).
        let apply: () -> Void = { [weak self] in
            guard let self else { return }
            diffable.apply(snapshot, animatingDifferences: animated) { [weak self] in
                guard let self else { return }
                // The edges from the tabs as they now stand: a close that leaves the tabs fitting
                // lifts the fade it set while they overflowed. Without this a strip shrunk to one
                // tab kept the trailing fade (the last layout pass still saw the closing tab), and
                // the lone tab read as a smear with no close button (owner, 2026-11-30: "a weird
                // gradient on the single tab bar").
                updateFade(force: false)
                updateOverflowCue()
                guard focusMoved || countChanged || modeChanged else { return }
                scrollFocusedIntoViewIfNeeded(animated: animated)
            }
        }
        if modeChanged, view.window != nil {
            // The tabs of the mode left go in one quick fade, the new ones come in with it.
            Motion.crossfadeMode(fade, changes: apply)
        } else {
            apply()
        }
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

    private func close(_ id: UUID) {
        Haptic.close.play()
        dataSource.closeTab(id)
        reloadTabs()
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
            if case .split(let split, let left, let right) = items[id] {
                return SplitEntryLook.menu(left: left, right: right, actions: splitActions(split))
            }
            var top: [UIMenuElement] = []
            if dataSource.canOpenInOtherPane, id != focusedTabID || otherID != nil {
                top.append(UIAction(title: "Open in Other Pane", image: UIImage(systemName: "rectangle.split.2x1")) { [weak self] _ in
                    self?.dataSource.openInOtherPane(id)
                    self?.reloadTabs()
                })
            }
            let close = UIAction(title: "Close Tab", image: UIImage(systemName: "xmark"), attributes: .destructive) { [weak self] _ in
                self?.close(id)
            }
            return UIMenu(children: top + [UIMenu(options: .displayInline, children: [close])])
        }
    }

    // MARK: Drag to reorder (within a list)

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
        guard let id = session.localDragSession?.items.first?.localObject as? UUID,
              let source = diffable.snapshot().sectionIdentifier(containingItem: id),
              let destination = destinationIndexPath, destination.section == source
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
        guard TabDrag.isLinkDrop(coordinator.session, ownTab: { [diffable] in diffable?.indexPath(for: $0) != nil }) else { return }
        let isPrivate = dataSource.dropsOpenPrivate
        TabDrag.loadLinks(coordinator.session) { [weak self] urls in self?.dataSource.openDropped(urls, private: isPrivate) }
    }
}

/// The strip's view: 34 pt high, it takes touches 5 pt above and below too, so each tab and New
/// Tab is a 44 pt target. A touch there goes to what is at the same x inside the strip.
private final class StripView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: 0, dy: -TabStripViewController.touchOutset).contains(point)
    }
}

/// One tab in the strip: the site tile, the title, and a close button on the focused tab.
final class TabStripCell: UICollectionViewCell, TabDragHeldCell {
    static let reuseID = "TabStripCell"
    var onClose: (() -> Void)?

    private let highlight = UIView()
    private let tile = SiteIconView(side: TabStripCell.tileSize, iconSide: TabStripCell.iconSize, radius: Radius.small)
    private let titleLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    var closeControls: [UIView] { [closeButton] }
    private var isInOtherPane = false
    private var isOnScreen = false
    /// The cell shows the tab on screen: a solid card ringed in Lagoon (its lift cuts outside
    /// the ring, `TabDragPreview.parameters(ringedPlate:)`).
    var showsOpaquePlate: Bool { isOnScreen }
    /// The tab the cell shows: a change of its mark animates only for the same tab.
    private var shownID: UUID?
    private static let tileSize: CGFloat = 22
    private static let iconSize: CGFloat = 16

    /// The title's font: semibold on the tab on screen.
    static func titleFont(focused: Bool) -> UIFont {
        UIFont.preferredFont(forTextStyle: .footnote).withWeight(focused ? .semibold : .regular)
    }

    /// The tab's width that shows a title `titleWidth` wide in full, with the close button's
    /// room (`layoutSubviews`).
    static func width(fittingTitle titleWidth: CGFloat) -> CGFloat {
        Spacing.s + tileSize + Spacing.s + titleWidth + Metrics.tapTarget
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        highlight.layer.cornerRadius = Radius.large
        highlight.layer.cornerCurve = .continuous
        contentView.addSubview(highlight)
        contentView.addSubview(tile)
        titleLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
        titleLabel.textColor = Palette.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        closeButton.setImage(
            UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2, scale: .small)),
            for: .normal
        )
        closeButton.tintColor = Palette.textSecondary
        closeButton.accessibilityLabel = "Close Tab"
        closeButton.addAction(UIAction { [weak self] _ in self?.onClose?() }, for: .primaryActionTriggered)
        Pointer.highlight(closeButton, .circle)
        contentView.addSubview(closeButton)
        Pointer.highlight(self, .rounded(Radius.large))
        isAccessibilityElement = true
        accessibilityIdentifier = "stripTab"
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (cell: TabStripCell, _) in cell.resolveBorder() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func prepareForReuse() {
        super.prepareForReuse()
        shownID = nil
    }

    func configure(item: TabGalleryItem, isFocused: Bool, isInOtherPane: Bool, icons: any SideTabsDataSource) {
        let sameTab = shownID == item.id
        shownID = item.id
        titleLabel.text = item.compactTitle
        titleLabel.font = Self.titleFont(focused: isFocused)
        tile.show(item, from: icons)
        let changes = {
            // Every tab is its own plate on the strip's glass, a gap of glass between two: the
            // one on screen a solid card ringed in Lagoon, the others a veil with a hairline (a
            // private tab on Night).
            self.highlight.backgroundColor = isFocused
                ? Palette.surface : (item.isPrivate ? Palette.privateTabPlate : Palette.tabPlate)
            self.highlight.layer.borderWidth = isFocused ? TabPlateEdge.onScreen : (isInOtherPane ? TabPlateEdge.otherPane : TabPlateEdge.hairline)
            self.closeButton.alpha = isFocused ? 1 : 0
        }
        // The card fades from the tab left to the tab chosen; nothing moves.
        if sameTab, isFocused != isOnScreen, window != nil {
            Motion.animate(Motion.quick, changes: changes)
        } else {
            UIView.performWithoutAnimation(changes)
        }
        isOnScreen = isFocused
        self.isInOtherPane = isInOtherPane
        // On Night a tab not on screen is a step brighter than the secondary ink, so a crowded
        // private strip still scans (design review, round 2).
        titleLabel.textColor = isFocused
            ? Palette.textPrimary : (item.isPrivate ? Palette.privateInactiveTitle : Palette.textSecondary)
        resolveBorder()
        closeButton.isHidden = !isFocused
        // No hand on each tab: the strip lists one mode, its glass says which (design
        // review, round 2: the marks cost the titles their room).
        accessibilityLabel = item.isPrivate ? "Private, \(item.displayTitle)" : item.displayTitle
        accessibilityValue = isFocused ? "Selected" : (isInOtherPane ? "In other pane" : nil)
        accessibilityTraits = isFocused ? [.button, .selected] : .button
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Close Tab") { [weak self] _ in
                self?.onClose?()
                return true
            },
        ]
        setNeedsLayout()
    }

    private func resolveBorder() {
        let color = isOnScreen ? Palette.accentOnGlass : (isInOtherPane ? UIColor.separator : Palette.tabPlateEdge)
        highlight.layer.borderColor = color.resolvedColor(with: traitCollection).cgColor
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        // The cell is the 44 pt touch target; the tab shows 30 pt high in its middle.
        let visible = bounds.insetBy(dx: 0, dy: max(0, (bounds.height - TabStripViewController.tabHeight) / 2))
        highlight.frame = visible
        let size = Self.tileSize
        tile.frame = CGRect(x: Spacing.s, y: (bounds.height - size) / 2, width: size, height: size)
        let closeWidth: CGFloat = closeButton.isHidden ? 0 : Metrics.tapTarget
        closeButton.frame = CGRect(x: bounds.width - closeWidth, y: 0, width: closeWidth, height: bounds.height)
        let titleX = tile.frame.maxX + Spacing.s
        titleLabel.frame = CGRect(
            x: titleX, y: 0, width: max(0, bounds.width - titleX - max(closeWidth, Spacing.s)), height: bounds.height
        )
    }
}
#endif

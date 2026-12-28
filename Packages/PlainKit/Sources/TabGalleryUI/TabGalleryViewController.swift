#if canImport(UIKit)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit
import WebEngine

/// From one profile's list to another's. `isForward`: further down the profiles' menu.
public struct ProfileStep {
    let from: ProfileID
    let to: ProfileID
    let isForward: Bool

    public init(from: ProfileID, to: ProfileID, isForward: Bool) {
        self.from = from
        self.to = to
        self.isForward = isForward
    }
}

/// The tab gallery: every open tab as a card (docs/plan.md, sections 5 and 6;
/// docs/research/arc-tab-switcher.md).
///
/// Compact width shows the app-switcher cascade: one row of page-shaped cards, later tabs on top,
/// scrolling sideways and resting with a card in the middle. Regular width shows pages of an
/// even-column grid that also scroll sideways. Everywhere: tap a card to open it, swipe it up to
/// close it, long-press it for its menu or to drag it to a new place. The gallery reads tabs from
/// its `TabGalleryDataSource` and sends every change back to it.
///
/// A plain scroll view supplies the physics (deceleration, rubber band, the system's projected
/// stop). The cards are its subviews, placed from the scroll offset on every frame with `center`
/// and `transform` only, so scrolling never runs a layout pass (docs/decisions.md).
///
/// The shell runs the open and close animations with `TabGalleryTransition`, which uses
/// `prepareForTransition(to:)`, `thumbnailFrame(for:in:)` and `setThumbnailHidden(for:)`.
public final class TabGalleryViewController: UIViewController {
    public let dataSource: any TabGalleryDataSource

    /// The last tab closed from the gallery. The shell goes straight to the search field
    /// (docs/ui-reference.md: no empty screen in between).
    public var onLastTabClosed: (() -> Void)?
    /// Opened over something that covers the page (a side pane with the whole width): Done and
    /// the empty space go back to it, as it was, with no zoom into the page (`done()`). Set by
    /// the shell each time the switcher opens.
    public var leavesToWhatItCovered = false

    private(set) var scrollView: GalleryScrollView!
    /// The tabs in order, as last read from the data source.
    private(set) var order: [UUID] = []
    private var items: [UUID: TabGalleryItem] = [:]
    /// Where each tab shows: its index (in the grid, past any hole a split card leaves), or its
    /// place in a reorder that is being dragged.
    private var slots: [UUID: Int] = [:]
    /// The tab in each slot; nil for the hole before a split card that would not fit its row.
    private var slotOrder: [UUID?] = []
    /// Split cards (the wide grid only): each half with its split and its partner. Two cards side
    /// by side at a seam, one ×, one menu, one swipe: one card, two units wide (section 6.1).
    private var pairs: [UUID: SplitHalf] = [:]

    struct SplitHalf: Equatable {
        var split: TabListSplit
        var partner: UUID
        var isLeft: Bool
    }
    private var selectedID: UUID?
    /// The card whose preview the transition stands in for.
    private var hiddenThumbnailID: UUID?
    /// The card whose edge a run's moving page draws (`setTransitionEdgeHidden`).
    private var edgeHiddenID: UUID?
    private let pipeline = ThumbnailPipeline()
    /// How each site icon the pipeline holds sits on its ground (`SiteIconStyle`), by its key: a
    /// few bytes a site, kept for the gallery's life as the pipeline's own cache is.
    private var iconStyles: [ThumbnailPipeline.Key: SiteIconStyle] = [:]
    private(set) var metrics = TabGalleryMetrics(width: 0, height: 0, isCompactWidth: true, titleLineHeight: 20)

    /// Cards on screen, by tab.
    private(set) var cards: [UUID: TabCardView] = [:]
    /// Hidden cards ready for reuse.
    private var pool: [TabCardView] = []
    let motion = CardMotion()
    private var warmedRange: ClosedRange<Int>?
    private var dragStartOffset: CGFloat = 0
    /// Where the scroll is heading after a release, so a release with no speed still snaps.
    private var snapTarget: CGFloat?
    /// The tab being dragged to a new place, and where it would land (its index among the other
    /// tabs). A split card drags as one: `id` is its left half, and its right half rides along.
    var reorder: (id: UUID, slot: Int)?
    /// The tabs the drag lifted (`reorderGroup` at the lift). A drag whose card changes under it
    /// (its split separated or swapped elsewhere, a fold to the cascade, which has no split cards)
    /// is cancelled rather than dropping a different pair or half of one.
    var reorderCarried: [UUID] = []
    var autoScroll: AutoScroller?
    /// The card a drag lifted: hidden until its preview lands.
    private var liftedID: UUID?
    /// The blurred, dimmed page behind the cards.
    private let backdrop = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterialDark))
    /// Clips the cards on the side of the system's vertical bar (the Duo's outer screen), where
    /// the next card in the cascade would otherwise run under the bar and its status icons; the
    /// page never goes there either, so the zoom between page and card loses nothing. Every
    /// other side runs to the screen's edge, as the app switcher's cards do past the Dynamic
    /// Island in landscape (UX audit, 2026-11-27).
    private let cardClip = UIView()
    /// The list the ground is drawn for; nil before the first.
    private var isShowingPrivate: Bool?
    private let shade = GalleryShade(frame: .zero)
    /// The last tab just closed and the shell is taking the gallery away: no empty state meanwhile.
    private var isLeavingEmpty = false
    /// A swipe up on the empty space: back to the page.
    private var backgroundSwipe: UIPanGestureRecognizer?
    /// Cards rising away after a close, with where they sit on screen.
    private var departing: [ObjectIdentifier: (card: TabCardView, screenX: CGFloat)] = [:]
    /// Another profile's cards on their way in.
    private(set) weak var cardsTurn: CardsTurn?
    private var turningStep: ProfileStep?
    /// The cards as the profiles' menu was pressed, for the turn it may start, and where they were.
    private(set) var cardsPicture: (view: UIView, offset: CGPoint, size: CGSize)?
    /// Card closes whose reflow or departing flight has not yet finished (tests).
    private(set) var pendingCardCloses = 0

    let bottomBar = GalleryBottomBar()
    /// The grid's pages, as dots between the cards and the bar.
    private let pageDots = GalleryPageDots()
    /// Reopen after a close, or "3 tabs archived · Show" once after an archive pass.
    private let toast = ToastView()
    private let emptyView = GalleryEmptyView()
    /// The profile switcher over the cards, with a second profile.
    let profileButton = GalleryProfileButton()
    private var scrollInterval: OSSignpostIntervalState?
    private var didFocusSelection = false

    /// How much of the page's top a floating bar covers (the Duo's inner top bar). Thumbnails
    /// leave it out, so cards take the shape of the rest of the page and a thumbnail fills its
    /// card the way the zoom draws it. Set by the shell before the gallery shows.
    public var pageTopInset: CGFloat = 0 {
        didSet { if pageTopInset != oldValue, isViewLoaded { view.setNeedsLayout() } }
    }

    /// Short forms for the titles cards cut (docs/decisions.md, "Short tab titles"); nil shows
    /// every title cut. Set by the shell before the gallery shows.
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
    /// Refits the cards' titles when a short title arrives, never under a finger.
    private lazy var shortTitleRefresh = ShortTitleRefresh(isTouching: { [weak self] in self?.isTouching ?? false }) { [weak self] in
        self?.cards.values.forEach { $0.refitTitle() }
    }

    public init(dataSource: any TabGalleryDataSource) {
        self.dataSource = dataSource
        super.init(nibName: nil, bundle: nil)
    }

    isolated deinit {
        if let shortTitleObserver { NotificationCenter.default.removeObserver(shortTitleObserver) }
        for entry in Array(departing.values) {
            entry.card.finishFlight()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: View

    override public func loadView() {
        let root = UIView()
        // Like the app switcher (and Arc): the cards float over the page they came from, blurred
        // and dimmed, so the gallery reads as a layer over the browser. Always dark: the titles
        // and the bar read the same in either appearance.
        root.backgroundColor = .clear
        root.overrideUserInterfaceStyle = .dark
        // Titles and the bar stop growing at the pill's cap; past it they would crowd the cards.
        root.maximumContentSizeCategory = .extraExtraExtraLarge
        backdrop.frame = root.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.contentView.backgroundColor = Palette.galleryDim
        root.addSubview(backdrop)
        // Depth under the cards: the blur deepens toward the bottom, where the bar floats, so the
        // backdrop is not one flat slate and the bar's glyphs stand out.
        shade.frame = root.bounds
        shade.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.contentView.addSubview(shade)
        view = root

        let scroll = GalleryScrollView()
        scroll.backgroundColor = .clear
        scroll.delegate = self
        scroll.decelerationRate = .normal
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.alwaysBounceVertical = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delaysContentTouches = false
        scroll.accessibilityIdentifier = "tabGallery"
        scroll.accessibilityProvider = self
        // The cards scroll sideways and nothing passes under the top: the system's edge effect only
        // drew a line across the cards' picture as they turn to another profile's.
        scroll.topEdgeEffect.isHidden = true
        cardClip.clipsToBounds = true
        root.addSubview(cardClip)
        cardClip.addSubview(scroll)
        scrollView = scroll
        root.addInteraction(UIDropInteraction(delegate: self))
        // Like the app switcher: a tap or a swipe up on the space around the cards goes back to
        // the tab on screen, never to another mode (`backgroundTapped`).
        let backgroundTap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped))
        backgroundTap.delegate = self
        scroll.addGestureRecognizer(backgroundTap)
        let backgroundSwipe = UIPanGestureRecognizer(target: self, action: #selector(backgroundSwiped(_:)))
        backgroundSwipe.delegate = self
        scroll.addGestureRecognizer(backgroundSwipe)
        self.backgroundSwipe = backgroundSwipe

        motion.onFrame = { [weak self] in self?.layoutCards() }

        emptyView.button.addAction(UIAction { [weak self] _ in self?.newTab() }, for: .primaryActionTriggered)
        root.addSubview(emptyView)

        bottomBar.newTabButton.addAction(UIAction { [weak self] _ in self?.newTab() }, for: .primaryActionTriggered)
        bottomBar.modeSwitch.onSelect = { [weak self] isPrivate in self?.showPrivate(isPrivate) }
        bottomBar.showsPrivateButton = dataSource.supportsPrivateTabs
        bottomBar.doneButton.addAction(UIAction { [weak self] _ in self?.done() }, for: .primaryActionTriggered)
        bottomBar.menuButton.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.galleryMenuItems() ?? [])
        }])
        bottomBar.menuButton.showsMenuAsPrimaryAction = true
        root.addSubview(bottomBar)

        pageDots.isHidden = true
        root.addSubview(pageDots)

        root.addSubview(toast)

        profileButton.isHidden = true
        profileButton.button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            Signposts.signposter.emitEvent(Signposts.galleryMenu, "profiles")
            completion(self?.dataSource.profileMenuElements() ?? [])
        }])
        profileButton.button.addAction(UIAction { [weak self] _ in self?.pictureCards() }, for: .touchDown)
        profileButton.button.addAction(
            UIAction { [weak self] _ in self?.dropPictureWithoutMenu() }, for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )
        profileButton.button.onMenuGone = { [weak self] in self?.cardsPicture = nil }
        root.addSubview(profileButton)
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitHorizontalSizeClass.self]) {
            (gallery: TabGalleryViewController, _) in
            gallery.view.setNeedsLayout()
        }
        reloadTabs(animated: false)
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        didFocusSelection = false
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        dropCardsTurn()
        // Leaving the window stops a departing card's update link; finish any running close
        // flight now so the card retires to the pool and `gallery.cardClose` ends.
        finishClosing()
    }

    /// A sheet or a question comes up over the cards.
    public var onPresent: (() -> Void)?

    override public func present(_ viewController: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        onPresent?()
        super.present(viewController, animated: animated, completion: completion)
    }

    private func finishClosing() {
        for entry in Array(departing.values) { entry.card.finishFlight() }
    }

    /// Gets a kept gallery ready to show again (or a new one ready ahead of time): the current
    /// tabs, no leftover toast, drag or motion, the selected tab in focus, laid out. The shell
    /// keeps one gallery for the app's life and shows it again, so its cards and decoded
    /// pictures are there on the first frame (docs/research/perf-gallery-swipe.md).
    public func prepareToShow() {
        loadViewIfNeeded()
        if reorder != nil { cancelReorder() }
        dropCardsTurn()
        toast.hide(animated: false)
        isLeavingEmpty = false
        motion.reset()
        view.alpha = 1
        setControlsHeld(false)
        for content in transitionContent {
            content.transform = .identity
            content.alpha = 1
        }
        setThumbnailHidden(for: nil)
        setHeaderFade(1)
        setBackdropFade(1)
        didFocusSelection = false
        reloadTabs(animated: false)
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    override public func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        let barEdge = traitCollection.verticalBarEdge
        let rightToLeft = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let barOnLeft = (barEdge == .leading && !rightToLeft) || (barEdge == .trailing && rightToLeft)
        let barOnRight = (barEdge == .trailing && !rightToLeft) || (barEdge == .leading && rightToLeft)
        let clipLeft = barOnLeft ? safe.left : 0
        let clipRight = barOnRight ? safe.right : 0
        let clip = CGRect(x: clipLeft, y: 0, width: max(0, bounds.width - clipLeft - clipRight), height: bounds.height)
        if cardClip.frame != clip {
            dropCardsTurn()
            cardClip.frame = clip
        }
        // Size and center, not the frame: the open and close transitions zoom the scroll view
        // with a transform, and a layout pass mid-zoom must not undo it. It keeps the root's
        // coordinates inside the clip.
        if scrollView.bounds.size != bounds.size { scrollView.bounds.size = bounds.size }
        let center = CGPoint(x: bounds.midX - clip.minX, y: bounds.midY)
        if scrollView.center != center { scrollView.center = center }

        // Floating controls center on the safe area: on the Duo's outer screen the system's
        // vertical bar takes one side.
        let midX = (safe.left + (bounds.width - safe.right)) / 2
        let barSize = bottomBar.fit(width: bounds.width - safe.left - safe.right - Spacing.m * 2)
        let barBottom = bounds.height - max(safe.bottom, Spacing.l)
        bottomBar.frame = CGRect(
            x: (midX - barSize.width / 2).rounded(), y: barBottom - barSize.height,
            width: barSize.width, height: barSize.height
        )
        // The dots sit in the middle of the margin between the cards and the bar, so they take
        // no room from the cards and nothing moves when a second page appears.
        let dotsSize = pageDots.sizeThatFits(bounds.size)
        pageDots.frame = CGRect(
            x: (midX - dotsSize.width / 2).rounded(),
            y: (bottomBar.frame.minY - (TabGalleryMetrics.margin + dotsSize.height) / 2).rounded(),
            width: dotsSize.width, height: dotsSize.height
        )
        let toastWidth = min(bounds.width - safe.left - safe.right - Spacing.l * 2, FixedChoices.toastWidth)
        toast.frame = CGRect(
            x: (midX - toastWidth / 2).rounded(), y: bottomBar.frame.minY - Spacing.s - Metrics.tapTarget,
            width: toastWidth, height: Metrics.tapTarget
        )
        let profileSize = profileButton.sizeThatFits(CGSize(width: min(bounds.width - Spacing.xl * 2, 280), height: bounds.height))
        profileButton.frame = CGRect(
            x: (midX - profileSize.width / 2).rounded(), y: safe.top + Spacing.s,
            width: profileSize.width, height: profileSize.height
        )
        let emptySize = emptyView.sizeThatFits(CGSize(width: min(bounds.width - Spacing.xl * 2, 360), height: bounds.height))
        emptyView.frame = CGRect(
            x: (midX - emptySize.width / 2).rounded(), y: ((bounds.height - emptySize.height) / 2).rounded(),
            width: emptySize.width, height: emptySize.height
        )

        let next = TabGalleryMetrics(
            width: bounds.width, height: bounds.height,
            safeTop: safe.top, safeLeft: safe.left, safeBottom: safe.bottom, safeRight: safe.right,
            isCompactWidth: traitCollection.horizontalSizeClass != .regular,
            titleLineHeight: TabCardView.titleFont(for: view.traitCollection).lineHeight,
            bottomChrome: max(0, bounds.height - safe.bottom - bottomBar.frame.minY),
            // With a second profile the switcher's room stays reserved, private list or not, so
            // the cards never jump when it hides.
            topChrome: dataSource.profileCount > 1 ? GalleryProfileButton.reserve : 0,
            // A zoom measured the cards where they are: what the tab count decides (a lone card
            // centered, the sparse grid) waits for its end (`setTransitionLock`).
            centeredRow: isTransitionLocked ? metrics.centeredRow : (slotCount == 1 ? 1 : 0),
            pageTopInset: pageTopInset,
            occludedTop: occludedTop(within: clip),
            tabCount: isTransitionLocked ? metrics.tabCount : slotCount
        )
        if next != metrics { apply(next) }
        if !didFocusSelection, bounds.width > 0 {
            didFocusSelection = true
            if let selectedID, let slot = slots[selectedID] { scroll(to: metrics.restingOffset(for: slot), animated: false) }
        }
        layoutCards()
        updatePageDots()
    }

    /// The bottom edge of the sensor regions the system reports over the top of the cards' area
    /// (`UIView.occlusions`): the camera of the Duo's outer screen sits below the
    /// safe area's top, where the cascade's next card ran under it. Regions inside the safe area
    /// (an island, the inner screen's status items) change nothing. Bounded, so an unexpected
    /// region can never squeeze the cards.
    private func occludedTop(within clip: CGRect) -> CGFloat {
        let bounds = view.bounds
        var top: CGFloat = 0
        for frame in view.occlusions {
            guard frame.maxX > clip.minX, frame.minX < clip.maxX, frame.minY < bounds.height / 4 else { continue }
            top = max(top, frame.maxY)
        }
        return min(top, bounds.height / 5)
    }

    /// The dots under the grid: how many pages, and which one shows.
    private func updatePageDots() {
        let pages = metrics.style == .grid && metrics.width > 0 ? metrics.stopCount(for: slotCount) : 0
        let page = pages > 1 ? Int((scrollView.contentOffset.x / metrics.snapUnit).rounded()) : 0
        if pageDots.set(pageCount: pages, currentPage: page) { view.setNeedsLayout() }
    }

    /// New bounds, size class or text size: same tab in focus, every card resized.
    private func apply(_ next: TabGalleryMetrics) {
        let anchor = metrics.width > 0 ? focusedSlot() : nil
        let oldThumbnail = CGSize(width: metrics.cardWidth, height: metrics.thumbnailHeight)
        metrics = next
        // A new width or style (a fold, a rotation): split cards follow it (the cascade has
        // none), before anything is placed.
        let previousPairs = pairs
        pairs = splitHalves(in: order, style: next.style)
        slots = restingSlots()
        slotOrder = makeSlotOrder(slots)
        if previousPairs != pairs {
            for (id, card) in cards where previousPairs[id] != pairs[id] { configure(card, id: id) }
        }
        if let reorder, reorderGroup(reorder.id) != reorderCarried { cancelReorder() }
        // The cascade's flicks slow down sooner than a list's (`FixedChoices.galleryCascadeDeceleration`,
        // UIKit's `.fast`; it honors only its two rates).
        let deceleration = next.style == .cascade
            ? UIScrollView.DecelerationRate(rawValue: CGFloat(FixedChoices.galleryCascadeDeceleration)) : .normal
        if scrollView.decelerationRate != deceleration { scrollView.decelerationRate = deceleration }
        motion.reset()
        updateContentSize()
        if let anchor { scroll(to: metrics.restingOffset(for: anchor), animated: false) }
        for card in pool {
            card.setSize(metrics.cardSize, headerHeight: metrics.headerHeight, siteColumn: metrics.siteColumnShare)
        }
        for (id, card) in cards {
            card.setSize(cardSize(for: id), headerHeight: metrics.headerHeight, siteColumn: metrics.siteColumnShare)
        }
        if oldThumbnail != CGSize(width: metrics.cardWidth, height: metrics.thumbnailHeight) {
            for (id, card) in cards { configure(card, id: id) }
        }
    }

    /// Resting places: one per card, and one per hole a split card leaves.
    var slotCount: Int { slotOrder.count }

    private func updateContentSize() {
        let size = CGSize(width: metrics.contentWidth(for: slotCount), height: max(1, metrics.height))
        if scrollView.contentSize != size { scrollView.contentSize = size }
    }

    /// The slot at rest in the middle (cascade) or first on the page (grid).
    private func focusedSlot() -> Int {
        guard !order.isEmpty else { return 0 }
        let stop = Int((scrollView.contentOffset.x / metrics.snapUnit).rounded())
        let slot = metrics.style == .cascade ? stop : stop * metrics.cardsPerPage
        return min(max(slot, 0), slotCount - 1)
    }

    /// Jumps or scrolls to `offset`, stopping any scroll in flight.
    private func scroll(to offset: CGFloat, animated: Bool) {
        let clamped = min(max(offset, 0), metrics.maxOffset(for: slotCount))
        snapTarget = nil
        // Under Reduce Motion a jump the user did not drive lands at once.
        scrollView.setContentOffset(CGPoint(x: clamped, y: 0), animated: animated && !Motion.prefersCrossfade)
    }

    // MARK: Placing cards

    /// Places every card that shows at the current scroll offset, from its slot and the motion
    /// still running. Runs on every scroll frame: position, transform, z order, a title's alpha
    /// and a mask width only, and only for the few cards on screen.
    func layoutCards() {
        guard metrics.width > 0, isViewLoaded else { return }
        let offset = scrollView.contentOffset.x + motion.scrollShift
        let contentX = scrollView.contentOffset.x
        var shown = Set<UUID>()
        shown.reserveCapacity(12)

        func place(_ id: UUID) {
            guard !shown.contains(id), let index = slots[id] else { return }
            // A card a transition holds above its page is placed by the transition until it is back.
            if heldCards[id] != nil {
                shown.insert(id)
                return
            }
            let slot = CGFloat(index) + motion.slotOffset(id)
            var placement = metrics.placement(slot: slot, offset: offset)
            // A split card's halves share its slot, side by side at the seam.
            if metrics.style == .grid, let half = pairs[id] {
                placement.center.x += half.isLeft ? -metrics.splitHalfOffset : metrics.splitHalfOffset
            }
            let appear = motion.appearance(id)
            let scale = placement.scale * (0.92 + 0.08 * appear)
            let halfWidth = metrics.cardWidth * scale / 2
            guard placement.center.x + halfWidth > -1, placement.center.x - halfWidth < metrics.width + 1 else { return }
            if metrics.style == .cascade, !CascadeCurve.visibleRange.contains(placement.r) { return }
            shown.insert(id)
            let card = cards[id] ?? dequeueCard(for: id)
            let center = CGPoint(x: (placement.center.x + contentX).rounded(toScale: 3), y: placement.center.y)
            if card.center != center { card.center = center }
            let transform = scale == 1 ? CGAffineTransform.identity : CGAffineTransform(scaleX: scale, y: scale)
            if card.transform != transform { card.transform = transform }
            if card.alpha != appear { card.alpha = appear }
            let bodyAlpha: CGFloat = isLifted(id) ? 0 : 1
            if card.body.alpha != bodyAlpha { card.body.alpha = bodyAlpha }
            // Later tabs lie on top; a card being dragged rides above everything.
            let z = reorder.map { reorderGroup($0.id).contains(id) } == true ? 10_000 : slot
            if card.layer.zPosition != z { card.layer.zPosition = z }

            if metrics.style == .cascade {
                // The part of the card not under the next one, and on screen.
                let left = placement.center.x - halfWidth
                var right = min(placement.center.x + halfWidth, metrics.width - metrics.safeRight)
                if index + 1 < slotCount {
                    let next = metrics.placement(slot: slot + 1, offset: offset)
                    right = min(right, next.center.x - metrics.cardWidth * next.scale / 2)
                }
                let visible = max(0, right - max(left, metrics.safeLeft))
                let fraction = visible / max(1, halfWidth * 2)
                card.setHeader(titleAlpha: CardTitle.alpha(visibleFraction: fraction), visibleWidth: visible / scale)
            } else {
                card.setHeader(titleAlpha: 1, visibleWidth: card.size.width)
            }
        }

        let range = metrics.candidateRange(offset: offset, count: slotCount)
        if let range {
            for index in range {
                guard let id = slotOrder[index] else { continue }
                place(id)
                if let partner = pairs[id]?.partner { place(partner) }
            }
        }
        if reorder != nil || motion.hasMovingCards {
            // Cards moving between places, and every card while a reorder shuffles slots: their
            // slot can be far from their index.
            motion.forEachMovingCard { id, _ in place(id) }
            if let reorder { reorderGroup(reorder.id).forEach(place) }
        }
        for (id, card) in cards where !shown.contains(id) && !card.isSwiping && heldCards[id] == nil {
            recycle(card, id: id)
        }
        for (_, leaving) in departing {
            let x = contentX + leaving.screenX
            if leaving.card.center.x != x { leaving.card.center.x = x }
        }
        if let range { warm(around: range) }
    }

    private func dequeueCard(for id: UUID) -> TabCardView {
        let card: TabCardView
        if let reused = pool.popLast() {
            card = reused
            card.isHidden = false
        } else {
            card = TabCardView()
            card.body.addInteraction(UIContextMenuInteraction(delegate: self))
            let drag = UIDragInteraction(delegate: self)
            // Isolated UI tests that only open a card's menu turn the lift off, so XCUITest does
            // not wait 60 s for idle under the menu (`TestIsolation.disablesMenuDrag`).
            drag.isEnabled = !TestIsolation.disablesMenuDrag
            card.body.addInteraction(drag)
            scrollView.addSubview(card)
        }
        card.setSize(cardSize(for: id), headerHeight: metrics.headerHeight, siteColumn: metrics.siteColumnShare)
        card.setHeaderFade(headerFade)
        cards[id] = card
        configure(card, id: id)
        return card
    }

    private func recycle(_ card: TabCardView, id: UUID) {
        cards[id] = nil
        card.prepareForReuse()
        card.isHidden = true
        pool.append(card)
    }

    /// Starts decoding the previews a scroll is about to reach.
    private func warm(around range: ClosedRange<Int>) {
        guard warmedRange != range else { return }
        warmedRange = range
        let lo = max(0, range.lowerBound - 4), hi = min(slotCount - 1, range.upperBound + 4)
        guard lo <= hi else { return }
        for index in lo...hi {
            guard let first = slotOrder[index] else { continue }
            for id in [first] + [pairs[first]?.partner].compactMap({ $0 }) {
            guard let item = items[id] else { continue }
            pipeline.warm(thumbnailKey(for: item)) { [dataSource] in await dataSource.thumbnail(for: id) }
            let iconKey = faviconKey(for: item)
            pipeline.warm(iconKey) { [weak self, dataSource] in await self?.loadIcon(iconKey, for: id, from: dataSource) }
            }
        }
    }

    // MARK: Data

    /// Reads the tabs again and applies the difference. Call it when tabs change outside the
    /// gallery (a title, a thumbnail, a tab opened elsewhere).
    public func reloadTabs(animated: Bool) {
        reloadTabs(animated: animated, completion: nil)
    }

    private func reloadTabs(animated: Bool, completion: (() -> Void)?) {
        guard isViewLoaded else { completion?(); return }
        cardsPicture = nil
        let state = Signposts.signposter.beginInterval(Signposts.galleryReload)
        let tabs = dataSource.tabs
        let previous = items
        let previousSlots = slots
        let oldSelection = selectedID
        order = tabs.map(\.id)
        // Split cards for the style the cards will have (the grid; the cascade has none): a
        // split's two tabs are one card, one slot.
        var next = metrics
        let previousPairs = pairs
        pairs = splitHalves(in: order, style: next.style)
        // A lone card sits centered (the New Tab button is under it, in the bar): in the grid,
        // going to or from it moves every card at once, so the change crossfades instead of
        // sliding from slot to slot.
        // What the card count decides in the grid: a lone card centered, a few cards on a wide
        // screen larger and centered. A zoom under way measured the cards where they are, so
        // these wait for its end (`setTransitionLock` reads the tabs again).
        let entryCount = order.count - pairs.count / 2
        if !isTransitionLocked {
            next.centeredRow = entryCount == 1 ? 1 : 0
            next.tabCount = entryCount
        }
        var nextItems: [UUID: TabGalleryItem] = [:]
        nextItems.reserveCapacity(tabs.count)
        for tab in tabs { nextItems[tab.id] = tab }
        var nextSlots = slotMap(order)
        if let current = reorder {
            if nextItems[current.id] != nil, reorderGroup(current.id) == reorderCarried {
                // A drag is under way (a title changed meanwhile): the cards keep making room.
                let carried = reorderGroup(current.id)
                var arranged = order.filter { !carried.contains($0) }
                let slot = min(current.slot, arranged.count)
                arranged.insert(contentsOf: carried, at: slot)
                nextSlots = slotMap(arranged)
                reorder = (current.id, slot)
            } else {
                cancelReorder()
            }
        }
        items = nextItems
        slots = nextSlots
        slotOrder = makeSlotOrder(nextSlots)
        selectedID = dataSource.selectedTabID
        let centeredRow = next.centeredRow
        // The sparse grid coming, going or changing its rows moves every card as well: one
        // crossfade, with the new sizes inside it.
        let regrids = animated && metrics.style == .grid && (
            metrics.centeredRow != centeredRow || metrics.isSparse != next.isSparse || metrics.centeredRows != next.centeredRows
        )
        let resized: TabGalleryMetrics? = next.cardSize != metrics.cardSize && metrics.width > 0 ? next : nil
        if resized == nil { metrics = next } else if !animated { apply(next) }

        let oldOffset = scrollView.contentOffset.x
        updateContentSize()
        let maxOffset = metrics.maxOffset(for: slotCount)
        let moves = animated && !Motion.prefersCrossfade && metrics.width > 0

        // Cards whose tab left the list: they rise away when animated (a close from elsewhere).
        for (id, card) in cards where nextItems[id] == nil {
            cards[id] = nil
            motion.forget(id)
            depart(card, animated: moves)
        }

        if moves {
            // Each card near the screen shows where it was and springs to its new place. Cards
            // far off screen just take their place: nobody sees them move.
            let near = metrics.candidateRange(offset: min(oldOffset, maxOffset), count: slotCount)
                .map { ($0.lowerBound - 6)...($0.upperBound + 6) }
            for (id, slot) in nextSlots {
                if let old = previousSlots[id] {
                    guard old != slot, let near, near.contains(slot) || near.contains(old) else { continue }
                    motion.displace(id, by: CGFloat(old - slot))
                } else if !previousSlots.isEmpty {
                    motion.grow(id)
                }
            }
            if oldOffset > maxOffset {
                // The content got shorter under the scroll position: the cards stay where they
                // are and ease into the new resting place.
                scroll(to: maxOffset, animated: false)
                motion.shiftScroll(by: oldOffset - maxOffset)
            }
        } else {
            // Only a change of order lands at once; a new title or selection leaves running
            // motion alone (a card tapped mid-reflow opens from where it is on screen).
            if previousSlots != nextSlots { motion.reset() }
            if oldOffset > maxOffset { scroll(to: maxOffset, animated: false) }
        }

        // Cards whose content changed are configured again.
        for (id, card) in cards {
            guard let item = nextItems[id] else { continue }
            // A split made, separated or swapped changes a card's ×, swipe and menu too.
            if previous[id] != item || id == oldSelection || id == selectedID || previousPairs[id] != pairs[id] {
                configure(card, id: id)
            }
        }
        let finish = {
            Signposts.signposter.endInterval(Signposts.galleryReload, state)
            completion?()
        }
        if animated, Motion.prefersCrossfade || regrids {
            if regrids { motion.reset() }
            Motion.crossfade(scrollView, changes: {
                if let resized { self.apply(resized) }
                self.layoutCards()
            }, completion: finish)
        } else {
            layoutCards()
            motion.run(in: view, completion: finish)
        }
        updateChrome()
        updatePageDots()
    }

    /// A card whose tab is gone rises off the screen, then goes back to the pool. While it flies
    /// it keeps its place on screen, even when the scroll offset moves under it.
    private func depart(_ card: TabCardView, animated: Bool, completion: (() -> Void)? = nil) {
        releaseHeldCard(card)
        guard animated else {
            retire(card)
            completion?()
            return
        }
        departing[ObjectIdentifier(card)] = (card, card.center.x - scrollView.contentOffset.x)
        card.throwAway { [weak self, weak card] in
            if let self, let card {
                departing[ObjectIdentifier(card)] = nil
                retire(card)
            }
            completion?()
        }
    }

    /// A card that left for good goes back to the pool without changing the scroll position or
    /// crossfading the gallery.
    private func retire(_ card: TabCardView) {
        releaseHeldCard(card)
        card.prepareForReuse()
        card.isHidden = true
        pool.append(card)
    }

    /// Runs any departing cards' close flights to completion in 120 Hz steps without a display,
    /// invoking their retire completion path (tests).
    func settleDeparturesForTesting() {
        for entry in Array(departing.values) {
            entry.card.settleFlightForTesting()
        }
    }

    private func updateChrome() {
        let isPrivate = dataSource.isShowingPrivateTabs
        // Private tabs: Coal paper over the page, not a tinted blur (a white page behind it read
        // as grey fog), and no shade: the paper is the ground.
        if isShowingPrivate != isPrivate {
            isShowingPrivate = isPrivate
            view.setPrivateAccent(isPrivate)
            if isPrivate {
                Paper.apply(to: backdrop.contentView, private: true)
            } else {
                backdrop.contentView.backgroundColor = Palette.galleryDim
            }
            shade.isHidden = isPrivate
            toast.setPrivate(isPrivate)
            emptyView.setPrivate(isPrivate)
        }
        // The switch names both lists with their counts; only a new digit count lays out again.
        if dataSource.supportsPrivateTabs, bottomBar.setMode(
            isPrivate: isPrivate,
            regularCount: isPrivate ? dataSource.cardCount(private: false) : slotCount,
            privateCount: isPrivate ? slotCount : dataSource.cardCount(private: true)
        ) {
            view.setNeedsLayout()
        }
        let isEmpty = items.isEmpty
        // VoiceOver hears how many tabs there are, cards off screen included.
        scrollView.accessibilityValue = String(localized: "\(items.count) tabs")
        if !isEmpty { isLeavingEmpty = false }
        emptyView.isHidden = !isEmpty || isLeavingEmpty
        // With the private toggle, the bar stays: it is the way between regular and private tabs.
        bottomBar.isHidden = isEmpty && !dataSource.supportsPrivateTabs
        // Each control by docs/state-rules.md §6, each at its one place; while a finger is on the
        // gallery a change waits for no one and lands without motion.
        let rules = GalleryRules(galleryState)
        if bottomBar.setShown(menu: rules.more, newTab: rules.newTabButton, done: rules.done) {
            let atRest = { [weak self] in
                guard let self else { return false }
                return !isTouching && view.window != nil && !view.isHidden
            }
            // A list that lands without motion (another profile's) brings its whole row with it, in one
            // step: controls of two lists drawn over each other cannot be read.
            bottomBar.animateRowChange(animated: UIView.areAnimationsEnabled && atRest(), canAnimate: atRest) { [weak self] in
                guard let self else { return }
                view.setNeedsLayout()
                view.layoutIfNeeded()
            }
        }
        profileButton.isHidden = !rules.profileSwitcher
        if rules.profileSwitcher, profileButton.title != dataSource.profileTitle {
            profileButton.title = dataSource.profileTitle
            view.setNeedsLayout()
        }
        if !isPrivate, emptyView.setText(dataSource.emptyListText) { view.setNeedsLayout() }
        if (dataSource.profileCount > 1 ? GalleryProfileButton.reserve : 0) != metrics.topChrome { view.setNeedsLayout() }
        // Another profile's emptied list keeps its Reopen (`listEmptied`).
        if isEmpty, !dataSource.staysOnEmptyList {
            toast.hide(animated: false)
        }
    }

    /// A finger is on the gallery: scrolling, lifting a card or dragging one to a new place.
    private var isTouching: Bool {
        scrollView.isTracking || scrollView.isDecelerating || reorder != nil || cards.values.contains { $0.isSwiping }
    }

    /// The shown list in the terms of the state rules.
    private var galleryState: GalleryState {
        var state = GalleryState()
        // Cards, not tabs: a split's two tabs are one card in the grid (`pairs`).
        state.listCount = items.count - pairs.values.count { !$0.isLeft }
        state.closableCount = items.values.count { !$0.isPinned }
        state.isPrivateList = dataSource.isShowingPrivateTabs
        // A list with no tabs but the fallback on screen: Done goes back to its "no tabs" screen.
        state.selectionInList = selectedID.map { items[$0] != nil } ?? false || dataSource.selectedIsListFallback
        state.hasClosed = dataSource.canReopenClosedTab
        state.hasArchived = dataSource.canShowArchive
        state.profileCount = dataSource.profileCount
        state.canSearch = dataSource.canSearchTabs
        state.hasOtherDevices = dataSource.hasOtherDevices
        return state
    }

    /// A card's size: a split card's halves share one card's width at the seam, so each pane
    /// shows at a whole page's scale on any other card (owner, 2026-12-01: "One card wide, same
    /// scale").
    private func cardSize(for id: UUID) -> CGSize {
        guard metrics.style == .grid, pairs[id] != nil else { return metrics.cardSize }
        return CGSize(width: metrics.splitHalfWidth, height: metrics.cardSize.height)
    }

    private func configure(_ card: TabCardView, id: UUID) {
        guard let item = items[id] else { return }
        let half = pairs[id]
        card.setSize(cardSize(for: id), headerHeight: metrics.headerHeight, siteColumn: metrics.siteColumnShare)
        // A split on screen is marked whole: both its pages are what the window shows.
        let hidden = hiddenThumbnailID.map { $0 == id || pairs[$0]?.partner == id } ?? false
        card.configure(
            item: item, isSelected: id == selectedID || half?.split.isOnScreen == true, hidesThumbnail: hidden,
            marksSelection: selectionRingWidth > 0, shortTitles: shortTitles
        )
        card.onOpen = { [weak self] in self?.open(id) }
        if let half {
            // One card: one × at its trailing end, and its swipe closes the split.
            card.onClose = { [weak self] in self?.closeSplit(half.split.id) }
            card.onSwipeAway = { [weak self] in self?.closeSplit(half.split.id) }
            card.setSplitHalf(isLeft: half.isLeft, partnerTitle: items[half.partner]?.displayTitle ?? "", seam: CGFloat(FixedChoices.switcherSplitSeam))
        } else {
            card.onClose = { [weak self] in Motion.afterDebugCloseDelay { [weak self] in self?.closeTab(id) } }
            card.onSwipeAway = { [weak self] in self?.closeTab(id) }
            card.setSplitHalf(isLeft: nil, partnerTitle: "")
        }
        card.setEdgeHidden(edgeHiddenID.map { $0 == id || pairs[$0]?.partner == id } ?? false)

        let thumbKey = thumbnailKey(for: item)
        if card.thumbnailKey != thumbKey {
            card.thumbnailKey = thumbKey
            if let image = pipeline.cached(thumbKey) {
                card.setThumbnail(image)
            } else {
                Task { [weak self, weak card] in
                    guard let self else { return }
                    let image = await pipeline.image(for: thumbKey) { [dataSource] in await dataSource.thumbnail(for: id) }
                    guard let card, card.thumbnailKey == thumbKey else { return }
                    // Nothing yet: forget the request, so the next configure asks again.
                    if image == nil { card.thumbnailKey = nil }
                    cardsPicture = nil
                    card.setThumbnail(image)
                }
            }
        }
        let iconKey = faviconKey(for: item)
        if card.faviconKey != iconKey {
            card.faviconKey = iconKey
            if let image = pipeline.cached(iconKey) {
                card.setFavicon(image, style: iconStyles[iconKey])
            } else {
                card.setFavicon(nil, style: nil)
                Task { [weak self, weak card] in
                    guard let self else { return }
                    let image = await pipeline.image(for: iconKey) { [weak self, dataSource] in
                        await self?.loadIcon(iconKey, for: id, from: dataSource)
                    }
                    guard let card, card.faviconKey == iconKey else { return }
                    if image == nil { card.faviconKey = nil }
                    self.cardsPicture = nil
                    card.setFavicon(image, style: self.iconStyles[iconKey], animated: card.window != nil)
                }
            }
        }
    }

    /// A card's site icon for the pipeline, its style kept beside it (the pipeline holds images).
    private func loadIcon(_ key: ThumbnailPipeline.Key, for id: UUID, from source: any TabGalleryDataSource) async -> UIImage? {
        guard let icon = await source.siteIcon(for: id, pixelSize: key.pixelWidth) else { return nil }
        // Bounded like the pipeline's own cache: past it the table starts over (a style is only
        // read with an image the pipeline still holds; a missing one draws no plate).
        if iconStyles.count >= FixedChoices.galleryIconStyleLimit { iconStyles.removeAll(keepingCapacity: true) }
        iconStyles[key] = icon.style
        return icon.image
    }

    private func thumbnailKey(for item: TabGalleryItem) -> ThumbnailPipeline.Key {
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
        // A split card's half is half a card wide and as tall: its pane's picture is decoded
        // for that shape, never cropped to a whole card's.
        let isHalf = metrics.style == .grid && pairs[item.id] != nil
        let width = isHalf ? metrics.splitHalfWidth : metrics.cardWidth
        let aspect = Int(((isHalf ? metrics.thumbnailHeight / width : metrics.thumbnailAspect) * 1000).rounded(.up))
        return .init(
            id: item.id, revision: item.thumbnailRevision, pixelWidth: Int(width * scale),
            maxAspectPermille: aspect, kind: .thumbnail
        )
    }

    private func faviconKey(for item: TabGalleryItem) -> ThumbnailPipeline.Key {
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 3
        // A tab that moves to another site, or whose icon arrives, gets the new icon.
        var hasher = Hasher()
        hasher.combine(item.host)
        hasher.combine(item.faviconRevision)
        return .init(
            // At the site card's icon size: the title row shows the same image smaller.
            id: item.id, revision: hasher.finalize(), pixelWidth: Int(TabGalleryMetrics.siteIconSide * scale),
            maxAspectPermille: 0, kind: .favicon
        )
    }

    // MARK: Actions

    private func open(_ id: UUID) {
        // The card zooms from where it is.
        dropCardsTurn()
        toast.hide(animated: true)
        dataSource.selectTab(id)
        // Move the selection ring now; the shell has already hidden the card it zooms.
        reloadTabs(animated: false)
    }

    /// Done, or the empty space around that tab's card: back to the tab on screen, by its card when it has one here.
    /// Opened over something that covered the page (`leavesToWhatItCovered`), back to that, as
    /// it was: no card zooms into a page that would not show.
    private func done() {
        guard !leavesToWhatItCovered, let selectedID, items[selectedID] != nil else { return dataSource.returnToPage() }
        open(selectedID)
    }

    private func newTab() {
        Signposts.signposter.emitEvent(Signposts.galleryNewTab)
        toast.hide(animated: false)
        dataSource.newTab()
    }

    /// Private or regular tabs from the switch: that list, which opens on its selected tab, comes as the
    /// ink pours over the window or drains (`pourList`), or in a crossfade. The side already shown does
    /// nothing.
    func showPrivate(_ isPrivate: Bool) {
        guard isPrivate != dataSource.isShowingPrivateTabs else { return }
        if isPrivate, dataSource.unlocksFirst(then: { [weak self] in self?.showPrivate(true) }) { return }
        Signposts.signposter.emitEvent(Signposts.privateMode, "\(isPrivate ? "on" : "off")")
        toast.hide(animated: true)
        dataSource.setShowingPrivateTabs(isPrivate)
        // The ink is felt by itself.
        if !changeList() { Haptic.selection.play() }
        // Back on the regular list: a pass that ran while the private one showed says so now.
        showArchiveNotice(animated: true)
    }

    /// The shell changed which list the data source shows (another profile's, from the
    /// switcher): the cards cross-fade to it, as for the private toggle. `tick: false` where the
    /// caller already played a haptic (deleting a profile), so it never fires twice.
    /// `turning`: from one profile's list to another's; the
    /// cards turn sideways to it (`CardsTurn`).
    public func showList(tick: Bool = true, turning step: ProfileStep? = nil) {
        toast.hide(animated: true)
        // The turn's one tick comes as it passes its middle; the crossfade's with the crossfade.
        let turns = step.map { turnToList($0, tick: tick) } ?? false
        if !turns {
            if !changeList(), tick { Haptic.selection.play() }
        }
        // Another profile's list: its own archive pass, if one is unsaid.
        showArchiveNotice(animated: true)
    }

    /// The list the data source shows now takes the screen. True: under the shell's own motion.
    private func changeList() -> Bool {
        dropCardsTurn()
        // Between private and regular the ground changes too: the whole window pours, or the screen fades.
        guard isShowingPrivate == dataSource.isShowingPrivateTabs else {
            // A card on its way out belongs to the side left.
            finishClosing()
            if dataSource.pourList(toPrivate: dataSource.isShowingPrivateTabs, { applyList() }) { return true }
            Motion.crossfade(view, changes: { [weak self] in self?.applyList() })
            return false
        }
        if !Motion.crossfadesAtOnce { fadeInPlace([cardClip]) }
        UIView.performWithoutAnimation { applyList() }
        return false
    }

    /// The last card of one side went and the other side takes the screen (`galleryLastTabClosed`).
    public func turnSide() {
        finishClosing()
        if !dataSource.pourList(toPrivate: dataSource.isShowingPrivateTabs, { reloadTabs(animated: false) }) { reloadTabs(animated: false) }
    }

    /// `parts`, and what stands over the cards, fade to what they show next where they are. Never the
    /// bar: it takes its new row whole. Plain layer fades: inside a `UIView.transition` the new cards'
    /// own layout animated too, and their pictures grew.
    private func fadeInPlace(_ parts: [UIView] = []) {
        for part in parts + [profileButton, emptyView, pageDots] {
            let fade = CATransition()
            fade.duration = Motion.crossfadeDuration
            part.layer.add(fade, forKey: kCATransition)
        }
    }

    /// The shell's ink, on the cards and under the bar: they come up evenly once the window is full of it.
    public func coverCards(with ink: UIView) {
        ink.frame = cardClip.frame
        ink.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(ink, aboveSubview: cardClip)
    }

    private func applyList() {
        reloadTabs(animated: false)
        if let selectedID, let slot = slots[selectedID] {
            scroll(to: metrics.restingOffset(for: slot), animated: false)
        } else {
            scroll(to: 0, animated: false)
        }
        layoutCards()
    }

    /// The other profile's cards come in from the side, live and under the finger from the first
    /// frame, as a picture of the ones left goes off the other (`CardsTurn`). Back again midway, it
    /// turns back from where it is; a third profile midway ends the first turn.
    /// False: it does not turn, and the caller crossfades.
    private func turnToList(_ step: ProfileStep, tick: Bool) -> Bool {
        guard Motion.playsPaper, view.window != nil,
              let cards = pressedPicture() ?? cardClip.snapshotView(afterScreenUpdates: false) else {
            return false
        }
        let turnsBack = turningStep.map { $0.from == step.to && $0.to == step.from } ?? false
        let share = turnsBack ? cardsTurn?.shareOnScreen : nil
        dropCardsTurn()
        fadeInPlace()
        UIView.performWithoutAnimation { applyList() }
        cards.frame = cardClip.bounds
        let turn = CardsTurn(picture: cards, over: cardClip, forward: step.isForward)
        view.insertSubview(turn, aboveSubview: cardClip)
        cardsTurn = turn
        turningStep = step
        turn.play(from: share) {}
        if tick { tickMidway(turn) }
        return true
    }

    /// One tick as the turn passes its middle. A turn turned back before it takes its tick along; one
    /// turned back after it passes the middle again.
    private func tickMidway(_ turn: CardsTurn) {
        guard cardsTurn === turn, !Haptic.isSuppressed, let middle = turn.middle else { return }
        Haptic.selection.prepare(in: view)
        turn.onStart { [weak self, weak turn] time in
            let wait = time(middle) - CACurrentMediaTime()
            Task {
                try? await Task.sleep(for: .seconds(max(0, wait)), tolerance: .zero)
                guard let self, let turn, self.cardsTurn === turn else { return }
                Haptic.selection.play(in: self.view)
            }
        }
    }

    /// The press on the profiles' menu: the picture of the cards, the turn's one cost the crossfade
    /// does not have (4 to 6 ms), is taken here and not at the choice. It goes with the menu, and as
    /// soon as a card shows something else; the turn then takes a new one.
    func pictureCards() {
        guard Motion.playsPaper, cardsTurn == nil, !dataSource.isShowingPrivateTabs, view.window != nil,
              !motion.hasMovingCards, departing.isEmpty,
              let picture = cardClip.snapshotView(afterScreenUpdates: false) else { return cardsPicture = nil }
        cardsPicture = (picture, scrollView.contentOffset, cardClip.bounds.size)
    }

    /// The finger is up, or the press became something else. The system also cancels a press as its
    /// menu lifts, and the menu reports itself only then: looked at after that, no menu, no picture.
    private func dropPictureWithoutMenu() {
        guard let pressed = cardsPicture?.view else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.barMenuLiftGrace))
            guard let self, cardsPicture?.view === pressed, !profileButton.button.isMenuOpen else { return }
            cardsPicture = nil
        }
    }

    /// The press's picture, while the cards still are where it shows them.
    private func pressedPicture() -> UIView? {
        defer { cardsPicture = nil }
        guard let cardsPicture, cardsTurn == nil, cardsPicture.offset == scrollView.contentOffset,
              cardsPicture.size == cardClip.bounds.size else { return nil }
        return cardsPicture.view
    }

    /// The turn ends now: the cards are the new profile's already.
    public func dropCardsTurn() {
        cardsPicture = nil
        cardsTurn?.removeFromSuperview()
        cardsTurn = nil
        turningStep = nil
    }

    /// Tracks one close's `gallery.cardClose` interval until both its reflow and every departing
    /// card's flight (or Reduce Motion fade) have finished.
    private func beginCardClose(state: OSSignpostIntervalState) -> (enter: () -> Void, leave: () -> Void) {
        pendingCardCloses += 1
        var remaining = 1
        var ended = false
        let enter = {
            remaining += 1
        }
        let leave = { [weak self] in
            guard !ended else { return }
            remaining -= 1
            guard remaining == 0 else { return }
            ended = true
            self?.pendingCardCloses -= 1
            Signposts.signposter.endInterval(Signposts.galleryCardClose, state)
        }
        return (enter, leave)
    }

    /// Closes a tab: its card rises away (keeping the swipe's velocity when swiped), the cards
    /// after it slide into the gap, and the Reopen toast shows.
    func closeTab(_ id: UUID) {
        let state = Signposts.signposter.beginInterval(Signposts.galleryCardClose)
        let close = beginCardClose(state: state)
        Haptic.close.play()
        if let card = cards[id] {
            // The card leaves on its own; the gallery no longer places it.
            cards[id] = nil
            motion.forget(id)
            close.enter()
            depart(card, animated: true, completion: close.leave)
        }
        // Read before the close: private tabs never come back, and an empty tab has nothing to
        // bring back, so neither gets a Reopen offer.
        let offersReopen = GalleryRules(galleryState).reopenToastAfterClose(cardHasPage: items[id]?.url != nil)
        dataSource.closeTab(id)
        if dataSource.tabs.isEmpty || dataSource.listHoldsOnlyFallback {
            reloadTabs(animated: false)
            close.leave()
            listEmptied(offersReopen: offersReopen)
            return
        }
        reloadTabs(animated: true, completion: close.leave)
        if offersReopen { showReopenToast() } else { toast.hide(animated: true) }
    }

    /// Closes a split card: both its tabs go as one close (one Reopen brings the split back), and
    /// both halves rise away together.
    func closeSplit(_ splitID: UUID) {
        let halves = pairs.filter { $0.value.split.id == splitID }.map(\.key)
        guard !halves.isEmpty else { return }
        let state = Signposts.signposter.beginInterval(Signposts.galleryCardClose, "split")
        let close = beginCardClose(state: state)
        Haptic.close.play()
        for id in halves {
            guard let card = cards[id] else { continue }
            cards[id] = nil
            motion.forget(id)
            close.enter()
            depart(card, animated: true, completion: close.leave)
        }
        let offersReopen = GalleryRules(galleryState).reopenToastAfterClose(cardHasPage: halves.contains { items[$0]?.url != nil })
        dataSource.closeSplit(splitID)
        if dataSource.tabs.isEmpty || dataSource.listHoldsOnlyFallback {
            reloadTabs(animated: false)
            close.leave()
            listEmptied(offersReopen: offersReopen)
            return
        }
        reloadTabs(animated: true, completion: close.leave)
        if offersReopen { showReopenToast() } else { toast.hide(animated: true) }
    }

    /// The split halves among `order`: a split the data source names whose left half is right
    /// before its right half. Only in the grid; the cascade lists a split as two cards.
    private func splitHalves(in order: [UUID], style: TabGalleryMetrics.Style) -> [UUID: SplitHalf] {
        guard style == .grid, FixedChoices.switcherSplitIsOneCard else { return [:] }
        let splits = dataSource.splits
        guard !splits.isEmpty else { return [:] }
        var position: [UUID: Int] = [:]
        for (index, id) in order.enumerated() { position[id] = index }
        var result: [UUID: SplitHalf] = [:]
        for split in splits {
            guard let left = position[split.left], position[split.right] == left + 1,
                  result[split.left] == nil, result[split.right] == nil else { continue }
            result[split.left] = SplitHalf(split: split, partner: split.right, isLeft: true)
            result[split.right] = SplitHalf(split: split, partner: split.left, isLeft: false)
        }
        return result
    }

    /// The card in each slot: a split's left half stands for its card (its right half shares
    /// the slot).
    private func makeSlotOrder(_ slots: [UUID: Int]) -> [UUID?] {
        guard let last = slots.values.max() else { return [] }
        var result = [UUID?](repeating: nil, count: last + 1)
        for (id, slot) in slots where slot >= 0 && pairs[id]?.isLeft != false { result[slot] = id }
        return result
    }

    /// Each card's slot for tabs in `ids`' order: a split's right half shares its left half's.
    func slotMap(_ ids: [UUID]) -> [UUID: Int] {
        let rights = Set(ids.indices.filter { index in
            index > 0 && pairs[ids[index]].map { !$0.isLeft && $0.partner == ids[index - 1] } == true
        })
        let slots = TabGalleryMetrics.entrySlots(count: ids.count, rightHalves: rights)
        var result: [UUID: Int] = [:]
        result.reserveCapacity(ids.count)
        for (index, id) in ids.enumerated() { result[id] = slots[index] }
        return result
    }

    /// Says "N tabs archived · Show" when archive passes moved tabs of the shown list since the
    /// switcher last said so (`TabGalleryDataSource.takeArchiveNotice()`): once per pass. The
    /// shell calls it as the switcher opens (after `prepareToShow()`, so the notice arrives with
    /// the bar) and when a pass ends while the switcher is up (`animated`).
    public func showArchiveNotice(animated: Bool) {
        let count = dataSource.takeArchiveNotice()
        guard count > 0 else { return }
        Signposts.signposter.emitEvent(Signposts.archiveNotice, "\(count)")
        var notice = Toast(
            String(localized: "\(count) tabs archived"),
            button: Toast.Button(String(localized: "Show"), accessibilityLabel: String(localized: "Show Archived Tabs"), identifier: "archiveNotice.show"),
            stay: .timed(FixedChoices.toastUnaskedDuration), id: "archive"
        ) { [weak self] in self?.dataSource.showArchive() }
        notice.swiped = { Signposts.signposter.emitEvent(Signposts.archiveNotice, "dismissed") }
        toast.show(notice, animated: animated)
    }

    /// Offers the last close back; `count`, the tabs it took, names it ("Reopen 7 Tabs"). The
    /// shell calls it too, when it switched lists after the last card of the other one closed.
    public func showReopenToast(count: Int = 1) {
        toast.show(Toast(
            "", button: Toast.Button(CloseOthersWording.reopen(count: count), symbol: "arrow.uturn.backward", identifier: "reopenTab"),
            announcement: count == 1 ? String(localized: "Tab closed") : String(localized: "Tabs closed")
        ) { [weak self] in self?.reopenClosedTab(offered: true) })
    }

    /// The shell answered the toast's close another way (⌘Z or shake in the switcher).
    public func hideToast() {
        toast.hide(animated: true)
    }

    /// The list just emptied. Another profile's list (picked in the capsule) stays, with its empty
    /// state and its Reopen: leaving would show the window's page and offer a Reopen there that
    /// belongs to that profile (owner, 2026-12-01). Any other list leaves (`leaveEmpty`).
    private func listEmptied(offersReopen: Bool) {
        guard dataSource.staysOnEmptyList, dataSource.tabs.isEmpty else { return leaveEmpty() }
        emptyView.isHidden = false
        if offersReopen { showReopenToast() } else { toast.hide(animated: true) }
    }

    /// The list just emptied: the shell takes over (search, or the other list). The gallery never
    /// shows its empty state on the way out (Arc: closing the last tab goes straight to search).
    private func leaveEmpty() {
        isLeavingEmpty = true
        emptyView.isHidden = true
        onLastTabClosed?()
    }

    /// Reopen from the menu (the last close) or the toast (`offered`: the close it was shown for).
    private func reopenClosedTab(offered: Bool = false) {
        Signposts.signposter.emitEvent(Signposts.galleryReopen)
        toast.hide(animated: true)
        guard let id = offered ? dataSource.reopenOfferedTab() : dataSource.reopenClosedTab() else { return }
        reloadTabs(animated: true)
        // A light tap as the card comes back: it may land off to one side, and a toast button has
        // no other answer (haptics plan, §4.4).
        Haptic.tap.play(in: view)
        scrollToTab(id, animated: true)
    }

    private func confirmCloseAll(from source: UIView) {
        // Only the tabs it closes: pinned ones stay.
        let count = galleryState.closableCount
        // Empty tabs alone have nothing to bring back.
        let closesPage = items.values.contains { $0.url != nil && !$0.isPinned }
        let offersReopen = GalleryRules(galleryState).reopenToastAfterClose(cardHasPage: closesPage)
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        // The same question as the tabs menu's, in both modes (owner D8 = A).
        let title = CloseAllWording.title(count: count, isPrivate: galleryState.isPrivateList)
        sheet.addAction(UIAlertAction(title: title, style: .destructive) { [weak self] _ in
            guard let self else { return }
            Signposts.signposter.emitEvent(Signposts.galleryCloseAll)
            // One soft close for the batch, on the destructive choice; the dialog was silent.
            Haptic.close.play(in: view)
            dataSource.closeAllTabs()
            reloadTabs(animated: false)
            if dataSource.tabs.isEmpty || dataSource.listHoldsOnlyFallback {
                listEmptied(offersReopen: offersReopen)
            } else if offersReopen {
                showReopenToast()
            }
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = source
        present(sheet, animated: true)
    }

    /// Search Tabs applies to the list shown now (More's item and ⌘F share it).
    public var canSearchTabs: Bool { GalleryRules(galleryState).searchTabs }

    /// More → Search Tabs, or ⌘F: the shell presents the sheet over the switcher.
    public func searchTabs(source: String) {
        guard canSearchTabs else { return }
        Signposts.signposter.emitEvent(Signposts.galleryMenu, "searchTabs \(source, privacy: .public)")
        toast.hide(animated: false)
        dataSource.searchTabs()
    }

    private func galleryMenuItems() -> [UIMenuElement] {
        Signposts.signposter.emitEvent(Signposts.galleryMenu)
        var elements: [UIMenuElement] = []
        let rules = GalleryRules(galleryState)
        if rules.searchTabs {
            let search = UIAction(title: String(localized: "Search Tabs"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in
                self?.searchTabs(source: "menu")
            }
            search.accessibilityIdentifier = "gallery.searchTabs"
            elements.append(search)
        }
        if rules.reopenClosedTab {
            let reopen = UIAction(title: String(localized: "Reopen Closed Tab"), image: UIImage(systemName: "arrow.uturn.backward")) { [weak self] _ in
                self?.reopenClosedTab()
            }
            reopen.accessibilityIdentifier = "gallery.reopenClosedTab"
            elements.append(reopen)
        }
        if rules.archivedTabs {
            let archive = UIAction(title: String(localized: "Archived Tabs"), image: UIImage(systemName: "archivebox")) { [weak self] _ in
                self?.toast.hide(animated: false)
                self?.dataSource.showArchive()
            }
            archive.accessibilityIdentifier = "gallery.archive"
            elements.append(archive)
        }
        // Tabs on the other devices, after the archive: more places the user's tabs are.
        elements += dataSource.otherDevicesMenuElements()
        if rules.newProfile {
            let profile = UIAction(title: String(localized: "New Profile…"), image: UIImage(systemName: "person.crop.circle.badge.plus")) {
                [weak self] _ in
                self?.toast.hide(animated: false)
                self?.dataSource.newProfile()
            }
            profile.accessibilityIdentifier = "gallery.newProfile"
            elements.append(profile)
        }
        guard rules.closeAllTabs else { return elements }
        let closeAll = UIAction(
            title: rules.state.isPrivateList ? String(localized: "Close All Private Tabs") : String(localized: "Close All Tabs"),
            image: UIImage(systemName: "xmark"), attributes: .destructive
        ) { [weak self] _ in
            guard let self else { return }
            confirmCloseAll(from: bottomBar.menuButton)
        }
        closeAll.accessibilityIdentifier = "gallery.closeAll"
        elements.append(UIMenu(options: .displayInline, children: [closeAll]))
        return elements
    }

    private func share(_ item: TabGalleryItem, from view: UIView) {
        guard let url = item.url else { return }
        let sheet = UIActivityViewController(
            activityItems: [LinkTracking.cleanedNoting(url, for: .sharing, at: "share")], applicationActivities: nil
        )
        sheet.popoverPresentationController?.sourceView = view
        present(sheet, animated: true)
    }

    // MARK: Scrolling and transitions

    /// Brings the tab's card to rest on screen: in the middle of the cascade, or its grid page. A
    /// grid card already on screen does not move.
    public func scrollToTab(_ id: UUID, animated: Bool) {
        guard let slot = slots[id] else { return }
        if metrics.style == .grid, let card = cards[id], scrollView.bounds.contains(card.frame) { return }
        scroll(to: metrics.restingOffset(for: slot), animated: animated)
    }

    /// Gets the tab's card on screen and placed before a transition measures it.
    /// - Parameter revealFully: bring the card to its resting place. True when the gallery is about
    ///   to appear (the current tab sits in the middle, as in the app switcher); false when the
    ///   user just tapped a card, which must not jump.
    public func prepareForTransition(to id: UUID, revealFully: Bool = true) {
        loadViewIfNeeded()
        view.layoutIfNeeded()
        if revealFully || cards[id] == nil {
            motion.reset()
            if let slot = slots[id] { scroll(to: metrics.restingOffset(for: slot), animated: false) }
        }
        layoutCards()
    }

    /// The card's page preview, in `target`'s coordinates.
    public func thumbnailFrame(for id: UUID, in target: UIView) -> CGRect? {
        guard let card = cards[id] else { return nil }
        let preview = card.thumbnailContainer
        let frame = preview.convert(preview.bounds, to: target)
        // A split card: the page (both panes) zooms to and from the whole card.
        guard let partner = pairs[id]?.partner, let other = cards[partner] else { return frame }
        return frame.union(other.thumbnailContainer.convert(other.thumbnailContainer.bounds, to: target))
    }

    /// The page picture `id`'s card shows, if it shows one.
    public func shownPicture(for id: UUID) -> UIImage? { cards[id]?.picture }

    /// The face of `id`'s card when it has no picture (`SiteFaceView`), on its paper, for a page of
    /// `size` zooming out of the card: the card's own proportions at the page's width, `top` down
    /// from the page's top, where a picture would sit. Nil for a tab with no page.
    public func siteFace(for id: UUID, size: CGSize, top: CGFloat) -> UIView? {
        guard let item = items[id], item.url != nil else { return nil }
        let card = cardSize(for: id)
        let preview = CGSize(width: card.width, height: card.height - metrics.headerHeight)
        guard preview.width > 0, preview.height > 0, size.width > 0 else { return nil }
        let ground = UIView(frame: CGRect(origin: .zero, size: size))
        ground.clipsToBounds = true
        SiteFaceView.applyPaper(to: ground, isPrivate: item.isPrivate, style: SiteFaceView.pageStyle(around: view))
        let face = SiteFaceView()
        face.setWords(of: item)
        let iconKey = faviconKey(for: item)
        face.setIcon(pipeline.cached(iconKey), style: iconStyles[iconKey], host: item.host, isPrivate: item.isPrivate, isBlank: false)
        face.setSize(preview, column: metrics.siteColumnShare)
        face.magnify(size.width / preview.width, from: CGPoint(x: 0, y: top))
        ground.addSubview(face)
        return ground
    }

    /// Whether `id`'s card is half of a split card: the shell zooms the whole split for it.
    public func isSplitCard(_ id: UUID) -> Bool { pairs[id] != nil }
    func splitPartner(of id: UUID) -> UUID? { pairs[id]?.partner }

    /// Hides the preview of `id`'s card (and shows every other) while a transition stands in for
    /// it; a split card's two halves together. `nil` shows them all.
    public func setThumbnailHidden(for id: UUID?) {
        hiddenThumbnailID = id
        let partner = id.flatMap { pairs[$0]?.partner }
        for (cardID, card) in cards {
            card.setThumbnailHidden(cardID == id || cardID == partner)
        }
    }

    /// The active tab's ring: only in the grid. In the cascade the tab on screen rests in the
    /// middle, as in the app switcher, which marks nothing.
    var selectionRingWidth: CGFloat { metrics.style == .grid ? TabCardView.selectionWidth : 0 }

    /// How visible the cards' title rows are, 0...1: a transition fades them while the cards are
    /// zoomed in, so they never cross the status bar.
    private(set) var headerFade: CGFloat = 1

    public func setHeaderFade(_ fade: CGFloat) {
        headerFade = fade
        for card in cards.values { card.setHeaderFade(fade) }
    }

    /// How much of the blurred backdrop shows, 0...1: a transition brings it in and out with the
    /// zoom.
    public func setBackdropFade(_ fade: CGFloat) {
        let alpha = min(max(fade, 0), 1)
        if backdrop.alpha != alpha { backdrop.alpha = alpha }
    }

    /// The views a transition zooms and fades: the cards, then the floating controls.
    public var transitionContent: [UIView] { [scrollView, bottomBar, toast, profileButton, pageDots] }

    /// The cards' scroll view: the stack a transition zooms.
    public var transitionHost: UIView { scrollView }

    /// Whether the cards overlap (the cascade), so a transition holds the later ones above its page.
    public var transitionStacksCards: Bool { metrics.style == .cascade }

    /// Cards a transition holds above its moving page, out of the scroll view for the run.
    private var heldCards: [UUID: TabCardView] = [:]
    /// A transition is running: the cards hold still (no scroll, by finger or VoiceOver), so the
    /// card the page lands on stays where the run measured it.
    private var isTransitionLocked = false

    public func setControlsHeld(_ held: Bool) {
        bottomBar.isHeld = held
    }

    public func setTransitionLock(_ locked: Bool) {
        isTransitionLocked = locked
        if scrollView.isScrollEnabled == locked { scrollView.isScrollEnabled = !locked }
        // A tab count that changed mid-run left the grid as the run measured it: now it takes
        // its new shape, in the one crossfade such a change always gets.
        if !locked, metrics.tabCount != slotCount || metrics.centeredRow != (slotCount == 1 ? 1 : 0) {
            reloadTabs(animated: true)
        }
    }

    /// Moves the cards later than `id`'s (on top of it in the cascade) into `clip`, a view over
    /// the moving page that shares the scroll view's content coordinates (its bounds origin is
    /// the scroll position), so each card keeps its center and shows at the same place.
    /// - Returns: the cards moved.
    public func holdLaterCards(above id: UUID, in clip: UIView) -> [UIView] {
        guard metrics.style == .cascade, let slot = slots[id] else { return [] }
        // In stacking order, so the clip's ordinary hit testing finds the card on top, as the
        // scroll view's does by z.
        let later = cards
            .compactMap { cardID, card in slots[cardID].flatMap { $0 > slot && !card.isHidden ? ($0, cardID, card) : nil } }
            .sorted { $0.0 < $1.0 }
        var moved: [UIView] = []
        for (_, cardID, card) in later {
            clip.addSubview(card)
            heldCards[cardID] = card
            moved.append(card)
        }
        return moved
    }

    /// A held card whose tab leaves the list (closed, or the other list shown) goes back to the
    /// scroll view at once, before it rises away or returns to the pool: the transition stops
    /// moving it (it moves only cards still in its clip), and no other tab reuses it meanwhile.
    private func releaseHeldCard(_ card: TabCardView) {
        guard let entry = heldCards.first(where: { $0.value === card }) else { return }
        heldCards[entry.key] = nil
        // Where it shows, with the transition's spring stopped: it rises away (or goes to the pool)
        // from there, with nothing of the run left on it.
        card.stopSpringsWhereShown()
        scrollView.addSubview(card)
    }

    /// Stops the fades a transition springs (the backdrop, the cards' title rows, close buttons
    /// and shadows) where they show, so the values set after are final.
    public func stopTransitionFades() {
        backdrop.stopSpringsWhereShown()
        for card in cards.values { card.stopTransitionFades() }
    }

    /// The held cards go back among the others, where they rest.
    public func returnHeldCards() {
        guard !heldCards.isEmpty else { return }
        for card in heldCards.values { scrollView.addSubview(card) }
        heldCards = [:]
        layoutCards()
    }

    /// The tab's card shadow, 0...1: the moving page takes it on as it lands.
    public func setTransitionShadowFade(_ fade: CGFloat, for id: UUID) {
        cards[id]?.setShadowFade(fade)
        if let partner = pairs[id]?.partner { cards[partner]?.setShadowFade(fade) }
    }

    /// The run is over: the tab's card shadow back at rest, with no fade left in flight.
    public func endTransitionShadowFade(for id: UUID) {
        cards[id]?.endShadowFade()
        if let partner = pairs[id]?.partner { cards[partner]?.endShadowFade() }
    }

    /// The edge the tab's card preview draws at rest (the selection ring, or the dark appearance's
    /// hairline; a split card's one outline), so the moving page lands with the same edge.
    public func thumbnailBorder(for id: UUID) -> (width: CGFloat, color: CGColor?) {
        cards[id]?.restingEdge ?? (0, nil)
    }

    /// The card a run's moving page covers: its edge (both halves' of a split) is left to the
    /// page for the run (`TabCardView.setEdgeHidden`). nil gives every card its own edge back.
    public func setTransitionEdgeHidden(for id: UUID?) {
        edgeHiddenID = id
        let partner = id.flatMap { pairs[$0]?.partner }
        for (cardID, card) in cards {
            card.setEdgeHidden(cardID == id || cardID == partner)
        }
    }

    // MARK: Reorder support

    func tabItem(_ id: UUID) -> TabGalleryItem? { items[id] }
    func slotOf(_ id: UUID) -> Int? { slots[id] }
    func setSlot(_ slot: Int, for id: UUID) { slots[id] = slot }
    func refreshSlotOrder() { slotOrder = makeSlotOrder(slots) }
    /// Each card's resting slot: a split's halves share one.
    func restingSlots() -> [UUID: Int] { slotMap(order) }

    func hideDraggedCard(_ card: TabCardView, hidden: Bool) {
        if hidden {
            liftedID = card.tabID
        } else if liftedID == card.tabID {
            liftedID = nil
        }
        card.body.alpha = hidden ? 0 : 1
    }

    /// The tabs a drag of `id`'s card carries, in list order: a split card's two halves (left,
    /// right), else the tab alone.
    func reorderGroup(_ id: UUID) -> [UUID] {
        guard let half = pairs[id] else { return [id] }
        return half.isLeft ? [id, half.partner] : [half.partner, id]
    }

    /// The split whose card `id`'s card is half of, if any.
    func splitOfCard(_ id: UUID) -> UUID? { pairs[id]?.split.id }

    /// Hides or shows the body of every card a drag of `id` carries (a split card's two halves).
    /// The lift is recorded on the first, its left half.
    func hideDraggedCards(_ id: UUID, hidden: Bool) {
        for carried in reorderGroup(id).reversed() {
            if let card = cards[carried] { hideDraggedCard(card, hidden: hidden) }
        }
    }

    /// Whether `id`'s card is hidden for a drag: the lifted card, or its split card's other half.
    private func isLifted(_ id: UUID) -> Bool {
        guard let liftedID else { return false }
        return liftedID == id || pairs[id]?.partner == liftedID
    }

    /// The lifted split card's page previews, side by side as they show: one picture for the drag
    /// to carry (a drag preview is one view), with each half's rounded preview as its visible
    /// shape. Nil for a lone card.
    func splitDragPreview(for id: UUID) -> UITargetedDragPreview? {
        let group = reorderGroup(id)
        guard group.count == 2, let left = cards[group[0]], let right = cards[group[1]] else { return nil }
        let frames = [left, right].map { $0.thumbnailContainer.convert($0.thumbnailContainer.bounds, to: scrollView) }
        let union = frames[0].union(frames[1])
        let picture = UIView(frame: CGRect(origin: .zero, size: union.size))
        picture.isUserInteractionEnabled = false
        let path = UIBezierPath()
        for (card, frame) in zip([left, right], frames) {
            // Drawn from the layers, not a screen snapshot: under the lift's menu the screen holds
            // no picture of the cards (a snapshot came out black).
            let container = card.thumbnailContainer
            let format = UIGraphicsImageRendererFormat(for: container.traitCollection)
            let image = UIGraphicsImageRenderer(bounds: container.bounds, format: format).image { context in
                container.layer.render(in: context.cgContext)
            }
            let snapshot = UIImageView(image: image)
            snapshot.frame = frame.offsetBy(dx: -union.minX, dy: -union.minY)
            picture.addSubview(snapshot)
            // The cards may be scaled: the corner follows the preview's size on screen.
            let radius = Radius.large * frame.width / max(1, card.thumbnailContainer.bounds.width)
            path.append(UIBezierPath(roundedRect: snapshot.frame, cornerRadius: radius))
        }
        let parameters = UIDragPreviewParameters()
        parameters.visiblePath = path
        let target = UIDragPreviewTarget(container: scrollView, center: CGPoint(x: union.midX, y: union.midY))
        return UITargetedDragPreview(view: picture, parameters: parameters, target: target)
    }

    /// Where a dropped split card lands: the middle of its two previews, in the gallery's scroll
    /// view. Nil for a lone card.
    func splitDropCenter(for id: UUID) -> CGPoint? {
        let group = reorderGroup(id)
        guard group.count == 2, let left = cards[group[0]], let right = cards[group[1]] else { return nil }
        let union = [left, right].map { $0.thumbnailContainer.convert($0.thumbnailContainer.bounds, to: scrollView) }
            .reduce(CGRect.null) { $0.union($1) }
        return CGPoint(x: union.midX, y: union.midY)
    }

    /// Keeps the dropped card hidden through the reload, until the drop preview lands on it.
    func keepDraggedCardHidden(_ id: UUID?) {
        liftedID = id
    }

    /// The dragged tab left the list (closed elsewhere): the drag's state goes with it.
    func cancelReorder() {
        reorder = nil
        reorderCarried = []
        liftedID = nil
        autoScroll?.stop()
        autoScroll = nil
    }

    func dismissToastForReorder() {
        toast.hide(animated: true)
    }

    // MARK: VoiceOver

    /// Cards on screen in tab order, for VoiceOver.
    func accessibilityCards() -> [UIView] {
        let ordered = cards.compactMap { id, card in slots[id].map { ($0, card) } }.sorted { $0.0 < $1.0 }.map(\.1)
        // Each card's × follows it, so VoiceOver reads "Close <title>" as its own button.
        return ordered.flatMap { card -> [UIView] in card.closeButton.isHidden ? [card] : [card, card.closeButton] }
    }

    /// A three-finger swipe moves a screenful of cards.
    func accessibilityScroll(forward: Bool) -> Bool {
        guard !order.isEmpty, !isTransitionLocked else { return false }
        let perScreen = metrics.style == .cascade ? 2 : metrics.cardsPerPage
        let current = focusedSlot()
        let next = min(max(current + (forward ? perScreen : -perScreen), 0), slotCount - 1)
        let target = min(metrics.restingOffset(for: next), metrics.maxOffset(for: slotCount))
        // The last grid page can be part full: moving within it is no scroll.
        guard abs(target - scrollView.contentOffset.x) > 0.5 else { return false }
        // A scroll like any other in a trace: VoiceOver's page move, begun and ended here.
        let state = Signposts.signposter.beginInterval(Signposts.galleryScroll, "voiceover")
        scroll(to: target, animated: false)
        layoutCards()
        Signposts.signposter.endInterval(Signposts.galleryScroll, state)
        let announcement = next >= order.count ? String(localized: "New Tab") : String(localized: "Tab \(next + 1) of \(order.count)")
        UIAccessibility.post(notification: .pageScrolled, argument: announcement)
        return true
    }
}

// MARK: - Scroll physics

// MARK: - Back to the page from the empty space

extension TabGalleryViewController: UIGestureRecognizerDelegate {
    /// Only touches on the space between and around cards; a card handles its own.
    public func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        touch.view === scrollView
    }

    public func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === backgroundSwipe, let pan = gesture as? UIPanGestureRecognizer else { return true }
        let velocity = pan.velocity(in: view)
        return velocity.y < 0 && CardSwipe.isLift(velocity: velocity)
    }

    /// The space around the cards never changes the mode (owner, 2026-12-23): only a control that
    /// says so does. An empty list has nothing to go back to, so there it does nothing.
    @objc func backgroundTapped() {
        guard reorder == nil, !items.isEmpty else { return }
        // Over something that covers the page there is no page to change the mode of: back to that.
        let onScreen = leavesToWhatItCovered || selectedID.map { items[$0] != nil } ?? false
        let exit: GalleryEmptySpaceExit = onScreen ? .screen : dataSource.emptySpaceExit
        switch exit {
        case .screen:
            Signposts.signposter.emitEvent(Signposts.galleryBack)
            done()
        case .tab(let id) where items[id] != nil:
            Signposts.signposter.emitEvent(Signposts.galleryBack)
            open(id)
        case .tab, .nothing: break
        }
    }

    @objc func backgroundSwiped(_ pan: UIPanGestureRecognizer) {
        guard pan.state == .ended else { return }
        let travel = pan.translation(in: view).y
        let velocity = pan.velocity(in: view).y
        if travel < -SwitcherSwipe.backTravel || velocity < -SwitcherSwipe.flickSpeed { backgroundTapped() }
    }
}

extension TabGalleryViewController: UIScrollViewDelegate {
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        layoutCards()
        if metrics.style == .grid { updatePageDots() }
    }

    // Scroll signposts: one interval per scroll, finger down to rest.
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollInterval == nil { scrollInterval = Signposts.signposter.beginInterval(Signposts.galleryScroll) }
        dragStartOffset = scrollView.contentOffset.x
        snapTarget = nil
        toast.hide(animated: true)
    }

    /// Lets the system project where the flick stops (its normal deceleration), then rounds that
    /// to a card or a page. The scroll view decelerates onto it with the flick's own speed.
    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let natural = targetContentOffset.pointee.x
        let target = metrics.snappedOffset(
            projected: natural, current: dragStartOffset, velocity: velocity.x, count: slotCount
        )
        snapTarget = target
        // A flick that would run past the first or last card, and rests there anyway: the system's
        // own target is kept, so the stack runs into its rubber band and comes back to that card
        // with the flick's speed, as iOS lists and the app switcher do. Moving the target onto
        // the end card made the scroll view brake to a stop there instead (motion audit).
        let maxOffset = metrics.maxOffset(for: slotCount)
        if (natural <= 0 && target == 0) || (natural >= maxOffset && target == maxOffset) { return }
        targetContentOffset.pointee.x = target
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate {
            // Released without speed: the system does not move to the target on its own.
            if let snapTarget, abs(snapTarget - scrollView.contentOffset.x) > 0.5 {
                scrollView.setContentOffset(CGPoint(x: snapTarget, y: 0), animated: true)
            } else {
                endScrollInterval()
            }
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        endScrollInterval()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        endScrollInterval()
    }

    private func endScrollInterval() {
        snapTarget = nil
        guard let state = scrollInterval else { return }
        Signposts.signposter.endInterval(Signposts.galleryScroll, state)
        scrollInterval = nil
    }
}

// MARK: - Card menu

extension TabGalleryViewController: UIContextMenuInteractionDelegate {
    private func card(for interaction: UIContextMenuInteraction) -> (UUID, TabCardView)? {
        guard let card = interaction.view?.superview as? TabCardView, let id = card.tabID, cards[id] === card else { return nil }
        return (id, card)
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let (id, _) = card(for: interaction), let item = items[id] else { return nil }
        Signposts.signposter.emitEvent(Signposts.galleryMenu)
        toast.remove("archive")
        revealForMenu(id)
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak self] _ in
            self?.cardMenu(for: item)
        }
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        card(for: interaction).map { cardPreview($0.1) }
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        card(for: interaction).map { cardPreview($0.1) }
    }

    /// A card's menu shows and ends: what pops up on its own (the Page Appearance offer) waits
    /// while it is open (`MenuPresence`).
    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        MenuPresence.opened(configuration)
    }

    public func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        MenuPresence.ended(configuration, after: animator)
    }

    /// A cascade card partly under its neighbours comes to rest in the middle as its menu lifts,
    /// so the menu's card is the one the stack shows whole, and its preview lands back on a
    /// whole card, not on one drawn over the card that covered it. The stack eases there on the
    /// cards' own spring (`Motion.cardReflow`, frame by frame like a closed gap): at rest about
    /// 0.3 s in, before the menu shows; a second press or a scroll joins it mid-flight.
    private func revealForMenu(_ id: UUID) {
        guard metrics.style == .cascade, !isTransitionLocked, reorder == nil, let slot = slots[id] else { return }
        let rest = min(metrics.restingOffset(for: slot), metrics.maxOffset(for: slotCount))
        let from = scrollView.contentOffset.x
        guard abs(rest - from) > 0.5 else { return }
        // The offset lands at once and the cards ease to it from where they show.
        motion.shiftScroll(by: from - rest)
        scroll(to: rest, animated: false)
        motion.run(in: view)
    }

    private func cardPreview(_ card: TabCardView) -> UITargetedPreview {
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(roundedRect: card.thumbnailContainer.bounds, cornerRadius: Radius.large)
        return UITargetedPreview(view: card.thumbnailContainer, parameters: parameters)
    }

    /// A split card's menu (section 6.1): Separate Tabs, Swap Sides, Close each half, Close Split.
    private func splitMenu(for half: SplitHalf) -> UIMenu {
        let split = half.split
        let left = items[split.left], right = items[split.right]
        let separate = UIAction(title: String(localized: "Separate Tabs"), image: UIImage(systemName: "rectangle.split.2x1.slash")) { [weak self] _ in
            Signposts.signposter.emitEvent(Signposts.splitSeparate, "switcher")
            self?.dataSource.separateSplit(split.id)
            self?.reloadTabs(animated: true)
        }
        separate.accessibilityIdentifier = "splitCard.separate"
        let swap = UIAction(title: String(localized: "Swap Sides"), image: UIImage(systemName: "arrow.left.arrow.right")) { [weak self] _ in
            Signposts.signposter.emitEvent(Signposts.splitSwap, "switcher")
            self?.dataSource.swapSplit(split.id)
            self?.reloadTabs(animated: true)
        }
        swap.accessibilityIdentifier = "splitCard.swap"
        var closes: [UIMenuElement] = []
        for (item, name) in [(left, "left"), (right, "right")] {
            guard let item else { continue }
            let action = UIAction(
                title: String(localized: "Close “\(TabListEntries.menuTitle(item))”"), image: UIImage(systemName: "xmark")
            ) { [weak self] _ in self?.closeTab(item.id) }
            action.accessibilityIdentifier = "splitCard.close.\(name)"
            closes.append(action)
        }
        let closeSplit = UIAction(
            title: String(localized: "Close Split"), subtitle: String(localized: "Or swipe the card up"), image: UIImage(systemName: "xmark.square"), attributes: .destructive
        ) { [weak self] _ in self?.closeSplit(split.id) }
        closeSplit.accessibilityIdentifier = "splitCard.close"
        // Close Other Tabs keeps the whole entry: both halves (`TabStore.tabsKept`).
        let others = closeOthersAction(keeping: half.isLeft ? split.left : split.right)
        return UIMenu(children: [
            separate, swap, UIMenu(options: .displayInline, children: closes + [closeSplit] + [others].compactMap { $0 }),
        ])
    }

    /// Close N Other Tabs for a card's menu, nil when there is nothing it would close.
    private func closeOthersAction(keeping id: UUID) -> UIAction? {
        let targets = dataSource.closeOthersTargets(keeping: id)
        let count = targets.count
        return CloseOthersPrompt.action(count: count, isPrivate: dataSource.isShowingPrivateTabs) { [weak self] in
            guard let self else { return }
            CloseOthersPrompt.confirm(count: count, isPrivate: dataSource.isShowingPrivateTabs, from: self, source: cards[id]) {
                [weak self] in self?.closeOtherTabs(keeping: id, targets: targets)
            }
        }
    }

    private func cardMenu(for item: TabGalleryItem) -> UIMenu {
        let id = item.id
        if let half = pairs[id] { return splitMenu(for: half) }
        var top: [UIMenuElement] = []
        if dataSource.canOpenInOtherPane {
            top.append(UIAction(title: String(localized: "Open in Other Pane"), image: UIImage(systemName: "rectangle.split.2x1")) { [weak self] _ in
                Signposts.signposter.emitEvent(Signposts.galleryOtherPane)
                self?.dataSource.openInOtherPane(id)
            })
        }
        if let url = item.url {
            top.append(UIAction(title: String(localized: "Copy Link"), image: UIImage(systemName: "link")) { _ in
                Signposts.signposter.emitEvent(Signposts.galleryCopyLink)
                UIPasteboard.plain.url = LinkTracking.cleanedNoting(url, for: .sharing, at: "copy")
                Haptic.success.play()
            })
            top.append(UIAction(title: String(localized: "Share"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                guard let self else { return }
                Signposts.signposter.emitEvent(Signposts.galleryShare)
                share(item, from: cards[id] ?? view)
            })
        }
        // Names the gesture: menus teach the shortcut (docs/ui-reference.md).
        let close = UIAction(
            title: String(localized: "Close Tab"), subtitle: String(localized: "Or swipe the card up"), image: UIImage(systemName: "xmark"), attributes: .destructive
        ) { [weak self] _ in
            self?.closeTab(id)
        }
        let others = closeOthersAction(keeping: id)
        return UIMenu(children: top + [UIMenu(options: .displayInline, children: [close] + [others].compactMap { $0 })])
    }

    /// Close Other Tabs from a card's menu: every other card of the list (a split partner's and a
    /// pinned tab's stay) rises away at once, the cards left slide together, and one Reopen offer
    /// names the count ("Reopen 7 Tabs"). Private: no offer, nothing comes back.
    private func closeOtherTabs(keeping id: UUID, targets: [UUID]) {
        let before = Set(items.keys)
        let reopens = dataSource.closeOtherTabs(keeping: id, targets: targets)
        let gone = before.subtracting(dataSource.tabs.map(\.id))
        for closed in gone {
            guard let card = cards[closed] else { continue }
            cards[closed] = nil
            motion.forget(closed)
            depart(card, animated: true)
        }
        reloadTabs(animated: true)
        if reopens > 0 { showReopenToast(count: reopens) } else { toast.hide(animated: true) }
    }
}

// MARK: - Scroll view

/// What the scroll view asks the gallery for.
@MainActor
protocol GalleryAccessibilityProvider: AnyObject {
    func accessibilityCards() -> [UIView]
    func accessibilityScroll(forward: Bool) -> Bool
}

extension TabGalleryViewController: GalleryAccessibilityProvider {}

/// The gallery's scroll view: sideways only, leaving vertical swipes to the cards, and touches
/// to the card on top where cards overlap.
final class GalleryScrollView: UIScrollView {
    weak var accessibilityProvider: (any GalleryAccessibilityProvider)?

    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        if gesture === panGestureRecognizer {
            let velocity = panGestureRecognizer.velocity(in: self)
            // A lift belongs to the card under the finger (swipe up to close), the same split the
            // card's own pan makes, so exactly one of them takes the move.
            if CardSwipe.isLift(velocity: velocity) { return false }
        }
        return super.gestureRecognizerShouldBegin(gesture)
    }

    /// A card's × is a control, which a scroll view never cancels by default: a sideways drag that
    /// starts on it must still scroll.
    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    /// Cards overlap in the cascade; the one drawn on top (highest z) takes the touch, whatever
    /// the order of the subviews.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, self.point(inside: point, with: event) else { return nil }
        var best: (z: CGFloat, view: UIView)?
        for card in subviews where card is TabCardView && !card.isHidden && card.isUserInteractionEnabled {
            let local = card.convert(point, from: self)
            guard let hit = card.hitTest(local, with: event) else { continue }
            if best == nil || card.layer.zPosition > best!.z { best = (card.layer.zPosition, hit) }
        }
        return best?.view ?? self
    }

    override var accessibilityElements: [Any]? {
        get { accessibilityProvider?.accessibilityCards() }
        set {}
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        switch direction {
        case .left, .next: return accessibilityProvider?.accessibilityScroll(forward: true) ?? false
        case .right, .previous: return accessibilityProvider?.accessibilityScroll(forward: false) ?? false
        default: return false
        }
    }
}

extension CGFloat {
    /// Rounded to the nearest pixel at `scale`, so cards never land between pixels and blur.
    func rounded(toScale scale: CGFloat) -> CGFloat {
        (self * scale).rounded() / scale
    }
}
#endif

#if canImport(UIKit)
/// A vertical shade over the gallery's blur: clear at the top, darker at the bottom.
private final class GalleryShade: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        let gradient = layer as! CAGradientLayer
        let shadow = Palette.floatingShadow.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        gradient.colors = [shadow.withAlphaComponent(0).cgColor, shadow.withAlphaComponent(0.45).cgColor]
        gradient.locations = [0.35, 1]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

// The switcher's card-to-tab zoom runs from the gallery through `CardZoomSource`; every other
// requirement is the gallery's own method above.
extension TabGalleryViewController: CardZoomSource {
    public var transitionView: UIView { view }
    public var transitionCardWidth: CGFloat { metrics.cardWidth }
}
#endif

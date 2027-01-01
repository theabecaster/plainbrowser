#if os(iOS)
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import QuartzCore
import QuickLook
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The chat behind Info: its visit to hidden messages, and the gallery's ways back into it. The
/// visit answers per item, never with one switch for the chat.
@MainActor
protocol ChatGalleryHost: AnyObject {
    /// An item is covered when hidden (its message's mark, or the chat's Hide Media) and not shown in
    /// this visit. A value, so the list can be worked out off the main thread.
    func galleryCoverRule() -> HiddenCoverRule
    /// The visit's Show All: the chat's hidden messages loaded at the tap and `loaded`, the gallery's
    /// covered items then. The device's owner is asked once per visit; pages read later come covered.
    func galleryShowAll(_ loaded: Set<UUID>)
    func galleryShow(_ toast: Toast)
    /// Every item the gallery has loaded, across its tabs (empty when Info closes): the visit covers
    /// again one it showed that is hidden again or left, and keeps the chat open while one shows.
    func galleryNote(_ items: [ChatGalleryCoverQuery])
    /// Incremental `galleryNote`: the items added or changed since the last note, and message ids no
    /// longer loaded in any tab. `hidesMedia` is Hide Media when the note was queued, so an off and on
    /// in quick succession both reach the visit, in order.
    func galleryNoteChanges(_ changed: [ChatGalleryCoverQuery], removed: Set<UUID>, hidesMedia: Bool)
    /// Runs `changed` whenever what the visit covers may have changed.
    func galleryObserveVisit(_ changed: @escaping @MainActor () -> Void)
    /// Info closes and the chat goes to the item's message. The gallery's items leave the visit
    /// (`galleryNote([])`) only once the chat has paged the message in: an item shown only in the
    /// gallery keeps its grant until then.
    func galleryShowInChat(_ item: ChatGalleryCoverQuery)
    /// Call synchronously at the person's tap on a link or card, before the gate may await a store read
    /// or Info closes.
    func galleryTakeOpener() -> MessagesLateOpener
    /// Info closes and the chat opens the address as a tap in its bubble does, through `opener`
    /// captured at the tap; nothing when the item was covered meanwhile or is gone (`stillThere`). The
    /// gallery's items leave the visit after, as for Show in Chat.
    func galleryOpen(
        _ link: ChatGalleryLink, item: ChatGalleryCoverQuery, opener: MessagesLateOpener,
        stillThere: @escaping @MainActor () async -> Bool
    )
    /// Which items `galleryNote` needs: nil, every one. A requirement, so a call through `any
    /// ChatGalleryHost` reaches the host's own.
    func galleryNoteFilter() -> ChatGalleryNoteFilter?
    /// Delete for Me in the gallery committed: a reply to the message or an edit of it in the chat's
    /// composer ends.
    func galleryDeleted(_ message: UUID)
}

extension ChatGalleryHost {
    func galleryShow(_ toast: Toast) {}
    func galleryDeleted(_ message: UUID) {}
    func galleryIsCovered(_ item: ChatGalleryCoverQuery) -> Bool { galleryCoverRule().isCovered(item) }
    func galleryNoteFilter() -> ChatGalleryNoteFilter? { nil }
}

/// Info's one list: the chat's own rows, then the gallery's tabs, which stay under the sheet's bar
/// once the list passes them, then the tab's items, a page at a time. UIKit for the gallery's
/// scroll; the rows above are SwiftUI views hosted in its cells.
final class ChatInfoViewController: UIViewController, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching, MediaViewerSource,
    QLPreviewControllerDataSource {
    nonisolated enum Section: Hashable, Sendable {
        /// The gallery's sections carry their tab: the same month lays out as a grid in Media and as a list
        /// in Links. `status`: the cover, the empty line or the spinner filling the tab.
        case header, group, settings, tabs, coverRow, pinned(ChatGalleryTab), month(ChatGalleryTab, ChatGalleryRules.Month), status
    }

    nonisolated enum Item: Hashable, Sendable {
        case header, name, members, actions, tabs, gallery(Int), cover(fills: Bool), empty(ChatGalleryTab), loading
    }

    nonisolated struct TabData: Sendable {
        var pinned: [ChatGalleryItem] = []
        var items: [ChatGalleryItem] = []
        var next: ChatGalleryCursor?
        var loaded = false
        var loading = false
        /// The chat changed while another tab showed: read again when this one shows.
        var stale = false
        var refreshing = false
        /// Bumped on every reset: a page that answers after one is dropped.
        var generation = 0
        /// Where the scroll stood, under the pinned tabs.
        var offset: CGFloat?
        /// Pages read in a row that were all covered: bounded, so a covered chat is not read to its end for
        /// nothing.
        var emptyReads = 0
        /// The next page was asked for while the tab was read again: read once that lands, as no new cell
        /// may come on screen to ask.
        var moreAsked = false
        /// The model's `galleryRevision` captured before the items were read (`-1` before any load).
        var readRevision = -1
        /// The model's removal-delta cursor captured before the items were read (`-1` before any load).
        var readRemovalCursor = -1
        #if DEBUG
        var releaseProbeForTest: ReleaseProbeForTest?
        #endif
    }

    #if DEBUG
    /// Records when a non-empty `TabData` or `ListPlan` is freed on the main thread instead of through
    /// `releaseLater(_:)`.
    nonisolated final class ReleaseProbeForTest: @unchecked Sendable {
        private let onReleaseOnMain: @Sendable () -> Void
        private let lock = NSLock()
        private var onDeinit: (@Sendable (_ onMain: Bool) -> Void)?
        init(onReleaseOnMain: @escaping @Sendable () -> Void) {
            self.onReleaseOnMain = onReleaseOnMain
        }
        func observeDeinit(_ handler: @escaping @Sendable (_ onMain: Bool) -> Void) {
            lock.lock()
            onDeinit = handler
            lock.unlock()
        }
        deinit {
            let onMain = Thread.isMainThread
            if onMain {
                onReleaseOnMain()
            }
            lock.lock()
            let handler = onDeinit
            lock.unlock()
            handler?(onMain)
        }
    }
    #endif

    let state: ChatInfoState
    private weak var host: (any ChatGalleryHost)?
    private let onFold: ((CGFloat) -> Void)?
    private var model: any MessagesUIModel { state.model }
    private var conversation: UUID { state.conversation }

    private(set) var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Item>!
    private let tabsBar = ChatGalleryTabsBar()
    private(set) var selectedTab: ChatGalleryTab = .media {
        didSet {
            #if DEBUG
            if selectedTab != oldValue { changedForTest() }
            #endif
        }
    }
    private var tabs: [ChatGalleryTab: TabData] = [:] {
        didSet {
            #if DEBUG
            changedForTest()
            #endif
        }
    }
    private var byID: [String: ChatGalleryItem] = [:]
    /// Each listed message's gallery item ids, built off the main thread.
    private var byMessage: [UUID: [String]] = [:]
    let galleryIDs = ChatGalleryIDs()
    private var revision = -1
    /// The `galleryRevision` the applied `byID` was read from (`-1` before any list or after teardown).
    private var appliedRevision = -1
    /// Gallery item ids removed since the applied list; cleared when a list read at or past the removal
    /// lands.
    private var goneSinceApplied: Set<String> = []
    private var removalCursor: Int?
    /// The last `galleryRevision` `ingestRemovals` ran for. Apart from `revision`, so `update()` still
    /// sees the change.
    private var lastIngestedRevision = -1
    /// When each pending removal was recorded: an older plan landing never clears a newer one, and a
    /// message removed before its page lands still blocks its items.
    private enum RemovalMark: Equatable {
        case model(cursor: Int)
        case local(revision: Int)
    }
    private var goneItemMarks: [String: RemovalMark] = [:]
    private var goneMessageMarks: [UUID: RemovalMark] = [:]
    /// The model's bounded removal log overflowed past `removalCursor`: every decode, download,
    /// prefetch and held action of the tab is refused until a list read at or past the overflow cursor
    /// lands.
    private var goneAllUntilCursor: [ChatGalleryTab: Int] = [:]
    private var revokingTickets = false
    /// An overflow block cleared on apply: tiles still present start decoding and downloading again in
    /// `listApplied()`.
    private var needsOverflowReload = false
    private var isTabOverflowed: Bool { goneAllUntilCursor[selectedTab] != nil }
    /// Tiles decode at their own size, a few at a time while scrolling.
    let pictures = ChatMediaPictures(
        maxPixels: Int(FixedChoices.messagesGalleryTileMaxWidth * 3), limit: FixedChoices.messagesGalleryDecodes,
        cacheBytes: FixedChoices.messagesMediaCacheBytes, decodeSignpost: Signposts.messagesGalleryDecode
    )
    private let linkPictures = NSCache<NSString, UIImage>()
    private var structure: Structure?
    private var openInterval: OSSignpostIntervalState?
    private var scrollInterval: OSSignpostIntervalState?
    private var hiddenTile: String?
    private var quickLookFile: URL?
    /// What is open over Info (Quick Look, Share, the viewer) and the tab it came from: it closes when
    /// its item no longer shows in the tab. The viewer is asked for the photos it can show, as a
    /// message's media leave only together.
    private lazy var lease: ChatInfoOpenLease = {
        let lease = ChatInfoOpenLease(host: self)
        lease.onRevoke = { [weak self] in self?.viewerPictures.cancelAll() }
        #if DEBUG
        lease.onChange = { [weak self] in self?.changedForTest() }
        #endif
        return lease
    }()
    private var pageTasks: [ChatGalleryTab: Task<Bool, Never>] = [:]
    private var pageTaskTurns: [ChatGalleryTab: Int] = [:]
    private var pageTaskTurn = 0
    private let galleryHeights = ChatGalleryHeightCache()
    private nonisolated struct HeaderContentKey: Hashable, Sendable {
        var title: String?
        var mediaLeading: Bool
        var category: UIContentSizeCategory
    }
    private var headerContentCache: [HeaderContentKey: UIListContentConfiguration] = [:]
    /// Warms up `MediaViewerController` one slice per idle turn, once per Info visit.
    private nonisolated(unsafe) var warmUpObserver: CFRunLoopObserver?
    /// Active while the warm-up is pending.
    private nonisolated(unsafe) var warmUpTouchObserver: WarmUpTouchObserver?
    private var warmUpStarted = false
    private var warmUpNextStep = 0
    private lazy var gridLayout: ChatGalleryGridLayout = {
        let layout = ChatGalleryGridLayout()
        layout.delegate = self
        return layout
    }()
    private var lastRowMargins: (leading: CGFloat, trailing: CGFloat)?
    private var lastHeaderText: ChatGalleryHeightCache.HeaderText?
    private var barTitleCheckQueued = false

    nonisolated struct Structure: Equatable, Sendable {
        var exists: Bool
        var isGroup: Bool
        var canEdit: Bool
        /// The chat with Plain Team: no Hide Media.
        var isHelpChat = false

        /// The help chat shows Links alone, as the app gives no way to send a photo, video or file there. A
        /// tab that does hold something shows anyway: hiding never hides what exists.
        static func galleryTabs(isHelpChat: Bool, holding: Set<ChatGalleryTab> = []) -> [ChatGalleryTab] {
            isHelpChat ? ChatGalleryTab.allCases.filter { $0 == .links || holding.contains($0) } : ChatGalleryTab.allCases
        }
    }

    init(state: ChatInfoState, host: (any ChatGalleryHost)?, onFold: ((CGFloat) -> Void)?) {
        self.state = state
        self.host = host
        self.onFold = onFold
        super.init(nibName: nil, bundle: nil)
        // The help chat opens on Links, so its first read and layout are the list's.
        let shown = Structure.galleryTabs(isHelpChat: state.model.team(in: state.conversation) != nil)
        if !shown.contains(selectedTab), let first = shown.first { selectedTab = first }
        tabsBar.show(shown)
    }

    private var helpChatHolds: Set<ChatGalleryTab> = []
    private var helpChatCheckedRevision: Int?
    private var helpChatCheck: Task<Void, Never>?

    /// Every tab, or in the help chat Links and whichever of Media and Files holds something.
    private var shownTabs: [ChatGalleryTab] {
        Structure.galleryTabs(isHelpChat: structure?.isHelpChat ?? false, holding: helpChatHolds)
    }

    /// Reads whether the help chat's Media and Files hold anything, once per gallery revision, and
    /// shows a tab that does.
    private func checkHelpChatTabs(revision: Int) {
        guard structure?.isHelpChat == true, helpChatCheckedRevision != revision, helpChatCheck == nil else { return }
        helpChatCheckedRevision = revision
        let model = model, conversation = conversation
        helpChatCheck = Task { [weak self] in
            var holds = Set<ChatGalleryTab>()
            for tab in [ChatGalleryTab.media, .files] {
                let pinned = await model.galleryPinned(tab, in: conversation, includeHidden: true)
                let page = pinned.isEmpty ? await model.galleryPage(tab, in: conversation, after: nil, includeHidden: true) : nil
                if !pinned.isEmpty || !(page?.items.isEmpty ?? true) { holds.insert(tab) }
            }
            guard let self else { return }
            self.helpChatCheck = nil
            guard !self.closed else { return }
            if holds != self.helpChatHolds {
                self.helpChatHolds = holds
                self.tabsBar.show(self.shownTabs)
                if self.collectionView != nil { self.apply(animated: false) }
            }
            // The chat changed while it read.
            let live = self.model.galleryRevision(of: self.conversation)
            if live != self.helpChatCheckedRevision { self.checkHelpChatTabs(revision: live) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let observer = warmUpObserver {
            CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .defaultMode)
            CFRunLoopObserverInvalidate(observer)
        }
        if let touchObserver = warmUpTouchObserver {
            Task { @MainActor in
                touchObserver.view?.removeGestureRecognizer(touchObserver)
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: selectedTab == .media ? gridLayout : makeLayout())
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.prefetchDataSource = self
        collectionView.keyboardDismissMode = .interactive
        collectionView.accessibilityIdentifier = "chat.info.list"
        view.addSubview(collectionView)
        makeDataSource()
        tabsBar.onPick = { [weak self] tab in self?.pick(tab) }
        tabsBar.layer.zPosition = 10
        collectionView.addSubview(tabsBar)
        linkPictures.totalCostLimit = 8 * 1024 * 1024
        // The visit may cover an item, or an unsend may commit, before the list's replacement plan lands.
        let mayStart: (String) -> Bool = { [weak self] mediaID in
            guard let self, !self.closed,
                  let id = self.byMedia[mediaID] ?? (self.shownFile?.media == mediaID ? self.shownFile?.item : nil),
                  !self.isGone(id),
                  let item = self.byID[id] else { return false }
            return !(self.host?.galleryIsCovered(self.liveQuery(item)) ?? false)
        }
        pictures.mayStart = mayStart
        viewerPictures.mayStart = mayStart
        #if DEBUG
        let onDecodeEvent: () -> Void = { [weak self] in self?.changedForTest() }
        pictures.onDecodeEventForTest = onDecodeEvent
        viewerPictures.onDecodeEventForTest = onDecodeEvent
        #endif
        host?.galleryObserveVisit { [weak self] in
            self?.revokeCoveredTickets()
            self?.update()
        }
        MessagesObservation.track(self) { [weak self] in self?.update() }
        _ = registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ChatInfoViewController, _) in
            controller.galleryHeights.invalidate()
            controller.headerContentCache.removeAll()
            controller.gridLayout.invalidateCaches()
            controller.collectionView?.collectionViewLayout.invalidateLayout()
            if let collectionView = controller.collectionView {
                for indexPath in collectionView.indexPathsForVisibleSupplementaryElements(ofKind: UICollectionView.elementKindSectionHeader) {
                    if let cell = collectionView.supplementaryView(
                        forElementKind: UICollectionView.elementKindSectionHeader, at: indexPath
                    ) as? UICollectionViewListCell,
                       let section = controller.dataSource?.sectionIdentifier(for: indexPath.section) {
                        cell.contentConfiguration = controller.cachedHeaderContent(
                            title: controller.galleryHeights.title(for: section),
                            mediaLeading: controller.selectedTab == .media
                        )
                    }
                }
            }
        }
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        // Before the first rows are measured: a header first measured tall keeps the tall row around the
        // short one.
        updateCompactHeader()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateCompactHeader()
        let margins = rowHorizontalInsets()
        if lastRowMargins?.leading != margins.leading || lastRowMargins?.trailing != margins.trailing {
            let hadMargins = lastRowMargins != nil
            lastRowMargins = margins
            if hadMargins, collectionView.collectionViewLayout === gridLayout {
                gridLayout.clearUpdateHint()
                gridLayout.invalidateLayout()
            }
        }
        if warmUpObserver != nil { syncWarmUpTouchObserver() }
        placeTabs()
        // A resize or a new text size moves the header without a scroll. On the next turn: reading the
        // layout inside this pass runs the grid's prepare in the middle of it, and a rename's re-measure
        // goes missing.
        if !barTitleCheckQueued {
            barTitleCheckQueued = true
            DispatchQueue.main.async { [weak self] in
                self?.barTitleCheckQueued = false
                self?.placeBarTitle()
            }
        }
        reportFold()
    }

    /// The window's height: the sheet's own changes with its detent, and the header would change shape
    /// while the sheet is dragged.
    private func updateCompactHeader() {
        let height = view.window?.bounds.height ?? 0
        let compact = height > 0 && height < FixedChoices.messagesInfoCompactHeaderBelowHeight
        guard state.compactHeader != compact else { return }
        state.compactHeader = compact
        if collectionView.collectionViewLayout === gridLayout {
            gridLayout.clearUpdateHint()
            // A plain invalidation re-reads only the sections named dirty: without this the header keeps its
            // old height.
            if let section = (0..<collectionView.numberOfSections).first(where: { dataSource?.sectionIdentifier(for: $0) == .header }),
               collectionView.numberOfItems(inSection: section) > 0 {
                let context = UICollectionViewLayoutInvalidationContext()
                context.invalidateItems(at: [IndexPath(item: 0, section: section)])
                gridLayout.invalidateLayout(with: context)
            } else {
                gridLayout.invalidateLayout()
            }
        } else {
            collectionView.collectionViewLayout.invalidateLayout()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { _ in
            if self.collectionView.collectionViewLayout === self.gridLayout {
                self.gridLayout.clearUpdateHint()
            }
            self.collectionView.collectionViewLayout.invalidateLayout()
        })
    }

    // MARK: Reading the model

    private func update() {
        let summary = model.summary(conversation)
        let existed = structure?.exists == true
        let team = model.team(in: conversation)
        structure = Structure(
            exists: summary != nil, isGroup: summary?.isGroup ?? false, canEdit: state.canEdit,
            isHelpChat: team != nil
        )
        if structure != nil {
            let shown = shownTabs
            tabsBar.show(shown)
            // The chat became the help chat while Info was open.
            if !shown.contains(selectedTab), let first = shown.first, collectionView != nil { pick(first) }
            checkHelpChatTabs(revision: model.galleryRevision(of: conversation))
        }
        // The chat went (deleted here or on another phone, left).
        if existed, summary == nil { chatGone() }
        // Nothing is read again; the list empties if the chat went.
        guard !closed else {
            apply(animated: false)
            return
        }
        _ = model.members(of: conversation).count
        let newHeaderText = Self.headerText(for: summary)
        let headerTextChanged = lastHeaderText != nil && newHeaderText != lastHeaderText
        lastHeaderText = newHeaderText
        if headerTextChanged, collectionView.collectionViewLayout === gridLayout,
           let headerIndex = dataSource?.index(for: .header),
           headerIndex < collectionView.numberOfSections,
           collectionView.numberOfItems(inSection: headerIndex) > 0 {
            let context = (type(of: gridLayout).invalidationContextClass as! UICollectionViewLayoutInvalidationContext.Type).init()
            context.invalidateItems(at: [IndexPath(item: 0, section: headerIndex)])
            gridLayout.invalidateLayout(with: context)
            view.setNeedsLayout()
        }
        let newRevision = model.galleryRevision(of: conversation)
        let revisionChanged = newRevision != revision
        revision = newRevision
        // Before the tickets are revoked: removed items stop at once while tiles still present keep
        // decoding.
        ingestRemovals(revoke: false)
        // Synchronously, before detached decoders enter.
        revokeCoveredTickets()
        #if DEBUG
        if revisionChanged || headerTextChanged { changedForTest() }
        #endif
        // The other tabs read again when they show.
        if revisionChanged {
            for key in Array(tabs.keys) where key != selectedTab || tabs[key]?.loading == true { tabs[key]?.stale = true }
        }
        // Reaches the visit before any read. Compared with the latest scheduled note, not the last
        // delivered one, so an unhide followed quickly by a rehide queues both, in order.
        if let summary,
           summary.hiddenMessageIDs != lastScheduledMarks || summary.hidesMedia != lastScheduledHidesMedia,
           tabs.values.contains(where: \.loaded) {
            noteOffMain()
        }
        // After Show All the items crossfade in once the cover opens for them.
        let currentCover = coverNow()
        if let before = showAllCoverBefore, currentCover != before {
            showAllCoverBefore = nil
            if (currentCover.rule?.shown.count ?? 0) > (before.rule?.shown.count ?? 0) {
                Motion.crossfade(collectionView) { self.apply(animated: false, openDeferred: false) }
                openDeferredIfReady()
            } else {
                apply(animated: false)
            }
        } else if !((planning || pinMoving || tabs[selectedTab]?.refreshing == true)
            ? matchesAppliedChromeOrCover(listKey())
            : listKey().showsTheSame(as: appliedKey)) {
            // Only when what the list is made of changed. While a refresh, a plan or a pin's move is bringing
            // fresh data, only a change of chrome or cover interrupts it with a synchronous apply.
            apply(animated: false)
        }
        if tabs[selectedTab]?.loaded != true {
            // A change while the first page is on its way: read again once it lands.
            if revisionChanged, tabs[selectedTab]?.loading == true { tabs[selectedTab]?.stale = true }
            load(selectedTab)
        } else if tabs[selectedTab]?.loading != true, revisionChanged || tabs[selectedTab]?.stale == true {
            refresh(selectedTab)
        }
    }

    /// What covers an item now. `marks` are the chat list's, so a Hide from another phone counts before
    /// the loaded pages are read again. No chat under Info: nothing hidden shows.
    nonisolated struct Cover: Equatable, Sendable {
        var rule: HiddenCoverRule?
        var marks: Set<UUID>?
        var hidesMedia: Bool

        func covers(_ item: ChatGalleryItem) -> Bool {
            var query = ChatGalleryRules.query(item)
            query.isMarked = ChatInfoViewController.isMarked(item, marks: marks)
            return rule?.isCovered(query) ?? (query.isMarked || (hidesMedia && query.carriesMedia))
        }
    }

    private func coverNow() -> Cover {
        let summary = model.summary(conversation)
        return Cover(rule: host?.galleryCoverRule(), marks: summary?.hiddenMessageIDs, hidesMedia: summary?.hidesMedia ?? false)
    }

    nonisolated static func shown(_ data: TabData, cover: Cover) -> ChatGalleryRules.Shown {
        let covered = Set((data.pinned + data.items).lazy.filter(cover.covers).map(\.id))
        return ChatGalleryRules.shown(pinned: data.pinned, items: data.items, hidesMedia: cover.hidesMedia) {
            covered.contains($0.id)
        }
    }

    /// The tab's pinned items and its first page. Covered ones come too: the visit decides per item
    /// what shows, and a covered one is never drawn, decoded or prefetched.
    private func load(_ tab: ChatGalleryTab) {
        guard tabs[tab]?.loading != true else { return }
        var data = tabs[tab] ?? TabData()
        data.loading = true
        tabs[tab] = data
        let generation = data.generation
        let readRevision = model.galleryRevision(of: conversation)
        let readRemovalCursor = model.galleryRemoved(in: conversation, since: nil).cursor
        if removalCursor == nil { removalCursor = readRemovalCursor }
        if openInterval == nil { openInterval = Signposts.signposter.beginInterval(Signposts.messagesGalleryOpen) }
        Task { [weak self] in
            guard let self else { return }
            let interval = Signposts.signposter.beginInterval(Signposts.messagesGalleryPage)
            defer { Signposts.signposter.endInterval(Signposts.messagesGalleryPage, interval) }
            let p = await self.model.galleryPinned(tab, in: self.conversation, includeHidden: true)
            guard self.tabs[tab]?.generation == generation else { return }
            let first = await self.model.galleryPage(tab, in: self.conversation, after: nil, includeHidden: true)
            guard self.tabs[tab]?.generation == generation else { return }
            let changedMeanwhile = self.tabs[tab]?.stale == true
            #if DEBUG
            var fresh = TabData(
                pinned: p, items: first.items, next: first.next, loaded: true, generation: generation,
                offset: self.tabs[tab]?.offset, readRevision: readRevision, readRemovalCursor: readRemovalCursor
            )
            if !fresh.items.isEmpty || !fresh.pinned.isEmpty {
                fresh.releaseProbeForTest = self.makeReleaseProbeForTest()
            }
            #else
            let fresh = TabData(
                pinned: p, items: first.items, next: first.next, loaded: true, generation: generation,
                offset: self.tabs[tab]?.offset, readRevision: readRevision, readRemovalCursor: readRemovalCursor
            )
            #endif
            if let old = self.tabs[tab], !old.items.isEmpty || !old.pinned.isEmpty {
                Self.releaseLater(old)
            }
            self.tabs[tab] = fresh
            if tab == self.selectedTab {
                self.applyOffMain(animated: false)
            } else {
                self.noteOffMain()
            }
            if changedMeanwhile, tab == self.selectedTab {
                self.refresh(tab)
            } else {
                self.tabs[tab]?.stale = changedMeanwhile
                self.readOnIfNothingShows(tab, brought: p + first.items)
            }
        }
    }

    /// The next page of `tab`. One read at a time per tab: a second ask gets the one under way. The
    /// task answers whether the page joined the tab.
    @discardableResult
    private func loadMore(_ tab: ChatGalleryTab) -> Task<Bool, Never>? {
        if let running = pageTasks[tab] { return running }
        if tabs[tab]?.refreshing == true {
            tabs[tab]?.moreAsked = true
            return nil
        }
        guard var data = tabs[tab], data.loaded, !data.loading, let cursor = data.next else { return nil }
        data.loading = true
        tabs[tab] = data
        let generation = data.generation
        pageTaskTurn += 1
        let taskTurn = pageTaskTurn
        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            let interval = Signposts.signposter.beginInterval(Signposts.messagesGalleryPage)
            let page = await self.model.galleryPage(tab, in: self.conversation, after: cursor, includeHidden: true)
            Signposts.signposter.endInterval(Signposts.messagesGalleryPage, interval)
            guard self.tabs[tab]?.generation == generation else {
                self.clearPageTask(tab, turn: taskTurn)
                return false
            }
            // Off the main thread: the list may be shared with a plan being worked out, and joining it here
            // would copy every item loaded. `pageTasks[tab]` stays set, so callers see the read in flight
            // until it has joined.
            let joinedResult = await Self.joinedPage(self.tabs[tab]?.items ?? [], page.items)
            #if DEBUG
            if joinedResult.onMain { self.pagesJoinedOnMainForTest += 1 }
            #endif
            let joined = joinedResult.items
            guard self.tabs[tab]?.generation == generation else {
                Self.releaseLater(joined)
                self.clearPageTask(tab, turn: taskTurn)
                return false
            }
            self.clearPageTask(tab, turn: taskTurn)
            let landed = ContinuousClock.now
            let landedCPU = Self.threadCPU()
            #if DEBUG
            self.collectingPhasesForTest = [:]
            #endif
            let data: TabData? = self.measurePhase(.cover) {
                guard var updated = self.tabs[tab] else { return nil }
                let old = updated
                updated.items = joined
                updated.next = page.next
                updated.loading = false
                #if DEBUG
                if !joined.isEmpty {
                    updated.releaseProbeForTest = self.makeReleaseProbeForTest()
                }
                #endif
                self.tabs[tab] = updated
                Self.releaseLater(old)
                return updated
            }
            #if DEBUG
            let startPhases = self.collectingPhasesForTest ?? [:]
            self.collectingPhasesForTest = nil
            #endif
            guard let data else { return false }
            if data.stale, tab == self.selectedTab {
                // The chat changed while the page came: a plan built on the previous items is dropped and the
                // whole list is read again.
                self.planTurn += 1
                self.planning = false
                self.noteOffMain()
                self.refresh(tab)
                return true
            }
            if tab == self.selectedTab {
                var start = LandingStart(wall: landed, cpu: landedCPU, signpost: false)
                #if DEBUG
                start.kind = "page"
                start.phases = startPhases
                #endif
                self.applyOffMain(animated: false, landing: start)
            } else {
                self.noteOffMain()
            }
            self.readOnIfNothingShows(tab, brought: page.items)
            return true
        }
        pageTasks[tab] = task
        pageTaskTurns[tab] = taskTurn
        return task
    }

    private func clearPageTask(_ tab: ChatGalleryTab, turn: Int) {
        guard pageTaskTurns[tab] == turn else { return }
        pageTasks[tab] = nil
        pageTaskTurns[tab] = nil
        #if DEBUG
        changedForTest()
        #endif
    }

    /// A page with every item covered leaves nothing on screen to ask for the next: that is read at
    /// once, up to `FixedChoices.messagesGalleryCoveredReads` in a row. Past that the cover waits for a
    /// scroll.
    private func readOnIfNothingShows(_ tab: ChatGalleryTab, brought: [ChatGalleryItem]) {
        guard tab == selectedTab, var data = tabs[tab], data.loaded, data.next != nil else { return }
        let cover = coverNow()
        if brought.contains(where: { !cover.covers($0) }) {
            data.emptyReads = 0
            tabs[tab] = data
            return
        }
        guard data.emptyReads < FixedChoices.messagesGalleryCoveredReads else { return }
        data.emptyReads += 1
        tabs[tab] = data
        loadMore(tab)
    }

    /// What is loaded is read again, by the same pages, and the difference applied.
    private func refresh(_ tab: ChatGalleryTab) {
        guard let data = tabs[tab], data.loaded else { return }
        let startPinTapTurn = pendingLocalPin?.tab == tab ? (pendingLocalPin?.latestTapTurn ?? 0) : pinMotionTapTurn
        if tab == selectedTab, startPinTapTurn != 0 {
            recordPinTapPhase("refreshStart", tapTurn: startPinTapTurn)
        }
        let wanted = data.items.count
        let generation = data.generation + 1
        let readRevision = model.galleryRevision(of: conversation)
        let readRemovalCursor = model.galleryRemoved(in: conversation, since: nil).cursor
        if removalCursor == nil { removalCursor = readRemovalCursor }
        tabs[tab]?.generation = generation
        tabs[tab]?.stale = false
        tabs[tab]?.refreshing = true
        // No page joins the old list meanwhile: the new list comes with its own cursor.
        tabs[tab]?.loading = true
        pageTasks[tab] = nil
        pageTaskTurns[tab] = nil
        Task { [weak self] in
            guard let self else { return }
            let pinned = await self.model.galleryPinned(tab, in: self.conversation, includeHidden: true)
            var pages = [[ChatGalleryItem]]()
            var count = 0
            var cursor: ChatGalleryCursor?
            var next: ChatGalleryCursor?
            repeat {
                // A newer read started.
                guard self.tabs[tab]?.generation == generation else {
                    Self.releaseLater((pinned, pages))
                    return
                }
                let page = await self.model.galleryPage(tab, in: self.conversation, after: cursor, includeHidden: true)
                pages.append(page.items)
                count += page.items.count
                next = page.next
                cursor = page.next
            } while cursor != nil && count < wanted
            guard self.tabs[tab]?.generation == generation else {
                Self.releaseLater((pinned, pages))
                return
            }
            let joinedResult = await Self.joined(pages, capacity: max(wanted, count))
            #if DEBUG
            let pageCount = pages.count
            if joinedResult.onMain {
                self.pagesJoinedOnMainForTest += pageCount
            } else if pageCount > 0 {
                self.readAgainPagesJoinedOffMainForTest += pageCount
            }
            #endif
            let items = joinedResult.items
            if !pages.isEmpty {
                Self.releaseLater(pages)
                pages = []
            }
            guard self.tabs[tab]?.generation == generation else {
                Self.releaseLater((pinned, items))
                return
            }
            let backPinTapTurn = self.pendingLocalPin?.tab == tab ? (self.pendingLocalPin?.latestTapTurn ?? 0) : self.pinMotionTapTurn
            if tab == self.selectedTab, backPinTapTurn != 0 {
                self.recordPinTapPhase("refreshPageBack", tapTurn: backPinTapTurn)
            }
            // A local pin's move pending since before this read: `fresh` is compared with its expected list
            // off the main thread.
            let localReconcile: (
                outcome: LocalPinReconcile,
                latestID: String,
                latestPinned: Bool,
                latestTapTurn: Int,
                latestOptimisticTurn: Int,
                appliedVisually: Bool,
                activeMoveTurn: Int
            )?
            if tab == self.selectedTab,
               let pending = self.pendingLocalPin,
               pending.tab == tab,
               self.tabs[tab]?.stale != true,
               generation > pending.generationAtTap {
                let activeMoveTurn = pending.activeMoveTurn
                let latestTapTurn = pending.latestTapTurn
                let baseData = pending.baseData
                let outcome = await Self.reconcileLocalPinOffMain(
                    freshPinned: pinned,
                    freshItems: items,
                    baseData: baseData,
                    edits: pending.edits,
                    latestID: pending.latestID,
                    latestPinned: pending.latestPinned
                )
                Self.releaseLater(baseData)
                guard self.tabs[tab]?.generation == generation else {
                    Self.releaseLater((pinned, items))
                    return
                }
                if let live = self.pendingLocalPin,
                   live.tab == tab,
                   live.activeMoveTurn == activeMoveTurn,
                   live.latestTapTurn == latestTapTurn {
                    localReconcile = (
                        outcome: outcome,
                        latestID: live.latestID,
                        latestPinned: live.latestPinned,
                        latestTapTurn: live.latestTapTurn,
                        latestOptimisticTurn: live.latestOptimisticTurn,
                        appliedVisually: live.appliedVisually,
                        activeMoveTurn: live.activeMoveTurn
                    )
                } else {
                    localReconcile = nil
                }
            } else {
                localReconcile = nil
            }
            // The main thread's part of the landing only: the notes and the plan are worked out off it
            // (`applyOffMain`).
            let landing = Signposts.signposter.beginInterval(Signposts.messagesGalleryReadAgainApply)
            let landed = ContinuousClock.now
            let landedCPU = Self.threadCPU()
            #if DEBUG
            self.collectingPhasesForTest = [:]
            #endif
            let (changedMeanwhile, fresh) = self.measurePhase(.cover) { () -> (Bool, TabData) in
                let changedMeanwhile = self.tabs[tab]?.stale == true
                var fresh = TabData(
                    pinned: pinned, items: items, next: next, loaded: true, generation: generation,
                    offset: self.tabs[tab]?.offset, readRevision: readRevision, readRemovalCursor: readRemovalCursor
                )
                #if DEBUG
                if !fresh.items.isEmpty || !fresh.pinned.isEmpty {
                    fresh.releaseProbeForTest = self.makeReleaseProbeForTest()
                }
                #endif
                // On the selected tab a fresh read starts right below: `stale` with `loading` false would flip
                // `listKey().waitsForRead` and turn the off-main plan into a synchronous whole-list apply.
                fresh.stale = changedMeanwhile && tab != self.selectedTab
                // A page asked for meanwhile waits for the next read again when there is one.
                let readOn = self.tabs[tab]?.moreAsked == true
                fresh.moreAsked = readOn && changedMeanwhile
                Self.releaseLater(self.tabs[tab])
                self.tabs[tab] = fresh
                // The page starts first, so the landing's plan is worked out from the tab as it then stays
                // (loading).
                if readOn, !changedMeanwhile {
                    #if DEBUG
                    self.pagesReadOnLandingForTest += 1
                    #endif
                    self.loadMore(tab)
                }
                return (changedMeanwhile, fresh)
            }
            #if DEBUG
            let refreshPhases = self.collectingPhasesForTest ?? [:]
            self.collectingPhasesForTest = nil
            #endif
            if tab == self.selectedTab {
                let supersededByTap = self.pendingLocalPin.map {
                    $0.tab == tab && generation <= $0.generationAtTap
                } ?? false
                let revisionMovedMeanwhile = self.model.galleryRevision(of: self.conversation) != readRevision
                if changedMeanwhile || ((supersededByTap || localReconcile != nil) && revisionMovedMeanwhile) {
                    // Another change already invalidated this read: older plans are dropped, except a local pin's
                    // move, which lands once.
                    if !self.pinMoving {
                        self.measurePhase(.cover) {
                            self.planTurn += 1
                            self.planning = false
                        }
                    }
                    self.measurePhase(.notes) { self.noteOffMain() }
                    Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                    #if DEBUG
                    self.readAgainAppliesForTest.append(ContinuousClock.now - landed)
                    self.readAgainCPUForTest.append(Self.threadCPU() - landedCPU)
                    self.changedForTest()
                    #endif
                    self.refresh(tab)
                } else if supersededByTap {
                    // This read started before a local pin tap whose write has not published yet: wait for the read
                    // after it.
                    Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                    #if DEBUG
                    self.changedForTest()
                    #endif
                } else if let localReconcile {
                    switch localReconcile.outcome {
                    case .matches:
                        let localMoveStillInFlight = !localReconcile.appliedVisually
                            && self.pinMoving
                            && (self.moveWaiting || self.pinMoveTurn == localReconcile.activeMoveTurn)
                        if localMoveStillInFlight {
                            // The local pin's move is not on screen yet and `fresh` matches it: record the confirmed revision
                            // and let the move finish.
                            let moveTurn = localReconcile.activeMoveTurn
                            self.clearPendingLocalPin()
                            if !self.moveWaiting {
                                self.confirmedPinMoveRevision = (
                                    tab: tab,
                                    moveTurn: moveTurn,
                                    readRevision: fresh.readRevision,
                                    readRemovalCursor: fresh.readRemovalCursor
                                )
                            }
                            Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                            #if DEBUG
                            self.changedForTest()
                            #endif
                        } else {
                            // The move has landed already: with the same chrome and cover, only the revision is confirmed.
                            let moveTurn = localReconcile.activeMoveTurn
                            self.clearPendingLocalPin()
                            if self.confirmedPinMoveRevision?.moveTurn == moveTurn {
                                self.confirmedPinMoveRevision = nil
                            }
                            let currentKey = self.listKey()
                            if currentKey.showsTheSame(as: self.appliedKey) {
                                self.measurePhase(.cover) {
                                    self.appliedKey = currentKey
                                    self.appliedRevision = fresh.readRevision
                                    if self.reconcileGone(
                                        readRevision: fresh.readRevision,
                                        readRemovalCursor: fresh.readRemovalCursor,
                                        empty: false,
                                        isListed: { self.byID[$0] != nil },
                                        tab: tab
                                    ) {
                                        self.needsOverflowReload = true
                                    }
                                }
                                Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                                if self.needsOverflowReload {
                                    self.listApplied()
                                }
                                self.openDeferredIfReady()
                                #if DEBUG
                                self.changedForTest()
                                #endif
                            } else {
                                Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                                var start = LandingStart(wall: landed, cpu: landedCPU)
                                #if DEBUG
                                start.kind = "read-again"
                                start.phases = refreshPhases
                                #endif
                                self.applyOffMain(animated: !Motion.prefersCrossfade, landing: start)
                            }
                        }
                    case .contradicted:
                        // The pin's write failed: the item still exists, not in its new pinned state.
                        let revertID = localReconcile.latestID
                        let revertToPinned = !localReconcile.latestPinned
                        let activeMoveTurn = localReconcile.activeMoveTurn
                        self.clearPendingLocalPin()
                        if self.confirmedPinMoveRevision?.moveTurn == activeMoveTurn {
                            self.confirmedPinMoveRevision = nil
                        }
                        if localReconcile.appliedVisually,
                           !self.closed,
                           !self.isGone(revertID),
                           !self.isCoveredNow(revertID) {
                            if self.optimisticPinTurns[revertID] == localReconcile.latestOptimisticTurn {
                                self.optimisticPinTurns.removeValue(forKey: revertID)
                            }
                            _ = self.showPinnedOnVisibleCell(revertID, pinned: revertToPinned)
                            #if DEBUG
                            let refreshCPU = Self.threadCPU() - landedCPU
                            self.pinMoveElapsedForTest = (
                                wall: ContinuousClock.now - landed,
                                cpu: refreshCPU
                            )
                            self.pinMoveTurnsForTest = [refreshCPU]
                            self.pinMoveTurnsTapForTest = nil
                            self.pinMovePhasesForTest = [LandingPhase.cover.rawValue: refreshCPU]
                            #endif
                            Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                            self.movePinned(revertID, tapTurn: 0, optimisticTurn: 0, isLocal: false)
                        } else {
                            self.cancelInFlightPinMove(
                                tapTurn: localReconcile.latestTapTurn,
                                restoreID: revertID,
                                optimisticTurn: localReconcile.latestOptimisticTurn,
                                restorePinned: revertToPinned
                            )
                            Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                            var start = LandingStart(wall: landed, cpu: landedCPU)
                            #if DEBUG
                            start.kind = "read-again"
                            start.phases = refreshPhases
                            #endif
                            self.applyOffMain(animated: !Motion.prefersCrossfade, landing: start)
                        }
                    case .differs:
                        // The list differs: a normal landing, with no second pin fade.
                        let activeMoveTurn = localReconcile.activeMoveTurn
                        self.clearPendingLocalPin()
                        if self.confirmedPinMoveRevision?.moveTurn == activeMoveTurn {
                            self.confirmedPinMoveRevision = nil
                        }
                        if !localReconcile.appliedVisually {
                            self.cancelPinTapToMotion(tapTurn: localReconcile.latestTapTurn, restoreID: nil, optimisticTurn: nil)
                            if self.optimisticPinTurns[localReconcile.latestID] == localReconcile.latestOptimisticTurn {
                                self.optimisticPinTurns.removeValue(forKey: localReconcile.latestID)
                            }
                        }
                        Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                        var start = LandingStart(wall: landed, cpu: landedCPU)
                        #if DEBUG
                        start.kind = "read-again"
                        start.phases = refreshPhases
                        #endif
                        self.applyOffMain(animated: !Motion.prefersCrossfade, landing: start)
                    }
                } else if let moving = self.pinMotion {
                    if fresh.pinned.contains(where: { $0.id == moving }) != self.pinMotionPinned {
                        // The read still has the old pin: the next one moves it. If the item left altogether,
                        // `applyOffMain` clears `pinMotion`.
                        Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                        var start = LandingStart(wall: landed, cpu: landedCPU)
                        #if DEBUG
                        start.kind = "read-again"
                        start.phases = refreshPhases
                        #endif
                        self.applyOffMain(
                            animated: !Motion.prefersCrossfade,
                            landing: start,
                            clearPinMotionIfMissing: moving
                        )
                    } else {
                        let tapTurn = self.pinMotionTapTurn
                        let optimisticTurn = self.pinMotionOptimisticTurn
                        self.pinMotion = nil
                        self.pinMotionTapTurn = 0
                        self.pinMotionOptimisticTurn = 0
                        #if DEBUG
                        // Only this move's own tap counts.
                        let ownTap = self.pinActionElapsedForTest.flatMap { $0.turn == tapTurn ? $0 : nil }
                        let tap = ownTap.map { (wall: $0.wall, cpu: $0.cpu) } ?? (wall: .zero, cpu: .zero)
                        self.pinActionElapsedForTest = nil
                        let refreshCPU = Self.threadCPU() - landedCPU
                        self.pinMoveTurnsForTest = (ownTap == nil ? [] : [tap.cpu]) + [refreshCPU]
                        self.pinMoveTurnsTapForTest = ownTap?.turn
                        self.pinMoveElapsedForTest = (
                            wall: tap.wall + (ContinuousClock.now - landed),
                            cpu: tap.cpu + refreshCPU
                        )
                        self.pinMovePhasesForTest = [LandingPhase.cover.rawValue: tap.cpu + refreshCPU]
                        #endif
                        Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                        self.recordPinTapPhase("refreshLanded", tapTurn: tapTurn)
                        self.movePinned(moving, tapTurn: tapTurn, optimisticTurn: optimisticTurn, isLocal: false)
                    }
                } else {
                    Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                    var start = LandingStart(wall: landed, cpu: landedCPU)
                    #if DEBUG
                    start.kind = "read-again"
                    start.phases = refreshPhases
                    #endif
                    self.applyOffMain(animated: !Motion.prefersCrossfade, landing: start)
                }
            } else {
                self.measurePhase(.notes) { self.noteOffMain() }
                Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, landing)
                #if DEBUG
                self.readAgainAppliesForTest.append(ContinuousClock.now - landed)
                self.readAgainCPUForTest.append(Self.threadCPU() - landedCPU)
                self.changedForTest()
                #endif
            }
        }
    }

    /// The chat's marks decide; a page's own flag, which can be old, only when the chat is not in the
    /// list.
    nonisolated static func isMarked(_ item: ChatGalleryItem, marks: Set<UUID>?) -> Bool {
        guard let marks else { return item.isHidden }
        return marks.contains(item.message)
    }

    /// The notes last delivered to the host, with the `hidesMedia` active then.
    nonisolated struct NoteState: Sendable {
        var items: [UUID: ChatGalleryCoverQuery] = [:]
        var hidesMedia = false
    }

    /// The marks of the latest note scheduled or delivered (`update()` compares against these).
    private var lastScheduledMarks: Set<UUID>?
    private var lastScheduledHidesMedia: Bool?
    /// Each note awaits the one before it, so they reach the host in start order and none is dropped.
    private var noteChain: Task<NoteState, Never>?
    /// Bumped on close, chat deletion or a synchronous `noteItems()`: notes in flight then deliver
    /// nothing.
    private var noteEpoch = 0

    /// Tells the visit every item loaded. Synchronous, only for Show All, which needs the visit's notes
    /// no older than the loaded items.
    private func noteItems() {
        #if DEBUG
        wholeListPassesForTest += 1
        #endif
        guard !closed else { return }
        noteEpoch += 1
        let summary = model.summary(conversation)
        let marks = summary?.hiddenMessageIDs
        let hidesMedia = summary?.hidesMedia ?? false
        let filter = host?.galleryNoteFilter()
        let effectiveHidesMedia = filter?.hidesMedia ?? hidesMedia
        lastScheduledMarks = marks
        lastScheduledHidesMedia = hidesMedia
        let byMessage = Self.notesByMessage(Array(tabs.values), marks: marks, filter: filter)
        let state = NoteState(items: byMessage, hidesMedia: effectiveHidesMedia)
        noteChain = Task { state }
        host?.galleryNote(Array(byMessage.values))
        #if DEBUG
        notesDeliveredForTest += 1
        changedForTest()
        #endif
    }

    private func noteOffMain() {
        guard !closed else { return }
        let summary = model.summary(conversation)
        let marks = summary?.hiddenMessageIDs
        let hidesMedia = summary?.hidesMedia ?? false
        let all = Array(tabs.values)
        _ = enqueueNote(tabs: all, marks: marks, hidesMedia: hidesMedia, notify: true)
    }

    private nonisolated struct NoteDelivery: Sendable {
        var wall: Duration = .zero
        var cpu: Duration = .zero
        /// The visit's rule changed only by dropping grants of messages already gone from every tab: the
        /// landing keeps its plan instead of a whole-list apply.
        var removedOnlyRule: (before: HiddenCoverRule, after: HiddenCoverRule)?
    }

    private func enqueueNote(
        tabs all: [TabData], marks: Set<UUID>?, hidesMedia: Bool, notify: Bool
    ) -> Task<NoteDelivery, Never> {
        lastScheduledMarks = marks
        lastScheduledHidesMedia = hidesMedia
        let previous = noteChain
        let epoch = noteEpoch
        #if DEBUG
        notesEnqueuedForTest += 1
        changedForTest()
        #endif
        let step = Task { [weak self] () -> (NoteState, NoteDelivery) in
            let prev = await previous?.value ?? NoteState()
            defer { Self.releaseLater((all, prev)) }
            guard let self, !self.closed, self.noteEpoch == epoch else { return (prev, NoteDelivery()) }
            #if DEBUG
            await self.waitIfNoteHeldForTest()
            guard !self.closed, self.noteEpoch == epoch else { return (prev, NoteDelivery()) }
            #endif
            let diff: (NoteState, [ChatGalleryCoverQuery], Set<UUID>)
            do {
                let filterInterval = Signposts.signposter.beginInterval(Signposts.messagesGalleryLandingNotes)
                // The Hide Media of this note's own moment, never the latest.
                var filter = self.host?.galleryNoteFilter()
                filter?.hidesMedia = hidesMedia
                Signposts.signposter.endInterval(Signposts.messagesGalleryLandingNotes, filterInterval)
                diff = await Self.noteDiffOffMain(
                    all, marks: marks, filter: filter, hidesMedia: hidesMedia, previous: prev
                )
            }
            let (next, changed, removed) = diff
            guard !self.closed, self.noteEpoch == epoch else {
                Self.releaseLater(next)
                return (prev, NoteDelivery())
            }
            let noteInterval = Signposts.signposter.beginInterval(Signposts.messagesGalleryLandingNotes)
            let wallStart = ContinuousClock.now
            let cpuStart = Self.threadCPU()
            let removedOnlyRule = self.deliverNoteChanges(changed, removed: removed, hidesMedia: hidesMedia, notify: notify)
            let delivery = NoteDelivery(
                wall: ContinuousClock.now - wallStart,
                cpu: Self.threadCPU() - cpuStart,
                removedOnlyRule: removedOnlyRule
            )
            Signposts.signposter.endInterval(Signposts.messagesGalleryLandingNotes, noteInterval)
            return (next, delivery)
        }
        noteChain = Task { await step.value.0 }
        return Task { await step.value.1 }
    }

    private func deliverNoteChanges(
        _ changed: [ChatGalleryCoverQuery], removed: Set<UUID>, hidesMedia: Bool, notify: Bool
    ) -> (before: HiddenCoverRule, after: HiddenCoverRule)? {
        var removedOnlyRule: (before: HiddenCoverRule, after: HiddenCoverRule)?
        if !changed.isEmpty || !removed.isEmpty {
            let before = host?.galleryCoverRule()
            host?.galleryNoteChanges(changed, removed: removed, hidesMedia: hidesMedia)
            let after = host?.galleryCoverRule()
            if let before, let after, before != after,
               before.marks == after.marks, before.hidesMedia == after.hidesMedia,
               !removed.isEmpty,
               changed.allSatisfy({ !(before.shown.contains($0.message) && !after.shown.contains($0.message)) }) {
                let droppedRemoved = removed.reduce(0) { count, id in
                    (before.shown.contains(id) && !after.shown.contains(id)) ? count + 1 : count
                }
                if droppedRemoved > 0, before.shown.count - droppedRemoved == after.shown.count {
                    removedOnlyRule = (before, after)
                    if planning || pinMoving {
                        if let existing = pendingRemovedOnlyRule, existing.after == before {
                            pendingRemovedOnlyRule = (existing.before, after)
                        } else {
                            pendingRemovedOnlyRule = (before, after)
                        }
                    }
                }
            }
        }
        #if DEBUG
        notesDeliveredForTest += 1
        if notify { changedForTest() }
        #endif
        return removedOnlyRule
    }

    @concurrent
    nonisolated static func noteDiffOffMain(
        _ tabs: [TabData], marks: Set<UUID>?, filter: ChatGalleryNoteFilter?, hidesMedia: Bool, previous: NoteState
    ) async -> (NoteState, [ChatGalleryCoverQuery], Set<UUID>) {
        noteDiff(tabs, marks: marks, filter: filter, hidesMedia: hidesMedia, previous: previous)
    }

    nonisolated static func noteDiff(
        _ tabs: [TabData], marks: Set<UUID>?, filter: ChatGalleryNoteFilter?, hidesMedia: Bool, previous: NoteState
    ) -> (NoteState, [ChatGalleryCoverQuery], Set<UUID>) {
        let next = notesByMessage(tabs, marks: marks, filter: filter)
        var changed = [ChatGalleryCoverQuery]()
        for (id, query) in next {
            if let had = previous.items[id] {
                let byChatNow = hidesMedia && query.carriesMedia
                let byChatWas = previous.hidesMedia && had.carriesMedia
                if query != had || byChatNow != byChatWas {
                    changed.append(query)
                }
            } else {
                changed.append(query)
            }
        }
        var removed = Set<UUID>()
        for id in previous.items.keys where next[id] == nil {
            removed.insert(id)
        }
        return (NoteState(items: next, hidesMedia: hidesMedia), changed, removed)
    }

    nonisolated static func notesByMessage(
        _ tabs: [TabData], marks: Set<UUID>?, filter: ChatGalleryNoteFilter? = nil
    ) -> [UUID: ChatGalleryCoverQuery] {
        var byMessage = [UUID: ChatGalleryCoverQuery]()
        for data in tabs {
            for item in data.pinned + data.items {
                var query = ChatGalleryRules.query(item)
                query.isMarked = isMarked(item, marks: marks)
                if let had = byMessage[item.message] {
                    query.carriesMedia = query.carriesMedia || had.carriesMedia
                }
                byMessage[item.message] = query
            }
        }
        guard let filter else { return byMessage }
        return byMessage.filter { filter.keeps($0.value) }
    }

    nonisolated static func notes(_ tabs: [TabData], marks: Set<UUID>?, filter: ChatGalleryNoteFilter? = nil) -> [ChatGalleryCoverQuery] {
        Array(notesByMessage(tabs, marks: marks, filter: filter).values)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if warmUpObserver != nil { syncWarmUpTouchObserver() }
        #if DEBUG
        hasAppearedForTest = true
        changedForTest()
        #endif
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if view.window == nil {
            removeWarmUpTouchObserver()
            #if DEBUG
            hasAppearedForTest = false
            #endif
        }
        // Info closing, not the members screen pushed over it. A hand-off to the chat reports once the
        // chat has the item.
        var ancestor: UIViewController? = self
        while let current = ancestor {
            if current.isBeingDismissed || current.isMovingFromParent {
                closed = true
                stopViewerWarmUpObserver()
                headerContentCache.removeAll()
                noteEpoch += 1
                noteChain = nil
                lastScheduledMarks = nil
                lastScheduledHidesMedia = nil
                showAllCoverBefore = nil
                pendingRemovedOnlyRule = nil
                pinMotion = nil
                pinMotionTapTurn = 0
                pinMotionOptimisticTurn = 0
                clearPendingLocalPin()
                confirmedPinMoveRevision = nil
                optimisticPinTurns = [:]
                cancelActivePinTapToMotion()
                pinMoveTurn += 1
                pinMoving = false
                if let fade = activePinFade {
                    activePinFade = nil
                    if let cell = fade.cell { Self.restorePinCellAlpha(cell) }
                    fade.cancel(true)
                }
                moveWaiting = false
                afterMenuCloses = nil
                deferredListApplied = false
                needsPageEndCheck = false
                #if DEBUG
                pinActionElapsedForTest = nil
                pinMovePhasesForTest = [:]
                pendingDeferredOpenForTest = nil
                releaseNoteHoldsForTest()
                releasePinMovePlanHoldsForTest()
                releaseHeldOffMainPlansForTest()
                #endif
                refuseHeld()
                cancelLandingHoldWaiters()
                resumeListApplyWaiters()
                pictures.cancelAll()
                viewerPictures.cancelAll()
                for ticket in linkTickets.values { ticket.invalidate() }
                linkTickets = [:]
                appliedRevision = -1
                lastIngestedRevision = -1
                removalCursor = nil
                goneSinceApplied = []
                goneItemMarks = [:]
                goneMessageMarks = [:]
                goneAllUntilCursor = [:]
                needsOverflowReload = false
                if !handingOff { host?.galleryNote([]) }
                #if DEBUG
                changedForTest()
                #endif
                return
            }
            ancestor = current.parent
        }
    }

    private var closed = false

    /// The chat went while Info showed it: ends the hold menu, what is open over Info, every decode,
    /// every page on its way, and the actions held at the gate. The visit is told nothing more.
    private func chatGone() {
        guard !closed else { return }
        closed = true
        stopViewerWarmUpObserver()
        headerContentCache.removeAll()
        noteEpoch += 1
        noteChain = nil
        lastScheduledMarks = nil
        lastScheduledHidesMedia = nil
        showAllCoverBefore = nil
        pendingRemovedOnlyRule = nil
        collectionView.contextMenuInteraction?.dismissMenu()
        menuItem = nil
        afterMenuCloses = nil
        moveWaiting = false
        pinMotion = nil
        pinMotionTapTurn = 0
        pinMotionOptimisticTurn = 0
        clearPendingLocalPin()
        confirmedPinMoveRevision = nil
        optimisticPinTurns = [:]
        cancelActivePinTapToMotion()
        pinMoveTurn += 1
        pinMoving = false
        if let fade = activePinFade {
            activePinFade = nil
            if let cell = fade.cell { Self.restorePinCellAlpha(cell) }
            fade.cancel(true)
        }
        deferredListApplied = false
        needsPageEndCheck = false
        #if DEBUG
        pinActionElapsedForTest = nil
        pinMovePhasesForTest = [:]
        pendingDeferredOpenForTest = nil
        releaseNoteHoldsForTest()
        releasePinMovePlanHoldsForTest()
        releaseHeldOffMainPlansForTest()
        #endif
        openWhenHere = nil
        lease.revoke()
        resumeListApplyWaiters()
        pictures.cancelAll()
        viewerPictures.cancelAll()
        for ticket in linkTickets.values { ticket.invalidate() }
        linkTickets = [:]
        for task in pageTasks.values { task.cancel() }
        pageTasks = [:]
        pageTaskTurns = [:]
        // A page that lands now is dropped.
        Self.releaseLater((tabs, byID, byMedia, byMessage, appliedSnapshot, viewerItems, viewerIndex, viewerMediaIDs))
        for (tab, data) in tabs { tabs[tab] = TabData(generation: data.generation + 1) }
        byID = [:]
        byMedia = [:]
        byMessage = [:]
        loadingIDs = []
        viewerItems = []
        viewerIndex = [:]
        viewerMediaIDs = []
        appliedRevision = -1
        lastIngestedRevision = -1
        removalCursor = nil
        goneSinceApplied = []
        goneItemMarks = [:]
        goneMessageMarks = [:]
        goneAllUntilCursor = [:]
        needsOverflowReload = false
        refuseHeld()
        cancelLandingHoldWaiters()
        if !handingOff { host?.galleryNote([]) }
        #if DEBUG
        changedForTest()
        #endif
    }

    /// The item was passed to the chat, which reports the gallery gone.
    var handingOff = false

    func liveQuery(_ item: ChatGalleryItem) -> ChatGalleryCoverQuery {
        var query = ChatGalleryRules.query(item)
        query.isMarked = Self.isMarked(item, marks: model.summary(conversation)?.hiddenMessageIDs)
        return query
    }

    /// `id` was removed since the applied list, or the tab is blocked by an overflow
    /// (`goneAllUntilCursor`).
    private func isGone(_ id: String) -> Bool {
        ingestRemovalsIfNeeded()
        return isTabOverflowed || (!goneSinceApplied.isEmpty && goneSinceApplied.contains(id))
    }

    /// Takes in any removal published since `update()` last ran, without re-entering ticket revocation.
    private func ingestRemovalsIfNeeded() {
        guard !closed else { return }
        let live = model.galleryRevision(of: conversation)
        if live != lastIngestedRevision {
            ingestRemovals(revoke: !revokingTickets)
        }
    }

    /// Pulls the model's removal delta since `removalCursor` into `goneSinceApplied`. When the bounded
    /// log overflowed past it, the whole tab is blocked until the replacement list lands.
    private func ingestRemovals(revoke: Bool) {
        guard !closed else { return }
        lastIngestedRevision = model.galleryRevision(of: conversation)
        let delta = model.galleryRemoved(in: conversation, since: removalCursor)
        removalCursor = delta.cursor
        guard !delta.isEmpty else { return }
        if delta.overflowed {
            var tabsToBlock: Set<ChatGalleryTab> = [selectedTab]
            for (tab, data) in tabs where data.loaded || data.loading {
                tabsToBlock.insert(tab)
            }
            for tab in tabsToBlock {
                goneAllUntilCursor[tab] = max(goneAllUntilCursor[tab] ?? -1, delta.cursor)
            }
            if menuItem != nil {
                collectionView.contextMenuInteraction?.dismissMenu()
            }
            openWhenHere = nil
            #if DEBUG
            pendingDeferredOpenForTest = nil
            #endif
            refuseHeld()
            if !delta.items.isEmpty || !delta.messages.isEmpty {
                markGone(items: delta.items, messages: delta.messages, mark: .model(cursor: delta.cursor), revoke: false)
            }
            if revoke {
                revokeCoveredTickets()
            }
            return
        }
        markGone(items: delta.items, messages: delta.messages, mark: .model(cursor: delta.cursor), revoke: revoke)
    }

    private func markGone(
        items: some Sequence<String>, messages: some Sequence<UUID>, mark: RemovalMark, revoke: Bool = true
    ) {
        var added = false
        for id in items {
            goneItemMarks[id] = Self.newerMark(goneItemMarks[id], mark)
            if goneSinceApplied.insert(id).inserted { added = true }
        }
        for message in messages {
            goneMessageMarks[message] = Self.newerMark(goneMessageMarks[message], mark)
            for id in byMessage[message] ?? [] {
                goneItemMarks[id] = Self.newerMark(goneItemMarks[id], mark)
                if goneSinceApplied.insert(id).inserted { added = true }
            }
        }
        guard added else { return }
        if let menuItem, goneSinceApplied.contains(menuItem) {
            collectionView.contextMenuInteraction?.dismissMenu()
        }
        if let openID = openWhenHere, goneSinceApplied.contains(openID) {
            openWhenHere = nil
            #if DEBUG
            if pendingDeferredOpenForTest?.itemID == openID { pendingDeferredOpenForTest = nil }
            #endif
        }
        if revoke {
            revokeCoveredTickets()
        }
    }

    private static func newerMark(_ existing: RemovalMark?, _ incoming: RemovalMark) -> RemovalMark {
        switch (existing, incoming) {
        case (.model(let a)?, .model(let b)): .model(cursor: max(a, b))
        case (.local(let a)?, .local(let b)): .local(revision: max(a, b))
        case (.model(let c)?, .local): .model(cursor: c)
        case (_, let incoming): incoming
        }
    }

    /// Clears the removals and any overflow block `plan` supersedes, never a removal newer than its
    /// read. Returns true when an overflow block on `tab` cleared.
    @discardableResult
    private func reconcileGone(after plan: ListPlan, tab: ChatGalleryTab) -> Bool {
        reconcileGone(
            readRevision: plan.readRevision,
            readRemovalCursor: plan.readRemovalCursor,
            empty: plan.empty,
            isListed: { plan.byID[$0] != nil },
            tab: tab
        )
    }

    @discardableResult
    private func reconcileGone(
        readRevision planRev: Int,
        readRemovalCursor planCursor: Int,
        empty: Bool,
        isListed: (String) -> Bool,
        tab: ChatGalleryTab
    ) -> Bool {
        let hadOverflow = goneAllUntilCursor[tab] != nil
        guard hadOverflow || !goneItemMarks.isEmpty || !goneMessageMarks.isEmpty || !goneSinceApplied.isEmpty else {
            return false
        }
        var overflowCleared = false
        if let untilCursor = goneAllUntilCursor[tab] {
            let liveRevision = model.galleryRevision(of: conversation)
            if !empty, planCursor >= untilCursor, planRev == liveRevision {
                goneAllUntilCursor[tab] = nil
                overflowCleared = true
            }
        }
        var keptItems: [String: RemovalMark] = [:]
        for (id, mark) in goneItemMarks {
            let resolved: Bool = switch mark {
            case .model(let cursor): planCursor >= cursor
            case .local(let rev): !isListed(id) || planRev > rev
            }
            if !resolved { keptItems[id] = mark }
        }
        var keptMessages: [UUID: RemovalMark] = [:]
        for (message, mark) in goneMessageMarks {
            let stillListed = !(byMessage[message]?.isEmpty ?? true)
            let resolved: Bool = switch mark {
            case .model(let cursor): planCursor >= cursor
            case .local(let rev): !stillListed || planRev > rev
            }
            if !resolved { keptMessages[message] = mark }
        }
        goneItemMarks = keptItems
        goneMessageMarks = keptMessages
        if keptItems.isEmpty && keptMessages.isEmpty {
            goneSinceApplied.removeAll(keepingCapacity: false)
        } else {
            var next = Set<String>()
            for id in keptItems.keys { next.insert(id) }
            for message in keptMessages.keys {
                for id in byMessage[message] ?? [] { next.insert(id) }
            }
            goneSinceApplied = next
        }
        return overflowCleared
    }

    /// Synchronously revokes every decode ticket whose item is covered by the live visit, no longer
    /// listed, or removed since the applied list.
    private func revokeCoveredTickets() {
        guard !revokingTickets else { return }
        revokingTickets = true
        defer { revokingTickets = false }
        pictures.invalidateDisallowedTickets()
        viewerPictures.invalidateDisallowedTickets()
        for (id, ticket) in Array(linkTickets) {
            guard !closed, !isGone(id), let item = byID[id], !(host?.galleryIsCovered(liveQuery(item)) ?? false) else {
                linkTickets.removeValue(forKey: id)
                ticket.invalidate()
                continue
            }
        }
    }

    /// Whether the tab on show is behind the model: an item still listed may be on its way out.
    private var reading: Bool {
        // A change the model has published that Info has not taken in (its observation runs on a later
        // turn) or not applied yet counts too.
        let liveRevision = model.galleryRevision(of: conversation)
        if !closed, liveRevision != revision { return true }
        if !closed, tabs[selectedTab]?.loaded == true, appliedRevision != liveRevision { return true }
        // The list is behind the tab's data until the plan or the Pin's move applies.
        if planning || pinMoving { return true }
        guard let data = tabs[selectedTab] else { return false }
        return data.refreshing || data.stale
    }

    private struct Held {
        var id: String
        var act: @MainActor (ChatInfoViewController, ChatGalleryItem) -> Void
        var refused: (@MainActor () -> Void)?
        /// Its `messages.gallery.gateHold` interval, nil when it ran at once.
        var hold: OSSignpostIntervalState?
        var since = ContinuousClock.now
        var sinceCPU = Duration.zero
        #if DEBUG
        /// Landings and pin moves applied when it was held (`holdDetailsForTest`).
        var landingsAtHold = 0
        var pinMovesAtHold = 0
        #endif
    }

    private var held: [Int: Held] = [:]
    private var heldTurn = 0
    private var landingHoldWaiters: [LandingHoldWaiter] = []

    /// The one gate every action on an item goes through. When Info has the chat as it is, the action
    /// runs at once on the item as listed. Otherwise that item may already be gone: the gate reads that
    /// one item from the model, off the main thread, and runs the action on it as it is now, or refuses
    /// it (`refused`) when it went, is covered, or Info closed meanwhile.
    private func gate(
        _ id: String, refused: (@MainActor () -> Void)? = nil, _ act: @escaping @MainActor (ChatInfoViewController, ChatGalleryItem) -> Void
    ) {
        var action = Held(id: id, act: act, refused: refused)
        guard !closed, byID[id] != nil else { return finish(action, nil) }
        ingestRemovalsIfNeeded()
        guard !isTabOverflowed else { return finish(action, nil) }
        guard reading else { return finish(action, listedNow(id)) }
        action.hold = Signposts.signposter.beginInterval(Signposts.messagesGalleryGateHold)
        action.since = ContinuousClock.now
        action.sinceCPU = Self.threadCPU()
        #if DEBUG
        action.landingsAtHold = readAgainCPUForTest.count
        action.pinMovesAtHold = pinMoveCPUForTest.count
        #endif
        heldTurn += 1
        let turn = heldTurn
        held[turn] = action
        #if DEBUG
        changedForTest()
        #endif
        let model = model, conversation = conversation
        Task { [weak self] in
            #if DEBUG
            defer {
                self?.gateReadsEndedForTest += 1
                self?.changedForTest()
            }
            #endif
            // Refused meanwhile (Info closed, the chat gone): no further read.
            let now = await Self.itemNow(id, in: conversation, model: model) { self?.held[turn] != nil }
            guard let self, let action = self.held.removeValue(forKey: turn) else { return }
            self.finish(action, now.flatMap(self.uncovered))
        }
    }

    /// The item as the model has it now: a change published while it was read reads it again, so the
    /// answer is never older than the model. Nil past the tries, or once `going` says stop.
    static func itemNow(
        _ id: String, in conversation: UUID, model: any MessagesUIModel, while going: () -> Bool = { true }
    ) async -> ChatGalleryItem? {
        for _ in 0..<FixedChoices.messagesGalleryGateReads {
            guard going() else { return nil }
            let before = model.galleryRevision(of: conversation)
            let now = await model.galleryItem(id, in: conversation)
            if model.galleryRevision(of: conversation) == before { return now }
        }
        return nil
    }

    /// The gate for a caller that waits: nil when refused.
    private func gated(_ id: String) async -> ChatGalleryItem? {
        await withCheckedContinuation { continuation in
            // An action dropped unanswered (Info gone) answers no.
            let answer = GateAnswer(continuation)
            gate(id, refused: { [weak self] in
                answer.give(nil)
                #if DEBUG
                self?.changedForTest()
                #endif
            }) { controller, item in
                answer.give(item)
                #if DEBUG
                controller.changedForTest()
                #endif
            }
        }
    }

    private func uncovered(_ item: ChatGalleryItem) -> ChatGalleryItem? {
        guard !closed, !isGone(item.id), !(host?.galleryIsCovered(liveQuery(item)) ?? false) else { return nil }
        return item
    }

    private func finish(_ action: Held, _ item: ChatGalleryItem?) {
        #if DEBUG
        gateTraceForTest.append((action.id, item != nil))
        #endif
        if let item { action.act(self, item) } else { action.refused?() }
        if let hold = action.hold {
            Signposts.signposter.endInterval(Signposts.messagesGalleryGateHold, hold)
            #if DEBUG
            holdsForTest.append(ContinuousClock.now - action.since)
            holdsCPUForTest.append(Self.threadCPU() - action.sinceCPU)
            holdLandingEventsForTest.append("heldFinish")
            let landings = readAgainCPUForTest.dropFirst(action.landingsAtHold)
            holdDetailsForTest.append(
                "\(action.id.prefix(8)) work \(Self.threadCPU() - action.sinceCPU) wall \(ContinuousClock.now - action.since) landings \(landings.count) "
                    + "(\(landings.map { "\($0)" }.joined(separator: " "))) pin moves \(pinMoveCPUForTest.count - action.pinMovesAtHold) ran \(item != nil)"
            )
            #endif
        }
        resumeLandingHoldWaitersIfReady()
        #if DEBUG
        changedForTest()
        #endif
    }

    private func refuseHeld() {
        let actions = held.sorted { $0.key < $1.key }.map(\.value)
        held = [:]
        for action in actions { finish(action, nil) }
        #if DEBUG
        if !actions.isEmpty { changedForTest() }
        #endif
    }

    /// Holds a ready landing until every gate-held action in flight has run or the next display frame
    /// ticks, whichever comes first, so its apply does not delay a tap.
    private func waitForHeldActionsBeforeLanding() async {
        let turns = Set(held.keys)
        guard !turns.isEmpty else { return }
        Signposts.signposter.emitEvent(Signposts.messagesGalleryLandingWaitForHold)
        #if DEBUG
        landingsWaitedForHoldForTest += 1
        changedForTest()
        #endif
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiter = LandingHoldWaiter(turns: turns, continuation: continuation) { [weak self] waiter in
                self?.landingHoldWaitBoundFired(waiter)
            }
            landingHoldWaiters.append(waiter)
            #if DEBUG
            onLandingWaitForHoldForTest?()
            #endif
        }
    }

    private func landingHoldWaitBoundFired(_ waiter: LandingHoldWaiter) {
        guard waiter.resume() else { return }
        landingHoldWaiters.removeAll { $0 === waiter }
        Signposts.signposter.emitEvent(Signposts.messagesGalleryLandingWaitBound)
        #if DEBUG
        landingWaitBoundHitForTest += 1
        changedForTest()
        #endif
    }

    private func resumeLandingHoldWaitersIfReady() {
        guard !landingHoldWaiters.isEmpty else { return }
        var remaining: [LandingHoldWaiter] = []
        var ready: [LandingHoldWaiter] = []
        for waiter in landingHoldWaiters {
            if waiter.turns.allSatisfy({ held[$0] == nil }) {
                ready.append(waiter)
            } else {
                remaining.append(waiter)
            }
        }
        guard !ready.isEmpty else { return }
        landingHoldWaiters = remaining
        for waiter in ready {
            _ = waiter.resume()
        }
    }

    private func cancelLandingHoldWaiters() {
        guard !landingHoldWaiters.isEmpty else { return }
        let waiters = landingHoldWaiters
        landingHoldWaiters = []
        for waiter in waiters {
            _ = waiter.resume()
        }
    }

    private func listedNow(_ id: String) -> ChatGalleryItem? {
        guard !closed, !isGone(id), let now = byID[id], !(host?.galleryIsCovered(liveQuery(now)) ?? false) else { return nil }
        return now
    }

    // MARK: The list

    /// A local pin or unpin, applied to `TabData` off the main thread before planning.
    nonisolated struct LocalPinEdit: Equatable, Sendable {
        var item: ChatGalleryItem
        var pinned: Bool
    }

    private nonisolated enum LocalPinReconcile: Sendable {
        case matches
        case contradicted
        case differs
    }

    nonisolated struct ListInputs: Sendable {
        var structure: Structure?
        var tab: ChatGalleryTab
        var data: TabData
        var cover: Cover
        var hidesMedia: Bool
        var marks: Set<UUID>?
        /// As the cells last drew them.
        var before: [String: ChatGalleryItem]
        var shownItems: [String: ChatGalleryItem]
        /// The list as last applied; `basis`: which apply that was (`listApplies`).
        var applied: NSDiffableDataSourceSnapshot<Section, Item>?
        var basis = 0
        var now: Date = Date()
        var galleryIDs: ChatGalleryIDs
        /// The gallery shows one kind alone: no switcher, a heading over the items, and nothing at all
        /// while it has none.
        var singleKind = false
        var localPins: [LocalPinEdit] = []
        #if DEBUG
        var planReleaseProbeForTest: ReleaseProbeForTest? = nil
        #endif
    }

    /// One incremental step from the last applied snapshot. A nil `before` inserts at the end.
    nonisolated enum SectionStep: Equatable, Sendable {
        case insertSection(Section, before: Section?)
        case setItems(Section, [Item])
    }

    nonisolated struct ListPlan: Sendable {
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        var empty = false
        var byID: [String: ChatGalleryItem] = [:]
        var byMedia: [String: String] = [:]
        var byMessage: [UUID: [String]] = [:]
        /// The Media tab's ready photos and videos for the viewer, in snapshot order.
        var viewerOrder: [MediaViewerItem] = []
        var viewerIndex: [String: Int] = [:]
        var viewerMediaIDs: Set<String> = []
        /// What shows, listed or not (a Pin's move waiting for the menu to close).
        var shownIDs: Set<String> = []
        var left: [ChatGalleryItem] = []
        var anyLoading = false
        /// The listed items on their way: the only ones a transfer tick reads.
        var loadingIDs: [String] = []
        /// The incremental change from the list last applied, when every kept section keeps its relative
        /// order: the snapshot applies with `updateHint`, so layout measures only touched sections. Nil:
        /// the whole snapshot is applied without a hint.
        var steps: [SectionStep]?
        /// The sections `steps` inserts or changes, numbered as after the update.
        var updateHint: ChatGalleryGridLayout.UpdateHint?
        /// Items whose content changed, drawn again in place (with `steps`).
        var redrawn: [Item] = []
        /// The apply this plan was worked out from: `steps` hold only on top of it.
        var basis = 0
        /// The `galleryRevision` the items were read from (`-1` when empty or loading).
        var readRevision = -1
        /// The removal-delta cursor the items were read from (`-1` when empty or loading).
        var readRemovalCursor = -1
        #if DEBUG
        var releaseProbeForTest: ReleaseProbeForTest?
        #endif
    }

    /// The cheap facts that decide the list: equal, the list would come out the same.
    private struct ListKey: Equatable {
        var structure: Structure?
        var tab: ChatGalleryTab
        var generation, pinned, items: Int
        var loaded, loading, stale: Bool
        var cover: Cover

        /// Equal but for the read's own bookkeeping: a read starting bumps the generation and marks the tab
        /// loading, and shows nothing new.
        func showsTheSame(as other: ListKey?) -> Bool {
            guard let other else { return false }
            return structure == other.structure && tab == other.tab && pinned == other.pinned && items == other.items && loaded == other.loaded
                && waitsForRead == other.waitsForRead && cover == other.cover
        }

        /// Whether structure, tab, loading state and cover still match: while a plan or a pin's move is on
        /// its way, only a change here interrupts it with a synchronous apply.
        func showsTheSameChromeOrCover(as other: ListKey?) -> Bool {
            guard let other else { return false }
            return structure == other.structure && tab == other.tab && loaded == other.loaded
                && waitsForRead == other.waitsForRead && cover == other.cover
        }

        /// The tab shows its loading row: never read, or changed while another tab showed.
        var waitsForRead: Bool { !loaded || (stale && !loading) }
    }

    private static func effectivePinnedCount(base: [ChatGalleryItem], edits: [LocalPinEdit]) -> Int {
        guard !edits.isEmpty else { return base.count }
        if edits.count == 1, let edit = edits.first {
            let had = base.contains { $0.id == edit.item.id }
            return base.count + (edit.pinned ? 1 : 0) - (had ? 1 : 0)
        }
        var pinnedIDs = Set(base.map(\.id))
        for edit in edits {
            if edit.pinned {
                pinnedIDs.insert(edit.item.id)
            } else {
                pinnedIDs.remove(edit.item.id)
            }
        }
        return pinnedIDs.count
    }

    private func listKey() -> ListKey {
        let data = tabs[selectedTab] ?? TabData()
        let edits = activeLocalPinEdits(for: selectedTab)
        return ListKey(
            structure: structure, tab: selectedTab, generation: data.generation,
            pinned: Self.effectivePinnedCount(base: data.pinned, edits: edits), items: data.items.count,
            loaded: data.loaded, loading: data.loading, stale: data.stale, cover: coverNow()
        )
    }

    private var appliedKey: ListKey?
    /// A `removedOnlyRule` seen while a plan or a pin's move is in flight, so `update()` does not
    /// interrupt it with a whole-list apply.
    private var pendingRemovedOnlyRule: (before: HiddenCoverRule, after: HiddenCoverRule)?

    private func matchesAppliedChromeOrCover(_ current: ListKey) -> Bool {
        guard var applied = appliedKey else { return false }
        if let transition = pendingRemovedOnlyRule,
           applied.cover.rule == transition.before,
           current.cover.rule == transition.after {
            applied.cover.rule = transition.after
        }
        return current.showsTheSameChromeOrCover(as: applied)
    }

    private func currentNow() -> Date {
        #if DEBUG
        if let override = nowForTest { return override() }
        #endif
        if let fixture = model as? MessagesFixtureModel { return max(fixture.now, Date()) }
        return Date()
    }

    private func listInputs() -> ListInputs {
        let summary = model.summary(conversation)
        let hidesMedia = summary?.hidesMedia ?? false
        let marks = summary?.hiddenMessageIDs
        let cover = Cover(rule: host?.galleryCoverRule(), marks: marks, hidesMedia: hidesMedia)
        let data = tabs[selectedTab] ?? TabData()
        let localPins = activeLocalPinEdits(for: selectedTab)
        #if DEBUG
        let probe = (!data.items.isEmpty || !data.pinned.isEmpty || !byID.isEmpty) ? makeReleaseProbeForTest() : nil
        return ListInputs(
            structure: structure, tab: selectedTab, data: data, cover: cover,
            hidesMedia: hidesMedia, marks: marks, before: byID, shownItems: shownItems,
            applied: appliedSnapshot, basis: listApplies, now: currentNow(), galleryIDs: galleryIDs,
            singleKind: shownTabs.count == 1, localPins: localPins,
            planReleaseProbeForTest: probe
        )
        #else
        return ListInputs(
            structure: structure, tab: selectedTab, data: data, cover: cover,
            hidesMedia: hidesMedia, marks: marks, before: byID, shownItems: shownItems,
            applied: appliedSnapshot, basis: listApplies, now: currentNow(), galleryIDs: galleryIDs,
            singleKind: shownTabs.count == 1, localPins: localPins
        )
        #endif
    }

    /// The pinned group gets or loses each item and its `isPinned` flips in `items`.
    nonisolated static func applyingLocalPins(_ edits: [LocalPinEdit], to data: TabData) -> TabData {
        guard !edits.isEmpty else { return data }
        var adjusted = data
        for edit in edits {
            let id = edit.item.id
            let existingPinned = adjusted.pinned.first { $0.id == id }
            adjusted.pinned.removeAll { $0.id == id }
            if edit.pinned {
                var updated = adjusted.items.first { $0.id == id } ?? existingPinned ?? edit.item
                updated.isPinned = true
                adjusted.pinned.insert(updated, at: 0)
            }
        }
        if edits.count == 1, let edit = edits.first {
            let id = edit.item.id
            if let index = adjusted.items.firstIndex(where: { $0.id == id }) {
                adjusted.items[index].isPinned = edit.pinned
            }
        } else {
            let byID = Dictionary(uniqueKeysWithValues: edits.map { ($0.item.id, $0.pinned) })
            for index in adjusted.items.indices {
                if let pinned = byID[adjusted.items[index].id] {
                    adjusted.items[index].isPinned = pinned
                }
            }
        }
        return adjusted
    }

    @concurrent
    private nonisolated static func reconcileLocalPinOffMain(
        freshPinned: [ChatGalleryItem],
        freshItems: [ChatGalleryItem],
        baseData: TabData,
        edits: [LocalPinEdit],
        latestID: String,
        latestPinned: Bool
    ) async -> LocalPinReconcile {
        let expected = applyingLocalPins(edits, to: baseData)
        if freshPinned == expected.pinned && freshItems == expected.items {
            return .matches
        }
        let freshHasPinned = freshPinned.contains { $0.id == latestID }
        if freshHasPinned != latestPinned {
            let stillExists = freshHasPinned || freshItems.contains { $0.id == latestID }
            if stillExists {
                return .contradicted
            }
        }
        return .differs
    }

    private nonisolated static func appendPage(
        _ items: [ChatGalleryItem], _ page: [ChatGalleryItem]
    ) -> (items: [ChatGalleryItem], onMain: Bool) {
        #if DEBUG
        let onMain = Thread.isMainThread
        #else
        let onMain = false
        #endif
        var all = items
        all.append(contentsOf: page)
        return (all, onMain)
    }

    @concurrent
    nonisolated static func joined(_ items: [ChatGalleryItem], _ page: [ChatGalleryItem]) async -> [ChatGalleryItem] {
        appendPage(items, page).items
    }

    @concurrent
    private nonisolated static func joinedPage(
        _ items: [ChatGalleryItem], _ page: [ChatGalleryItem]
    ) async -> (items: [ChatGalleryItem], onMain: Bool) {
        appendPage(items, page)
    }

    private nonisolated static func joinPages(
        _ pages: [[ChatGalleryItem]], capacity: Int
    ) -> (items: [ChatGalleryItem], onMain: Bool) {
        #if DEBUG
        let onMain = Thread.isMainThread
        #else
        let onMain = false
        #endif
        var all = [ChatGalleryItem]()
        all.reserveCapacity(capacity)
        for page in pages {
            all.append(contentsOf: page)
        }
        return (all, onMain)
    }

    @concurrent
    nonisolated static func joined(_ pages: [[ChatGalleryItem]], capacity: Int) async -> (items: [ChatGalleryItem], onMain: Bool) {
        joinPages(pages, capacity: capacity)
    }

    /// Lets a large replaced value go off the main thread, where freeing thousands of items would cost
    /// a frame. Held a moment, so the main thread's own references are gone first.
    nonisolated static func releaseLater<T: Sendable>(_ value: T) {
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(200))
            withExtendedLifetime(value) {}
        }
    }

    /// The snapshot last applied, and a count of applies: a plan's `steps` hold only on top of the
    /// snapshot they came from.
    private var appliedSnapshot: NSDiffableDataSourceSnapshot<Section, Item>?
    private var listApplies = 0

    nonisolated static func plan(_ inputs: ListInputs) -> ListPlan {
        var plan = ListPlan()
        #if DEBUG
        plan.releaseProbeForTest = inputs.planReleaseProbeForTest
        #endif
        let galleryIDs = inputs.galleryIDs
        let data = inputs.localPins.isEmpty ? inputs.data : applyingLocalPins(inputs.localPins, to: inputs.data)
        let shown = shown(data, cover: inputs.cover)
        plan.shownIDs = Set((shown.pinned + shown.items).map(\.id))
        guard let structure = inputs.structure, structure.exists else {
            plan.empty = true
            plan.left = Array(inputs.before.values)
            return plan
        }
        var snapshot = NSDiffableDataSourceSnapshot<Section, Item>()
        snapshot.appendSections([.header])
        snapshot.appendItems([.header], toSection: .header)
        if structure.isGroup {
            snapshot.appendSections([.group])
            snapshot.appendItems(structure.canEdit ? [.name, .members] : [.members], toSection: .group)
        }
        snapshot.appendSections([.settings, .tabs])
        snapshot.appendItems(
            [.actions], toSection: .settings
        )
        var byID = [String: ChatGalleryItem]()
        let tab = inputs.tab
        let reading = !data.loaded || (data.stale && !data.loading)
        // A gallery of one kind shows nothing at all while it holds nothing or is being read. The sections
        // stay, empty, so the first items land as in any tab.
        let showsNothing = inputs.singleKind && (reading || (shown.isEmpty && !shown.coverRow))
        if !showsNothing { snapshot.appendItems([.tabs], toSection: .tabs) }
        if reading {
            // Nothing of the old read shows (an item may be hidden or gone meanwhile) until it is read again.
            snapshot.appendSections([.status])
            if !showsNothing { snapshot.appendItems([.loading], toSection: .status) }
        } else if shown.isEmpty {
            // The cover also when the chat hides its media: an empty tab would tell. Else the empty line.
            snapshot.appendSections([.status])
            if !showsNothing { snapshot.appendItems([shown.coverRow ? .cover(fills: true) : .empty(tab)], toSection: .status) }
        } else {
            // The loading snapshot's `.status` stays, empty (it draws nothing), so a tab's first page lands by
            // section steps.
            if inputs.applied?.indexOfSection(.status) != nil {
                snapshot.appendSections([.status])
            }
            // Always present, empty when Show All does not show: an older page's first covered item lands by
            // section steps.
            snapshot.appendSections([.coverRow])
            if shown.coverRow {
                snapshot.appendItems([.cover(fills: false)], toSection: .coverRow)
            }
            var grouped = [Section: [ChatGalleryItem]]()
            var monthOrder = [Section]()
            for (group, items) in ChatGalleryRules.groups(pinned: shown.pinned, items: shown.items) {
                let section: Section = switch group {
                case .pinned: .pinned(tab)
                case .month(let month): .month(tab, month)
                }
                grouped[section] = items
                if case .month = section { monthOrder.append(section) }
                for item in items { byID[item.id] = item }
            }
            // The current month is always present, even empty (it draws nothing), so its first message lands
            // by section steps.
            let currentMonth = ChatGalleryRules.month(of: inputs.now)
            let currentSection = Section.month(tab, currentMonth)
            if !monthOrder.contains(currentSection) {
                let newest: ChatGalleryRules.Month? = if case .month(_, let month)? = monthOrder.first { month } else { nil }
                if newest == nil || currentMonth > newest! {
                    monthOrder.insert(currentSection, at: 0)
                }
            }
            // Always present, even empty, so the first pin and the last unpin stay section steps.
            snapshot.appendSections([.pinned(tab)])
            if let pinnedItems = grouped[.pinned(tab)], !pinnedItems.isEmpty {
                snapshot.appendItems(pinnedItems.map { .gallery(galleryIDs.id(for: $0.id)) }, toSection: .pinned(tab))
            }
            // Months that become empty stay, empty, until the next whole apply; new ones merge in descending
            // order, so `steps(from:to:)` inserts them.
            let months: [Section]
            if let applied = inputs.applied {
                let oldMonths = applied.sectionIdentifiers.filter {
                    if case .month(tab, _) = $0 { true } else { false }
                }
                let oldSet = Set(oldMonths)
                let kept = monthOrder.filter(oldSet.contains)
                let added = monthOrder.filter { !oldSet.contains($0) }
                let keptInOrder: Bool = {
                    var cursor = 0
                    for section in kept {
                        guard let at = oldMonths[cursor...].firstIndex(of: section) else { return false }
                        cursor = at + 1
                    }
                    return true
                }()
                if !oldMonths.isEmpty, keptInOrder {
                    var merged = [Section]()
                    merged.reserveCapacity(oldMonths.count + added.count)
                    var oldIndex = 0, addedIndex = 0
                    while oldIndex < oldMonths.count, addedIndex < added.count {
                        if case .month(_, let addedMonth) = added[addedIndex],
                           case .month(_, let oldMonth) = oldMonths[oldIndex],
                           addedMonth > oldMonth {
                            merged.append(added[addedIndex])
                            addedIndex += 1
                        } else {
                            merged.append(oldMonths[oldIndex])
                            oldIndex += 1
                        }
                    }
                    merged.append(contentsOf: oldMonths[oldIndex...])
                    merged.append(contentsOf: added[addedIndex...])
                    months = merged
                } else {
                    months = monthOrder
                }
            } else {
                months = monthOrder
            }
            for section in months {
                snapshot.appendSections([section])
                if let items = grouped[section], !items.isEmpty {
                    snapshot.appendItems(items.map { .gallery(galleryIDs.id(for: $0.id)) }, toSection: section)
                }
            }
        }
        plan.left = inputs.before.compactMap { id, item in byID[id] == nil ? item : nil }
        // Those the cells drew (`shownItems` is the list last applied) that differ now draw again in place.
        let changed = snapshot.itemIdentifiers.filter { identifier in
            guard case .gallery(let intID) = identifier,
                  let id = galleryIDs.string(for: intID),
                  let item = byID[id],
                  let drawn = inputs.shownItems[id] else { return false }
            return drawn != item
        }
        snapshot.reconfigureItems(changed)
        plan.loadingIDs = byID.values.filter(isLoading).map(\.id)
        plan.anyLoading = !plan.loadingIDs.isEmpty
        plan.snapshot = snapshot
        plan.byID = byID
        for item in byID.values {
            if let media = item.media { plan.byMedia[media.id] = item.id }
            plan.byMessage[item.message, default: []].append(item.id)
        }
        if tab == .media {
            var viewerOrder = [MediaViewerItem]()
            viewerOrder.reserveCapacity(byID.count)
            var viewerIndex = [String: Int]()
            viewerIndex.reserveCapacity(byID.count)
            var viewerMediaIDs = Set<String>()
            viewerMediaIDs.reserveCapacity(byID.count)
            for section in snapshot.sectionIdentifiers {
                switch section {
                case .pinned(.media), .month(.media, _): break
                default: continue
                }
                for case .gallery(let intID) in snapshot.itemIdentifiers(inSection: section) {
                    guard let id = galleryIDs.string(for: intID),
                          let item = byID[id],
                          let page = Self.viewerItem(item, hidesMedia: inputs.hidesMedia, marks: inputs.marks) else { continue }
                    let mediaID = page.media.id
                    if viewerIndex[mediaID] == nil { viewerIndex[mediaID] = viewerOrder.count }
                    viewerMediaIDs.insert(mediaID)
                    viewerOrder.append(page)
                }
            }
            plan.viewerOrder = viewerOrder
            plan.viewerIndex = viewerIndex
            plan.viewerMediaIDs = viewerMediaIDs
        }
        if let diff = inputs.applied.flatMap({ Self.stepsAndHint(from: $0, to: snapshot) }) {
            plan.steps = diff.steps
            plan.updateHint = diff.hint
        }
        plan.redrawn = changed
        plan.basis = inputs.basis
        let currentData = data.loaded && !(data.stale && !data.loading)
        plan.readRevision = currentData ? data.readRevision : -1
        plan.readRemovalCursor = currentData ? data.readRemovalCursor : -1
        return plan
    }

    /// The incremental change from `old` to `new`, or nil when sections are removed or reordered. A
    /// diffable list holds each item once across every section, so an item moving between sections must
    /// leave the old one first: new sections are inserted empty, then changed sections drop what left
    /// them, then each takes what joins it.
    nonisolated static func steps(
        from old: NSDiffableDataSourceSnapshot<Section, Item>, to new: NSDiffableDataSourceSnapshot<Section, Item>
    ) -> [SectionStep]? {
        stepsAndHint(from: old, to: new)?.steps
    }

    private nonisolated static func stepsAndHint(
        from old: NSDiffableDataSourceSnapshot<Section, Item>, to new: NSDiffableDataSourceSnapshot<Section, Item>
    ) -> (steps: [SectionStep], hint: ChatGalleryGridLayout.UpdateHint)? {
        let oldSections = old.sectionIdentifiers, newSections = new.sectionIdentifiers
        guard newSections.count >= oldSections.count else { return nil }
        var keptPositions = [Int]()
        keptPositions.reserveCapacity(oldSections.count)
        var searchStart = 0
        for oldSection in oldSections {
            guard let found = newSections[searchStart...].firstIndex(of: oldSection) else { return nil }
            keptPositions.append(found)
            searchStart = found + 1
        }
        var insertions = [SectionStep]()
        var insertedSections = [Section]()
        var insertedIndices = IndexSet()
        var prevKept = -1
        for (keptIndex, pos) in keptPositions.enumerated() {
            let anchor = oldSections[keptIndex]
            if prevKept + 1 < pos {
                for idx in (prevKept + 1)..<pos {
                    let section = newSections[idx]
                    insertions.append(.insertSection(section, before: anchor))
                    insertedSections.append(section)
                    insertedIndices.insert(idx)
                }
            }
            prevKept = pos
        }
        if prevKept + 1 < newSections.count {
            for idx in (prevKept + 1)..<newSections.count {
                let section = newSections[idx]
                insertions.append(.insertSection(section, before: nil))
                insertedSections.append(section)
                insertedIndices.insert(idx)
            }
        }
        var leaving = [SectionStep](), joining = [SectionStep]()
        var changedIndices = IndexSet()
        for (keptIndex, section) in oldSections.enumerated() {
            let was = old.itemIdentifiers(inSection: section), now = new.itemIdentifiers(inSection: section)
            guard was != now else { continue }
            changedIndices.insert(keptPositions[keptIndex])
            let had = Set(was)
            let stays = now.filter(had.contains)
            if stays != was { leaving.append(.setItems(section, stays)) }
            if stays != now { joining.append(.setItems(section, now)) }
        }
        for section in insertedSections {
            let items = new.itemIdentifiers(inSection: section)
            if !items.isEmpty { joining.append(.setItems(section, items)) }
        }
        let hint = ChatGalleryGridLayout.UpdateHint(inserted: insertedIndices, changed: changedIndices)
        return (insertions + leaving + joining, hint)
    }

    @concurrent
    nonisolated static func planOffMain(_ inputs: ListInputs) async -> ListPlan {
        plan(inputs)
    }

    /// The single owner of a `ListPlan` on its way to an apply: `take()` moves it out, and every other
    /// path (`deinit` included) hands it to `releaseLater(_:)`, so no animation closure keeps a plan
    /// alive on the main thread.
    private nonisolated final class PlanHandoff: @unchecked Sendable {
        private var plan: ListPlan?

        init(_ plan: ListPlan) {
            self.plan = plan
        }

        @MainActor func take() -> ListPlan? {
            let plan = self.plan
            self.plan = nil
            return plan
        }

        @MainActor func releaseLater() {
            if let plan = take() {
                ChatInfoViewController.releaseLater(plan)
            }
        }

        deinit {
            if let plan {
                ChatInfoViewController.releaseLater(plan)
            }
        }
    }

    /// Detached, so `inputs` is never held by a `@MainActor` closure and is freed off the main thread.
    /// The box keeps the task handle from holding a second copy of the plan.
    private nonisolated static func startPlanOffMain(_ inputs: ListInputs) -> Task<PlanHandoff, Never> {
        Task.detached(priority: .userInitiated) {
            PlanHandoff(await Self.planOffMain(inputs))
        }
    }

    private enum LandingPhase: String, CaseIterable {
        case steps, apply, layout, redraw, notes, cover, lease, deferred

        var signpost: StaticString {
            switch self {
            case .steps: Signposts.messagesGalleryLandingSteps
            case .apply: Signposts.messagesGalleryLandingApply
            case .layout: Signposts.messagesGalleryLandingLayout
            case .redraw: Signposts.messagesGalleryLandingRedraw
            case .notes: Signposts.messagesGalleryLandingNotes
            case .cover: Signposts.messagesGalleryLandingCover
            case .lease: Signposts.messagesGalleryLandingLease
            case .deferred: Signposts.messagesGalleryLandingDeferred
            }
        }
    }

    private var inLanding = false

    #if DEBUG
    private struct ActiveLandingForTest {
        var kind: String
        var phases: [String: Duration] = [:]
        var recordIndex: Int?
        var stack: [(phase: LandingPhase, started: Duration)] = []
    }
    private var activeLandingForTest: ActiveLandingForTest?
    private var collectingPhasesForTest: [String: Duration]?

    private static func emptyLandingPhases() -> [String: Duration] {
        Dictionary(uniqueKeysWithValues: LandingPhase.allCases.map { ($0.rawValue, Duration.zero) })
    }

    private func beginLandingTracking(kind: String, initialPhases: [String: Duration], noteCPU: Duration) {
        var phases = Self.emptyLandingPhases()
        for (key, value) in initialPhases { phases[key, default: .zero] += value }
        phases[LandingPhase.notes.rawValue, default: .zero] += noteCPU
        activeLandingForTest = ActiveLandingForTest(kind: kind, phases: phases)
    }

    private func recordLandingPhasesForTest() {
        guard var active = activeLandingForTest else { return }
        let total = active.phases.values.reduce(.zero, +)
        landingPhasesForTest.append(active.phases)
        landingDetailsForTest.append((kind: active.kind, total: total))
        active.recordIndex = landingPhasesForTest.count - 1
        activeLandingForTest = active
    }

    private func finishLandingTracking(totalCPU: Duration?) {
        guard let active = activeLandingForTest else { return }
        activeLandingForTest = nil
        if let index = active.recordIndex, landingPhasesForTest.indices.contains(index) {
            landingPhasesForTest[index] = active.phases
            let total = totalCPU ?? active.phases.values.reduce(.zero, +)
            landingDetailsForTest[index] = (kind: active.kind, total: total)
        }
    }
    #endif

    @discardableResult
    private func measurePhase<T>(_ phase: LandingPhase, _ body: @MainActor () -> T) -> T {
        #if DEBUG
        if activeLandingForTest?.stack.last?.phase == phase {
            return body()
        }
        #endif
        let signpost = Signposts.signposter.beginInterval(phase.signpost)
        #if DEBUG
        let started: Duration
        if var active = activeLandingForTest {
            let now = Self.threadCPU()
            if let parent = active.stack.last {
                active.phases[parent.phase.rawValue, default: .zero] += now - parent.started
            }
            active.stack.append((phase, now))
            activeLandingForTest = active
            started = now
        } else if collectingPhasesForTest != nil {
            started = Self.threadCPU()
        } else {
            started = .zero
        }
        #endif
        defer {
            #if DEBUG
            if var active = activeLandingForTest, let finished = active.stack.popLast() {
                let now = Self.threadCPU()
                active.phases[finished.phase.rawValue, default: .zero] += now - finished.started
                if !active.stack.isEmpty {
                    active.stack[active.stack.count - 1].started = now
                }
                if let index = active.recordIndex, landingPhasesForTest.indices.contains(index) {
                    landingPhasesForTest[index] = active.phases
                    landingDetailsForTest[index].kind = active.kind
                }
                activeLandingForTest = active
            } else if collectingPhasesForTest != nil {
                collectingPhasesForTest?[phase.rawValue, default: .zero] += Self.threadCPU() - started
            }
            #endif
            Signposts.signposter.endInterval(phase.signpost, signpost)
        }
        return body()
    }

    /// Applies the list now, planned on the main thread: for what must show at once (the visit, a Hide,
    /// a tab change, Show All).
    private func apply(animated: Bool, openDeferred: Bool = true) {
        let ownsLanding = !inLanding
        if ownsLanding {
            inLanding = true
            #if DEBUG
            beginLandingTracking(kind: "sync", initialPhases: [:], noteCPU: .zero)
            #endif
        }
        #if DEBUG
        let startedCPU = ownsLanding ? Self.threadCPU() : .zero
        #endif
        defer {
            if ownsLanding {
                #if DEBUG
                finishLandingTracking(totalCPU: Self.threadCPU() - startedCPU)
                #endif
                inLanding = false
            }
        }
        #if DEBUG
        wholeListPassesForTest += 1
        #endif
        var interruptedFade: ActivePinFade?
        let (inputs, key) = measurePhase(.cover) { () -> (ListInputs, ListKey) in
            planTurn += 1
            planning = false
            cancelLandingHoldWaiters()
            if !moveWaiting {
                pinMoveTurn += 1
                pinMoving = false
                confirmedPinMoveRevision = nil
                if let fade = activePinFade {
                    interruptedFade = fade
                    activePinFade = nil
                }
            }
            // Whole snapshot: the list crossfades or is replaced as one, and empty placeholder sections go.
            var inputs = listInputs()
            inputs.applied = nil
            return (inputs, listKey())
        }
        if let interruptedFade {
            interruptedFade.cancel(true)
            if let cell = interruptedFade.cell { fadePinCellBackIn(cell) }
        }
        let plan = measurePhase(.steps) { Self.plan(inputs) }
        applyPlan(plan, key: key, animated: animated, openDeferred: openDeferred)
        if !plan.empty, pendingLocalPin?.tab == key.tab {
            pendingLocalPin?.appliedVisually = true
        }
    }

    /// A plan is being worked out off the main thread (`reading` counts it).
    private var planning = false {
        didSet {
            #if DEBUG
            if planning != oldValue { changedForTest() }
            #endif
        }
    }
    /// Bumped by every apply: a plan that lands after a newer one is dropped.
    private var planTurn = 0

    /// When a landing began on the main thread: its wall time and the thread's own CPU time, which load
    /// on the Mac does not inflate.
    struct LandingStart {
        var wall: ContinuousClock.Instant
        var cpu: Duration
        var signpost = true
        #if DEBUG
        var kind = "read-again"
        var phases: [String: Duration] = [:]
        #endif
    }

    #if DEBUG
    /// Tests: read in place of the thread's CPU time (the cost tests count the thread's instructions).
    nonisolated(unsafe) static var workClockForTests: (@Sendable () -> Duration)?
    #endif

    nonisolated static func threadCPU() -> Duration {
        #if DEBUG
        if let clock = workClockForTests { return clock() }
        #endif
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return .seconds(time.tv_sec) + .nanoseconds(time.tv_nsec)
    }

    /// A cell fading out before its pin's move lands, tagged with its `planTurn` so a newer fade on the
    /// same cell is never undone by an older one.
    private struct ActivePinFade {
        weak var cell: UICollectionViewCell?
        var turn: Int
        var cancel: @MainActor (_ notifyPinMove: Bool) -> Void
    }
    private var activePinFade: ActivePinFade?

    private struct PinMoveLanding {
        var id: String
        var tab: ChatGalleryTab
        var moveTurn: Int
        var tapTurn: Int
        var optimisticTurn: Int
        var crossfade: Bool
        var isLocal: Bool
        var land: @MainActor (ChatInfoViewController, UICollectionViewCell?, CFTimeInterval?, @escaping @MainActor () -> Void) -> Void
        var cancel: @MainActor (ChatInfoViewController?, Bool) -> Void
    }

    private static let pinMoveMaxReplans = 3

    private static func removeOpacityAnimations(from layer: CALayer) {
        guard let keys = layer.animationKeys() else { return }
        for key in keys {
            let animation = layer.animation(forKey: key)
            if let property = animation as? CAPropertyAnimation, property.keyPath == "opacity" {
                layer.removeAnimation(forKey: key)
            } else if let group = animation as? CAAnimationGroup,
                      let children = group.animations, !children.isEmpty,
                      children.allSatisfy({ ($0 as? CAPropertyAnimation)?.keyPath == "opacity" }) {
                layer.removeAnimation(forKey: key)
            }
        }
    }

    private static func restorePinCellAlpha(_ cell: UICollectionViewCell) {
        UIView.performWithoutAnimation {
            removeOpacityAnimations(from: cell.layer)
            cell.alpha = 1
        }
    }

    private static func fadePinCellInLinearly(_ cell: UICollectionViewCell, beginTime: CFTimeInterval) {
        UIView.performWithoutAnimation {
            removeOpacityAnimations(from: cell.layer)
            cell.alpha = 1
        }
        guard Motion.suggestionFade > 0, UIView.areAnimationsEnabled else { return }
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = Float(0)
        fadeIn.toValue = Float(1)
        fadeIn.duration = Motion.suggestionFade
        fadeIn.timingFunction = CAMediaTimingFunction(name: .linear)
        fadeIn.beginTime = cell.layer.convertTime(beginTime, from: nil)
        fadeIn.fillMode = .backwards
        cell.layer.add(fadeIn, forKey: "opacity")
    }

    private func fadePinCellBackIn(_ cell: UICollectionViewCell) {
        let currentOpacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
        UIView.performWithoutAnimation {
            Self.removeOpacityAnimations(from: cell.layer)
            cell.alpha = 1
        }
        guard Motion.suggestionFade > 0, UIView.areAnimationsEnabled, currentOpacity < 0.99 else { return }
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = currentOpacity
        fadeIn.toValue = Float(1)
        fadeIn.duration = Motion.suggestionFade
        fadeIn.timingFunction = CAMediaTimingFunction(name: .linear)
        cell.layer.add(fadeIn, forKey: "opacity")
    }

    /// Fades the moving tile's ink out, then hands `apply` the faded cell on the frame the fade reaches
    /// 0, so the move and the fade-in begin in the same transaction. If the turn or the key changed
    /// meanwhile the ink fades back in; a changed key plans again.
    private func fadeThenLandPinMove(
        _ pinMove: PinMoveLanding,
        handoff: PlanHandoff,
        effectiveKey: ListKey,
        turn: Int,
        replan: @escaping @MainActor () -> Void,
        apply: @escaping @MainActor (UICollectionViewCell?, CFTimeInterval?) -> Void
    ) {
        let cell: UICollectionViewCell? = pinMove.crossfade
            ? nil
            : indexPath(forGalleryID: pinMove.id).flatMap(visibleCell(at:)).flatMap { $0.window != nil ? $0 : nil }
        guard let cell, Motion.stepFadeOut > 0, UIView.areAnimationsEnabled else {
            apply(nil, nil)
            return
        }
        if let previous = activePinFade {
            activePinFade = nil
            previous.cancel(true)
            if let previousCell = previous.cell, previousCell !== cell {
                fadePinCellBackIn(previousCell)
            }
        }
        let fadeStart = CACurrentMediaTime()
        let fadeEnd = fadeStart + Motion.stepFadeOut
        let hadPresentation = cell.layer.presentation() != nil
        let currentOpacity = cell.layer.presentation()?.opacity ?? cell.layer.opacity
        UIView.performWithoutAnimation {
            Self.removeOpacityAnimations(from: cell.layer)
            cell.alpha = 0
        }
        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = currentOpacity
        fadeOut.toValue = Float(0)
        fadeOut.duration = Motion.stepFadeOut
        fadeOut.timingFunction = CAMediaTimingFunction(name: .linear)
        fadeOut.beginTime = cell.layer.convertTime(fadeStart, from: nil)
        fadeOut.fillMode = .backwards
        cell.layer.add(fadeOut, forKey: "opacity")

        var finished = false
        var motionReported = false
        var watcher: PinFadeWatcher?

        let cancelFade: @MainActor (Bool) -> Void = { [weak self] notifyPinMove in
            guard !finished else { return }
            finished = true
            watcher?.invalidate()
            watcher = nil
            handoff.releaseLater()
            guard notifyPinMove else { return }
            guard let self else {
                Self.restorePinCellAlpha(cell)
                pinMove.cancel(nil, false)
                return
            }
            let clearedPlanning = self.planTurn == turn
            if clearedPlanning { self.planning = false }
            pinMove.cancel(self, clearedPlanning)
            #if DEBUG
            if self.closed { self.changedForTest() }
            #endif
        }

        watcher = PinFadeWatcher { [weak self] link in
            guard !finished else { return true }
            guard let self else {
                finished = true
                watcher = nil
                handoff.releaseLater()
                Self.restorePinCellAlpha(cell)
                pinMove.cancel(nil, false)
                return true
            }
            guard !self.closed, self.selectedTab == pinMove.tab else {
                finished = true
                watcher = nil
                handoff.releaseLater()
                if self.activePinFade?.turn == turn { self.activePinFade = nil }
                if self.activePinFade?.cell !== cell { Self.restorePinCellAlpha(cell) }
                let clearedPlanning = self.planTurn == turn
                if clearedPlanning { self.planning = false }
                pinMove.cancel(self, clearedPlanning)
                #if DEBUG
                if self.closed { self.changedForTest() }
                #endif
                return true
            }
            guard self.planTurn == turn, self.pinMoveTurn == pinMove.moveTurn else {
                finished = true
                watcher = nil
                handoff.releaseLater()
                if self.activePinFade?.turn == turn {
                    self.activePinFade = nil
                    self.fadePinCellBackIn(cell)
                }
                pinMove.cancel(self, false)
                return true
            }
            guard !self.isGone(pinMove.id), !self.isCoveredNow(pinMove.id) else {
                finished = true
                watcher = nil
                handoff.releaseLater()
                if self.activePinFade?.turn == turn { self.activePinFade = nil }
                if self.activePinFade?.cell !== cell { Self.restorePinCellAlpha(cell) }
                if self.pendingLocalPin?.activeMoveTurn == pinMove.moveTurn {
                    self.clearPendingLocalPin()
                }
                let clearedPlanning = self.planTurn == turn
                if clearedPlanning { self.planning = false }
                pinMove.cancel(self, clearedPlanning)
                if !self.listKey().showsTheSame(as: self.appliedKey) {
                    self.applyOffMain(animated: false)
                }
                return true
            }
            let now = CACurrentMediaTime()
            let presentationOpacity = cell.layer.presentation()?.opacity
            if !motionReported {
                let dropped: Bool
                if currentOpacity <= 0.015 {
                    dropped = true
                } else if let presentationOpacity {
                    dropped = presentationOpacity < currentOpacity - 0.001
                } else {
                    dropped = !hadPresentation || now >= fadeEnd
                }
                if dropped || now >= fadeEnd {
                    motionReported = true
                    self.finishPinTapToMotion(tapTurn: pinMove.tapTurn)
                }
            }
            let reachedZero = now >= fadeEnd || (now > fadeStart && (presentationOpacity.map { $0 < 0.015 } ?? false))
            guard reachedZero else { return false }
            finished = true
            watcher = nil
            guard self.listKey().showsTheSame(as: effectiveKey) else {
                handoff.releaseLater()
                if self.activePinFade?.turn == turn {
                    self.activePinFade = nil
                    self.fadePinCellBackIn(cell)
                }
                replan()
                return true
            }
            if self.activePinFade?.turn == turn { self.activePinFade = nil }
            let rawFrameDuration = link.targetTimestamp - link.timestamp
            let frameDuration = rawFrameDuration > 0 ? min(0.02, rawFrameDuration) : (1.0 / 60.0)
            let fadeInStart = max(fadeEnd, now - frameDuration)
            apply(cell, fadeInStart)
            return true
        }

        activePinFade = ActivePinFade(cell: cell, turn: turn, cancel: cancelFade)
        recordPinTapPhase("fadeStart", tapTurn: pinMove.tapTurn)
    }

    private func applyOffMain(
        animated: Bool, landing start: LandingStart? = nil, clearPinMotionIfMissing: String? = nil,
        pinMove: PinMoveLanding? = nil
    ) {
        #if DEBUG
        collectingPhasesForTest = start?.phases ?? [:]
        #endif
        let (turn, inputs, key) = measurePhase(.cover) { () -> (Int, ListInputs, ListKey) in
            planTurn += 1
            let turn = planTurn
            planning = true
            return (turn, listInputs(), listKey())
        }
        let noteCost = measurePhase(.notes) {
            let summary = model.summary(conversation)
            let marks = summary?.hiddenMessageIDs
            let hidesMedia = summary?.hidesMedia ?? false
            let all = Array(tabs.values)
            return enqueueNote(tabs: all, marks: marks, hidesMedia: hidesMedia, notify: false)
        }
        #if DEBUG
        let setupPhases = collectingPhasesForTest ?? [:]
        collectingPhasesForTest = nil
        let landingKind = start?.kind ?? "first-page"
        #endif
        // The landing's first main-thread part ends here.
        let landing = start.map { (wall: ContinuousClock.now - $0.wall, cpu: Self.threadCPU() - $0.cpu, signpost: $0.signpost) }
        let planTask = Self.startPlanOffMain(inputs)
        if let pinMove {
            recordPinTapPhase(pinMove.isLocal ? "localPlanStart" : "planStart", tapTurn: pinMove.tapTurn)
        }
        Task { [weak self] in
            let handoff = await planTask.value
            let note = await noteCost.value
            #if DEBUG
            await self?.waitIfNextOffMainPlanHeldForTest()
            #endif
            guard let self else {
                handoff.releaseLater()
                pinMove?.cancel(nil, false)
                return
            }
            @MainActor func canProceed() -> Bool {
                guard self.planTurn == turn else {
                    handoff.releaseLater()
                    pinMove?.cancel(self, false)
                    #if DEBUG
                    self.offMainPlansDroppedForTest += 1
                    if pinMove == nil { self.changedForTest() }
                    #endif
                    return false
                }
                guard !self.closed else {
                    handoff.releaseLater()
                    self.planning = false
                    pinMove?.cancel(self, true)
                    #if DEBUG
                    self.changedForTest()
                    #endif
                    return false
                }
                if let pinMove {
                    guard self.selectedTab == pinMove.tab, self.pinMoveTurn == pinMove.moveTurn else {
                        handoff.releaseLater()
                        self.planning = false
                        pinMove.cancel(self, true)
                        return false
                    }
                    guard !self.isGone(pinMove.id), !self.isCoveredNow(pinMove.id) else {
                        handoff.releaseLater()
                        self.planning = false
                        if self.pendingLocalPin?.activeMoveTurn == pinMove.moveTurn {
                            self.clearPendingLocalPin()
                        }
                        pinMove.cancel(self, true)
                        if !self.listKey().showsTheSame(as: self.appliedKey) {
                            self.applyOffMain(animated: false)
                        }
                        return false
                    }
                }
                return true
            }
            guard canProceed() else { return }
            if !self.held.isEmpty {
                await self.waitForHeldActionsBeforeLanding()
                guard canProceed() else { return }
            }
            if let pinMove {
                self.recordPinTapPhase(pinMove.isLocal ? "localPlanBack" : "planBack", tapTurn: pinMove.tapTurn)
            }
            #if DEBUG
            let checkWall = ContinuousClock.now
            let checkCPU = Self.threadCPU()
            self.collectingPhasesForTest = setupPhases
            #endif
            let (effectiveKey, matches) = self.measurePhase(.cover) { () -> (ListKey, Bool) in
                // Only what shows decides; a newer landing has its own plan and turn.
                var effectiveKey = key
                if let transition = note.removedOnlyRule, effectiveKey.cover.rule == transition.before {
                    effectiveKey.cover.rule = transition.after
                }
                return (effectiveKey, self.listKey().showsTheSame(as: effectiveKey))
            }
            #if DEBUG
            let preApplyPhases = self.collectingPhasesForTest ?? setupPhases
            self.collectingPhasesForTest = nil
            let checkWallDelta = ContinuousClock.now - checkWall
            let checkCPUDelta = Self.threadCPU() - checkCPU
            #endif
            let retry: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                let retryStart: LandingStart? = landing.map { prior -> LandingStart in
                    #if DEBUG
                    var retry = LandingStart(wall: ContinuousClock.now, cpu: Self.threadCPU(), signpost: prior.signpost)
                    retry.kind = landingKind
                    return retry
                    #else
                    return LandingStart(wall: ContinuousClock.now, cpu: Self.threadCPU(), signpost: prior.signpost)
                    #endif
                }
                self.applyOffMain(
                    animated: animated,
                    landing: retryStart,
                    clearPinMotionIfMissing: clearPinMotionIfMissing,
                    pinMove: pinMove
                )
            }
            guard matches else {
                handoff.releaseLater()
                retry()
                return
            }
            let applyMatched: @MainActor (UICollectionViewCell?, CFTimeInterval?) -> Void = { [weak self] fadedCell, fadeInStart in
                guard let self else {
                    handoff.releaseLater()
                    if let fadedCell { Self.restorePinCellAlpha(fadedCell) }
                    pinMove?.cancel(nil, false)
                    return
                }
                let interval = landing?.signpost == true ? Signposts.signposter.beginInterval(Signposts.messagesGalleryReadAgainApply) : nil
                #if DEBUG
                let started = ContinuousClock.now
                let startedCPU = Self.threadCPU()
                self.beginLandingTracking(kind: landingKind, initialPhases: preApplyPhases, noteCPU: note.cpu)
                #endif
                self.inLanding = true
                defer {
                    #if DEBUG
                    if self.activeLandingForTest != nil { self.finishLandingTracking(totalCPU: nil) }
                    #endif
                    self.inLanding = false
                }
                self.measurePhase(.cover) {
                    self.planning = false
                    if let pinMove, self.pinMoveTurn == pinMove.moveTurn { self.pinMoving = false }
                }
                if let pinMove {
                    pinMove.land(self, fadedCell, fadeInStart) {
                        guard var plan = handoff.take() else { return }
                        if let confirmed = self.confirmedPinMoveRevision,
                           confirmed.tab == pinMove.tab,
                           confirmed.moveTurn == pinMove.moveTurn {
                            self.confirmedPinMoveRevision = nil
                            plan.readRevision = confirmed.readRevision
                            plan.readRemovalCursor = confirmed.readRemovalCursor
                        }
                        self.applyPlan(plan, key: effectiveKey, animated: animated, openDeferred: false)
                        if pinMove.isLocal,
                           self.pendingLocalPin?.tab == pinMove.tab,
                           self.pendingLocalPin?.activeMoveTurn == pinMove.moveTurn {
                            self.pendingLocalPin?.appliedVisually = true
                        }
                    }
                    handoff.releaseLater()
                    // Outside the Motion block and after layout and `lease.check`, so a viewer is never presented
                    // inside an active animation or against the list before the apply.
                    self.measurePhase(.deferred) {
                        self.scheduleDeferredOpen()
                    }
                } else if let plan = handoff.take() {
                    self.applyPlan(plan, key: effectiveKey, animated: animated)
                }
                if let moving = clearPinMotionIfMissing {
                    self.measurePhase(.deferred) {
                        if self.pinMotion == moving, self.byID[moving] == nil {
                            let tapTurn = self.pinMotionTapTurn
                            let optimisticTurn = self.pinMotionOptimisticTurn
                            self.pinMotion = nil
                            self.pinMotionTapTurn = 0
                            self.pinMotionOptimisticTurn = 0
                            self.cancelPinTapToMotion(tapTurn: tapTurn, restoreID: moving, optimisticTurn: optimisticTurn)
                            #if DEBUG
                            self.pinActionElapsedForTest = nil
                            #endif
                        }
                    }
                }
                if let interval { Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, interval) }
                #if DEBUG
                if let landing {
                    // The layout pass the apply sets off is taken now when a test measures it (`pinMove.land` already
                    // runs it inside the motion block).
                    if pinMove == nil, self.measuresLayoutForTest {
                        self.measurePhase(.layout) { self.collectionView.layoutIfNeeded() }
                    }
                    let totalCPU = landing.cpu + note.cpu + checkCPUDelta + (Self.threadCPU() - startedCPU)
                    // Two turns: the one the read landed in (`landing`), and this one.
                    let applyTurn = note.cpu + checkCPUDelta + (Self.threadCPU() - startedCPU)
                    if pinMove != nil {
                        self.pinMovesAppliedForTest += 1
                        self.pinMoveCPUForTest.append(totalCPU)
                        self.pinMoveTurnCPUsForTest.append((tap: nil, moveTap: pinMove?.tapTurn ?? 0, turns: [landing.cpu, applyTurn]))
                    }
                    self.readAgainAppliesForTest.append(landing.wall + note.wall + checkWallDelta + (ContinuousClock.now - started))
                    self.readAgainCPUForTest.append(max(landing.cpu, applyTurn))
                    self.finishLandingTracking(totalCPU: totalCPU)
                    self.inLanding = false
                    self.changedForTest()
                } else {
                    self.finishLandingTracking(totalCPU: nil)
                    self.inLanding = false
                }
                #endif
            }
            if let pinMove {
                self.fadeThenLandPinMove(
                    pinMove,
                    handoff: handoff,
                    effectiveKey: effectiveKey,
                    turn: turn,
                    replan: retry,
                    apply: applyMatched
                )
            } else {
                applyMatched(nil, nil)
            }
        }
    }

    /// Opens a tapped photo or video that waited (`openWhenHere`), through the gate; clears it when its
    /// item is no longer listed. Also called when `pinMoving` or `planning` ends without an apply, so
    /// no deferred open is lost.
    private func openDeferredIfReady() {
        guard !closed else { return }
        if let id = openWhenHere, isGone(id) {
            openWhenHere = nil
            #if DEBUG
            if pendingDeferredOpenForTest?.itemID == id { pendingDeferredOpenForTest = nil }
            #endif
            return
        }
        if let id = openWhenHere, let item = byID[id], item.file?.state == .ready, item.file?.file != nil, presentedViewController == nil {
            openWhenHere = nil
            guard isLooking(at: id) else { return }
            gate(id) { controller, now in
                if let file = now.file, file.state == .ready { controller.openFile(file, of: now, loaded: true) }
            }
        } else if let id = openWhenHere, let item = byID[id], item.media?.state == .ready, item.media?.file != nil, presentedViewController == nil {
            openWhenHere = nil
            // Through the gate, as the tap was: a change since this plan's read is read before the viewer
            // opens.
            #if DEBUG
            let trace: DeferredOpenTraceForTest
            if let existing = pendingDeferredOpenForTest, existing.itemID == id {
                trace = existing
            } else {
                trace = DeferredOpenTraceForTest(itemID: id)
                pendingDeferredOpenForTest = trace
            }
            gate(id, refused: { [weak self, trace] in
                if self?.pendingDeferredOpenForTest === trace {
                    self?.pendingDeferredOpenForTest = nil
                }
            }) { controller, now in
                guard now.media?.state == .ready, now.media?.file != nil, controller.presentedViewController == nil else {
                    if controller.pendingDeferredOpenForTest === trace {
                        controller.pendingDeferredOpenForTest = nil
                    }
                    return
                }
                // Still behind the model: opens at the next landing.
                if controller.reading { controller.openWhenHere = now.id } else { controller.openViewer(at: now) }
            }
            #else
            gate(id) { controller, now in
                guard now.media?.state == .ready, now.media?.file != nil, controller.presentedViewController == nil else { return }
                if controller.reading { controller.openWhenHere = now.id } else { controller.openViewer(at: now) }
            }
            #endif
        } else if let id = openWhenHere, byID[id] == nil {
            openWhenHere = nil
            #if DEBUG
            if pendingDeferredOpenForTest?.itemID == id { pendingDeferredOpenForTest = nil }
            #endif
        }
    }

    /// On the next turn, so building the viewer does not share the landing's frame.
    private func scheduleDeferredOpen() {
        guard !closed, openWhenHere != nil else { return }
        #if DEBUG
        let scheduled = ContinuousClock.now
        #endif
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            #if DEBUG
            let readyID: String?
            if !self.closed, self.presentedViewController == nil,
               let id = self.openWhenHere, let media = self.byID[id]?.media,
               media.state == .ready, media.file != nil {
                readyID = id
            } else {
                readyID = nil
            }
            let lag = ContinuousClock.now - scheduled
            let trace: DeferredOpenTraceForTest?
            if let readyID {
                let fresh = DeferredOpenTraceForTest(itemID: readyID)
                fresh.inScheduleTurn = true
                self.pendingDeferredOpenForTest = fresh
                trace = fresh
            } else {
                trace = nil
            }
            let cpuStart = Self.threadCPU()
            #endif
            self.openDeferredIfReady()
            #if DEBUG
            if let trace {
                let cpu = Self.threadCPU() - cpuStart
                trace.inScheduleTurn = false
                self.deferredOpenLagForTest = lag
                self.deferredOpenCPUForTest = self.deferredOpenCPUForTest.map { max($0, cpu) } ?? cpu
                if trace.openedViewer {
                    let present = cpu > trace.ownInTurnCPU ? cpu - trace.ownInTurnCPU : .zero
                    let turnCPU = trace.ownInTurnCPU + present
                    if let index = trace.recordIndex, self.deferredOpenPresentsForTest.indices.contains(index) {
                        self.deferredOpenPresentsForTest[index] = present
                    }
                    self.recordDeferredOpenCPUForTest(own: trace.ownCPU, present: present, turn: turnCPU)
                }
            }
            self.changedForTest()
            #endif
        }
    }

    private func applyPlan(
        _ plan: ListPlan, key: ListKey, animated: Bool, openDeferred: Bool = true
    ) {
        var previousSnapshot: NSDiffableDataSourceSnapshot<Section, Item>?
        var steps: [SectionStep]?
        var replacedState: (
            [String: ChatGalleryItem], [String: String], [UUID: [String]],
            [MediaViewerItem], [String: Int], Set<String>
        )?
        defer {
            if let replaced = replacedState {
                #if DEBUG
                Self.releaseLater((
                    replaced.0, replaced.1, replaced.2, replaced.3, replaced.4, replaced.5,
                    plan.shownIDs, plan.left, plan.steps, plan.updateHint, plan.redrawn, plan.releaseProbeForTest
                ))
                #else
                Self.releaseLater((
                    replaced.0, replaced.1, replaced.2, replaced.3, replaced.4, replaced.5,
                    plan.shownIDs, plan.left, plan.steps, plan.updateHint, plan.redrawn
                ))
                #endif
            }
        }
        let shouldApply = measurePhase(.cover) { () -> Bool in
            // A Pin's move waits for the hold menu to close, and any other update waits with it, so the tile
            // does not move under the closing preview; unless something leaves the list, which goes at once.
            if moveWaiting, !plan.empty, (plan.basis == listApplies ? plan.left.isEmpty : Set(byID.keys).isSubset(of: plan.shownIDs)) { return false }
            previousSnapshot = appliedSnapshot
            appliedKey = key
            pendingRemovedOnlyRule = nil
            if let before = showAllCoverBefore, key.cover != before { showAllCoverBefore = nil }
            replacedState = (byID, byMedia, byMessage, viewerItems, viewerIndex, viewerMediaIDs)
            byID = plan.byID
            byMedia = plan.byMedia
            byMessage = plan.byMessage
            loadingIDs = plan.loadingIDs
            viewerItems = plan.viewerOrder
            viewerIndex = plan.viewerIndex
            viewerMediaIDs = plan.viewerMediaIDs
            appliedRevision = plan.readRevision
            if reconcileGone(after: plan, tab: key.tab) { needsOverflowReload = true }
            steps = plan.basis == listApplies ? plan.steps : nil
            listApplies += 1
            appliedSnapshot = plan.snapshot
            // An item that left (covered, gone): its decodes stop synchronously, and any tab crossfade with
            // them.
            for item in plan.left {
                if let media = item.media {
                    pictures.invalidateTickets(for: media.id)
                    viewerPictures.invalidateTickets(for: media.id)
                }
                linkTickets.removeValue(forKey: item.id)?.invalidate()
            }
            if isTabOverflowed || !goneSinceApplied.isEmpty { revokeCoveredTickets() }
            if !plan.left.isEmpty { collectionView.layer.removeAllAnimations() }
            shownItems = byID
            return true
        }
        guard shouldApply else {
            Self.releaseLater(plan)
            return
        }
        guard !plan.empty else {
            measurePhase(.cover) {
                Self.releaseLater(previousSnapshot)
                previousSnapshot = nil
            }
            measurePhase(.apply) {
                if collectionView.collectionViewLayout === gridLayout {
                    gridLayout.clearUpdateHint()
                }
                #if DEBUG
                snapshotAppliesForTest += 1
                #endif
                dataSource.apply(plan.snapshot, animatingDifferences: false)
            }
            measurePhase(.deferred) {
                resumeListApplyWaiters()
            }
            #if DEBUG
            lastPlanStepSectionsForTest = 0
            changedForTest()
            #endif
            return
        }
        measurePhase(.cover) {
            if plan.anyLoading { followTransfers() }
            if let menuItem, byID[menuItem] == nil { collectionView.contextMenuInteraction?.dismissMenu() }
        }
        #if DEBUG
        let listStarted = ContinuousClock.now
        #endif
        needsPageEndCheck = false
        if let steps {
            #if DEBUG
            let namedStepSections = Set(steps.map { step -> Section in
                switch step {
                case .insertSection(let section, before: _), .setItems(let section, _): section
                }
            }).count
            if namedStepSections > 0 {
                lastPlanStepSectionsForTest = namedStepSections
            }
            if steps.contains(where: {
                if case .insertSection(.month, before: let anchor) = $0 { anchor != nil } else { false }
            }) {
                activeLandingForTest?.kind = "month-rollover"
            }
            #endif
            measurePhase(.steps) {
                Self.releaseLater(previousSnapshot)
                previousSnapshot = nil
            }
            if steps.isEmpty {
                listApplied()
            } else {
                let usesGridLayout = collectionView.collectionViewLayout === gridLayout
                applyingSectionSteps = true
                deferredListApplied = false
                measurePhase(.apply) {
                    if usesGridLayout {
                        if let hint = plan.updateHint {
                            gridLayout.setUpdateHint(hint)
                        } else {
                            gridLayout.clearUpdateHint()
                        }
                    }
                    #if DEBUG
                    snapshotAppliesForTest += 1
                    #endif
                    dataSource.apply(plan.snapshot, animatingDifferences: animated) { [weak self] in
                        guard let self else { return }
                        if self.applyingSectionSteps {
                            self.deferredListApplied = true
                        } else {
                            self.listApplied()
                        }
                    }
                }
                applyingSectionSteps = false
                if deferredListApplied {
                    deferredListApplied = false
                    listApplied()
                }
            }
            measurePhase(.redraw) {
                redraw(plan.redrawn)
            }
        } else {
            let snapshot = measurePhase(.steps) {
                Self.releaseLater(previousSnapshot)
                previousSnapshot = nil
                // Prepared cells included, and what changed while its cell was off screen.
                #if DEBUG
                wholeListPassesForTest += 1
                lastPlanStepSectionsForTest = 0
                #endif
                var snapshot = plan.snapshot
                let waiting = redrawOnShow.map { Item.gallery($0) }.filter { snapshot.indexOfItem($0) != nil }
                if !waiting.isEmpty { snapshot.reconfigureItems(waiting) }
                redrawOnShow = []
                return snapshot
            }
            measurePhase(.apply) {
                if collectionView.collectionViewLayout === gridLayout {
                    gridLayout.clearUpdateHint()
                }
                #if DEBUG
                snapshotAppliesForTest += 1
                #endif
                dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in self?.listApplied() }
            }
        }
        #if DEBUG
        listAppliesForTest.append((ContinuousClock.now - listStarted, steps != nil))
        holdLandingEventsForTest.append("landingApply")
        recordLandingPhasesForTest()
        #endif
        measurePhase(.lease) {
            lease.check(key.tab, ids: plan.shownIDs, left: plan.left)
        }
        measurePhase(.deferred) {
            resumeListApplyWaiters()
            if openDeferred { scheduleDeferredOpen() }
        }
        #if DEBUG
        changedForTest()
        #endif
    }

    private func listApplied() {
        measurePhase(.cover) {
            updatePinRoom()
            placeTabs()
            reportFold()
            endOpenInterval()
        }
        let reloadAfterOverflow = needsOverflowReload
        needsOverflowReload = false
        measurePhase(.redraw) {
            for indexPath in collectionView.indexPathsForVisibleItems {
                guard case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
                      let id = galleryIDs.string(for: intID),
                      let item = byID[id] else { continue }
                if reloadAfterOverflow, let cell = collectionView.cellForItem(at: indexPath) as? ChatGalleryTileCell {
                    configureTile(cell, item)
                    autoLoadIfNeeded(item)
                } else if let cell = collectionView.cellForItem(at: indexPath) as? UICollectionViewListCell,
                          needsLinkPicture(item) {
                    configureLine(cell, item)
                }
            }
        }
        if needsPageEndCheck {
            measurePhase(.deferred) { checkPageEndIfNeeded() }
        }
        if !closed, !warmUpStarted, tabs[selectedTab]?.loaded == true {
            startViewerWarmUpIfNeeded()
        }
        #if DEBUG
        changedForTest()
        #endif
    }

    /// While `sectionSteps` apply, the snapshots lack trailing sections or joining items, so page-end
    /// checks wait for `listApplied`.
    private var applyingSectionSteps = false
    /// A `listApplied` from the final section step, run right after `applyingSectionSteps` clears.
    private var deferredListApplied = false
    /// A page-end check deferred by `applyingSectionSteps`.
    private var needsPageEndCheck = false

    private func checkPageEndIfNeeded() {
        guard needsPageEndCheck else { return }
        needsPageEndCheck = false
        guard !closed, !applyingSectionSteps, tabs[selectedTab]?.next != nil else { return }
        let ahead = collectionView.bounds.height * FixedChoices.messagesGalleryPageAhead
        let contentHeight = max(collectionView.contentSize.height, collectionView.collectionViewLayout.collectionViewContentSize.height)
        guard ahead > 0, contentHeight > 0 else { return }
        if (collectionView.isDragging || collectionView.isDecelerating),
           contentHeight - (collectionView.contentOffset.y + collectionView.bounds.height) < ahead {
            loadMore(selectedTab)
            return
        }
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard case .gallery? = dataSource.itemIdentifier(for: indexPath),
                  let cell = collectionView.cellForItem(at: indexPath) else { continue }
            if contentHeight - cell.frame.maxY < ahead {
                loadMore(selectedTab)
                return
            }
        }
    }

    /// Waits for the next apply after `before`, or Info's end; returns at once if one has landed since.
    private func nextListApply(after before: Int) async {
        guard !closed, listApplies == before else { return }
        await withCheckedContinuation { listApplyWaiters.append($0) }
    }

    private var listApplyWaiters: [CheckedContinuation<Void, Never>] = []

    private func resumeListApplyWaiters() {
        let waiting = listApplyWaiters
        listApplyWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Draws changed items again in place, with no copy or diff of the list. A diffable list throws
    /// when the collection view itself is told to reconfigure, so the cell on screen is configured
    /// here; one prepared off screen is configured as it shows.
    private func redraw(_ items: [Item]) {
        guard !items.isEmpty else { return }
        var visiblePaths: Set<IndexPath>?
        for case .gallery(let intID) in items {
            guard let id = galleryIDs.string(for: intID),
                  let item = byID[id],
                  let indexPath = dataSource.indexPath(for: .gallery(intID)) else { continue }
            guard let cell = onScreenCandidateCell(at: indexPath) else {
                redrawOnShow.insert(intID)
                continue
            }
            let paths: Set<IndexPath>
            if let cached = visiblePaths {
                paths = cached
            } else {
                let current = Set(collectionView.indexPathsForVisibleItems)
                visiblePaths = current
                paths = current
            }
            guard paths.contains(indexPath) else {
                redrawOnShow.insert(intID)
                continue
            }
            switch cell {
            case let cell as ChatGalleryTileCell: configureTile(cell, item)
            case let cell as UICollectionViewListCell: configureLine(cell, item)
            default: redrawOnShow.insert(intID)
            }
        }
    }

    private func indexPath(forGalleryID id: String) -> IndexPath? {
        guard let intID = galleryIDs.existingID(for: id) else { return nil }
        return dataSource.indexPath(for: .gallery(intID))
    }

    /// Items whose content changed while their cell was prepared and not shown.
    private var redrawOnShow = Set<Int>()

    private var shownItems: [String: ChatGalleryItem] = [:]
    private var loadingIDs: [String] = []
    /// The photo or video that came as a file and shows in the viewer; its listed item decides whether
    /// it may still show.
    private var shownFile: (media: String, item: String)?
    private var byMedia: [String: String] = [:]
    private var viewerItems: [MediaViewerItem] = []
    private var viewerIndex: [String: Int] = [:]
    private var viewerMediaIDs: Set<String> = []
    /// The cover when Show All was tapped: once it opens past this, the revealed items crossfade in and
    /// this clears.
    private var showAllCoverBefore: Cover?
    /// Show All (the cover or its row) is in the list now.
    private var listsCover: Bool {
        guard let list = appliedSnapshot else { return false }
        return [Section.coverRow, .status].contains { section in
            list.indexOfSection(section) != nil && list.itemIdentifiers(inSection: section).contains { if case .cover = $0 { true } else { false } }
        }
    }

    private var firstGalleryItem: Item? {
        guard let list = appliedSnapshot else { return nil }
        for section in list.sectionIdentifiers {
            switch section {
            case .pinned, .month: if let first = list.itemIdentifiers(inSection: section).first { return first }
            default: continue
            }
        }
        return nil
    }


    private func endOpenInterval() {
        guard let openInterval, tabs[selectedTab]?.loaded == true else { return }
        let tab = selectedTab
        Signposts.signposter.endInterval(Signposts.messagesGalleryOpen, openInterval, "\(tab.rawValue)")
        self.openInterval = nil
    }

    // MARK: Idle viewer warm-up

    /// Core Animation commits on `.beforeWaiting` at order 2,000,000: right after it, slices run only
    /// after the frame's commit.
    private static let warmUpObserverOrder: CFIndex = 2_000_001

    private func startViewerWarmUpIfNeeded() {
        guard !closed, !warmUpStarted, warmUpObserver == nil else { return }
        warmUpStarted = true
        warmUpNextStep = 0
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue,
            true,
            Self.warmUpObserverOrder
        ) { [weak self] observer, _ in
            MainActor.assumeIsolated {
                guard let self else {
                    if let observer {
                        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .defaultMode)
                        CFRunLoopObserverInvalidate(observer)
                    }
                    return
                }
                #if DEBUG
                self.warmUpTurnForTest += 1
                #endif
                self.runNextViewerWarmUpSlice()
            }
        }
        guard let observer else { return }
        warmUpObserver = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .defaultMode)
        syncWarmUpTouchObserver()
        #if DEBUG
        warmUpRunsForTest += 1
        changedForTest()
        #endif
    }

    private func stopViewerWarmUpObserver() {
        removeWarmUpTouchObserver()
        guard let observer = warmUpObserver else { return }
        warmUpObserver = nil
        CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .defaultMode)
        CFRunLoopObserverInvalidate(observer)
    }

    private func syncWarmUpTouchObserver() {
        guard !closed, warmUpObserver != nil else {
            removeWarmUpTouchObserver()
            return
        }
        guard let window = viewIfLoaded?.window else {
            removeWarmUpTouchObserver()
            return
        }
        if let existing = warmUpTouchObserver {
            if existing.view !== window {
                existing.view?.removeGestureRecognizer(existing)
                window.addGestureRecognizer(existing)
            }
        } else {
            let touchObserver = WarmUpTouchObserver()
            window.addGestureRecognizer(touchObserver)
            warmUpTouchObserver = touchObserver
        }
    }

    private func removeWarmUpTouchObserver() {
        guard let touchObserver = warmUpTouchObserver else { return }
        warmUpTouchObserver = nil
        touchObserver.view?.removeGestureRecognizer(touchObserver)
    }

    private var isScrollingOrMenuOpen: Bool {
        if let collectionView, collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating {
            return true
        }
        return menuItem != nil || menuClosing
    }

    private var canRunViewerWarmUpSlice: Bool {
        !closed
            && held.isEmpty
            && !reading
            && pageTasks.isEmpty && !tabs.values.contains(where: \.loading)
            && !inLanding
            && !applyingSectionSteps
            && presentedViewController == nil
            && !lease.isOpen
            && !lease.presenting
            && !isScrollingOrMenuOpen
            && (warmUpTouchObserver?.activeTouches ?? 0) == 0
    }

    private func runNextViewerWarmUpSlice() {
        guard !closed, warmUpNextStep < FixedChoices.messagesViewerWarmUpSlices else {
            stopViewerWarmUpObserver()
            return
        }
        syncWarmUpTouchObserver()
        guard canRunViewerWarmUpSlice else { return }
        let step = warmUpNextStep
        warmUpNextStep += 1
        #if DEBUG
        let startedCPU = Self.threadCPU()
        #endif
        MediaViewerController.warmUp(step: step)
        #if DEBUG
        let sliceCPU = Self.threadCPU() - startedCPU
        warmUpSlicesForTest.append(sliceCPU)
        warmUpSliceTurnsForTest.append(warmUpTurnForTest)
        if sliceCPU > FixedChoices.messagesViewerWarmUpSliceBudget {
            warmUpOverBudgetSlicesForTest.append((step: step, cpu: sliceCPU))
        }
        #endif
        if warmUpNextStep >= FixedChoices.messagesViewerWarmUpSlices {
            stopViewerWarmUpObserver()
        } else {
            // Wakes the next idle turn, so the remaining slices run while the screen is still.
            DispatchQueue.main.async { [weak self] in _ = self }
        }
        #if DEBUG
        changedForTest()
        #endif
    }

    private func pick(_ tab: ChatGalleryTab) {
        guard tab != self.selectedTab else { return }
        Signposts.signposter.emitEvent(Signposts.messagesGalleryTab, "\(tab.rawValue)")
        // What is open from the tab leaving closes with the switch.
        if lease.isOpen || lease.holds != nil || lease.presenting { lease.revoke() }
        tabs[self.selectedTab]?.offset = galleryOffset
        // Read before the new tab's list goes in: a shorter list clamps the scroll.
        let wasPinned = (galleryOffset ?? -1) > -0.5
        self.selectedTab = tab
        showAllCoverBefore = nil
        pinMotion = nil
        pinMotionTapTurn = 0
        pinMotionOptimisticTurn = 0
        clearPendingLocalPin()
        confirmedPinMoveRevision = nil
        optimisticPinTurns = [:]
        cancelActivePinTapToMotion()
        let interruptedFade = activePinFade
        if let fade = interruptedFade {
            activePinFade = nil
            if let cell = fade.cell { Self.restorePinCellAlpha(cell) }
        }
        needsOverflowReload = false
        #if DEBUG
        pinActionElapsedForTest = nil
        pinMovePhasesForTest = [:]
        #endif
        keepsPinned = wasPinned
        pinnedAt = max(0, tabs[tab]?.offset ?? 0)
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesGalleryOpen)
        UIView.transition(with: collectionView, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            let wantsGrid = tab == .media
            if wantsGrid != (self.collectionView.collectionViewLayout === self.gridLayout) {
                self.gridLayout.invalidateCaches()
                self.collectionView.setCollectionViewLayout(wantsGrid ? self.gridLayout : self.makeLayout(), animated: false)
                self.updateVisibleRowBackgrounds()
            }
            self.apply(animated: false, openDeferred: false)
            self.collectionView.layoutIfNeeded()
            self.restoreOffset()
        }
        interruptedFade?.cancel(true)
        openDeferredIfReady()
        if tabs[tab]?.loaded != true {
            load(tab)
        } else if tabs[tab]?.stale == true {
            refresh(tab)
        }
    }

    private var galleryOffset: CGFloat? {
        guard let pin = tabsPinY else { return nil }
        return collectionView.contentOffset.y + collectionView.adjustedContentInset.top - pin
    }

    /// A tab comes back where it was, the tabs still pinned; one never seen starts under them. A tab
    /// shorter than the screen gets room below it, or the list would fall back to Info's top.
    private func restoreOffset() {
        updatePinRoom()
        guard keepsPinned, let pin = tabsPinY else { return }
        let wanted = pinnedAt
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom)
        collectionView.contentOffset.y = min(maxY, pin + wanted - collectionView.adjustedContentInset.top)
    }

    /// The tabs stay pinned after a tab change, until the list is scrolled back above them.
    private var keepsPinned = false
    private var pinRoom: CGFloat = 0
    private var pinnedAt: CGFloat = 0

    private func updatePinRoom() {
        let wanted = pinnedAt
        var room: CGFloat = 0
        if keepsPinned, let pin = tabsPinY {
            let inset = collectionView.adjustedContentInset
            let visible = collectionView.bounds.height - inset.top - (inset.bottom - pinRoom)
            room = max(0, visible + wanted - (collectionView.contentSize.height - pin))
        }
        guard abs(room - pinRoom) > 0.5 else { return }
        collectionView.contentInset.bottom += room - pinRoom
        pinRoom = room
    }

    // MARK: The tabs, pinned under the bar

    private var tabsPinY: CGFloat? {
        guard let indexPath = dataSource.indexPath(for: .tabs) else { return nil }
        return collectionView.layoutAttributesForItem(at: indexPath)?.frame.minY
    }

    private func placeTabs() {
        guard let collectionView, let pin = tabsPinY else {
            tabsBar.isHidden = true
            return
        }
        tabsBar.isHidden = false
        tabsBar.select(selectedTab)
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let y = max(pin, top)
        tabsBar.frame = CGRect(x: 0, y: y, width: collectionView.bounds.width, height: ChatGalleryTabsBar.height)
        tabsBar.setStuck(y > pin + 0.5)
    }

    /// Info's first height ends one row of tiles under the tabs.
    private func reportFold() {
        guard let onFold, let pin = tabsPinY, let window = view.window else { return }
        // Before the first page, where the first row will be.
        let side = ChatGalleryRules.tileSide(forWidth: collectionView.bounds.width, columns: ChatGalleryRules.columns(forWidth: collectionView.bounds.width))
        var bottom = pin + ChatGalleryTabsBar.height + 36 + side
        if let first = firstGalleryItem,
           let indexPath = dataSource.indexPath(for: first), let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame {
            bottom = frame.maxY
        }
        // And the start of the next row, so the list reads as more below.
        bottom += (side * FixedChoices.messagesGalleryFoldNextRow).rounded()
        let inWindow = collectionView.convert(CGPoint(x: 0, y: bottom), to: window).y
        onFold(inWindow)
    }

    // MARK: Layout

    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            guard let self, let section = self.dataSource?.sectionIdentifier(for: index) else { return nil }
            return self.layoutSection(section, environment: environment)
        }
    }

    private func isEmptySection(_ section: Section) -> Bool {
        guard let snapshot = appliedSnapshot, snapshot.indexOfSection(section) != nil else { return false }
        return snapshot.numberOfItems(inSection: section) == 0
    }

    private func statusItem(in section: Section) -> Item? {
        guard let snapshot = appliedSnapshot, snapshot.indexOfSection(section) != nil else { return nil }
        return snapshot.itemIdentifiers(inSection: section).first
    }

    private func layoutSection(_ section: Section, environment: any NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection {
        func list(header: Bool, separators: Bool = true) -> NSCollectionLayoutSection {
            var config = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
            config.backgroundColor = .clear
            config.headerMode = header ? .supplementary : .none
            config.showsSeparators = separators
            config.separatorConfiguration.color = Palette.paperHairline
            return NSCollectionLayoutSection.list(using: config, layoutEnvironment: environment)
        }
        // Not the inset list's 35 pt: the tabs and a full row of tiles must show at the first height.
        switch section {
        case .header:
            let s = list(header: false, separators: false)
            s.contentInsets.top = 0
            s.contentInsets.bottom = 0
            return s
        case .group, .settings:
            // A row of tiles, each its own card (`ChatInfoActionsRow`).
            let s = list(header: false, separators: section == .group)
            s.contentInsets.top = Spacing.m
            s.contentInsets.bottom = section == .settings ? Spacing.m : 0
            return s
        case .tabs:
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(ChatGalleryTabsBar.height))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
            return NSCollectionLayoutSection(group: group)
        case .status, .coverRow:
            guard let item = statusItem(in: section) else {
                let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(1))
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
                let s = NSCollectionLayoutSection(group: group)
                s.contentInsets = .zero
                return s
            }
            let insets: NSDirectionalEdgeInsets = section == .status
                ? NSDirectionalEdgeInsets(top: Spacing.xl * 2, leading: Spacing.l, bottom: Spacing.xl * 2, trailing: Spacing.l)
                : NSDirectionalEdgeInsets(top: Spacing.s, leading: Spacing.l, bottom: Spacing.m, trailing: Spacing.l)
            let itemWidth = environment.container.effectiveContentSize.width - insets.leading - insets.trailing
            let traits = traitCollection
            let height = galleryHeights.statusHeight(for: item, width: itemWidth, traits: traits) {
                statusSizingConfiguration(for: item, traits: traits)
            }
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
            let s = NSCollectionLayoutSection(group: group)
            s.contentInsets = insets
            return s
        case .pinned(let tab), .month(let tab, _):
            if isEmptySection(section) {
                let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(1))
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
                let s = NSCollectionLayoutSection(group: group)
                s.contentInsets = .zero
                return s
            }
            guard tab == .media else { return list(header: true) }
            let width = environment.container.effectiveContentSize.width
            let columns = ChatGalleryRules.columns(forWidth: width)
            let side = ChatGalleryRules.tileSide(forWidth: width, columns: columns)
            let gap = CGFloat(FixedChoices.messagesGalleryTileGap)
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(widthDimension: .absolute(side), heightDimension: .absolute(side)))
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(side)), repeatingSubitem: item, count: columns
            )
            group.interItemSpacing = .flexible(gap)
            let s = NSCollectionLayoutSection(group: group)
            s.interGroupSpacing = gap
            s.contentInsets.bottom = Spacing.s
            let headerHeight = galleryHeights.headerHeight(for: section, width: width, traits: traitCollection)
            let header = NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(headerHeight)),
                elementKind: UICollectionView.elementKindSectionHeader, alignment: .top
            )
            s.boundarySupplementaryItems = [header]
            return s
        }
    }

    static func headerContent(title: String?, mediaLeading: Bool) -> UIListContentConfiguration {
        var content = UIListContentConfiguration.header()
        content.directionalLayoutMargins.top = Spacing.s
        content.directionalLayoutMargins.bottom = Spacing.xs
        content.text = title
        content.textProperties.color = Palette.inkSecondary
        if mediaLeading { content.directionalLayoutMargins.leading = Spacing.l + 4 }
        return content
    }

    private func cachedHeaderContent(title: String?, mediaLeading: Bool) -> UIListContentConfiguration {
        let key = HeaderContentKey(
            title: title,
            mediaLeading: mediaLeading,
            category: traitCollection.preferredContentSizeCategory
        )
        if let cached = headerContentCache[key] { return cached }
        let content = Self.headerContent(title: title, mediaLeading: mediaLeading)
        if headerContentCache.count >= FixedChoices.messagesGalleryHeightCacheLimit {
            headerContentCache.removeAll(keepingCapacity: true)
        }
        headerContentCache[key] = content
        #if DEBUG
        headerContentBuildsForTest += 1
        #endif
        return content
    }

    @ViewBuilder
    private func statusContentView(for item: Item) -> some View {
        switch item {
        case .cover(let fills):
            ChatGalleryCoverView(fills: fills) { [weak self] in self?.showAll() }
        case .empty(let tab):
            PaperEmptyState(message: MessagesWording.galleryEmpty(tab), systemImage: Self.emptySymbol(tab))
                .accessibilityIdentifier("chat.gallery.empty")
        default:
            ProgressView().frame(maxWidth: .infinity).accessibilityIdentifier("chat.gallery.loading")
        }
    }

    private func statusSizingConfiguration(for item: Item, traits: UITraitCollection) -> any UIContentConfiguration {
        let dynamicTypeSize = SwiftUI.DynamicTypeSize(traits.preferredContentSizeCategory)
        let horizontalSizeClass: UserInterfaceSizeClass? = switch traits.horizontalSizeClass {
        case .compact: .compact
        case .regular: .regular
        default: nil
        }
        let verticalSizeClass: UserInterfaceSizeClass? = switch traits.verticalSizeClass {
        case .compact: .compact
        case .regular: .regular
        default: nil
        }
        let legibilityWeight: SwiftUI.LegibilityWeight? = switch traits.legibilityWeight {
        case .bold: .bold
        case .regular: .regular
        default: nil
        }
        let layoutDirection: SwiftUI.LayoutDirection? = switch traits.layoutDirection {
        case .rightToLeft: .rightToLeft
        case .leftToRight: .leftToRight
        default: nil
        }
        return UIHostingConfiguration {
            statusContentView(for: item)
                .transformEnvironment(\.dynamicTypeSize) { if let dynamicTypeSize { $0 = dynamicTypeSize } }
                .transformEnvironment(\.horizontalSizeClass) { if let horizontalSizeClass { $0 = horizontalSizeClass } }
                .transformEnvironment(\.verticalSizeClass) { if let verticalSizeClass { $0 = verticalSizeClass } }
                .transformEnvironment(\.legibilityWeight) { if let legibilityWeight { $0 = legibilityWeight } }
                .transformEnvironment(\.layoutDirection) { if let layoutDirection { $0 = layoutDirection } }
        }
        .margins(.all, 0)
    }

    @ViewBuilder
    private static func rowContentView(for item: Item, state: ChatInfoState) -> some View {
        switch item {
        case .header: ChatInfoHeaderRow(state: state)
        case .name: ChatInfoNameRow(state: state)
        case .members: ChatInfoMembersRow(state: state)
        case .actions: ChatInfoActionsRow(state: state)
        default: EmptyView()
        }
    }

    private func rowSizingConfiguration(for item: Item, traits: UITraitCollection) -> any UIContentConfiguration {
        let state = self.state
        let dynamicTypeSize = SwiftUI.DynamicTypeSize(traits.preferredContentSizeCategory)
        let horizontalSizeClass: UserInterfaceSizeClass? = switch traits.horizontalSizeClass {
        case .compact: .compact
        case .regular: .regular
        default: nil
        }
        let verticalSizeClass: UserInterfaceSizeClass? = switch traits.verticalSizeClass {
        case .compact: .compact
        case .regular: .regular
        default: nil
        }
        let legibilityWeight: SwiftUI.LegibilityWeight? = switch traits.legibilityWeight {
        case .bold: .bold
        case .regular: .regular
        default: nil
        }
        let layoutDirection: SwiftUI.LayoutDirection? = switch traits.layoutDirection {
        case .rightToLeft: .rightToLeft
        case .leftToRight: .leftToRight
        default: nil
        }
        return Self.rowMargins(UIHostingConfiguration {
            Self.rowContentView(for: item, state: state)
                .transformEnvironment(\.dynamicTypeSize) { if let dynamicTypeSize { $0 = dynamicTypeSize } }
                .transformEnvironment(\.horizontalSizeClass) { if let horizontalSizeClass { $0 = horizontalSizeClass } }
                .transformEnvironment(\.verticalSizeClass) { if let verticalSizeClass { $0 = verticalSizeClass } }
                .transformEnvironment(\.legibilityWeight) { if let legibilityWeight { $0 = legibilityWeight } }
                .transformEnvironment(\.layoutDirection) { if let layoutDirection { $0 = layoutDirection } }
        }, item)
    }

    /// Words in a card sit 16 pt inside it; the header's and the tiles' edges are the cards' own edges.
    private static func rowMargins<Content: View>(
        _ configuration: UIHostingConfiguration<Content, EmptyView>, _ item: Item
    ) -> UIHostingConfiguration<Content, EmptyView> {
        switch item {
        case .actions: configuration.margins(.all, 0)
        // The header draws its own air (`ChatInfoHeaderRow`).
        case .header: configuration.margins(.all, 0)
        default: configuration.margins(.horizontal, Spacing.l)
        }
    }

    private func rowHorizontalInsets() -> (leading: CGFloat, trailing: CGFloat) {
        let isRTL = traitCollection.layoutDirection == .rightToLeft
        let insetLeading = isRTL ? collectionView.adjustedContentInset.right : collectionView.adjustedContentInset.left
        let insetTrailing = isRTL ? collectionView.adjustedContentInset.left : collectionView.adjustedContentInset.right
        let viewLeading = max(0, view.directionalLayoutMargins.leading - insetLeading)
        let viewTrailing = max(0, view.directionalLayoutMargins.trailing - insetTrailing)
        let listLeading = max(0, collectionView.directionalLayoutMargins.leading - insetLeading)
        let listTrailing = max(0, collectionView.directionalLayoutMargins.trailing - insetTrailing)
        return (max(viewLeading, listLeading, Spacing.l), max(viewTrailing, listTrailing, Spacing.l))
    }

    private func rowItems(in sectionIndex: Int, count: Int) -> [Item] {
        guard count > 0 else { return [] }
        var items: [Item] = []
        items.reserveCapacity(count)
        for item in 0..<count {
            if let identifier = dataSource.itemIdentifier(for: IndexPath(item: item, section: sectionIndex)) {
                items.append(identifier)
            }
        }
        return items
    }

    static func headerText(for summary: ChatSummary?) -> ChatGalleryHeightCache.HeaderText? {
        guard let summary else { return nil }
        let subtitle: String? = summary.isGroup ? MessagesWording.memberCount(summary.memberCount) : summary.people.first?.handleLine
        return ChatGalleryHeightCache.HeaderText(title: summary.title, subtitle: subtitle)
    }

    private func headerTextNow() -> ChatGalleryHeightCache.HeaderText? {
        Self.headerText(for: state.summary)
    }

    private func rowHeights(
        in sectionIndex: Int,
        count: Int,
        width: CGFloat,
        insets: NSDirectionalEdgeInsets,
        headerText: ChatGalleryHeightCache.HeaderText? = nil
    ) -> [CGFloat] {
        let items = rowItems(in: sectionIndex, count: count)
        let itemWidth = max(0, width - insets.leading - insets.trailing)
        let traits = traitCollection
        let compactHeader = state.compactHeader
        return items.map { item in
            galleryHeights.rowHeight(
                for: item,
                compactHeader: compactHeader,
                headerText: item == .header ? headerText : nil,
                width: itemWidth,
                traits: traits,
                minimumHeight: item == .header ? 1 : Metrics.tapTarget
            ) {
                rowSizingConfiguration(for: item, traits: traits)
            }
        }
    }

    private func configureRowBackground(_ cell: UICollectionViewListCell, item: Item) {
        if item == .header || item == .actions || collectionView.collectionViewLayout === gridLayout {
            cell.backgroundConfiguration = .clear()
        } else {
            var background = UIBackgroundConfiguration.listCell()
            background.backgroundColor = Palette.paperCard
            cell.backgroundConfiguration = background
        }
    }

    private func updateVisibleRowBackgrounds() {
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let cell = collectionView.cellForItem(at: indexPath) as? UICollectionViewListCell,
                  let item = dataSource.itemIdentifier(for: indexPath) else { continue }
            switch item {
            case .header, .name, .members, .actions:
                configureRowBackground(cell, item: item)
            default:
                break
            }
        }
    }

    // MARK: Cells

    private func makeDataSource() {
        let row = UICollectionView.CellRegistration<UICollectionViewListCell, Item> { [weak self] cell, _, item in
            guard let self else { return }
            let state = self.state
            self.configureRowBackground(cell, item: item)
            cell.contentConfiguration = Self.rowMargins(UIHostingConfiguration {
                Self.rowContentView(for: item, state: state)
            }, item)
        }
        let spacer = UICollectionView.CellRegistration<UICollectionViewCell, Item> { cell, _, _ in
            cell.isAccessibilityElement = false
        }
        let status = UICollectionView.CellRegistration<UICollectionViewCell, Item> { [weak self] cell, _, item in
            guard let self else { return }
            cell.contentConfiguration = UIHostingConfiguration {
                self.statusContentView(for: item)
            }
            .margins(.all, 0)
        }
        let tile = UICollectionView.CellRegistration<ChatGalleryTileCell, ChatGalleryItem> { [weak self] cell, _, item in
            self?.configureTile(cell, item)
        }
        let line = UICollectionView.CellRegistration<UICollectionViewListCell, ChatGalleryItem> { [weak self] cell, _, item in
            self?.configureLine(cell, item)
        }
        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(elementKind: UICollectionView.elementKindSectionHeader) {
            [weak self] cell, _, indexPath in
            guard let self, let section = self.dataSource.sectionIdentifier(for: indexPath.section) else { return }
            cell.contentConfiguration = self.cachedHeaderContent(title: self.galleryHeights.title(for: section), mediaLeading: self.selectedTab == .media)
            cell.backgroundConfiguration = .clear()
            cell.accessibilityTraits = .header
        }
        dataSource = UICollectionViewDiffableDataSource<Section, Item>(collectionView: collectionView) { [weak self] collectionView, indexPath, item in
            @MainActor func dequeueCell() -> UICollectionViewCell {
                switch item {
                case .header, .name, .members, .actions:
                    return collectionView.dequeueConfiguredReusableCell(using: row, for: indexPath, item: item)
                case .tabs:
                    return collectionView.dequeueConfiguredReusableCell(using: spacer, for: indexPath, item: item)
                case .cover, .empty, .loading:
                    return collectionView.dequeueConfiguredReusableCell(using: status, for: indexPath, item: item)
                case .gallery(let intID):
                    guard let controller = self,
                          let id = controller.galleryIDs.string(for: intID),
                          let galleryItem = controller.byID[id] else {
                        return collectionView.dequeueConfiguredReusableCell(using: spacer, for: indexPath, item: item)
                    }
                    if galleryItem.media != nil {
                        return collectionView.dequeueConfiguredReusableCell(using: tile, for: indexPath, item: galleryItem)
                    }
                    return collectionView.dequeueConfiguredReusableCell(using: line, for: indexPath, item: galleryItem)
                }
            }
            guard let self, self.inLanding else { return dequeueCell() }
            if case .cover = item {
                return self.measurePhase(.cover) { dequeueCell() }
            }
            return self.measurePhase(.redraw) { dequeueCell() }
        }
        dataSource.supplementaryViewProvider = { [weak self] collectionView, _, indexPath in
            #if DEBUG
            self?.headerDequeuesForTest += 1
            #endif
            guard let self, self.inLanding else {
                return collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
            }
            return self.measurePhase(.redraw) {
                collectionView.dequeueConfiguredReusableSupplementary(using: header, for: indexPath)
            }
        }
    }

    static func emptySymbol(_ tab: ChatGalleryTab) -> String {
        switch tab {
        case .media: "photo.on.rectangle"
        case .links: "link"
        case .files: "doc"
        }
    }

    private static let monthFormat: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMMy")
        return f
    }()

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f
    }()

    static func title(of section: Section) -> String? {
        switch section {
        case .pinned: return MessagesWording.pinned
        case .month(_, let month):
            var parts = DateComponents()
            (parts.year, parts.month, parts.day) = (month.year, month.month, 1)
            return Calendar.current.date(from: parts).map(monthFormat.string(from:))
        default: return nil
        }
    }

    private func configureLine(_ cell: UICollectionViewListCell, _ item: ChatGalleryItem) {
        var content = UIListContentConfiguration.subtitleCell()
        content.textProperties.font = .preferredFont(forTextStyle: .body)
        content.textProperties.color = Palette.ink
        content.secondaryTextProperties.font = .preferredFont(forTextStyle: .footnote)
        content.secondaryTextProperties.color = Palette.inkSecondary
        content.imageProperties.maximumSize = CGSize(width: 44, height: 44)
        content.imageProperties.reservedLayoutSize = CGSize(width: 44, height: 44)
        content.imageProperties.cornerRadius = Radius.medium
        content.imageToTextPadding = Spacing.m
        let day = Self.dayFormat.string(from: item.date)
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        switch item.content {
        case .link(let link):
            content.text = link.title ?? link.host
            content.textProperties.numberOfLines = 2
            content.secondaryText = "\(link.host) · \(day)"
            content.image = linkPicture(item, link) ?? UIImage(systemName: link.isCard ? "photo" : "safari")
            content.imageProperties.tintColor = Palette.accentOnPaper
            cell.accessibilityIdentifier = "chat.gallery.link"
        case .file(let file):
            content.text = file.name
            content.textProperties.numberOfLines = large ? 2 : 1
            content.textProperties.lineBreakMode = .byTruncatingMiddle
            content.secondaryText = file.state == .unavailable
                ? MessagesWording.noLongerAvailable : "\(MessagesWording.size(file.byteSize)) · \(MessagesWording.fileDetail(name: file.name, mimeType: file.mimeType, bytes: 0)) · \(day)"
            content.image = UIImage(systemName: Self.fileSymbol(file))
            content.imageProperties.tintColor = Palette.accentOnPaper
            cell.accessibilityIdentifier = "chat.gallery.file"
        case .media:
            break
        }
        cell.contentConfiguration = content
        var background = UIBackgroundConfiguration.listCell()
        background.backgroundColor = Palette.paperCard
        cell.backgroundConfiguration = background
        showPinnedOnLine(cell, item: item, pinned: item.isPinned)
    }

    private func lineAccessories(for cell: UICollectionViewListCell, item: ChatGalleryItem, pinned: Bool) -> [UICellAccessory] {
        var accessories: [UICellAccessory] = []
        if item.file?.state == .remote {
            detachFileRing(for: cell)
            accessories.append(.customView(configuration: .init(customView: Self.accessory("arrow.down.circle", color: Palette.accentOnPaper), placement: .trailing())))
        } else if item.file?.state == .loading {
            // Where the download's arrow was.
            let ring = existingFileRing(in: cell) ?? ChatProgressRing(frame: CGRect(x: 0, y: 0, width: Self.fileRingSide, height: Self.fileRingSide))
            trackFileRing(ring, for: item.id, in: cell)
            ring.set(fractions[item.id] ?? nil)
            accessories.append(.customView(configuration: .init(
                customView: ring, placement: .trailing(), reservedLayoutWidth: .custom(Self.fileRingSide), maintainsFixedSize: true
            )))
        } else {
            detachFileRing(for: cell)
        }
        if pinned {
            accessories.append(.customView(configuration: .init(customView: Self.accessory("pin.fill", color: Palette.inkSecondary), placement: .trailing())))
        }
        return accessories
    }

    private func showPinnedOnLine(_ cell: UICollectionViewListCell, item: ChatGalleryItem, pinned: Bool) {
        cell.accessories = lineAccessories(for: cell, item: item, pinned: pinned)
        cell.accessibilityValue = pinned ? MessagesWording.pinned : nil
    }

    static let fileRingSide: CGFloat = 28
    /// Weak. Each cell owns its ring, so two cells showing the same item during a pin's move never
    /// share one view.
    private var fileRings: [String: NSHashTable<ChatProgressRing>] = [:]
    private let cellFileRings = NSMapTable<UICollectionViewListCell, ChatProgressRing>.weakToWeakObjects()
    private let fileRingItems = NSMapTable<ChatProgressRing, NSString>.weakToStrongObjects()
    private var tracksTransfers = false

    private func existingFileRing(in cell: UICollectionViewListCell) -> ChatProgressRing? {
        guard let ring = cellFileRings.object(forKey: cell) else { return nil }
        guard !cell.accessories.isEmpty else {
            detachFileRing(for: cell)
            return nil
        }
        return ring
    }

    private func trackFileRing(_ ring: ChatProgressRing, for id: String, in cell: UICollectionViewListCell) {
        if let previous = fileRingItems.object(forKey: ring) {
            let previousID = previous as String
            if previousID != id, let old = fileRings[previousID] {
                old.remove(ring)
                if old.allObjects.isEmpty { fileRings.removeValue(forKey: previousID) }
            }
        }
        let rings: NSHashTable<ChatProgressRing>
        if let existing = fileRings[id] {
            rings = existing
        } else {
            rings = .weakObjects()
            fileRings[id] = rings
        }
        rings.add(ring)
        cellFileRings.setObject(ring, forKey: cell)
        fileRingItems.setObject(id as NSString, forKey: ring)
    }

    private func detachFileRing(for cell: UICollectionViewListCell) {
        guard let ring = cellFileRings.object(forKey: cell) else { return }
        cellFileRings.removeObject(forKey: cell)
        if let previous = fileRingItems.object(forKey: ring) {
            let previousID = previous as String
            if let old = fileRings[previousID] {
                old.remove(ring)
                if old.allObjects.isEmpty { fileRings.removeValue(forKey: previousID) }
            }
            fileRingItems.removeObject(forKey: ring)
        }
    }

    private func followTransfers() {
        guard !tracksTransfers else { return }
        tracksTransfers = true
        // On its own turn: inside `update()`'s tracking, every transfer tick would apply the whole list
        // again.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MessagesObservation.track(self) { [weak self] in self?.updateTransfers() }
        }
    }

    /// The transfers last read, by item: cells read these, never the model, so drawing a cell inside
    /// `update()` does not make it follow every tick.
    private var fractions: [String: Double?] = [:]

    nonisolated static func isLoading(_ item: ChatGalleryItem) -> Bool {
        item.media?.state == .loading || item.file?.state == .loading
    }

    /// Reads the transfer of each listed item on its way, so a change to any of them runs this again.
    private func updateTransfers() {
        let loading = loadingIDs.compactMap { byID[$0] }.filter(Self.isLoading)
        let loadingFiles = Set(loading.lazy.filter { $0.file != nil }.map(\.id))
        fileRings = fileRings.filter { id, rings in
            loadingFiles.contains(id) && !rings.allObjects.isEmpty
        }
        guard !loading.isEmpty else {
            tracksTransfers = false
            fractions = [:]
            return
        }
        var fractions: [String: Double?] = [:]
        for item in loading {
            let items = model.transfers(of: item.message)
            fractions[item.id] = item.media.flatMap { items[$0.index] } ?? (items.isEmpty || item.media == nil ? model.transfer(of: item.message) : nil)
        }
        self.fractions = fractions
        for (id, rings) in fileRings {
            guard let fraction = fractions[id] else { continue }
            for ring in rings.allObjects { ring.set(fraction) }
        }
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
                  let id = galleryIDs.string(for: intID),
                  let fraction = fractions[id],
                  let cell = collectionView.cellForItem(at: indexPath) as? ChatGalleryTileCell else { continue }
            cell.setTransfer(fraction)
        }
    }

    private static func accessory(_ symbol: String, color: UIColor) -> UIView {
        let view = UIImageView(image: UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(textStyle: .footnote)))
        view.tintColor = color
        view.adjustsImageSizeForAccessibilityContentSizeCategory = false
        return view
    }

    static func fileSymbol(_ file: ChatFile) -> String {
        let ext = (file.name as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "zip": return "doc.zipper"
        case "txt", "md", "rtf": return "doc.text"
        case "numbers", "xls", "xlsx", "csv": return "tablecells"
        case "key", "ppt", "pptx": return "rectangle.on.rectangle"
        case "mp3", "m4a": return "waveform"
        default: return "doc"
        }
    }

    private nonisolated static func linkCacheKey(_ item: ChatGalleryItem, _ link: ChatGalleryLink) -> String {
        item.id + "|" + (link.imageFile?.lastPathComponent ?? "thumb")
    }

    private func needsLinkPicture(_ item: ChatGalleryItem) -> Bool {
        guard !closed, !isGone(item.id), let link = item.link, link.imageFile != nil || link.thumb != nil, linkTickets[item.id] == nil else { return false }
        guard linkPictures.object(forKey: Self.linkCacheKey(item, link) as NSString) == nil else { return false }
        return !(host?.galleryIsCovered(liveQuery(item)) ?? false)
    }

    /// Decoded off the main thread; nil until then, and the row draws again.
    private func linkPicture(_ item: ChatGalleryItem, _ link: ChatGalleryLink) -> UIImage? {
        guard !closed, !isGone(item.id), !(host?.galleryIsCovered(liveQuery(item)) ?? false) else { return nil }
        let cacheKey = Self.linkCacheKey(item, link)
        if let image = linkPictures.object(forKey: cacheKey as NSString) { return image }
        // One live decode per item. A cancelled one no longer counts, so an item that left and came back
        // asks again.
        guard link.imageFile != nil || link.thumb != nil, linkTickets[item.id] == nil else { return nil }
        let file = link.imageFile, thumb = link.thumb, id = item.id
        let ticket = DecodeTicket()
        linkTickets[id] = ticket
        #if DEBUG
        linkDecodesStartedForTest += 1
        changedForTest()
        #endif
        Task { [weak self] in
            #if DEBUG
            defer { self?.linkDecodeEndedForTest() }
            if let self, self.holdsLinkDecodesForTest { await withCheckedContinuation { self.heldLinkDecodes.append($0) } }
            #endif
            if let controller = self {
                // Covered or gone before the decode began, or before the list's replacement plan lands.
                guard ticket.isValid, !controller.closed, !controller.isGone(id),
                      let listed = controller.byID[id],
                      !(controller.host?.galleryIsCovered(controller.liveQuery(listed)) ?? false) else {
                    if controller.linkTickets[id] === ticket { controller.linkTickets[id] = nil }
                    return
                }
            } else {
                return
            }
            let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard ticket.isValid else { return nil }
                let decoded: UIImage?
                if let file, let full = ChatPictures.decode(.file(file), maxPixels: 132) {
                    decoded = full
                } else {
                    decoded = thumb.flatMap { ChatPictures.decodeSmall($0, maxPixels: 132) }
                }
                guard ticket.isValid else { return nil }
                return decoded
            }.value
            guard let self else { return }
            if self.linkTickets[id] === ticket { self.linkTickets[id] = nil }
            guard ticket.isValid, !self.closed, !self.isGone(id), let image, let listed = self.byID[id],
                  !(self.host?.galleryIsCovered(self.liveQuery(listed)) ?? false) else { return }
            self.linkPictures.setObject(image, forKey: cacheKey as NSString, cost: Int(image.size.width * image.size.height * 9 * 4))
            if let intID = self.galleryIDs.existingID(for: id) {
                self.redraw([.gallery(intID)])
            }
        }
        return nil
    }

    private var linkTickets: [String: DecodeTicket] = [:]

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        placeTabs()
        placeBarTitle()
        // Back above the tabs by hand: the room below a short tab goes at the next change.
        if keepsPinned, scrollView.isDragging, let offset = galleryOffset, offset < 0 { keepsPinned = false }
        // Also past a run of covered pages, where no new cell comes on screen to ask.
        guard scrollView.isDragging || scrollView.isDecelerating else { return }
        if applyingSectionSteps {
            if tabs[selectedTab]?.next != nil { needsPageEndCheck = true }
            return
        }
        let ahead = scrollView.bounds.height * FixedChoices.messagesGalleryPageAhead
        if ahead > 0, scrollView.contentSize.height > 0,
           scrollView.contentSize.height - (scrollView.contentOffset.y + scrollView.bounds.height) < ahead {
            loadMore(selectedTab)
        }
    }

    /// The sheet's bar names the chat only once its name has scrolled under the bar.
    private func placeBarTitle() {
        // The header's cell as laid out: asking the layout runs the grid's prepare in the middle of an
        // update, and a rename's re-measure goes missing. Not on screen: the header is far under the bar.
        guard dataSource?.sectionIdentifier(for: 0) == .header else { return }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let headerBottom = collectionView.indexPathsForVisibleItems.contains(IndexPath(item: 0, section: 0))
            ? collectionView.cellForItem(at: IndexPath(item: 0, section: 0))?.frame.maxY
            : nil
        // Once the whole header is under the bar: never two names on screen.
        let shows = headerBottom.map { $0 < top } ?? (top > 0)
        guard state.barShowsName != shows else { return }
        var fade = Animation.linear(duration: Motion.crossfadeDuration)
        #if DEBUG
        // The window layer's speed (`-PlainAnimationSpeed`) does not slow a SwiftUI animation.
        if SpringDriver.debugTimeScale != 1 { fade = fade.speed(SpringDriver.debugTimeScale) }
        #endif
        withAnimation(fade) { state.barShowsName = shows }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollInterval == nil { scrollInterval = Signposts.signposter.beginInterval(Signposts.messagesGalleryScroll) }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { endScroll() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { endScroll() }

    private func endScroll() {
        guard let scrollInterval else { return }
        Signposts.signposter.endInterval(Signposts.messagesGalleryScroll, scrollInterval)
        self.scrollInterval = nil
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if inLanding {
            measurePhase(.redraw) { handleWillDisplay(collectionView, cell: cell, forItemAt: indexPath) }
        } else {
            handleWillDisplay(collectionView, cell: cell, forItemAt: indexPath)
        }
    }

    private func handleWillDisplay(_ collectionView: UICollectionView, cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        // UIKit keeps a cell that left and shows it again without configuring it: its picture, cancelled
        // when it left, starts again, and one covered meanwhile clears its image.
        if let cell = cell as? ChatGalleryTileCell,
           case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
           let id = galleryIDs.string(for: intID),
           let item = byID[id] {
            let disallowed = item.media.map { !(pictures.mayStart?($0.id) ?? true) } ?? false
            if disallowed, let media = item.media {
                pictures.invalidateTickets(for: media.id)
                viewerPictures.invalidateTickets(for: media.id)
            }
            if cell.cancelled || disallowed {
                configureTile(cell, item)
            }
        }
        // The same for a link row.
        if let cell = cell as? UICollectionViewListCell, let item = dataSource.itemIdentifier(for: indexPath) {
            switch item {
            case .header, .name, .members, .actions:
                configureRowBackground(cell, item: item)
            case .gallery(let intID):
                if let id = galleryIDs.string(for: intID), let galleryItem = byID[id] {
                    if needsLinkPicture(galleryItem) || (galleryItem.link != nil && isGone(id)) {
                        configureLine(cell, galleryItem)
                    }
                }
            default:
                break
            }
        }
        if !redrawOnShow.isEmpty,
           case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
           redrawOnShow.remove(intID) != nil,
           let id = galleryIDs.string(for: intID),
           let item = byID[id] {
            switch cell {
            case let cell as ChatGalleryTileCell: configureTile(cell, item)
            case let cell as UICollectionViewListCell: configureLine(cell, item)
            default: break
            }
        }
        // Two screens ahead, and only for gallery items: covered tabs page through `readOnIfNothingShows`.
        // Deferred while section steps apply, whose snapshots are too short.
        if case .gallery? = dataSource.itemIdentifier(for: indexPath) {
            if applyingSectionSteps {
                if tabs[selectedTab]?.next != nil { needsPageEndCheck = true }
            } else {
                let ahead = collectionView.bounds.height * FixedChoices.messagesGalleryPageAhead
                if ahead > 0, collectionView.contentSize.height > 0,
                   collectionView.contentSize.height - cell.frame.maxY < ahead {
                    loadMore(selectedTab)
                }
            }
        }
        // A photo not here starts by itself when its tile shows; a video or a file waits for its tap. The
        // live revision and visit are checked first: an unsend or a cover may precede the list's
        // replacement plan.
        if case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
           let id = galleryIDs.string(for: intID),
           let item = byID[id] {
            autoLoadIfNeeded(item)
        }
    }

    private func autoLoadIfNeeded(_ item: ChatGalleryItem) {
        guard !closed, !isGone(item.id),
              let media = item.media, media.kind == .photo, media.state == .remote,
              !(host?.galleryIsCovered(liveQuery(item)) ?? false),
              requested.insert(item.id).inserted else { return }
        Signposts.signposter.emitEvent(Signposts.messagesLoadMedia, "gallery-auto")
        model.loadGalleryItem(item, in: conversation)
    }

    private func configureTile(_ cell: ChatGalleryTileCell, _ item: ChatGalleryItem) {
        guard let media = item.media else { return }
        cell.show(
            item, media: media, pictures: pictures, hidden: hiddenTile == item.id,
            transfer: media.state == .loading ? fractions[item.id] ?? nil : nil
        )
    }

    private var requested = Set<String>()
    /// A tapped photo or video on its way: the viewer opens when it is here, if it still shows.
    private var openWhenHere: String?

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        (cell as? ChatGalleryTileCell)?.cancel(pictures)
    }

    // MARK: Prefetching

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard !closed else { return }
        for indexPath in indexPaths {
            guard case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
                  let id = galleryIDs.string(for: intID),
                  !isGone(id),
                  let media = byID[id]?.media, media.file != nil else { continue }
            pictures.load(media) { _ in }
        }
    }

    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            guard case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
                  let id = galleryIDs.string(for: intID),
                  let media = byID[id]?.media else { continue }
            pictures.cancel(media)
        }
    }

    // MARK: Taps

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        if case .gallery? = dataSource.itemIdentifier(for: indexPath) { return true }
        return false
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        guard case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
              let id = galleryIDs.string(for: intID) else { return }
        tapped(id)
    }

    private func tapped(_ id: String) {
        // At the tap, before `gate(id)` may await a store read, so the shell takes its side-pane ticket at
        // the touch.
        let opener = !closed && !isGone(id) && byID[id]?.link != nil ? host?.galleryTakeOpener() : nil
        gate(id) { controller, item in
            guard let indexPath = controller.indexPath(forGalleryID: id) else { return }
            controller.open(item, at: indexPath, opener: opener)
        }
    }

    private func open(_ item: ChatGalleryItem, at indexPath: IndexPath, opener: MessagesLateOpener? = nil) {
        guard !closed, !isGone(item.id) else { return }
        switch item.content {
        case .media(let media):
            switch media.state {
            case .ready where media.file != nil:
                // The viewer pages through the list as it stands: while that is behind the model, it opens once
                // the read lands.
                if reading { openWhenHere = item.id } else { openViewer(at: item) }
            case .remote, .ready:
                Signposts.signposter.emitEvent(Signposts.messagesLoadMedia, "gallery")
                openWhenHere = item.id
                model.loadGalleryItem(item, in: conversation)
            case .loading:
                openWhenHere = item.id
                // It may wait for its next try.
                model.loadGalleryItem(item, in: conversation)
            case .awaited, .unavailable:
                Haptic.nothingThere.play(in: view)
            }
        case .link(let link):
            guard let opener else { return }
            Signposts.signposter.emitEvent(Signposts.messagesGalleryOpenItem, "\(link.isCard ? "post" : "link")")
            handingOff = true
            let model = model, conversation = conversation, id = item.id
            host?.galleryOpen(link, item: liveQuery(item), opener: opener, stillThere: { await Self.itemNow(id, in: conversation, model: model) != nil })
        case .file(let file):
            switch file.state {
            case .ready:
                openFile(file, of: item)
            case .remote:
                Signposts.signposter.emitEvent(Signposts.messagesLoadMedia, "gallery-file")
                openWhenHere = item.id
                model.loadGalleryItem(item, in: conversation)
            case .loading:
                openWhenHere = item.id
            case .awaited, .unavailable:
                Haptic.nothingThere.play(in: view)
            }
        }
    }

    /// In the viewer when it is a photo or video Plain can show, else in Quick Look.
    /// - Parameter loaded: opened by its load's end, not by a tap: only while its row still shows.
    private func openFile(_ file: ChatFile, of item: ChatGalleryItem, loaded: Bool = false) {
        guard let url = file.file, lease.canOpen else { return }
        guard ChatAttachmentPicking.mediaKind(of: url) != nil else { return quickLook(url, of: item) }
        let tab = selectedTab
        Task { [weak self] in
            let media = await file.shown(in: item.message)
            guard let self, !self.closed, self.selectedTab == tab else { return }
            // Through the gate again, as the file was read off the main thread.
            self.gate(item.id) { controller, now in
                guard now.file?.file == url, controller.lease.canOpen, !loaded || controller.isLooking(at: now.id) else { return }
                guard let media else { return controller.quickLook(url, of: now) }
                Signposts.signposter.emitEvent(Signposts.messagesGalleryOpenItem, "file-viewer")
                controller.shownFile = (media.id, now.id)
                let summary = controller.model.summary(controller.conversation)
                let shown = MediaViewerItem(
                    media: media, message: now.message, sender: now.isOwn ? MessagesWording.youName : now.sender.name, date: now.date,
                    isHidden: now.isHidden || Self.isMarked(now, marks: summary?.hiddenMessageIDs) || summary?.hidesMedia == true
                )
                let viewer = MediaViewerController(items: [shown], index: 0, source: controller, pictures: controller.viewerPictures)
                viewer.gate = { [weak controller] _ in await controller?.gated(now.id) != nil }
                controller.lease.open(viewer, holding: .item(now.id), from: tab, animated: false)
            }
        }
    }

    private func isLooking(at id: String) -> Bool {
        guard UIApplication.shared.applicationState != .background, let place = indexPath(forGalleryID: id) else { return false }
        return collectionView.indexPathsForVisibleItems.contains(place)
    }

    private func quickLook(_ url: URL, of item: ChatGalleryItem) {
        Signposts.signposter.emitEvent(Signposts.messagesGalleryOpenItem, "file")
        quickLookFile = url
        #if DEBUG
        let preview: UIViewController
        if let make = quickLookForTest {
            preview = make(url)
        } else {
            let sheet = QLPreviewController()
            sheet.dataSource = self
            preview = sheet
        }
        #else
        let preview = QLPreviewController()
        preview.dataSource = self
        #endif
        lease.open(preview, holding: .item(item.id), from: selectedTab, animated: true)
    }

    /// The viewer over Info, paging through the gallery's photos and videos in its order and reading
    /// pages as it nears the end.
    private func openViewer(at item: ChatGalleryItem) {
        #if DEBUG
        let openStartCPU = Self.threadCPU()
        #endif
        let items = viewerOrder()
        guard let mediaID = item.media?.id, let start = viewerIndex[mediaID], items.indices.contains(start) else {
            // Ready in the model and not yet in the list: the viewer opens when the list has it.
            openWhenHere = item.id
            return
        }
        guard lease.canOpen else {
            #if DEBUG
            if pendingDeferredOpenForTest?.itemID == item.id {
                pendingDeferredOpenForTest = nil
            }
            #endif
            return
        }
        #if DEBUG
        let deferredTrace: DeferredOpenTraceForTest?
        if let pending = pendingDeferredOpenForTest, pending.itemID == item.id {
            pendingDeferredOpenForTest = nil
            deferredTrace = pending
        } else {
            deferredTrace = nil
        }
        #endif
        Signposts.signposter.emitEvent(Signposts.messagesGalleryOpenItem, "viewer")
        viewerPictures.cancelAll()
        #if DEBUG
        let initStartCPU = Self.threadCPU()
        #endif
        let viewer = MediaViewerController(items: items, index: start, source: self, pictures: viewerPictures, mediaIDs: viewerMediaIDs)
        #if DEBUG
        let initCPU = Self.threadCPU() - initStartCPU
        #endif
        viewer.gate = { [weak self] shown in
            guard let self, let id = self.byMedia[shown.media.id] else { return false }
            return await self.gated(id) != nil
        }
        let delivered = ViewerDelivered(viewerMediaIDs)
        viewer.loadMore = { [weak self] in
            // Until a page brings a photo or video the viewer has not had, or the tab ends: only then is the
            // viewer's list whole.
            for _ in 0..<FixedChoices.messagesGalleryViewerPageTries {
                guard let self else { return nil }
                // What is listed and not given yet first (a download that landed since).
                let listed = Self.after(delivered, in: self.viewerOrder())
                if !listed.isEmpty {
                    delivered.ids.formUnion(listed.map(\.media.id))
                    return listed
                }
                guard let task = self.loadMore(.media) else {
                    // The tab's end, or a read again under way. One still downloading may join later.
                    let coming = self.byID.values.contains { $0.media?.state == .loading || $0.media?.state == .remote }
                    return self.tabs[.media]?.next == nil && self.tabs[.media]?.loading != true && !self.planning && !coming ? nil : []
                }
                let beforeApply = self.listApplies
                guard await task.value else { continue }
                #if DEBUG
                await self.beforeViewerWaitsForApplyForTest?()
                #endif
                // The page's items join the viewer once the list has applied them.
                await self.nextListApply(after: beforeApply)
                let fresh = Self.after(delivered, in: self.viewerOrder())
                if !fresh.isEmpty {
                    delivered.ids.formUnion(fresh.map(\.media.id))
                    return fresh
                }
            }
            return []
        }
        #if DEBUG
        if let deferredTrace {
            deferredTrace.openedViewer = true
            deferredTrace.inOpenTurn = true
            let preLeaseTotalCPU = Self.threadCPU() - openStartCPU
            let preLeaseCPU = preLeaseTotalCPU > initCPU ? preLeaseTotalCPU - initCPU : .zero
            deferredTrace.phases["preLease", default: .zero] += preLeaseCPU
            deferredTrace.phases["init", default: .zero] += initCPU
            deferredTrace.ownCPU += preLeaseCPU + initCPU
            deferredTrace.ownInTurnCPU += preLeaseCPU + initCPU
            let recordIndex = deferredOpenPhasesForTest.count
            deferredTrace.recordIndex = recordIndex
            deferredOpenPhasesForTest.append(deferredTrace.phases)
            deferredOpenPresentsForTest.append(.zero)
            viewer.onOpenPhaseCPUForTest = { [weak self, deferredTrace] phase, phaseCPU in
                deferredTrace.phases[phase, default: .zero] += phaseCPU
                deferredTrace.ownCPU += phaseCPU
                if let self, let index = deferredTrace.recordIndex, self.deferredOpenPhasesForTest.indices.contains(index) {
                    self.deferredOpenPhasesForTest[index] = deferredTrace.phases
                }
                if deferredTrace.inOpenTurn || deferredTrace.inScheduleTurn {
                    deferredTrace.ownInTurnCPU += phaseCPU
                } else if let self {
                    self.recordDeferredOpenCPUForTest(own: deferredTrace.ownCPU, present: nil, turn: nil)
                    self.changedForTest()
                }
            }
        }
        viewerOpensIssuedForTest += 1
        lastViewerItemCountForTest = viewer.collectionViewItemCount
        onViewerPresentForTest?(UIView.inheritedAnimationDuration > 0)
        changedForTest()
        #endif
        lease.open(viewer, holding: .viewer, from: selectedTab, animated: false)
        #if DEBUG
        if let deferredTrace {
            let openTurnCPU = Self.threadCPU() - openStartCPU
            deferredTrace.inOpenTurn = false
            if !deferredTrace.inScheduleTurn {
                let present = openTurnCPU > deferredTrace.ownInTurnCPU ? openTurnCPU - deferredTrace.ownInTurnCPU : .zero
                let turnCPU = deferredTrace.ownInTurnCPU + present
                if let index = deferredTrace.recordIndex, deferredOpenPresentsForTest.indices.contains(index) {
                    deferredOpenPresentsForTest[index] = present
                }
                recordDeferredOpenCPUForTest(own: deferredTrace.ownCPU, present: present, turn: turnCPU)
                changedForTest()
            }
        }
        #endif
    }

    /// The items after the last one the viewer was given. It only grows at its end: one that became
    /// ready earlier in the order stays out.
    static func after(_ delivered: ViewerDelivered, in order: [MediaViewerItem]) -> [MediaViewerItem] {
        guard let last = order.lastIndex(where: { delivered.ids.contains($0.media.id) }) else {
            return order.filter { !delivered.ids.contains($0.media.id) }
        }
        return order[(last + 1)...].filter { !delivered.ids.contains($0.media.id) }
    }

    /// Only what the list has applied, never a page still being planned: what the viewer holds is
    /// always something whose leaving the list reports.
    private func viewerOrder() -> [MediaViewerItem] {
        selectedTab == .media ? viewerItems : []
    }

    /// A hidden item, and every one in a Hide Media chat, never goes to picture in picture, which would
    /// outlive the visit. Hidden by the chat's marks now, or by the page's own flag.
    nonisolated static func viewerItem(_ item: ChatGalleryItem, hidesMedia: Bool, marks: Set<UUID>? = nil) -> MediaViewerItem? {
        guard let media = item.media, media.state == .ready, media.file != nil else { return nil }
        return MediaViewerItem(
            media: media, message: item.message, sender: item.isOwn ? MessagesWording.youName : item.sender.name, date: item.date,
            isHidden: item.isHidden || isMarked(item, marks: marks) || hidesMedia
        )
    }

    private let viewerPictures = ChatMediaPictures()

    private func showAll() {
        Signposts.signposter.emitEvent(Signposts.messagesGalleryShowAll)
        // Every tab's: Show All covers what is loaded.
        let summary = model.summary(conversation)
        let marks = summary?.hiddenMessageIDs
        let hidesMedia = summary?.hidesMedia ?? false
        var loaded = Set<UUID>()
        for data in tabs.values {
            for item in data.pinned + data.items {
                var query = ChatGalleryRules.query(item)
                query.isMarked = Self.isMarked(item, marks: marks)
                if host?.galleryIsCovered(query) ?? (query.isMarked || (hidesMedia && query.carriesMedia)) { loaded.insert(item.message) }
            }
        }
        // First: Show All grants only what the visit holds as hidden.
        noteItems()
        showAllCoverBefore = host != nil && !loaded.isEmpty ? coverNow() : nil
        host?.galleryShowAll(loaded)
        // The host may grant synchronously while its visit observation comes on a later turn: the
        // crossfade applies now, not in a later landing.
        if let before = showAllCoverBefore, coverNow() != before {
            update()
        }
    }

    // MARK: The menu

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard indexPaths.count == 1, let indexPath = indexPaths.first,
              case .gallery(let intID)? = dataSource.itemIdentifier(for: indexPath),
              let id = galleryIDs.string(for: intID),
              !isGone(id),
              let item = byID[id] else { return nil }
        // A field under Info that still holds the keyboard would raise it over the menu.
        view.window?.endEditing(true)
        menuItem = id
        return UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil) { [weak self] _ in
            self?.menu(for: item)
        }
    }

    /// A tile lifts in its own frame and corner, on a clear ground. Rows keep the system's.
    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        tilePreview(at: indexPath)
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        tilePreview(at: indexPath)
    }

    private func tilePreview(at indexPath: IndexPath) -> UITargetedPreview? {
        guard let cell = collectionView.cellForItem(at: indexPath) as? ChatGalleryTileCell, cell.window != nil else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.visiblePath = UIBezierPath(roundedRect: cell.bounds, cornerRadius: Radius.medium)
        return UITargetedPreview(view: cell, parameters: parameters)
    }

    func collectionView(
        _ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        menuItem = nil
        guard let animator else { return }
        menuClosing = true
        animator.addCompletion { [weak self] in
            guard let self else { return }
            self.menuClosing = false
            let next = self.afterMenuCloses
            self.afterMenuCloses = nil
            next?()
        }
    }

    /// The item whose menu is open: it closes if the item stops showing.
    private var menuItem: String?

    private func menu(for item: ChatGalleryItem) -> UIMenu {
        // Every action reads the item when chosen: one covered or gone since does nothing.
        let id = item.id
        func live(_ run: @escaping @MainActor (ChatInfoViewController, ChatGalleryItem) -> Void) -> UIActionHandler {
            { [weak self] _ in
                self?.gate(id, run)
            }
        }
        var top: [UIMenuElement] = []
        var middle: [UIMenuElement] = []
        var last: [UIMenuElement] = []
        for action in ChatGalleryRules.actions(for: item) {
            switch action {
            case .pin, .unpin:
                let pin = action == .pin
                let element = UIAction(
                    title: pin ? MessagesWording.pin : MessagesWording.unpin, image: UIImage(glyph: pin ? .pin : .unpin),
                    handler: { [weak self] _ in self?.requestPin(id, pinned: pin) }
                )
                element.accessibilityIdentifier = pin ? "chat.gallery.pin" : "chat.gallery.unpin"
                top.append(element)
            case .showInChat:
                let element = UIAction(title: MessagesWording.showInChat, image: UIImage(systemName: "text.bubble"), handler: live { controller, item in
                    Signposts.signposter.emitEvent(Signposts.messagesGalleryShowInChat)
                    controller.handingOff = true
                    controller.host?.galleryShowInChat(controller.liveQuery(item))
                })
                element.accessibilityIdentifier = "chat.gallery.showInChat"
                top.append(element)
            case .save:
                middle.append(UIAction(title: MessagesWording.save, image: UIImage(glyph: .save), handler: live { $0.save($1) }))
            case .copyLink:
                middle.append(UIAction(title: MessagesWording.copyLink, image: UIImage(glyph: .copyLink), handler: live { $0.copyLink($1) }))
            case .share:
                middle.append(UIAction(title: MessagesWording.share, image: UIImage(glyph: .share), handler: live { $0.share($1) }))
            case .undoSend:
                last.append(UIAction(title: MessagesWording.unsend, image: UIImage(glyph: .unsend), attributes: .destructive, handler: live { controller, item in
                    Signposts.signposter.emitEvent(Signposts.messagesUnsend)
                    let revisionBefore = controller.model.galleryRevision(of: controller.conversation)
                    controller.model.unsend(item.message, in: controller.conversation)
                    controller.ingestRemovals(revoke: true)
                    if !controller.goneSinceApplied.contains(item.id) {
                        controller.markGone(items: [item.id], messages: [item.message], mark: .local(revision: revisionBefore))
                    }
                }))
            case .deleteForMe:
                // The whole message goes, so every item of it leaves the tabs.
                let element = UIAction(title: MessagesWording.deleteForMe, image: UIImage(glyph: .delete), attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    // Read before the gate may wait: a switch of account meanwhile deletes nothing.
                    let account = self.model.removalAccount
                    self.gate(id) { controller, item in
                        Signposts.signposter.emitEvent(Signposts.messagesDeleteForMe, "gallery")
                        let conversation = controller.conversation
                        let revisionBefore = controller.model.galleryRevision(of: conversation)
                        // Only once the deletion committed: one that failed leaves the item usable.
                        Task { [weak controller] in
                            guard let controller, await controller.model.deleteForMe(item.message, in: conversation, as: account),
                                  controller.conversation == conversation else { return }
                            controller.ingestRemovals(revoke: true)
                            if !controller.goneSinceApplied.contains(item.id) {
                                controller.markGone(items: [item.id], messages: [item.message], mark: .local(revision: revisionBefore))
                            }
                            controller.host?.galleryDeleted(item.message)
                        }
                    }
                }
                element.accessibilityIdentifier = "chat.gallery.deleteForMe"
                last.append(element)
            }
        }
        return UIMenu(children: [top, middle, last].filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0) })
    }

    private var pinMotion: String?
    private var pinMotionPinned = false
    private var pinMotionTapTurn = 0
    private var pinMotionOptimisticTurn = 0
    /// A local pin's move started at the tap, awaiting confirmation from a read started after it.
    private struct PendingLocalPin {
        var tab: ChatGalleryTab
        var baseData: TabData
        var edits: [LocalPinEdit]
        var latestID: String
        var latestPinned: Bool
        var latestTapTurn: Int
        var latestOptimisticTurn: Int
        var generationAtTap: Int
        var appliedVisually: Bool
        var activeMoveTurn: Int
    }
    private var pendingLocalPin: PendingLocalPin?
    /// The revision a matching read confirmed while the move was still on its way: put on its plan as
    /// it lands, so no second apply is needed.
    private var confirmedPinMoveRevision: (tab: ChatGalleryTab, moveTurn: Int, readRevision: Int, readRemovalCursor: Int)?

    private func clearPendingLocalPin() {
        if let old = pendingLocalPin {
            pendingLocalPin = nil
            Self.releaseLater(old.baseData)
        }
    }

    private func activeLocalPinEdits(for tab: ChatGalleryTab) -> [LocalPinEdit] {
        guard let pending = pendingLocalPin, pending.tab == tab else { return [] }
        return pending.edits
    }

    private func isCoveredNow(_ id: String) -> Bool {
        byID[id].map { host?.galleryIsCovered(liveQuery($0)) ?? false } ?? false
    }

    /// Cancels a pin's move without landing it, and puts back the cell's ink and pinned look.
    private func cancelInFlightPinMove(
        tapTurn: Int,
        restoreID: String,
        optimisticTurn: Int,
        restorePinned: Bool
    ) {
        planTurn += 1
        planning = false
        pinMoveTurn += 1
        pinMoving = false
        confirmedPinMoveRevision = nil
        moveWaiting = false
        afterMenuCloses = nil
        if let fade = activePinFade {
            activePinFade = nil
            fade.cancel(false)
            if let cell = fade.cell { fadePinCellBackIn(cell) }
        }
        cancelPinTapToMotion(tapTurn: tapTurn, restoreID: nil, optimisticTurn: nil)
        if optimisticPinTurns[restoreID] == optimisticTurn {
            optimisticPinTurns.removeValue(forKey: restoreID)
        }
        _ = showPinnedOnVisibleCell(restoreID, pinned: restorePinned)
    }
    /// The latest pin-look turn per item, so a stale refusal never overwrites a newer tap.
    private var optimisticPinTurns: [String: Int] = [:]
    private var optimisticPinTurn = 0

    /// The `messages.gallery.pinTapToMotion` interval: from `setPinned` to the first frame that shows
    /// the move, or its cancellation.
    private struct ActivePinTapToMotion {
        var tapTurn: Int
        var id: String
        var interval: OSSignpostIntervalState
        var started: ContinuousClock.Instant
        #if DEBUG
        var startedCPU: Duration
        var phaseIndex: Int
        #endif
        var frameWatcher: PinFadeWatcher?
    }
    private var activePinTapToMotion: ActivePinTapToMotion?
    private var pinTapTurn = 0

    private nonisolated static func milliseconds(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1_000.0 + Double(attoseconds) / 1e15
    }

    private func recordPinTapPhase(_ name: String, tapTurn: Int) {
        guard let active = activePinTapToMotion, active.tapTurn == tapTurn else { return }
        Signposts.signposter.emitEvent(Signposts.messagesGalleryPinTapPhase, "\(name)")
        #if DEBUG
        let wallMs = name == "tap" ? 0.0 : Self.milliseconds(ContinuousClock.now - active.started)
        if pinTapPhasesForTest.indices.contains(active.phaseIndex) {
            pinTapPhasesForTest[active.phaseIndex].append((name: name, wallMs: wallMs))
        }
        #endif
    }

    private func beginPinTapToMotion(for id: String) -> Int {
        cancelActivePinTapToMotion()
        pinTapTurn += 1
        let tapTurn = pinTapTurn
        let interval = Signposts.signposter.beginInterval(Signposts.messagesGalleryPinTapToMotion)
        let started = ContinuousClock.now
        #if DEBUG
        let startedCPU = Self.threadCPU()
        let phaseIndex = pinTapPhasesForTest.count
        pinTapPhasesForTest.append([])
        activePinTapToMotion = ActivePinTapToMotion(
            tapTurn: tapTurn,
            id: id,
            interval: interval,
            started: started,
            startedCPU: startedCPU,
            phaseIndex: phaseIndex,
            frameWatcher: nil
        )
        #else
        activePinTapToMotion = ActivePinTapToMotion(
            tapTurn: tapTurn,
            id: id,
            interval: interval,
            started: started,
            frameWatcher: nil
        )
        #endif
        recordPinTapPhase("tap", tapTurn: tapTurn)
        return tapTurn
    }

    private func finishPinTapToMotion(tapTurn: Int) {
        guard let active = activePinTapToMotion, active.tapTurn == tapTurn else { return }
        #if DEBUG
        let now = ContinuousClock.now
        let cpuElapsed = Self.threadCPU() - active.startedCPU
        #endif
        Signposts.signposter.emitEvent(Signposts.messagesGalleryPinTapPhase, "firstMotionFrame")
        #if DEBUG
        if pinTapPhasesForTest.indices.contains(active.phaseIndex) {
            pinTapPhasesForTest[active.phaseIndex].append((
                name: "firstMotionFrame",
                wallMs: Self.milliseconds(now - active.started)
            ))
        }
        #endif
        activePinTapToMotion = nil
        active.frameWatcher?.invalidate()
        Signposts.signposter.endInterval(Signposts.messagesGalleryPinTapToMotion, active.interval)
        #if DEBUG
        pinTapToMotionForTest.append(now - active.started)
        pinTapToMotionCPUForTest.append(cpuElapsed)
        changedForTest()
        #endif
    }

    private func endPinTapToMotionOnNextFrame(tapTurn: Int) {
        guard var active = activePinTapToMotion, active.tapTurn == tapTurn, active.frameWatcher == nil else { return }
        active.frameWatcher = PinFadeWatcher { [weak self] _ in
            self?.finishPinTapToMotion(tapTurn: tapTurn)
            return true
        }
        activePinTapToMotion = active
    }

    private func cancelPinTapToMotion(tapTurn: Int, restoreID: String? = nil, optimisticTurn: Int? = nil) {
        if let active = activePinTapToMotion, active.tapTurn == tapTurn {
            activePinTapToMotion = nil
            active.frameWatcher?.invalidate()
            Signposts.signposter.endInterval(Signposts.messagesGalleryPinTapToMotion, active.interval)
        }
        if let restoreID, let optimisticTurn, optimisticPinTurns[restoreID] == optimisticTurn {
            optimisticPinTurns.removeValue(forKey: restoreID)
            restorePinnedOnVisibleCell(restoreID)
        }
    }

    private func cancelActivePinTapToMotion() {
        guard let active = activePinTapToMotion else { return }
        activePinTapToMotion = nil
        active.frameWatcher?.invalidate()
        Signposts.signposter.endInterval(Signposts.messagesGalleryPinTapToMotion, active.interval)
    }

    /// Flips only the visible cell's look, not the data source. Returns true when a cell was updated.
    @discardableResult
    private func showPinnedOnVisibleCell(_ id: String, pinned: Bool, item: ChatGalleryItem? = nil) -> Bool {
        guard let indexPath = indexPath(forGalleryID: id),
              let cell = visibleCell(at: indexPath) else { return false }
        if let tile = cell as? ChatGalleryTileCell {
            tile.showPinned(pinned)
            return true
        }
        if let line = cell as? UICollectionViewListCell, let modelItem = item ?? byID[id] {
            showPinnedOnLine(line, item: modelItem, pinned: pinned)
            return true
        }
        return false
    }

    private func restorePinnedOnVisibleCell(_ id: String) {
        guard let item = byID[id] else { return }
        _ = showPinnedOnVisibleCell(id, pinned: item.isPinned, item: item)
    }
    /// The hold menu is closing: a move waits, so the lifted tile goes back to its place before the
    /// place moves.
    private var menuClosing = false
    private var afterMenuCloses: (() -> Void)?
    /// Updates wait too (the move's own apply takes them in).
    private var moveWaiting = false
    /// A Pin's move waits for the menu's close or the tile's fade (`reading` counts it, so the gate
    /// never runs on the stale list).
    private var pinMoving = false {
        didSet {
            #if DEBUG
            if pinMoving != oldValue { changedForTest() }
            #endif
        }
    }

    private var pinMoveTurn = 0
    #if DEBUG
    /// A pin tap that could not plan at once: its turn and cost, for its own landing.
    private var pinActionElapsedForTest: (turn: Int, wall: Duration, cpu: Duration)?
    /// The pin move under way: each main-thread turn's own work, and the tap turn it belongs to.
    private var pinMoveTurnsForTest: [Duration] = []
    private var pinMoveTurnsTapForTest: Int?
    /// The next `movePinned` runs in a later turn (after the menu closed).
    private var pinMoveDeferredTurnForTest = false
    private var pinMoveElapsedForTest: (wall: Duration, cpu: Duration) = (.zero, .zero)
    private var pinMovePhasesForTest: [String: Duration] = [:]
    #endif

    /// Pin and Unpin: once the plan is ready, the item's ink goes (`stepFadeOut`), then it takes its
    /// new place and the gap closes on `Motion.content`, with the ink returning. Reduce Motion: the
    /// list crossfades to its new order.
    private func movePinned(_ id: String, tapTurn: Int, optimisticTurn: Int, isLocal: Bool = false) {
        guard !closed, !isGone(id), !isCoveredNow(id) else {
            let wasWaiting = moveWaiting
            if wasWaiting {
                moveWaiting = false
                pinMoving = false
            }
            if isLocal, pendingLocalPin?.tab == selectedTab, pendingLocalPin?.latestID == id {
                clearPendingLocalPin()
            }
            cancelPinTapToMotion(tapTurn: tapTurn, restoreID: id, optimisticTurn: optimisticTurn)
            if wasWaiting, !closed { openDeferredIfReady() }
            return
        }
        recordPinTapPhase("moveStart", tapTurn: tapTurn)
        #if DEBUG
        if pinMoveDeferredTurnForTest {
            pinMoveDeferredTurnForTest = false
            pinMoveTurnsForTest.append(.zero)
        }
        let turnWall = ContinuousClock.now
        let turnCPU = Self.threadCPU()
        func addTurnElapsed() {
            let cpuDelta = Self.threadCPU() - turnCPU
            pinMoveElapsedForTest.wall += ContinuousClock.now - turnWall
            pinMoveElapsedForTest.cpu += cpuDelta
            pinMovePhasesForTest[LandingPhase.cover.rawValue, default: .zero] += cpuDelta
            if pinMoveTurnsForTest.isEmpty { pinMoveTurnsForTest = [cpuDelta] } else { pinMoveTurnsForTest[pinMoveTurnsForTest.count - 1] += cpuDelta }
        }
        #endif
        guard !menuClosing else {
            measurePhase(.cover) {
                moveWaiting = true
                pinMoving = true
            }
            #if DEBUG
            addTurnElapsed()
            #endif
            afterMenuCloses = { [weak self] in
                #if DEBUG
                self?.pinMoveDeferredTurnForTest = true
                #endif
                self?.movePinned(id, tapTurn: tapTurn, optimisticTurn: optimisticTurn, isLocal: isLocal)
            }
            // A close whose end never comes (the interaction torn down) holds nothing for long.
            DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.messagesGalleryMenuCloseWait) { [weak self] in
                guard let self, self.menuClosing else { return }
                self.menuClosing = false
                let next = self.afterMenuCloses
                self.afterMenuCloses = nil
                next?()
            }
            return
        }
        let (moveTurn, tab, crossfade) = measurePhase(.cover) { () -> (Int, ChatGalleryTab, Bool) in
            moveWaiting = false
            pinMoveTurn += 1
            let moveTurn = pinMoveTurn
            confirmedPinMoveRevision = nil
            if isLocal, pendingLocalPin?.tab == selectedTab {
                pendingLocalPin?.activeMoveTurn = moveTurn
            }
            pinMoving = true
            let tab = selectedTab
            #if DEBUG
            let crossfade = Motion.prefersCrossfade || view.window == nil || forcesPinMoveCrossfadeForTest
            #else
            let crossfade = Motion.prefersCrossfade || view.window == nil
            #endif
            return (moveTurn, tab, crossfade)
        }
        @MainActor func land(
            _ controller: ChatInfoViewController,
            _ cell: UICollectionViewCell?,
            fadeInStart: CFTimeInterval?,
            applyChange: @escaping @MainActor () -> Void
        ) {
            if crossfade {
                #if DEBUG
                controller.pinMoveLandingMotionsForTest.append("crossfade")
                #endif
                Motion.crossfade(controller.collectionView) {
                    applyChange()
                    #if DEBUG
                    if controller.measuresLayoutForTest {
                        controller.measurePhase(.layout) { controller.collectionView.layoutIfNeeded() }
                    }
                    #endif
                }
                if controller.optimisticPinTurns[id] == optimisticTurn {
                    controller.optimisticPinTurns.removeValue(forKey: id)
                }
                controller.endPinTapToMotionOnNextFrame(tapTurn: tapTurn)
            } else {
                #if DEBUG
                controller.pinMoveLandingMotionsForTest.append("spring")
                #endif
                let beginTime = fadeInStart ?? CACurrentMediaTime()
                Motion.animate(spring: Motion.contentSpring) {
                    applyChange()
                    controller.measurePhase(.layout) { controller.collectionView.layoutIfNeeded() }
                } completion: { [weak controller] in
                    if let cell, controller?.activePinFade?.cell !== cell {
                        ChatInfoViewController.restorePinCellAlpha(cell)
                    }
                    if let controller, let indexPath = controller.indexPath(forGalleryID: id),
                       let current = controller.collectionView.cellForItem(at: indexPath),
                       current !== cell, controller.activePinFade?.cell !== current {
                        ChatInfoViewController.restorePinCellAlpha(current)
                    }
                }
                if controller.optimisticPinTurns[id] == optimisticTurn {
                    controller.optimisticPinTurns.removeValue(forKey: id)
                }
                controller.measurePhase(.redraw) {
                    let landedCell = controller.indexPath(forGalleryID: id).flatMap {
                        controller.collectionView.cellForItem(at: $0)
                    }
                    if let landedCell {
                        ChatInfoViewController.fadePinCellInLinearly(landedCell, beginTime: beginTime)
                    } else if let cell {
                        ChatInfoViewController.fadePinCellInLinearly(cell, beginTime: beginTime)
                    }
                }
                controller.endPinTapToMotionOnNextFrame(tapTurn: tapTurn)
            }
        }
        let pinMove = PinMoveLanding(
            id: id,
            tab: tab,
            moveTurn: moveTurn,
            tapTurn: tapTurn,
            optimisticTurn: optimisticTurn,
            crossfade: crossfade,
            isLocal: isLocal,
            land: { controller, cell, fadeInStart, applyChange in
                land(controller, cell, fadeInStart: fadeInStart, applyChange: applyChange)
            },
            cancel: { controller, clearedPlanning in
                if let controller {
                    controller.cancelPinTapToMotion(tapTurn: tapTurn, restoreID: id, optimisticTurn: optimisticTurn)
                    if controller.confirmedPinMoveRevision?.moveTurn == moveTurn {
                        controller.confirmedPinMoveRevision = nil
                    }
                    let clearedMoving = controller.pinMoveTurn == moveTurn
                    if clearedMoving {
                        if let fade = controller.activePinFade {
                            controller.activePinFade = nil
                            if let cell = fade.cell { ChatInfoViewController.restorePinCellAlpha(cell) }
                            fade.cancel(false)
                        }
                        controller.pinMoving = false
                    }
                    if clearedMoving || clearedPlanning { controller.openDeferredIfReady() }
                    #if DEBUG
                    if !controller.closed {
                        controller.pinMovesDiscardedForTest += 1
                        controller.changedForTest()
                    }
                    #endif
                }
            }
        )
        #if DEBUG
        addTurnElapsed()
        #endif
        planPinMove(pinMove, replan: 0)
    }

    private func planPinMove(_ pinMove: PinMoveLanding, replan: Int) {
        #if DEBUG
        let setupWall = ContinuousClock.now
        let setupCPU = Self.threadCPU()
        #endif
        if replan == 0 {
            guard !closed, pinMoveTurn == pinMove.moveTurn else {
                cancelPinTapToMotion(tapTurn: pinMove.tapTurn, restoreID: pinMove.id, optimisticTurn: pinMove.optimisticTurn)
                pinMove.cancel(nil, false)
                return
            }
            guard selectedTab == pinMove.tab else {
                cancelPinTapToMotion(tapTurn: pinMove.tapTurn, restoreID: pinMove.id, optimisticTurn: pinMove.optimisticTurn)
                pinMoving = false
                pinMove.cancel(nil, false)
                openDeferredIfReady()
                noteOffMain()
                return
            }
            guard !isGone(pinMove.id), !isCoveredNow(pinMove.id) else {
                if pendingLocalPin?.activeMoveTurn == pinMove.moveTurn {
                    clearPendingLocalPin()
                }
                pinMove.cancel(self, false)
                return
            }
        }
        #if DEBUG
        let initialPhases = replan == 0 ? pinMovePhasesForTest : [:]
        collectingPhasesForTest = initialPhases
        #endif
        let (turn, inputs, key) = measurePhase(.cover) { () -> (Int, ListInputs, ListKey) in
            planTurn += 1
            let turn = planTurn
            planning = true
            return (turn, listInputs(), listKey())
        }
        let noteCost: Task<NoteDelivery, Never>? = pinMove.isLocal ? nil : measurePhase(.notes) {
            let summary = model.summary(conversation)
            let marks = summary?.hiddenMessageIDs
            let hidesMedia = summary?.hidesMedia ?? false
            let all = Array(tabs.values)
            return enqueueNote(tabs: all, marks: marks, hidesMedia: hidesMedia, notify: false)
        }
        #if DEBUG
        let beforeApplyPhases = collectingPhasesForTest ?? initialPhases
        collectingPhasesForTest = nil
        let priorElapsed = replan == 0 ? pinMoveElapsedForTest : (wall: .zero, cpu: .zero)
        let beforeApply = (
            wall: priorElapsed.wall + (ContinuousClock.now - setupWall),
            cpu: priorElapsed.cpu + (Self.threadCPU() - setupCPU)
        )
        let setupTurnCPU = Self.threadCPU() - setupCPU
        var turnsSoFar = replan == 0 ? pinMoveTurnsForTest : []
        if turnsSoFar.isEmpty { turnsSoFar = [setupTurnCPU] } else { turnsSoFar[turnsSoFar.count - 1] += setupTurnCPU }
        let priorTurns = turnsSoFar
        let priorTapTurn = replan == 0 ? pinMoveTurnsTapForTest : nil
        pinMoveTurnsForTest = []
        pinMoveTurnsTapForTest = nil
        #endif
        let planTask = Self.startPlanOffMain(inputs)
        recordPinTapPhase(pinMove.isLocal ? "localPlanStart" : "planStart", tapTurn: pinMove.tapTurn)
        Task { [weak self] in
            let handoff = await planTask.value
            let note: NoteDelivery
            if let noteCost {
                note = await noteCost.value
            } else {
                note = NoteDelivery()
            }
            #if DEBUG
            await self?.waitIfPinMovePlanHeldForTest()
            #endif
            guard let self else {
                handoff.releaseLater()
                pinMove.cancel(nil, false)
                return
            }
            @MainActor func canProceed() -> Bool {
                guard self.planTurn == turn else {
                    handoff.releaseLater()
                    pinMove.cancel(self, false)
                    return false
                }
                guard !self.closed, self.selectedTab == pinMove.tab else {
                    handoff.releaseLater()
                    self.planning = false
                    pinMove.cancel(self, true)
                    return false
                }
                guard self.pinMoveTurn == pinMove.moveTurn else {
                    handoff.releaseLater()
                    self.planning = false
                    pinMove.cancel(self, true)
                    return false
                }
                guard !self.isGone(pinMove.id), !self.isCoveredNow(pinMove.id) else {
                    handoff.releaseLater()
                    self.planning = false
                    if self.pendingLocalPin?.activeMoveTurn == pinMove.moveTurn {
                        self.clearPendingLocalPin()
                    }
                    pinMove.cancel(self, true)
                    if !self.listKey().showsTheSame(as: self.appliedKey) {
                        self.applyOffMain(animated: false)
                    }
                    return false
                }
                return true
            }
            guard canProceed() else { return }
            if !self.held.isEmpty {
                await self.waitForHeldActionsBeforeLanding()
                guard canProceed() else { return }
            }
            self.recordPinTapPhase(pinMove.isLocal ? "localPlanBack" : "planBack", tapTurn: pinMove.tapTurn)
            #if DEBUG
            let checkWall = ContinuousClock.now
            let checkCPU = Self.threadCPU()
            self.collectingPhasesForTest = beforeApplyPhases
            #endif
            let (effectiveKey, matches) = self.measurePhase(.cover) { () -> (ListKey, Bool) in
                var effectiveKey = key
                if let transition = note.removedOnlyRule, effectiveKey.cover.rule == transition.before {
                    effectiveKey.cover.rule = transition.after
                }
                return (effectiveKey, self.listKey().showsTheSame(as: effectiveKey))
            }
            #if DEBUG
            let preApplyPhases = self.collectingPhasesForTest ?? beforeApplyPhases
            self.collectingPhasesForTest = nil
            let preApplyWall = beforeApply.wall + note.wall + (ContinuousClock.now - checkWall)
            let preApplyCPU = beforeApply.cpu + note.cpu + (Self.threadCPU() - checkCPU)
            #endif
            let reschedule: @MainActor () -> Void = { [weak self] in
                guard let self else { return }
                if replan < Self.pinMoveMaxReplans {
                    self.planPinMove(pinMove, replan: replan + 1)
                } else {
                    #if DEBUG
                    var retryStart = LandingStart(wall: ContinuousClock.now, cpu: Self.threadCPU())
                    retryStart.kind = "pin-move"
                    #else
                    let retryStart = LandingStart(wall: ContinuousClock.now, cpu: Self.threadCPU())
                    #endif
                    self.applyOffMain(animated: !pinMove.crossfade, landing: retryStart, pinMove: pinMove)
                }
            }
            guard matches else {
                handoff.releaseLater()
                reschedule()
                return
            }
            self.fadeThenLandPinMove(
                pinMove,
                handoff: handoff,
                effectiveKey: effectiveKey,
                turn: turn,
                replan: reschedule
            ) { [weak self] fadedCell, fadeInStart in
                guard let self else {
                    handoff.releaseLater()
                    if let fadedCell { Self.restorePinCellAlpha(fadedCell) }
                    pinMove.cancel(nil, false)
                    return
                }
                let interval = Signposts.signposter.beginInterval(Signposts.messagesGalleryReadAgainApply)
                #if DEBUG
                let started = ContinuousClock.now
                let startedCPU = Self.threadCPU()
                self.beginLandingTracking(kind: "pin-move", initialPhases: preApplyPhases, noteCPU: note.cpu)
                #endif
                self.inLanding = true
                defer {
                    #if DEBUG
                    if self.activeLandingForTest != nil { self.finishLandingTracking(totalCPU: nil) }
                    #endif
                    self.inLanding = false
                }
                self.measurePhase(.cover) {
                    self.planning = false
                    if self.pinMoveTurn == pinMove.moveTurn { self.pinMoving = false }
                }
                pinMove.land(self, fadedCell, fadeInStart) {
                    guard var plan = handoff.take() else { return }
                    if let confirmed = self.confirmedPinMoveRevision,
                       confirmed.tab == pinMove.tab,
                       confirmed.moveTurn == pinMove.moveTurn {
                        self.confirmedPinMoveRevision = nil
                        plan.readRevision = confirmed.readRevision
                        plan.readRemovalCursor = confirmed.readRemovalCursor
                    }
                    self.applyPlan(plan, key: effectiveKey, animated: !pinMove.crossfade, openDeferred: false)
                    if pinMove.isLocal,
                       self.pendingLocalPin?.tab == pinMove.tab,
                       self.pendingLocalPin?.activeMoveTurn == pinMove.moveTurn {
                        self.pendingLocalPin?.appliedVisually = true
                    }
                }
                handoff.releaseLater()
                // Outside the Motion block, as in `applyPlan`.
                self.measurePhase(.deferred) {
                    self.scheduleDeferredOpen()
                }
                Signposts.signposter.endInterval(Signposts.messagesGalleryReadAgainApply, interval)
                #if DEBUG
                let totalWall = preApplyWall + (ContinuousClock.now - started)
                let totalCPU = preApplyCPU + (Self.threadCPU() - startedCPU)
                let earlier = priorTurns.reduce(Duration.zero, +)
                let applyTurn = totalCPU > earlier ? totalCPU - earlier : .zero
                let turns = priorTurns + [applyTurn]
                self.pinMovesAppliedForTest += 1
                self.pinMoveCPUForTest.append(totalCPU)
                self.pinMoveTurnCPUsForTest.append((tap: priorTapTurn, moveTap: pinMove.tapTurn, turns: turns))
                self.readAgainAppliesForTest.append(totalWall)
                self.readAgainCPUForTest.append(turns.max() ?? totalCPU)
                self.finishLandingTracking(totalCPU: totalCPU)
                self.inLanding = false
                self.changedForTest()
                #endif
            }
        }
    }

    private func requestPin(_ id: String, pinned: Bool) {
        optimisticPinTurn += 1
        let turn = optimisticPinTurn
        let heldBefore = heldTurn
        let preflipped: Bool
        if reading, !closed, !isTabOverflowed, let listed = listedNow(id) {
            preflipped = showPinnedOnVisibleCell(id, pinned: pinned, item: listed)
            if preflipped { optimisticPinTurns[id] = turn }
        } else {
            preflipped = false
        }
        gate(id, refused: { [weak self] in
            guard let self else { return }
            if self.optimisticPinTurns[id] == turn {
                self.optimisticPinTurns.removeValue(forKey: id)
                self.restorePinnedOnVisibleCell(id)
            }
        }) { controller, item in
            controller.setPinned(
                pinned,
                item,
                alreadyFlipped: controller.heldTurn == heldBefore && preflipped,
                optimisticTurn: turn
            )
        }
    }

    private func setPinned(_ pinned: Bool, _ item: ChatGalleryItem, alreadyFlipped: Bool = false, optimisticTurn: Int? = nil) {
        #if DEBUG
        let started = ContinuousClock.now
        let startedCPU = Self.threadCPU()
        #endif
        let (flipped, tapTurn, resolvedOptimisticTurn, canPlanLocally): (Bool, Int, Int, Bool) = measurePhase(.cover) {
            let tapTurn = beginPinTapToMotion(for: item.id)
            let resolvedOptimisticTurn: Int
            if let optimisticTurn {
                resolvedOptimisticTurn = optimisticTurn
            } else {
                optimisticPinTurn += 1
                resolvedOptimisticTurn = optimisticPinTurn
            }
            let didFlip: Bool
            if alreadyFlipped {
                didFlip = true
            } else {
                didFlip = showPinnedOnVisibleCell(item.id, pinned: pinned, item: item)
                if didFlip { optimisticPinTurns[item.id] = resolvedOptimisticTurn }
            }
            recordPinTapPhase("flipped", tapTurn: tapTurn)
            Signposts.signposter.emitEvent(pinned ? Signposts.messagesGalleryPin : Signposts.messagesGalleryUnpin)
            // The pinned group is off screen: the change is not seen, so it is felt.
            let pinnedOnScreen = collectionView.indexPathsForVisibleItems.contains {
                if case .pinned? = dataSource.sectionIdentifier(for: $0.section) { return true }
                return false
            }
            if !pinnedOnScreen { Haptic.tap.play(in: view) }
            let tab = selectedTab
            let generationAtTap = tabs[tab]?.generation ?? 0
            model.setGalleryPinned(pinned, item: item, in: conversation)
            recordPinTapPhase("modelSet", tapTurn: tapTurn)
            let canPlanLocally = !closed && tabs[tab]?.loaded == true && !isGone(item.id) && !isCoveredNow(item.id)
            if canPlanLocally {
                let edit = LocalPinEdit(item: item, pinned: pinned)
                var edits: [LocalPinEdit]
                if let existing = pendingLocalPin, existing.tab == tab {
                    edits = existing.edits.filter { $0.item.id != item.id }
                    Self.releaseLater(existing.baseData)
                } else {
                    edits = []
                }
                edits.append(edit)
                pendingLocalPin = PendingLocalPin(
                    tab: tab,
                    baseData: tabs[tab] ?? TabData(),
                    edits: edits,
                    latestID: item.id,
                    latestPinned: pinned,
                    latestTapTurn: tapTurn,
                    latestOptimisticTurn: resolvedOptimisticTurn,
                    generationAtTap: generationAtTap,
                    appliedVisually: false,
                    activeMoveTurn: 0
                )
                pinMotion = nil
                pinMotionTapTurn = 0
                pinMotionOptimisticTurn = 0
            } else {
                pinMotion = item.id
                pinMotionPinned = pinned
                pinMotionTapTurn = tapTurn
                pinMotionOptimisticTurn = resolvedOptimisticTurn
            }
            return (didFlip, tapTurn, resolvedOptimisticTurn, canPlanLocally)
        }
        #if DEBUG
        pinGlyphShownOnTapFrameForTest.append(flipped)
        let tapWall = ContinuousClock.now - started
        let tapCPU = Self.threadCPU() - startedCPU
        if canPlanLocally {
            pinActionElapsedForTest = nil
            pinMoveElapsedForTest = (wall: tapWall, cpu: tapCPU)
            pinMovePhasesForTest = [LandingPhase.cover.rawValue: tapCPU]
            pinMoveTurnsForTest = [tapCPU]
            pinMoveTurnsTapForTest = tapTurn
        } else {
            pinActionElapsedForTest = (turn: tapTurn, wall: tapWall, cpu: tapCPU)
        }
        #endif
        if canPlanLocally {
            movePinned(item.id, tapTurn: tapTurn, optimisticTurn: resolvedOptimisticTurn, isLocal: true)
        }
    }

    private func save(_ item: ChatGalleryItem) {
        #if DEBUG
        if let stand = savesForTest {
            return runSave(item) { _, _, allowed in await stand(allowed) }
        }
        #endif
        runSave(item) { file, video, allowed in
            await MediaSaving.save(file, video: video, allowed: allowed)
        }
    }

    private func runSave(
        _ item: ChatGalleryItem,
        execute: @escaping @MainActor (_ file: URL, _ video: Bool, _ allowed: @MainActor @Sendable () async -> Bool) async -> Bool
    ) {
        guard !closed, !isGone(item.id), let media = item.media, let file = media.file else { return }
        Signposts.signposter.emitEvent(Signposts.messagesGalleryAction, "save")
        let id = item.id
        // Photos' permission can take a while: the gate answers for the item as the model has it then.
        let allowed: @MainActor @Sendable () async -> Bool = { [weak self] in
            guard let self else { return false }
            return await self.gated(id) != nil
        }
        Task { [weak self] in
            let saved = await execute(file, media.kind == .video, allowed)
            self?.host?.galleryShow(MediaSaving.toast(saved: saved))
            if saved { Haptic.success.play(in: self?.view) }
        }
    }

    private func copyLink(_ item: ChatGalleryItem) {
        guard !closed, !isGone(item.id), let link = item.link else { return }
        Signposts.signposter.emitEvent(Signposts.messagesGalleryAction, "copyLink")
        let cleaned = LinkTracking.cleaned(link.url, for: .sharing)
        #if DEBUG
        if let handler = copyLinkForTestHandler {
            handler(cleaned)
        } else {
            UIPasteboard.plain.url = cleaned
        }
        #else
        UIPasteboard.plain.url = cleaned
        #endif
        Haptic.success.play(in: view)
    }

    private func share(_ item: ChatGalleryItem) {
        guard !closed, !isGone(item.id) else { return }
        let shared: Any? = switch item.content {
        case .media(let m): m.file
        case .file(let f): f.file
        case .link(let l): LinkTracking.cleaned(l.url, for: .sharing)
        }
        guard let shared else {
            #if DEBUG
            shareOutcomeForTest = "nothing to share"
            changedForTest()
            #endif
            return
        }
        // Where the cell is now: a read since the menu opened may have moved it, and an iPad's sheet needs
        // its place.
        guard let cell = liveCell(item.id) else {
            #if DEBUG
            shareOutcomeForTest = "no cell"
            changedForTest()
            #endif
            return
        }
        guard lease.canOpen else {
            #if DEBUG
            shareOutcomeForTest = "something else is open"
            changedForTest()
            #endif
            return
        }
        Signposts.signposter.emitEvent(Signposts.messagesGalleryAction, "share")
        #if DEBUG
        let sheet = shareSheetForTest?(shared) ?? UIActivityViewController(activityItems: [shared], applicationActivities: nil)
        #else
        let sheet = UIActivityViewController(activityItems: [shared], applicationActivities: nil)
        #endif
        sheet.popoverPresentationController?.sourceView = cell
        sheet.popoverPresentationController?.sourceRect = cell.bounds
        #if DEBUG
        let opened = lease.open(sheet, holding: .item(item.id), from: selectedTab, animated: true)
        shareOutcomeForTest = opened ? "presented" : "refused by UIKit"
        changedForTest()
        #else
        lease.open(sheet, holding: .item(item.id), from: selectedTab, animated: true)
        #endif
    }

    private func visibleCell(at indexPath: IndexPath) -> UICollectionViewCell? {
        guard let cell = onScreenCandidateCell(at: indexPath),
              collectionView.indexPathsForVisibleItems.contains(indexPath) else { return nil }
        return cell
    }

    private func onScreenCandidateCell(at indexPath: IndexPath) -> UICollectionViewCell? {
        guard let cell = collectionView.cellForItem(at: indexPath),
              !cell.isHidden,
              cell.superview != nil else { return nil }
        let frame = cell.superview === collectionView ? cell.frame : collectionView.convert(cell.bounds, from: cell)
        return frame.intersects(collectionView.bounds) ? cell : nil
    }

    /// Brings the item on screen when it is listed but scrolled away.
    private func liveCell(_ id: String) -> UICollectionViewCell? {
        guard let indexPath = indexPath(forGalleryID: id) else { return nil }
        if visibleCell(at: indexPath) == nil {
            collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
            collectionView.layoutIfNeeded()
        }
        return visibleCell(at: indexPath)
    }

    // MARK: MediaViewerSource

    func viewerTile(for item: MediaViewerItem) -> ChatMediaTile? {
        guard let id = byMedia[item.media.id], let indexPath = indexPath(forGalleryID: id) else {
            return nil
        }
        return (visibleCell(at: indexPath) as? ChatGalleryTileCell)?.tile
    }

    func viewerHide(_ item: MediaViewerItem?) {
        let id = item.flatMap { byMedia[$0.media.id] }
        let before = hiddenTile
        hiddenTile = id
        for changed in [before, id].compactMap({ $0 }) {
            guard let indexPath = indexPath(forGalleryID: changed) else { continue }
            (collectionView.cellForItem(at: indexPath) as? ChatGalleryTileCell)?.tile.isHidden = changed == hiddenTile
        }
    }

    func viewerFile(for item: MediaViewerItem) -> URL? {
        if let id = byMedia[item.media.id] { return byID[id]?.media?.file }
        return byMessage[item.message]?.lazy.compactMap { self.byID[$0]?.file?.file }.first
    }

    func viewerSetChrome(visible: Bool) {}

    // MARK: Quick Look

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { quickLookFile == nil ? 0 : 1 }

    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
        (quickLookFile ?? URL(fileURLWithPath: "/")) as NSURL
    }

    #if DEBUG
    var decodesStarted: Int { pictures.decodesStarted }
    var coverListed: Bool { listsCover }
    func showAllForTest() { showAll() }
    var listedMedia: Int { byID.values.filter { $0.media != nil }.count }
    var listedForTest: [ChatGalleryItem] { Array(byID.values) }
    var readingForTest: Bool { reading }
    func tapForTest(_ id: String) { tapped(id) }
    func shareForTest(_ id: String) {
        gate(id) { $0.share($1) }
    }
    func copyLinkForTest(_ id: String) {
        gate(id) { $0.copyLink($1) }
    }
    /// Stands in for `UIPasteboard.plain` in package tests.
    var copyLinkForTestHandler: (@MainActor (URL) -> Void)?
    func pickForTest(_ tab: ChatGalleryTab) { pick(tab) }
    var galleryTabsForTest: [ChatGalleryTab] { tabsBar.tabs }
    /// The gallery's top as applied: the switcher, the one kind's heading, or nothing.
    enum GalleryTopForTest: Equatable { case switcher, heading, nothing }
    var galleryTopForTest: GalleryTopForTest {
        guard appliedSnapshot?.indexOfItem(.tabs) != nil else { return .nothing }
        return tabsBar.isHeadingForTest ? .heading : .switcher
    }
    /// What fills the tab instead of items: the cover, the empty line or the spinner.
    var galleryStatusForTest: [Item] {
        guard let snapshot = appliedSnapshot, snapshot.indexOfSection(.status) != nil else { return [] }
        return snapshot.itemIdentifiers(inSection: .status)
    }
    var checkingHelpChatTabsForTest: Bool {
        helpChatCheck != nil || (structure?.isHelpChat == true && helpChatCheckedRevision != model.galleryRevision(of: conversation))
    }
    var tabLoadedForTest: Bool { tabs[selectedTab]?.loaded == true }
    /// Link pictures still being decoded for items no longer listed.
    var linkDecodesForUnlisted: Int { linkTickets.keys.filter { byID[$0] == nil }.count }
    var linkDecodes: Int { linkTickets.count }
    private(set) var linkDecodesStartedForTest = 0
    /// A link picture's decode waits before it begins.
    var holdsLinkDecodesForTest = false {
        didSet {
            guard !holdsLinkDecodesForTest else { return }
            let waiting = heldLinkDecodes
            heldLinkDecodes = []
            for continuation in waiting { continuation.resume() }
        }
    }
    private var heldLinkDecodes: [CheckedContinuation<Void, Never>] = []
    private(set) var linkDecodesEndedForTest = 0
    private func linkDecodeEndedForTest() {
        linkDecodesEndedForTest += 1
        changedForTest()
    }
    func cellForTest(_ id: String) -> UICollectionViewCell? {
        indexPath(forGalleryID: id).flatMap(visibleCell(at:))
    }
    /// As the list's `line` registration does.
    func configureLineForTest(_ cell: UICollectionViewListCell, _ item: ChatGalleryItem) {
        configureLine(cell, item)
    }
    func hasLinkPictureForTest(_ item: ChatGalleryItem) -> Bool {
        guard let link = item.link else { return false }
        return linkPictures.object(forKey: Self.linkCacheKey(item, link) as NSString) != nil
    }

    var heldForTest: Int { held.count }
    /// Passes over the whole loaded list on the main thread: none belongs in a read again's landing.
    private(set) var wholeListPassesForTest = 0
    var leaseForTest: (holds: ChatInfoOpenLease.Holds?, isOpen: Bool, presenting: Bool) { (lease.holds, lease.isOpen, lease.presenting) }
    var viewerForTest: MediaViewerController? { presentedViewController as? MediaViewerController }
    func mayDecodeForTest(_ mediaID: String) -> Bool { pictures.mayStart?(mediaID) ?? true }
    nonisolated struct DecodeCountsForTest: Equatable, Sendable {
        var thumb = 0
        var load = 0
        var viewerFull = 0
    }
    func decodesStartedForTest(_ mediaID: String) -> DecodeCountsForTest {
        DecodeCountsForTest(
            thumb: (pictures.thumbDecodesStartedForTest[mediaID] ?? 0) + (viewerPictures.thumbDecodesStartedForTest[mediaID] ?? 0),
            load: (pictures.loadDecodesStartedForTest[mediaID] ?? 0) + (viewerPictures.loadDecodesStartedForTest[mediaID] ?? 0),
            viewerFull: (pictures.viewerFullDecodesStartedForTest[mediaID] ?? 0) + (viewerPictures.viewerFullDecodesStartedForTest[mediaID] ?? 0)
        )
    }
    func decodeAttemptsForTest(_ mediaID: String) -> DecodeCountsForTest {
        let started = decodesStartedForTest(mediaID)
        return DecodeCountsForTest(
            thumb: started.thumb + (pictures.thumbDecodesRefusedForTest[mediaID] ?? 0) + (viewerPictures.thumbDecodesRefusedForTest[mediaID] ?? 0),
            load: started.load + (pictures.loadDecodesRefusedForTest[mediaID] ?? 0) + (viewerPictures.loadDecodesRefusedForTest[mediaID] ?? 0),
            viewerFull: started.viewerFull + (pictures.viewerFullDecodesRefusedForTest[mediaID] ?? 0) + (viewerPictures.viewerFullDecodesRefusedForTest[mediaID] ?? 0)
        )
    }
    /// Stands in for the clock that reserves the current month's section.
    var nowForTest: (@MainActor () -> Date)?
    var sectionIdentifiersForTest: [Section] { dataSource.snapshot().sectionIdentifiers }
    func itemIdentifiersForTest(in section: Section) -> [Item] { dataSource.snapshot().itemIdentifiers(inSection: section) }
    /// Decodes pause before checking `ticket.isValid` and entering the decoder.
    var holdsDecodesForTest: Bool {
        get { pictures.holdsDecodesForTest || viewerPictures.holdsDecodesForTest }
        set {
            pictures.holdsDecodesForTest = newValue
            viewerPictures.holdsDecodesForTest = newValue
        }
    }
    /// Nil pauses every media id.
    var heldDecodeMediaIDForTest: String? {
        get { pictures.heldMediaIDForTest }
        set {
            pictures.heldMediaIDForTest = newValue
            viewerPictures.heldMediaIDForTest = newValue
        }
    }
    func decoderEntriesForTest(_ mediaID: String) -> DecodeCountsForTest {
        DecodeCountsForTest(
            thumb: (pictures.thumbDecoderEntriesForTest[mediaID] ?? 0) + (viewerPictures.thumbDecoderEntriesForTest[mediaID] ?? 0),
            load: (pictures.loadDecoderEntriesForTest[mediaID] ?? 0) + (viewerPictures.loadDecoderEntriesForTest[mediaID] ?? 0),
            viewerFull: (pictures.viewerFullDecoderEntriesForTest[mediaID] ?? 0) + (viewerPictures.viewerFullDecoderEntriesForTest[mediaID] ?? 0)
        )
    }
    func decodesHeldForTest(_ mediaID: String) -> DecodeCountsForTest {
        DecodeCountsForTest(
            thumb: (pictures.thumbDecodesHeldForTest[mediaID] ?? 0) + (viewerPictures.thumbDecodesHeldForTest[mediaID] ?? 0),
            load: (pictures.loadDecodesHeldForTest[mediaID] ?? 0) + (viewerPictures.loadDecodesHeldForTest[mediaID] ?? 0),
            viewerFull: (pictures.viewerFullDecodesHeldForTest[mediaID] ?? 0) + (viewerPictures.viewerFullDecodesHeldForTest[mediaID] ?? 0)
        )
    }
    func decodesRefusedForTest(_ mediaID: String) -> DecodeCountsForTest {
        DecodeCountsForTest(
            thumb: (pictures.thumbDecodesRefusedForTest[mediaID] ?? 0) + (viewerPictures.thumbDecodesRefusedForTest[mediaID] ?? 0),
            load: (pictures.loadDecodesRefusedForTest[mediaID] ?? 0) + (viewerPictures.loadDecodesRefusedForTest[mediaID] ?? 0),
            viewerFull: (pictures.viewerFullDecodesRefusedForTest[mediaID] ?? 0) + (viewerPictures.viewerFullDecodesRefusedForTest[mediaID] ?? 0)
        )
    }
    func imagesDeliveredForTest(_ mediaID: String) -> DecodeCountsForTest {
        DecodeCountsForTest(
            thumb: (pictures.thumbImagesDeliveredForTest[mediaID] ?? 0) + (viewerPictures.thumbImagesDeliveredForTest[mediaID] ?? 0),
            load: (pictures.loadImagesDeliveredForTest[mediaID] ?? 0) + (viewerPictures.loadImagesDeliveredForTest[mediaID] ?? 0),
            viewerFull: (pictures.viewerFullImagesDeliveredForTest[mediaID] ?? 0) + (viewerPictures.viewerFullImagesDeliveredForTest[mediaID] ?? 0)
        )
    }
    func activeDecodesForTest(_ mediaID: String) -> Int {
        (pictures.activeDecodesForTest[mediaID] ?? 0) + (viewerPictures.activeDecodesForTest[mediaID] ?? 0)
    }
    /// Whether either loader's cache holds an entry, bypassing `mayStart`.
    func hasCachedPictureForTest(_ media: ChatMedia) -> Bool {
        pictures.hasRawCachedForTest(media) || viewerPictures.hasRawCachedForTest(media)
    }
    var holdsNotesForTest = false {
        didSet {
            guard !holdsNotesForTest else { return }
            releaseNoteHoldsForTest()
        }
    }
    private var heldNotes: [CheckedContinuation<Void, Never>] = []
    private(set) var notesHeldForTest = 0
    private(set) var notesEnqueuedForTest = 0
    private(set) var notesDeliveredForTest = 0
    private func waitIfNoteHeldForTest() async {
        guard holdsNotesForTest else { return }
        notesHeldForTest += 1
        changedForTest()
        await withCheckedContinuation { heldNotes.append($0) }
    }
    private func releaseNoteHoldsForTest() {
        let waiting = heldNotes
        heldNotes = []
        for continuation in waiting { continuation.resume() }
    }
    var holdsPinMovePlanForTest = false {
        didSet {
            guard !holdsPinMovePlanForTest else { return }
            releasePinMovePlanHoldsForTest()
        }
    }
    private var heldPinMovePlans: [CheckedContinuation<Void, Never>] = []
    private(set) var pinMovePlanHeldForTest = 0
    private func waitIfPinMovePlanHeldForTest() async {
        guard holdsPinMovePlanForTest else { return }
        pinMovePlanHeldForTest += 1
        changedForTest()
        await withCheckedContinuation { heldPinMovePlans.append($0) }
    }
    private func releasePinMovePlanHoldsForTest() {
        let waiting = heldPinMovePlans
        heldPinMovePlans = []
        for continuation in waiting { continuation.resume() }
    }
    /// The next plan pauses after planning and noting, until `releaseHeldOffMainPlansForTest()`. Clears
    /// itself, so a newer landing can finish first.
    var holdsNextOffMainPlanForTest = false
    private var heldOffMainPlans: [CheckedContinuation<Void, Never>] = []
    private(set) var offMainPlanHeldForTest = 0
    private(set) var offMainPlansDroppedForTest = 0
    private func waitIfNextOffMainPlanHeldForTest() async {
        guard holdsNextOffMainPlanForTest else { return }
        holdsNextOffMainPlanForTest = false
        offMainPlanHeldForTest += 1
        changedForTest()
        await withCheckedContinuation { heldOffMainPlans.append($0) }
    }
    func releaseHeldOffMainPlansForTest() {
        holdsNextOffMainPlanForTest = false
        let waiting = heldOffMainPlans
        heldOffMainPlans = []
        for continuation in waiting { continuation.resume() }
    }
    private(set) var snapshotAppliesForTest = 0
    @discardableResult
    func scrollToItemForTest(_ id: String) -> Bool {
        guard let indexPath = indexPath(forGalleryID: id) else { return false }
        collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
        view.layoutIfNeeded()
        collectionView.layoutIfNeeded()
        return visibleCell(at: indexPath) != nil
    }
    var listAppliesCountForTest: Int { listApplies }
    /// Runs in the viewer's page provider between `task.value` and `nextListApply`.
    var beforeViewerWaitsForApplyForTest: (@MainActor () async -> Void)?
    /// Presented, or why not.
    private(set) var shareOutcomeForTest = ""
    var moreAskedForTest: Bool { tabs[selectedTab]?.moreAsked == true }
    /// Pages read as a read again landed, for the ask that came during it.
    private(set) var pagesReadOnLandingForTest = 0
    /// Must stay 0.
    private(set) var pagesJoinedOnMainForTest = 0
    private(set) var readAgainPagesJoinedOffMainForTest = 0
    /// Lists dropped on the main thread instead of through `releaseLater(_:)`.
    private(set) var listsReleasedOnMainForTest = 0
    private func makeReleaseProbeForTest() -> ReleaseProbeForTest {
        ReleaseProbeForTest { [weak self] in
            MainActor.assumeIsolated {
                self?.listsReleasedOnMainForTest += 1
            }
        }
    }
    /// Calls `onDeinit` when the selected tab's current `TabData` is freed, without retaining it.
    /// Returns false if the tab has no probe.
    func observeSelectedTabReleaseForTest(_ onDeinit: @escaping @Sendable (_ onMain: Bool) -> Void) -> Bool {
        guard let probe = tabs[selectedTab]?.releaseProbeForTest else { return false }
        let notify: @MainActor @Sendable () -> Void = { [weak self] in
            self?.changedForTest()
        }
        probe.observeDeinit { onMain in
            onDeinit(onMain)
            Task { @MainActor in
                notify()
            }
        }
        return true
    }
    private(set) var gateReadsEndedForTest = 0
    private(set) var holdsForTest: [Duration] = []
    private(set) var pinMovesAppliedForTest = 0
    private(set) var pinMovesDiscardedForTest = 0
    private(set) var pinMoveCPUForTest: [Duration] = []
    /// "crossfade" or "spring", per landing.
    private(set) var pinMoveLandingMotionsForTest: [String] = []
    /// From each tap to the first frame that shows the move.
    private(set) var pinTapToMotionForTest: [Duration] = []
    private(set) var pinTapToMotionCPUForTest: [Duration] = []
    /// `(name, wallMsSinceTap)` in order, per tap.
    private(set) var pinTapPhasesForTest: [[(name: String, wallMs: Double)]] = []
    /// Whether the cell's pinned look had flipped before `setPinned` returned, per tap.
    private(set) var pinGlyphShownOnTapFrameForTest: [Bool] = []
    var forcesPinMoveCrossfadeForTest = false
    private(set) var readAgainAppliesForTest: [Duration] = []
    /// The main thread's own CPU time per landing (with its layout pass when `measuresLayoutForTest`).
    private(set) var readAgainCPUForTest: [Duration] = []
    private(set) var holdsCPUForTest: [Duration] = []
    /// Landings take their layout pass at once, so it is measured with them.
    var measuresLayoutForTest = false
    /// The list's own part of each apply, and whether it went section by section.
    private(set) var listAppliesForTest: [(cost: Duration, bySection: Bool)] = []
    /// Sections named by the most recent incremental apply (0 after a whole or empty one).
    private(set) var lastPlanStepSectionsForTest = 0
    /// From scheduling a deferred viewer open to `openDeferredIfReady()` on the next turn.
    private(set) var deferredOpenLagForTest: Duration?
    private(set) var deferredOpenCPUForTest: Duration?
    /// The part spent in our own code.
    private(set) var deferredOpenOwnCPUForTest: Duration?
    /// The rest of that turn: UIKit's presentation and commit.
    private(set) var deferredOpenPresentCPUForTest: Duration?
    /// Own and present together.
    private(set) var deferredOpenTurnCPUForTest: Duration?
    /// `preLease`, `init`, `viewDidLoad`, `viewWillAppear`, `viewDidLayoutSubviews`, `cellForItemAt`;
    /// one dictionary per open.
    private(set) var deferredOpenPhasesForTest: [[String: Duration]] = []
    private(set) var deferredOpenPresentsForTest: [Duration] = []
    private final class DeferredOpenTraceForTest {
        let itemID: String
        var ownCPU: Duration = .zero
        var ownInTurnCPU: Duration = .zero
        var phases: [String: Duration] = [
            "preLease": .zero,
            "init": .zero,
            "viewDidLoad": .zero,
            "viewWillAppear": .zero,
            "viewDidLayoutSubviews": .zero,
            "cellForItemAt": .zero,
        ]
        var recordIndex: Int?
        var inScheduleTurn = false
        var inOpenTurn = false
        var openedViewer = false

        init(itemID: String) {
            self.itemID = itemID
        }
    }
    private var pendingDeferredOpenForTest: DeferredOpenTraceForTest?
    private func recordDeferredOpenCPUForTest(own: Duration, present: Duration?, turn: Duration?) {
        deferredOpenOwnCPUForTest = deferredOpenOwnCPUForTest.map { max($0, own) } ?? own
        if let present {
            deferredOpenPresentCPUForTest = deferredOpenPresentCPUForTest.map { max($0, present) } ?? present
        }
        if let turn {
            deferredOpenTurnCPUForTest = deferredOpenTurnCPUForTest.map { max($0, turn) } ?? turn
        }
    }
    /// Main-thread CPU per landing phase, one dictionary per apply.
    private(set) var landingPhasesForTest: [[String: Duration]] = []
    /// Each applied pin move, turn by turn, with the tap turn whose work it counted (nil: none) and the
    /// move's own.
    private(set) var pinMoveTurnCPUsForTest: [(tap: Int?, moveTap: Int, turns: [Duration])] = []
    /// `month-rollover`, `pin-move`, `page`, `read-again`, `first-page` or `sync`, matching
    /// `landingPhasesForTest`.
    private(set) var landingDetailsForTest: [(kind: String, total: Duration)] = []
    /// Each action's item and whether it ran, in order.
    private(set) var gateTraceForTest: [(id: String, ran: Bool)] = []
    private(set) var landingsWaitedForHoldForTest = 0
    /// Landings whose one-frame wait ended before all held actions finished.
    private(set) var landingWaitBoundHitForTest = 0
    /// `"heldFinish"` and `"landingApply"`, in order.
    private(set) var holdLandingEventsForTest: [String] = []
    /// Each held action at its finish: its work, wall time, and the landings and pin moves applied
    /// while it was held.
    private(set) var holdDetailsForTest: [String] = []
    var onLandingWaitForHoldForTest: (@MainActor () -> Void)?
    /// A change the model published that Info has not taken in yet.
    var changeUnreadForTest: Bool { model.galleryRevision(of: conversation) != revision }
    var refreshingForTest: Bool { tabs[selectedTab]?.refreshing == true }
    var openWhenHereForTest: String? { openWhenHere }
    func pinForTest(_ id: String, _ pinned: Bool) { requestPin(id, pinned: pinned) }
    /// Stands in for `UIActivityViewController`, which UIKit refuses in package tests.
    var shareSheetForTest: ((Any) -> UIViewController)?
    /// Stands in for `QLPreviewController`, which UIKit refuses in package tests.
    var quickLookForTest: ((URL) -> UIViewController)?
    /// Stands in for the photo library; `allowed` is the gate, as the real Save asks it.
    var savesForTest: (@MainActor (_ allowed: @MainActor @Sendable () async -> Bool) async -> Bool)?
    /// The menu's Save as a tap runs it, answered by `done`. `photos` stands for Photos' own question,
    /// before the permission is asked.
    func saveForTest(_ id: String, photos: (@MainActor @Sendable () async -> Void)? = nil, _ done: @escaping @MainActor (Bool) -> Void) {
        gate(id, refused: { [weak self] in
            done(false)
            self?.changedForTest()
        }) { controller, item in
            // Nothing to save: answered no, never left waiting.
            guard item.media?.file != nil else {
                done(false)
                controller.changedForTest()
                return
            }
            controller.runSave(item) { [weak controller] _, _, allowed in
                if let photos { await photos() }
                let saved = await allowed()
                done(saved)
                controller?.changedForTest()
                return saved
            }
        }
    }
    var closedForTest: Bool { closed }
    /// Tests wait for this before presenting anything over Info.
    private(set) var hasAppearedForTest = false
    /// Called right before the viewer is presented, with whether an outer `UIView` animation block is
    /// active.
    var onViewerPresentForTest: (@MainActor (_ insideAnimation: Bool) -> Void)?
    /// Counted before UIKit's presentation completes.
    private(set) var viewerOpensIssuedForTest = 0
    private(set) var lastViewerItemCountForTest = 0
    /// Misses in `headerContentCache`.
    private(set) var headerContentBuildsForTest = 0
    private(set) var headerDequeuesForTest = 0
    func headerTitleForTest(for section: Section) -> String? { galleryHeights.title(for: section) }
    private(set) var warmUpSlicesForTest: [Duration] = []
    private(set) var warmUpRunsForTest = 0
    private(set) var warmUpTurnForTest = 0
    private(set) var warmUpSliceTurnsForTest: [Int] = []
    private(set) var warmUpOverBudgetSlicesForTest: [(step: Int, cpu: Duration)] = []
    var hasWarmUpTouchObserverForTest: Bool { warmUpTouchObserver?.view != nil }
    var warmUpTouchObserverViewForTest: UIView? { warmUpTouchObserver?.view }
    static func warmUpTouchObserversForTest(in view: UIView) -> Int {
        view.gestureRecognizers?.reduce(0) { $0 + ($1 is WarmUpTouchObserver ? 1 : 0) } ?? 0
    }
    func simulateWindowTouchForTest(began: Bool) {
        syncWarmUpTouchObserver()
        warmUpTouchObserver?.simulateTouchForTest(began: began)
    }
    /// None left to read, none on its way.
    var tabAtEndForTest: Bool { !planning && (tabs[selectedTab].map { $0.loaded && !$0.loading && $0.next == nil } ?? false) }
    var pageReadsForTest: Int { pageTasks.count }

    /// Every change of what Info lists or holds open, for a test that waits for a state rather than for
    /// time.
    private var changeWaiters: [AsyncStream<Void>.Continuation] = []
    func changesForTest() -> (AsyncStream<Void>, AsyncStream<Void>.Continuation) {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        changeWaiters.append(continuation)
        return (stream, continuation)
    }
    private func changedForTest() {
        changeWaiters.removeAll { waiter in
            if case .terminated = waiter.yield() { return true }
            return false
        }
    }
    #endif
}

extension ChatInfoViewController: ChatGalleryGridLayoutDelegate {
    private nonisolated struct StatusSectionVersion: Hashable, Sendable {
        var count: Int
        var item: Item?
    }

    private nonisolated struct RowSectionVersion: Hashable, Sendable {
        var items: [Item]
        var compactHeader: Bool
        var headerText: ChatGalleryHeightCache.HeaderText?
        var leadingKey: Int
        var trailingKey: Int
    }

    func gridLayout(_ layout: ChatGalleryGridLayout, sectionKeyFor sectionIndex: Int) -> ChatGalleryGridLayout.SectionKey? {
        guard let section = dataSource?.sectionIdentifier(for: sectionIndex) else { return nil }
        let count = collectionView.numberOfItems(inSection: sectionIndex)
        switch section {
        case .pinned, .month, .tabs:
            return ChatGalleryGridLayout.SectionKey(id: section, version: count)
        case .status, .coverRow:
            let first = count > 0 ? dataSource.itemIdentifier(for: IndexPath(item: 0, section: sectionIndex)) : nil
            return ChatGalleryGridLayout.SectionKey(id: section, version: StatusSectionVersion(count: count, item: first))
        case .header, .group, .settings:
            let items = rowItems(in: sectionIndex, count: count)
            let margins = rowHorizontalInsets()
            let version = RowSectionVersion(
                items: items,
                compactHeader: section == .header && state.compactHeader,
                headerText: section == .header ? headerTextNow() : nil,
                leadingKey: Int((margins.leading * 100).rounded()),
                trailingKey: Int((margins.trailing * 100).rounded())
            )
            return ChatGalleryGridLayout.SectionKey(id: section, version: version)
        }
    }

    func gridLayout(_ layout: ChatGalleryGridLayout, specForSection sectionIndex: Int, width: CGFloat) -> ChatGalleryGridLayout.Spec {
        guard let section = dataSource?.sectionIdentifier(for: sectionIndex) else { return .empty }
        let count = collectionView.numberOfItems(inSection: sectionIndex)
        switch section {
        case .header:
            guard count > 0 else { return .empty }
            let margins = rowHorizontalInsets()
            lastRowMargins = margins
            let insets = NSDirectionalEdgeInsets(top: 0, leading: margins.leading, bottom: 0, trailing: margins.trailing)
            let heights = rowHeights(in: sectionIndex, count: count, width: width, insets: insets, headerText: headerTextNow())
            return .rows(heights: heights, card: false, separators: false, insets: insets)
        case .group, .settings:
            guard count > 0 else { return .empty }
            let margins = rowHorizontalInsets()
            lastRowMargins = margins
            let insets = NSDirectionalEdgeInsets(
                top: Spacing.m, leading: margins.leading, bottom: section == .settings ? Spacing.m : 0, trailing: margins.trailing
            )
            let heights = rowHeights(in: sectionIndex, count: count, width: width, insets: insets)
            let card = section == .group
            return .rows(heights: heights, card: card, separators: card, insets: insets)
        case .tabs:
            guard count > 0 else { return .empty }
            return .fixed(height: ChatGalleryTabsBar.height, insets: .zero)
        case .status, .coverRow:
            guard count > 0, let item = dataSource.itemIdentifier(for: IndexPath(item: 0, section: sectionIndex)) else {
                return .empty
            }
            let insets: NSDirectionalEdgeInsets = section == .status
                ? NSDirectionalEdgeInsets(top: Spacing.xl * 2, leading: Spacing.l, bottom: Spacing.xl * 2, trailing: Spacing.l)
                : NSDirectionalEdgeInsets(top: Spacing.s, leading: Spacing.l, bottom: Spacing.m, trailing: Spacing.l)
            let itemWidth = max(0, width - insets.leading - insets.trailing)
            let traits = traitCollection
            let height = galleryHeights.statusHeight(for: item, width: itemWidth, traits: traits) {
                statusSizingConfiguration(for: item, traits: traits)
            }
            return .fixed(height: height, insets: insets)
        case .pinned, .month:
            guard count > 0 else { return .empty }
            let columns = ChatGalleryRules.columns(forWidth: width)
            let rawSide: CGFloat = ChatGalleryRules.tileSide(forWidth: width, columns: columns)
            let side = max(1, rawSide)
            let gap = CGFloat(FixedChoices.messagesGalleryTileGap)
            let headerHeight = galleryHeights.headerHeight(for: section, width: width, traits: traitCollection)
            return .grid(count: count, side: side, columns: columns, gap: gap, headerHeight: headerHeight, bottomInset: Spacing.s)
        }
    }
}

/// Counts the touches in Info's window, sheet chrome included, so warm-up slices skip while a
/// finger is down. Never recognizes or interferes with any touch.
@MainActor
private final class WarmUpTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private(set) var activeTouches = 0
    private var trackedTouches = Set<ObjectIdentifier>()
    #if DEBUG
    private var simulatedTouchesForTest: [UITouch] = []
    #endif

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            trackedTouches.insert(ObjectIdentifier(touch))
        }
        activeTouches = trackedTouches.count
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        lift(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        lift(touches)
    }

    private func lift(_ touches: Set<UITouch>) {
        for touch in touches {
            trackedTouches.remove(ObjectIdentifier(touch))
        }
        activeTouches = trackedTouches.count
        // Back to possible for the next touch.
        if trackedTouches.isEmpty { state = .failed }
    }

    override func reset() {
        super.reset()
        trackedTouches.removeAll()
        activeTouches = 0
        #if DEBUG
        simulatedTouchesForTest.removeAll()
        #endif
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }

    #if DEBUG
    func simulateTouchForTest(began: Bool) {
        if began {
            let touch = UITouch()
            simulatedTouchesForTest.append(touch)
            touchesBegan([touch], with: UIEvent())
        } else if let touch = simulatedTouchesForTest.popLast() {
            touchesEnded([touch], with: UIEvent())
        }
    }
    #endif
}

/// Watches a tile's fade-out frame by frame, so the move and the fade-in start in the same
/// transaction on the frame it reaches 0.
@MainActor
private final class PinFadeWatcher: NSObject {
    private var displayLink: CADisplayLink?
    private var onTick: (@MainActor (CADisplayLink) -> Bool)?

    init(onTick: @escaping @MainActor (CADisplayLink) -> Bool) {
        self.onTick = onTick
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func invalidate() {
        displayLink?.invalidate()
        displayLink = nil
        onTick = nil
    }

    @objc private func tick() {
        guard let link = displayLink, let onTick else {
            invalidate()
            return
        }
        if onTick(link) {
            invalidate()
        }
    }
}

/// Resumes a waiting landing at most once: when every held action in flight has finished, or on the
/// next display frame.
@MainActor
private final class LandingHoldWaiter {
    let turns: Set<Int>
    private var continuation: CheckedContinuation<Void, Never>?
    private var frameWatcher: PinFadeWatcher?

    init(
        turns: Set<Int>,
        continuation: CheckedContinuation<Void, Never>,
        onBound: @escaping @MainActor (LandingHoldWaiter) -> Void
    ) {
        self.turns = turns
        self.continuation = continuation
        self.frameWatcher = nil
        self.frameWatcher = PinFadeWatcher { [weak self] _ in
            guard let self else { return true }
            onBound(self)
            return true
        }
    }

    @discardableResult
    func resume() -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        frameWatcher?.invalidate()
        frameWatcher = nil
        continuation.resume()
        return true
    }
}

/// One answer from the gate to a caller that waits: given once, and no when the action is dropped
/// without one.
private final class GateAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ChatGalleryItem?, Never>?

    init(_ continuation: CheckedContinuation<ChatGalleryItem?, Never>) { self.continuation = continuation }

    func give(_ item: ChatGalleryItem?) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: item)
    }

    deinit { continuation?.resume(returning: nil) }
}

/// What the viewer has been given, across its asks for more.
@MainActor
final class ViewerDelivered {
    var ids: Set<String>
    init(_ ids: Set<String>) { self.ids = ids }
    init(_ ids: some Sequence<String>) { self.ids = Set(ids) }
}

// MARK: - The tabs

/// Media | Links | Files, with the bar's hairline under it once pinned. A gallery of one kind has
/// nothing to switch: the bar is that kind's heading and takes no touch.
final class ChatGalleryTabsBar: UIView {
    static let height: CGFloat = 52
    var onPick: ((ChatGalleryTab) -> Void)?
    private(set) var tabs: [ChatGalleryTab] = ChatGalleryTab.allCases
    private let control = UISegmentedControl(items: ChatGalleryTab.allCases.map(MessagesWording.galleryTab))
    private let heading = UIListContentView(configuration: ChatInfoViewController.headerContent(title: nil, mediaLeading: false))
    var isHeadingForTest: Bool { !heading.isHidden && control.isHidden }
    private let hairline = UIView()
    private let ground = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        Paper.apply(to: ground)
        ground.alpha = 0
        addSubview(ground)
        control.selectedSegmentIndex = 0
        control.accessibilityIdentifier = "chat.gallery.tabs"
        control.addAction(UIAction { [weak self] _ in
            guard let self, self.tabs.indices.contains(self.control.selectedSegmentIndex) else { return }
            self.onPick?(self.tabs[self.control.selectedSegmentIndex])
        }, for: .valueChanged)
        // They stop at the largest standard size and show large on a long press (docs/ui-reference.md,
        // "Text inside fixed-height chrome").
        control.setTitleTextAttributes([.font: UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .systemFont(ofSize: 15, weight: .medium), maximumPointSize: 20
        )], for: .normal)
        control.showsLargeContentViewer = true
        control.addInteraction(UILargeContentViewerInteraction())
        addSubview(control)
        heading.isHidden = true
        heading.isUserInteractionEnabled = false
        heading.isAccessibilityElement = true
        heading.accessibilityTraits = .header
        heading.accessibilityIdentifier = "chat.gallery.heading"
        addSubview(heading)
        hairline.backgroundColor = Palette.paperHairline
        hairline.alpha = 0
        addSubview(hairline)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        ground.frame = bounds
        let inset = max(Spacing.l, safeAreaInsets.left + Spacing.xs)
        control.frame = CGRect(x: inset, y: (bounds.height - 36) / 2, width: bounds.width - inset * 2, height: 36)
        let headingHeight = min(bounds.height, heading.systemLayoutSizeFitting(
            CGSize(width: bounds.width - inset * 2, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height)
        heading.frame = CGRect(x: inset, y: bounds.height - headingHeight, width: bounds.width - inset * 2, height: headingHeight)
        hairline.frame = CGRect(x: 0, y: bounds.height - 0.5, width: bounds.width, height: 0.5)
    }

    /// The control draws 36 pt of the bar's 52: a touch above or below it lands on the segment under
    /// it.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled, !control.isHidden, bounds.contains(point) else { return nil }
        let inside = CGPoint(x: point.x, y: min(max(point.y, control.frame.minY + 1), control.frame.maxY - 1))
        return control.hitTest(convert(inside, to: control), with: event) ?? super.hitTest(point, with: event)
    }

    func select(_ tab: ChatGalleryTab) {
        guard let index = tabs.firstIndex(of: tab), control.selectedSegmentIndex != index else { return }
        control.selectedSegmentIndex = index
    }

    func show(_ shown: [ChatGalleryTab]) {
        guard shown != tabs, !shown.isEmpty else { return }
        let selected = tabs.indices.contains(control.selectedSegmentIndex) ? tabs[control.selectedSegmentIndex] : nil
        tabs = shown
        control.removeAllSegments()
        for (index, tab) in shown.enumerated() {
            control.insertSegment(withTitle: MessagesWording.galleryTab(tab), at: index, animated: false)
        }
        control.selectedSegmentIndex = selected.flatMap { shown.firstIndex(of: $0) } ?? 0
        let single = shown.count == 1
        control.isHidden = single
        heading.isHidden = !single
        heading.configuration = ChatInfoViewController.headerContent(title: single ? MessagesWording.galleryTab(shown[0]) : nil, mediaLeading: false)
        heading.accessibilityLabel = single ? MessagesWording.galleryTab(shown[0]) : nil
        setNeedsLayout()
    }

    func setStuck(_ stuck: Bool) {
        let alpha: CGFloat = stuck ? 1 : 0
        guard ground.alpha != alpha else { return }
        ground.alpha = alpha
        hairline.alpha = alpha
    }
}

// MARK: - A tile

/// The chat's own tile (`ChatMediaTile`, compact), with the pin's mark on a scrim so it reads on
/// any picture.
final class ChatGalleryTileCell: UICollectionViewCell {
    private static let pinImage = UIImage(
        systemName: "pin.fill",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
    )

    private struct AccessibilityInfo {
        var date: Date
        var senderName: String
        var isOwn: Bool
        var kind: ChatMedia.Kind
        var durationSeconds: Double?
    }

    let tile = ChatMediaTile()
    private var pinPlate: UIView?
    private var pinGlyph: UIImageView?
    private var media: ChatMedia?
    private var accessibilityInfo: AccessibilityInfo?
    private var ring: ChatProgressRing?

    override init(frame: CGRect) {
        super.init(frame: frame)
        tile.isCompact = true
        contentView.addSubview(tile)
        isAccessibilityElement = true
        accessibilityTraits = [.button, .image]
        accessibilityIdentifier = "chat.gallery.tile"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var accessibilityLabel: String? {
        get {
            guard let info = accessibilityInfo else { return super.accessibilityLabel }
            let date = DateFormatter.localizedString(from: info.date, dateStyle: .medium, timeStyle: .none)
            let sender = info.isOwn ? MessagesWording.youName : info.senderName
            return info.kind == .video
                ? MessagesWording.galleryVideo(from: sender, date: date, length: info.durationSeconds.map(MessagesWording.duration) ?? "")
                : MessagesWording.galleryPhoto(from: sender, date: date)
        }
        set {
            super.accessibilityLabel = newValue
        }
    }

    func show(_ item: ChatGalleryItem, media: ChatMedia, pictures: ChatMediaPictures, hidden: Bool, transfer: Double?) {
        cancelled = false
        self.media = media
        tile.show(media, pictures: pictures, radius: 0)
        tile.isHidden = hidden
        if !hidden && media.state == .loading {
            ensureRing().isHidden = false
            setTransfer(transfer)
        } else {
            ring?.isHidden = true
        }
        accessibilityInfo = AccessibilityInfo(
            date: item.date,
            senderName: item.sender.name,
            isOwn: item.isOwn,
            kind: media.kind,
            durationSeconds: media.durationSeconds
        )
        showPinned(item.isPinned)
    }

    func showPinned(_ pinned: Bool) {
        if pinned {
            ensurePinPlate().isHidden = false
        } else {
            pinPlate?.isHidden = true
        }
        accessibilityValue = [
            pinned ? MessagesWording.pinned : nil,
            media?.state == .remote ? MessagesWording.tapToLoad : media?.state == .unavailable ? MessagesWording.noLongerAvailable : nil,
        ].compactMap { $0 }.joined(separator: ", ")
    }

    #if DEBUG
    var pinPlateVisibleForTest: Bool { pinPlate.map { !$0.isHidden } ?? false }
    #endif

    /// The picture's load was cancelled as the tile left the screen: shown again, it is asked for
    /// again.
    private(set) var cancelled = false

    func cancel(_ pictures: ChatMediaPictures) {
        cancelled = true
        if let media { pictures.cancel(media) }
    }

    /// 0 to 1; nil while it starts (a short arc turns).
    func setTransfer(_ fraction: Double?) {
        guard let ring, !ring.isHidden else { return }
        ring.set(fraction)
    }

    private func ensurePinPlate() -> UIView {
        if let pinPlate { return pinPlate }
        let plate = UIView()
        plate.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        plate.isUserInteractionEnabled = false
        let glyph = UIImageView(image: Self.pinImage)
        glyph.tintColor = .white
        glyph.contentMode = .center
        plate.addSubview(glyph)
        contentView.addSubview(plate)
        pinPlate = plate
        pinGlyph = glyph
        layoutPinPlate()
        return plate
    }

    private func ensureRing() -> ChatProgressRing {
        if let ring { return ring }
        let ring = ChatProgressRing()
        ring.isHidden = true
        if let pinPlate {
            contentView.insertSubview(ring, belowSubview: pinPlate)
        } else {
            contentView.addSubview(ring)
        }
        self.ring = ring
        layoutRing()
        return ring
    }

    private func layoutPinPlate() {
        guard let pinPlate else { return }
        let side: CGFloat = 20
        pinPlate.frame = CGRect(x: contentView.bounds.maxX - side - 6, y: 6, width: side, height: side)
        pinPlate.layer.cornerRadius = side / 2
        pinGlyph?.frame = pinPlate.bounds
    }

    private func layoutRing() {
        guard let ring else { return }
        // As the chat's play plate: a third of the tile, 44 pt at most.
        let ringSide = min(44, contentView.bounds.width * 0.36)
        ring.frame = CGRect(
            x: contentView.bounds.midX - ringSide / 2,
            y: contentView.bounds.midY - ringSide / 2,
            width: ringSide,
            height: ringSide
        )
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        tile.frame = contentView.bounds
        layoutPinPlate()
        layoutRing()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        tile.isHidden = false
        ring?.isHidden = true
        pinPlate?.isHidden = true
        accessibilityInfo = nil
        media = nil
        alpha = 1
    }
}

// MARK: - The cover

/// Show All for what the visit covers in a tab, telling nothing of what is behind it (no count, no
/// picture). It fills a tab where nothing shows, else it is one row above the items.
struct ChatGalleryCoverView: View {
    var fills: Bool
    var showAll: () -> Void

    var body: some View {
        Group {
            if fills {
                VStack(spacing: Spacing.m) {
                    eye.font(.title)
                    button
                }
                .frame(maxWidth: .infinity)
            } else {
                HStack(spacing: Spacing.m) {
                    eye.font(.body)
                    Spacer(minLength: Spacing.s)
                    button
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.gallery.cover")
    }

    private var eye: some View {
        Image(systemName: "eye.slash")
            .foregroundStyle(Style.inkSecondary)
            .accessibilityHidden(true)
    }

    private var button: some View {
        Button(action: showAll) { Text(MessagesWording.showAll).font(.headline).padding(.horizontal, Spacing.m) }
            .passportMainButton()
            .accessibilityIdentifier("chat.gallery.showAll")
    }
}

// MARK: - Measured heights

/// Measured heights for the section headers, `.status` and `.coverRow` items and Info's rows,
/// cached by text or item, width and text size, so no layout depends on an estimate during a
/// landing.
@MainActor
final class ChatGalleryHeightCache {
    nonisolated struct HeaderText: Hashable, Sendable {
        var title: String
        var subtitle: String?
    }

    nonisolated enum Kind: Hashable, Sendable {
        case header(String)
        case status(ChatInfoViewController.Item)
        case row(ChatInfoViewController.Item, compactHeader: Bool, headerText: HeaderText?)
    }

    nonisolated struct Key: Hashable, Sendable {
        var kind: Kind
        var widthKey: Int
        var category: UIContentSizeCategory
    }

    private var heights: [Key: CGFloat] = [:]
    private var sectionTitles: [ChatInfoViewController.Section: String] = [:]
    private let headerSizingCell = UICollectionViewListCell()

    #if DEBUG
    var countForTest: Int { heights.count }
    #endif

    func invalidate() {
        heights.removeAll()
        sectionTitles.removeAll()
        headerSizingCell.contentConfiguration = nil
    }

    func title(for section: ChatInfoViewController.Section) -> String? {
        if let cached = sectionTitles[section] { return cached }
        guard let value = ChatInfoViewController.title(of: section) else { return nil }
        if sectionTitles.count >= FixedChoices.messagesGalleryHeightCacheLimit {
            sectionTitles.removeAll(keepingCapacity: true)
        }
        sectionTitles[section] = value
        return value
    }

    func headerHeight(for section: ChatInfoViewController.Section, width: CGFloat, traits: UITraitCollection) -> CGFloat {
        guard width > 0 else { return 1 }
        let title = title(for: section) ?? ""
        let key = Key(kind: .header(title), widthKey: Self.widthKey(width), category: traits.preferredContentSizeCategory)
        if let cached = heights[key] { return cached }
        let measured = measureHeader(title: title, width: width, traits: traits)
        if heights.count >= FixedChoices.messagesGalleryHeightCacheLimit {
            heights.removeAll(keepingCapacity: true)
        }
        heights[key] = measured
        return measured
    }

    func statusHeight(
        for item: ChatInfoViewController.Item,
        width: CGFloat,
        traits: UITraitCollection,
        content: () -> any UIContentConfiguration
    ) -> CGFloat {
        guard width > 0 else { return 1 }
        let key = Key(kind: .status(item), widthKey: Self.widthKey(width), category: traits.preferredContentSizeCategory)
        if let cached = heights[key] { return cached }
        let measured = measureStatus(width: width, traits: traits, content: content)
        if heights.count >= FixedChoices.messagesGalleryHeightCacheLimit {
            heights.removeAll(keepingCapacity: true)
        }
        heights[key] = measured
        return measured
    }

    func rowHeight(
        for item: ChatInfoViewController.Item,
        compactHeader: Bool,
        headerText: HeaderText? = nil,
        width: CGFloat,
        traits: UITraitCollection,
        minimumHeight: CGFloat = 1,
        content: () -> any UIContentConfiguration
    ) -> CGFloat {
        guard width > 0 else { return max(1, minimumHeight) }
        let key = Key(
            kind: .row(
                item,
                compactHeader: item == .header && compactHeader,
                headerText: item == .header ? headerText : nil
            ),
            widthKey: Self.widthKey(width),
            category: traits.preferredContentSizeCategory
        )
        if let cached = heights[key] { return cached }
        let measured = max(minimumHeight, measureRow(width: width, traits: traits, content: content))
        if heights.count >= FixedChoices.messagesGalleryHeightCacheLimit {
            heights.removeAll(keepingCapacity: true)
        }
        heights[key] = measured
        return measured
    }

    private static func widthKey(_ width: CGFloat) -> Int {
        Int((width * 100).rounded())
    }

    private func measureHeader(title: String, width: CGFloat, traits: UITraitCollection) -> CGFloat {
        let cell = headerSizingCell
        Self.applyTraits(traits, to: cell)
        cell.updateTraitsIfNeeded()
        var measured: CGFloat = 0
        traits.performAsCurrent {
            let content = ChatInfoViewController.headerContent(title: title, mediaLeading: true)
            cell.contentConfiguration = content.updated(for: cell.configurationState)
            cell.backgroundConfiguration = .clear()
            cell.updateTraitsIfNeeded()
            cell.bounds = CGRect(x: 0, y: 0, width: width, height: UIView.layoutFittingCompressedSize.height)
            let size = cell.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            measured = size.height
        }
        return max(1, ceil(measured))
    }

    private func measureStatus(
        width: CGFloat,
        traits: UITraitCollection,
        content: () -> any UIContentConfiguration
    ) -> CGFloat {
        let cell = UICollectionViewCell()
        Self.applyTraits(traits, to: cell)
        cell.updateTraitsIfNeeded()
        var measured: CGFloat = 0
        traits.performAsCurrent {
            cell.contentConfiguration = content()
            cell.updateTraitsIfNeeded()
            cell.bounds = CGRect(x: 0, y: 0, width: width, height: UIView.layoutFittingCompressedSize.height)
            let size = cell.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            measured = size.height
        }
        return max(1, ceil(measured))
    }

    private func measureRow(
        width: CGFloat,
        traits: UITraitCollection,
        content: () -> any UIContentConfiguration
    ) -> CGFloat {
        let cell = UICollectionViewListCell()
        Self.applyTraits(traits, to: cell)
        cell.updateTraitsIfNeeded()
        var measured: CGFloat = 0
        traits.performAsCurrent {
            cell.contentConfiguration = content()
            cell.backgroundConfiguration = .clear()
            cell.updateTraitsIfNeeded()
            cell.bounds = CGRect(x: 0, y: 0, width: width, height: UIView.layoutFittingCompressedSize.height)
            let size = cell.systemLayoutSizeFitting(
                CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required,
                verticalFittingPriority: .fittingSizeLevel
            )
            measured = size.height
        }
        return max(1, ceil(measured))
    }

    private static func applyTraits(_ traits: UITraitCollection, to view: UIView) {
        if traits.preferredContentSizeCategory != .unspecified {
            view.traitOverrides.preferredContentSizeCategory = traits.preferredContentSizeCategory
        } else {
            view.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
        }
        if traits.horizontalSizeClass != .unspecified {
            view.traitOverrides.horizontalSizeClass = traits.horizontalSizeClass
        } else {
            view.traitOverrides.remove(UITraitHorizontalSizeClass.self)
        }
        if traits.verticalSizeClass != .unspecified {
            view.traitOverrides.verticalSizeClass = traits.verticalSizeClass
        } else {
            view.traitOverrides.remove(UITraitVerticalSizeClass.self)
        }
        if traits.displayScale > 0 {
            view.traitOverrides.displayScale = traits.displayScale
        } else {
            view.traitOverrides.remove(UITraitDisplayScale.self)
        }
        if traits.layoutDirection != .unspecified {
            view.traitOverrides.layoutDirection = traits.layoutDirection
        } else {
            view.traitOverrides.remove(UITraitLayoutDirection.self)
        }
        if traits.legibilityWeight != .unspecified {
            view.traitOverrides.legibilityWeight = traits.legibilityWeight
        } else {
            view.traitOverrides.remove(UITraitLegibilityWeight.self)
        }
        if traits.userInterfaceIdiom != .unspecified {
            view.traitOverrides.userInterfaceIdiom = traits.userInterfaceIdiom
        } else {
            view.traitOverrides.remove(UITraitUserInterfaceIdiom.self)
        }
        if traits.userInterfaceStyle != .unspecified {
            view.traitOverrides.userInterfaceStyle = traits.userInterfaceStyle
        } else {
            view.traitOverrides.remove(UITraitUserInterfaceStyle.self)
        }
        if traits.accessibilityContrast != .unspecified {
            view.traitOverrides.accessibilityContrast = traits.accessibilityContrast
        } else {
            view.traitOverrides.remove(UITraitAccessibilityContrast.self)
        }
    }
}
#endif

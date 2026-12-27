#if os(iOS)
import AVFoundation
import BrowserCore
import DesignSystem
import os
import PerfSignposts
import UIKit

/// One photo or video the viewer pages through, with who sent it and when.
nonisolated struct MediaViewerItem: Hashable, Sendable {
    var media: ChatMedia
    var message: UUID
    var sender: String
    var date: Date
    /// From a hidden message shown in this visit: its video never goes to picture in picture,
    /// which would outlive the visit (docs/state-rules.md, "Messages: hidden messages").
    var isHidden = false
    /// Picked and not sent yet (the composer's tray): nobody sent it, and it is in the person's
    /// photos already, so the viewer has no title, no Save and no Share (docs/state-rules.md).
    var isPicked = false
}

/// Where the viewer zooms from and back to: the conversation's bubbles.
@MainActor
protocol MediaViewerSource: AnyObject {
    /// The tile showing `item` now, when it is on screen.
    func viewerTile(for item: MediaViewerItem) -> ChatMediaTile?
    /// Hides `item`'s tile while the viewer owns its picture (nil shows every tile again).
    func viewerHide(_ item: MediaViewerItem?)
    /// Where `item`'s file is now. An own photo or video on its way is made smaller first, and its
    /// smaller file takes the picked one's place: a path from the opening can be gone by the tap.
    func viewerFile(for item: MediaViewerItem) -> URL?
    /// The conversation's own chrome (header, composer) leaves while the viewer's shows: two
    /// sets of controls never show at once (ui-motion §4.1, step 4).
    func viewerSetChrome(visible: Bool)
}

/// The full-screen viewer (owner, 2026-12-07: "full screen carousel etc."): a photo zooms out of
/// its bubble (ui-motion §4.1), pages sideways through the conversation's photos and videos,
/// pinches and double-taps to zoom, and a swipe down shrinks it back into its bubble. Share and
/// Save (add-only photo access) in its chrome; a video plays in its page, with one row of controls.
final class MediaViewerController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UIGestureRecognizerDelegate {
    private var items: [MediaViewerItem]
    /// The photos and videos the viewer can page to, by media id, kept as its items change (the
    /// gallery's lease asks it at each landing; review code-15).
    private(set) var mediaIDs: Set<String> = []
    private(set) var index: Int
    /// The message of the photo or video on screen.
    var currentMessage: UUID? { items.indices.contains(index) ? items[index].message : nil }
    /// Every message the viewer can page to.
    var messages: Set<UUID> { Set(items.map(\.message)) }
    /// More items after the last, read as the paging nears the end (the gallery's pages); nil
    /// when the list is whole (the conversation's). It answers nil at the end of the list, and
    /// may answer none for now (the next swipe near the end asks again).
    var loadMore: (() async -> [MediaViewerItem]?)?
    /// The gallery's gate for what leaves Plain (Save, Share): it holds them while the gallery
    /// reads a change and refuses a photo gone or covered meanwhile (review code-10). Nil in the
    /// conversation, whose list is the chat's own.
    var gate: (@MainActor (MediaViewerItem) async -> Bool)?
    /// Where the opening flight starts, in the window, when the source moves as the viewer opens
    /// (the tray, as the keyboard goes); nil: from the source's tile.
    var origin: CGRect?
    /// Called once it closed by itself (never when it was taken down).
    var onClosed: (() -> Void)?
    /// Called right before that takes it off the screen.
    var onLeaving: (() -> Void)?
    /// The keyboard leaves as the viewer opens. UIKit takes it away with a presentation, in one
    /// frame when that is not animated: this one is, by a transition that shows the viewer at once
    /// and only says how long the keyboard has. Upright only: on its side UIKit still cuts it.
    var keyboardGoes = false {
        didSet { transitioningDelegate = keyboardGoes ? keyboardSlide : nil }
    }
    var showsPicked: Bool { items.first?.isPicked == true }
    private let keyboardSlide = KeyboardSlide()
    /// Taken away by `closeNow`: a flight back that was under way touches nothing more.
    private var goneAtOnce = false
    private var closedAtOnce: (() -> Void)?
    private var loadingMore = false
    private weak var source: (any MediaViewerSource)?
    private let pictures: ChatMediaPictures

    private let backdrop = UIView()
    private let layout = UICollectionViewFlowLayout()
    private lazy var pages = UICollectionView(frame: .zero, collectionViewLayout: layout)
    private let topBar = UIView()
    private let closeButton = ViewerButton(symbol: Glyph.close.rawValue, label: MessagesWording.close, identifier: "viewer.close")
    private let shareButton = ViewerButton(symbol: Glyph.share.rawValue, label: MessagesWording.share, identifier: "viewer.share")
    private let saveButton = ViewerButton(symbol: Glyph.save.rawValue, label: MessagesWording.save, identifier: "viewer.save")
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private lazy var titles = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
    private let pageGap: CGFloat = 20
    private var chromeHidden = false
    /// A playing video's controls, at the foot: they show and hide with the top bar.
    /// Made at the first Play: opening a photo pays nothing for it.
    private var videoRow: VideoRow?
    private var videoRowWidth: NSLayoutConstraint?
    private lazy var titleMiddle = titles.centerXAnchor.constraint(equalTo: topBar.centerXAnchor)
    /// Hides the chrome a while after the last touch, as long as a video plays.
    private var chromeLeaves: Task<Void, Never>?
    private var didOpen = false
    private var closing = false
    /// The opening flight owns the picture until it rests: a Close or a swipe meanwhile waits for
    /// it (a tap's flight is 0.3 s), so two moves never fight over one picture.
    private var opening = false
    private var closeWhenOpen = false
    private var silenced = false
    private var videoRuns = false
    /// The page whose video is open: stopped however the viewer goes, on screen or not.
    private var playingPage: MediaViewerPage?
    private let dismissPan = UIPanGestureRecognizer()
    private var dragLatched = false
    private var openInterval: OSSignpostIntervalState?

    init(items: [MediaViewerItem], index: Int, source: any MediaViewerSource, pictures: ChatMediaPictures, mediaIDs: Set<String>? = nil) {
        self.items = items
        self.mediaIDs = mediaIDs ?? Set(items.map(\.media.id))
        self.index = min(max(0, index), max(0, items.count - 1))
        self.source = source
        self.pictures = pictures
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var prefersStatusBarHidden: Bool { chromeHidden }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    #if DEBUG
    /// Reports exclusive main-thread CPU spent in each opening phase of the viewer
    /// (`viewDidLoad`, `viewWillAppear`, first `viewDidLayoutSubviews`, first
    /// `collectionView(_:cellForItemAt:)`). Nested phases pause the enclosing phase so summing
    /// reported durations never double-counts.
    var onOpenPhaseCPUForTest: (@MainActor (_ phase: String, _ cpu: Duration) -> Void)?
    private var openPhaseStackForTest: [(phase: String, started: Duration, accumulated: Duration)] = []
    private var measuredViewWillAppearForTest = false
    private var measuredFirstLayoutForTest = false
    private var measuredFirstCellForTest = false

    private nonisolated static func threadCPUForTest() -> Duration {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return .seconds(time.tv_sec) + .nanoseconds(time.tv_nsec)
    }

    private func beginOpenPhaseForTest(_ phase: String) -> Bool {
        guard onOpenPhaseCPUForTest != nil else { return false }
        let now = Self.threadCPUForTest()
        if !openPhaseStackForTest.isEmpty {
            let last = openPhaseStackForTest.count - 1
            openPhaseStackForTest[last].accumulated += now - openPhaseStackForTest[last].started
        }
        openPhaseStackForTest.append((phase: phase, started: now, accumulated: .zero))
        return true
    }

    private func endOpenPhaseForTest(_ active: Bool) {
        guard active, let finished = openPhaseStackForTest.popLast() else { return }
        let now = Self.threadCPUForTest()
        let elapsed = finished.accumulated + (now - finished.started)
        if !openPhaseStackForTest.isEmpty {
            openPhaseStackForTest[openPhaseStackForTest.count - 1].started = now
        }
        onOpenPhaseCPUForTest?(finished.phase, elapsed)
    }
    #endif

    override func viewDidLoad() {
        #if DEBUG
        let openPhaseActive = beginOpenPhaseForTest("viewDidLoad")
        defer { endOpenPhaseForTest(openPhaseActive) }
        #endif
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "viewer"
        view.accessibilityViewIsModal = true
        Paper.apply(to: backdrop)
        backdrop.alpha = 0
        view.addSubview(backdrop)

        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = pageGap
        layout.minimumInteritemSpacing = 0
        pages.isPagingEnabled = true
        // A list read a page at a time: a swipe against its end asks again even with one page.
        pages.alwaysBounceHorizontal = loadMore != nil
        pages.showsHorizontalScrollIndicator = false
        pages.backgroundColor = .clear
        pages.contentInsetAdjustmentBehavior = .never
        pages.dataSource = self
        pages.delegate = self
        pages.register(MediaViewerPage.self, forCellWithReuseIdentifier: "page")
        pages.alpha = 0
        pages.accessibilityIdentifier = "viewer.pages"
        view.addSubview(pages)

        titleLabel.font = MessagesDesign.font(.subheadline, weight: .semibold)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Palette.ink
        titleLabel.textAlignment = .center
        detailLabel.font = .preferredFont(forTextStyle: .caption1)
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = Palette.inkSecondary
        detailLabel.textAlignment = .center
        titles.axis = .vertical
        titles.spacing = 1
        titles.isAccessibilityElement = true
        titles.accessibilityTraits = .header
        // On a plate, as the buttons beside it: read over any picture, in light and dark.
        LargeContent.show(titles, title: nil, image: nil)
        titles.isLayoutMarginsRelativeArrangement = true
        titles.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14)
        titles.backgroundColor = Palette.paperCard
        titles.layer.cornerCurve = .continuous
        titles.layer.cornerRadius = Metrics.tapTarget / 2
        titles.layer.borderWidth = 0.5
        let rim = { [weak titles = titles] (traits: UITraitCollection) in
            titles?.layer.borderColor = Palette.paperHairline.resolvedColor(with: traits).cgColor
        }
        rim(traitCollection)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (viewer: MediaViewerController, _) in rim(viewer.traitCollection) }
        let trailing = UIStackView(arrangedSubviews: [saveButton, shareButton])
        trailing.spacing = Spacing.s
        trailing.isHidden = showsPicked
        titles.isHidden = showsPicked
        for view in [closeButton, titles, trailing] {
            view.translatesAutoresizingMaskIntoConstraints = false
            topBar.addSubview(view)
        }
        topBar.translatesAutoresizingMaskIntoConstraints = false
        // One bar's height, whatever the text size: past this a held finger shows it large, as on
        // the system's bars.
        topBar.maximumContentSizeCategory = .extraExtraLarge
        topBar.alpha = 0
        view.addSubview(topBar)
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.m),
            topBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.m),
            topBar.heightAnchor.constraint(equalToConstant: 52),
            closeButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            closeButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            trailing.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            titleMiddle,
            titles.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            titles.leadingAnchor.constraint(greaterThanOrEqualTo: closeButton.trailingAnchor, constant: Spacing.s),
            titles.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -Spacing.s),
        ])
        for name in [UIAccessibility.voiceOverStatusDidChangeNotification, UIAccessibility.switchControlStatusDidChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(assistanceChanged), name: name, object: nil)
        }
        closeButton.addAction(UIAction { [weak self] _ in self?.close() }, for: .primaryActionTriggered)
        shareButton.addAction(UIAction { [weak self] _ in self?.share() }, for: .primaryActionTriggered)
        saveButton.addAction(UIAction { [weak self] _ in self?.save() }, for: .primaryActionTriggered)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.delegate = self
        view.addGestureRecognizer(tap)
        dismissPan.addTarget(self, action: #selector(panned(_:)))
        dismissPan.delegate = self
        view.addGestureRecognizer(dismissPan)
        updateTitle()
    }

    #if DEBUG
    override func viewWillAppear(_ animated: Bool) {
        let shouldMeasure = !measuredViewWillAppearForTest
        if shouldMeasure { measuredViewWillAppearForTest = true }
        let openPhaseActive = shouldMeasure ? beginOpenPhaseForTest("viewWillAppear") : false
        defer { endOpenPhaseForTest(openPhaseActive) }
        super.viewWillAppear(animated)
    }
    #endif

    override func viewDidLayoutSubviews() {
        #if DEBUG
        let shouldMeasure = !measuredFirstLayoutForTest && view.bounds.width > 0 && view.bounds.height > 0
        if shouldMeasure { measuredFirstLayoutForTest = true }
        let openPhaseActive = shouldMeasure ? beginOpenPhaseForTest("viewDidLayoutSubviews") : false
        defer { endOpenPhaseForTest(openPhaseActive) }
        #endif
        super.viewDidLayoutSubviews()
        backdrop.frame = view.bounds
        centreChrome()
        // Pages a gap apart: the scroll view is the gap wider than the screen.
        let frame = CGRect(x: 0, y: 0, width: view.bounds.width + pageGap, height: view.bounds.height)
        guard pages.frame != frame else { return }
        placingPages = true
        defer { placingPages = false }
        let turned = pages.frame.width > 0
        pages.frame = frame
        layout.itemSize = view.bounds.size
        layout.sectionInset = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: pageGap)
        layout.minimumLineSpacing = pageGap
        layout.invalidateLayout()
        // A turn to the side: at its place before the cells are laid out. At the old offset another
        // page showed for a moment, the playing one was reused, and its video stopped.
        if turned { pages.contentOffset.x = CGFloat(index) * frame.width }
        pages.layoutIfNeeded()
        pages.contentOffset.x = CGFloat(index) * frame.width
        // Back on `index` (a rotation mid-swipe): the title names it again.
        if titled != nil, titled != index { updateTitle() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didOpen else { return }
        didOpen = true
        // Covered while UIKit still presented it (`closeNow`): it goes now.
        guard !closing else {
            goWhenStill()
            return
        }
        zoomIn()
        loadMoreIfNear()
    }

    private func goWhenStill() {
        DispatchQueue.main.async { [self] in
            // Its presentation may still be ending.
            guard !isBeingPresented, transitionCoordinator == nil else { return goWhenStill() }
            presentingViewController?.dismiss(animated: false)
            closedAtOnce?()
            closedAtOnce = nil
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Taken down from outside (another chat opened): no close of its own ran.
        guard isBeingDismissed || presentingViewController == nil else { return }
        chromeLeaves?.cancel()
        playingPage?.stop()
        guard !closing else { return }
        // The chat may still be the one shown (a notification of its own): its controls are back.
        closing = true
        source?.viewerSetChrome(visible: true)
        source?.viewerHide(nil)
    }

    /// VoiceOver or Switch Control came on: the controls are there for it, and stay.
    @objc private func assistanceChanged() {
        if UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning { showChrome(true) }
        stayAWhile()
    }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    // MARK: Opening and closing (matched geometry, ui-motion §4.1)

    private var page: MediaViewerPage? { pages.cellForItem(at: IndexPath(item: index, section: 0)) as? MediaViewerPage }
    /// `item`'s file as it is now (`MediaViewerSource.viewerFile`), else as it was at the opening.
    func file(of item: MediaViewerItem) -> URL? { source?.viewerFile(for: item) ?? item.media.file }
    private var current: MediaViewerItem? { items.indices.contains(index) ? items[index] : nil }
    /// The item the title names: Save and Share act on it, so mid-swipe they act on what the
    /// title says (Codex review).
    private var shown: MediaViewerItem? {
        let at = titled ?? index
        return items.indices.contains(at) ? items[at] : current
    }

    private func zoomIn() {
        opening = true
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesViewerOpen)
        let item = current
        let tile = item.flatMap { source?.viewerTile(for: $0) }
        let image = tile?.imageView.image
        let end = { [weak self] in
            guard let self else { return }
            if let openInterval { Signposts.signposter.endInterval(Signposts.messagesViewerOpen, openInterval) }
            self.openInterval = nil
            self.opening = false
            if self.closeWhenOpen { return self.close() }
            // Covered during the flight: nothing starts any more.
            guard !self.closing, !self.silenced else { return }
            // Opened by a tap on a video: it plays (Messages' way), once, not when paged to.
            if item?.media.kind == .video { self.page?.play() }
            UIAccessibility.post(notification: .screenChanged, argument: self.pages)
        }
        guard !Motion.prefersCrossfade, let tile, let image, let item else {
            // Reduce Motion, or nothing on screen to come from: a crossfade in place.
            source?.viewerSetChrome(visible: false)
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: {
                self.backdrop.alpha = 1
                self.pages.alpha = 1
                self.chromeAlpha = 1
            }, completion: { _ in end() })
            return
        }
        let start = origin.map { view.convert($0, from: nil) } ?? tile.convert(tile.bounds, to: view)
        let flight = UIImageView(image: image)
        flight.contentMode = .scaleAspectFill
        flight.clipsToBounds = true
        flight.layer.cornerCurve = .continuous
        flight.layer.cornerRadius = tile.layer.cornerRadius
        flight.frame = start
        view.insertSubview(flight, belowSubview: topBar)
        source?.viewerHide(item)
        let target = Self.fit(aspect: item.media.aspect, in: view.bounds)
        // The backdrop over the first part of the travel; the chrome once it is nearly home.
        let spring = Motion.zoomSpring
        UIView.animate(withDuration: spring.duration * 0.6) { self.backdrop.alpha = 1 }
        source?.viewerSetChrome(visible: false)
        UIView.animate(Motion.galleryChromeArrive) { self.chromeAlpha = 1 }
        UIView.animate(springDuration: spring.duration, bounce: spring.bounce, options: [.beginFromCurrentState, .allowUserInteraction]) {
            flight.frame = target
            flight.layer.cornerRadius = 0
        } completion: { _ in
            // At rest the live page takes the flight's place in the same frame, and the bubble
            // under the opaque viewer shows again (the carousel may page away from it).
            self.pages.alpha = 1
            flight.removeFromSuperview()
            self.source?.viewerHide(nil)
            end()
        }
    }

    /// Gone at once, with nothing flying back (its message covered): playback stops, the
    /// conversation's chrome and the source tile come back.
    /// Stops every page at once (their decodes and playback), before the close that follows when
    /// UIKit allows it (the gallery's lease, revoked during a transition).
    func silenceNow() {
        silenced = true
        for case let page as MediaViewerPage in pages.visibleCells { page.silence() }
        loadMore = nil
    }

    func closeNow(then closed: (() -> Void)? = nil) {
        let page = pages.cellForItem(at: IndexPath(item: index, section: 0)) as? MediaViewerPage
        page?.stop()
        goneAtOnce = true
        view.layer.removeAllAnimations()
        view.alpha = 0
        source?.viewerSetChrome(visible: true)
        source?.viewerHide(nil)
        closing = true
        // UIKit drops a dismissal while its own transition presents the viewer: unseen until then,
        // it goes as it appears.
        if keyboardGoes, !didOpen {
            closedAtOnce = closed
            return
        }
        if let presenter = presentingViewController {
            presenter.dismiss(animated: false, completion: closed)
        } else {
            presentedViewController?.dismiss(animated: false)
            closed?()
        }
    }

    /// Back into the bubble it came from (or, if that is off screen, shrinking away in place).
    func close(velocity: CGFloat = 0) {
        if opening {
            closeWhenOpen = true
            return
        }
        guard !closing else { return }
        closing = true
        let interval = Signposts.signposter.beginInterval(Signposts.messagesViewerClose)
        let item = current
        let page = pages.cellForItem(at: IndexPath(item: index, section: 0)) as? MediaViewerPage
        chromeLeaves?.cancel()
        // The frame on screen is the one that goes back; its controls leave with the top bar.
        let video = page?.freeze()
        if video != nil {
            playingPage = nil
            videoRow?.isUserInteractionEnabled = false
        }
        let tile = item.flatMap { source?.viewerTile(for: $0) }
        // The conversation's chrome comes back as the viewer's goes.
        source?.viewerSetChrome(visible: true)
        let finish = { [weak self] in
            guard let self else { return }
            Signposts.signposter.endInterval(Signposts.messagesViewerClose, interval)
            // The conversation may show another viewer by now.
            guard !self.goneAtOnce else { return }
            self.source?.viewerHide(nil)
            self.onLeaving?()
            self.dismiss(animated: false, completion: self.onClosed)
        }
        let image = page?.image ?? tile?.imageView.image
        guard !Motion.prefersCrossfade, let page, video != nil || image != nil else {
            UIView.animate(withDuration: Motion.crossfadeDuration, animations: {
                self.view.alpha = 0
            }, completion: { _ in finish() })
            return
        }
        let start = page.shownFrame(in: view)
        let film = video.map { VideoFlight($0, from: start) }
        let flight = film ?? UIImageView(image: image)
        flight.contentMode = .scaleAspectFill
        flight.clipsToBounds = true
        flight.layer.cornerCurve = .continuous
        flight.frame = start
        view.insertSubview(flight, belowSubview: topBar)
        pages.alpha = 0
        UIView.animate(Motion.galleryChromeLeave) { self.chromeAlpha = 0 }
        let spring = Motion.zoomSpring
        UIView.animate(withDuration: spring.duration * 0.6) { self.backdrop.alpha = 0 }
        if let tile, let item, tile.window != nil {
            source?.viewerHide(item)
            let target = tile.convert(tile.bounds, to: view)
            let land = {
                if let film { film.go(to: target) } else { flight.frame = target }
                flight.layer.cornerRadius = tile.layer.cornerRadius
            }
            let done = {
                // A video's frame gives way below.
                guard film == nil else { return }
                flight.removeFromSuperview()
                finish()
            }
            if film != nil {
                // Home once the spring's time is up (it settles unseen after that): the tile is
                // there again, and the frame fades off its first picture and its play sign.
                DispatchQueue.main.asyncAfter(deadline: .now() + spring.duration) {
                    guard !self.goneAtOnce else { return finish() }
                    self.source?.viewerHide(nil)
                    UIView.animate(withDuration: Motion.crossfadeDuration, animations: { flight.alpha = 0 }, completion: { _ in
                        flight.removeFromSuperview()
                        finish()
                    })
                }
            }
            if velocity != 0 {
                // A swipe's release: the finger's speed carries into the flight, as a share of
                // the distance left (UIKit's spring velocity).
                let distance = max(1, hypot(target.midX - start.midX, target.midY - start.midY))
                UIView.animate(
                    springDuration: spring.duration, bounce: spring.bounce, initialSpringVelocity: abs(velocity) / distance,
                    options: [.beginFromCurrentState], animations: land
                ) { _ in done() }
            } else {
                // A tap on Close: a Core Animation spring that starts on the next frame.
                UIView.animate(springDuration: spring.duration, bounce: spring.bounce, options: [.beginFromCurrentState], animations: land) { _ in done() }
            }
        } else {
            // The bubble scrolled away or is not the stack's top card: away in place.
            Motion.animate(Motion.surfaceLeave, changes: {
                flight.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
                flight.alpha = 0
            }, completion: Motion.ensured(Motion.surfaceLeaveSpring) {
                flight.removeFromSuperview()
                finish()
            })
        }
    }

    #if DEBUG
    var rowForTest: CGRect? { videoRow.map { $0.convert($0.bounds, to: view) } }
    /// The top bar's controls and title that show, by identifier (the title is "title").
    var barForTest: [String] {
        [closeButton, saveButton, shareButton].filter { !$0.isHidden && $0.superview?.isHidden == false }.compactMap(\.accessibilityIdentifier)
            + (titles.isHidden ? [] : ["title"])
    }
    var titleForTest: CGRect { titles.convert(titles.bounds, to: view) }
    var saveForTest: CGRect { saveButton.convert(saveButton.bounds, to: view) }
    var chromeShownForTest: Bool { !chromeHidden && rowIsUp }
    func tapForTest() { tapped() }
    var chromeLeavesForTest: Bool { chromeLeaves != nil }
    var isOpeningForTest: Bool { opening || !didOpen }
    var collectionViewItemCount: Int { items.count }
    var pagesView: UICollectionView { pages }
    func walkBackdrop(alpha: CGFloat) {
        backdrop.alpha = alpha
        chromeAlpha = 0
    }
    #endif

    nonisolated static func fit(aspect: Double, in bounds: CGRect) -> CGRect {
        let a = CGFloat(max(0.05, aspect))
        var size = CGSize(width: bounds.width, height: bounds.width / a)
        if size.height > bounds.height { size = CGSize(width: bounds.height * a, height: bounds.height) }
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }

    // MARK: Pages

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        #if DEBUG
        let shouldMeasure = !measuredFirstCellForTest
        if shouldMeasure { measuredFirstCellForTest = true }
        let openPhaseActive = shouldMeasure ? beginOpenPhaseForTest("cellForItemAt") : false
        defer { endOpenPhaseForTest(openPhaseActive) }
        #endif
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "page", for: indexPath)
        if let page = cell as? MediaViewerPage {
            let item = items[indexPath.item]
            page.show(item, pictures: pictures, host: self)
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let page = cell as? MediaViewerPage, items.indices.contains(indexPath.item) else { return }
        let mediaID = items[indexPath.item].media.id
        if !(pictures.mayStart?(mediaID) ?? true) {
            pictures.invalidateTickets(for: mediaID)
            page.clearCovered()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        let width = max(1, pages.bounds.width)
        let new = Int((scrollView.contentOffset.x / width).rounded())
        // A swipe against the end asks for more again (an earlier ask found none for now).
        guard new != index, items.indices.contains(new) else { return loadMoreIfNear() }
        (pages.cellForItem(at: IndexPath(item: index, section: 0)) as? MediaViewerPage)?.stop()
        playingPage?.stop()
        index = new
        Signposts.signposter.emitEvent(Signposts.messagesViewerPage)
        updateTitle()
        loadMoreIfNear()
    }

    /// Three pages from the end, the next ones are read and join the end; nothing on screen moves.
    private func loadMoreIfNear() {
        guard let loadMore, !loadingMore, index >= items.count - 3 else { return }
        loadingMore = true
        Task { [weak self] in
            let more = await loadMore()
            guard let self else { return }
            self.loadingMore = false
            guard let more else {
                self.loadMore = nil
                return
            }
            let fresh = more.filter { !self.mediaIDs.contains($0.media.id) }
            guard !fresh.isEmpty, !self.closing else { return }
            let start = self.items.count
            self.items += fresh
            self.mediaIDs.formUnion(fresh.map(\.media.id))
            self.pages.performBatchUpdates {
                self.pages.insertItems(at: (start..<self.items.count).map { IndexPath(item: $0, section: 0) })
            }
        }
    }

    /// The page the title names: it follows the swipe, once the next page is more than half in
    /// (it changed only once the paging had stopped, ~0.2 s after the page landed: design review,
    /// 2026-12-07).
    private var titled: Int?
    /// The pages are being sized and put back on `index` (`viewDidLayoutSubviews`).
    private var placingPages = false

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Any scroll of the pages once open (a finger, or the walk's animated page): the title
        // names the page most on screen. Placing the pages (opening, a new size) is not a page turn.
        guard scrollView === pages, didOpen, !placingPages else { return }
        let width = max(1, pages.bounds.width)
        let nearest = Int((scrollView.contentOffset.x / width).rounded())
        guard nearest != (titled ?? index), items.indices.contains(nearest) else { return }
        titled = nearest
        swapTitle(to: nearest)
    }

    /// Counts title swaps, so a swipe back mid-swap ends on the newest title only.
    private var titleSwaps = 0
    /// The page a swap under way is bringing in.
    private var swappingTo: Int?

    /// The title changes as one label: the outgoing name fades out completely, then the incoming
    /// one fades in (the selection's label timing). A crossfade of the bar drew both names over
    /// each other mid-swipe (media-polish strips, 2026-12-07). Reduce Motion: the same two fades.
    private func swapTitle(to page: Int) {
        titleSwaps += 1
        let swap = titleSwaps
        let item = items[page]
        swappingTo = page
        // Save and Share act on the page the title is turning to (`shown`) from now on.
        saveButton.isEnabled = item.media.file != nil
        shareButton.isEnabled = item.media.file != nil
        let labels = [titleLabel, detailLabel]
        UIView.animate(withDuration: Motion.selectionLabelOut, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            for label in labels { label.alpha = 0 }
        } completion: { _ in
            guard swap == self.titleSwaps else { return }
            self.swappingTo = nil
            self.updateTitle(for: item)
            UIView.animate(withDuration: Motion.selectionLabelIn, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                for label in labels { label.alpha = 1 }
            }
        }
    }

    private func updateTitle() {
        guard let item = current else { return }
        titled = index
        // Settled on the page a swap is bringing in: that swap finishes the title.
        if swappingTo == index { return }
        // Settled elsewhere (a rotation, a swipe back): a swap under way ends here.
        titleSwaps += 1
        swappingTo = nil
        for label in [titleLabel, detailLabel] {
            label.layer.removeAllAnimations()
            label.alpha = 1
        }
        updateTitle(for: item)
    }

    private func updateTitle(for item: MediaViewerItem) {
        titleLabel.text = item.sender
        detailLabel.text = MessagesDates.separator(item.date, now: Date(), calendar: .current)
        saveButton.isEnabled = item.media.file != nil
        shareButton.isEnabled = item.media.file != nil
        titles.accessibilityLabel = [titleLabel.text, detailLabel.text].compactMap { $0 }.joined(separator: ", ")
        LargeContent.set(titles, title: titles.accessibilityLabel, image: nil)
        centreChrome()
    }

    // MARK: Chrome, share, save

    private var chromeAlpha: CGFloat {
        get { topBar.alpha }
        set {
            topBar.alpha = newValue
            videoRow?.alpha = newValue
        }
    }

    private func makeVideoRow() -> VideoRow {
        let videoRow = VideoRow()
        videoRow.translatesAutoresizingMaskIntoConstraints = false
        videoRow.alpha = topBar.alpha
        videoRow.used = { [weak self] in self?.stayAWhile() }
        view.addSubview(videoRow)
        // Over the picture's middle, which is the window's: the Duo's clock corner takes from one
        // side of the safe area only, and is far above the row.
        let width = videoRow.widthAnchor.constraint(equalTo: view.widthAnchor)
        width.priority = .defaultHigh
        videoRowWidth = width
        NSLayoutConstraint.activate([
            width,
            videoRow.widthAnchor.constraint(lessThanOrEqualToConstant: CGFloat(FixedChoices.messagesVideoRowWidth)),
            videoRow.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            videoRow.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.s),
        ])
        self.videoRow = videoRow
        centreChrome()
        return videoRow
    }

    /// The row and the title keep to the window's middle, as the picture does.
    private func centreChrome() {
        let safe = view.safeAreaInsets, bounds = view.bounds.width
        guard bounds > 0 else { return }
        let margins = -2 * (min(safe.left, safe.right) + Spacing.m)
        if let videoRowWidth, videoRowWidth.constant != margins { videoRowWidth.constant = margins }
        let text = max(titleLabel.intrinsicContentSize.width, detailLabel.intrinsicContentSize.width)
        let shift = Self.titleShift(
            window: bounds, safe: safe, title: text + titles.layoutMargins.left + titles.layoutMargins.right,
            isRightToLeft: view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        )
        if titleMiddle.constant != shift { titleMiddle.constant = shift }
    }

    /// How far the title goes from the bar's middle to be in the window's; 0 where it would come
    /// against the buttons there (the closed Duo), so it stays between them.
    static func titleShift(window: CGFloat, safe: UIEdgeInsets, title: CGFloat, isRightToLeft: Bool) -> CGFloat {
        let bar = (from: safe.left + Spacing.m, to: window - safe.right - Spacing.m)
        let one = Metrics.tapTarget + Spacing.s, two = 2 * (Metrics.tapTarget + Spacing.s)
        let room = (from: bar.from + (isRightToLeft ? two : one), to: bar.to - (isRightToLeft ? one : two))
        guard window / 2 - title / 2 >= room.from, window / 2 + title / 2 <= room.to else { return 0 }
        return window / 2 - (bar.from + bar.to) / 2
    }

    /// The row is up (its video is open), whether the chrome shows or not.
    private var rowIsUp: Bool { videoRow?.isHidden == false }
    private func isOnRow(_ gesture: UIGestureRecognizer, slack: CGFloat = 0) -> Bool {
        guard rowIsUp, let videoRow else { return false }
        return videoRow.bounds.insetBy(dx: 0, dy: -slack).contains(gesture.location(in: videoRow))
    }

    @objc private func tapped() {
        showChrome(chromeHidden)
        stayAWhile()
    }

    private func showChrome(_ shows: Bool) {
        guard chromeHidden == shows else { return }
        chromeHidden = !shows
        Motion.animate(Motion.quick) {
            self.chromeAlpha = shows ? 1 : 0
            self.setNeedsStatusBarAppearanceUpdate()
        }
    }

    /// The page's video started, stopped or moved.
    func playbackChanged(of changed: MediaViewerPage) {
        if changed.playback != nil {
            if playingPage !== changed { playingPage?.stop() }
            playingPage = changed
        } else if playingPage === changed {
            playingPage = nil
        }
        let playback = playingPage?.playback
        if let row = videoRow ?? (playback == nil ? nil : makeVideoRow()) {
            if row.playback !== playback { row.playback = playback } else { row.update() }
        }
        let runs = playback?.isRunning == true
        guard runs != videoRuns else { return }
        videoRuns = runs
        // At its end, paused or gone: the controls are there.
        if !runs, !closing { showChrome(true) }
        stayAWhile()
    }

    /// The controls leave a while after the last touch. Never under VoiceOver, under a finger on
    /// the time line, or while nothing plays.
    private func stayAWhile() {
        chromeLeaves?.cancel()
        chromeLeaves = nil
        guard videoRuns, !chromeHidden else { return }
        chromeLeaves = Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.messagesVideoControlsStay))
            guard !Task.isCancelled, let self, self.videoRuns, !self.closing, self.videoRow?.isDragging != true,
                  self.presentedViewController == nil, !UIAccessibility.isVoiceOverRunning, !UIAccessibility.isSwitchControlRunning else { return }
            self.showChrome(false)
        }
    }

    /// VoiceOver's two-finger double tap.
    override func accessibilityPerformMagicTap() -> Bool {
        guard let playback = page?.playback else { return false }
        playback.toggle()
        return true
    }

    private func share() {
        guard let item = shown, let file = file(of: item) else { return }
        Signposts.signposter.emitEvent(Signposts.messagesViewerAction, "share")
        guard let gate else { return presentShare(file) }
        Task { [weak self] in
            // Through the gallery's gate first; still this photo on screen once it answers.
            guard await gate(item), let self, self.view.window != nil, !self.isBeingDismissed, self.shown == item else { return }
            self.presentShare(file)
        }
    }

    private func presentShare(_ file: URL) {
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = shareButton
        sheet.completionWithItemsHandler = { [weak self] _, _, _, _ in self?.stayAWhile() }
        present(sheet, animated: true)
    }

    private func save() {
        guard let item = shown, let file = file(of: item) else { return }
        Signposts.signposter.emitEvent(Signposts.messagesViewerAction, "save")
        let video = item.media.kind == .video
        Task { [weak self] in
            // The viewer closed meanwhile (its message covered): nothing is saved.
            // Photos' question can outlast the picked file: where it is then is what is saved.
            let saved = await MediaSaving.save(
                file, video: video, allowed: { [weak self] in await self?.saveAllowed(item) ?? false }, now: { [weak self] in self?.file(of: item) }
            )
            guard let self else { return }
            (saved ? Haptic.success : Haptic.failed).play(in: self.view)
            self.toast.place(in: self.view, above: self.toastFoot)
            self.toast.show(MediaSaving.toast(saved: saved))
        }
    }

    /// Save's permission, asked after Photos' answer: the viewer still up, and the gallery's gate
    /// (held during its read, refused once the photo is gone).
    private func saveAllowed(_ item: MediaViewerItem) async -> Bool {
        guard isUp else { return false }
        guard let gate else { return true }
        let allowed = await gate(item)
        // Closed while the gate read (a swipe down, Info closing): nothing is saved (review
        // code-12).
        return allowed && isUp
    }

    /// On screen, and not on its way out.
    private var isUp: Bool { view.window != nil && !isBeingDismissed && presentingViewController != nil }

    #if DEBUG
    /// What Save asks for the photo on show, as Save asks it.
    func saveAllowedForTest() async -> Bool {
        guard let shown else { return false }
        return await saveAllowed(shown)
    }
    #endif

    /// One line over the viewer's foot.
    fileprivate func say(_ text: String) {
        toast.place(in: view, above: toastFoot)
        toast.show(Toast(text))
    }

    private lazy var toast = ToastView()
    private var toastFoot: NSLayoutYAxisAnchor { rowIsUp ? videoRow!.topAnchor : view.safeAreaLayoutGuide.bottomAnchor }

    // MARK: Swipe down to close (ui-motion §4.1, rule 7)

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UITapGestureRecognizer {
            // A tap on the chrome's buttons is theirs.
            return chromeHidden || !topBar.bounds.contains(gestureRecognizer.location(in: topBar))
                && !isOnRow(gestureRecognizer)
        }
        guard gestureRecognizer === dismissPan else { return true }
        guard !closing, !opening else { return false }
        let page = pages.cellForItem(at: IndexPath(item: index, section: 0)) as? MediaViewerPage
        guard page?.isZoomed != true else { return false }
        // A finger on the row moves the time.
        if !chromeHidden, isOnRow(dismissPan, slack: Spacing.s) { return false }
        let velocity = dismissPan.velocity(in: view)
        return velocity.y > 0 && abs(velocity.y) > abs(velocity.x) * 1.2
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        // A single tap waits for a page's double tap (zoom).
        gestureRecognizer is UITapGestureRecognizer && (other as? UITapGestureRecognizer)?.numberOfTapsRequired == 2
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let page = pages.cellForItem(at: IndexPath(item: index, section: 0)) as? MediaViewerPage else { return }
        let travel = pan.translation(in: view)
        let height = max(1, view.bounds.height)
        let progress = max(0, travel.y) / height
        switch pan.state {
        case .began:
            pages.isScrollEnabled = false
            UIView.animate(Motion.galleryChromeLeave) { self.chromeAlpha = 0 }
        case .changed:
            let scale = max(CGFloat(FixedChoices.messagesViewerMinScale), 1 - progress * 0.6)
            page.content.transform = CGAffineTransform(translationX: travel.x, y: travel.y).scaledBy(x: scale, y: scale)
            backdrop.alpha = max(0, 1 - progress * 2.2)
        case .ended, .cancelled, .failed:
            pages.isScrollEnabled = true
            let speed = pan.velocity(in: view)
            let velocity = speed.y
            let commits = pan.state == .ended
                && (progress > FixedChoices.messagesViewerDismissShare || velocity > FixedChoices.messagesViewerDismissFlick)
            if commits {
                close(velocity: velocity)
            } else {
                // Straight back to its place, at the finger's pace that way.
                let distance = hypot(travel.x, travel.y)
                let back = pan.state == .ended && distance > 0 ? -(speed.x * travel.x + speed.y * travel.y) / distance : 0
                let pace = Motion.releaseVelocity(speed: back, distance: distance, spring: Motion.zoomReturnSpring)
                Motion.animate(Motion.even(Motion.zoomReturnSpring, velocity: pace), changes: {
                    page.content.transform = .identity
                    self.backdrop.alpha = 1
                })
                // Its fade out may still run: a plain spring turns it round, where an even one adds to it.
                Motion.animate(Motion.zoomReturn, changes: { self.chromeAlpha = self.chromeHidden ? 0 : 1 })
            }
        default:
            break
        }
    }

    /// Warms up one idle slice of the viewer's first-use UIKit caches
    /// (`0..<FixedChoices.messagesViewerWarmUpSlices`). Each slice drops all throwaway objects
    /// before returning and keeps no references.
    static func warmUp(step: Int) {
        #if DEBUG
        _ = warmUp(step: step, returningWeak: true)
        #else
        performWarmUp(step: step)
        #endif
    }

    private static func performWarmUp(step: Int, track: ((AnyObject) -> Void)? = nil) {
        autoreleasepool {
            switch step {
            case 0:
                let configuration = ViewerButton.symbolConfiguration
                _ = UIImage(systemName: Glyph.close.rawValue, withConfiguration: configuration)
                _ = UIImage(systemName: Glyph.share.rawValue, withConfiguration: configuration)
                _ = UIImage(systemName: Glyph.save.rawValue, withConfiguration: configuration)
            case 1:
                let button = ViewerButton(symbol: Glyph.close.rawValue, label: MessagesWording.close, identifier: "viewer.close")
                track?(button)
            case 2:
                _ = MessagesDesign.font(.subheadline, weight: .semibold)
                _ = UIFont.preferredFont(forTextStyle: .caption1)
            case 3:
                let backdrop = UIView()
                Paper.apply(to: backdrop)
                track?(backdrop)
            case 4:
                let layout = UICollectionViewFlowLayout()
                layout.scrollDirection = .horizontal
                let collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
                collectionView.register(MediaViewerPage.self, forCellWithReuseIdentifier: "page")
                let page = MediaViewerPage(frame: .zero)
                track?(layout)
                track?(collectionView)
                track?(page)
            default:
                break
            }
        }
    }

    #if DEBUG
    final class WeakRefForTest {
        weak var object: AnyObject?
        init(_ object: AnyObject) { self.object = object }
    }

    private static var warmUpWeakRefsForTest: [WeakRefForTest] = []

    /// Throwaway objects created by `warmUp(step:)` that are still alive (must stay 0).
    static var warmUpLiveObjectsForTest: Int {
        warmUpWeakRefsForTest.reduce(0) { $0 + ($1.object != nil ? 1 : 0) }
    }

    static func resetWarmUpTrackingForTest() {
        warmUpWeakRefsForTest.removeAll()
    }

    /// Runs warm-up `step` and returns weak references to the throwaway objects it created, so
    /// tests can verify every throwaway object was released before the slice ended.
    @discardableResult
    static func warmUp(step: Int, returningWeak: Bool) -> [WeakRefForTest] {
        var refs: [WeakRefForTest] = []
        performWarmUp(step: step) { object in
            guard returningWeak else { return }
            let ref = WeakRefForTest(object)
            refs.append(ref)
            warmUpWeakRefsForTest.append(ref)
        }
        return refs
    }

    /// Pages directly to `mediaID` and lays out its cell so `MediaViewerPage.show` runs.
    @discardableResult
    func pageToForTest(_ mediaID: String) -> Bool {
        guard let target = items.firstIndex(where: { $0.media.id == mediaID }) else { return false }
        view.layoutIfNeeded()
        let step = pages.bounds.width
        guard step > 0 else { return false }
        index = target
        pages.contentOffset.x = CGFloat(target) * step
        pages.layoutIfNeeded()
        return pages.cellForItem(at: IndexPath(item: target, section: 0)) != nil
    }

    func pageImageForTest(_ mediaID: String) -> UIImage? {
        guard let target = items.firstIndex(where: { $0.media.id == mediaID }),
              let page = pages.cellForItem(at: IndexPath(item: target, section: 0)) as? MediaViewerPage else { return nil }
        return page.image
    }
    #endif
}

/// One page of the viewer: the picture in a zooming scroll view, or a video's first frame with
/// Play, and the video over it as it plays (`VideoPlayback`).
final class MediaViewerPage: UICollectionViewCell, UIScrollViewDelegate {
    /// Everything the swipe down moves.
    let content = UIView()
    private let zoom = UIScrollView()
    private let imageView = UIImageView()
    private let playButton = UIButton(type: .system)
    /// The viewer's play disc: its glyph a plate's share of it.
    private static let playSide: CGFloat = 72
    private(set) var playback: VideoPlayback?
    /// Looks at the playing video until it plays or fails.
    private var watching: Task<Void, Never>?
    private weak var host: UIViewController?
    private var item: MediaViewerItem?
    private var shownKey: String?
    /// The live visit's word on whether the item may still show (`ChatMediaPictures.mayStart`):
    /// asked again before a video plays.
    private var mayStart: ((String) -> Bool)?
    /// The item was covered while this page showed it: no picture, no Play, no playback.
    private var isCovered = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(content)
        zoom.delegate = self
        zoom.minimumZoomScale = 1
        zoom.maximumZoomScale = CGFloat(FixedChoices.messagesViewerMaxZoom)
        zoom.showsVerticalScrollIndicator = false
        zoom.showsHorizontalScrollIndicator = false
        zoom.contentInsetAdjustmentBehavior = .never
        zoom.decelerationRate = .fast
        content.addSubview(zoom)
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = .image
        zoom.addSubview(imageView)
        var play = UIButton.Configuration.filled()
        play.image = UIImage(glyph: .play)
        play.preferredSymbolConfigurationForImage = GlyphSize.plate(diameter: Self.playSide).configuration
        play.baseBackgroundColor = UIColor.black.withAlphaComponent(0.45)
        play.baseForegroundColor = .white
        play.cornerStyle = .capsule
        playButton.configuration = play
        playButton.accessibilityLabel = MessagesWording.playVideo
        playButton.accessibilityIdentifier = "viewer.play"
        playButton.addAction(UIAction { [weak self] _ in self?.play() }, for: .primaryActionTriggered)
        content.addSubview(playButton)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        zoom.addGestureRecognizer(doubleTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The full picture's live authorization ticket: invalidated when the page shows another item,
    /// leaves the screen, or its item is covered (the viewer decodes nothing more for covered items).
    private var fullTicket: DecodeTicket?
    private var fullTicketMediaID: String?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { fullTicket?.invalidate() }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        fullTicket?.invalidate()
        fullTicket = nil
        fullTicketMediaID = nil
        shownKey = nil
        imageView.image = nil
        stop()
        content.transform = .identity
        zoom.zoomScale = 1
    }

    var image: UIImage? { imageView.image }
    var isZoomed: Bool { zoom.zoomScale > zoom.minimumZoomScale + 0.01 }
    var isPlaying: Bool { playback != nil }
    #if DEBUG
    var playShownForTest: Bool { !playButton.isHidden }
    func playForTest() { play() }
    var playerStateForTest: String {
        guard let player = playback?.player else { return "no player" }
        return "item \(player.currentItem?.status.rawValue ?? -1), player \(player.status.rawValue), control \(player.timeControlStatus.rawValue), \(player.currentItem?.error.map { "\($0)" } ?? "no error")"
    }
    var playedForTest: Double { playback?.player.currentTime().seconds ?? 0 }
    var showsFrameForTest: Bool { playback?.showsFrame == true }
    #endif

    /// Clears any retained image and invalidates full decode when a kept cell redisplays after the
    /// live visit covers its item before Info observes the change.
    /// A video covered while it plays stops, and its Play goes with the picture.
    func clearCovered() {
        fullTicket?.invalidate()
        fullTicket = nil
        fullTicketMediaID = nil
        shownKey = nil
        imageView.image = nil
        isCovered = true
        stop()
    }

    func show(_ item: MediaViewerItem, pictures: ChatMediaPictures, host: UIViewController) {
        self.item = item
        self.host = host
        mayStart = pictures.mayStart
        isCovered = false
        let video = item.media.kind == .video
        playButton.isHidden = !video || item.media.file == nil
        let what = video ? MessagesWording.video : MessagesWording.photo
        imageView.accessibilityLabel = item.isPicked ? what : "\(what), \(item.sender)"
        let key = ChatMediaPictures.key(item.media) + (item.media.file?.lastPathComponent ?? "")
        if !(pictures.mayStart?(item.media.id) ?? true) {
            pictures.invalidateTickets(for: item.media.id)
            clearCovered()
        }
        guard shownKey != key else { return }
        shownKey = key
        // Gate (a): `pictures.cached` and `pictures.thumb` ask `mayStart` before delivering a cached image.
        imageView.image = pictures.cached(item.media)
        if imageView.image == nil { pictures.thumb(item.media) { [weak self] image in
            guard let self, self.shownKey == key, self.imageView.image == nil, pictures.mayStart?(item.media.id) ?? true else { return }
            self.imageView.image = image
        } }
        setNeedsLayout()
        guard let file = (host as? MediaViewerController)?.file(of: item) ?? item.media.file else { return }
        let maxPixels = Int(max(bounds.width, bounds.height) * 3 * CGFloat(FixedChoices.messagesViewerDoubleTapZoom) / 2)
        if let old = fullTicket {
            old.invalidate()
            if let oldID = fullTicketMediaID { pictures.releaseTicket(old, for: oldID) }
        }
        fullTicket = nil
        fullTicketMediaID = nil
        guard let ticket = pictures.authorize(item.media.id) else {
            #if DEBUG
            pictures.noteViewerFullDecodeRefusedForTest(item.media.id)
            #endif
            return
        }
        fullTicket = ticket
        fullTicketMediaID = item.media.id
        #if DEBUG
        pictures.noteViewerFullDecodeStartedForTest(item.media.id)
        pictures.noteDecodeActiveForTest(item.media.id, delta: 1)
        #endif
        Task { [weak self] in
            #if DEBUG
            defer { pictures.noteDecodeActiveForTest(item.media.id, delta: -1) }
            #endif
            defer { pictures.releaseTicket(ticket, for: item.media.id) }
            // Gate (b): recheck permission on the main actor immediately before detached decode.
            guard let self, self.shownKey == key, self.fullTicket === ticket, ticket.isValid else {
                if !ticket.isValid {
                    #if DEBUG
                    pictures.noteViewerFullDecodeRefusedForTest(item.media.id)
                    #endif
                }
                return
            }
            guard pictures.mayStart?(item.media.id) ?? true else {
                // Covered meanwhile: the picture goes, and a video playing by now stops with Play.
                ticket.invalidate()
                self.clearCovered()
                #if DEBUG
                pictures.noteViewerFullDecodeRefusedForTest(item.media.id)
                #endif
                return
            }
            let full = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                #if DEBUG
                await pictures.waitIfHeldOffMainForTest(item.media.id, kind: .viewerFull)
                #endif
                guard ticket.isValid else { return nil }
                #if DEBUG
                pictures.recordViewerFullDecoderEntryForTest(item.media.id)
                #endif
                let decoded = video ? await ChatMediaPictures.firstFrame(file, maxPixels: max(1200, maxPixels))
                    : ChatPictures.decode(.file(file), maxPixels: max(1200, maxPixels))
                guard ticket.isValid else { return nil }
                return decoded
            }.value
            // Gate (c): recheck permission before assigning the decoded picture.
            guard ticket.isValid else {
                #if DEBUG
                pictures.noteViewerFullDecodeRefusedForTest(item.media.id)
                #endif
                return
            }
            guard self.shownKey == key, self.fullTicket === ticket else { return }
            guard pictures.mayStart?(item.media.id) ?? true else {
                // Covered meanwhile: the picture goes, and a video playing by now stops with Play.
                ticket.invalidate()
                self.clearCovered()
                #if DEBUG
                pictures.noteViewerFullDecodeRefusedForTest(item.media.id)
                #endif
                return
            }
            if let full {
                self.imageView.image = full
                #if DEBUG
                pictures.noteViewerFullImageDeliveredForTest(item.media.id)
                #endif
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        content.bounds = contentView.bounds
        content.center = CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        zoom.frame = content.bounds
        if zoom.zoomScale == 1 {
            imageView.frame = MediaViewerController.fit(aspect: item?.media.aspect ?? 1, in: zoom.bounds)
            zoom.contentSize = zoom.bounds.size
        }
        playButton.bounds = CGRect(x: 0, y: 0, width: Self.playSide, height: Self.playSide)
        playButton.center = CGPoint(x: content.bounds.midX, y: content.bounds.midY)
        playback?.surface.frame = content.bounds
    }

    /// Where the picture shows now, in `view`'s coordinates (the swipe's move included).
    func shownFrame(in view: UIView) -> CGRect { imageView.convert(imageView.bounds, to: view) }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { item?.media.kind == .video ? nil : imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        // Centered while smaller than the page.
        let x = max(0, (scrollView.bounds.width - scrollView.contentSize.width) / 2)
        let y = max(0, (scrollView.bounds.height - scrollView.contentSize.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        guard item?.media.kind != .video else { return skip(tap.location(in: content).x < content.bounds.midX ? -1 : 1) }
        if isZoomed {
            if Motion.prefersCrossfade {
                Motion.crossfade(zoom) { self.zoom.setZoomScale(1, animated: false) }
            } else {
                zoom.setZoomScale(1, animated: true)
            }
        } else {
            let point = tap.location(in: imageView)
            let scale = CGFloat(FixedChoices.messagesViewerDoubleTapZoom)
            let size = CGSize(width: zoom.bounds.width / scale, height: zoom.bounds.height / scale)
            let rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
            if Motion.prefersCrossfade {
                Motion.crossfade(zoom) { self.zoom.zoom(to: rect, animated: false) }
            } else {
                zoom.zoom(to: rect, animated: true)
            }
        }
    }

    /// A double tap on a video's side: 10 s back on the left, on by 10 s on the right.
    private func skip(_ way: Double) {
        guard let playback else { return }
        playback.skip(way * FixedChoices.messagesVideoSkip)
        let mark = UIImageView(image: UIImage(systemName: way < 0 ? "gobackward.10" : "goforward.10"))
        mark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
        mark.tintColor = .white
        mark.contentMode = .center
        mark.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        mark.bounds.size = CGSize(width: Self.playSide, height: Self.playSide)
        mark.layer.cornerRadius = Self.playSide / 2
        mark.center = CGPoint(x: content.bounds.width * (way < 0 ? 0.2 : 0.8), y: content.bounds.midY)
        content.addSubview(mark)
        UIView.animate(withDuration: Motion.crossfadeDuration, delay: 0.35, animations: { mark.alpha = 0 }, completion: { _ in mark.removeFromSuperview() })
    }

    fileprivate func play() {
        let viewer = host as? MediaViewerController
        guard let item, let file = viewer?.file(of: item) ?? item.media.file, playback == nil, !isCovered else { return }
        // Covered since the page last asked: the tap plays nothing.
        guard mayStart?(item.media.id) ?? true else { return clearCovered() }
        let video = VideoPlayback(file: file, seconds: item.media.durationSeconds, pictureInPicture: !item.isHidden)
        video.surface.frame = content.bounds
        content.insertSubview(video.surface, belowSubview: playButton)
        video.changed = { [weak self] in
            guard let self else { return }
            (self.host as? MediaViewerController)?.playbackChanged(of: self)
        }
        playback = video
        playButton.isHidden = true
        Signposts.signposter.emitEvent(Signposts.messagesViewerAction, "play")
        video.play()
        viewer?.playbackChanged(of: self)
        if let movie = video.item { watch(movie, from: file) }
    }

    /// A video that can't play never stays a black page: a file that moved just now (its smaller
    /// one took its place) plays from its new one; else Play comes back, with one line.
    private func watch(_ movie: AVPlayerItem, from file: URL) {
        watching?.cancel()
        watching = Task { [weak self] in
            while movie.status == .unknown {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, self != nil else { return }
            }
            if movie.status == .readyToPlay {
                // It can still break off on the way (a damaged file).
                let broke = NotificationCenter.default.notifications(named: AVPlayerItem.failedToPlayToEndTimeNotification, object: movie).map { _ in () }
                for await _ in broke { break }
            }
            for _ in 0..<FixedChoices.messagesViewerFileTries {
                guard !Task.isCancelled, let self, let item = self.item, self.playback?.item === movie else { return }
                if let now = (self.host as? MediaViewerController)?.file(of: item), now != file {
                    self.stop()
                    return self.play()
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, let self, self.playback?.item === movie else { return }
            self.stop()
            (self.host as? MediaViewerController)?.say(MessagesWording.couldNotRead)
            Haptic.failed.play(in: self)
        }
    }

    /// Ends everything the page does now: its full picture's decode and its playback (the
    /// viewer's lease revoked: nothing more is decoded or played for what it held).
    func silence() {
        fullTicket?.invalidate()
        stop()
    }

    /// Ends the video and keeps the frame it shows, where it shows it (the viewer closing). Nil,
    /// and stopped, when none is on this screen.
    func freeze() -> VideoSurface? {
        guard let playback, !isCovered, playback.showsFrame else {
            stop()
            return nil
        }
        watching?.cancel()
        playback.end(keepsFrame: true)
        self.playback = nil
        return playback.surface
    }

    func stop() {
        guard let playback else {
            if isCovered { playButton.isHidden = true }
            return
        }
        watching?.cancel()
        playback.end()
        self.playback = nil
        playButton.isHidden = isCovered || item?.media.kind != .video || item?.media.file == nil
        (host as? MediaViewerController)?.playbackChanged(of: self)
    }
}

/// The viewer's opening beside a keyboard that leaves (`keyboardGoes`): the viewer is there at once
/// and zooms by itself; UIKit slides the keyboard away in the time this says.
private final class KeyboardSlide: NSObject, UIViewControllerTransitioningDelegate, UIViewControllerAnimatedTransitioning {
    func animationController(
        forPresented presented: UIViewController, presenting: UIViewController, source: UIViewController
    ) -> (any UIViewControllerAnimatedTransitioning)? { self }

    func transitionDuration(using context: (any UIViewControllerContextTransitioning)?) -> TimeInterval { Motion.zoomSpring.duration }

    func animateTransition(using context: any UIViewControllerContextTransitioning) {
        if let viewer = context.view(forKey: .to) {
            viewer.frame = context.containerView.bounds
            context.containerView.addSubview(viewer)
        }
        context.completeTransition(true)
    }
}

/// A round control on the viewer's chrome: a glass plate, the symbol in ink, 44 pt.
private final class ViewerButton: UIButton {
    static let symbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body, scale: .medium)

    init(symbol: String, label: String, identifier: String) {
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: symbol)
        configuration.preferredSymbolConfigurationForImage = Self.symbolConfiguration
        configuration.baseForegroundColor = Palette.ink
        configuration.background.backgroundColor = Palette.paperCard
        configuration.background.strokeColor = Palette.paperHairline
        configuration.background.strokeWidth = 0.5
        configuration.cornerStyle = .capsule
        self.configuration = configuration
        accessibilityLabel = label
        accessibilityIdentifier = identifier
        LargeContent.show(self, title: label, image: UIImage(systemName: symbol))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
#endif

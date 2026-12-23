#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import SwiftUI
import UIKit
import os

/// The pinned header of a Messages screen, as every sheet's (`sheetTitle` in Style.swift, in
/// UIKit): opaque paper, the title in New York centered between a leading and a trailing control
/// in the accent, a hairline once rows run under it. Never the system's bar, which hides on
/// scroll at a compact height.
final class ChatHeaderView: UIView {
    private let titleLabel = UILabel()
    private var titleView: UIView?
    private let leading = HeaderButton(type: .system)
    private let trailing = UIButton(type: .system)
    private let hairline = UIView()
    private let row = UIView()
    /// The title view's edge against the trailing control: only while that control shows. Gone,
    /// its room is the title's (a conversation's Hide Again, hidden almost always, took a third
    /// of the narrow pane's header and cut a name to a few letters, lead 2026-12-16).
    private var titleBeforeTrailing: NSLayoutConstraint?

    /// Centring gives way before any of the title's words: a title too wide to sit centred
    /// between the controls slides toward the free side instead of being cut. Below a label's
    /// compression resistance (750), so a name is never truncated to stay centred.
    static let centring = UILayoutPriority.defaultHigh - 1

    /// `SheetHeader.titleScaleFloor`, for the title beside UIKit's controls.
    private static let titleScaleFloor: CGFloat = SheetHeader<EmptyView, EmptyView>.titleScaleFloor

    override init(frame: CGRect) {
        super.init(frame: frame)
        Paper.apply(to: self)
        titleLabel.font = MessagesDesign.titleFont()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.maximumContentSizeCategory = .accessibilityMedium
        titleLabel.textColor = Palette.ink
        titleLabel.textAlignment = .center
        // Out of room once off center, it shrinks a little before it is cut, as a sheet's title does.
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = Self.titleScaleFloor
        titleLabel.baselineAdjustment = .alignCenters
        titleLabel.accessibilityTraits = .header
        hairline.backgroundColor = Palette.paperHairline
        hairline.alpha = 0
        leading.isHidden = true
        trailing.isHidden = true
        for view in [row, hairline] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for view in [titleLabel, leading, trailing] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        let centered = titleLabel.centerXAnchor.constraint(equalTo: row.centerXAnchor)
        centered.priority = Self.centring
        // As short as its controls allow: the header never takes the list's room.
        let short = row.heightAnchor.constraint(equalToConstant: Metrics.tapTarget)
        short.priority = .defaultHigh
        NSLayoutConstraint.activate([
            short,
            row.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            row.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: Spacing.l),
            row.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.l),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            leading.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            leading.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            trailing.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            centered,
            titleLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: Spacing.s),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -Spacing.s),
            hairline.leadingAnchor.constraint(equalTo: leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: trailingAnchor),
            hairline.bottomAnchor.constraint(equalTo: bottomAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setTitle(_ title: String) {
        titleLabel.text = title
    }

    /// Fades the header's controls and title with the navigation's push or pop, as the system's
    /// bar crossfades its items: the leaving screen's go out as the arriving screen's come in, so
    /// one Back and one Done never show side by side (design round, 2026-12-07). An interactive
    /// pop drives the fade with the finger; a cancelled one plays it back. Only the controls fade:
    /// the paper moves with its screen. At rest they are always whole.
    func crossfade(with coordinator: UIViewControllerTransitionCoordinator?, appearing: Bool) {
        // Between Messages' own screens only (a push or pop in its stack), never a sheet.
        let isScreen = { (controller: UIViewController?) in
            controller is ConversationViewController || controller is ConversationListViewController
        }
        guard let coordinator, coordinator.isAnimated, isScreen(coordinator.viewController(forKey: .from)),
              isScreen(coordinator.viewController(forKey: .to)) else { return }
        row.alpha = appearing ? 0 : 1
        coordinator.animate(alongsideTransition: { _ in
            self.row.alpha = appearing ? 1 : 0
        }, completion: { _ in
            self.row.alpha = 1
        })
    }

    /// A view in the title's place (the conversation's avatar and name), at the row's leading
    /// end, right after Back: "back" and "who" read as one unit, as the system's toolbar puts the
    /// view's title after the way back (HIG, Toolbars), and on a wide window the name never floats
    /// half a screen from Back (owner, 2026-12-18; docs/research/chat-details-design.md §2). Back
    /// draws only its chevron's width (`backSlot`), its tap target grows into the margin instead,
    /// so the picture sits one chevron away. Without Back (none to go to) the title takes Back's
    /// edge, the cards' edge.
    func setTitleView(_ view: UIView) {
        titleLabel.isHidden = true
        titleView?.removeFromSuperview()
        titleView = view
        view.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(view)
        let beforeTrailing = view.trailingAnchor.constraint(lessThanOrEqualTo: trailing.leadingAnchor, constant: -Spacing.s)
        titleBeforeTrailing = beforeTrailing
        beforeTrailing.isActive = !trailing.isHidden && trailing.isUserInteractionEnabled
        let start = leading.isHidden
            ? view.leadingAnchor.constraint(equalTo: row.leadingAnchor)
            : view.leadingAnchor.constraint(equalTo: leading.trailingAnchor, constant: Spacing.xs)
        if !leading.isHidden { leading.fitsChevron() }
        NSLayoutConstraint.activate([
            start,
            view.topAnchor.constraint(equalTo: row.topAnchor),
            view.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            view.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor),
        ])
    }

    /// Back's tap target reaches into the margin before it (`HeaderButton.fitsChevron`), outside
    /// the row that holds it: the header hands it those touches itself.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !leading.isHidden, leading.isUserInteractionEnabled, row.alpha > 0.01, isUserInteractionEnabled,
           leading.point(inside: convert(point, to: leading), with: event) {
            return leading
        }
        return super.hitTest(point, with: event)
    }

    func setLeading(symbol: String, label: String, identifier: String, action: @escaping () -> Void) {
        configure(leading, symbol: symbol, title: nil, label: label, identifier: identifier, alignment: .leading, action: action)
    }

    /// A second control after the leading one (the list's Passport, after New Message).
    func addLeading(symbol: String, label: String, identifier: String, action: @escaping () -> Void) {
        let button = UIButton(type: .system)
        button.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(button)
        configure(button, symbol: symbol, title: nil, label: label, identifier: identifier, alignment: .leading, action: action)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leading.trailingAnchor, constant: Spacing.s),
            button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: button.trailingAnchor, constant: Spacing.s),
        ])
    }

    func setTrailing(title: String, identifier: String, action: @escaping () -> Void) {
        configure(trailing, symbol: nil, title: title, label: title, identifier: identifier, alignment: .trailing, action: action)
    }

    func setTrailing(symbol: String, label: String, identifier: String, action: @escaping () -> Void) {
        configure(trailing, symbol: symbol, title: nil, label: label, identifier: identifier, alignment: .trailing, action: action)
    }

    /// The user's own small picture before the trailing control (the list's Passport, before
    /// Done): a 44-point target around a 30-point avatar. Call after `setTrailing`, if any.
    func addTrailingAvatar(label: String, identifier: String, action: @escaping () -> Void) -> ChatAvatarView {
        let button = UIButton(type: .system)
        let avatar = ChatAvatarView()
        avatar.isUserInteractionEnabled = false
        avatar.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(avatar)
        button.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(button)
        button.accessibilityLabel = label
        button.accessibilityIdentifier = identifier
        button.showsLargeContentViewer = true
        button.largeContentTitle = label
        button.addAction(UIAction { _ in action() }, for: .primaryActionTriggered)
        let edge = trailing.isHidden
            ? button.trailingAnchor.constraint(equalTo: row.trailingAnchor)
            : button.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -Spacing.s)
        NSLayoutConstraint.activate([
            edge,
            button.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            button.widthAnchor.constraint(equalToConstant: Metrics.tapTarget),
            button.heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            avatar.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            avatar.centerYAnchor.constraint(equalTo: button.centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: MessagesDesign.headerAvatar),
            avatar.heightAnchor.constraint(equalToConstant: MessagesDesign.headerAvatar),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -Spacing.s),
        ])
        Pointer.highlight(button, .rounded(Radius.large))
        return avatar
    }

    private func configure(
        _ button: UIButton, symbol: String?, title: String?, label: String, identifier: String,
        alignment: UIControl.ContentHorizontalAlignment, action: @escaping () -> Void
    ) {
        var configuration = UIButton.Configuration.plain()
        configuration.baseForegroundColor = Palette.accentOnPaper
        configuration.contentInsets = .zero
        if let symbol {
            configuration.image = UIImage(systemName: symbol)
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body, scale: .large)
                .applying(UIImage.SymbolConfiguration(weight: .semibold))
        }
        if let title {
            configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([
                .font: UIFont.preferredFont(forTextStyle: .headline),
            ]))
        }
        button.configuration = configuration
        button.contentHorizontalAlignment = alignment
        button.maximumContentSizeCategory = .accessibilityMedium
        button.accessibilityLabel = label
        button.accessibilityIdentifier = identifier
        button.showsLargeContentViewer = true
        button.isHidden = false
        if button === trailing { titleBeforeTrailing?.isActive = button.isUserInteractionEnabled }
        button.removeTarget(nil, action: nil, for: .allEvents)
        button.addAction(UIAction(identifier: button === trailing ? Self.trailingAction : nil) { _ in action() }, for: .primaryActionTriggered)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        // A control keeps its word on one line: the centered title gives way first, not the
        // control (in the narrow pane beside the page, Hide Again broke onto two lines).
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        Pointer.highlight(button, .rounded(Radius.large))
    }

    /// A new word for the trailing text control, set in place (a conversation's Show All turning
    /// into Hide Again): the old word fades out (`stepFadeOut`), the button takes its new width
    /// while nothing shows, then the new word fades in (`suggestionFade`), so two words never show
    /// at once and no snapshot stretches (docs/ui-motion.md §4.2). Nothing slides. Configure it
    /// first (`setTrailing(title:)`).
    func retitleTrailing(_ title: String, identifier: String, animated: Bool, action: @escaping () -> Void) {
        guard var configuration = trailing.configuration else { return }
        configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([
            .font: UIFont.preferredFont(forTextStyle: .headline),
        ]))
        // What VoiceOver and the finger get changes at once; only the ink waits for its fade.
        trailing.accessibilityLabel = title
        trailing.largeContentTitle = title
        trailing.accessibilityIdentifier = identifier
        // Same identifier: the new action replaces the old one.
        trailing.addAction(UIAction(identifier: Self.trailingAction) { _ in action() }, for: .primaryActionTriggered)
        retitles += 1
        let retitle = retitles
        // Shown or not is `setTrailingShown`'s; this fade only runs on a shown control.
        guard animated, trailing.isUserInteractionEnabled else {
            // No fade: the word is set now, after any fade still drawing ends (a word never
            // changes while it shows).
            trailing.layer.removeAnimation(forKey: "opacity")
            setTrailingWord(configuration)
            if trailing.isUserInteractionEnabled { trailing.alpha = 1 }
            return
        }
        pendingWord = configuration
        UIView.animate(withDuration: Motion.stepFadeOut, delay: 0, options: [.curveLinear, .allowUserInteraction, .beginFromCurrentState]) {
            self.trailing.alpha = 0
        } completion: { _ in
            // Overtaken by a newer word, or by the control coming or going: that one set it.
            guard retitle == self.retitles, let word = self.pendingWord else { return }
            self.setTrailingWord(word)
            UIView.animate(withDuration: Motion.suggestionFade, delay: 0, options: [.curveLinear, .allowUserInteraction, .beginFromCurrentState]) {
                self.trailing.alpha = 1
            }
        }
    }

    /// The word's configuration at its new width, with nothing animating; no word is pending after.
    private func setTrailingWord(_ configuration: UIButton.Configuration) {
        pendingWord = nil
        UIView.performWithoutAnimation {
            trailing.configuration = configuration
            layoutIfNeeded()
        }
    }

    /// The trailing control (a conversation's Show All or Hide Again), for VoiceOver's focus.
    var trailingControl: UIView { trailing }

    /// Counts `retitleTrailing` calls: a fade that a newer word overtook leaves the button to it.
    private var retitles = 0
    /// The word a fade-out is taking the control to: while it is set, the control's opacity is
    /// that fade's, not `setTrailingShown`'s (Codex code rounds 3 and 4).
    private var pendingWord: UIButton.Configuration?

    /// The trailing control's one action, replaced whole by `retitleTrailing`.
    private static let trailingAction = UIAction.Identifier("chat.header.trailing")

    /// The trailing control (a conversation's Hide Again) comes and goes in a quick fade, out of
    /// VoiceOver's and the finger's way while gone. Configure it first (`setTrailing`).
    func setTrailingShown(_ shown: Bool, animated: Bool) {
        let changes = trailing.isUserInteractionEnabled != shown
        guard changes || (pendingWord == nil && (shown ? trailing.alpha < 1 : trailing.alpha > 0)) else { return }
        if changes, let word = pendingWord {
            // Coming or going mid word change: the fade-out stops where it has the word unseen
            // (its target, 0), the new word is set, and this fade is the only one.
            retitles += 1
            trailing.layer.removeAnimation(forKey: "opacity")
            setTrailingWord(word)
        }
        trailing.isUserInteractionEnabled = shown
        trailing.accessibilityElementsHidden = !shown
        trailing.isAccessibilityElement = shown
        // The title and the control never overlap, even mid fade: the title gives the room back
        // before the control fades in, and takes the room only once the control has faded out.
        let titleMoves = titleBeforeTrailing.map { $0.isActive != shown } ?? false
        if shown, titleMoves {
            titleBeforeTrailing?.isActive = true
            UIView.performWithoutAnimation { row.layoutIfNeeded() }
        }
        if animated {
            // `Motion.quick`'s curve as a Core Animation spring: drawn at the screen's rate, where
            // UIKit's stepping of the SwiftUI animation ran at 60 Hz on a 120 Hz phone.
            Motion.animate(spring: .snappy(duration: 0.15)) {
                self.trailing.alpha = shown ? 1 : 0
            } completion: {
                // Shown again meanwhile: that call kept the room.
                guard !shown, titleMoves, !self.trailing.isUserInteractionEnabled else { return }
                self.titleBeforeTrailing?.isActive = false
                Motion.animate(spring: .snappy(duration: 0.15)) { self.row.layoutIfNeeded() }
            }
        } else {
            trailing.alpha = shown ? 1 : 0
            if !shown, titleMoves { titleBeforeTrailing?.isActive = false }
        }
    }

    func setSeparated(_ separated: Bool) {
        guard (hairline.alpha > 0.5) != separated else { return }
        hairline.alpha = separated ? 1 : 0
    }
}

/// A header control. Back before a leading title (`fitsChevron`) draws only its chevron's width,
/// so the title sits one chevron away, and its tap target grows into the margin before it to stay
/// 44 points wide (docs/ui-reference.md: the tappable area, not only the frame).
final class HeaderButton: UIButton {
    /// How far the tap target reaches past the frame's leading edge.
    private var leadingReach: CGFloat = 0
    private var slot: NSLayoutConstraint?

    /// Back's width beside a leading title: the chevron and a hair of room.
    static let backSlot: CGFloat = 28

    func fitsChevron() {
        guard slot == nil else { return }
        // The minimum width `configure` gave every control gives way to the slot.
        for constraint in constraints where constraint.firstAttribute == .width && constraint.relation == .greaterThanOrEqual {
            constraint.isActive = false
        }
        let width = widthAnchor.constraint(equalToConstant: Self.backSlot)
        width.isActive = true
        slot = width
        leadingReach = Metrics.tapTarget - Self.backSlot
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard leadingReach > 0 else { return super.point(inside: point, with: event) }
        let rtl = effectiveUserInterfaceLayoutDirection == .rightToLeft
        var area = bounds
        area.size.width += leadingReach
        if !rtl { area.origin.x -= leadingReach }
        return area.contains(point)
    }
}

/// What the list asks of whoever shows it.
@MainActor
protocol ConversationListHost: AnyObject {
    func listOpen(_ conversation: UUID)
    func listNewMessage()
    func listDone()
    func listAddFriend()
    /// The Passport: the account, friends, Sign Out and Delete Account.
    func listShowPassport()
    /// Start Fresh, tapped on the list of a phone without the account key: the Passport opens
    /// with the confirmation up (docs/research/new-device-keys.md §3.2).
    func listStartFresh()
    /// Use Another Device on the list of a phone without the account key: the Passport opens
    /// with the code (key-recovery-design §4.2).
    func listUseAnotherDevice()
    /// The Scan Code row of a signed-in device while another shows a code: the scanner.
    func listScanJoinCode()
    func listShowRequests()
    /// More items for a conversation's menu (Report, Block).
    func listMenuItems(for conversation: UUID) -> [UIMenuElement]
    var listShowsDone: Bool { get }
    var listCanAddFriend: Bool { get }
    var listCanShowPassport: Bool { get }
}

/// The conversation list: pinned people as large avatars on top, then rows by recency, bold with
/// a dot when unread, with what waits (requests, an unsent message, no connection) said once at
/// the top. Swipe a row for Pin, Mark Unread, Mute and Delete; hold it for the same as a menu.
final class ConversationListViewController: UIViewController, UICollectionViewDelegate, UISearchTextFieldDelegate {
    private let model: any MessagesUIModel
    private weak var host: (any ConversationListHost)?
    private let header = ChatHeaderView()
    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
    private let emptyState = ListEmptyView()
    private var summaries: [UUID: ChatSummary] = [:]
    private var pinned: [ChatSummary] = []
    private var query = ""
    private var openInterval: OSSignpostIntervalState?
    private var hasDrawn = false
    /// Once a second while a row on screen shows a running countdown: only those rows' digits
    /// move (ui-motion §5.6: nothing ticks off screen).
    private(set) var countdownTicker: Timer?
    private var banner: String?
    /// The Passport's picture in the header: the user's own avatar.
    private var passportAvatar: ChatAvatarView?
    private var setup: ChatSetup?
    private var joinAvailable = false
    private var pendingJoinIsPad: Bool?
    private var setupProblemIsOffline: Bool?
    private var requestCount = 0
    /// New activity would move rows while the person scrolls or swipes one: the list keeps its
    /// order until their hands are off it, then moves once (docs/state-rules.md, "Messages: list
    /// order").
    private var reorderWaits = false
    /// A look again at a waiting order is due: a finger resting on the list ends with no scroll
    /// callback, so the wait checks every `FixedChoices.messagesReorderRecheck` until it is gone.
    private var reorderRecheck = false
    /// Model changes arrived while the list was out of a window: rebuilt once when visible again.
    private var isStale = false

    #if DEBUG
    private(set) var fullRefreshesForTest = 0
    private(set) var incrementalRefreshesForTest = 0
    private(set) var lastReconfiguredCountForTest = 0
    private(set) var lastReconfiguredItemsForTest: [Item] = []
    var isStaleForTest: Bool {
        get { isStale }
        set { isStale = newValue }
    }
    var hasDrawnForTest: Bool { hasDrawn }
    /// The pinned grid's tiles on screen, in order.
    var pinnedTilesForTest: [PinnedTile] {
        pinnedCellForTest?.tilesForTest ?? []
    }
    /// The pinned grid's cell on screen.
    var pinnedCellForTest: PinnedCell? {
        dataSource.indexPath(for: .pinned).flatMap { collectionView.cellForItem(at: $0) as? PinnedCell }
    }
    /// The row on screen for a conversation, if it is laid out.
    func rowCellForTest(_ id: UUID) -> ConversationRowCell? {
        dataSource.indexPath(for: .conversation(id)).flatMap { collectionView.cellForItem(at: $0) as? ConversationRowCell }
    }
    var snapshotItemsForTest: [Item] { dataSource.snapshot().itemIdentifiers }
    var conversationIDsForTest: [UUID] {
        dataSource.snapshot().itemIdentifiers.compactMap { item in
            if case .conversation(let id) = item { id } else { nil }
        }
    }
    func shownRowAccessibilityLabelForTest(_ id: UUID) -> String? {
        guard let indexPath = dataSource.indexPath(for: .conversation(id)) else { return nil }
        return collectionView.cellForItem(at: indexPath)?.accessibilityLabel
    }
    #endif

    nonisolated enum Item: Hashable, Sendable {
        case search
        /// This phone is still setting up (review N4): one line over the history it has.
        case setup
        /// Another device of the account shows a code: "Scan Code for New iPhone".
        case joinScan
        case banner
        case requests
        case pinned
        case conversation(UUID)
        case noMatches
    }

    init(model: any MessagesUIModel, host: any ConversationListHost) {
        self.model = model
        self.host = host
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.refreshJoins()
        model.listAppears()
        refreshIfStale()
        header.crossfade(with: transitionCoordinator, appearing: true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        header.crossfade(with: transitionCoordinator, appearing: false)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopCountdownTicker()
    }

    // MARK: Countdowns in the rows

    /// A row prepared ahead of the scroll (prefetch) comes on screen here: its countdown starts
    /// the ticker if a tick already stopped it while the row was off screen.
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let row = cell as? ConversationRowCell, row.countdown != nil { startCountdownTickerIfNeeded() }
    }

    /// Starts the ticker when a row with a running countdown is on screen.
    func startCountdownTickerIfNeeded() {
        guard countdownTicker == nil, viewIfLoaded?.window != nil else { return }
        let now = Date()
        guard summaries.values.contains(where: { $0.countdown?.isRunning(at: now) == true }) else { return }
        // On the next whole second, as the bubbles tick, so a row and its chat never disagree.
        let timer = Timer(fire: Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970)), interval: 1, repeats: true) { [weak self] timer in
            let alive = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return false }
                self.tickCountdowns()
                return true
            }
            if !alive { timer.invalidate() }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        countdownTicker = timer
    }

    func stopCountdownTicker() {
        countdownTicker?.invalidate()
        countdownTicker = nil
    }

    /// One tick: the visible rows' digits; stops once no row on screen counts.
    func tickCountdowns(now: Date = Date()) {
        guard viewIfLoaded?.window != nil else {
            stopCountdownTicker()
            return
        }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesCountdownTick)
        var counting = false
        for cell in collectionView.visibleCells {
            guard let row = cell as? ConversationRowCell, row.countdown != nil else { continue }
            if row.tickCountdown(now: now) { counting = true }
        }
        Signposts.signposter.endInterval(Signposts.messagesCountdownTick, interval)
        if !counting { stopCountdownTicker() }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesOpen)
        Paper.apply(to: view)
        view.accessibilityIdentifier = "messages.list"
        // Beside the page the pane's own picker already says "Messages".
        if host?.listShowsDone == true { header.setTitle(MessagesWording.title) }
        header.setLeading(symbol: "square.and.pencil", label: MessagesWording.newMessage, identifier: "messages.new") { [weak self] in
            self?.host?.listNewMessage()
        }
        // Add Friends beside New Message, always (docs/research/add-friends-redesign.md §3.5).
        if host?.listCanAddFriend == true {
            header.addLeading(symbol: Glyph.addFriend.rawValue, label: MessagesWording.addFriend, identifier: "messages.addFriends") { [weak self] in
                self?.host?.listAddFriend()
            }
        }
        if host?.listShowsDone == true {
            header.setTrailing(title: MessagesWording.done, identifier: "messages.done") { [weak self] in self?.host?.listDone() }
        }
        // Signed in, the Passport is the user's own picture, trailing (owner, 2026-12-07).
        if host?.listCanShowPassport == true {
            passportAvatar = header.addTrailingAvatar(label: MessagesWording.passport, identifier: "messages.passport") { [weak self] in
                self?.host?.listShowPassport()
            }
            passportAvatar?.show(model.me)
        }

        var configuration = UICollectionLayoutListConfiguration(appearance: .plain)
        configuration.backgroundColor = .clear
        configuration.showsSeparators = true
        configuration.separatorConfiguration.color = Palette.paperHairline
        configuration.itemSeparatorHandler = { [weak self] indexPath, separator in
            var separator = separator
            guard let self, let item = self.dataSource.itemIdentifier(for: indexPath) else { return separator }
            // Lines only between conversations, from the text's one edge to its other.
            if case .conversation = item {
                separator.topSeparatorVisibility = .hidden
                separator.bottomSeparatorInsets.leading = ConversationRowCell.textInset
                separator.bottomSeparatorInsets.trailing = Spacing.l
            } else {
                separator.topSeparatorVisibility = .hidden
                separator.bottomSeparatorVisibility = .hidden
            }
            return separator
        }
        configuration.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(at: indexPath, leading: true) }
        configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in self?.swipeActions(at: indexPath, leading: false) }
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout.list(using: configuration))
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .onDrag
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.accessibilityIdentifier = "messages.rows"

        let row = UICollectionView.CellRegistration<ConversationRowCell, UUID> { [weak self] cell, _, id in
            guard let self, let summary = self.summaries[id] else { return }
            cell.show(summary, now: Date(), showsPin: summary.isPinned && self.pinned.isEmpty)
            cell.pinMoves = { [weak self] in self?.pinMoves(for: id) ?? [] }
            if cell.countdown != nil { self.startCountdownTickerIfNeeded() }
            // A swipe put away: an order that waited for it moves now, after the row has settled.
            cell.onSwipeEnded = { [weak self] in DispatchQueue.main.async { self?.reorderIfWaiting() } }
        }
        let search = UICollectionView.CellRegistration<ListSearchCell, Int> { [weak self] cell, _, _ in
            cell.field.delegate = self
            cell.onChange = { [weak self] text in self?.search(text) }
        }
        let line = UICollectionView.CellRegistration<ListLineCell, Item> { [weak self] cell, _, item in
            guard let self else { return }
            switch item {
            case .banner: cell.show(symbol: "wifi.slash", text: self.banner ?? "", isAction: false, identifier: "messages.banner")
            case .setup:
                // A wait is said; a choice to make leads to it (the Passport).
                let setup = self.setup ?? .publishing
                let choice = setup == .keyMissing || setup == .tooManyDevices
                // Setup cannot reach the server: the row says so (and still leads to the Passport).
                let problem = self.model.setupProblemIsOffline
                cell.show(
                    symbol: problem == true ? Glyph.offline.rawValue : setup == .tooManyDevices ? "exclamationmark.icloud" : "icloud.and.arrow.down",
                    text: problem.map { $0 ? JoinWording.offline : JoinWording.unreachable } ?? MessagesWording.setupTitle(setup),
                    isAction: choice, identifier: "messages.setupLine"
                )
            case .requests:
                cell.show(symbol: Glyph.requests.rawValue, text: MessagesWording.requests(self.requestCount), isAction: true,
                          identifier: "messages.requests")
            case .joinScan:
                cell.show(symbol: Glyph.scanCode.rawValue, text: JoinWording.scanRow(isPad: self.pendingJoinIsPad == true), isAction: true,
                          identifier: "messages.joinScan")
            case .noMatches: cell.show(symbol: nil, text: MessagesWording.noMatches, isAction: false, identifier: "messages.noMatches")
            default: break
            }
        }
        let pinnedCell = UICollectionView.CellRegistration<PinnedCell, Int> { [weak self] cell, _, _ in
            guard let self else { return }
            cell.show(self.pinned, open: { [weak self] id in self?.host?.listOpen(id) }, menu: { [weak self] id in self?.menu(for: id) })
            cell.onOrder = { [weak self] order in self?.model.setPinOrder(order) }
        }
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { collectionView, indexPath, item in
            switch item {
            case .conversation(let id): collectionView.dequeueConfiguredReusableCell(using: row, for: indexPath, item: id)
            case .search: collectionView.dequeueConfiguredReusableCell(using: search, for: indexPath, item: 0)
            case .pinned: collectionView.dequeueConfiguredReusableCell(using: pinnedCell, for: indexPath, item: 0)
            case .banner, .setup, .joinScan, .requests, .noMatches: collectionView.dequeueConfiguredReusableCell(using: line, for: indexPath, item: item)
            }
        }

        emptyState.onAction = { [weak self] in self?.host?.listAddFriend() }
        emptyState.onScanJoinCode = { [weak self] in
            Signposts.signposter.emitEvent(Signposts.joinOpen, "emptyList")
            self?.host?.listScanJoinCode()
        }
        emptyState.onStartFresh = { [weak self] in
            Signposts.signposter.emitEvent(Signposts.messagesSetupBanner, "startFresh")
            self?.host?.listStartFresh()
        }
        emptyState.onSetupAction = { [weak self] in
            guard let self else { return }
            if self.setup == .keyMissing, self.joinAvailable {
                Signposts.signposter.emitEvent(Signposts.joinOpen, "list")
                self.host?.listUseAnotherDevice()
            } else if self.setup == .keyMissing {
                Signposts.signposter.emitEvent(Signposts.messagesSetupBanner, "startFresh")
                self.host?.listStartFresh()
            } else {
                self.showSetup()
            }
        }
        for subview in [collectionView!, emptyState, header] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: header.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyState.topAnchor.constraint(equalTo: header.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            emptyState.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ConversationListViewController, _) in
            controller.refresh(animated: false)
            // Every row lays out again at the new size now (a row's name takes its own line at
            // the accessibility sizes), not only the rows whose content changes next.
            var snapshot = controller.dataSource.snapshot()
            snapshot.reconfigureItems(snapshot.itemIdentifiers)
            controller.dataSource.apply(snapshot, animatingDifferences: false)
            controller.collectionView.collectionViewLayout.invalidateLayout()
        }
        registerForTraitChanges([UITraitHorizontalSizeClass.self]) { (controller: ConversationListViewController, _) in
            if controller.viewIfLoaded?.window != nil {
                controller.refreshIfStale()
            }
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sceneWillEnterForeground(_:)),
            name: UIScene.willEnterForegroundNotification,
            object: nil
        )
        MessagesObservation.track(self) { [weak self] in
            guard let self else { return }
            if self.viewIfLoaded?.window == nil {
                self.isStale = true
                self.observeModelWhileStale()
                return
            }
            self.refresh(animated: self.hasDrawn)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        collectionView.contentInset.bottom = view.safeAreaInsets.bottom + Spacing.l
        collectionView.verticalScrollIndicatorInsets.bottom = view.safeAreaInsets.bottom
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let openInterval {
            Signposts.signposter.endInterval(Signposts.messagesOpen, openInterval)
            self.openInterval = nil
        }
        hasDrawn = true
        startCountdownTickerIfNeeded()
        #if DEBUG
        // Frame strips (`-PlainAnimationSpeed`, `MessagesListOrderTests`): the window's animations
        // run at that share of their speed, so screenshots sample a row's move.
        if let speed = Self.debugAnimationSpeed, speed > 0 { view.window?.layer.speed = speed }
        #endif
    }

    #if DEBUG
    private static let debugAnimationSpeed: Float? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainAnimationSpeed"), index + 1 < arguments.count else { return nil }
        return Float(arguments[index + 1])
    }()
    #endif

    // MARK: Rows

    /// Reads every `model` property that `refresh(animated:)` and `emptyState.show(...)` read,
    /// without touching the list, so `withObservationTracking` stays armed for future changes
    /// while the view is out of a window and marked stale.
    private func observeModelWhileStale() {
        _ = model.conversations
        _ = model.connection
        _ = model.me
        _ = model.requestCount
        _ = model.setup
        _ = model.joinAvailable
        _ = model.pendingJoinIsPad
        _ = model.setupProblemIsOffline
    }

    private func refreshIfStale() {
        guard isStale else { return }
        refresh(animated: false)
        isStale = false
    }

    @objc private func sceneWillEnterForeground(_ notification: Notification) {
        guard let window = viewIfLoaded?.window else { return }
        if let scene = notification.object as? UIScene, let myScene = window.windowScene, scene !== myScene {
            return
        }
        refreshIfStale()
    }

    private func refresh(animated: Bool) {
        #if DEBUG
        DebugTouchLog.note("list refresh animated=\(animated)")
        #endif
        let oldRequestCount = requestCount
        let oldBanner = banner
        let oldSetup = setup
        let oldJoinAvailable = joinAvailable
        let oldPendingJoinIsPad = pendingJoinIsPad
        let oldSetupProblemIsOffline = setupProblemIsOffline
        let oldPinned = pinned
        // Plain Team's row before its trust and first message is not a row yet.
        let all = model.conversations.filter { !$0.hidesFromList }
        let connection = model.connection
        passportAvatar?.show(model.me)
        requestCount = model.requestCount
        let waiting = all.filter(\.isWaitingToSend).count
        banner = MessagesWording.connection(connection).map { waiting > 0 ? "\($0) \(MessagesWording.waiting(waiting))" : $0 }
        setup = model.setup
        joinAvailable = model.joinAvailable
        pendingJoinIsPad = model.pendingJoinIsPad
        setupProblemIsOffline = model.setupProblemIsOffline
        let old = summaries
        summaries = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let searching = !query.isEmpty
        let shown = searching ? all.filter { Self.matches($0, query) } : all
        // The pinned people are large avatars on top; at accessibility sizes, and while searching,
        // they are rows like the rest, in front (`messages-placement.md`, "Large text").
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let grid = !searching && !large
        pinned = grid ? Array(Self.pinnedInOrder(shown).prefix(FixedChoices.messagesMaxPinned)) : []
        let pinnedIDs = Set(pinned.map(\.id))
        var rows = Self.ordered(shown.filter { !pinnedIDs.contains($0.id) }, engineOrder: all.map(\.id))
        let currentSnapshot = dataSource.snapshot()
        let before = currentSnapshot.itemIdentifiers.compactMap { item -> UUID? in
            if case .conversation(let id) = item { id } else { nil }
        }
        let moves = Self.moves(rows.map(\.id), from: before)
        reorderWaits = false
        if moves, hasDrawn, !searching, isHandsOn {
            rows = Self.held(rows, places: before)
            reorderWaits = true
            scheduleReorderRecheck()
            Signposts.signposter.emitEvent(Signposts.messagesListReorder, "waits")
        }

        let isEmpty = all.isEmpty && requestCount == 0
        emptyState.isHidden = !isEmpty
        emptyState.showsAction = host?.listCanAddFriend ?? false
        emptyState.show(setup: setup, joinAvailable: joinAvailable, problemIsOffline: setupProblemIsOffline, scanIsPad: pendingJoinIsPad)
        collectionView.isHidden = isEmpty
        isStale = false

        if !isEmpty, !searching, hasDrawn, currentSnapshot.sectionIdentifiers == [0] {
            var newFixed: [Item] = [.search]
            if setup != nil { newFixed.append(.setup) }
            if setup == nil, pendingJoinIsPad != nil { newFixed.append(.joinScan) }
            if banner != nil { newFixed.append(.banner) }
            if requestCount > 0 { newFixed.append(.requests) }
            if !pinned.isEmpty { newFixed.append(.pinned) }
            let rowIDs = rows.map(\.id)
            if rowIDs == before {
                let currentFixed = currentSnapshot.itemIdentifiers.filter {
                    if case .conversation = $0 { return false }
                    return true
                }
                if currentFixed == newFixed {
                    var changed: [Item] = rows.filter { old[$0.id] != nil && old[$0.id] != $0 }.map { .conversation($0.id) }
                    for fixed in [Item.setup, .joinScan, .banner, .requests, .pinned]
                        where currentSnapshot.indexOfItem(fixed) != nil {
                        let contentChanged = fixedRowChanged(
                            fixed,
                            oldSetup: oldSetup,
                            oldPendingJoinIsPad: oldPendingJoinIsPad,
                            oldJoinAvailable: oldJoinAvailable,
                            oldSetupProblemIsOffline: oldSetupProblemIsOffline,
                            oldBanner: oldBanner,
                            oldRequestCount: oldRequestCount,
                            oldPinned: oldPinned
                        )
                        if contentChanged { changed.append(fixed) }
                    }
                    var snapshot = currentSnapshot
                    if !changed.isEmpty { snapshot.reconfigureItems(changed) }
                    #if DEBUG
                    incrementalRefreshesForTest += 1
                    lastReconfiguredCountForTest = changed.count
                    lastReconfiguredItemsForTest = changed
                    #endif
                    dataSource.apply(snapshot, animatingDifferences: false)
                    return
                }
            }
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
        snapshot.appendSections([0])
        var changedItems: [Item] = []
        if !isEmpty {
            snapshot.appendItems([.search])
            if setup != nil, !searching { snapshot.appendItems([.setup]) }
            if setup == nil, pendingJoinIsPad != nil, !searching { snapshot.appendItems([.joinScan]) }
            if banner != nil { snapshot.appendItems([.banner]) }
            if requestCount > 0, !searching { snapshot.appendItems([.requests]) }
            if !pinned.isEmpty { snapshot.appendItems([.pinned]) }
            snapshot.appendItems(rows.map { .conversation($0.id) })
            if searching, rows.isEmpty { snapshot.appendItems([.noMatches]) }
            var changed: [Item] = rows.filter { old[$0.id] != nil && old[$0.id] != $0 }.map { .conversation($0.id) }
            for fixed in [Item.setup, .joinScan, .banner, .requests, .pinned] where snapshot.indexOfItem(fixed) != nil
                && currentSnapshot.indexOfItem(fixed) != nil { changed.append(fixed) }
            changedItems = changed
            snapshot.reconfigureItems(changed)
        }
        #if DEBUG
        fullRefreshesForTest += 1
        lastReconfiguredCountForTest = changedItems.count
        lastReconfiguredItemsForTest = changedItems
        #endif
        if moves, !reorderWaits, animated, hasDrawn, !searching {
            // A row moving up with new activity: the list's own move, once; under Reduce Motion
            // the rows take their places inside one crossfade.
            Signposts.signposter.emitEvent(Signposts.messagesListReorder, "moved")
            if Motion.prefersCrossfade {
                Motion.crossfade(collectionView) { [dataSource] in dataSource?.apply(snapshot, animatingDifferences: false) }
            } else {
                dataSource.apply(snapshot, animatingDifferences: true)
            }
            return
        }
        dataSource.apply(snapshot, animatingDifferences: animated && !Motion.prefersCrossfade)
    }

    private func fixedRowChanged(
        _ item: Item,
        oldSetup: ChatSetup?,
        oldPendingJoinIsPad: Bool?,
        oldJoinAvailable: Bool,
        oldSetupProblemIsOffline: Bool?,
        oldBanner: String?,
        oldRequestCount: Int,
        oldPinned: [ChatSummary]
    ) -> Bool {
        switch item {
        case .setup:
            setup != oldSetup || pendingJoinIsPad != oldPendingJoinIsPad || joinAvailable != oldJoinAvailable
                || setupProblemIsOffline != oldSetupProblemIsOffline
        case .joinScan:
            setup != oldSetup || pendingJoinIsPad != oldPendingJoinIsPad || joinAvailable != oldJoinAvailable
        case .banner:
            banner != oldBanner
        case .requests:
            requestCount != oldRequestCount
        case .pinned:
            // Only what a tile draws: a pinned chat's draft or date changing must not touch it.
            pinned.map(PinnedTile.Look.init) != oldPinned.map(PinnedTile.Look.init)
        default:
            false
        }
    }

    /// The pinned chats of `rows` in the account's pin order (`ChatSummary.pinOrder`); a model
    /// with no order keeps the list's.
    static func pinnedInOrder(_ rows: [ChatSummary]) -> [ChatSummary] {
        rows.enumerated().filter(\.element.isPinned)
            .sorted { ($0.element.pinOrder ?? .max, $0.offset) < ($1.element.pinOrder ?? .max, $1.offset) }
            .map(\.element)
    }

    /// The list's rows in their order (docs/state-rules.md, "Messages: list order"): pinned
    /// people past the grid's room first, in pin order, then newest activity first
    /// (`ChatSummary.date`, the engine's stored time of the latest message); equal times keep
    /// the engine's order.
    static func ordered(_ rows: [ChatSummary], engineOrder: [UUID]) -> [ChatSummary] {
        let place = Dictionary(engineOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.sorted { first, second in
            if first.isPinned != second.isPinned { return first.isPinned }
            if first.isPinned, first.pinOrder != second.pinOrder { return (first.pinOrder ?? .max) < (second.pinOrder ?? .max) }
            if first.date != second.date { return first.date > second.date }
            return place[first.id, default: .max] < place[second.id, default: .max]
        }
    }

    /// Whether `rows` puts any two rows the list shows now (`shown`) in another order.
    static func moves(_ rows: [UUID], from shown: [UUID]) -> Bool {
        let kept = Set(rows), wasShown = Set(shown)
        return rows.filter { wasShown.contains($0) } != shown.filter { kept.contains($0) }
    }

    /// `rows` while the person's hands are on the list: the rows it shows keep their places, and
    /// one new to it leads (it is the newest).
    static func held(_ rows: [ChatSummary], places shown: [UUID]) -> [ChatSummary] {
        let place = Dictionary(shown.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.filter { place[$0.id] == nil } + rows.filter { place[$0.id] != nil }.sorted { place[$0.id]! < place[$1.id]! }
    }

    /// The person is moving the list or has a row's swipe actions out.
    private var isHandsOn: Bool {
        collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
            || collectionView.visibleCells.contains { $0.configurationState.isSwiped }
    }

    /// The order that waited for the person's hands takes its place now.
    private func reorderIfWaiting() {
        guard reorderWaits, !isHandsOn else { return }
        if viewIfLoaded?.window == nil {
            reorderWaits = false
            isStale = true
            return
        }
        refresh(animated: true)
    }

    private func scheduleReorderRecheck() {
        guard !reorderRecheck else { return }
        reorderRecheck = true
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.messagesReorderRecheck) { [weak self] in
            guard let self else { return }
            self.reorderRecheck = false
            guard self.reorderWaits else { return }
            if self.isHandsOn { self.scheduleReorderRecheck() } else { self.reorderIfWaiting() }
        }
    }

    func collectionView(_ collectionView: UICollectionView, didHighlightItemAt indexPath: IndexPath) {
        #if DEBUG
        DebugTouchLog.note("list highlight \(indexPath.item)")
        #endif
    }

    func collectionView(_ collectionView: UICollectionView, didUnhighlightItemAt indexPath: IndexPath) {
        #if DEBUG
        DebugTouchLog.note("list unhighlight \(indexPath.item)")
        #endif
        DispatchQueue.main.async { [weak self] in self?.reorderIfWaiting() }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { reorderIfWaiting() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        reorderIfWaiting()
    }

    static func matches(_ summary: ChatSummary, _ query: String) -> Bool {
        summary.title.localizedCaseInsensitiveContains(query) || summary.preview.localizedCaseInsensitiveContains(query)
            || summary.people.contains { $0.handle.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query) }
    }

    private func search(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed != query else { return }
        query = trimmed
        Signposts.signposter.emitEvent(Signposts.messagesSearch)
        refresh(animated: false)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        #if DEBUG
        DebugTouchLog.note("list select \(indexPath.item)")
        #endif
        collectionView.deselectItem(at: indexPath, animated: true)
        switch dataSource.itemIdentifier(for: indexPath) {
        case .conversation(let id): host?.listOpen(id)
        case .requests: host?.listShowRequests()
        case .setup: showSetup()
        case .joinScan:
            Signposts.signposter.emitEvent(Signposts.joinOpen, "row")
            host?.listScanJoinCode()
        default: break
        }
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        switch dataSource.itemIdentifier(for: indexPath) {
        case .conversation, .requests, .joinScan: true
        case .setup: setup == .keyMissing || setup == .tooManyDevices
        default: false
        }
    }

    /// The setup's choices: the Passport's setup rows.
    private func showSetup() {
        Signposts.signposter.emitEvent(Signposts.messagesSetupBanner)
        host?.listShowPassport()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        header.setSeparated(scrollView.contentOffset.y > 1)
    }

    // MARK: Actions

    private func swipeActions(at indexPath: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
        guard case .conversation(let id) = dataSource.itemIdentifier(for: indexPath), let summary = summaries[id] else { return nil }
        var actions: [UIContextualAction] = []
        func action(_ title: String, _ symbol: String, _ color: UIColor, style: UIContextualAction.Style = .normal, _ run: @escaping () -> Void) {
            let action = UIContextualAction(style: style, title: title) { _, _, done in
                run()
                done(true)
            }
            action.image = UIImage(systemName: symbol)
            action.backgroundColor = color
            actions.append(action)
        }
        let capabilities = model.capabilities
        if leading {
            if capabilities.contains(.markUnread) || summary.isUnread {
                action(summary.isUnread ? MessagesWording.markRead : MessagesWording.markUnread,
                       summary.isUnread ? "message" : "message.badge", Palette.accent) { [weak self] in self?.toggleUnread(id) }
            }
            if capabilities.contains(.pin) {
                action(summary.isPinned ? MessagesWording.unpin : MessagesWording.pin, summary.isPinned ? "pin.slash" : "pin",
                       Palette.swipePin) { [weak self] in self?.togglePin(id) }
            }
        } else {
            action(MessagesWording.delete, "trash", .systemRed) { [weak self] in self?.confirmDelete(id) }
            action(summary.isMuted() ? MessagesWording.unmute : MessagesWording.mute, summary.isMuted() ? "bell" : "bell.slash",
                   Palette.swipeMute) { [weak self] in self?.toggleMute(id, from: indexPath) }
        }
        guard !actions.isEmpty else { return nil }
        let configuration = UISwipeActionsConfiguration(actions: actions)
        // Delete asks first: a full swipe must not run it.
        configuration.performsFirstActionWithFullSwipe = leading
        return configuration
    }

    private func toggleUnread(_ id: UUID) {
        guard let summary = summaries[id] else { return }
        Signposts.signposter.emitEvent(Signposts.messagesListAction, "\(summary.isUnread ? "markRead" : "markUnread")")
        if summary.isUnread { model.markRead(id) } else { model.markUnread(id) }
    }

    /// VoiceOver's Move Before and Move After on a pinned row (the accessibility sizes, where the
    /// pinned are rows): its neighbours in pin order. None while searching, or with the grid up
    /// (its tiles carry their own).
    private func pinMoves(for id: UUID) -> [UIAccessibilityCustomAction] {
        guard query.isEmpty, pinned.isEmpty else { return [] }
        let order = Self.pinnedInOrder(model.conversations.filter { !$0.hidesFromList }).map(\.id)
        guard let index = order.firstIndex(of: id), order.count > 1 else { return [] }
        func name(_ other: UUID) -> String {
            guard let summary = summaries[other] else { return "" }
            return summary.isGroup ? summary.title : (summary.title.split(separator: " ").first.map(String.init) ?? summary.title)
        }
        func move(by step: Int) -> Bool {
            guard let moved = PinnedGrid.moving(id, by: step, in: order) else { return false }
            Signposts.signposter.emitEvent(Signposts.messagesPinReorder, "voiceOver")
            model.setPinOrder(moved)
            return true
        }
        var actions: [UIAccessibilityCustomAction] = []
        if index > 0 {
            actions.append(UIAccessibilityCustomAction(name: MessagesWording.movePinBefore(name(order[index - 1]))) { _ in move(by: -1) })
        }
        if index + 1 < order.count {
            actions.append(UIAccessibilityCustomAction(name: MessagesWording.movePinAfter(name(order[index + 1]))) { _ in move(by: 1) })
        }
        return actions
    }

    private func togglePin(_ id: UUID) {
        guard let summary = summaries[id] else { return }
        if !summary.isPinned, model.conversations.filter(\.isPinned).count >= FixedChoices.messagesMaxPinned {
            return Haptic.nothingThere.play(in: view)
        }
        Signposts.signposter.emitEvent(Signposts.messagesListAction, "\(summary.isPinned ? "unpin" : "pin")")
        model.setPinned(!summary.isPinned, for: id)
    }

    private func toggleMute(_ id: UUID, from indexPath: IndexPath?) {
        guard let summary = summaries[id] else { return }
        if summary.isMuted() {
            Signposts.signposter.emitEvent(Signposts.messagesListAction, "unmute")
            return model.setMute(nil, for: id)
        }
        let sheet = UIAlertController(title: nil, message: summary.isGroup ? MessagesWording.mutedGroupNote : nil, preferredStyle: .actionSheet)
        for mute in ChatMute.allCases {
            sheet.addAction(UIAlertAction(title: MessagesWording.mute(mute), style: .default) { [weak self] _ in
                Signposts.signposter.emitEvent(Signposts.messagesListAction, "mute")
                self?.model.setMute(mute, for: id)
            })
        }
        sheet.addAction(UIAlertAction(title: MessagesWording.cancel, style: .cancel))
        sheet.popoverPresentationController?.sourceView = indexPath.flatMap { collectionView.cellForItem(at: $0) } ?? header
        present(sheet, animated: true)
    }

    private func confirmDelete(_ id: UUID) {
        guard let summary = summaries[id] else { return }
        let alert = UIAlertController(title: nil, message: MessagesWording.deleteConfirm(summary.title), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: MessagesWording.delete, style: .destructive) { [weak self] _ in
            Signposts.signposter.emitEvent(Signposts.messagesListAction, "delete")
            self?.model.delete(id)
            Haptic.close.play(in: self?.view)
        })
        alert.addAction(UIAlertAction(title: MessagesWording.cancel, style: .cancel))
        present(alert, animated: true)
    }

    /// The same actions as the swipes, for a long press and for VoiceOver.
    private func menu(for id: UUID) -> UIMenu? {
        guard let summary = summaries[id] else { return nil }
        let capabilities = model.capabilities
        var top: [UIMenuElement] = []
        if capabilities.contains(.pin) {
            top.append(UIAction(title: summary.isPinned ? MessagesWording.unpin : MessagesWording.pin,
                                image: UIImage(systemName: summary.isPinned ? "pin.slash" : "pin")) { [weak self] _ in self?.togglePin(id) })
        }
        if capabilities.contains(.markUnread) || summary.isUnread {
            top.append(UIAction(title: summary.isUnread ? MessagesWording.markRead : MessagesWording.markUnread,
                                image: UIImage(systemName: summary.isUnread ? "message" : "message.badge")) { [weak self] _ in self?.toggleUnread(id) })
        }
        if summary.isMuted() {
            top.append(UIAction(title: MessagesWording.unmute, image: UIImage(systemName: "bell")) { [weak self] _ in self?.toggleMute(id, from: nil) })
        } else {
            top.append(UIMenu(title: MessagesWording.mute, subtitle: summary.isGroup ? MessagesWording.mutedGroupNote : nil,
                              image: UIImage(systemName: "bell.slash"), children: ChatMute.allCases.map { mute in
                UIAction(title: MessagesWording.mute(mute)) { [weak self] _ in
                    Signposts.signposter.emitEvent(Signposts.messagesListAction, "mute")
                    self?.model.setMute(mute, for: id)
                }
            }))
        }
        let delete = UIAction(title: MessagesWording.delete, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
            self?.confirmDelete(id)
        }
        let more = host?.listMenuItems(for: id) ?? []
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: top), UIMenu(options: .displayInline, children: more), delete,
        ])
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, case .conversation(let id) = dataSource.itemIdentifier(for: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak self] _ in self?.menu(for: id) }
    }
}

// MARK: - Cells

/// A conversation's row: the unread dot, the avatar, the name and the time, two lines of the
/// last message, and what stands out about it (muted, waiting, not sent).
final class ConversationRowCell: UICollectionViewListCell {
    /// Where the picture starts: the search field's edge, and room for the unread dot.
    private static let avatarInset = Spacing.l + Spacing.s
    /// Where the name and the message start, and the hairline under them.
    static let textInset = avatarInset + MessagesDesign.listAvatar + Spacing.m

    private let dot = UIView()
    private let avatar = ChatAvatarView()
    private let title = UILabel()
    private let time = UILabel()
    private let preview = UILabel()
    private let state = UIImageView()
    private let count = UnreadCountBadge(color: MessagesDesign.unreadDot, digits: Palette.onAccentOnPaper)
    /// The count's room at the preview's end; the count itself sits on the preview's first line.
    private let countRoom = UIView()
    private lazy var countLine = count.centerYAnchor.constraint(equalTo: preview.firstBaselineAnchor)
    /// `@`: a group with an unread mention of the user or reply to them (group mentions).
    private let mentionMark = UIImageView(image: UIImage(glyph: .mention))
    private let top = UIStackView()
    /// A running countdown here (owner, 2026-12-14): its ring and the time left take the time
    /// label's place, drawn by the bubble's own ring and digits.
    private let countdownRing = CountdownRingView()
    private let countdownTime = UILabel()
    private var ringSide: NSLayoutConstraint?
    /// The countdown shown, while it runs; nil once it ends (the time label is back).
    private(set) var countdown: ChatRowCountdown?
    /// A pinned row's Move Before and Move After (pinned chats as rows: the accessibility sizes),
    /// asked when VoiceOver reads the actions, so the neighbours' names are always the current ones.
    var pinMoves: () -> [UIAccessibilityCustomAction] = { [] }

    override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
        get {
            let moves = pinMoves()
            return moves.isEmpty ? super.accessibilityCustomActions : (super.accessibilityCustomActions ?? []) + moves
        }
        set { super.accessibilityCustomActions = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        dot.backgroundColor = MessagesDesign.unreadDot
        dot.layer.cornerRadius = 5
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Palette.ink
        time.font = .preferredFont(forTextStyle: .footnote)
        time.adjustsFontForContentSizeCategory = true
        time.textColor = Palette.inkSecondary
        time.setContentHuggingPriority(.required, for: .horizontal)
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        preview.adjustsFontForContentSizeCategory = true
        preview.numberOfLines = 2
        state.contentMode = .center
        state.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
        state.setContentHuggingPriority(.required, for: .horizontal)
        state.setContentCompressionResistancePriority(.required, for: .horizontal)

        countdownTime.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .semibold)
        countdownTime.adjustsFontForContentSizeCategory = false
        countdownTime.textColor = Palette.accentOnPaper
        countdownTime.setContentHuggingPriority(.required, for: .horizontal)
        countdownTime.setContentCompressionResistancePriority(.required, for: .horizontal)
        countdownRing.setColors(ink: Palette.accentOnPaper, track: Palette.accentOnPaper.withAlphaComponent(0.22))
        countdownRing.translatesAutoresizingMaskIntoConstraints = false
        let side = countdownRing.widthAnchor.constraint(equalToConstant: 12)
        // Below required, so the stack's own zero width wins while the ring is hidden.
        side.priority = .init(999)
        ringSide = side
        NSLayoutConstraint.activate([side, countdownRing.heightAnchor.constraint(equalTo: countdownRing.widthAnchor)])
        // Ring and digits sit in the meta row on its first baseline: the ring, as tall as the
        // digits' cap height, rests on the baseline beside them.
        countdownRing.isHidden = true
        countdownTime.isHidden = true
        countdownTime.accessibilityIdentifier = "conversationRowCountdown"
        let meta = UIStackView(arrangedSubviews: [state, countdownRing, countdownTime, time])
        meta.spacing = Spacing.xs + Spacing.xxs
        meta.alignment = .firstBaseline
        top.addArrangedSubview(title)
        top.addArrangedSubview(meta)
        top.spacing = Spacing.xs + Spacing.xxs
        top.alignment = .firstBaseline
        mentionMark.tintColor = Palette.accentOnPaper
        mentionMark.contentMode = .center
        mentionMark.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
            .applying(UIImage.SymbolConfiguration(weight: .semibold))
        mentionMark.setContentHuggingPriority(.required, for: .horizontal)
        mentionMark.setContentCompressionResistancePriority(.required, for: .horizontal)
        mentionMark.isHidden = true
        count.translatesAutoresizingMaskIntoConstraints = false
        countRoom.addSubview(count)
        countRoom.isHidden = true
        let bottom = UIStackView(arrangedSubviews: [preview, mentionMark, countRoom])
        bottom.spacing = Spacing.s
        bottom.alignment = .top
        let text = UIStackView(arrangedSubviews: [top, bottom])
        text.axis = .vertical
        text.spacing = 2
        for view in [dot, avatar, text] {
            view.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(view)
        }
        // Below required, so the stack's own zero size wins while there is no count.
        let countSize = [countRoom.widthAnchor.constraint(equalTo: count.widthAnchor), countRoom.heightAnchor.constraint(equalTo: count.heightAnchor)]
        countSize.forEach { $0.priority = .init(999) }
        NSLayoutConstraint.activate(countSize + [count.leadingAnchor.constraint(equalTo: countRoom.leadingAnchor), countLine])
        let minHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 76)
        minHeight.priority = .init(999)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 7),
            dot.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            avatar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Self.avatarInset),
            avatar.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: MessagesDesign.listAvatar),
            avatar.heightAnchor.constraint(equalToConstant: MessagesDesign.listAvatar),
            text.leadingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: Spacing.m),
            text.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
            text.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: Spacing.m),
            text.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            minHeight,
        ])
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = .clear
        backgroundConfiguration = background
        Pointer.highlight(self, .rounded(Radius.large))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The row's swipe actions went away (`isSwiped` true, then false).
    var onSwipeEnded: () -> Void = {}
    private var wasSwiped = false

    override func updateConfiguration(using state: UICellConfigurationState) {
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = state.isHighlighted || state.isSelected ? Palette.pressed : .clear
        backgroundConfiguration = background
        if wasSwiped, !state.isSwiped { onSwipeEnded() }
        wasSwiped = state.isSwiped
    }

    func show(_ summary: ChatSummary, now: Date, showsPin: Bool) {
        let unread = summary.isUnread
        // At the accessibility sizes the name has its own line: beside the time it was cut to a word.
        let large = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        top.axis = large ? .vertical : .horizontal
        top.alignment = large ? .leading : .firstBaseline
        top.spacing = large ? 0 : Spacing.xs + Spacing.xxs
        title.numberOfLines = large ? 2 : 1
        dot.isHidden = !unread
        avatar.show(summary)
        title.font = MessagesDesign.font(.body, weight: .semibold)
        title.text = summary.title
        time.text = MessagesDates.row(summary.date, now: now)
        preview.font = unread ? MessagesDesign.font(.subheadline, weight: .medium) : .preferredFont(forTextStyle: .subheadline)
        preview.textColor = unread ? Palette.ink : Palette.inkSecondary
        if let typing = MessagesWording.typing(summary.typing, isGroup: summary.isGroup) {
            // Someone is writing here now: said in place of the last message, while it lasts.
            preview.attributedText = nil
            preview.text = typing
            preview.textColor = Palette.inkSecondary
        } else if let draft = summary.draft, !unread {
            let text = NSMutableAttributedString(
                string: "\(MessagesWording.draft): ", attributes: [.foregroundColor: Palette.accentOnPaper]
            )
            text.append(NSAttributedString(string: draft))
            preview.attributedText = text
        } else {
            preview.attributedText = nil
            preview.text = summary.hasFailed ? MessagesWording.notSent : (summary.isWaitingToSend ? MessagesWording.waitingToSend : summary.preview)
            if summary.hasFailed { preview.textColor = MessagesDesign.failed }
        }
        let muted = summary.isMuted(at: now)
        var symbol: String?
        var tint = Palette.inkSecondary
        if summary.hasFailed {
            symbol = "exclamationmark.circle.fill"
            tint = MessagesDesign.failed
        } else if !summary.keyChanged.isEmpty {
            // A key change waits for the user's Accept, in the conversation: a mark, no words.
            symbol = "person.badge.key.fill"
            tint = Palette.accentOnPaper
        } else if summary.isWaitingToSend {
            symbol = "clock"
        } else if muted {
            symbol = "bell.slash.fill"
        } else if showsPin {
            symbol = "pin.fill"
        }
        state.image = symbol.flatMap { UIImage(systemName: $0) }
        state.tintColor = tint
        state.isHidden = symbol == nil
        // The dot says unread; the count shows from two on; `@` says one of them is about the user.
        mentionMark.isHidden = !(summary.hasUnreadMention && unread)
        count.text = summary.unreadCount < 2 ? nil : MessagesUnread(summary.unreadCount).badge
        countRoom.isHidden = count.text == nil
        // Its middle on the middle of the line's capitals, at every text size.
        countLine.constant = -preview.font.capHeight / 2
        showCountdown(summary.countdown, now: now)
        isAccessibilityElement = true
        accessibilityLabel = [
            summary.title, unread ? MessagesWording.unread : nil, summary.hasUnreadMention && unread ? MessagesWording.mentionedYou : nil,
            preview.attributedText?.string ?? preview.text, countdown.map { CountdownWording.spoken($0.asChatCountdown, at: now) } ?? time.text,
            summary.keyChanged.isEmpty ? nil : MessagesWording.keyChangedMark(summary.keyChanged),
            muted ? MessagesWording.muted : nil,
        ].compactMap { $0 }.joined(separator: ", ")
        accessibilityTraits = .button
        accessibilityIdentifier = "messages.row"
    }
}

extension ConversationRowCell {
    #if DEBUG
    /// Tests: the countdown's digits while they show, nil while the time label shows instead.
    var countdownTextForTest: String? { countdownTime.isHidden ? nil : countdownTime.text }
    var showsTimeForTest: Bool { !time.isHidden }
    #endif

    /// Shows the chat's running countdown in place of the time, or the time once it has ended.
    func showCountdown(_ c: ChatRowCountdown?, now: Date) {
        let running = c.flatMap { $0.isRunning(at: now) ? $0 : nil }
        countdown = running
        countdownRing.isHidden = running == nil
        countdownTime.isHidden = running == nil
        time.isHidden = running != nil
        guard let running else { return }
        // The digits at the footnote size the time label uses, scaled with Dynamic Type; the
        // ring matches their cap height.
        let size = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 13)
        countdownTime.font = .monospacedDigitSystemFont(ofSize: size, weight: .semibold)
        ringSide?.constant = round(size * 0.72)
        countdownTime.text = CountdownWording.clock(running.end.timeIntervalSince(now))
        countdownRing.show(running.asChatCountdown, now: now, reduceMotion: UIAccessibility.isReduceMotionEnabled)
    }

    /// The list's ticker, once a second: only the digits change (monospaced, so no layout
    /// unless an hour boundary changes their count). Returns whether it still runs.
    @discardableResult
    func tickCountdown(now: Date) -> Bool {
        guard let c = countdown else { return false }
        guard c.isRunning(at: now) else {
            showCountdown(nil, now: now)
            return false
        }
        countdownTime.text = CountdownWording.clock(c.end.timeIntervalSince(now))
        if UIAccessibility.isReduceMotionEnabled {
            countdownRing.show(c.asChatCountdown, now: now, reduceMotion: true)
        }
        return true
    }
}

/// The list's first row: the search field. It scrolls away with the rows.
final class ListSearchCell: UICollectionViewListCell {
    /// The sheets' search row (`SheetSearchRow`) in UIKit: a flat capsule a step darker than the
    /// paper, the magnifying glass in the secondary ink. Not the system's search field, whose
    /// lifted glass no other Plain sheet shows.
    let field = UITextField()
    var onChange: (String) -> Void = { _ in }

    override init(frame: CGRect) {
        super.init(frame: frame)
        field.attributedPlaceholder = NSAttributedString(
            string: MessagesWording.search, attributes: [.foregroundColor: Palette.placeholderInk])
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = Palette.ink
        field.borderStyle = .none
        field.backgroundColor = Palette.iconLetterFill
        // A capsule by its own shape, not a radius read from a height: the cell's layout used to
        // read the field's height before Auto Layout had placed it (zero on a first pass, the
        // old height after a text-size change), and the field drew square until the next
        // layout (owner, 2026-12-09).
        field.cornerConfiguration = .capsule()
        field.clipsToBounds = true
        field.clearButtonMode = .whileEditing
        let glass = UIImageView(image: UIImage(systemName: "magnifyingglass"))
        glass.tintColor = Palette.inkSecondary
        glass.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        glass.contentMode = .center
        let lead = UIView()
        glass.translatesAutoresizingMaskIntoConstraints = false
        lead.addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: lead.leadingAnchor, constant: 10),
            glass.trailingAnchor.constraint(equalTo: lead.trailingAnchor, constant: -6),
            glass.centerYAnchor.constraint(equalTo: lead.centerYAnchor),
            glass.topAnchor.constraint(greaterThanOrEqualTo: lead.topAnchor),
        ])
        field.leftView = lead
        field.leftViewMode = .always
        field.accessibilityTraits.insert(.searchField)
        field.tintColor = Palette.accentOnPaper
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.accessibilityIdentifier = "messages.search"
        field.addAction(UIAction { [weak self] _ in self?.onChange(self?.field.text ?? "") }, for: .editingChanged)
        field.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(field)
        let height = field.heightAnchor.constraint(greaterThanOrEqualToConstant: 36)
        NSLayoutConstraint.activate([
            field.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.s),
            field.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.s),
            field.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l),
            field.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
            height,
        ])
        backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// One quiet line in the list: why nothing sends, how many requests wait, no matches.
final class ListLineCell: UICollectionViewListCell {
    private let symbol = UIImageView()
    private let label = UILabel()
    private let chevron = UIImageView(image: UIImage(glyph: .disclosure))

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.contentMode = .center
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline)
        symbol.setContentHuggingPriority(.required, for: .horizontal)
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        chevron.tintColor = Palette.inkSecondary
        chevron.preferredSymbolConfiguration = GlyphSize.disclosure.configuration
        chevron.setContentHuggingPriority(.required, for: .horizontal)
        let row = UIStackView(arrangedSubviews: [symbol, label, chevron])
        row.spacing = Spacing.s
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.s),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.s),
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l + 4),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateConfiguration(using state: UICellConfigurationState) {
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = state.isHighlighted ? Palette.pressed : .clear
        backgroundConfiguration = background
    }

    func show(symbol name: String?, text: String, isAction: Bool, identifier: String) {
        symbol.image = name.flatMap { UIImage(systemName: $0) }
        symbol.isHidden = name == nil
        symbol.tintColor = isAction ? Palette.accentOnPaper : Palette.inkSecondary
        label.text = text
        label.textColor = isAction ? Palette.ink : Palette.inkSecondary
        label.textAlignment = name == nil ? .center : .natural
        chevron.isHidden = !isAction
        accessibilityIdentifier = identifier
        isAccessibilityElement = true
        accessibilityLabel = text
        accessibilityTraits = isAction ? .button : .staticText
    }
}

/// The pinned conversations: large avatars with the name under each, three to a row, as the
/// people one talks to most (`messages.md` §4, "Screens"), in the account's pin order. Hold one
/// and move: it lifts and the others make room; the drop keeps the new place on every device of
/// the account (owner, 2026-12-18). A hold without moving opens its menu, as before.
final class PinnedCell: UICollectionViewListCell, UIContextMenuInteractionDelegate, UIDragInteractionDelegate,
    UIDropInteractionDelegate {
    private let grid = PinnedGrid()

    /// The pinned chats in the order the person put them (a drop, VoiceOver's Move).
    var onOrder: (_ order: [UUID]) -> Void = { _ in }

    override init(frame: CGRect) {
        super.init(frame: frame)
        grid.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.m),
            grid.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.m),
            grid.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.l),
            grid.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.l),
        ])
        grid.addInteraction(UIDropInteraction(delegate: self))
        backgroundConfiguration = .clear()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The tiles shown, in order. A tile stays while its chat is pinned, so a finger resting on
    /// it keeps its target when its look or place changes.
    private var tiles: [PinnedTile] { grid.order.compactMap { grid.tiles[$0] } }
    #if DEBUG
    var tilesForTest: [PinnedTile] { tiles }
    var gridForTest: PinnedGrid { grid }
    #endif

    /// The order this phone showed at a drop, kept over the model's until the model has it (the
    /// account's write is on its way), so the tiles never go back and forth; past
    /// `FixedChoices.messagesPinMoveHold` the model's order shows again, asked or not.
    private var dropped: (order: [UUID], turn: Int)?
    private var droppedTurn = 0
    /// The carry under way (the hold's, from its start; lifted once the finger moved).
    private var carry: PinCarry?
    /// Landings still springing into place.
    private var landings = 0
    /// What the model gave last, to show again when a held drop order lapses.
    private var latest: (pinned: [ChatSummary], open: (UUID) -> Void, menu: (UUID) -> UIMenu?)?

    override func prepareForReuse() {
        super.prepareForReuse()
        dropCarry()
        dropped = nil
        for tile in grid.tiles.values {
            tile.isCarried = false
            tile.isLifting = false
        }
    }

    func show(_ pinned: [ChatSummary], open: @escaping (UUID) -> Void, menu: @escaping (UUID) -> UIMenu?) {
        latest = (pinned, open, menu)
        let model = pinned.map(\.id)
        var ids = model
        let byID = Dictionary(pinned.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if let held = dropped {
            if Set(held.order) == Set(ids), ids != held.order { ids = held.order } else { dropped = nil }
        }
        if let current = carry {
            // Mid-carry: a let-go away, or one that never moved, goes back to the model's order as
            // it is now. With the same chats the grid under the finger stands, moved or not
            // (another phone's order taken mid-carry would put the carried chat elsewhere, and the
            // finger at rest would read as a move back and write over that order); with other
            // chats pinned or unpinned elsewhere the model's shows, the carried tile still under
            // the finger while pinned.
            current.home = ids
            if Set(grid.order) == Set(ids) { ids = grid.order }
        }
        let before = grid.order
        let canDrag = ids.count > 1 && !TestIsolation.disablesMenuDrag
        for (id, tile) in grid.tiles where byID[id] == nil {
            tile.removeFromSuperview()
            grid.tiles[id] = nil
            // The carried chat was unpinned elsewhere: the hold has nothing left to carry.
            if carry?.id == id { dropCarry() }
        }
        for id in ids {
            guard let summary = byID[id] else { continue }
            let tile = grid.tiles[id] ?? {
                let tile = PinnedTile()
                // The menu and the carry share the hold, as in Messages' own pinned chats: the face
                // lifts with the menu, and moving the finger closes it and carries the tile
                // (UIKit hands a menu's touch to a drag interaction on the same view; "Carry").
                tile.addInteraction(UIContextMenuInteraction(delegate: self))
                tile.addInteraction(UIDragInteraction(delegate: self))
                grid.addSubview(tile)
                grid.tiles[id] = tile
                return tile
            }()
            tile.bind(summary, open: open, menu: menu)
            for case let lift as UIDragInteraction in tile.interactions { lift.isEnabled = canDrag }
        }
        grid.order = ids
        bindMoves()
        // Another device's order (or a pin, an unpin) glides into place; the first draw does not.
        if before != ids, !before.isEmpty, Set(before) == Set(ids), window != nil {
            Motion.animate(spring: Motion.cardReflow) { self.grid.layoutIfNeeded() }
        } else {
            grid.setNeedsLayout()
        }
        if Set(before) != Set(ids) { grid.invalidateIntrinsicContentSize() }
    }

    // MARK: VoiceOver

    /// Each tile's Move Before and Move After its neighbours (`MessagesWording.movePin…`).
    private func bindMoves() {
        let order = grid.order
        for (index, id) in order.enumerated() {
            guard let tile = grid.tiles[id] else { continue }
            var actions: [UIAccessibilityCustomAction] = []
            if index > 0, let previous = grid.tiles[order[index - 1]] {
                actions.append(UIAccessibilityCustomAction(name: MessagesWording.movePinBefore(previous.shortName)) { [weak self] _ in
                    self?.moveForAccessibility(id, by: -1) ?? false
                })
            }
            if index + 1 < order.count, let next = grid.tiles[order[index + 1]] {
                actions.append(UIAccessibilityCustomAction(name: MessagesWording.movePinAfter(next.shortName)) { [weak self] _ in
                    self?.moveForAccessibility(id, by: 1) ?? false
                })
            }
            tile.accessibilityCustomActions = actions
        }
    }

    private func moveForAccessibility(_ id: UUID, by step: Int) -> Bool {
        guard carry == nil, let order = PinnedGrid.moving(id, by: step, in: grid.order) else { return false }
        Signposts.signposter.emitEvent(Signposts.messagesPinReorder, "voiceOver")
        grid.order = order
        commit(order)
        bindMoves()
        Motion.animate(spring: Motion.cardReflow) { self.grid.layoutIfNeeded() }
        UIAccessibility.post(notification: .layoutChanged, argument: grid.tiles[id])
        return true
    }

    /// Tells the model the new order, and holds it over the model's until the model has it.
    private func commit(_ order: [UUID]) {
        droppedTurn += 1
        let turn = droppedTurn
        dropped = (order, turn)
        onOrder(order)
        DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.messagesPinMoveHold) { [weak self] in
            guard let self, self.dropped?.turn == turn else { return }
            self.dropped = nil
            if let latest = self.latest { self.show(latest.pinned, open: latest.open, menu: latest.menu) }
        }
    }

    // MARK: Menu

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint)
        -> UIContextMenuConfiguration? {
        guard carry == nil, let tile = interaction.view as? PinnedTile, let id = tile.chatID, grid.tiles[id] === tile else { return nil }
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak tile] _ in tile?.menuProvider() }
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        highlightPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        (interaction.view as? PinnedTile)?.isLifting = true
        return facePreview(interaction.view)
    }

    func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemWithIdentifier identifier: any NSCopying
    ) -> UITargetedPreview? {
        // A carry closed the menu: its lifted face fades where it is, over the tile rising under
        // the finger. Otherwise it settles back on the face.
        carry != nil ? nil : facePreview(interaction.view)
    }

    /// The face, round, as the menu lifts it: a still copy in the face's place, never the face
    /// itself. UIKit hides the view a menu lifts until the menu has gone, and a carry takes the
    /// face out from under the menu as it closes.
    private func facePreview(_ view: UIView?) -> UITargetedPreview? {
        guard let tile = view as? PinnedTile, tile.avatarView.window != nil else { return nil }
        let face = tile.avatarView
        let parameters = UIPreviewParameters()
        parameters.visiblePath = UIBezierPath(ovalIn: face.bounds)
        parameters.backgroundColor = .clear
        let renderer = UIGraphicsImageRenderer(bounds: face.bounds, format: UIGraphicsImageRendererFormat(for: face.traitCollection))
        let copy = UIImageView(image: renderer.image { face.layer.render(in: $0.cgContext) })
        copy.frame = face.bounds
        return UITargetedPreview(view: copy, parameters: parameters,
                                 target: UIPreviewTarget(container: face, center: CGPoint(x: face.bounds.midX, y: face.bounds.midY)))
    }

    // MARK: Carry

    // The system's drag session carries the finger: it is the only thing that takes a hold out of
    // its menu (UIKit hands the menu's touch to a drag interaction on the same view; a gesture of
    // our own stops at the menu, tried 2026-12-19). What moves on screen is the tile itself: the
    // session's own picture is clear (`clearPreview`), so its fade at the let-go, about 80 ms at
    // about 60% before the drop could place it, shows nothing (owner, TestFlight 2026-12-18: the
    // dropped photo blinked). Moving the finger past the system's drag start closes the menu and
    // lifts the real tile under the finger; the others make room; the let-go springs the same tile
    // into its place.

    /// The carry under way, when `session` is it.
    private func current(_ session: (any UIDragSession)?) -> PinCarry? {
        guard let carry, (session?.localContext as? PinCarry) === carry else { return nil }
        return carry
    }

    func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
        guard carry == nil, window != nil, let tile = interaction.view as? PinnedTile, let id = tile.chatID,
              grid.tiles[id] === tile, grid.order.count > 1 else { return [] }
        let location = session.location(in: grid)
        session.localContext = PinCarry(id: id, home: grid.order, grab: CGPoint(x: tile.center.x - location.x, y: tile.center.y - location.y))
        let item = UIDragItem(itemProvider: NSItemProvider())
        item.localObject = session.localContext
        return [item]
    }

    func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: any UIDragSession) -> UITargetedDragPreview? {
        guard let tile = interaction.view as? PinnedTile, tile.avatarView.window != nil else { return nil }
        return clearPreview(at: tile.avatarView)
    }

    /// The session's picture: nothing to see, the face's size, on the face. The tile is what shows.
    private func clearPreview(at face: UIView) -> UITargetedDragPreview {
        let parameters = UIDragPreviewParameters()
        parameters.backgroundColor = .clear
        parameters.shadowPath = UIBezierPath()
        let blank = UIView(frame: face.bounds)
        blank.backgroundColor = .clear
        return UITargetedDragPreview(view: blank, parameters: parameters,
                                     target: UIDragPreviewTarget(container: face, center: CGPoint(x: face.bounds.midX, y: face.bounds.midY)))
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: any UIDragSession) -> Bool {
        true
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: any UIDragSession) {
        guard carry == nil, let started = session.localContext as? PinCarry, grid.tiles[started.id] === interaction.view else { return }
        started.home = grid.order
        carry = started
        lift(started)
        follow(started, to: session.location(in: grid))
    }

    func dragInteraction(_ interaction: UIDragInteraction, sessionDidMove session: any UIDragSession) {
        guard let current = current(session) else { return }
        follow(current, to: session.location(in: grid))
    }

    func dragInteraction(_ interaction: UIDragInteraction, previewForCancelling item: UIDragItem, withDefault defaultPreview: UITargetedDragPreview)
        -> UITargetedDragPreview? {
        // Let go away from the grid: every tile goes back, the carried one springs home.
        if let current = carry, item.localObject as? PinCarry === current { endCarry(current, inside: false, at: nil) }
        return nil
    }

    func dragInteraction(_ interaction: UIDragInteraction, session: any UIDragSession, didEndWith operation: UIDropOperation) {
        // Whatever ended it (a cancel no preview was asked for), the carry ends.
        guard let current = current(session) else { return }
        endCarry(current, inside: false, at: nil)
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        current(session.localDragSession) != nil
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        guard let current = current(session.localDragSession), grid.tiles[current.id] != nil else {
            return UIDropProposal(operation: .forbidden)
        }
        follow(current, to: session.location(in: grid))
        return UIDropProposal(operation: .move)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        guard let current = current(session.localDragSession) else { return }
        // The place under the finger now: a pin or unpin from another device mid-carry showed
        // the model's order, and the drop still goes where the finger is.
        follow(current, to: session.location(in: grid))
        endCarry(current, inside: true, at: session.location(in: self))
    }

    func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem, withDefault defaultPreview: UITargetedDragPreview)
        -> UITargetedDragPreview? {
        // The session's clear picture goes where it is; the tile has already sprung in.
        nil
    }

    /// The finger has moved: the menu closes and the tile rises under it.
    private func lift(_ carry: PinCarry) {
        guard let tile = grid.tiles[carry.id] else { return }
        carry.interval = Signposts.signposter.beginInterval(Signposts.messagesPinCarry)
        Signposts.signposter.emitEvent(Signposts.messagesPinReorder, "lift")
        grid.carried = carry.id
        grid.bringSubviewToFront(tile)
        Motion.animate(spring: Motion.quickSpring) { tile.isCarried = true }
        // The lift played the system's haptic; ours are the places and the drop.
        Haptic.selection.prepare(in: self)
        Haptic.drop.prepare(in: self)
    }

    /// The tile under the finger; the others make room when it nears another place.
    private func follow(_ carry: PinCarry, to location: CGPoint) {
        guard let tile = grid.tiles[carry.id] else { return }
        tile.center = CGPoint(x: location.x + carry.grab.x, y: location.y + carry.grab.y)
        // Away from the grid the places stay as they are; a let-go there puts every tile back.
        guard grid.bounds.contains(location), let target = grid.slot(nearest: location),
              let from = grid.order.firstIndex(of: carry.id), target != from else { return }
        var order = grid.order
        order.remove(at: from)
        order.insert(carry.id, at: target)
        grid.order = order
        carry.moved = true
        // The others make room on the reflow spring; a tick per place, as in the tab gallery.
        Motion.animate(spring: Motion.cardReflow) { self.grid.layoutIfNeeded() }
        Haptic.selection.play(in: self, at: convert(location, from: grid))
    }

    /// The finger let go: over the grid the tile springs into the place it made, the order kept
    /// on every device when it moved; away from it every tile goes back. The tile is the same
    /// view all the way, so nothing fades and no place is ever empty. The carry is over at once:
    /// an order from another device during the landing shows.
    private func endCarry(_ carry: PinCarry, inside: Bool, at location: CGPoint?) {
        guard self.carry === carry else { return }
        self.carry = nil
        let order = grid.order.filter { grid.tiles[$0] != nil }
        if inside, carry.moved, order != carry.home {
            Signposts.signposter.emitEvent(Signposts.messagesPinReorder, "moved")
            commit(order)
            // The release is the landing: the drop, in a new place only.
            Haptic.drop.play(in: self, at: location ?? grid.center)
        } else {
            if inside {
                Signposts.signposter.emitEvent(Signposts.messagesPinReorder, "home")
            } else {
                Signposts.signposter.emitEvent(Signposts.messagesPinReorder, "cancel")
            }
            restore(carry.home)
        }
        bindMoves()
        let tile = grid.tiles[carry.id]
        grid.carried = nil
        grid.setNeedsLayout()
        landings += 1
        Motion.animate(spring: Motion.cardReflow, changes: {
            self.grid.layoutIfNeeded()
            tile?.isCarried = false
        }, completion: { [weak self] in
            carry.endInterval()
            self?.landings -= 1
        })
    }

    /// The carry ends with no landing (the cell is reused, the chat was unpinned elsewhere).
    private func dropCarry() {
        carry?.endInterval()
        if let id = carry?.id { grid.tiles[id]?.isCarried = false }
        carry = nil
        grid.carried = nil
    }

    /// Back to `order` (the model's): the tiles glide there.
    private func restore(_ order: [UUID]) {
        let shown = order.filter { grid.tiles[$0] != nil }
        guard grid.order != shown else { return }
        grid.order = shown
        Motion.animate(spring: Motion.cardReflow) { self.grid.layoutIfNeeded() }
    }

    #if DEBUG
    /// The carry's own steps without a finger: lifted from the tile at `location` (in the grid),
    /// the moves, the let-go (`inside`: over the grid).
    func carryForTest(from location: CGPoint, through moves: [CGPoint], inside: Bool = true, beforeLetGo: () -> Void = {}) {
        guard carry == nil, let tile = grid.tiles.values.first(where: { $0.frame.contains(location) }), let id = tile.chatID else { return }
        let started = PinCarry(id: id, home: grid.order, grab: CGPoint(x: tile.center.x - location.x, y: tile.center.y - location.y))
        carry = started
        lift(started)
        for move in moves { follow(started, to: move) }
        beforeLetGo()
        // As `performDrop`: the place under the finger at the drop.
        if inside, let last = moves.last, carry === started { follow(started, to: last) }
        endCarry(started, inside: inside, at: nil)
    }

    func liftPreviewForTest(_ tile: PinnedTile) -> UITargetedDragPreview { clearPreview(at: tile.avatarView) }

    /// A carry under way, or its landing still moving.
    var isCarryingForTest: Bool { carry != nil || landings > 0 }
    #endif
}

/// One carry of a pinned tile: the chat, the model's order (the one a let-go away goes back to),
/// the finger's offset from the tile's center, and whether it has moved from its place yet.
final class PinCarry {
    let id: UUID
    var home: [UUID]
    let grab: CGPoint
    var moved = false
    /// The carry's signpost interval, from the lift; ended once, however the carry ends.
    var interval: OSSignpostIntervalState?
    init(id: UUID, home: [UUID], grab: CGPoint) {
        self.id = id
        self.home = home
        self.grab = grab
    }

    func endInterval() {
        guard let interval else { return }
        Signposts.signposter.endInterval(Signposts.messagesPinCarry, interval)
        self.interval = nil
    }
}

/// The pinned tiles' places: three to a row, each a third of the width; a short row (one or two,
/// or the last) sits centered, so two avatars stay a pair, not the screen's two ends. Laid out by
/// hand, so a tile glides from any place to any other while a drag rearranges them.
final class PinnedGrid: UIView {
    static let perRow = 3
    var tiles: [UUID: PinnedTile] = [:]
    /// The tile under the finger: its place is kept in `order`, but the finger places the tile.
    var carried: UUID?
    var order: [UUID] = [] {
        didSet { if order != oldValue { setNeedsLayout() } }
    }
    /// One tile's height, at the text size it was measured at.
    private var tileHeight: (CGFloat, UIContentSizeCategory)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (grid: PinnedGrid, _) in
            grid.tileHeight = nil
            grid.invalidateIntrinsicContentSize()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// `order` with `id` moved `step` places (VoiceOver's Move Before: -1, Move After: 1), or nil
    /// when it cannot go there.
    static func moving(_ id: UUID, by step: Int, in order: [UUID]) -> [UUID]? {
        guard let from = order.firstIndex(of: id), order.indices.contains(from + step) else { return nil }
        var moved = order
        moved.swapAt(from, from + step)
        return moved
    }

    var rowHeight: CGFloat {
        let category = traitCollection.preferredContentSizeCategory
        if let tileHeight, tileHeight.1 == category { return tileHeight.0 }
        // A bound tile: its name line has text, so it has its height.
        guard let sample = tiles.values.first else { return 0 }
        let height = ceil(sample.systemLayoutSizeFitting(
            CGSize(width: 120, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height)
        tileHeight = (height, category)
        return height
    }

    override var intrinsicContentSize: CGSize {
        let rows = (order.count + Self.perRow - 1) / Self.perRow
        guard rows > 0 else { return CGSize(width: UIView.noIntrinsicMetric, height: 0) }
        return CGSize(width: UIView.noIntrinsicMetric, height: CGFloat(rows) * rowHeight + CGFloat(rows - 1) * Spacing.m)
    }

    /// Where the tile at `index` of `count` rests.
    func frame(at index: Int, count: Int) -> CGRect {
        let width = bounds.width / CGFloat(Self.perRow)
        let row = index / Self.perRow, column = index % Self.perRow
        let inRow = min(Self.perRow, count - row * Self.perRow)
        let start = (bounds.width - CGFloat(inRow) * width) / 2
        var x = start + CGFloat(column) * width
        if effectiveUserInterfaceLayoutDirection == .rightToLeft { x = bounds.width - x - width }
        return CGRect(x: x, y: CGFloat(row) * (rowHeight + Spacing.m), width: width, height: rowHeight)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        for (index, id) in order.enumerated() {
            guard let tile = tiles[id], id != carried else { continue }
            let frame = frame(at: index, count: order.count)
            tile.bounds = CGRect(origin: .zero, size: frame.size)
            tile.center = CGPoint(x: frame.midX, y: frame.midY)
        }
    }

    /// The place nearest `location` (in the grid), by the places' centers.
    func slot(nearest location: CGPoint) -> Int? {
        let count = order.count
        guard count > 0 else { return nil }
        return (0..<count).min { first, second in
            let a = frame(at: first, count: count), b = frame(at: second, count: count)
            return hypot(a.midX - location.x, a.midY - location.y) < hypot(b.midX - location.x, b.midY - location.y)
        }
    }

    /// The center of `id`'s face at its resting place, in the grid.
    func avatarCenter(of id: UUID) -> CGPoint? {
        guard let index = order.firstIndex(of: id), let tile = tiles[id] else { return nil }
        let frame = frame(at: index, count: order.count)
        let avatar = tile.avatarView.frame
        return CGPoint(x: frame.minX + avatar.midX, y: frame.minY + avatar.midY)
    }
}

final class PinnedTile: UIControl {
    private let avatar = ChatAvatarView()
    /// The face: what lifts in a drag.
    var avatarView: UIView { avatar }
    var avatarForTest: ChatAvatarView { avatar }
    /// The name under the face, for VoiceOver's Move Before and Move After.
    private(set) var shortName = ""
    private let name = UILabel()
    private let dot = UIView()
    /// "Not sent" or a key change waiting for Accept: the row's mark, on the avatar's lower
    /// corner (review §4: a pinned chat hid both).
    private let mark = UIImageView()
    /// The carried face's shadow, under the face (`isCarried`).
    private let shade = UIView()
    var menuProvider: () -> UIMenu? = { nil }
    private var onOpen: () -> Void = {}
    private(set) var chatID: UUID?

    /// What `show` draws from a summary, and nothing else (a pinned row reconfigures only when
    /// this changes).
    struct Look: Equatable {
        let id: UUID
        let title: String
        let isGroup: Bool
        let people: [ChatPerson]
        let typing: [ChatPerson]
        let preview: String
        let isUnread: Bool
        let hasUnreadMention: Bool
        let hasFailed: Bool
        let keyChanged: [ChatPerson]

        init(_ summary: ChatSummary) {
            id = summary.id
            title = summary.title
            isGroup = summary.isGroup
            people = summary.people
            typing = summary.typing
            preview = summary.preview
            isUnread = summary.isUnread
            hasUnreadMention = summary.hasUnreadMention
            hasFailed = summary.hasFailed
            keyChanged = summary.keyChanged
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        mark.contentMode = .center
        mark.layer.cornerRadius = 11
        mark.clipsToBounds = true
        mark.isHidden = true
        mark.accessibilityIdentifier = "messages.pinned.mark"
        name.font = .preferredFont(forTextStyle: .caption1)
        name.adjustsFontForContentSizeCategory = true
        name.textColor = Palette.ink
        name.textAlignment = .center
        dot.backgroundColor = MessagesDesign.unreadDot
        dot.layer.cornerRadius = 6
        dot.layer.borderWidth = 2
        shade.alpha = 0
        shade.layer.shadowOpacity = FixedChoices.messagesPinCarryShadowOpacity
        shade.layer.shadowRadius = FixedChoices.messagesPinCarryShadowRadius
        shade.layer.shadowOffset = CGSize(width: 0, height: FixedChoices.messagesPinCarryShadowOffset)
        for view in [shade, avatar, name, dot, mark] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.isUserInteractionEnabled = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            shade.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            shade.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            shade.widthAnchor.constraint(equalTo: avatar.widthAnchor),
            shade.heightAnchor.constraint(equalTo: avatar.heightAnchor),
            avatar.topAnchor.constraint(equalTo: topAnchor),
            avatar.centerXAnchor.constraint(equalTo: centerXAnchor),
            avatar.widthAnchor.constraint(equalToConstant: MessagesDesign.pinnedAvatar),
            avatar.heightAnchor.constraint(equalToConstant: MessagesDesign.pinnedAvatar),
            name.topAnchor.constraint(equalTo: avatar.bottomAnchor, constant: Spacing.xs + Spacing.xxs),
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.xs),
            name.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.xs),
            name.bottomAnchor.constraint(equalTo: bottomAnchor),
            dot.widthAnchor.constraint(equalToConstant: 12),
            dot.heightAnchor.constraint(equalToConstant: 12),
            dot.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: -2),
            dot.topAnchor.constraint(equalTo: avatar.topAnchor, constant: 2),
            mark.widthAnchor.constraint(equalToConstant: 22),
            mark.heightAnchor.constraint(equalToConstant: 22),
            mark.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: 2),
            mark.bottomAnchor.constraint(equalTo: avatar.bottomAnchor, constant: 2),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "messages.pinned"
        showsLargeContentViewer = true
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (tile: PinnedTile, _) in tile.ringDot() }
        addAction(UIAction { [weak self] _ in self?.onOpen() }, for: .touchUpInside)
    }

    /// Shows `summary` and points the tile's tap and menu at its chat.
    func bind(_ summary: ChatSummary, open: @escaping (UUID) -> Void, menu: @escaping (UUID) -> UIMenu?) {
        let id = summary.id
        chatID = id
        onOpen = { open(id) }
        menuProvider = { menu(id) }
        show(summary)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        shade.layer.shadowPath = UIBezierPath(ovalIn: shade.bounds).cgPath
    }

    private func ringDot() {
        shade.layer.shadowColor = Palette.floatingShadow.resolvedColor(with: traitCollection).cgColor
        dot.layer.borderColor = Palette.background.resolvedColor(with: traitCollection).cgColor
        // The mark sits on the paper's own color, so it reads over any avatar.
        mark.backgroundColor = Palette.background.resolvedColor(with: traitCollection)
    }

    func show(_ summary: ChatSummary) {
        avatar.show(summary)
        // The first name is enough under an avatar.
        let typing = MessagesWording.typing(summary.typing, isGroup: false)
        shortName = summary.isGroup ? summary.title : (summary.title.split(separator: " ").first.map(String.init) ?? summary.title)
        name.text = typing ?? shortName
        name.textColor = typing == nil ? Palette.ink : Palette.inkSecondary
        name.font = summary.isUnread ? MessagesDesign.font(.caption1, weight: .semibold) : .preferredFont(forTextStyle: .caption1)
        dot.isHidden = !summary.isUnread
        // The marks that ask something of the user, in the row's order: a send that failed, a
        // key change waiting for Accept, then a mention of the user not read yet.
        let mentioned = summary.hasUnreadMention && summary.isUnread
        if summary.hasFailed {
            mark.image = UIImage(glyph: .notSent)
            mark.preferredSymbolConfiguration = GlyphSize.plate(diameter: 22).configuration
            mark.tintColor = MessagesDesign.failed
        } else if !summary.keyChanged.isEmpty {
            mark.image = UIImage(glyph: .keyChanged)
            mark.preferredSymbolConfiguration = GlyphSize.plate(diameter: 22).configuration
            mark.tintColor = Palette.accentOnPaper
        } else if mentioned {
            mark.image = UIImage(glyph: .mentioned)
            mark.preferredSymbolConfiguration = GlyphSize.plate(diameter: 22).configuration
            mark.tintColor = Palette.accentOnPaper
        }
        mark.isHidden = !summary.hasFailed && summary.keyChanged.isEmpty && !mentioned
        ringDot()
        accessibilityLabel = [
            summary.title, summary.isUnread ? MessagesWording.unread : nil, summary.hasFailed ? MessagesWording.notSent : nil,
            summary.keyChanged.isEmpty ? nil : MessagesWording.keyChangedMark(summary.keyChanged),
            mentioned ? MessagesWording.mentionedYou : nil,
            MessagesWording.typing(summary.typing, isGroup: summary.isGroup) ?? summary.preview,
        ].compactMap { $0 }.joined(separator: ", ")
        largeContentTitle = summary.title
    }

    /// The press dims the tile; a hold that lifts the face (the menu, a carry) undims it first, so
    /// the lifted face is the face as it rests, and the let-go lands the same picture it carried
    /// (owner, TestFlight 2026-12-18: the dimmed face lifted, and the full one snapped in at the
    /// drop). One owner for the tile's alpha: these two flags.
    override var isHighlighted: Bool {
        didSet {
            if !isHighlighted { isLifting = false }
            updateAlpha()
        }
    }

    /// The face is lifted (the menu's preview, a carry): no press dim under it.
    var isLifting = false {
        didSet { if isLifting != oldValue { updateAlpha() } }
    }

    private func updateAlpha() {
        alpha = isHighlighted && !isLifting ? FixedChoices.messagesPinnedPressAlpha : 1
    }

    /// Under the finger: the face up and a little larger, on its shadow; its name, dot and mark
    /// wait in the place it lands in. Set in a spring, the face rises and settles.
    var isCarried = false {
        didSet {
            guard isCarried != oldValue else { return }
            if isCarried { isLifting = true }
            let scale = FixedChoices.messagesPinCarryScale
            avatar.transform = isCarried ? CGAffineTransform(scaleX: scale, y: scale) : .identity
            shade.transform = avatar.transform
            shade.alpha = isCarried ? 1 : 0
            for view in [name, dot, mark] { view.alpha = isCarried ? 0 : 1 }
        }
    }
}

/// The empty list: the symbol, one sentence, one button (`docs/state-rules.md`, empty states).
/// While this phone is still setting up (review N4) it says that instead: what is happening, and
/// the way to the choices when there are any.
final class ListEmptyView: UIView {
    var onAction: () -> Void = {}
    /// The setup's button: Start Fresh (the Passport, its confirmation up), or the Passport.
    var onSetupAction: () -> Void = {}
    /// Start Fresh as the plain choice under Use Another Device (key-recovery-design §2).
    var onStartFresh: () -> Void = {}
    /// An empty list on a signed-in device while another shows a code: the scanner.
    var onScanJoinCode: () -> Void = {}
    private let button = UIButton(type: .system)
    private let secondary = UIButton(type: .system)
    private var joinAvailable = false
    private var problemIsOffline: Bool?
    private var scanIsPad: Bool?
    private let symbol = UIImageView(image: UIImage(systemName: "bubble.left.and.bubble.right"))
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let title = UILabel()
    private let label = UILabel()
    /// Scrolls the card when its words and buttons outgrow the space (accessibility sizes on a
    /// short screen); centered while they fit.
    let scroll = UIScrollView()
    private var setup: ChatSetup?

    var showsAction = false {
        didSet { layoutButton() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        symbol.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .title1)
        symbol.tintColor = Palette.inkSecondary
        symbol.isAccessibilityElement = false
        spinner.color = Palette.inkSecondary
        spinner.isHidden = true
        title.font = MessagesDesign.font(.headline, weight: .semibold)
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Palette.ink
        title.textAlignment = .center
        title.numberOfLines = 0
        title.isHidden = true
        title.accessibilityIdentifier = "messages.setup.title"
        title.accessibilityTraits.insert(.header)
        label.text = MessagesWording.emptyList
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Palette.inkSecondary
        label.textAlignment = .center
        label.numberOfLines = 0
        label.accessibilityIdentifier = "messages.empty"
        // The Passport's main button (`passportMainButton`): the accent a step deeper for a
        // white label at 4.5:1, headline type, a capsule.
        var configuration = UIButton.Configuration.filled()
        configuration.title = MessagesWording.addFriend
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .headline)
            attributes.paragraphStyle = Self.wholeWords
            return attributes
        }
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.baseBackgroundColor = Palette.accentFill
        configuration.baseForegroundColor = .white
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 14, leading: 28, bottom: 14, trailing: 28)
        button.configuration = configuration
        button.accessibilityIdentifier = "messages.addFriend"
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.setup != nil { self.onSetupAction() } else if self.scanIsPad != nil { self.onScanJoinCode() } else { self.onAction() }
        }, for: .primaryActionTriggered)
        var plain = UIButton.Configuration.plain()
        plain.title = MessagesWording.startFresh
        plain.baseForegroundColor = Palette.accentOnPaper
        plain.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = UIFont.preferredFont(forTextStyle: .body)
            attributes.paragraphStyle = Self.wholeWords
            return attributes
        }
        plain.titleLineBreakMode = .byWordWrapping
        secondary.configuration = plain
        secondary.isHidden = true
        secondary.accessibilityIdentifier = "messages.setup.startFresh"
        secondary.addAction(UIAction { [weak self] _ in self?.onStartFresh() }, for: .primaryActionTriggered)
        let stack = UIStackView(arrangedSubviews: [symbol, spinner, title, label, button, secondary])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.m
        stack.setCustomSpacing(Spacing.s, after: title)
        stack.setCustomSpacing(Spacing.xl, after: label)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.alwaysBounceVertical = false
        scroll.keyboardDismissMode = .interactive
        addSubview(scroll)
        scroll.addSubview(stack)
        let content = scroll.contentLayoutGuide
        let frame = scroll.frameLayoutGuide
        // The words' column: a phone's width keeps wide margins; a narrow column (the list
        // beside the page) gives up margin before the words go under a readable width, and
        // never comes closer to the edges than the smallest margin. Constraints, not a width
        // read in a layout pass: they hold at whatever width the column settles on.
        let wide = stack.widthAnchor.constraint(equalTo: frame.widthAnchor, constant: -Spacing.xl * 4)
        wide.priority = .defaultLow
        let readable = stack.widthAnchor.constraint(greaterThanOrEqualToConstant: FixedChoices.messagesSetupMinColumn)
        readable.priority = .defaultHigh
        // The content is the view's height while the card fits (centered in it, a little above
        // the middle as before), and grows to the card's height when it does not: it scrolls.
        let fitsHeight = content.heightAnchor.constraint(equalTo: frame.heightAnchor)
        fitsHeight.priority = .defaultLow
        let centered = stack.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: -Spacing.xl)
        centered.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.widthAnchor.constraint(equalTo: frame.widthAnchor),
            content.heightAnchor.constraint(greaterThanOrEqualTo: frame.heightAnchor),
            fitsHeight,
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Spacing.l),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Spacing.l),
            wide, readable, centered,
            stack.topAnchor.constraint(greaterThanOrEqualTo: content.topAnchor, constant: Spacing.l),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -Spacing.l),
        ])
        // The words and the buttons may use the column's whole width (centered in it).
        for view in [title, label] { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        for view in [button, secondary] { view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true }
        // The plain Start Fresh is a whole tap target too (docs/ui-reference.md), not its words' height.
        secondary.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget).isActive = true
    }

    /// Button titles wrap between words, never inside one ("Use An-oth-er De-vice" beside the
    /// page).
    private static let wholeWords: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byWordWrapping
        style.hyphenationFactor = 0
        return style
    }()

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The setup's words in place of the empty list's, or the empty list again (nil).
    func show(setup: ChatSetup?, joinAvailable: Bool = false, problemIsOffline: Bool? = nil, scanIsPad: Bool? = nil) {
        guard setup != self.setup || joinAvailable != self.joinAvailable || problemIsOffline != self.problemIsOffline
            || scanIsPad != self.scanIsPad
        else { return }
        let announce = (setup != nil && setup != self.setup) || joinAvailable != self.joinAvailable || problemIsOffline != self.problemIsOffline
        self.setup = setup
        self.joinAvailable = joinAvailable
        self.problemIsOffline = problemIsOffline
        self.scanIsPad = scanIsPad
        // A wait turns the spinner, and so does the ask of a phone without the account key: it
        // is still looking for the key while it offers Start Fresh.
        let busy = setup == .publishing || setup == .waitingForKey || setup == .keyMissing
        symbol.image = UIImage(systemName: setup == nil ? "bubble.left.and.bubble.right" : "exclamationmark.icloud")
        symbol.isHidden = busy
        spinner.isHidden = !busy
        if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
        title.isHidden = setup == nil
        title.text = setup.map(MessagesWording.setupTitle)
        let problem = problemIsOffline.map { $0 ? JoinWording.offline : JoinWording.unreachable }
        label.text = setup == nil ? MessagesWording.emptyList : problem ?? setup.flatMap(MessagesWording.setupDetail)
        label.isHidden = label.text == nil
        label.accessibilityIdentifier = setup == nil ? "messages.empty" : "messages.setup"
        layoutButton()
        // VoiceOver hears the new state where it shows.
        if announce, window != nil { UIAccessibility.post(notification: .layoutChanged, argument: title) }
    }

    private func layoutButton() {
        if let setup {
            // Only a choice to make has a button; a wait has nothing to tap.
            button.isHidden = setup == .publishing || setup == .waitingForKey
            // A scan that can work is the main way; Start Fresh the plain choice under it. Too
            // many devices leads to the Passport.
            let scan = setup == .keyMissing && joinAvailable
            button.configuration?.title = scan ? JoinWording.useAnotherDevice
                : setup == .keyMissing ? MessagesWording.startFresh : MessagesWording.setupOptions
            button.accessibilityIdentifier = scan ? "messages.setup.useAnotherDevice"
                : setup == .keyMissing ? "messages.setup.startFresh" : "messages.setup.options"
            secondary.isHidden = !scan
            // Setup cannot reach the server: the buttons wait (it resumes by itself).
            let stalled = problemIsOffline != nil
            button.isEnabled = !stalled
            secondary.isEnabled = !stalled
        } else if let scanIsPad {
            secondary.isHidden = true
            button.isHidden = false
            button.isEnabled = true
            button.configuration?.title = JoinWording.scanRow(isPad: scanIsPad)
            button.accessibilityIdentifier = "messages.joinScan"
        } else {
            secondary.isHidden = true
            button.isEnabled = true
            button.isHidden = !showsAction
            button.configuration?.title = MessagesWording.addFriend
            button.accessibilityIdentifier = "messages.addFriend"
        }
    }
}
#endif

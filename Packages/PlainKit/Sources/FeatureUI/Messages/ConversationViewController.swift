#if os(iOS)
import BrowserCore
import DesignSystem
import PerfSignposts
import UIKit
import os

/// What a conversation asks of whoever shows it (the shell).
@MainActor
protocol ConversationHost: AnyObject {
    /// A card was tapped: its post opens in a tab that grows out of the card.
    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage)
    /// A link in a message, or "Open on <platform>": a plain new tab.
    func conversation(_ conversation: ConversationViewController, openLink url: URL)
    func conversationShowInfo(_ conversation: ConversationViewController)
    func conversationGoBack(_ conversation: ConversationViewController)
    /// One quiet line for a moment (a quote whose original is gone).
    func conversation(_ conversation: ConversationViewController, say text: String)
    /// A message the user sent from this screen has left, with the conversation still on screen.
    func conversationDidDeliverSend(_ conversation: ConversationViewController)
    /// More items for a message's menu (Report, Block), from whoever shows Messages.
    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement]
    /// A key change row's Check Code can open the Passport's scanner.
    var conversationCanCheckCode: Bool { get }
    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson)
}

/// One conversation: the history as bubbles and cards, the composer riding the keyboard, and the
/// gestures on a message (swipe to reply, pull for the times, hold for reactions and actions).
/// UIKit throughout (AGENTS.md, hot paths): rows are measured off the main thread and laid out
/// by `ChatCollectionLayout`, so scrolling assigns frames and nothing else.
final class ConversationViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate,
    UIGestureRecognizerDelegate {
    let conversationID: UUID
    private let model: any MessagesUIModel
    private weak var host: (any ConversationHost)?
    private let showsBack: Bool

    private let header = ChatHeaderView()
    private let titleButton = ConversationTitleButton()
    private let layout = ChatCollectionLayout()
    private(set) lazy var collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    let composer = ChatComposerView()
    private let jumpButton = JumpToLatestButton()
    private let pictures = ChatPictures()

    private var rows: [ChatRowLayout] = []
    private var indexByMessage: [UUID: Int] = [:]
    private var fonts = ChatFonts(category: .large)
    private var measuredWidth: CGFloat = 0
    private var measuredMessages: [ChatMessage] = []
    private var measureGeneration = 0
    private var hasShownFirstRows = false
    private var openInterval: OSSignpostIntervalState?
    private var sendInterval: OSSignpostIntervalState?
    /// Messages that arrived while the newest was out of view.
    private var newBelow = 0
    private var lastBoundsHeight: CGFloat = 0
    private var replyingTo: ChatMessage?
    private var editingMessage: ChatMessage?
    /// The keyboard was up when a message's menu opened: it went down for the menu, as in
    /// Messages, and comes back when the menu closes, unless its action left the conversation.
    private var keyboardBeforeMenu = false
    /// The composer had the keyboard when the press began: by the time the menu shows, its window
    /// holds the focus and the field no longer reads as first responder, though the keys stay up.
    private var focusedAtPress = false
    /// The menu's action took the user away from the composer (a card opened in the page).
    private var menuLeftConversation = false
    private var draftTask: Task<Void, Never>?
    private var loadingEarlier = false
    private var isVisible = false
    /// The card picture the zoom has taken the place of.
    private var hiddenPicture: UUID?
    /// Messages sent from this screen that have not left yet.
    private var sendsInFlight: Set<UUID> = []
    /// Retry, answered at once (owner 2026-12-07: "the ui for retry needs to feel more
    /// responsive"): messages whose Retry was tapped show "Sending…" until the send settles
    /// (`sawSending`: the engine took it up), and those that failed again say so.
    private var retrying: [UUID: Date] = [:]
    private var retrySawSending: Set<UUID> = []
    private var failedAgain: Set<UUID> = []
    /// A quoted message being loaded from further back: the view goes to it once its row is in.
    private var pendingJump: UUID?

    // The swipe in progress.
    private enum Swipe { case reply(IndexPath), times }
    private var swipe: Swipe?
    /// Key changes accepted here, waiting for the engine to settle them: their `success` plays
    /// then, not on the tap.
    private var keyAccepts = KeyChangeAccepts<UUID>()
    private var replyLatch = ThresholdLatch(threshold: CGFloat(FixedChoices.messagesReplySwipeArm), hysteresis: FixedChoices.hapticThresholdHysteresis)
    private let pan = UIPanGestureRecognizer()

    init(conversation: UUID, model: any MessagesUIModel, host: any ConversationHost, showsBack: Bool = true) {
        conversationID = conversation
        self.model = model
        self.host = host
        self.showsBack = showsBack
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private var summary: ChatSummary? { model.summary(conversationID) }
    private var isGroup: Bool { summary?.isGroup ?? false }

    // MARK: View

    override func viewDidLoad() {
        super.viewDidLoad()
        openInterval = Signposts.signposter.beginInterval(Signposts.messagesOpenConversation)
        Paper.apply(to: view)
        view.accessibilityIdentifier = "chat.conversation"
        fonts = ChatFonts(category: traitCollection.preferredContentSizeCategory)

        collectionView.backgroundColor = .clear
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.register(ChatMessageCell.self, forCellWithReuseIdentifier: ChatMessageCell.reuseID)
        collectionView.register(ChatKeyChangeCell.self, forCellWithReuseIdentifier: ChatKeyChangeCell.reuseID)
        collectionView.accessibilityIdentifier = "chat.messages"
        // Rows a little past the screen are ready before they scroll in.
        collectionView.isPrefetchingEnabled = true

        if showsBack {
            header.setLeading(symbol: "chevron.backward", label: MessagesWording.back, identifier: "chat.back") { [weak self] in
                guard let self else { return }
                self.host?.conversationGoBack(self)
            }
        }
        titleButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.host?.conversationShowInfo(self)
        }, for: .touchUpInside)
        header.setTitleView(titleButton)

        composer.onSend = { [weak self] text, card in self?.send(text, card: card) }
        composer.onTextChange = { [weak self] text in self?.draftChanged(text) }
        composer.onCancelContext = { [weak self] in self?.cancelContext() }
        composer.cardProvider = { [weak self] url, textReady in
            await self?.model.card(for: url, textReady: textReady)
        }
        composer.text = model.draft(in: conversationID)

        jumpButton.addAction(UIAction { [weak self] _ in self?.jumpToLatest() }, for: .touchUpInside)
        jumpButton.alpha = 0

        for subview in [collectionView, composer, header, jumpButton] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        let composerWidth = composer.widthAnchor.constraint(equalTo: view.widthAnchor)
        composerWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: header.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: composer.topAnchor),
            composer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            composer.widthAnchor.constraint(lessThanOrEqualToConstant: CGFloat(FixedChoices.messagesColumnMaxWidth)),
            // Never wider than the conversation: a reply's quote or a card's caption on one long
            // line held its width over the preferred one (a tie at 750), and Send went past the
            // side pane's edge on the Duo's inner screen (ui-polish-2, 2026-12-06).
            composer.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor),
            composerWidth,
            composer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            jumpButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Spacing.m),
            jumpButton.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -Spacing.m),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        tap.delegate = self
        collectionView.addGestureRecognizer(tap)
        pan.addTarget(self, action: #selector(panned(_:)))
        pan.delegate = self
        collectionView.addGestureRecognizer(pan)

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ConversationViewController, _) in
            controller.fonts = ChatFonts(category: controller.traitCollection.preferredContentSizeCategory)
            controller.measuredWidth = 0
            controller.view.setNeedsLayout()
        }
        MessagesObservation.track(self) { [weak self] in self?.modelChanged() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isInNavigation = true
        updateVisibility()
        reloadDraft()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isInNavigation = false
        updateVisibility()
        saveDraftNow()
    }

    /// Whether Messages itself is on screen: the shell hides it under a post's tab or a page
    /// without taking it out of the view tree.
    var isSurfaceShown = true {
        didSet {
            guard isSurfaceShown != oldValue else { return }
            updateVisibility()
            if isSurfaceShown { reloadDraft() } else { saveDraftNow() }
        }
    }

    /// The conversation comes on screen: its field shows the saved draft. The same conversation
    /// may have been written in elsewhere meanwhile (the Duo's other screen after a fold, the
    /// side pane), and this screen's older text must not come back over it.
    private func reloadDraft() {
        guard isViewLoaded, editingMessage == nil, draftTask == nil else { return }
        if summary?.isReadOnly == true { return dropDraft() }
        let saved = model.draft(in: conversationID)
        if composer.text != saved { composer.text = saved }
    }

    private var isInNavigation = false

    /// The model reads what arrives at once only while the conversation really shows.
    private func updateVisibility() {
        let visible = isInNavigation && isSurfaceShown
        guard visible != isVisible else { return }
        isVisible = visible
        model.setVisible(visible, conversation: conversationID)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = columnWidth
        if width > 0, width != measuredWidth {
            measure(model.messages(in: conversationID), width: width)
        }
        // The keyboard (or the composer growing) took room: what was at the bottom stays there.
        let height = collectionView.bounds.height
        if lastBoundsHeight > 0, height != lastBoundsHeight {
            let delta = lastBoundsHeight - height
            let maxOffset = max(0, layout.contentHeight - height)
            // At the newest message before the change: still at it after, whichever way the room went.
            let wasAtEnd = layout.contentHeight - collectionView.contentOffset.y - lastBoundsHeight < 60
            if wasAtEnd, hasShownFirstRows {
                collectionView.contentOffset.y = maxOffset
            } else if delta > 0 {
                collectionView.contentOffset.y = min(maxOffset, collectionView.contentOffset.y + delta)
            }
        }
        lastBoundsHeight = height
        updateEdges()
    }

    // MARK: Model

    private func modelChanged() {
        guard let summary else {
            // The conversation is gone (deleted, left): back to the list.
            if viewIfLoaded?.window != nil { host?.conversationGoBack(self) }
            return
        }
        titleButton.show(summary)
        composer.setReadOnly(summary.isReadOnly, reason: summary.readOnlyReason)
        if summary.isReadOnly { dropDraft() }
        // A DM whose other side's key change waits: what is sent waits too, and the field says
        // for what. A group sends to everyone else meanwhile (its row and the bubbles say so).
        composer.setWaiting(!summary.isGroup ? summary.keyChanged.first.map { MessagesWording.waitingForKey($0.name) } : nil)
        let messages = model.messages(in: conversationID)
        let retriesMoved = settleRetries(messages)
        if !sendsInFlight.isEmpty {
            let left = messages.filter { sendsInFlight.contains($0.id) && [.sent, .delivered, .read].contains($0.delivery) }
            if !left.isEmpty {
                sendsInFlight.subtract(left.map(\.id))
                if isVisible { host?.conversationDidDeliverSend(self) }
            }
        }
        guard isViewLoaded, collectionView.bounds.width > 0, messages != measuredMessages || retriesMoved else { return }
        measure(messages, width: columnWidth)
    }

    /// Where each Retry stands now: sent (done), on its way (seen), or failed again after it was
    /// on its way. True when a footer changes.
    private func settleRetries(_ messages: [ChatMessage]) -> Bool {
        guard !retrying.isEmpty || !failedAgain.isEmpty else { return false }
        var moved = false
        for id in Array(retrying.keys) {
            switch messages.first(where: { $0.id == id })?.delivery {
            case .sending?, .waitingForAccept?:
                retrySawSending.insert(id)
            case .failed?:
                // "Sending…" stays readable: a failure that comes back at once shows when the
                // settle wait ends (`retry`), never as a flicker.
                guard retrySawSending.contains(id), let since = retrying[id],
                      Date().timeIntervalSince(since) >= FixedChoices.messagesRetrySettle else { continue }
                endRetry(id, failed: true)
                moved = true
            default:
                endRetry(id, failed: false)
                moved = true
            }
        }
        // A message that left "Not sent" by any way loses its "Couldn't send".
        for id in failedAgain where messages.first(where: { $0.id == id })?.delivery != .failed {
            failedAgain.remove(id)
            moved = true
        }
        return moved
    }

    private func endRetry(_ id: UUID, failed: Bool) {
        retrying[id] = nil
        retrySawSending.remove(id)
        if failed {
            failedAgain.insert(id)
            Haptic.failed.play(in: view)
        }
    }

    /// The notifications' second chance (`PassportNotificationsAsk.takeLine`): one line over the
    /// composer, named for the other person in a one-to-one conversation.
    /// The conversation is on screen (in the navigation, and Messages itself shows).
    var isShowing: Bool { isVisible }

    func showNotificationsLine(onTurnOn: @escaping () -> Void, onClose: @escaping () -> Void) {
        guard isViewLoaded, let summary else { return }
        // The first name, as people say it: "Know when Ana replies."
        let first = summary.title.split(separator: " ").first.map(String.init) ?? summary.title
        composer.showNotificationsLine(name: summary.isGroup ? nil : first, onTurnOn: onTurnOn, onClose: onClose)
    }

    /// Measures the history and shows it. The first time, the newest window is measured here and
    /// now so the conversation opens on its bubbles; everything else is measured off the main
    /// thread and swapped in when ready.
    /// The messages' column: the view's width, capped on a wide screen.
    private var columnWidth: CGFloat { min(collectionView.bounds.width, CGFloat(FixedChoices.messagesColumnMaxWidth)) }

    private func measure(_ messages: [ChatMessage], width: CGFloat) {
        measuredWidth = width
        measuredMessages = messages
        measureGeneration += 1
        let generation = measureGeneration
        let group = isGroup
        let fonts = fonts
        let now = Date()
        let retrying = Set(retrying.keys), failedAgain = failedAgain
        let window = FixedChoices.messagesMeasureWindow
        if !hasShownFirstRows || messages.count <= window {
            let recent = Array(messages.suffix(window))
            let timeline = ChatTimeline(messages: recent, isGroup: group, now: now, retrying: retrying, failedAgain: failedAgain)
            apply(ChatMeasurer.measure(timeline.rows, width: width, isGroup: group, fonts: fonts))
            if messages.count <= window { return }
        }
        Task { [weak self] in
            let measured = await Task.detached(priority: .userInitiated) {
                let interval = Signposts.signposter.beginInterval(Signposts.messagesMeasure, "\(messages.count)")
                defer { Signposts.signposter.endInterval(Signposts.messagesMeasure, interval) }
                let timeline = ChatTimeline(messages: messages, isGroup: group, now: now, retrying: retrying, failedAgain: failedAgain)
                return ChatMeasurer.measure(timeline.rows, width: width, isGroup: group, fonts: fonts)
            }.value
            guard let self, generation == self.measureGeneration else { return }
            self.apply(measured)
        }
    }

    /// Shows newly measured rows, keeping what is on screen where it is: rows added at the end
    /// arrive from below (and the view follows them when it was at the end), rows added above
    /// leave the view on the same message, and a change in place only updates the rows on screen.
    private func apply(_ new: [ChatRowLayout]) {
        let old = rows
        let oldIDs = old.map(\.id)
        let newIDs = new.map(\.id)
        let wasAtEnd = isNearEnd
        // The first row on screen and how far its top is above the view's: what the eye is on
        // stays put whatever changes above it.
        var anchor: (id: ChatTimeline.RowID, offset: CGFloat)?
        if hasShownFirstRows, !wasAtEnd {
            let top = collectionView.contentOffset.y
            if let index = old.indices.first(where: { (layout.frame(at: $0)?.maxY ?? 0) > top }), let frame = layout.frame(at: index) {
                anchor = (old[index].id, top - frame.minY)
            }
        }
        /// Puts the anchored row back where it was.
        func restoreAnchor() {
            guard let anchor, let index = new.firstIndex(where: { $0.id == anchor.id }), let frame = layout.frame(at: index) else { return }
            let limit = max(0, layout.contentHeight - collectionView.bounds.height)
            collectionView.contentOffset.y = min(limit, max(0, frame.minY + anchor.offset))
        }
        rows = new
        // Accept worked once the engine shows its row settled: the haptic says so then.
        if keyAccepts.confirm(new.compactMap { row in row.keyChange.map { (row.id.message, $0.isPending) } }) {
            Haptic.success.play(in: view)
        }
        indexByMessage = [:]
        for (index, row) in new.enumerated() where row.id.part == .message { indexByMessage[row.id.message] = index }
        let heights = new.map(\.height)
        let width = measuredWidth

        if !hasShownFirstRows {
            hasShownFirstRows = true
            layout.setHeights(heights, width: width)
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            scrollToEnd(animated: false)
            if let openInterval {
                Signposts.signposter.endInterval(Signposts.messagesOpenConversation, openInterval)
                self.openInterval = nil
            }
        } else if newIDs == oldIDs {
            layout.setHeights(heights, width: width)
            // A key change accepted: its card folds into one line and what is below follows it.
            let settles = zip(old, new).contains { $0.keyChange?.isPending == true && $1.keyChange?.isPending == false }
            if settles, !Motion.prefersCrossfade {
                reconfigureVisible()
                Motion.animate(Motion.content) {
                    self.collectionView.layoutIfNeeded()
                    if wasAtEnd { self.scrollToEnd(animated: false) } else { restoreAnchor() }
                }
            } else {
                collectionView.layoutIfNeeded()
                if wasAtEnd { scrollToEnd(animated: false) } else { restoreAnchor() }
                reconfigureVisible()
            }
        } else if newIDs.count > oldIDs.count, Array(newIDs.prefix(oldIDs.count)) == oldIDs {
            // Appended: new messages at the end.
            let added = (oldIDs.count..<newIDs.count).map { IndexPath(item: $0, section: 0) }
            let ownSend = new.last.flatMap { row -> Bool? in
                if case .bubble(_, let bubble) = row.row { bubble.message.isOwn } else { nil }
            } ?? false
            // No batch update: the rows are placed at once, then what is on screen glides from
            // where it was and the new rows rise in from the composer. (UIKit's own insert
            // animation left rows behind when a reload followed it within the same moment, as
            // the engine's answer to a send does.)
            let follows = wasAtEnd || ownSend
            let before = collectionView.contentOffset.y
            layout.setHeights(heights, width: width)
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            if follows {
                collectionView.contentOffset.y = max(0, layout.contentHeight - collectionView.bounds.height)
                collectionView.layoutIfNeeded()
                newBelow = 0
                updateJump()
                let shift = collectionView.contentOffset.y - before
                let fresh = Set(added)
                let cells = collectionView.visibleCells
                for cell in cells {
                    let isNew = collectionView.indexPath(for: cell).map(fresh.contains) ?? false
                    if isNew { cell.alpha = 0 }
                    if !Motion.prefersCrossfade { cell.transform = CGAffineTransform(translationX: 0, y: shift + (isNew ? Motion.rowRise : 0)) }
                }
                // No bounce: nothing threw the new message (docs/ui-motion.md §3).
                Motion.animate(Motion.content) {
                    for cell in cells {
                        cell.alpha = 1
                        cell.transform = .identity
                    }
                }
            } else {
                restoreAnchor()
                newBelow += added.filter { new[$0.item].id.part == .message }.count
                updateJump()
            }
            if let sendInterval {
                Signposts.signposter.endInterval(Signposts.messagesSend, sendInterval)
                self.sendInterval = nil
            }
        } else {
            layout.setHeights(heights, width: width)
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            // Older messages came in above, or one went away: the same message stays under the eye.
            if wasAtEnd { scrollToEnd(animated: false) } else { restoreAnchor() }
        }
        if let hiddenPicture { setPostPictureHidden(hiddenPicture) }
        updateEdges()
        if let pendingJump, indexByMessage[pendingJump] != nil {
            self.pendingJump = nil
            scroll(to: pendingJump, flash: true)
        }
    }

    private func reconfigureVisible() {
        for cell in collectionView.visibleCells {
            guard let indexPath = collectionView.indexPath(for: cell), rows.indices.contains(indexPath.item) else { continue }
            if let cell = cell as? ChatKeyChangeCell {
                cell.configure(rows[indexPath.item], fonts: fonts)
                continue
            }
            guard let cell = cell as? ChatMessageCell else { continue }
            cell.configure(rows[indexPath.item], fonts: fonts, pictures: pictures)
        }
    }

    /// A key change row: its Accept and Check Code act on its person.
    private func keyChangeCell(at indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ChatKeyChangeCell.reuseID, for: indexPath)
        guard let cell = cell as? ChatKeyChangeCell else { return cell }
        if let frame = layout.frame(at: indexPath.item) { cell.bounds.size = frame.size }
        let message = rows[indexPath.item].id.message
        cell.onAccept = { [weak self] person, change in self?.acceptKeyChange(of: person, change: change, message: message) }
        cell.onCheckCode = host?.conversationCanCheckCode == true ? { [weak self] person in self?.checkCode(of: person) } : nil
        cell.configure(rows[indexPath.item], fonts: fonts)
        return cell
    }

    func acceptKeyChange(of person: ChatPerson, change: ChatKeyChange, message: UUID) {
        Signposts.signposter.emitEvent(Signposts.messagesAcceptKey)
        keyAccepts.accept(message)
        model.acceptKeyChange(of: person.id, change: change, in: conversationID)
    }

    private func checkCode(of person: ChatPerson) {
        Signposts.signposter.emitEvent(Signposts.messagesCheckCode)
        view.endEditing(true)
        host?.conversation(self, checkCodeOf: person)
    }

    // MARK: Collection

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { rows.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        if rows.indices.contains(indexPath.item), case .keyChange = rows[indexPath.item].row { return keyChangeCell(at: indexPath) }
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ChatMessageCell.reuseID, for: indexPath)
        if let cell = cell as? ChatMessageCell, rows.indices.contains(indexPath.item) {
            // The frame comes from the layout before the row is filled in.
            if let frame = layout.frame(at: indexPath.item) { cell.bounds.size = frame.size }
            cell.configure(rows[indexPath.item], fonts: fonts, pictures: pictures)
            cell.accessibilityActionsProvider = { [weak self, weak cell] in
                guard let self, let cell, let message = cell.message else { return [] }
                return self.accessibilityActions(for: message, links: cell.links)
            }
            if case .times = swipe { cell.setSwipe(reply: 0, armed: false, times: timesReveal) }
            if hiddenPicture != nil, cell.message?.id == hiddenPicture { cell.cardView.pictureView.alpha = 0 }
        }
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool { false }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateEdges()
        if isNearEnd, newBelow > 0 {
            newBelow = 0
        }
        updateJump()
        // Near the top of what is loaded: the next page of older messages.
        if scrollView.contentOffset.y < CGFloat(FixedChoices.messagesLoadEarlierDistance), !loadingEarlier,
           hasShownFirstRows, model.hasEarlier(in: conversationID) {
            loadingEarlier = true
            Task { [weak self] in
                guard let self else { return }
                await self.model.loadEarlier(in: self.conversationID)
                self.loadingEarlier = false
            }
        }
    }

    // MARK: Scrolling

    private var distanceFromEnd: CGFloat {
        layout.contentHeight - collectionView.contentOffset.y - collectionView.bounds.height
    }

    private var isNearEnd: Bool { distanceFromEnd < 60 }

    private func scrollToEnd(animated: Bool) {
        let target = max(0, layout.contentHeight - collectionView.bounds.height)
        if animated, !Motion.prefersCrossfade {
            collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: true)
        } else {
            collectionView.contentOffset.y = target
        }
        newBelow = 0
        updateJump()
    }

    private func jumpToLatest() {
        Signposts.signposter.emitEvent(Signposts.messagesJumpToLatest)
        scrollToEnd(animated: true)
    }

    private func updateJump() {
        let shows = hasShownFirstRows && distanceFromEnd > CGFloat(FixedChoices.messagesJumpThreshold)
        jumpButton.setCount(newBelow)
        guard shows != (jumpButton.alpha > 0.5) else { return }
        jumpButton.isUserInteractionEnabled = shows
        Motion.animate(Motion.quick) {
            self.jumpButton.alpha = shows ? 1 : 0
            self.jumpButton.transform = shows || Motion.prefersCrossfade ? .identity : CGAffineTransform(translationX: 0, y: 12)
        }
    }

    /// Hairlines under the header and over the composer while messages run beneath them.
    private func updateEdges() {
        header.setSeparated(collectionView.contentOffset.y > 1)
        composer.setSeparated(distanceFromEnd > 1)
    }

    private func scroll(to message: UUID, flash: Bool) {
        guard let index = indexByMessage[message] else { return }
        let indexPath = IndexPath(item: index, section: 0)
        collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: !Motion.prefersCrossfade)
        guard flash else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            (self?.collectionView.cellForItem(at: indexPath) as? ChatMessageCell)?.flash()
        }
    }

    /// A quote of a message older than what is loaded: earlier pages come in until it is there
    /// (a bounded number), then the view goes to it as for any quote.
    private func findEarlier(_ message: UUID) {
        findEarlier(pages: FixedChoices.messagesQuoteSearchPages, flash: true, where: { $0.id == message }) { [weak self] in
            guard let self else { return }
            self.host?.conversation(self, say: MessagesWording.originalGone)
        }
    }

    /// Earlier pages come in until a message `matches` (at most `pages` of them), then the view
    /// goes to it; `notFound` when the history ends first.
    private func findEarlier(pages: Int, flash: Bool, where matches: @escaping (ChatMessage) -> Bool, notFound: @escaping () -> Void) {
        guard !loadingEarlier else { return }
        loadingEarlier = true
        Task { [weak self] in
            guard let self else { return }
            var found: UUID?
            for _ in 0..<pages {
                guard self.model.hasEarlier(in: self.conversationID) else { break }
                await self.model.loadEarlier(in: self.conversationID)
                found = self.model.messages(in: self.conversationID).last(where: matches)?.id
                if found != nil { break }
            }
            self.loadingEarlier = false
            guard let found else { return notFound() }
            // The rows are measured off the main thread: the jump lands once they are in.
            if self.indexByMessage[found] != nil { self.scroll(to: found, flash: flash) } else { self.pendingJump = found }
        }
    }

    /// "Not delivered to Leo · Review" (review N6): the key change row whose Accept lets the
    /// message through, however far back it is. Earlier pages come in until it is loaded.
    /// - Parameter names: who the message has not reached ("Not delivered to Leo"): their row,
    ///   not another person's that also waits.
    private func showPendingKeyChange(of names: [String]) {
        Signposts.signposter.emitEvent(Signposts.messagesJumpToKeyChange)
        let isPending: (ChatMessage) -> Bool = { $0.kind == .keyChange && $0.keyChange?.isPending == true }
        let isTheirs: (ChatMessage) -> Bool = { isPending($0) && names.contains($0.sender.name) }
        let loaded = model.messages(in: conversationID)
        if let id = loaded.last(where: isTheirs)?.id, indexByMessage[id] != nil {
            return scroll(to: id, flash: false)
        }
        findEarlier(pages: FixedChoices.messagesKeyChangeSearchPages, flash: false, where: isTheirs) { [weak self] in
            guard let self else { return }
            // A waiting row under another name (a name changed meanwhile): that one has Accept.
            if let id = self.model.messages(in: self.conversationID).last(where: isPending)?.id, self.indexByMessage[id] != nil {
                return self.scroll(to: id, flash: false)
            }
            // Still more history: the row is further back. None: it was accepted meanwhile (on
            // another device), and the footer follows shortly.
            let more = self.model.hasEarlier(in: self.conversationID)
            self.host?.conversation(self, say: more ? MessagesWording.keyChangeFarBack : MessagesWording.keyChangeSettled)
        }
    }

    // MARK: Sending

    /// A chat that became read-only (left, removed, can't verify) keeps no draft (review N11): the
    /// reason shows in the field, and nothing typed earlier comes back over it on any device.
    private func dropDraft() {
        draftTask?.cancel()
        draftTask = nil
        replyingTo = nil
        editingMessage = nil
        composer.clearContext()
        if !model.draft(in: conversationID).isEmpty { model.setDraft("", in: conversationID) }
    }

    private func send(_ text: String, card: PostCard?) {
        // The chat turned read-only between the tap and here: nothing goes (review N11).
        guard summary?.isReadOnly != true else { return dropDraft() }
        if let editingMessage {
            Signposts.signposter.emitEvent(Signposts.messagesEdit)
            // The field empties, then the draft that waited behind the edit comes back.
            composer.reset()
            cancelContext()
            guard text != editingMessage.text else { return }
            let draft = composer.text
            Task { [weak self] in
                guard let self, await !self.model.edit(editingMessage.id, text: text, in: self.conversationID) else { return }
                // Refused (too late, too long): the new text is not lost. The edit comes back
                // with it, unless the field has moved on meanwhile; the failure line says why.
                guard self.editingMessage == nil, self.replyingTo == nil, self.composer.text == draft else { return }
                self.editingMessage = editingMessage
                self.composer.showEditing(editingMessage.text)
                self.composer.text = text
            }
            return
        }
        // A draft save still waiting would write the sent text back.
        draftTask?.cancel()
        draftTask = nil
        sendInterval = Signposts.signposter.beginInterval(Signposts.messagesSend)
        // A link that became a card goes as the card alone when the text is only the link.
        var body = text
        if card != nil, let link = ChatMeasurer.links(in: text).first, link.range.length == (text as NSString).length {
            body = ""
        }
        sendsInFlight.insert(model.send(text: body, card: card, replyingTo: replyingTo?.id, in: conversationID))
        replyingTo = nil
        composer.clearContext()
        composer.reset()
        model.setDraft("", in: conversationID)
    }

    private func draftChanged(_ text: String) {
        guard editingMessage == nil, summary?.isReadOnly != true else { return }
        draftTask?.cancel()
        draftTask = Task { [weak self] in
            try? await Task.sleep(for: FixedChoices.messagesDraftSaveDelay)
            guard !Task.isCancelled, let self else { return }
            self.model.setDraft(text, in: self.conversationID)
            self.draftTask = nil
        }
    }

    private func saveDraftNow() {
        draftTask?.cancel()
        draftTask = nil
        guard editingMessage == nil, isViewLoaded, summary?.isReadOnly != true else { return }
        model.setDraft(composer.text, in: conversationID)
    }

    // MARK: Reply, edit, the rest of a message's actions

    private func startReply(to message: ChatMessage, by how: String) {
        Signposts.signposter.emitEvent(Signposts.messagesReply, "\(how)")
        if editingMessage != nil {
            // The reply takes the field back from the edit: the draft behind it returns.
            editingMessage = nil
            composer.clearContext()
            composer.text = model.draft(in: conversationID)
        }
        replyingTo = message
        let quote = ChatQuote(of: message)
        composer.showReply(to: quote.author, text: quote.text ?? "")
        composer.textView.becomeFirstResponder()
    }

    private func startEdit(_ message: ChatMessage) {
        replyingTo = nil
        // The draft is kept before the edit takes the field.
        saveDraftNow()
        editingMessage = message
        composer.showEditing(message.text)
        composer.text = message.text
        composer.textView.becomeFirstResponder()
    }

    private func cancelContext() {
        let wasEditing = editingMessage != nil
        replyingTo = nil
        editingMessage = nil
        composer.clearContext()
        if wasEditing { composer.text = model.draft(in: conversationID) }
    }

    private func react(_ emoji: String, to message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesReact, "\(emoji)")
        model.toggleReaction(emoji, on: message.id, in: conversationID)
    }

    private func copy(_ message: ChatMessage) {
        Signposts.signposter.emitEvent(Signposts.messagesCopy)
        if message.text.isEmpty, let url = message.card?.url {
            UIPasteboard.plain.url = url
        } else {
            UIPasteboard.plain.string = message.text
        }
        Haptic.success.play(in: view)
    }

    private func retry(_ message: ChatMessage) {
        let id = message.id
        // A second tap while it goes again does nothing more.
        guard retrying[id] == nil else { return }
        Signposts.signposter.emitEvent(Signposts.messagesRetry)
        // Answered at once: a light tap and "Sending…", before the engine says anything.
        Haptic.tap.play(in: view)
        retrying[id] = Date()
        failedAgain.remove(id)
        measure(model.messages(in: conversationID), width: columnWidth)
        model.retry(id, in: conversationID)
        // "Sending…" shows at least this long; a message still "Not sent" then failed again and
        // says so (a send refused on the phone itself may never publish "Sending" at all).
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(FixedChoices.messagesRetrySettle))
            guard let self, self.retrying[id] != nil else { return }
            let messages = self.model.messages(in: self.conversationID)
            guard messages.first(where: { $0.id == id })?.delivery == .failed else { return }
            self.endRetry(id, failed: true)
            self.measure(messages, width: self.columnWidth)
        }
    }

    /// VoiceOver's actions on a message (review M31): every link in its text, then each item of
    /// the long-press menu (react, reply, copy, edit, retry, unsend, report), in the menu's order.
    private func accessibilityActions(for message: ChatMessage, links: [URL]) -> [UIAccessibilityCustomAction] {
        guard message.kind != .notice else { return [] }
        var out: [UIAccessibilityCustomAction] = links.map { url in
            UIAccessibilityCustomAction(name: MessagesWording.openLink(url.host() ?? url.absoluteString), image: UIImage(systemName: "safari")) { [weak self] _ in
                guard let self else { return false }
                self.host?.conversation(self, openLink: url)
                return true
            }
        }
        if !message.notDeliveredTo.isEmpty {
            out.append(UIAccessibilityCustomAction(name: MessagesWording.review, image: UIImage(systemName: "person.badge.key")) { [weak self] _ in
                self?.showPendingKeyChange(of: message.notDeliveredTo)
                return true
            })
        }
        for action in ChatInfoView.leaves([menu(for: message)]) {
            var name = action.title
            if let id = action.accessibilityIdentifier, id.hasPrefix("chat.react.") {
                name = action.state == .on ? MessagesWording.removeReaction(action.title) : MessagesWording.react(action.title)
            }
            out.append(UIAccessibilityCustomAction(name: name, image: action.image) { _ in
                action.performWithSender(nil, target: nil)
                return true
            })
        }
        return out
    }

    private func menu(for message: ChatMessage) -> UIMenu {
        var sections: [UIMenuElement] = []
        let failed = message.delivery == .failed
        if message.kind == .message, !failed {
            let mine = message.reactions.first { $0.isMine }?.emoji
            let quick = FixedChoices.messagesQuickReactions.map { emoji in
                let action = UIAction(title: emoji) { [weak self] _ in self?.react(emoji, to: message) }
                action.state = emoji == mine ? .on : .off
                action.accessibilityIdentifier = "chat.react.\(emoji)"
                return action
            }
            let palette = UIMenu(options: [.displayInline, .displayAsPalette], children: quick)
            palette.preferredElementSize = .small
            sections.append(palette)
        }
        var actions: [UIMenuElement] = []
        if failed {
            actions.append(UIAction(title: MessagesWording.retry, image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.retry(message)
            })
        }
        if let card = message.card {
            actions.append(UIAction(title: MessagesWording.open, image: UIImage(glyph: .open)) { [weak self] _ in
                guard let self else { return }
                self.menuLeftConversation = true
                self.host?.conversation(self, openPost: message)
            })
            if let platform = card.platform {
                actions.append(UIAction(title: MessagesWording.openOn(platform.displayName), image: UIImage(systemName: "safari")) { [weak self] _ in
                    guard let self else { return }
                    self.menuLeftConversation = true
                    self.host?.conversation(self, openLink: card.url)
                })
            }
            actions.append(UIAction(title: MessagesWording.copyLink, image: UIImage(systemName: "link")) { [weak self] _ in
                UIPasteboard.plain.url = card.url
                Signposts.signposter.emitEvent(Signposts.messagesCopy)
                Haptic.success.play(in: self?.view)
            })
        }
        if message.kind == .message, !failed {
            let reply = UIAction(title: MessagesWording.reply, image: UIImage(systemName: "arrowshape.turn.up.left")) { [weak self] _ in
                self?.startReply(to: message, by: "menu")
            }
            reply.accessibilityIdentifier = "chat.menu.reply"
            actions.append(reply)
        }
        if !message.text.isEmpty {
            actions.append(UIAction(title: MessagesWording.copy, image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                self?.copy(message)
            })
        }
        if message.canEdit {
            let edit = UIAction(title: MessagesWording.edit, image: UIImage(systemName: "pencil")) { [weak self] _ in
                self?.startEdit(message)
            }
            edit.accessibilityIdentifier = "chat.menu.edit"
            actions.append(edit)
        }
        sections.append(UIMenu(options: .displayInline, children: actions))
        if failed {
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(title: MessagesWording.delete, image: UIImage(systemName: "trash"), attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    self.model.discard(message.id, in: self.conversationID)
                },
            ]))
        } else if message.canUnsend {
            let unsend = UIAction(
                title: MessagesWording.unsend, subtitle: nil, image: UIImage(systemName: "arrow.uturn.backward.circle"), attributes: .destructive
            ) { [weak self] _ in
                guard let self else { return }
                Signposts.signposter.emitEvent(Signposts.messagesUnsend)
                self.model.unsend(message.id, in: self.conversationID)
            }
            unsend.accessibilityIdentifier = "chat.menu.unsend"
            sections.append(UIMenu(options: .displayInline, children: [unsend]))
        }
        if !message.isOwn, let more = host?.conversation(self, menuItemsFor: message), !more.isEmpty {
            sections.append(UIMenu(options: .displayInline, children: more))
        }
        return UIMenu(children: sections)
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first, let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell,
              let message = cell.message, message.kind != .notice else { return nil }
        // Only a touch on the message itself lifts it, not the empty half of its row.
        switch cell.part(at: collectionView.convert(point, to: cell)) {
        case .none, .footer: return nil
        default: break
        }
        focusedAtPress = composer.textView.isFirstResponder
        return UIContextMenuConfiguration(identifier: message.id as NSUUID, previewProvider: nil) { [weak self] _ in
            self?.menu(for: message)
        }
    }

    /// The keyboard steps aside for a message's menu, as in Messages: the menu and the lifted
    /// message get the screen, never the keys behind the dimming (design round, 2026-12-06).
    func collectionView(
        _ collectionView: UICollectionView, willDisplayContextMenu configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        menuLeftConversation = false
        guard focusedAtPress || composer.textView.isFirstResponder else { return }
        focusedAtPress = false
        keyboardBeforeMenu = true
        composer.textView.resignFirstResponder()
        view.window?.endEditing(true)
    }

    /// The menu closed: the keyboard comes back where it was up before, unless the action took
    /// the field itself (Reply, Edit), opened something over the conversation or left it.
    func collectionView(
        _ collectionView: UICollectionView, willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
        animator: (any UIContextMenuInteractionAnimating)?
    ) {
        guard keyboardBeforeMenu else { return }
        keyboardBeforeMenu = false
        let restore = { [weak self] in
            // A turn later: an action's own work (a sheet, Reply's focus) has run by then.
            DispatchQueue.main.async { [weak self] in self?.restoreKeyboardAfterMenu(tries: 3) }
        }
        if let animator { animator.addCompletion(restore) } else { restore() }
    }

    /// The field takes the keyboard back. Should the menu's window still hold the focus at that
    /// moment, the field can't take it yet: a few short tries, then it stays down.
    private func restoreKeyboardAfterMenu(tries: Int) {
        guard !menuLeftConversation, view.window != nil, presentedViewController == nil,
              composer.textView.isEditable, !composer.textView.isFirstResponder else { return }
        if composer.textView.becomeFirstResponder() || tries <= 1 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.restoreKeyboardAfterMenu(tries: tries - 1)
        }
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        highlightPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        preview(at: indexPath)
    }

    func collectionView(
        _ collectionView: UICollectionView, contextMenuConfiguration configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemAt indexPath: IndexPath
    ) -> UITargetedPreview? {
        preview(at: indexPath)
    }

    /// The bubble (or the card) lifts by itself, in its own shape.
    private func preview(at indexPath: IndexPath) -> UITargetedPreview? {
        guard let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell, let view = cell.focusView,
              view.window != nil else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        // The row lifts, cut to the bubble's shape: the text and the quote are the row's own
        // views over the bubble, so the bubble's view alone would lift empty.
        let frame = view.convert(view.bounds, to: cell.contentView)
        let path = UIBezierPath(roundedRect: frame, cornerRadius: view.layer.cornerRadius)
        if let pill = cell.reactionsView {
            let pillFrame = pill.convert(pill.bounds, to: cell.contentView)
            path.append(UIBezierPath(roundedRect: pillFrame, cornerRadius: pillFrame.height / 2))
        }
        parameters.visiblePath = path
        return UITargetedPreview(view: cell.contentView, parameters: parameters)
    }

    // MARK: Taps and swipes

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        let point = tap.location(in: collectionView)
        guard let indexPath = collectionView.indexPathForItem(at: point),
              let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell, let message = cell.message else { return }
        switch cell.part(at: collectionView.convert(point, to: cell)) {
        case .card:
            host?.conversation(self, openPost: message)
        case .quote:
            guard let quote = message.quote else { return }
            Signposts.signposter.emitEvent(Signposts.messagesJumpToQuote)
            if indexByMessage[quote.messageID] != nil {
                scroll(to: quote.messageID, flash: true)
            } else if quote.text != nil, model.hasEarlier(in: conversationID) {
                findEarlier(quote.messageID)
            } else {
                host?.conversation(self, say: MessagesWording.originalGone)
            }
        case .footer:
            if message.delivery == .failed {
                retry(message)
            } else if !message.notDeliveredTo.isEmpty {
                showPendingKeyChange(of: message.notDeliveredTo)
            }
        case .link(let url):
            host?.conversation(self, openLink: url)
        case .bubble, .none:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan else { return true }
        let velocity = pan.velocity(in: collectionView)
        return abs(velocity.x) > abs(velocity.y) * 1.4
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }

    /// The leading edge belongs to Back.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        gestureRecognizer === pan && other is UIScreenEdgePanGestureRecognizer
    }

    private var timesReveal: CGFloat = 0

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        let rtl = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let travel = pan.translation(in: collectionView).x * (rtl ? -1 : 1)
        switch pan.state {
        case .began:
            // Toward the trailing edge on a message: a reply. The other way: the times.
            let point = pan.location(in: collectionView)
            if pan.velocity(in: collectionView).x * (rtl ? -1 : 1) > 0 {
                guard let indexPath = collectionView.indexPathForItem(at: point),
                      let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell, let message = cell.message,
                      message.kind == .message, message.delivery != .failed else {
                    pan.state = .cancelled
                    return
                }
                swipe = .reply(indexPath)
                replyLatch.reset()
                Haptic.threshold.prepare(in: view)
            } else {
                swipe = .times
                Signposts.signposter.emitEvent(Signposts.messagesTimestamps)
            }
        case .changed:
            switch swipe {
            case .reply(let indexPath):
                guard let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell else { return }
                let arm = CGFloat(FixedChoices.messagesReplySwipeArm)
                let pulled = max(0, travel)
                // Past the arm point the row follows at a fraction: it has said what it will do.
                let offset = pulled <= arm ? pulled : arm + (pulled - arm) * 0.25
                replyLatch.update(pulled)?.play(in: view)
                cell.setSwipe(reply: offset, armed: replyLatch.isArmed, times: 0)
            case .times:
                let limit = CGFloat(FixedChoices.messagesTimestampReveal)
                let pulled = max(0, -travel)
                timesReveal = pulled <= limit ? pulled : limit + (pulled - limit) * 0.15
                for case let cell as ChatMessageCell in collectionView.visibleCells {
                    cell.setSwipe(reply: 0, armed: false, times: timesReveal)
                }
            case nil:
                break
            }
        case .ended, .cancelled, .failed:
            let ended = swipe
            swipe = nil
            timesReveal = 0
            var replyTo: ChatMessage?
            if case .reply(let indexPath) = ended, pan.state == .ended, replyLatch.isArmed,
               let cell = collectionView.cellForItem(at: indexPath) as? ChatMessageCell {
                replyTo = cell.message
            }
            // The finger let go: a swipe that did not commit springs back with its slight give.
            Motion.animate(Motion.zoomReturn, crossfading: collectionView) {
                for case let cell as ChatMessageCell in self.collectionView.visibleCells {
                    cell.setSwipe(reply: 0, armed: false, times: 0)
                }
            }
            if let replyTo { startReply(to: replyTo, by: "swipe") }
        default:
            break
        }
    }

    // MARK: The post zoom (the shell's `CardZoomSource` reads these)

    func message(_ id: UUID) -> ChatMessage? {
        indexByMessage[id].flatMap { index in
            if case .bubble(_, let bubble) = rows[index].row { bubble.message } else { nil }
        } ?? model.messages(in: conversationID).first { $0.id == id }
    }

    private func cardView(for id: UUID) -> MessageCardView? {
        guard let index = indexByMessage[id],
              let cell = collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ChatMessageCell,
              cell.message?.card != nil else { return nil }
        return cell.cardView
    }

    /// Gets the card on screen before the zoom measures it: where the user left it when most of
    /// it still shows, else scrolled to it.
    func revealPost(_ id: UUID) {
        loadViewIfNeeded()
        view.layoutIfNeeded()
        guard let index = indexByMessage[id], let frame = layout.frame(at: index) else { return }
        let visible = collectionView.bounds
        let shown = visible.intersection(frame)
        if shown.isNull || shown.height < frame.height / 2 {
            let target = frame.midY - visible.height / 2
            collectionView.contentOffset.y = min(max(0, target), max(0, layout.contentHeight - visible.height))
            collectionView.layoutIfNeeded()
        }
    }

    /// The card's picture (the whole card when it has none) in `target`, only when on screen.
    func postFrame(for id: UUID, in target: UIView) -> CGRect? {
        guard let card = cardView(for: id) else { return nil }
        let picture: UIView = card.showsPicture ? card.pictureView : card
        let frame = picture.convert(picture.bounds, to: target)
        let visible = collectionView.convert(collectionView.bounds, to: target)
        return frame.intersects(visible) ? frame : nil
    }

    func setPostPictureHidden(_ id: UUID?) {
        let previous = hiddenPicture
        hiddenPicture = id
        for changed in [previous, id].compactMap({ $0 }) {
            cardView(for: changed)?.pictureView.alpha = changed == id ? 0 : 1
        }
    }

    func postPicture(for id: UUID) -> UIImage? { pictures.cached(id) }

    func setScrollLocked(_ locked: Bool) {
        collectionView.isScrollEnabled = !locked
    }

    /// What zooms with the card (the history) and what fades (the header, the composer).
    var postTransitionContent: [UIView] { [collectionView, header, composer, jumpButton] }
    var postCardWidth: CGFloat { ChatMeasurer.cardWidth(in: columnWidth) }

    /// The row count on screen, for tests.
    var rowCount: Int { rows.count }
}

/// The conversation's title: the avatar, the name, and for a group how many are in it. A button:
/// it opens the info sheet.
final class ConversationTitleButton: UIControl {
    private let avatar = ChatAvatarView()
    private let name = UILabel()
    private let detail = UILabel()
    private let mutedGlyph = UIImageView(image: UIImage(systemName: "bell.slash.fill"))

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The header's title type (`MessagesDesign.titleFont`), as the list's "Messages" and the
        // Info sheet's name: the person is the screen's title.
        name.font = MessagesDesign.titleFont()
        name.adjustsFontForContentSizeCategory = true
        name.maximumContentSizeCategory = .accessibilityMedium
        name.textColor = Palette.ink
        detail.font = .preferredFont(forTextStyle: .caption2)
        detail.adjustsFontForContentSizeCategory = true
        detail.maximumContentSizeCategory = .extraExtraLarge
        detail.textColor = Palette.inkSecondary
        mutedGlyph.tintColor = Palette.inkSecondary
        mutedGlyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .caption2)
        mutedGlyph.setContentHuggingPriority(.required, for: .horizontal)
        let nameRow = UIStackView(arrangedSubviews: [name, mutedGlyph])
        nameRow.spacing = Spacing.xs
        nameRow.alignment = .center
        let text = UIStackView(arrangedSubviews: [nameRow, detail])
        text.axis = .vertical
        text.alignment = .leading
        let row = UIStackView(arrangedSubviews: [avatar, text])
        row.spacing = Spacing.s
        row.alignment = .center
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: 32),
            avatar.heightAnchor.constraint(equalToConstant: 32),
            row.topAnchor.constraint(greaterThanOrEqualTo: topAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
        ])
        isAccessibilityElement = true
        accessibilityTraits = [.button, .header]
        accessibilityIdentifier = "chat.title"
        Pointer.highlight(self, .rounded(Radius.large))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ summary: ChatSummary) {
        avatar.show(summary)
        name.text = summary.title
        detail.text = summary.isGroup ? MessagesWording.memberCount(summary.memberCount) : nil
        detail.isHidden = detail.text == nil
        mutedGlyph.isHidden = !summary.isMuted()
        accessibilityLabel = [summary.title, detail.text, summary.isMuted() ? MessagesWording.muted : nil].compactMap { $0 }.joined(separator: ", ")
    }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.5 : 1 }
    }
}

/// Jump to the latest message: a glass circle over the history's corner, with the count of what
/// arrived below while reading further up.
final class JumpToLatestButton: UIControl {
    private let glass = Glass.makeView(shape: .capsule, interactive: true, tint: Palette.glassTintOnPaper)
    private let glyph = UIImageView(image: UIImage(systemName: "chevron.down"))
    private let count = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        glass.isUserInteractionEnabled = false
        glyph.tintColor = Palette.ink
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        glyph.contentMode = .center
        count.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        count.textColor = Palette.accentTextOnGlass
        count.isHidden = true
        let row = UIStackView(arrangedSubviews: [count, glyph])
        row.spacing = Spacing.xs
        row.alignment = .center
        row.isUserInteractionEnabled = false
        for view in [glass, row] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(equalToConstant: Metrics.tapTarget),
            widthAnchor.constraint(greaterThanOrEqualToConstant: Metrics.tapTarget),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = MessagesWording.jumpToLatest
        accessibilityIdentifier = "chat.jump"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setCount(_ value: Int) {
        let text = value > 0 ? "\(value)" : nil
        guard count.text != text else { return }
        count.text = text
        count.isHidden = text == nil
        accessibilityValue = value > 0 ? MessagesWording.newBelow(value) : nil
    }
}
#endif

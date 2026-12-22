#if os(iOS)
import BrowserCore
import DesignSystem
import Observation
import PerfSignposts
import SwiftUI
import UIKit

/// A card tapped in a conversation: the post to open and where Back returns to.
nonisolated public struct MessagesPost: Hashable, Sendable {
    public var conversation: UUID
    public var message: UUID
    public var card: PostCard
}

/// Opening a link or post card after a wait (Info closing, a gallery gate read, paging earlier
/// messages): the shell captures the window's side-pane intent ticket synchronously at the tap
/// and returns this opener, so a newer pane choice wins (`BrowserCore.IntentGate`).
@MainActor
public struct MessagesLateOpener: Sendable {
    public var openLink: @MainActor (URL) -> Void
    public var openPost: @MainActor (MessagesPost) -> Void

    public init(
        openLink: @escaping @MainActor (URL) -> Void,
        openPost: @escaping @MainActor (MessagesPost) -> Void
    ) {
        self.openLink = openLink
        self.openPost = openPost
    }
}

/// Messages: the conversation list, with conversations pushed from it (edge-swipe back). The
/// shell shows it as a full-screen paper surface on phones and as the side pane's section on
/// wide screens (`messages-placement.md`), and runs the post zoom through the `post…` methods.
public final class MessagesViewController: UIViewController, ConversationHost, ConversationListHost,
    UINavigationControllerDelegate {
    public enum Style: Sendable {
        /// Over the browser on a phone: the list has Done.
        case fullScreen
        /// The side pane's section: the pane has its own close.
        case pane
        /// A held notice's chat alone (`InAppNoticeHeld`): no list under it, so no Back.
        case held
    }

    /// Done on the list.
    public var onDone: (() -> Void)?
    /// The window's places, for Plain Team's cards (docs/research/team-friend-design.md §6): what
    /// a card shows and where its Open goes. Set by the shell; each conversation reads it here.
    public weak var helpPlaces: (any HelpPlaceOpening)? {
        // A conversation already open reads the new one too.
        didSet { conversation?.helpPlaces = helpPlaces }
    }
    /// The profile's saved packages (tracking-codes): what a conversation's package strips show
    /// and save to. Set by the shell.
    public weak var packages: PackagesModel? {
        didSet { conversation?.packages = packages }
    }
    /// A saved package's glyph, or Show Package: its detail (Packages), by key.
    public var onShowPackage: ((String) -> Void)?
    /// A card was tapped.
    public var onOpenPost: ((MessagesPost) -> Void)?
    /// A conversation's hidden messages covered again (`ConversationHost`): a post opened from
    /// one of them (by conversation, then message) closes.
    public var onCoveredAgain: ((UUID, Set<UUID>) -> Void)?
    /// A link in a message, or "Open on <platform>".
    public var onOpenLink: ((URL) -> Void)?
    /// Called synchronously at a deferred open's tap (a link or card in Info's gallery) to
    /// capture the window's side-pane intent ticket before any wait or sheet dismissal.
    public var takeLateOpener: (@MainActor () -> MessagesLateOpener)?
    /// Add Friends (the Passport's flow), from the header, the empty list, New Message and Add
    /// People. Nil: the empty list has no button.
    public var onAddFriend: (() -> Void)?
    /// Add Friends with a typed username found (New Message's "Add @ben").
    public var onFind: ((String) -> Void)?
    /// The Passport, from the list's header. Nil: the header has no Passport button.
    public var onShowPassport: (() -> Void)?
    /// Start Fresh on the list of a phone without the account key; without it, the Passport.
    public var onStartFresh: (() -> Void)?
    /// Use Another Device and the Scan Code row (key-recovery-design §4): the Passport's code and
    /// its scanner.
    public var onUseAnotherDevice: (() -> Void)?
    public var onScanJoinCode: (() -> Void)?
    /// A message sent from the conversation on screen has left (the moment for the one
    /// notification ask, `messages-placement.md` §8).
    public var onSendDelivered: (() -> Void)?
    /// More items for a message's menu and a conversation's (Report, Block): safety's, added by
    /// the shell. The presenter for their sheets is this controller.
    public var messageMenuItems: ((_ conversation: UUID, _ message: UUID) -> [UIMenuElement])?
    public var conversationMenuItems: ((_ conversation: UUID) -> [UIMenuElement])?
    /// Report… and Block for a group member who is not the user (Info's member list), and for
    /// someone else's reaction (the who-reacted card): safety's, added by the shell (App Review
    /// 1.2). Nil: the rows offer none.
    public var memberMenuItems: ((_ conversation: UUID, _ member: ChatMember) -> [UIMenuElement])?
    public var reactionMenuItems: ((_ conversation: UUID, _ message: UUID, _ author: UUID, _ person: ChatPerson, _ emoji: String) -> [UIMenuElement])?
    /// The requests row (the Passport's requests screen).
    public var onShowRequests: (() -> Void)?
    /// Check Code on a key change row: the Passport's scanner, whose match accepts the new key
    /// as verified. Nil: the row offers Accept only.
    public var onCheckCode: ((ChatPerson) -> Void)?
    /// A mention of someone else tapped in a group (group mentions): their person card, made from
    /// what this phone knows (`PassportHost.commenterCard`, as a commenter's name opens it).
    /// Account id and username. Nil, or no card: the group's Info, where they are listed.
    public var makePersonCard: ((_ accountID: String, _ handle: String) -> PassportFoundModel?)?

    private let model: any MessagesUIModel
    private let style: Style
    private let navigation = UINavigationController()
    private lazy var list = ConversationListViewController(model: model, host: self)

    public init(model: any MessagesUIModel, style: Style) {
        self.model = model
        self.style = style
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidLoad() {
        super.viewDidLoad()
        Paper.apply(to: view)
        view.accessibilityIdentifier = "messages"
        navigation.setNavigationBarHidden(true, animated: false)
        if style != .held { navigation.setViewControllers([list], animated: false) }
        navigation.delegate = self
        addChild(navigation)
        navigation.view.frame = view.bounds
        navigation.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        navigation.view.backgroundColor = .clear
        view.addSubview(navigation.view)
        navigation.didMove(toParent: self)
        // The bar is hidden (the screens pin their own headers); the edge swipe back and the
        // full-width one (iOS 26) stay, as in Messages (`SwipeBack`). The navigation makes its
        // pop gestures with its view: before that there were none to keep (the edge swipe was
        // the hidden bar's, off).
        SwipeBack.keep(navigation)

        notice.font = MessagesDesign.font(.footnote, weight: .medium)
        notice.adjustsFontForContentSizeCategory = true
        notice.textColor = Palette.messageOwnText
        notice.backgroundColor = Palette.messageOwnBubble
        notice.textAlignment = .center
        notice.numberOfLines = 0
        notice.layer.cornerRadius = 14
        notice.layer.cornerCurve = .continuous
        notice.clipsToBounds = true
        notice.alpha = 0
        notice.accessibilityIdentifier = "messages.notice"
        notice.translatesAutoresizingMaskIntoConstraints = false
        place(notice, in: view)
        // An action that did not happen is said once, on whichever screen shows.
        MessagesObservation.track(self) { [weak self] in
            guard let self, let failure = self.model.failure, self.isShown else { return }
            self.model.clearFailure()
            self.say(failure == .tooLate ? MessagesWording.tooLate : (failure == .offline ? MessagesWording.offline : MessagesWording.couldNot))
            Haptic.failed.play(in: self.view)
        }
    }

    private let notice = NoticeLabel()
    private var noticeToken = 0

    /// The line near the bottom of `container`, over its keyboard.
    private func place(_ notice: UIView, in container: UIView) {
        notice.removeFromSuperview()
        container.addSubview(notice)
        NSLayoutConstraint.activate([
            notice.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            notice.leadingAnchor.constraint(greaterThanOrEqualTo: container.safeAreaLayoutGuide.leadingAnchor, constant: Spacing.xl),
            notice.bottomAnchor.constraint(equalTo: container.keyboardLayoutGuide.topAnchor, constant: -76),
        ])
    }

    /// One quiet line near the bottom for a moment, on whatever is on top: a failure in a sheet
    /// (a rename in Info, a group being made) shows on that sheet, not behind it.
    public func say(_ text: String) {
        noticeToken += 1
        let token = noticeToken
        notice.text = text
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        if notice.superview !== top.view {
            notice.alpha = 0
            place(notice, in: top.view)
        }
        top.view.bringSubviewToFront(notice)
        UIAccessibility.post(notification: .announcement, argument: text)
        Motion.animate(Motion.quick) { self.notice.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, token == self.noticeToken else { return }
            Motion.animate(Motion.quick) { self.notice.alpha = 0 }
        }
    }

    /// Whether Messages is on screen. The shell sets it when it hides Messages under a page or a
    /// post's tab without removing it: a hidden conversation must not read what arrives.
    public var isShown = true {
        didSet {
            for case let controller as ConversationViewController in navigation.viewControllers {
                controller.isSurfaceShown = isShown
            }
        }
    }

    public func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        if viewController === list { Signposts.signposter.emitEvent(Signposts.messagesLeaveConversation) }
    }

    // MARK: Navigation

    /// The conversation on screen, if one is.
    public var openConversation: UUID? { conversation?.conversationID }

    /// The window's page or state changed: Plain Team's cards on screen say again whether each
    /// place opens now (§2.4), instead of keeping what they said when they were drawn.
    /// - Parameter force: redraw them even when nothing they read looks changed (a sheet closed).
    public func helpPlacesMayHaveChanged(force: Bool = false) {
        conversation?.helpPlacesMayHaveChanged(force: force)
    }

    /// A screen is over the list: the swipe toward the trailing edge goes back to it.
    public var canGoBack: Bool { isViewLoaded && navigation.viewControllers.count > 1 }

    private var conversation: ConversationViewController? {
        navigation.topViewController as? ConversationViewController
    }

    #if DEBUG
    /// Tests: the conversation controller on top of the stack, and the last notice toast shown.
    var openConversationControllerForTests: ConversationViewController? { conversation }
    var lastNoticeTextForTests: String? { notice.text }
    #endif

    /// Shows a conversation: the one on screen stays, another replaces it. When `message` is given,
    /// the conversation scrolls to it and flashes it (silently staying in place when the message is
    /// gone).
    public func open(_ id: UUID, revealing message: UUID? = nil, animated: Bool) {
        loadViewIfNeeded()
        guard model.summary(id) != nil else { return }
        if conversation?.conversationID != id {
            let controller = ConversationViewController(conversation: id, model: model, host: self, showsBack: style != .held)
            controller.helpPlaces = helpPlaces
            controller.packages = packages
            controller.isSurfaceShown = isShown
            navigation.setViewControllers(style == .held ? [controller] : [list, controller], animated: animated && !Motion.prefersCrossfade)
        }
        if let message {
            conversation?.reveal(fromGallery: message, flash: true, announceIfGone: false)
        }
    }

    /// The list is what shows: no conversation over it, nothing on its way in or out, no sheet.
    public var isListShownAlone: Bool {
        isViewLoaded && navigation.topViewController === list && navigation.transitionCoordinator == nil
            && presentedViewController == nil
    }

    /// Back to the list.
    public func showList(animated: Bool) {
        loadViewIfNeeded()
        navigation.popToRootViewController(animated: animated && !Motion.prefersCrossfade)
    }

    /// The composer's field takes the keyboard (a notification's reply, the pane's focus).
    public func focusComposer() {
        conversation?.composer.textView.becomeFirstResponder()
    }

    /// New Message: the people picker.
    public func showNewMessage() {
        // Add Friends goes over the picker: closing it comes back here, picks and all.
        let addFriend: (() -> Void)? = onAddFriend == nil ? nil : { [weak self] in self?.onAddFriend?() }
        let find: ((String) -> Void)? = onFind == nil ? nil : { [weak self] handle in self?.onFind?(handle) }
        weak var sheet: UIViewController?
        let picker = PeoplePickerView(
            model: model, onCancel: { [weak self] in self?.dismiss(animated: true) }, onAddFriend: addFriend, onFind: find,
            onStart: { [weak self] people, name in
                guard let self else { return false }
                Signposts.signposter.emitEvent(Signposts.messagesNew, "\(people.count > 1 ? "group" : "conversation")")
                // The sheet stays up until the conversation exists: a failure keeps the picks and
                // the name, and its line shows over the sheet.
                guard let id = await self.model.startConversation(with: people, name: name) else { return false }
                // Closed meanwhile (Cancel, a swipe): the conversation is made, nothing else moves.
                guard let sheet, sheet.presentingViewController != nil, !sheet.isBeingDismissed else { return true }
                sheet.dismiss(animated: true)
                self.open(id, animated: true)
                return true
            }
        )
        sheet = presentSheet(picker, detents: [.large()])
    }

    /// The info sheet of the conversation on screen.
    public func showInfo() {
        guard let id = openConversation else { return }
        // Info covers the window's field (the composer, or the address field beside the pane on
        // the Duo's inner screen): its keyboard goes, and does not come back over a tile's hold
        // menu (captures-6, Duo inner).
        view.window?.endEditing(true)
        let bridge = ChatGalleryBridge(messages: self, conversation: conversation)
        var info = ChatInfoView(
            model: model, conversation: id, onDone: { [weak self] in self?.dismiss(animated: true) },
            onGone: { [weak self] in
                self?.dismiss(animated: true)
                self?.showList(animated: true)
            },
            moreActions: { [weak self] in self?.conversationMenuItems?(id) ?? [] },
            memberActions: { [weak self] member in self?.memberMenuItems?(id, member) ?? [] },
            onAddFriend: onAddFriend == nil ? nil : { [weak self] in self?.onAddFriend?() },
            host: bridge
        )
        // A short window opens it tall: its half held only the avatar (the Duo's inner screen).
        // A tall one opens it to the end of the gallery's first row of tiles, never through a
        // row (lead's review, 2026-12-10: the gallery above the fold).
        let height = view.window?.bounds.height ?? view.bounds.height
        let largeText = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let fold = InfoFold()
        // The sheet's view holds the fold and the bridge through these closures (the fold holds
        // the sheet weakly).
        info.onFold = { y in
            _ = bridge
            fold.measured(y)
        }
        let host = presentSheet(
            info, detents: [fold.detent, .large()],
            opensTall: InfoSheetHeight.opensTall(inWindowOfHeight: height, accessibilityText: largeText)
        )
        fold.sheet = host.sheetPresentationController
    }

    @discardableResult
    private func presentSheet(
        _ content: some View, detents: [UISheetPresentationController.Detent], opensTall: Bool = false
    ) -> UIViewController {
        let host = KeyboardExpandingSheet(rootView: NavigationStack { content })
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .pageSheet
        if let sheet = host.sheetPresentationController {
            sheet.detents = detents
            sheet.prefersGrabberVisible = detents.count > 1
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
            if opensTall { sheet.selectedDetentIdentifier = .large }
        }
        (presentedViewController ?? self).present(host, animated: true)
        return host
    }

    // MARK: ConversationListHost

    func listOpen(_ conversation: UUID) { open(conversation, animated: true) }
    func listNewMessage() { showNewMessage() }
    func listDone() { onDone?() }
    func listMenuItems(for conversation: UUID) -> [UIMenuElement] { conversationMenuItems?(conversation) ?? [] }
    func listAddFriend() { onAddFriend?() }
    func listShowRequests() { onShowRequests?() }
    func listShowPassport() { onShowPassport?() }
    func listStartFresh() { (onStartFresh ?? onShowPassport)?() }
    func listUseAnotherDevice() { (onUseAnotherDevice ?? onShowPassport)?() }
    func listScanJoinCode() { (onScanJoinCode ?? onShowPassport)?() }
    var listShowsDone: Bool { style == .fullScreen }
    var listCanAddFriend: Bool { true }
    var listCanShowPassport: Bool { onShowPassport != nil }

    // MARK: ConversationHost

    func conversation(_ conversation: ConversationViewController, openPost message: ChatMessage) {
        guard let card = message.card else { return }
        onOpenPost?(MessagesPost(conversation: conversation.conversationID, message: message.id, card: card))
    }

    func conversation(_ conversation: ConversationViewController, coveredAgain messages: Set<UUID>) {
        onCoveredAgain?(conversation.conversationID, messages)
    }

    func conversation(_ conversation: ConversationViewController, openLink url: URL) {
        onOpenLink?(url)
    }

    func conversation(_ conversation: ConversationViewController, showPackage key: String) {
        onShowPackage?(key)
    }

    func makeLateOpener() -> MessagesLateOpener {
        takeLateOpener?() ?? MessagesLateOpener(
            openLink: { [weak self] url in self?.onOpenLink?(url) },
            openPost: { [weak self] post in self?.onOpenPost?(post) }
        )
    }

    func conversationShowInfo(_ conversation: ConversationViewController) { showInfo() }

    func conversation(_ conversation: ConversationViewController, menuItemsFor message: ChatMessage) -> [UIMenuElement] {
        messageMenuItems?(conversation.conversationID, message.id) ?? []
    }

    var conversationOffersReactionMenu: Bool { reactionMenuItems != nil }

    func conversation(
        _ conversation: ConversationViewController, menuItemsForReaction emoji: String, by person: ChatPerson, on message: ChatMessage
    ) -> [UIMenuElement] {
        reactionMenuItems?(conversation.conversationID, message.id, message.sender.id, person, emoji) ?? []
    }

    func conversation(_ conversation: ConversationViewController, say text: String) { say(text) }

    var conversationCanCheckCode: Bool { onCheckCode != nil }

    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) { onCheckCode?(person) }

    /// A mention tapped. Nothing reaches the server for it (a tap must not say whom the user
    /// looked at; opening a chat with them would, by its read position and its visible signal):
    /// one's own name opens the Passport, anyone else's their person card, shown from this
    /// phone's own lists (friends, requests, blocks) as a commenter's is. Without a card (no
    /// Passport, no username) the group's Info, where they are listed.
    func conversation(_ conversation: ConversationViewController, openPerson mention: ChatMention) {
        if mention.isMe {
            onShowPassport?()
            return
        }
        if !mention.handle.isEmpty, let card = makePersonCard?(mention.person.uuidString.lowercased(), mention.handle) {
            return showPersonCard(card)
        }
        showInfo()
    }

    /// The person card as a sheet over the conversation: Message opens their chat with the user
    /// (a friend's), Add sends a request from the card. Report and Block stay in the person's
    /// chat and the group's Info: a mention is no content of theirs to report.
    private func showPersonCard(_ card: PassportFoundModel) {
        guard presentedViewController == nil else { return }
        let outside = FoundCardOutside(
            openConversation: { [weak self] id in
                self?.dismiss(animated: true) {
                    guard let self, let conversation = UUID(uuidString: id) else { return }
                    self.open(conversation, animated: true)
                }
            },
            report: nil, block: nil
        )
        let hosting = UIHostingController(rootView: FoundCardView(model: card, outside: outside))
        hosting.view.accessibilityIdentifier = "chat.personCard"
        hosting.modalPresentationStyle = .pageSheet
        if let sheet = hosting.sheetPresentationController {
            // Half the screen, the whole of it by a drag (the card scrolls at the accessibility sizes).
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(hosting, animated: true)
    }

    func conversationDidDeliverSend(_ conversation: ConversationViewController) {
        onSendDelivered?()
        // The notifications' second chance: once per device, while iOS has never asked.
        let ask = PassportNotificationsAsk.shared
        Task { [weak conversation] in
            if ask.status == nil { await ask.refresh() }
            guard let conversation, conversation.isShowing, ask.takeLine() else { return }
            conversation.showNotificationsLine(
                onTurnOn: { Task { await ask.turnOnFromLine() } },
                onClose: { Signposts.signposter.emitEvent(Signposts.passportNotifications, "lineClose") }
            )
            Self.hideLineOnAnswer(in: conversation, ask: ask)
        }
    }

    /// iOS answered elsewhere (the Passport's row, the Settings app): the line has nothing left
    /// to offer and goes.
    private static func hideLineOnAnswer(in conversation: ConversationViewController, ask: PassportNotificationsAsk) {
        let answered = withObservationTracking {
            ask.status != .notAsked
        } onChange: { [weak conversation] in
            Task { @MainActor in
                guard let conversation else { return }
                hideLineOnAnswer(in: conversation, ask: ask)
            }
        }
        if answered { conversation.composer.hideNotificationsLine() }
    }

    func conversationGoBack(_ conversation: ConversationViewController) {
        showList(animated: true)
    }

    // MARK: The post zoom

    /// Whether `post` may still open now (after an app-link check): its chat still has the
    /// message, not unsent or deleted, still carrying a card, and not covered by the chat's
    /// hidden visit now.
    public func postStillOpenable(_ post: MessagesPost) -> Bool {
        guard let summary = model.summary(post.conversation),
              let message = model.messages(in: post.conversation).first(where: { $0.id == post.message }),
              message.kind == .message,
              message.card != nil else { return false }
        let marked = summary.hiddenMessageIDs.contains(message.id)
        let carriesMedia = HiddenMessages.carriesMedia(message)
        if let open = conversation, open.conversationID == post.conversation {
            if open.hiddenState.isCovered(id: message.id, isHidden: marked, carriesMedia: carriesMedia) { return false }
            if summary.hidesMedia, carriesMedia, !open.hiddenState.shownIDs.contains(message.id) { return false }
            return true
        }
        return !(marked || (summary.hidesMedia && carriesMedia))
    }

    /// Gets `message`'s card on screen, opening its conversation at it when another screen
    /// shows. False when the conversation or the message is gone: the page then fades.
    public func preparePost(conversation id: UUID, message: UUID, reveal: Bool) -> Bool {
        loadViewIfNeeded()
        guard model.summary(id) != nil else {
            // The conversation is gone: Back lands on the list.
            navigation.popToRootViewController(animated: false)
            return false
        }
        if conversation?.conversationID != id {
            let controller = ConversationViewController(conversation: id, model: model, host: self)
            controller.helpPlaces = helpPlaces
            controller.packages = packages
            controller.isSurfaceShown = isShown
            navigation.setViewControllers([list, controller], animated: false)
        }
        guard let conversation else { return false }
        view.layoutIfNeeded()
        conversation.loadViewIfNeeded()
        conversation.view.layoutIfNeeded()
        guard conversation.message(message) != nil else { return false }
        if reveal { conversation.revealPost(message) }
        return true
    }

    /// The card's picture (the whole card when it has none) in `target`; nil when not on screen.
    public func postFrame(for message: UUID, in target: UIView) -> CGRect? {
        conversation?.postFrame(for: message, in: target)
    }

    /// Hides the card's picture while the moving page stands in for it (nil shows every one).
    public func setPostHidden(_ message: UUID?) {
        conversation?.setPostPictureHidden(message)
    }

    /// The card's decoded picture: the moving page's stand-in until the page paints.
    public func postPicture(for message: UUID) -> UIImage? {
        conversation?.postPicture(for: message)
    }

    public func setPostLocked(_ locked: Bool) {
        conversation?.setScrollLocked(locked)
    }

    /// First the surface the cards are on (it zooms with the card), then what fades.
    public var postTransitionContent: [UIView] {
        conversation?.postTransitionContent ?? [navigation.view]
    }

    public var postHost: UIView { conversation?.collectionView ?? view }
    public var postCardWidth: CGFloat { conversation?.postCardWidth ?? view.bounds.width }
}
/// Info's gallery's way back into the chat under the sheet (`ChatGalleryHost`): the chat's visit
/// to hidden messages, read from `ConversationViewController.hiddenState` (docs/state-rules.md,
/// "Who else reads the visit"), and Show in Chat and a link's tap, which close Info first.
@MainActor
final class ChatGalleryBridge: ChatGalleryHost {
    private weak var messages: MessagesViewController?
    private weak var conversation: ConversationViewController?

    init(messages: MessagesViewController, conversation: ConversationViewController?) {
        self.messages = messages
        self.conversation = conversation
    }

    /// No chat screen under Info: nothing hidden shows (all media covered, as Hide Media).
    func galleryCoverRule() -> HiddenCoverRule {
        conversation?.hiddenState.coverRule ?? HiddenCoverRule(hidesMedia: true)
    }

    func galleryShowAll(_ loaded: Set<UUID>) { conversation?.showAllHidden(at: nil, alsoLoaded: loaded) }

    func galleryNoteFilter() -> ChatGalleryNoteFilter? {
        guard let conversation else { return ChatGalleryNoteFilter(hidesMedia: false, known: []) }
        let visit = conversation.hiddenVisit
        return ChatGalleryNoteFilter(
            hidesMedia: conversation.hidesMedia, known: [],
            marks: visit.marks, granted: visit.grantedElsewhere, marked: visit.markedElsewhere, media: visit.mediaElsewhere
        )
    }

    func galleryNote(_ items: [ChatGalleryCoverQuery]) {
        conversation?.noteGalleryItems(items.map { (id: $0.message, isHidden: $0.isMarked, carriesMedia: $0.carriesMedia) })
    }

    func galleryNoteChanges(_ changed: [ChatGalleryCoverQuery], removed: Set<UUID>, hidesMedia: Bool) {
        conversation?.noteGalleryItems(
            changed: changed.map { (id: $0.message, isHidden: $0.isMarked, carriesMedia: $0.carriesMedia) },
            removed: removed, hidesMedia: hidesMedia
        )
    }

    /// The visit's one change signal (`HiddenVisitState.revision`).
    func galleryObserveVisit(_ changed: @escaping @MainActor () -> Void) {
        guard let state = conversation?.hiddenState else { return }
        seenRevision = state.revision
        MessagesObservation.track(self) { [weak self] in
            guard let self, state.revision != self.seenRevision else { return }
            self.seenRevision = state.revision
            changed()
        }
    }

    private var seenRevision = 0

    func galleryShowInChat(_ item: ChatGalleryCoverQuery) {
        let conversation = conversation
        messages?.dismiss(animated: true) {
            guard let conversation else { return }
            // The gallery's items leave the visit once the chat has paged the message in.
            conversation.reveal(fromGallery: item.message, finally: { conversation.noteGalleryItems([]) })
        }
    }

    func galleryDeleted(_ message: UUID) { conversation?.endContext(about: message) }

    func galleryTakeOpener() -> MessagesLateOpener {
        messages?.makeLateOpener() ?? MessagesLateOpener(openLink: { _ in }, openPost: { _ in })
    }

    func galleryOpen(
        _ link: ChatGalleryLink, item: ChatGalleryCoverQuery, opener: MessagesLateOpener,
        stillThere: @escaping @MainActor () async -> Bool
    ) {
        let conversation = conversation
        messages?.dismiss(animated: true) {
            guard let conversation else { return }
            Task { @MainActor in
                // Gone while Info closed (unsent, deleted, an edit that took the address out):
                // nothing opens (independent review 9).
                let there = await stillThere()
                // Covered while Info closed (a Hide, here or from another phone, or the visit's
                // end): nothing opens. The chat's marks as they are now decide, not the ones read
                // when the row was tapped (independent review 6).
                let marked = conversation.summary.map { $0.hiddenMessageIDs.contains(item.message) } ?? item.isMarked
                guard there, !conversation.hiddenState.isCovered(id: item.message, isHidden: marked, carriesMedia: item.carriesMedia) else {
                    conversation.noteGalleryItems([])
                    return
                }
                conversation.open(fromGallery: link, message: item.message, opener: opener, finally: { conversation.noteGalleryItems([]) })
            }
        }
    }
}

/// The notice's capsule: text with room around it.
private final class NoticeLabel: UILabel {
    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + 28, height: size.height + 14)
    }
}
/// Info's first height: the end of the gallery's first row of tiles (it was Mute's section until
/// the gallery came, 2026-12-10), measured as the sheet first lays out, plus a margin, never more
/// than the screen allows; `InfoSheetHeight.foldBefore` until it is known.
@MainActor
final class InfoFold {
    static let identifier = UISheetPresentationController.Detent.Identifier("chat.info.fold")
    weak var sheet: UISheetPresentationController?
    private(set) var height: CGFloat?

    var detent: UISheetPresentationController.Detent {
        .custom(identifier: Self.identifier) { [weak self] context in
            InfoSheetHeight.fold(measured: self?.height, maximum: context.maximumDetentValue)
        }
    }

    private var firstMeasured: CFTimeInterval?

    /// Follows the list's first layouts (rows settle from estimates to their heights over a few
    /// passes), then holds: once settled, a change is the list scrolling, not the content.
    func measured(_ windowY: CGFloat) {
        // From the window to the sheet's own top, both read now, so the sheet's rise cancels out.
        guard let view = sheet?.presentedViewController.view, let window = view.window else { return }
        let y = windowY - view.convert(CGPoint.zero, to: window).y
        guard y > 0 else { return }
        let now = CACurrentMediaTime()
        if let firstMeasured, now - firstMeasured > Self.settle { return }
        if firstMeasured == nil { firstMeasured = now }
        guard height.map({ abs($0 - y) > 0.5 }) ?? true else { return }
        height = y
        sheet?.animateChanges { sheet?.invalidateDetents() }
    }

    /// How long the first layouts may still move the fold.
    static let settle: CFTimeInterval = 0.6
}

/// How tall Info opens: at full height in a short window, where its half held only the avatar,
/// and at the accessibility text sizes, where half held the avatar and the name's label (as Send
/// in Plain does).
nonisolated enum InfoSheetHeight {
    static func opensTall(inWindowOfHeight height: CGFloat, accessibilityText: Bool = false) -> Bool {
        accessibilityText || height < FixedChoices.messagesInfoTallBelowHeight
    }

    /// Room under Mute's section at the first height: inside the gap before the next section, so
    /// the edge never cuts the Members heading either (16 pt showed its top half: captures,
    /// 2026-12-07).
    static let foldMargin: CGFloat = 6

    /// The share of the largest height Info first opens to, before Mute's section is measured:
    /// enough that the list lays Mute out (a list makes only the rows it shows, and at half
    /// height Mute sat just under the edge on an iPhone 17), then it settles to the measure.
    static let foldBefore: CGFloat = 0.62

    /// The fitted height: `measured` (where Mute's section ends) and a margin, at most the
    /// largest the sheet can be; `foldBefore` of that while nothing is measured.
    static func fold(measured: CGFloat?, maximum: CGFloat) -> CGFloat {
        guard let measured else { return (maximum * foldBefore).rounded() }
        return min(maximum, (measured + foldMargin).rounded(.up))
    }
}
#endif

#if os(iOS)
import BrowserCore
import DesignSystem
import Observation
import PerfSignposts
import SwiftUI
import UIKit

nonisolated public struct MessagesPost: Hashable, Sendable {
    public var conversation: UUID
    public var message: UUID
    public var card: PostCard
}

/// Opens a link or post card after a wait. The shell captures the window's side-pane intent ticket
/// at the tap, so a newer pane choice wins (`BrowserCore.IntentGate`).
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

/// The conversation list, with conversations pushed from it: a full-screen surface on phones, the
/// side pane's section on wide screens. The shell runs the post zoom through the `post…` methods.
public final class MessagesViewController: UIViewController, ConversationHost, ConversationListHost,
    UINavigationControllerDelegate {
    public enum Style: Sendable {
        /// The list has Done.
        case fullScreen
        /// The pane has its own close.
        case pane
        /// A held notice's chat alone (`InAppNoticeHeld`): no list under it, so no Back.
        case held
    }

    public var onDone: (() -> Void)?
    /// What Plain Team's cards show and where their Open goes. Set by the shell.
    public weak var helpPlaces: (any HelpPlaceOpening)? {
        didSet { conversation?.helpPlaces = helpPlaces }
    }
    /// What the package strips show and save to. Set by the shell.
    public weak var packages: PackagesModel? {
        didSet { conversation?.packages = packages }
    }
    /// By key.
    public var onShowPackage: ((String) -> Void)?
    public var onOpenPost: ((MessagesPost) -> Void)?
    /// By conversation, then message: a post opened from one of them closes.
    public var onCoveredAgain: ((UUID, Set<UUID>) -> Void)?
    public var onOpenLink: ((URL) -> Void)?
    /// Called synchronously at the tap, before any wait or sheet dismissal.
    public var takeLateOpener: (@MainActor () -> MessagesLateOpener)?
    /// The Passport's flow. Nil: the empty list has no button.
    public var onAddFriend: (() -> Void)?
    public var onFind: ((String) -> Void)?
    /// Nil: the header has no Passport button.
    public var onShowPassport: (() -> Void)?
    /// Nil: the Passport opens instead.
    public var onStartFresh: (() -> Void)?
    /// The Passport's code and its scanner.
    public var onUseAnotherDevice: (() -> Void)?
    public var onScanJoinCode: (() -> Void)?
    public var onSendDelivered: (() -> Void)?
    /// Report and Block, added by the shell. Their sheets are presented from this controller.
    public var messageMenuItems: ((_ conversation: UUID, _ message: UUID) -> [UIMenuElement])?
    public var conversationMenuItems: ((_ conversation: UUID) -> [UIMenuElement])?
    /// Report… and Block (App Review 1.2) for a group member or someone else's reaction. Nil: the rows
    /// offer none.
    public var memberMenuItems: ((_ conversation: UUID, _ member: ChatMember) -> [UIMenuElement])?
    public var reactionMenuItems: ((_ conversation: UUID, _ message: UUID, _ author: UUID, _ person: ChatPerson, _ emoji: String) -> [UIMenuElement])?
    public var onShowRequests: (() -> Void)?
    /// The Passport's scanner, whose match accepts the new key as verified. Nil: the row offers Accept
    /// only.
    public var onCheckCode: ((ChatPerson) -> Void)?
    /// Made from what this phone knows, by account id and username. Nil, or no card: the group's Info.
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
        // The bar is hidden (the screens pin their own headers); the swipes back stay (`SwipeBack`). The
        // navigation makes its pop gestures with its view: before that there are none to keep.
        SwipeBack.keep(navigation)

        // Said once, on whichever screen shows.
        MessagesObservation.track(self) { [weak self] in
            guard let self, let failure = self.model.failure, self.isShown else { return }
            self.model.clearFailure()
            self.say(failure == .tooLate ? MessagesWording.tooLate : (failure == .offline ? MessagesWording.offline : MessagesWording.couldNot))
            Haptic.failed.play(in: self.view)
        }
    }

    private lazy var toast = ToastView()

    /// On whatever is on top: a failure in a sheet shows on that sheet, not behind it.
    public func say(_ text: String) { show(Toast(Toast.line(text))) }

    func show(_ toast: Toast) {
        var top: UIViewController = self
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        if top === self, let conversation {
            self.toast.place(in: conversation.view, above: conversation.composer.topAnchor)
        } else {
            self.toast.place(in: top.view, above: top.view.keyboardLayoutGuide.topAnchor)
        }
        self.toast.show(toast)
    }

    /// The shell sets it when it hides Messages without removing it: a hidden conversation must not
    /// read what arrives.
    public var isShown = true {
        didSet {
            for case let controller as ConversationViewController in navigation.viewControllers {
                controller.isSurfaceShown = isShown
            }
        }
    }

    /// A post fills the window over Messages: its chat stays open, and reads nothing meanwhile.
    public var isCovered = false {
        didSet {
            for case let controller as ConversationViewController in navigation.viewControllers {
                controller.isCovered = isCovered
            }
        }
    }

    public func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        if viewController === list { Signposts.signposter.emitEvent(Signposts.messagesLeaveConversation) }
    }

    // MARK: Navigation

    public var openConversation: UUID? { conversation?.conversationID }

    /// Plain Team's cards say again whether each place opens now.
    /// - Parameter force: redraw them even when nothing they read looks changed (a sheet closed).
    public func helpPlacesMayHaveChanged(force: Bool = false) {
        conversation?.helpPlacesMayHaveChanged(force: force)
    }

    public var canGoBack: Bool { isViewLoaded && navigation.viewControllers.count > 1 }

    private var conversation: ConversationViewController? {
        navigation.topViewController as? ConversationViewController
    }

    #if DEBUG
    var openConversationControllerForTests: ConversationViewController? { conversation }
    var lastNoticeTextForTests: String? { toast.message }
    #endif

    /// With `message`, it scrolls to it and flashes it, or stays in place when the message is gone.
    public func open(_ id: UUID, revealing message: UUID? = nil, animated: Bool) {
        loadViewIfNeeded()
        guard model.summary(id) != nil else { return }
        if conversation?.conversationID != id {
            let controller = ConversationViewController(conversation: id, model: model, host: self, showsBack: style != .held)
            controller.helpPlaces = helpPlaces
            controller.packages = packages
            controller.isSurfaceShown = isShown
            controller.isCovered = isCovered
            navigation.setViewControllers(style == .held ? [controller] : [list, controller], animated: animated && !Motion.prefersCrossfade)
        }
        if let message {
            conversation?.reveal(fromGallery: message, flash: true, announceIfGone: false)
        }
    }

    public var isListShownAlone: Bool {
        isViewLoaded && navigation.topViewController === list && navigation.transitionCoordinator == nil
            && presentedViewController == nil
    }

    public func showList(animated: Bool) {
        loadViewIfNeeded()
        navigation.popToRootViewController(animated: animated && !Motion.prefersCrossfade)
    }

    public func focusComposer() {
        conversation?.composer.textView.becomeFirstResponder()
    }

    public func showNewMessage() {
        // Over the picker, so closing it comes back to the picks.
        let addFriend: (() -> Void)? = onAddFriend == nil ? nil : { [weak self] in self?.onAddFriend?() }
        let find: ((String) -> Void)? = onFind == nil ? nil : { [weak self] handle in self?.onFind?(handle) }
        weak var sheet: UIViewController?
        let picker = PeoplePickerView(
            model: model, onCancel: { [weak self] in self?.dismiss(animated: true) }, onAddFriend: addFriend, onFind: find,
            onStart: { [weak self] people, name in
                guard let self else { return false }
                Signposts.signposter.emitEvent(Signposts.messagesNew, "\(people.count > 1 ? "group" : "conversation")")
                // The sheet stays up until the conversation exists, so a failure keeps the picks and the name.
                guard let id = await self.model.startConversation(with: people, name: name) else { return false }
                // Closed meanwhile: the conversation is made, nothing else moves.
                guard let sheet, sheet.presentingViewController != nil, !sheet.isBeingDismissed else { return true }
                sheet.dismiss(animated: true)
                self.open(id, animated: true)
                return true
            }
        )
        sheet = presentSheet(picker, detents: [.large()])
    }

    public func showInfo() {
        guard let id = openConversation else { return }
        // Info covers the window's field: its keyboard must not come back over a tile's hold menu.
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
        // A short window opens it tall, as its half holds only the avatar. A tall one opens it to the end
        // of the gallery's first row, never through a row.
        let height = view.window?.bounds.height ?? view.bounds.height
        let largeText = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        let fold = InfoFold()
        // The sheet's view holds the fold and the bridge through these closures (the fold holds the sheet
        // weakly).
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
    func conversation(_ conversation: ConversationViewController, show toast: Toast) { show(toast) }

    var conversationCanCheckCode: Bool { onCheckCode != nil }

    func conversation(_ conversation: ConversationViewController, checkCodeOf person: ChatPerson) { onCheckCode?(person) }

    /// Nothing reaches the server for a mention's tap: it must not say whom the user looked at, as
    /// opening a chat with them would. One's own name opens the Passport, anyone else's their card from
    /// this phone's own lists.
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

    /// Without Report and Block: a mention is no content of theirs to report.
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
            // By a drag to the whole screen, as the card scrolls at the accessibility sizes.
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(hosting, animated: true)
    }

    func conversationDidDeliverSend(_ conversation: ConversationViewController) {
        onSendDelivered?()
        // Once per device, while iOS has never asked.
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

    /// iOS answered elsewhere (the Passport's row, the Settings app).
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

    /// After an app-link check: its chat still has the message, with a card the hidden visit does not
    /// cover.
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

    /// False when the conversation or the message is gone: the page then fades.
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
            controller.isCovered = isCovered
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

    /// The whole card when it has no picture; nil when not on screen.
    public func postFrame(for message: UUID, in target: UIView) -> CGRect? {
        conversation?.postFrame(for: message, in: target)
    }

    public func setPostHidden(_ message: UUID?) {
        conversation?.setPostPictureHidden(message)
    }

    /// The moving page's stand-in until the page paints.
    public func postPicture(for message: UUID) -> UIImage? {
        conversation?.postPicture(for: message)
    }

    public func setPostLocked(_ locked: Bool) {
        conversation?.setScrollLocked(locked)
    }

    /// First the surface the cards are on, which zooms with the card, then what fades.
    public var postTransitionContent: [UIView] {
        conversation?.postTransitionContent ?? [navigation.view]
    }

    public var postHost: UIView { conversation?.collectionView ?? view }
    public var postCardWidth: CGFloat { conversation?.postCardWidth ?? view.bounds.width }
}
/// What Info's gallery asks of the chat under the sheet: its visit to hidden messages
/// (docs/state-rules.md, "Who else reads the visit"), Show in Chat and a link's tap.
@MainActor
final class ChatGalleryBridge: ChatGalleryHost {
    private weak var messages: MessagesViewController?
    private weak var conversation: ConversationViewController?

    init(messages: MessagesViewController, conversation: ConversationViewController?) {
        self.messages = messages
        self.conversation = conversation
    }

    /// With no chat screen under Info nothing hidden shows.
    func galleryCoverRule() -> HiddenCoverRule {
        conversation?.hiddenState.coverRule ?? HiddenCoverRule(hidesMedia: true)
    }

    func galleryShow(_ toast: Toast) { messages?.show(toast) }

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
            // They leave the visit once the chat has paged the message in.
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
                // Gone while Info closed (unsent, deleted, an edit): nothing opens.
                let there = await stillThere()
                // The chat's marks as they are now decide, not the ones read at the tap: a Hide while Info closed
                // opens nothing.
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

/// Info's first height: the end of the gallery's first row of tiles, measured as the sheet first
/// lays out; `InfoSheetHeight.foldBefore` until it is known.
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

    /// Holds once settled: a later change is the list scrolling, not the content.
    func measured(_ windowY: CGFloat) {
        // Both read now, so the sheet's rise cancels out.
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

    static let settle: CFTimeInterval = 0.6
}

/// Full height in a short window and at the accessibility text sizes, where its half holds little
/// more than the avatar.
nonisolated enum InfoSheetHeight {
    static func opensTall(inWindowOfHeight height: CGFloat, accessibilityText: Bool = false) -> Bool {
        accessibilityText || height < FixedChoices.messagesInfoTallBelowHeight
    }

    /// Small enough that the edge never cuts into what comes next.
    static let foldMargin: CGFloat = 6

    /// Before anything is measured: enough that the list lays out the rows it is measured by (it makes
    /// only the rows it shows).
    static let foldBefore: CGFloat = 0.62

    /// `measured` and a margin, at most `maximum`; `foldBefore` of that while nothing is measured.
    static func fold(measured: CGFloat?, maximum: CGFloat) -> CGFloat {
        guard let measured else { return (maximum * foldBefore).rounded() }
        return min(maximum, (measured + foldMargin).rounded(.up))
    }
}
#endif

#if canImport(UIKit)
import BrowserCore
import DesignSystem
import FeatureUI
import Messages
import Observation
import PerfSignposts
import TabGalleryUI
import UIKit
import WebEngine
import os

/// Where a post tab's Back returns to: the conversation and the message whose card opened it.
nonisolated struct MessagesOpener: Codable, Hashable, Sendable {
    var conversation: UUID
    var message: UUID
}

/// Messages' place in the app. The app sets `service` once, after the first frame, and tells each window (`startMessagesIfNeeded`).
/// Without a service (and outside the fixtures) Messages has no entry anywhere.
@MainActor
public enum MessagesEntry {
    public static var service: MessagesService?
    /// Signed out (or mid sign-up), the Messages chip opens the Passport screen instead. While this is nil Messages opens on its own empty
    /// state.
    public static var showPassport: ((UIViewController) -> Void)?
    /// The Passport, with its confirmation up.
    public static var startFresh: ((UIViewController) -> Void)?
    /// The Passport, with the code up.
    public static var useAnotherDevice: ((UIViewController) -> Void)?
    /// The Passport's scanner.
    public static var scanJoinCode: ((UIViewController) -> Void)?
    /// The Passport's flow.
    public static var addFriend: ((UIViewController) -> Void)?
    /// Add Friends with a username found.
    public static var find: ((UIViewController, String) -> Void)?
    /// Friend requests: Add Friends, where they are.
    public static var showRequests: ((UIViewController) -> Void)?

    /// The user's first send that left, with its conversation on screen. Called once per launch.
    public static var afterFirstSend: (() -> Void)?
    static var hasToldFirstSend = false

    /// `-PlainMessagesDesign [state]`: the interface on its own made-up data (captures, UI tests, the Release perf run). States: `standard`,
    /// `empty`, `offline`. Isolated runs only (`TestIsolation`).
    static let designArgument = "-PlainMessagesDesign"

    static var designScenario: MessagesFixtureModel.Scenario? {
        guard TestIsolation.isActive else { return nil }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: designArgument) else { return nil }
        let name = index + 1 < arguments.count ? arguments[index + 1] : ""
        return MessagesFixtureModel.Scenario(rawValue: name) ?? .standard
    }

    /// `-PlainMessagesOpen <what>`: what shows once launch has settled: `list`, `conversation:<n>` (the n-th of the list), `new`,
    /// `info:<n>`, `send`.
    static var openRequest: String? {
        guard TestIsolation.isActive else { return nil }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainMessagesOpen"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// By tab: one store for every window.
    static var openers: [UUID: MessagesOpener] = [:]
    static var hasLoadedOpeners = false

    #if DEBUG
    /// Tests only: Messages' shell paths without the process-wide cached `made` model.
    static var debugModelOverride: (any MessagesUIModel)?
    #endif

    /// One model per process, shared by every window. Nil until the app gives its service.
    static var model: (any MessagesUIModel)? {
        #if DEBUG
        if let debugModelOverride { return debugModelOverride }
        #endif
        if let made { return made }
        #if DEBUG
        FixturePhotos.installIfRequested()
        #endif
        if let scenario = requestedDesign {
            made = MessagesFixtureModel(scenario)
            #if DEBUG
            if let made { FixturePhotos.installGroupPhotoIfRequested(in: made.conversations) }
            #endif
        } else {
            if service == nil, wantsFixtures { service = MessagesService.preview() }
            made = service.map { MessagesServiceModel(service: $0) }
        }
        return made
    }
    private static var made: (any MessagesUIModel)?
    /// Read once: `model` is asked on layout while there is no service.
    private static let requestedDesign = designScenario
    private static let wantsFixtures = MessagesService.wantsFixtures

    public static var isDesignMode: Bool { requestedDesign != nil }

    public static func designHasConversation(_ id: String) -> Bool {
        guard requestedDesign != nil, let uuid = UUID(uuidString: id) else { return false }
        return model?.summary(uuid) != nil
    }
}

enum MessagesSurfaceMotion {
    /// On its spring, from where it is now (Reduce Motion: a crossfade).
    case animated
    /// A fold, a capture's launch, a link that takes the screen.
    case instant
    /// A card's zoom already put the views where they belong.
    case placed
}

final class MessagesShellState: Observable {
    private let observation = ObservationRegistrar()
    /// Phones; made the first time Messages opens.
    #if DEBUG
    /// Tests.
    var settlesForTest = 0
    /// This window's own offer of Messages in place of the process's (tests), so another suite can't change it.
    var offerForTest: Bool?
    #endif
    var surface: MessagesViewController?
    private var _surfaceTarget = false
    fileprivate(set) var holdsClock = false
    /// What the surface was last drawn for (`renderMessagesSurface`): where its motion is heading, not the state, which is
    /// `BrowserViewController.isMessagesOpen`. Observed by `BrowserViewController+Notices`, so a held notice toast retries when the surface
    /// closes.
    var surfaceTarget: Bool {
        get {
            observation.access(self, keyPath: \.surfaceTarget)
            return _surfaceTarget
        }
        set {
            guard _surfaceTarget != newValue else { return }
            observation.withMutation(of: self, keyPath: \.surfaceTarget) { _surfaceTarget = newValue }
        }
    }
    /// The surface's place between off screen (0) and the screen (1): one value, so a tap mid-way turns it around from where it is.
    let surfaceDriver = SpringDriver(spring: Motion.surfaceArriveSpring, value: 0, restDistance: 0.0005)
    var surfaceGeneration = 0
    /// Runs at the surface's next rest.
    var afterSurfaceRest: [() -> Void] = []
    /// `.animated` except inside `setMessagesOpen(_:motion:)`.
    var surfaceMotion = MessagesSurfaceMotion.animated
    var surfaceInterval: OSSignpostIntervalState?
    #if DEBUG
    /// While a tap script watches (`DebugFadeCheck`).
    var debugFades: DebugFadeCheck?
    /// Card app-link checks started and answered in this window (`debug.cardOffers`, UI tests with `-PlainAppLinkAnswer`).
    var debugOfferStarts = 0
    var debugOfferAnswers = 0
    var debugCardOffersView: UIView?
    /// Latest `AppLinkCenter` arrival milestone (`arrival=pending|timedout|answered loads=N`), as `debug.arrivals`.
    var debugArrivalsView: UIView?
    /// By `openWebLink`, for the tap script's report.
    var debugLinkCheckStarts = 0
    var debugLinkCheckAnswers = 0
    /// Doors dropped via `dropStalePaneIntent(door:)` (unit tests).
    var debugDroppedPaneDoors: [String] = []
    #endif
    /// Over the surface while it arrives: it takes the touches, so a second fast tap meant for the bar's button never lands on whatever is
    /// passing under the finger. Done stays in reach through it.
    let surfaceShield = MessagesSurfaceShield()
    var zoom: TabGalleryTransition? {
        didSet { if zoom == nil, oldValue != nil { onZoomEnd() } }
    }
    var onZoomEnd: () -> Void = {}
    var zoomSource: MessagesZoomSource?
    /// Captured when the running zoom started, to gate its ending.
    var zoomTicket: IntentGate.Ticket?
    /// Bumped when a zoom is replaced, so a late end is ignored.
    var zoomGeneration = 0
    /// The generation of the last zoom Back runs into a chat's card: that zoom puts Messages on screen, not a page.
    var backZoomGeneration: Int?
    /// A page asked for while Back's zoom runs: it gets its room once the zoom lands (`messagesBackEnded`), so the zoom's end never covers
    /// it.
    var pageAskedDuringBack: (ask: PageAsk, animated: Bool, ticket: IntentGate.Ticket)?
    var isZoomingBack: Bool { zoom != nil && backZoomGeneration == zoomGeneration }
    /// A chat's link or card is with iOS, which may hand it to its app: a second tap meanwhile does nothing.
    var isOfferingCardToApp = false
    var openInterval: OSSignpostIntervalState?
    var didStart = false
    let viewer = PostViewerShellState()
}

/// How a Messages entry path handles its side-pane or surface step. What is not the pane's (closing sheets, choosing the conversation,
/// the Passport) always runs.
private enum MessagesPaneAction: Sendable {
    case cause(PaneCause)
    /// The receiving window changed or had no bound ticket: signposts `door`.
    case drop(StaticString)

    @MainActor
    func deferred(on browser: BrowserViewController, defaultDoor: StaticString) -> MessagesPaneAction {
        switch self {
        case .cause(let cause):
            switch cause {
            case .user:
                return .cause(.late(browser.sidePaneUI.ticket(), door: defaultDoor))
            case .late(let ticket, let door):
                return .cause(.late(ticket, door: door))
            }
        case .drop(let door):
            return .drop(door)
        }
    }
}

extension BrowserViewController {
    var messagesModel: (any MessagesUIModel)? { MessagesEntry.model }

    var hasMessages: Bool { messagesModel != nil }

    // MARK: Opening Messages

    /// For deferred work outside `ShellUI`, such as notification opens waiting for a conversation to arrive.
    public func sidePaneTicket() -> IntentGate.Ticket {
        sidePaneUI.ticket()
    }

    /// Signposts that deferred work outside `ShellUI` dropped its pane effect.
    public func dropStalePaneIntent(door: StaticString) {
        #if DEBUG
        messagesUI.debugDroppedPaneDoors.append("\(door)")
        #endif
        Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(door, privacy: .public)")
    }

    /// A deferred Passport sign-in or sign-up delivery: captures the originating browser and its side-pane ticket when the action starts,
    /// and at delivery uses them on `frontBrowser()`, or drops the pane step when another window is in front.
    public static func preparePassportSignDelivery(
        frontBrowser: @escaping @MainActor () -> BrowserViewController?,
        beforeOpen: (@MainActor () -> Void)? = nil
    ) -> (@MainActor () -> Void) {
        let origin = frontBrowser()
        let ticket = origin?.sidePaneTicket()
        return { [weak origin] in
            beforeOpen?()
            guard let browser = frontBrowser() else { return }
            guard browser === origin, let ticket else {
                browser.openMessagesDroppingPane(door: "passport.otherWindow")
                return
            }
            _ = browser.openMessages(cause: .late(ticket, door: "passport"))
        }
    }

    /// The Messages chip: the Passport screen until the account has a username, else Messages, beside the page where the side pane can show
    /// and full screen elsewhere. An account still making its keys opens Messages.
    @discardableResult
    func showMessages(opening conversation: UUID? = nil, revealing message: UUID? = nil, cause: PaneCause) -> Bool {
        showMessages(opening: conversation, revealing: message, pane: .cause(cause))
    }

    /// `showMessages(opening:)` with only the pane/surface step gated by `pane`.
    @discardableResult
    private func showMessages(
        opening conversation: UUID? = nil, revealing message: UUID? = nil, resetToList: Bool = false, pane: MessagesPaneAction
    ) -> Bool {
        guard let model = messagesModel else {
            switch pane {
            case .cause(let cause): _ = sidePaneUI.allows(cause)
            case .drop(let door): dropStalePaneIntent(door: door)
            }
            return false
        }
        // Just unfolded, Messages may still be the full window's until it follows the layout, which carries what the surface
        // shows into the pane: that is what is asked for now. Before the viewer goes: its zoom's end makes Messages follow at
        // once.
        if conversation != nil || resetToList, messagesShowsInPane, messagesSurfaceHoldsMessages {
            Self.messagesLand(messagesUI.surface, on: conversation)
        }
        // Another conversation was asked for: the viewer over this one goes.
        if conversation != nil || resetToList { dismissPostViewer() }
        if let service = MessagesEntry.service, service.account.account?.handle == nil, let showPassport = MessagesEntry.showPassport {
            if case .drop(let door) = pane { dropStalePaneIntent(door: door) }
            showPassport(self)
            return false
        }
        (model as? MessagesServiceModel).map(noteMessagesActive)
        if currentRules().messagesInSidePane {
            // While the pane is still out of sight: the chat it held is not read on the way.
            if conversation != nil || resetToList, sidePaneUI.controller?.messages?.isShown != true { Self.messagesLand(sidePaneUI.controller?.messages, on: conversation) }
            let opened: Bool
            switch pane {
            case .drop(let door):
                dropStalePaneIntent(door: door)
                opened = false
            case .cause(let cause):
                opened = openSidePane(.messages, cause: cause)
            }
            if let conversation {
                let messages = opened
                    ? sidePaneUI.controller?.messages
                    : (duo.layout?.sidePaneAvailable == true ? makeSidePaneIfNeeded().prepareMessages() : nil)
                messages?.open(conversation, revealing: message, animated: false)
            } else if resetToList {
                sidePaneUI.controller?.messages?.showList(animated: false)
            }
            return opened
        }
        return showMessagesSurface(opening: conversation, revealing: message, animated: true, resetToList: resetToList, pane: pane)
    }

    /// Opens a conversation by the engine's id. When `cause` is `.late` and stale, only the pane step is skipped: the conversation is still
    /// selected.
    @discardableResult
    public func openMessages(conversationID: String, messageID: String? = nil, cause: PaneCause) -> Bool {
        openMessages(conversationID: conversationID, messageID: messageID, pane: .cause(cause))
    }

    /// `openMessages(conversationID:)` without the side-pane change (a deferred open that lands on another window or has no bound ticket).
    public func openMessagesDroppingPane(conversationID: String, messageID: String? = nil, door: StaticString) {
        _ = openMessages(conversationID: conversationID, messageID: messageID, pane: .drop(door))
    }

    @discardableResult
    private func openMessages(conversationID: String, messageID: String? = nil, pane: MessagesPaneAction) -> Bool {
        guard let id = UUID(uuidString: conversationID) else {
            return showMessages(pane: pane)
        }
        let message = messageID.flatMap(UUID.init(uuidString:))
        // A sheet still up (Settings, Site Comments) closes too: Messages doesn't show while one is.
        if let sheet = presentedViewController {
            let deferred = pane.deferred(on: self, defaultDoor: "openMessages")
            guard sheet.isBeingDismissed else {
                closeSheet { [weak self] in _ = self?.showMessages(opening: id, revealing: message, pane: deferred) }
                return true
            }
            // Already going (a swipe down): once it has gone, or is back, ask again.
            if let transition = sheet.transitionCoordinator {
                transition.animate(alongsideTransition: nil) { [weak self] _ in
                    _ = self?.openMessages(conversationID: conversationID, messageID: messageID, pane: deferred)
                }
                return true
            }
        }
        return showMessages(opening: id, revealing: message, pane: pane)
    }

    /// What the chip opens (a sign-in just finished).
    @discardableResult
    public func openMessages(cause: PaneCause) -> Bool {
        showMessages(pane: .cause(cause))
    }

    /// `showMessages()` without the side-pane change (the originating window closed before a sign-in finished).
    public func openMessagesDroppingPane(door: StaticString) {
        _ = showMessages(pane: .drop(door))
    }

    public var canOpenMessages: Bool { tabsUI.isLaunchDone && view.window != nil && messagesUI.zoom == nil }

    /// A notification's tap: whatever sheet is up closes first, then the conversation opens (scrolled to `messageID` when given), or the
    /// list when `conversationID` is nil. Only the pane change is gated on `cause`.
    public func openMessagesFromNotification(conversationID: String?, messageID: String? = nil, cause: PaneCause) {
        let deferred = MessagesPaneAction.cause(cause).deferred(on: self, defaultDoor: "notification")
        openMessagesFromNotification(conversationID: conversationID, messageID: messageID, pane: deferred)
    }

    /// Without the side-pane change (the notification's window closed, changed or never bound).
    public func openMessagesFromNotificationDroppingPane(conversationID: String?, messageID: String? = nil, door: StaticString) {
        openMessagesFromNotification(conversationID: conversationID, messageID: messageID, pane: .drop(door))
    }

    private func openMessagesFromNotification(conversationID: String?, messageID: String?, pane: MessagesPaneAction) {
        afterSheetsClose { [weak self] in
            guard let self else { return }
            if let conversationID {
                _ = self.openMessages(conversationID: conversationID, messageID: messageID, pane: pane)
            } else {
                _ = self.showMessages(resetToList: true, pane: pane)
            }
        }
    }

    /// A friend request's tap: Messages on its list, then Add Friends over it (docs/decisions.md, "Friend-request notifications"). Only the
    /// pane change is gated on `cause`.
    public func showMessagesRequests(cause: PaneCause) {
        let deferred = MessagesPaneAction.cause(cause).deferred(on: self, defaultDoor: "notification.requests")
        showMessagesRequests(pane: deferred)
    }

    /// Without the side-pane change (the receiving window changed or had no bound ticket).
    public func showMessagesRequestsDroppingPane(door: StaticString) {
        showMessagesRequests(pane: .drop(door))
    }

    private func showMessagesRequests(pane: MessagesPaneAction) {
        afterSheetsClose { [weak self] in
            guard let self else { return }
            _ = self.showMessages(pane: pane)
            MessagesEntry.showRequests?(self)
        }
    }

    /// Ends address editing too.
    func afterSheetsClose(_ open: @escaping () -> Void) {
        let root = navigationController ?? self
        if isEditingAddress { endAddressEditing() }
        guard root.presentedViewController != nil else { return open() }
        root.dismiss(animated: true, completion: open)
    }

    /// A connection still gone a few seconds after Messages opens is said in the list; the moment it takes to connect is not.
    private func noteMessagesActive(_ model: MessagesServiceModel) {
        guard !model.isActive else { return }
        Task { [weak model] in
            try? await Task.sleep(for: .seconds(4))
            model?.isActive = true
        }
    }

    func makeMessagesController(style: MessagesViewController.Style) -> MessagesViewController? {
        guard let model = messagesModel else { return nil }
        let controller = MessagesViewController(model: model, style: style)
        controller.onDone = { [weak self] in self?.hideMessagesSurface(animated: true, cause: .user) }
        controller.helpPlaces = self
        // Only while Messages is open: a second quick tap lands on it as it leaves for the first one's tab.
        controller.onOpenPost = { [weak self, weak controller] post in
            guard let self, let controller, self.isMessagesOpen else { return }
            self.messagesOpenPost(post, from: controller, cause: .user)
        }
        controller.onCoveredAgain = { [weak self] conversation, messages in
            // A hidden message's post goes with its visit (docs/state-rules.md, "Messages: hidden messages"): no zoom back to
            // a card that is covered now.
            guard let self, let post = self.messagesUI.viewer.post, post.conversation == conversation, messages.contains(post.message) else { return }
            self.dismissPostViewer()
        }
        controller.onOpenLink = { [weak self] url in
            guard let self, self.isMessagesOpen else { return }
            self.messagesOpenLink(url, cause: .user)
        }
        controller.packages = sheets.packages()
        controller.onShowPackage = { [weak self] key in self?.showPackage(key: key, from: "messages") }
        controller.takeLateOpener = { [weak self, weak controller] in
            guard let self else { return MessagesLateOpener(openLink: { _ in }, openPost: { _ in }) }
            let ticket = self.sidePaneUI.ticket()
            return MessagesLateOpener(
                openLink: { [weak self] url in
                    self?.messagesOpenLink(url, cause: .late(ticket, door: "messages.galleryLink"))
                },
                openPost: { [weak self, weak controller] post in
                    guard let controller else { return }
                    self?.messagesOpenPost(post, from: controller, cause: .late(ticket, door: "messages.galleryPost"))
                }
            )
        }
        controller.onSendDelivered = {
            guard !MessagesEntry.hasToldFirstSend else { return }
            MessagesEntry.hasToldFirstSend = true
            MessagesEntry.afterFirstSend?()
        }
        controller.onAddFriend = { [weak controller] in
            guard let controller else { return }
            MessagesEntry.addFriend?(controller)
        }
        controller.onFind = { [weak controller] handle in
            guard let controller else { return }
            MessagesEntry.find?(controller, handle)
        }
        if MessagesEntry.showPassport != nil {
            controller.onShowPassport = { [weak controller] in
                guard let controller else { return }
                MessagesEntry.showPassport?(controller)
            }
        }
        if MessagesEntry.startFresh != nil {
            controller.onStartFresh = { [weak controller] in
                guard let controller else { return }
                MessagesEntry.startFresh?(controller)
            }
        }
        if MessagesEntry.useAnotherDevice != nil {
            controller.onUseAnotherDevice = { [weak controller] in
                guard let controller else { return }
                MessagesEntry.useAnotherDevice?(controller)
            }
        }
        if MessagesEntry.scanJoinCode != nil {
            controller.onScanJoinCode = { [weak controller] in
                guard let controller else { return }
                MessagesEntry.scanJoinCode?(controller)
            }
        }
        #if DEBUG
        // `-PlainPassport setup-list` beside the made-up data: the list's Start Fresh opens the scripted Passport with its
        // confirmation (the UI test).
        if MessagesEntry.designScenario != nil, PassportHost.debugScenario == PassportHost.listDebugScenario, controller.onStartFresh == nil {
            controller.onStartFresh = { PassportHost.shared.present()?.askStartFresh() }
            controller.onUseAnotherDevice = { PassportHost.shared.present()?.showJoinCode() }
        }
        // The made-up data's captures show the header as a signed-in person sees it.
        if MessagesEntry.designScenario != nil, controller.onShowPassport == nil { controller.onShowPassport = {} }
        #endif
        if let adapter = model as? MessagesServiceModel {
            let safety = MessagesSafety(engine: adapter.service)
            safety.onBanned = { [weak controller] _ in
                guard let controller else { return }
                MessagesEntry.showPassport?(controller)
            }
            // Presenting from a controller that already presents does nothing, so whatever is on top presents.
            let presenter: () -> UIViewController? = { [weak controller] in
                guard var top: UIViewController = controller else { return nil }
                while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
                return top
            }
            controller.messageMenuItems = { [weak adapter] conversation, message in
                // Only where the sheet has something to send (`offersReport`).
                guard let item = adapter?.reportItem(message, in: conversation), safety.offersReport(on: item) else { return [] }
                return [safety.reportAction(for: .message(item), presenter: presenter)]
            }
            controller.conversationMenuItems = { [weak adapter] conversation in
                var items: [UIMenuElement] = [
                    safety.reportAction(for: .conversation(id: MessagesServiceModel.string(conversation)), presenter: presenter),
                ]
                if let peer = adapter?.enginePeer(of: conversation) {
                    items.append(safety.blockAction(for: peer, presenter: presenter))
                }
                return items
            }
            // The DM's own items, for a group member's row and someone else's reaction. A member's report reads the group; a
            // reaction's sends the reaction itself.
            controller.memberMenuItems = { [weak adapter] conversation, member in
                guard let adapter, !member.isMe else { return [] }
                let person = adapter.enginePerson(member.person, in: conversation)
                return [safety.reportAction(for: .person(person), presenter: presenter), safety.blockAction(for: person, presenter: presenter)]
            }
            controller.reactionMenuItems = { [weak adapter] conversation, message, author, reactor, emoji in
                guard let adapter else { return [] }
                let person = adapter.enginePerson(reactor, in: conversation)
                let target = ReportTarget.reaction(
                    conversationID: MessagesServiceModel.string(conversation), messageID: MessagesServiceModel.string(message),
                    authorID: MessagesServiceModel.string(author), reactor: person, emoji: emoji
                )
                return [safety.reportAction(for: target, presenter: presenter), safety.blockAction(for: person, presenter: presenter)]
            }
        }
        controller.onShowRequests = { [weak controller] in
            guard let controller else { return }
            MessagesEntry.showRequests?(controller)
        }
        // The Passport's scanner: its found card accepts a match.
        controller.onCheckCode = { _ in PassportHost.shared.presentScanner() }
        // A mention of someone else: their person card, from this phone's own lists, no request. Nil until the Passport is
        // installed: the group's Info instead.
        controller.makePersonCard = { account, handle in PassportHost.shared.commenterCard(accountID: account, handle: handle) }
        return controller
    }

    // MARK: One state, drawn

    /// Messages is open in this window: the one fact the bar's Messages button, the side pane and the full-screen surface are drawn from;
    /// nothing else stores it (docs/decisions.md, "A control never stores the state it shows").
    var isMessagesOpen: Bool { sidePaneUI.isRequested && sidePaneUI.section == .messages && hasMessages }

    /// Beside the page where the side pane can show, over the whole window elsewhere: the layout's to say, not the state's.
    var messagesShowsInPane: Bool { duo.layout?.sidePaneAvailable == true }

    /// The full-window surface is up, or still drawn (a zoom left it there, or the window widened and Messages has not followed yet).
    var messagesSurfaceHoldsMessages: Bool {
        guard let surface = messagesUI.surface else { return false }
        return messagesUI.surfaceTarget || !surface.view.isHidden
    }

    /// Which Messages is on show, the pane's or the full window's: the one place that says it, from what the window shows now. Asked after
    /// each change of the side request, the layout, the switcher and the surface. While the surface still holds Messages after an unfold the
    /// pane is not on show, so its old chat is not read on its way out. A post over the full window's Messages covers its chat; covered is
    /// set first, so a fold with a post open reads nothing on the way.
    func updateWhichMessagesShows() {
        let covered = isShowingPostViewer && messagesUI.viewer.coversMessages
        if covered { messagesUI.surface?.isCovered = true }
        messagesUI.surface?.isShown = messagesUI.surfaceTarget && isMessagesSurfaceOpen && !isShowingGallery
        sidePaneUI.controller?.messages?.isShown = isMessagesInPane && !messagesSurfaceHoldsMessages && !isShowingGallery
        // Uncovered a turn later: a post often goes because Messages leaves, or another chat was asked for, in this same turn, and
        // the chat left behind is not read on the way.
        guard !covered, messagesUI.surface?.isCovered == true else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !(isShowingPostViewer && messagesUI.viewer.coversMessages) else { return }
            messagesUI.surface?.isCovered = false
        }
    }

    var isMessagesSurfaceOpen: Bool { isMessagesOpen && duo.layout != nil && !messagesShowsInPane }

    /// Messages has the window's keys, as a sheet does: its full-window surface is open, or Back's zoom is taking the screen to a chat.
    var messagesOwnsTheKeys: Bool { isMessagesSurfaceOpen || messagesUI.isZoomingBack }

    /// The one way Messages opens or closes. It only changes the state (`SidePaneUIState.set`); the surface, the pane and the bar follow in
    /// the same turn (`sideRequestDidChange`).
    @discardableResult
    func setMessagesOpen(_ open: Bool, motion: MessagesSurfaceMotion = .animated, cause: PaneCause) -> Bool {
        guard sidePaneUI.allows(cause) else { return false }
        if messagesShowsInPane, motion != .placed {
            if open {
                return openSidePane(.messages, cause: cause)
            } else if isMessagesOpen {
                return closeSidePane(animated: motion == .animated, cause: cause)
            }
            return true
        }
        let state = messagesUI
        state.surfaceMotion = motion
        defer { state.surfaceMotion = .animated }
        guard open != isMessagesOpen else {
            // Already so. Without motion, the surface is still put where the state says.
            if motion != .animated { renderMessagesSurface() }
            return true
        }
        // Closed, the section stays Messages: the pane opens on what it showed last.
        let applied = sidePaneUI.set(requested: open, section: open ? .messages : nil, cause: cause)
        if applied { saveSidePaneState() }
        return applied
    }

    /// The window's side request changed (`SidePaneUIState.onChange`): the surface follows first, then the bar.
    func sideRequestDidChange() {
        // Before the first layout nothing is on screen to draw.
        guard isViewLoaded, duo.layout != nil else { return }
        renderMessagesSurface()
        updateWhichMessagesShows()
        darkPagesFollowCover()
        if messagesShowsInPane {
            // A post beside Messages goes with it.
            if !isMessagesOpen, isShowingPostViewer { postViewerLeavesWithMessages() }
            // Only the button's face, so nothing else lays out under the pane's spring (its end redraws the bar, `setSidePane`).
            rules = currentRules()
            applyMessagesEntry()
        } else {
            updateButtons()
        }
    }

    /// Draws the full-screen surface from the state: on screen while Messages is open where the pane cannot show, gone otherwise. A child of
    /// the browser, not a modal sheet: a post's tab grows out of its card inside the same view.
    ///
    /// It moves on one value (`surfaceDriver`), so it can turn around mid-way. Its end only reads what was last drawn; it never writes the
    /// state.
    func renderMessagesSurface() {
        let state = messagesUI
        let motion = state.surfaceMotion
        let wanted = isMessagesSurfaceOpen
        let changed = wanted != state.surfaceTarget
        guard changed || motion != .animated else { return }
        if wanted, state.surface == nil {
            guard makeMessagesSurfaceIfNeeded() != nil else { return }
        }
        state.surfaceTarget = wanted
        #if DEBUG
        state.debugFades?.rendered()
        #endif
        guard let surface = state.surface else { return }
        let signposter = Signposts.signposter
        if changed {
            updateWhichMessagesShows()
            surface.view.accessibilityViewIsModal = wanted
            // Leaving, it lets touches through to the page at once.
            surface.view.isUserInteractionEnabled = wanted
            if let interval = state.surfaceInterval {
                signposter.endInterval(Signposts.messagesOpen, interval)
                state.surfaceInterval = nil
            }
            if wanted {
                state.surfaceInterval = signposter.beginInterval(Signposts.messagesOpen)
                messagesTakesTheKeys()
            } else {
                signposter.emitEvent(Signposts.messagesClose)
                surface.view.endEditing(true)
                claimKeyFocusIfFree()
            }
        }
        state.surfaceGeneration += 1
        let generation = state.surfaceGeneration
        let target: CGFloat = wanted ? 1 : 0
        // Only while it arrives on its spring (`messagesSurfaceCameToRest` takes it off).
        let shield = state.surfaceShield
        if wanted, motion == .animated, view.window != nil {
            shield.frame = surface.view.bounds
            shield.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shield.isAccessibilityElement = false
            shield.arrive(over: surface.view)
            surface.view.addSubview(shield)
        } else {
            shield.removeFromSuperview()
        }
        if motion == .placed {
            Self.offsetMessagesSurface(surface.view, by: 0)
            setMessagesHoldsClock(wanted)
            state.surfaceDriver.jump(to: target)
            if let interval = state.surfaceInterval {
                signposter.endInterval(Signposts.messagesOpen, interval)
                state.surfaceInterval = nil
            }
            return
        }
        if wanted { view.bringSubviewToFront(surface.view) }
        layoutMessagesSurface()
        // The bar steps out and comes back with it, on the same value.
        if !isShowingGallery { chromeFollowsGalleryRun() }
        let place: (CGFloat) -> Void = { [weak self, weak surface] progress in
            guard let self, let surface else { return }
            // Read each frame: a rotation mid-way keeps it on the edge.
            let away = (1 - min(max(progress, 0), 1)) * view.bounds.height
            Self.offsetMessagesSurface(surface.view, by: away)
            // The clock turns as the surface's edge passes its middle, both ways.
            setMessagesHoldsClock(away < max(1, view.safeAreaInsets.top / 2))
            // Within 1 pt of its place it looks still: the shield goes now, not at the spring's rest about 0.2 s later, so a tap on
            // what shows is taken.
            if self.messagesUI.surfaceTarget { self.messagesUI.surfaceShield.drawn(away: away) }
            // Under the switcher the bar is the switcher's to place.
            if !isShowingGallery { setChromeGalleryProgress(progress) }
        }
        let rest = { [weak self] in
            guard let self else { return }
            messagesSurfaceCameToRest(generation)
        }
        let driver = state.surfaceDriver
        guard motion == .animated, view.window != nil else {
            driver.jump(to: target)
            surface.view.layer.removeAnimation(forKey: "opacity")
            surface.view.alpha = 1
            place(target)
            if wanted { surface.view.isHidden = false }
            return rest()
        }
        if Motion.prefersCrossfade {
            // Reduce Motion: it fades in place, from the opacity it has.
            let fromHidden = surface.view.isHidden
            if fromHidden { surface.view.alpha = 0 }
            driver.jump(to: target)
            Self.offsetMessagesSurface(surface.view, by: 0)
            // The bar's place is set now, so inside the fade only its opacity changes.
            let chromeFollows = !isShowingGallery
            if chromeFollows { chromeGlass.transform = CGAffineTransform(translationX: 0, y: min(max(target, 0), 1) * Spacing.xl) }
            surface.view.isHidden = false
            // Its own animation, filled backwards: until Core Animation commits it, the surface would otherwise read at its end
            // opacity for a frame.
            let layer = surface.view.layer
            // From nothing when it was hidden; from what is drawn when a fade is cut short. A tap in the same turn as the one that
            // showed it finds it shown in the model but not yet drawn: that is nothing too.
            let from: Float = fromHidden ? 0 : layer.presentation().map { $0.isHidden ? 0 : $0.opacity } ?? 0
            CATransaction.begin()
            // Over, or cut short by a newer move.
            CATransaction.setCompletionBlock { rest() }
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = from
            fade.toValue = Float(target)
            fade.duration = Motion.crossfadeDuration
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fade.fillMode = .backwards
            surface.view.alpha = target
            layer.add(fade, forKey: "opacity")
            #if DEBUG
            state.debugFades?.requested(
                .init(start: nil, from: CGFloat(from), to: target, duration: fade.duration, timing: DebugFadeCheck.points(fade.timingFunction)),
                at: layer.convertTime(CACurrentMediaTime(), from: nil), wanted: wanted,
                seen: surface.view.window?.windowScene?.activationState != .background
            )
            #endif
            UIView.animate(
                withDuration: Motion.crossfadeDuration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                if chromeFollows { self.setChromeGalleryProgress(target) }
            }
            // The clock turns once, halfway.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Motion.crossfadeDuration / 2))
                guard let self, messagesUI.surfaceGeneration == generation else { return }
                UIView.animate(withDuration: Motion.crossfadeDuration / 2) { self.setMessagesHoldsClock(wanted) }
            }
            CATransaction.commit()
            return
        }
        // A fade cut short (Reduce Motion turned off mid-way): the slide shows it whole.
        surface.view.layer.removeAnimation(forKey: "opacity")
        surface.view.alpha = 1
        place(driver.value)
        surface.view.isHidden = false
        // Its clock starts at the first frame it is drawn, so making Messages and laying it out in this turn never eats the start of
        // the rise; a slow frame later moves it on by two frames at most.
        driver.animate(
            to: target, spring: wanted ? Motion.surfaceArriveSpring : Motion.surfaceLeaveSpring, fromFirstFrame: true,
            in: view, onFrame: place, completion: rest
        )
    }

    private func setMessagesHoldsClock(_ holds: Bool) {
        guard messagesUI.holdsClock != holds else { return }
        messagesUI.holdsClock = holds
        setNeedsStatusBarAppearanceUpdate()
    }

    /// By bounds and center, on every layout pass and while it moves, so a window that turns mid-way still ends with Messages over all of
    /// it.
    func layoutMessagesSurface() {
        guard let surface = messagesUI.surface?.view, messagesUI.zoom == nil else { return }
        let size = view.bounds.size
        let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        if surface.bounds.size != size { surface.bounds.size = size }
        if surface.center != center { surface.center = center }
    }

    /// The window's scene left the screen mid-way: the surface is put where the state says.
    func settleMessagesSurface() {
        #if DEBUG
        messagesUI.settlesForTest += 1
        #endif
        let state = messagesUI
        guard let surface = state.surface, state.zoom == nil else { return }
        let moving = state.surfaceDriver.isRunning || surface.view.layer.animation(forKey: "opacity") != nil
        guard moving || state.surfaceTarget != isMessagesSurfaceOpen else { return }
        state.surfaceMotion = .instant
        defer { state.surfaceMotion = .animated }
        renderMessagesSurface()
    }

    /// Shows the surface `away` points down from its place, on screen only: the view itself stays where it rests (no transform), so its safe
    /// area, keyboard and touches are the resting surface's from the first frame. Moved by its transform it would be laid out off screen with
    /// no safe area and keep that at rest. One constant animation per frame holds the offset; none at rest.
    private static func offsetMessagesSurface(_ surface: UIView, by away: CGFloat) {
        let key = "plain.messagesSurface.offset"
        guard away != 0 else { return surface.layer.removeAnimation(forKey: key) }
        let hold = CABasicAnimation(keyPath: "transform.translation.y")
        hold.fromValue = away
        hold.toValue = away
        hold.duration = 3600
        hold.isRemovedOnCompletion = false
        // Until Core Animation commits it, without a backward fill, the surface reads (and hit-tests, in the shield's `doneHit`) at its
        // resting place for a moment.
        hold.fillMode = .both
        surface.layer.add(hold, forKey: key)
    }

    /// Only the newest move's end acts, and on what was last drawn.
    private func messagesSurfaceCameToRest(_ generation: Int) {
        let state = messagesUI
        guard generation == state.surfaceGeneration, let surface = state.surface else { return }
        if let interval = state.surfaceInterval {
            Signposts.signposter.endInterval(Signposts.messagesOpen, interval)
            state.surfaceInterval = nil
        }
        // A press on Done still down ends on Done; the shield goes when it lifts.
        state.surfaceShield.leave()
        Self.offsetMessagesSurface(surface.view, by: 0)
        surface.view.alpha = 1
        surface.view.isHidden = !state.surfaceTarget
        setMessagesHoldsClock(state.surfaceTarget)
        layoutMessagesSurface()
        UIAccessibility.post(notification: .screenChanged, argument: state.surfaceTarget ? surface.view : nil)
        runAfterSurfaceRest()
        darkPagesFollowCover()
    }

    func runAfterSurfaceRest() {
        let waiting = messagesUI.afterSurfaceRest
        messagesUI.afterSurfaceRest = []
        for run in waiting { run() }
    }

    /// Without showing it or changing side-pane state.
    private func makeMessagesSurfaceIfNeeded() -> MessagesViewController? {
        if let existing = messagesUI.surface { return existing }
        guard let made = makeMessagesController(style: .fullScreen) else { return nil }
        made.isShown = false
        addChild(made)
        made.view.frame = view.bounds
        made.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        made.view.isHidden = true
        view.addSubview(made.view)
        made.didMove(toParent: self)
        messagesUI.surface = made
        return made
    }

    /// Asks for Messages over the whole window. Refused, with nothing changed, while a card's zoom runs, under the switcher and under a sheet
    /// that is not the page sheet.
    @discardableResult
    private func showMessagesSurface(opening conversation: UUID?, revealing message: UUID? = nil, animated: Bool, cause: PaneCause) -> Bool {
        showMessagesSurface(opening: conversation, revealing: message, animated: animated, pane: .cause(cause))
    }

    /// `pane` gates only the surface-showing step: the hidden surface is still made and `conversation` still opened in it.
    @discardableResult
    private func showMessagesSurface(
        opening conversation: UUID?, revealing message: UUID? = nil, animated: Bool, resetToList: Bool = false, pane: MessagesPaneAction
    ) -> Bool {
        let state = messagesUI
        guard hasMessages, state.zoom == nil, !isShowingGallery else {
            switch pane {
            case .cause(let cause): _ = sidePaneUI.allows(cause)
            case .drop(let door): dropStalePaneIntent(door: door)
            }
            return false
        }
        if presentedViewController != nil, !(presentedViewController is PageSheetController) {
            switch pane {
            case .cause(let cause): _ = sidePaneUI.allows(cause)
            case .drop(let door): dropStalePaneIntent(door: door)
            }
            return false
        }
        if isEditingAddress { endAddressEditing() }
        guard let surface = makeMessagesSurfaceIfNeeded() else {
            switch pane {
            case .cause(let cause): _ = sidePaneUI.allows(cause)
            case .drop(let door): dropStalePaneIntent(door: door)
            }
            return false
        }
        if let conversation {
            surface.open(conversation, revealing: message, animated: false)
        } else if resetToList {
            surface.showList(animated: false)
        }
        switch pane {
        case .drop(let door):
            dropStalePaneIntent(door: door)
            return false
        case .cause(let cause):
            return setMessagesOpen(true, motion: animated ? .animated : .instant, cause: cause)
        }
    }

    /// Asks for the page back from the full-screen Messages. Beside the page Messages stays: the pane has its own close.
    /// - Parameter completion: runs once Messages has come to rest (at once when it was not on screen or could not leave).
    @discardableResult
    func hideMessagesSurface(animated: Bool, cause: PaneCause, completion: (() -> Void)? = nil) -> Bool {
        guard sidePaneUI.allows(cause) else {
            completion?()
            return false
        }
        dismissPostViewer()
        guard isMessagesSurfaceOpen, messagesUI.zoom == nil else {
            completion?()
            return true
        }
        if let completion { messagesUI.afterSurfaceRest.append(completion) }
        let applied = setMessagesOpen(false, motion: animated ? .animated : .instant, cause: cause)
        if !applied { runAfterSurfaceRest() }
        return applied
    }

    /// The window's width changed sides, or a card's zoom ended after that: where Messages shows follows the layout.
    ///
    /// Takes no `PaneCause` because it only reconciles presentation to the current request and enforces layout-only constraints: deferred work
    /// cannot use it to alter a user's pane choice. Safe to call at any time: it acts only while what is on screen is not what the state and
    /// the layout say.
    func messagesFollowLayout() {
        let state = messagesUI
        // A card's zoom has the surface: its end calls this again.
        guard hasMessages, state.zoom == nil, duo.layout != nil else { return }
        if !messagesShowsInPane, isMessagesOpen, !state.surfaceTarget {
            // What cannot have Messages over it keeps the screen, and Messages is closed, as a tap there would be refused.
            let sheetUp = presentedViewController != nil && !(presentedViewController is PageSheetController)
            if isShowingGallery || sheetUp {
                // The layout pass before this one may already have moved a post over Messages for the narrow window, where it would
                // stay with Messages closed.
                dismissPostViewer()
                // The switcher no longer has the chat to go back to: Done shows the page.
                tabsUI.gallery?.leavesToWhatItCovered = false
                sidePaneUI.reconcileForLayout(requested: false)
                return saveSidePaneState()
            }
        }
        state.surfaceMotion = .instant
        defer { state.surfaceMotion = .animated }
        // Only when something on screen had to follow is the bar drawn again.
        var acted = false
        if messagesShowsInPane {
            var carried: UUID?
            var surfaceLeft = false
            // A post at rest over the chat goes with Messages into the page area beside the pane, which must be in sight: the pane comes
            // back at its rest width. Set before the pane is laid out, so nothing waits on the resize.
            if isMessagesOpen, postViewerCanMoveBesidePane { sidePaneUI.reconcileForLayout(takesOver: false) }
            // Drawn for the narrow window, or left there by a zoom.
            if let surface = state.surface, state.surfaceTarget || !surface.view.isHidden {
                let conversation = surface.openConversation
                surfaceLeft = true
                renderMessagesSurface()
                carried = conversation
                acted = true
            }
            // While the pane's Messages is still out of sight, so the chat it held before the fold never counts as on screen, nor is
            // marked read, on its way out.
            if isMessagesOpen, surfaceLeft { Self.messagesLand(sidePaneUI.controller?.messages, on: carried) }
            // No pane on screen yet (never made in this window, or hidden).
            if isMessagesOpen, sidePaneUI.controller?.view.isHidden != false {
                makeSidePaneIfNeeded().show(.messages)
                reconcileSidePanePresentation(open: true, animated: false)
                acted = true
            } else if isMessagesOpen, surfaceLeft {
                // The layout already showed the pane again but left its Messages out of sight while the surface held it: it shows
                // now, after the surface kept its draft and the chat landed.
                sidePaneUI.controller?.show(.messages)
            }
            if isMessagesOpen, let carried { sidePaneUI.controller?.messages?.open(carried, animated: false) }
            // A zoom's end wrote the state without moving the pane: the pane's column follows the state.
            if !sidePaneUI.isAnimating, (duo.layout?.sidePaneColumn != nil) != sidePaneUI.isRequested {
                acted = true
                if sidePaneUI.controller != nil {
                    reconcileSidePanePresentation(open: sidePaneUI.isRequested, animated: false)
                } else {
                    updateDuoLayout()
                    updatePageInsets()
                }
            }
            // In a split the pane covers the second page: the first one has the focus. The layout moved the focus, so a post carried
            // below stays.
            if acted, isMessagesInPane, isSplit, session.tabs.focusedPane != 0 { focusPane(0, keepingPostViewer: true) }
            // A post open over the chat goes with Messages beside the pane. One that cannot (no pane, or not at rest) goes.
            if surfaceLeft, !carryPostViewerBesidePane() { dismissPostViewer() }
            if acted { saveSidePaneState() }
        } else if isMessagesOpen, !state.surfaceTarget {
            if isEditingAddress { endAddressEditing() }
            let conversation = sidePaneUI.controller?.messages?.openConversation
            // While the surface is still out of sight; then it comes up.
            Self.messagesLand(state.surface, on: conversation)
            renderMessagesSurface()
            if let conversation { state.surface?.open(conversation, animated: false) }
            // A post open beside the pane is over Messages now: it stays on top of the surface that just came up.
            if isShowingPostViewer, let viewerView = state.viewer.view, !viewerView.isHidden {
                layoutPostViewer()
                view.bringSubviewToFront(viewerView)
            }
            acted = true
        }
        updateWhichMessagesShows()
        if acted { updateButtons() }
    }

    /// A comment's card or link opens its thread at that comment, over the site in a new tab. False for any other address.
    private func messagesOpenSiteComment(_ url: URL, cause: PaneCause) -> Bool {
        guard let target = SiteCommentLink.target(of: url), siteCommentsHooks.messages != nil else { return false }
        // Over the page Messages leaves; beside it a Full Width pane gives the page its room.
        givePageItsRoom(for: .outside, animated: false, cause: cause)
        openSiteComments(host: target.host, comment: target.comment)
        return true
    }

    /// Called while `messages` is out of sight: only what it shows then is marked on screen.
    private static func messagesLand(_ messages: MessagesViewController?, on conversation: UUID?) {
        guard let messages else { return }
        if let conversation { messages.open(conversation, animated: false) } else { messages.showList(animated: false) }
    }

    /// The one way an ordinary link leaves Messages: the app that claims it first, else one new tab that loads it, on screen; Messages makes
    /// way (`givePageItsRoom`).
    /// - Parameter isWanted: asked once iOS has answered: a card unsent or hidden meanwhile opens nothing.
    func messagesOpenLink(_ url: URL, cause: PaneCause, isWanted: @escaping () -> Bool = { true }) {
        if messagesOpenSiteComment(url, cause: cause) { return }
        // A second tap while iOS is asked is the same tap.
        guard !messagesUI.isOfferingCardToApp else { return }
        messagesUI.isOfferingCardToApp = true
        let late: PaneCause = cause.isUser ? .late(sidePaneUI.ticket(), door: "messages.link") : cause
        Task {
            await openLink(url, from: .chat, cause: late, isWanted: isWanted)
            messagesUI.isOfferingCardToApp = false
        }
    }

    // MARK: Launch

    /// Connects the window to Messages, once: after launch has settled, or when the app's service arrives, whichever comes last. Reads the
    /// post tabs' ways back, and opens what a capture run asked for.
    public func startMessagesIfNeeded() {
        // A pane built before the service offers Messages now.
        if hasMessages {
            sidePaneUI.controller?.messagesDidArrive()
            // A side request already open on it counts as Messages open from now.
            if sidePaneUI.isRequested, sidePaneUI.section == .messages, duo.layout != nil {
                messagesFollowLayout()
                rules = currentRules()
                applyMessagesEntry()
            }
        }
        guard hasMessages, tabsUI.isLaunchDone, !messagesUI.didStart else { return }
        messagesUI.didStart = true
        #if DEBUG
        updateDebugCardOffers()
        if messagesUI.debugArrivalsView == nil { updateDebugArrivals(state: "idle", loads: 0) }
        #endif
        loadMessagesOpeners()
        connectPassport()
        MessagesUnreadWatch.add(self)
        #if DEBUG
        startInAppNoticeTestsIfAsked()
        startOnScreenProbeIfAsked()
        #endif
        guard let request = MessagesEntry.openRequest, let model = messagesModel else { return }
        let parts = request.split(separator: ":")
        let index = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
        let conversations = model.conversations
        let conversation = conversations.indices.contains(index) ? conversations[index].id : nil
        let wide = currentRules().messagesInSidePane
        let launchTicket = sidePaneUI.ticket()
        func open(_ conversation: UUID?) {
            let cause = PaneCause.late(launchTicket, door: "launch.messagesOpen")
            if wide { showMessages(opening: conversation, cause: cause) } else { showMessagesSurface(opening: conversation, animated: false, cause: cause) }
        }
        var shown: MessagesViewController? { wide ? sidePaneUI.controller?.messages : messagesUI.surface }
        switch parts.first {
        case "conversation":
            open(conversation)
        case "info":
            open(conversation)
            shown?.showInfo()
        case "new":
            open(nil)
            shown?.showNewMessage()
        case "send":
            showSendInPlain(source: "launch")
        default:
            open(nil)
        }
    }

    // MARK: Card to tab

    /// The address a card's post opens at, and its tab shows. A platform whose own mobile page plays signed out with no wall opens that page
    /// (YouTube). Instagram, TikTok and X open in the post frame, whose address is the post's own, without tracking parameters.
    static func postAddress(for card: PostCard) -> URL {
        FramedPost(card)?.url ?? card.url
    }

    /// A post opens in the post viewer over the chat; any other link opens in a new tab.
    func messagesOpenPost(_ post: MessagesPost, from controller: MessagesViewController, cause: PaneCause) {
        let state = messagesUI
        guard state.zoom == nil, !isShowingGallery, !state.isOfferingCardToApp else { return }
        if presentedViewController != nil { return }
        // A mention card opens its kept page.
        if let mention = messagesMentionCard(post), siteCommentsHooks.messages != nil {
            let signpost = CommentMentionSignpost(source: "card")
            // Over the page Messages leaves; beside it a Full Width pane gives the page its room.
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            openSiteComments(host: mention.host, comment: mention.comment, mention: (mention.page, signpost))
            return
        }
        guard FramedPost(post.card) != nil else {
            return messagesOpenLink(post.card.url, cause: cause) { [weak controller] in controller?.postStillOpenable(post) == true }
        }
        // iOS first: only a universal link opens, with nothing on screen when no app claims it; then the post opens in Plain.
        let original = post.card.url
        state.isOfferingCardToApp = true
        #if DEBUG
        state.debugOfferStarts += 1
        updateDebugCardOffers()
        #endif
        let deferredCause: PaneCause = switch cause {
        case .user: .late(sidePaneUI.ticket(), door: "cardOffer")
        case .late: cause
        }
        let scene = view.window?.windowScene
        Task { [weak self, weak controller] in
            let opened = await AppLinkCenter.shared.check(original, source: "card", in: scene)
            guard let self else { return }
            self.messagesUI.isOfferingCardToApp = false
            #if DEBUG
            self.messagesUI.debugOfferAnswers += 1
            self.updateDebugCardOffers()
            #endif
            guard !opened, let controller, controller.postStillOpenable(post) else { return }
            self.messagesOpenPostInPlain(post, from: controller, cause: deferredCause)
        }
    }

    #if DEBUG
    private static let exposesCardOffers = ProcessInfo.processInfo.arguments.contains("-PlainAppLinkAnswer")

    /// `debug.cardOffers`, for UI tests with `-PlainAppLinkAnswer`.
    private func updateDebugCardOffers() {
        guard Self.exposesCardOffers, isViewLoaded else { return }
        let state = messagesUI
        let marker: UIView
        if let existing = state.debugCardOffersView {
            marker = existing
        } else {
            let made = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
            made.isAccessibilityElement = true
            made.accessibilityIdentifier = "debug.cardOffers"
            made.isUserInteractionEnabled = false
            made.alpha = 0.02
            view.addSubview(made)
            state.debugCardOffersView = made
            marker = made
        }
        view.bringSubviewToFront(marker)
        marker.accessibilityValue = "started=\(state.debugOfferStarts) answered=\(state.debugOfferAnswers)"
    }
    #endif

    /// No app took the link. In the viewer over the chat, never in a new tab.
    private func messagesOpenPostInPlain(
        _ post: MessagesPost, from controller: MessagesViewController, cause: PaneCause
    ) {
        guard messagesUI.zoom == nil, !isShowingGallery, presentedViewController == nil else { return }
        openPostViewer(post, from: controller, cause: cause)
    }

    // MARK: Tab back to card

    func messagesReturnsToConversation(_ tab: Tab) -> Bool {
        MessagesEntry.openers[tab.id] != nil
    }

    /// Back on a post tab's first page: the page zooms back into its card, or fades when the card is gone.
    func messagesBackToConversation(_ tab: Tab, cause: PaneCause) {
        let state = messagesUI
        guard state.zoom == nil, !isShowingGallery, presentedViewController == nil, tab === currentTab else { return }
        guard let transition = messagesBeginBack(tab) else {
            // No zoom (Messages is beside the page now, or the page could not be pictured): Back still goes.
            let opener = MessagesEntry.openers[tab.id]
            MessagesEntry.openers[tab.id] = nil
            saveMessagesOpeners()
            closeTab(tab, offer: .undoOnly)
            if let opener {
                showMessages(opening: messagesModel?.summary(opener.conversation) == nil ? nil : opener.conversation, cause: cause)
            }
            return
        }
        transition.run()
        setChromeHiddenForGallery(true, animated: true)
    }

    /// Puts Messages under the page, at the message, and makes the zoom back (not yet running: the button runs it, the edge swipe drives it).
    /// Nil when it cannot run now.
    func messagesBeginBack(_ tab: Tab) -> TabGalleryTransition? {
        let state = messagesUI
        guard let opener = MessagesEntry.openers[tab.id], state.zoom == nil, !isShowingGallery, presentedViewController == nil,
              tab === currentTab, view.window != nil, !currentRules().messagesInSidePane,
              let snapshot = webContainer.snapshotView(afterScreenUpdates: false) else { return nil }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesBackToConversation)
        let firstFrame = Signposts.signposter.beginInterval(Signposts.messagesBackFirstFrame)
        let surface: MessagesViewController
        if let existing = state.surface {
            surface = existing
        } else {
            // After a relaunch.
            guard let made = makeMessagesController(style: .fullScreen) else { return nil }
            surface = made
            addChild(surface)
            view.addSubview(surface.view)
            surface.didMove(toParent: self)
            state.surface = surface
        }
        // A move of the surface still running stops now, and its end with it: the leave's end would hide the surface after Back
        // showed it. The bar stays where the move left it: Back's own run takes it from there.
        if state.surfaceDriver.isRunning || surface.view.layer.animation(forKey: "opacity") != nil {
            state.surfaceGeneration += 1
            _ = state.surfaceDriver.stop()
            surface.view.layer.removeAnimation(forKey: "opacity")
            Self.offsetMessagesSurface(surface.view, by: 0)
            state.surfaceShield.removeFromSuperview()
            // What waited for that move's rest is dropped: Back is the newer intent, and a place opening under its zoom would cover
            // it.
            state.afterSurfaceRest = []
        }
        surface.view.isHidden = false
        surface.view.alpha = 1
        surface.view.transform = .identity
        // Under the page until the zoom lands: not on screen yet for what it reads.
        updateWhichMessagesShows()
        view.insertSubview(surface.view, belowSubview: chromeGlass)
        surface.view.frame = view.bounds
        // The card on screen: zoom. Gone: the page fades.
        let known = surface.preparePost(conversation: opener.conversation, message: opener.message, reveal: true)
        let fades = !known || surface.postFrame(for: opener.message, in: view) == nil
        state.zoomGeneration += 1
        let generation = state.zoomGeneration
        state.backZoomGeneration = generation
        state.zoomTicket = sidePaneUI.ticket()
        state.pageAskedDuringBack = nil
        let source = MessagesZoomSource(surface)
        state.zoomSource = source
        let transition = TabGalleryTransition(
            itemID: opener.message, source: source, container: view, snapshot: snapshot,
            pageFrame: pageClip.convert(pageClip.bounds, to: view), contentTop: session.pool.obscuredTop(for: tab),
            from: .page, fades: fades, signposts: (Signposts.messagesBackToConversation, Signposts.messagesBackFirstFrame),
            fadesIntoCard: true, interval: interval, firstFrameInterval: firstFrame
        ) { [weak self, weak tab] end in
            self?.messagesBackEnded(at: end, tab: tab, generation: generation)
        }
        transition.onReverse = { [weak self] end, staggered in
            self?.setChromeHiddenForGallery(end == .gallery, animated: true, staggered: staggered)
        }
        view.bringSubviewToFront(chromeGlass)
        state.zoom = transition
        // The page shrinking away gives the keys up: Return on its focused link would navigate it mid-swipe.
        messagesTakesTheKeys()
        return transition
    }

    /// Whether a back that landed may close `tab`.
    func messagesMayCloseForBack(_ tab: Tab) -> Bool {
        tab === currentTab && !tab.canGoBack && !isShowingReader
    }

    func messagesBackEnded(at end: TabGalleryTransition.End, tab: Tab?, generation: Int) {
        let state = messagesUI
        guard generation == state.zoomGeneration, let surface = state.surface else { return }
        state.zoom = nil
        state.zoomSource = nil
        let ticket = state.zoomTicket ?? sidePaneUI.ticket()
        state.zoomTicket = nil
        let asked = state.pageAskedDuringBack
        state.pageAskedDuringBack = nil
        // `messagesBeginBack` took the keys from the page: whatever the end, a page on screen gets them back. Not under Messages.
        defer { claimKeyFocusIfFree() }
        // The window may have changed sides while the zoom ran. (Runs last: after the page asked for, below, has had its room.)
        defer { messagesFollowLayout() }
        // A page asked for while the zoom ran was the newer intent: Messages does not come up over it (below), and the rest of its
        // room comes before the layout moves anything.
        defer {
            if let asked {
                givePageItsRoom(for: asked.ask, animated: asked.animated, cause: .late(asked.ticket, door: "messagesBackEnded.pageAsked"))
            }
        }
        switch end {
        case .gallery:
            // The switcher came up meanwhile: it is the screen.
            guard !isShowingGallery else {
                if setMessagesOpen(false, motion: .placed, cause: .late(ticket, door: "messagesBackEnded.gallery")) || !isMessagesSurfaceOpen {
                    surface.view.isHidden = true
                }
                setChromeHiddenForGallery(false, animated: false)
                return
            }
            // Messages lands only on the screen Back left. Another tab on screen now, its tab gone from the window or a page asked
            // for meanwhile is the newer intent, whatever door it came by.
            let landsOnItsTab = tab.map { $0 === currentTab && session.tabs.existingTab($0.id) != nil } ?? false
            if asked != nil || !landsOnItsTab {
                if messagesShowsInPane {
                    // The window widened meanwhile: the full-window card has no place.
                    if setMessagesOpen(false, motion: .placed, cause: .late(ticket, door: "messagesBackEnded.widened")) || !isMessagesSurfaceOpen {
                        surface.view.isHidden = true
                    }
                    setChromeHiddenForGallery(false, animated: true)
                } else if setMessagesOpen(true, motion: .placed, cause: .late(ticket, door: "messagesBackEnded.leave")) {
                    view.bringSubviewToFront(surface.view)
                    setChromeHiddenForGallery(true, animated: false)
                    let leaveTicket = sidePaneUI.ticket()
                    setMessagesOpen(
                        false, motion: asked?.animated == false ? .instant : .animated,
                        cause: .late(leaveTicket, door: "messagesBackEnded.leave")
                    )
                } else if !isMessagesSurfaceOpen {
                    surface.view.isHidden = true
                    setChromeHiddenForGallery(false, animated: false)
                }
            } else if setMessagesOpen(true, motion: .placed, cause: .late(ticket, door: "messagesBackEnded")) {
                // The tab goes, unless it changed meanwhile (navigated, Reader): then it stays, under Messages.
                view.bringSubviewToFront(surface.view)
                setChromeHiddenForGallery(true, animated: false)
            } else if !isMessagesSurfaceOpen {
                surface.view.isHidden = true
                setChromeHiddenForGallery(false, animated: false)
            }
            if let tab, session.tabs.existingTab(tab.id) != nil, messagesMayCloseForBack(tab) {
                MessagesEntry.openers[tab.id] = nil
                saveMessagesOpeners()
                dropLaunchCover(animated: false)
                closeTab(tab, offer: .undoOnly)
            }
        case .page:
            // The swipe let go short.
            if setMessagesOpen(false, motion: .placed, cause: .late(ticket, door: "messagesBackEnded.page")) || !isMessagesSurfaceOpen {
                surface.view.isHidden = true
            }
            setChromeHiddenForGallery(false, animated: true)
            darkPagesFollowCover()
        }
    }

    // MARK: Back's one door (Messages' post tabs, and the Debug proofs')

    func postReturnsToConversation(_ tab: Tab) -> Bool {
        // The full site's first page goes back to the post frame it was opened from.
        if tab.returnsToPostFrame { return true }
        if messagesReturnsToConversation(tab) { return true }
        #if DEBUG
        return proofReturnsToConversation(tab)
        #else
        return false
        #endif
    }

    func postBackToConversation(_ tab: Tab, cause: PaneCause) {
        if tab.returnToPostFrame() { return }
        if messagesReturnsToConversation(tab) { return messagesBackToConversation(tab, cause: cause) }
        #if DEBUG
        proofBackToConversation(tab)
        #endif
    }

    func postBeginBack(_ tab: Tab) -> TabGalleryTransition? {
        // No zoom from the full site: Back shows the frame first.
        if tab.returnsToPostFrame { return nil }
        if messagesReturnsToConversation(tab) { return messagesBeginBack(tab) }
        #if DEBUG
        return proofBeginBack(tab)
        #else
        return nil
        #endif
    }

    // MARK: The ways back, kept across a relaunch

    private static let openersKey = "messages.postOpeners"

    /// Encoded and written off the main thread.
    private func saveMessagesOpeners() {
        let openers = MessagesEntry.openers
        let key = Self.openersKey
        Task.detached(priority: .utility) {
            let pairs = Dictionary(uniqueKeysWithValues: openers.map { ($0.key.uuidString, $0.value) })
            guard let data = try? JSONEncoder().encode(pairs) else { return }
            TestIsolation.defaults.set(data, forKey: key)
        }
    }

    /// Read once per launch, off the main thread, for every window.
    private func loadMessagesOpeners() {
        guard !MessagesEntry.hasLoadedOpeners else { return }
        MessagesEntry.hasLoadedOpeners = true
        let key = Self.openersKey
        Task { [weak self] in
            let stored = await Task.detached(priority: .userInitiated) { () -> [UUID: MessagesOpener] in
                guard let data = TestIsolation.defaults.data(forKey: key),
                      let pairs = try? JSONDecoder().decode([String: MessagesOpener].self, from: data) else { return [:] }
                var openers: [UUID: MessagesOpener] = [:]
                // Past this many the store starts over, so it never grows without bound.
                guard pairs.count <= 200 else { return [:] }
                for (key, opener) in pairs { if let id = UUID(uuidString: key) { openers[id] = opener } }
                return openers
            }.value
            // What this launch already recorded wins.
            MessagesEntry.openers.merge(stored) { current, _ in current }
            self?.updateButtons()
        }
    }

    // MARK: The page sheet

    /// For everyone, in every mode. Unread shows as a second line ("2 new"), the same count as the red dots (`MessagesUnreadWatch`).
    func messagesMenuItem() -> UIAction? {
        guard messagesModel != nil else { return nil }
        let unread = MessagesUnreadWatch.unread.count
        let action = UIAction(
            title: String(localized: "Messages"), subtitle: unread > 0 ? String(localized: "\(unread) new") : nil,
            image: UIImage(systemName: "bubble.left.and.bubble.right")
        ) { [weak self] _ in self?.showMessages(cause: .user) }
        action.accessibilityIdentifier = "menu.messages"
        return action
    }

    /// The page as a card to a conversation (`ControlRules.sendInPlain`).
    func sendInPlainMenuItem(_ rules: ControlRules, page: NamedPage? = nil) -> UIAction? {
        guard rules.sendInPlain, let model = messagesModel, !model.conversations.isEmpty else { return nil }
        let action = UIAction(title: String(localized: "Send in Plain"), image: UIImage(systemName: "paperplane")) { [weak self] _ in
            self?.showSendInPlain(source: "row", page: page)
        }
        action.accessibilityIdentifier = "menu.sendInPlain"
        return action
    }

    /// Send in Messages for a card made elsewhere (Site Comments' `sendInMessages` hook).
    public func sendInMessages(card: MessageCard, from presenter: UIViewController) {
        guard let model = messagesModel else { return }
        Signposts.signposter.emitEvent(Signposts.messagesSendPage, "card")
        let post = PostCard(
            url: card.url, platform: SocialLink(card.url)?.platform, authorName: card.authorName, handle: card.handle,
            caption: card.caption, title: card.title, imageAspect: nil, isVideo: card.isVideo, durationSeconds: card.durationSeconds
        )
        let host = SendPageView.makeController(
            model: model, url: card.url, title: card.title, card: post,
            onCancel: { [weak presenter] in presenter?.dismiss(animated: true) },
            onSent: { [weak self, weak presenter] sent in
                presenter?.dismiss(animated: true)
                self?.confirmSends(sent)
            }
        )
        presenter.present(host, animated: true)
    }

    /// Once the messages have left (or could not): "Sent" is never said for a message still on this phone.
    func confirmSends(_ sent: [ChatSend]) {
        guard let model = messagesModel, let first = sent.first else { return }
        let watched = sent.map(\.conversation)
        let service = model as? MessagesServiceModel
        service?.holdThreads(watched)
        Task { [weak self] in
            defer { service?.releaseThreads(watched) }
            let deadline = ContinuousClock.now + FixedChoices.messagesSendConfirmWait
            @MainActor func deliveries() -> [ChatDelivery?] {
                sent.map { s in model.messages(in: s.conversation).first { $0.id == s.message }?.delivery }
            }
            while ContinuousClock.now < deadline, deliveries().contains(where: { $0 == nil || $0 == .sending }) {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard let self else { return }
            let states = deliveries()
            let line: String
            var haptic: Haptic? = .success
            var unsent: UUID?
            if let failed = zip(sent, states).first(where: { $0.1 == .failed })?.0 {
                line = String(localized: "Not sent to \(failed.name)")
                haptic = .failed
                unsent = failed.conversation
            } else if let held = zip(sent, states).first(where: { $0.1 == .waitingForAccept })?.0 {
                // Held until the other side accepts.
                line = String(localized: "Waiting for \(held.name) to accept")
                haptic = nil
            } else if states.contains(where: { $0 == nil || $0 == .sending || $0 == .waitingToSend }) {
                line = sent.count == 1 ? String(localized: "Waiting to send to \(first.name)") : String(localized: "Waiting to send")
                haptic = nil
            } else {
                line = sent.count == 1 ? String(localized: "Sent to \(first.name)") : String(localized: "Sent to \(sent.count) chats")
            }
            self.showToastWhenFree(isFailure: unsent != nil) { [weak self] in self?.showSendOutcome(line, haptic: haptic, unsent: unsent) }
        }
    }

    /// One that failed waits in its chat, with Try Again: Show opens it.
    private func showSendOutcome(_ line: String, haptic: Haptic?, unsent: UUID?) {
        tabsUI.toast.show(line, button: unsent == nil ? nil : String(localized: "Show"), haptic: haptic) { [weak self] in
            self?.showMessages(opening: unsent, cause: .user)
        }
    }

    /// Connects Messages with the Passport and Site Comments, once per window. A hook the app already set is left alone.
    private func connectPassport() {
        guard MessagesEntry.designScenario == nil, let service = MessagesEntry.service else { return }
        if !PassportHost.shared.isInstalled { installPassport(messages: service) }
        let passport: (UIViewController) -> Void = { _ in _ = PassportHost.shared.present() }
        if MessagesEntry.showPassport == nil { MessagesEntry.showPassport = passport }
        if MessagesEntry.startFresh == nil { MessagesEntry.startFresh = { _ in PassportHost.shared.present()?.askStartFresh() } }
        if MessagesEntry.useAnotherDevice == nil { MessagesEntry.useAnotherDevice = { _ in PassportHost.shared.present()?.showJoinCode() } }
        if MessagesEntry.scanJoinCode == nil { MessagesEntry.scanJoinCode = { _ in PassportHost.shared.present()?.scanJoinCode() } }
        // Each row opens the screen it names, not the Passport's home.
        if MessagesEntry.addFriend == nil { MessagesEntry.addFriend = { _ in _ = PassportHost.shared.present(route: .addFriends) } }
        if MessagesEntry.find == nil { MessagesEntry.find = { _, handle in _ = PassportHost.shared.present(route: .find(handle)) } }
        if MessagesEntry.showRequests == nil { MessagesEntry.showRequests = { _ in _ = PassportHost.shared.present(route: .addFriends) } }
        if PassportHost.shared.prepareOpenConversation == nil && PassportHost.shared.onOpenConversation == nil {
            PassportHost.shared.prepareOpenConversation = { [weak self] _ in
                let ticket = self?.sidePaneTicket()
                return { [weak self] id in
                    guard let self, let ticket else { return }
                    self.openMessages(conversationID: id, cause: .late(ticket, door: "passport"))
                }
            }
        }
        var hooks = siteCommentsHooks
        if hooks.sendInMessages == nil {
            hooks.sendInMessages = { [weak self] card, over in self?.sendInMessages(card: card, from: over) }
            if hooks.messages == nil { hooks.messages = service }
            siteCommentsHooks = hooks
        }
    }

    /// `page`: the one the open More sheet names; none: the page on screen.
    func showSendInPlain(source: String, page: NamedPage? = nil) {
        guard let model = messagesModel, let url = page?.url ?? pageAddress, presentedViewController == nil else { return }
        Signposts.signposter.emitEvent(Signposts.messagesSendPage, "\(source)")
        let title = if let page { upToDate(page).title } else { currentTab?.title }
        let host = SendPageView.makeController(
            model: model, url: url, title: title,
            onCancel: { [weak self] in self?.closeSheet() },
            onSent: { [weak self] sent in
                self?.closeSheet { [weak self] in self?.confirmSends(sent) }
            }
        )
        present(host, signpost: Signposts.messagesSendPage)
    }
}

/// The conversation as the card zoom's source.
final class MessagesZoomSource: CardZoomSource {
    private let controller: MessagesViewController

    init(_ controller: MessagesViewController) {
        self.controller = controller
    }

    var transitionView: UIView { controller.view }

    /// The shell has already put the conversation at the message (`preparePost`).
    func prepareForTransition(to id: UUID, revealFully: Bool) {
        controller.view.layoutIfNeeded()
    }

    func thumbnailFrame(for id: UUID, in target: UIView) -> CGRect? {
        controller.postFrame(for: id, in: target)
    }

    func setThumbnailHidden(for id: UUID?) {
        controller.setPostHidden(id)
    }

    func thumbnailBorder(for id: UUID) -> (width: CGFloat, color: CGColor?) { (0, nil) }
    func setTransitionEdgeHidden(for id: UUID?) {}

    /// The history zooms as one surface with the card; the header and the composer fade. The paper ground stays, so the zoomed history never
    /// runs under the status bar.
    var transitionContent: [UIView] { controller.postTransitionContent }

    func setTransitionLock(_ locked: Bool) {
        controller.setPostLocked(locked)
    }

    func setHeaderFade(_ fade: CGFloat) {}
    func setBackdropFade(_ fade: CGFloat) {}
    func setTransitionShadowFade(_ fade: CGFloat, for id: UUID) {}
    func endTransitionShadowFade(for id: UUID) {}
    func stopTransitionFades() {}

    func setControlsHeld(_ held: Bool) {}

    var transitionStacksCards: Bool { false }
    var transitionHost: UIView { controller.postHost }
    var transitionCardWidth: CGFloat { controller.postCardWidth }
    func holdLaterCards(above id: UUID, in clip: UIView) -> [UIView] { [] }
    func returnHeldCards() {}
}

final class SidePaneMessages: UIViewController, SidePaneContent {
    private weak var browser: BrowserViewController?
    private(set) var messages: MessagesViewController?

    init(browser: BrowserViewController?) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        attachIfNeeded()
    }

    /// A section shown before the service is empty until it arrives, then fills with a crossfade (`SidePaneController.messagesDidArrive`).
    func attachIfNeeded() {
        guard isViewLoaded, messages == nil, let messages = browser?.makeMessagesController(style: .pane) else { return }
        messages.isShown = false
        self.messages = messages
        let fills = {
            self.addChild(messages)
            messages.view.frame = self.view.bounds
            messages.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            self.view.addSubview(messages.view)
            messages.didMove(toParent: self)
        }
        if browser?.isMessagesInPane == true, view.window != nil {
            UIView.transition(
                with: view, duration: Motion.crossfadeDuration, options: [.transitionCrossDissolve, .allowUserInteraction], animations: fills
            )
        } else {
            fills()
        }
        browser?.updateWhichMessagesShows()
    }

    func sectionDidShow() {
        Signposts.signposter.emitEvent(Signposts.messagesOpen, "pane")
    }

    func pageDidChange() {}

    func paneWillHide() {
        view.endEditing(true)
    }

    func focus() {
        messages?.focusComposer()
    }
}

/// The shield over Messages while it arrives: it takes every touch but those on Messages' own Done, which turns the arrival around.
///
/// The surface rises by a presentation-only offset (`offsetMessagesSurface`), so UIKit hit-tests Messages at its resting place: the shield
/// takes every touch itself, and a tap on Done where it is on screen this frame fires Done. A press on Done still down when Messages comes
/// to rest ends on Done: the shield lets new touches through and leaves when that finger lifts (`leave`).
final class MessagesSurfaceShield: UIView {
    /// The press that went down on Done where it was drawn.
    private var pressed: (touch: ObjectIdentifier, at: CGPoint, done: UIControl)?
    /// Messages is at rest: new touches pass through, and the shield goes when `pressed` ends.
    private var isLeaving = false

    /// The surface it covers. In a UI test's launch only, its accessibility value says `arriving` while the shield takes touches and
    /// `settled` once taps reach Messages. Never otherwise: VoiceOver would read it.
    private weak var covered: UIView?

    private static var saysArrival: Bool {
        #if DEBUG
        TestIsolation.isActive
        #else
        false
        #endif
    }

    func arrive(over surface: UIView) {
        isLeaving = false
        lastAway = .infinity
        covered = surface
        if Self.saysArrival { surface.accessibilityValue = "arriving" }
    }

    private func settle() {
        if Self.saysArrival { covered?.accessibilityValue = "settled" }
    }

    private var lastAway = CGFloat.infinity

    /// A frame of the arrival, `away` points from its place: within 1 pt and coming in, Messages looks still and is hit-tested where it is
    /// drawn, so the shield goes.
    func drawn(away: CGFloat) {
        defer { lastAway = away }
        // Never the first frame of an arrival: a reopen right after a close keeps the close's outward speed for a few frames.
        guard superview != nil, !isLeaving, away < 1, lastAway.isFinite, away <= lastAway else { return }
        leave()
    }

    /// The shield goes now, or once the press on Done lifts. Closing Messages removes it at once, the press with it.
    func leave() {
        settle()
        guard pressed != nil else { return removeFromSuperview() }
        isLeaving = true
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        !isLeaving && super.point(inside: point, with: event)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = touches.first else { return }
        press(touch, at: touch.location(in: self))
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { lift(touch, at: touch.location(in: self)) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where pressed?.touch == ObjectIdentifier(touch) { release() }
    }

    override func removeFromSuperview() {
        pressed?.done.isHighlighted = false
        pressed = nil
        isLeaving = false
        settle()
        super.removeFromSuperview()
    }

    /// `point` is in the shield's own coordinates. Held when it is on Done as drawn.
    @discardableResult
    private func press(_ touch: AnyObject, at point: CGPoint) -> Bool {
        guard pressed == nil, !isLeaving, let done = doneHit(at: point) else { return false }
        pressed = (ObjectIdentifier(touch), point, done)
        done.isHighlighted = true
        return true
    }

    /// Done fires when it was held and did not travel (a tap, not a drag).
    @discardableResult
    private func lift(_ touch: AnyObject, at point: CGPoint) -> Bool {
        guard let held = pressed, held.touch == ObjectIdentifier(touch) else { return false }
        // The shield first (it may be leaving): closing Messages finds it gone.
        release()
        guard hypot(point.x - held.at.x, point.y - held.at.y) < Metrics.tapTarget / 2 else { return false }
        held.done.sendActions(for: .primaryActionTriggered)
        return true
    }

    private func release() {
        pressed?.done.isHighlighted = false
        pressed = nil
        if isLeaving { removeFromSuperview() }
    }

    /// Done, when `point` (in the shield's own coordinates) is on it as drawn.
    private func doneHit(at point: CGPoint) -> UIControl? {
        guard let done = visibleDone(),
              Self.onScreenRect(of: done, in: self).insetBy(dx: -Spacing.s, dy: -Spacing.s).contains(point) else { return nil }
        return done
    }

    #if DEBUG
    /// The tap script's finger (`D`, `H`, `U`): a stand-in for a `UITouch`.
    private let debugFinger = NSObject()
    private var debugSpot: CGPoint?

    /// The tap script's `D`: a finger where Done will rest, then one where it is drawn this frame, both routed by the window. "fired" when
    /// the shield gets both, the resting spot holds nothing and the drawn spot fires Done; else the step that failed ("atRest": the two
    /// spots overlap). Under Reduce Motion only the drawn spot is tapped: "firedInPlace".
    func debugTapDone() -> String {
        let down = debugPressDone(checkingRest: true)
        guard down == "held" || down == "heldInPlace" else { return down }
        let up = debugLiftDone()
        guard up == "fired" else { return up }
        return down == "held" ? "fired" : "firedInPlace"
    }

    /// Drawn wholly inside the window this frame (the tap script's `D` waits for it).
    func debugDoneIsOnScreen() -> Bool {
        guard let window, let done = visibleDone() else { return false }
        let drawn = convert(Self.onScreenRect(of: done, in: self), to: window)
        return window.bounds.contains(drawn)
    }

    /// The tap script's `H`: "held", or the step that failed. `checkingRest`: first a press where Done will rest must hold nothing.
    func debugPressDone(checkingRest: Bool = false) -> String {
        guard let window, let done = visibleDone() else { return "noDone" }
        let drawn = Self.onScreenRect(of: done, in: self)
        let resting = done.convert(done.bounds, to: self)
        let inPlace = Motion.prefersCrossfade
        let checksRest = checkingRest && !inPlace
        if checksRest, drawn.insetBy(dx: -Spacing.s, dy: -Spacing.s).intersects(resting) { return "atRest" }
        let rest = CGPoint(x: resting.midX, y: resting.midY), spot = CGPoint(x: drawn.midX, y: drawn.midY)
        let spots = (checksRest ? [rest] : []) + [spot]
        guard spots.allSatisfy({ window.hitTest(convert($0, to: window), with: nil) === self }) else { return "routed" }
        if checksRest, press(debugFinger, at: rest) {
            release()
            return "early"
        }
        guard press(debugFinger, at: spot) else { return "missed" }
        debugSpot = spot
        return inPlace ? "heldInPlace" : "held"
    }

    /// The tap script's `U`: "firedAfterRest" when Messages had come to rest under the finger, "fired" while it still arrived, "lost" when
    /// nothing was held any more.
    func debugLiftDone() -> String {
        guard let spot = debugSpot else { return "lost" }
        debugSpot = nil
        let afterRest = isLeaving
        guard lift(debugFinger, at: spot) else { return "lost" }
        return afterRest ? "firedAfterRest" : "fired"
    }
    #endif

    private func visibleDone() -> UIControl? {
        guard let done = superview.flatMap({ Self.find("messages.done", in: $0) }) as? UIControl, done.window != nil,
              !done.isHidden, done.isEnabled, done.isUserInteractionEnabled, done.alpha > 0.01 else { return nil }
        return done
    }

    /// As drawn this frame (the presentation tree), in `space`'s own coordinates (the model tree, where touches are reported).
    private static func onScreenRect(of view: UIView, in space: UIView) -> CGRect {
        guard let window = view.window, let shown = view.layer.presentation(),
              let windowShown = window.layer.presentation() else { return view.convert(view.bounds, to: space) }
        return space.convert(shown.convert(shown.bounds, to: windowShown), from: window)
    }

    private static func find(_ identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for child in root.subviews where !(child is MessagesSurfaceShield) {
            if let found = find(identifier, in: child) { return found }
        }
        return nil
    }
}

/// Tracks the receiving window and side-pane ticket for a notification tap from receipt, before any async lookup or cold-launch window
/// creation.
///
/// With a browser at receipt, the target binds at once to it and its current ticket. Without one, it stays unbound until the first
/// browser registers (`registerBrowser(_:)`), and takes that browser's initial ticket, before any user input. Delivery never captures a
/// fresh ticket.
@MainActor
public final class NotificationTargetBinder {
    @MainActor
    public final class PendingTarget {
        /// By value, so the browser's later deallocation never flips it.
        public let hadBrowserAtReceipt: Bool
        public private(set) weak var browser: BrowserViewController?
        public private(set) var ticket: IntentGate.Ticket?
        public private(set) var wasBound: Bool

        fileprivate init(browser: BrowserViewController?, ticket: IntentGate.Ticket?) {
            hadBrowserAtReceipt = browser != nil
            self.browser = browser
            self.ticket = ticket
            wasBound = browser != nil
        }

        fileprivate func bindIfUnbound(to browser: BrowserViewController, ticket: IntentGate.Ticket) {
            guard !wasBound else { return }
            self.browser = browser
            self.ticket = ticket
            wasBound = true
        }

        public enum Delivery {
            /// With the captured ticket, never a fresh one.
            case open(ticket: IntentGate.Ticket)
            /// Never bound, or bound to another or released browser: drops only the pane effect.
            case dropPane(door: StaticString, contentBrowser: BrowserViewController?)
        }

        /// How to deliver to `frontBrowser`, never minting a fresh ticket.
        public func delivery(
            for frontBrowser: BrowserViewController,
            unboundDoor: StaticString,
            otherWindowDoor: StaticString
        ) -> Delivery {
            guard wasBound, let ticket else {
                return .dropPane(door: unboundDoor, contentBrowser: frontBrowser)
            }
            guard frontBrowser === browser else {
                return .dropPane(door: otherWindowDoor, contentBrowser: frontBrowser)
            }
            return .open(ticket: ticket)
        }
    }

    private struct WeakTarget {
        weak var value: PendingTarget?
    }

    private var unbound: [WeakTarget] = []

    public init() {}

    public func begin(frontBrowser: BrowserViewController?) -> PendingTarget {
        let target = PendingTarget(browser: frontBrowser, ticket: frontBrowser?.sidePaneTicket())
        if !target.wasBound {
            unbound.removeAll { $0.value == nil }
            unbound.append(WeakTarget(value: target))
        }
        return target
    }

    /// A URL link received by `SceneDelegate`, whose side-pane ticket was captured at receipt.
    public func begin(browser: BrowserViewController, ticket: IntentGate.Ticket) -> PendingTarget {
        PendingTarget(browser: browser, ticket: ticket)
    }

    /// Binds every waiting unbound target to `browser`'s initial ticket, before any user input arrives.
    public func registerBrowser(_ browser: BrowserViewController) {
        guard !unbound.isEmpty else { return }
        let ticket = browser.sidePaneTicket()
        let waiting = unbound
        unbound.removeAll()
        for entry in waiting {
            entry.value?.bindIfUnbound(to: browser, ticket: ticket)
        }
    }
}
#endif

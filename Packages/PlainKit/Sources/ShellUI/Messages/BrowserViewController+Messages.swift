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

/// Where a post tab's Back returns to: the conversation and the message whose card opened it
/// (docs/research/messages.md §4, "A child tab": a typed return destination).
nonisolated struct MessagesOpener: Codable, Hashable, Sendable {
    var conversation: UUID
    var message: UUID
}

/// Messages' place in the app (lane `msg-ui`). The app sets `service` once, after the first
/// frame, and tells each window (`startMessagesIfNeeded`); the shell reads it. Without a service (and outside the fixtures) Messages has no
/// entry anywhere: no chip, no pane section, no Send in Plain.
@MainActor
public enum MessagesEntry {
    /// The app's one `MessagesService`.
    public static var service: MessagesService?
    /// Signed out (or mid sign-up), the Messages chip opens the Passport screen instead
    /// (`messages-placement.md` §6). The Passport's lane sets this; while it is nil Messages opens
    /// on its own empty state.
    public static var showPassport: ((UIViewController) -> Void)?
    /// Start Fresh from the Messages list: the Passport, with its confirmation up.
    public static var startFresh: ((UIViewController) -> Void)?
    /// Use Another Device from the Messages list: the Passport, with the code up.
    public static var useAnotherDevice: ((UIViewController) -> Void)?
    /// The list's Scan Code row: the Passport's scanner.
    public static var scanJoinCode: ((UIViewController) -> Void)?
    /// Add Friends (the Passport's flow): the list's header, the empty list, New Message, Add People.
    public static var addFriend: ((UIViewController) -> Void)?
    /// Add Friends with a username found: New Message's "Add @ben".
    public static var find: ((UIViewController, String) -> Void)?
    /// Friend requests, from the list's requests row: Add Friends, where they are.
    public static var showRequests: ((UIViewController) -> Void)?

    /// The user's first send that left, with its conversation on screen. Called once per launch.
    /// (The notifications' second chance is the conversation's own line, `PassportNotificationsAsk`.)
    public static var afterFirstSend: (() -> Void)?
    static var hasToldFirstSend = false

    /// `-PlainMessagesDesign [state]`: the interface on its own made-up data, every state in it
    /// (captures, UI tests and the design's review). States: `standard`, `empty`, `offline`.
    /// Isolated runs only (`TestIsolation`): the Release perf run scrolls a long chat on it, and
    /// nothing else reads it (App Store audit A13).
    static let designArgument = "-PlainMessagesDesign"

    static var designScenario: MessagesFixtureModel.Scenario? {
        guard TestIsolation.isActive else { return nil }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: designArgument) else { return nil }
        let name = index + 1 < arguments.count ? arguments[index + 1] : ""
        return MessagesFixtureModel.Scenario(rawValue: name) ?? .standard
    }

    /// `-PlainMessagesOpen <what>`: what shows once launch has settled, for captures:
    /// `list`, `conversation:<n>` (the n-th conversation of the list), `new`, `info:<n>`, `send`.
    static var openRequest: String? {
        guard TestIsolation.isActive else { return nil }
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-PlainMessagesOpen"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// The post tabs' ways back, by tab: one store for every window (a tab's id is its own).
    static var openers: [UUID: MessagesOpener] = [:]
    static var hasLoadedOpeners = false

    #if DEBUG
    /// Test-only model override so unit tests can exercise Messages shell paths without touching
    /// the process-wide cached `made` model.
    static var debugModelOverride: (any MessagesUIModel)?
    #endif

    /// One model per process, shared by every window. Nil until the app gives its service
    /// (after the first frame), and for good without one: made once, the first time it can be.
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
    /// The launch arguments, read once: `model` is asked on layout while there is no service.
    private static let requestedDesign = designScenario
    private static let wantsFixtures = MessagesService.wantsFixtures

    /// True when `-PlainMessagesDesign` supplies made-up Messages data (UI tests, design review).
    public static var isDesignMode: Bool { requestedDesign != nil }

    /// Whether the `-PlainMessagesDesign` fixture model contains a conversation with `id`.
    public static func designHasConversation(_ id: String) -> Bool {
        guard requestedDesign != nil, let uuid = UUID(uuidString: id) else { return false }
        return model?.summary(uuid) != nil
    }
}

/// How Messages' full-screen surface gets to where the state says it is.
enum MessagesSurfaceMotion {
    /// On its spring, from where it is now (Reduce Motion: a crossfade).
    case animated
    /// At once (a fold, a capture's launch, a link that takes the screen).
    case instant
    /// A card's zoom already put the views where they belong: nothing moves.
    case placed
}

/// Messages' state on one browser window.
final class MessagesShellState: Observable {
    private let observation = ObservationRegistrar()
    /// The full-screen surface (phones), made the first time Messages opens.
    #if DEBUG
    /// How often `settleMessagesSurface` ran (tests).
    var settlesForTest = 0
    /// This window's own offer of Messages in place of the process's (tests): a test that reads the
    /// bar twice is not changed by another suite's between.
    var offerForTest: Bool?
    #endif
    var surface: MessagesViewController?
    private var _surfaceTarget = false
    /// The surface is under the clock and battery (`setMessagesHoldsClock`).
    fileprivate(set) var holdsClock = false
    /// What the surface was last drawn for (`renderMessagesSurface`): where its motion is heading.
    /// Not the state: whether Messages is open is `BrowserViewController.isMessagesOpen`, and
    /// this follows it. Observed by `BrowserViewController+Notices` so a held notice toast retries
    /// when the full-screen surface closes.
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
    /// The surface's place between off screen (0) and the screen (1): one value, so a tap
    /// mid-way turns it around from where it is.
    let surfaceDriver = SpringDriver(spring: Motion.surfaceArriveSpring, value: 0, restDistance: 0.0005)
    /// The newest move of the surface: an older one's end does nothing.
    var surfaceGeneration = 0
    /// What waits for the surface's next rest (a Plain Team card's place opens after Messages left).
    var afterSurfaceRest: [() -> Void] = []
    /// How the next draw moves it. `.animated` except inside `setMessagesOpen(_:motion:)`.
    var surfaceMotion = MessagesSurfaceMotion.animated
    var surfaceInterval: OSSignpostIntervalState?
    #if DEBUG
    /// The fades the surface asks for, while a tap script watches (`DebugFadeCheck`).
    var debugFades: DebugFadeCheck?
    /// Card app-link checks started and answered in this window, exposed via `debug.cardOffers`
    /// when `-PlainAppLinkAnswer` is set (UI tests).
    var debugOfferStarts = 0
    var debugOfferAnswers = 0
    var debugCardOffersView: UIView?
    /// Latest `AppLinkCenter` arrival milestone (`arrival=pending|timedout|answered loads=N`),
    /// exposed via `debug.arrivals` when `-PlainAppLinkAnswer` is set (M2).
    var debugArrivalsView: UIView?
    /// Web link checks started and answered by `openWebLink`, read by the tap script's report.
    var debugLinkCheckStarts = 0
    var debugLinkCheckAnswers = 0
    /// Doors dropped via `dropStalePaneIntent(door:)` on this window (unit tests).
    var debugDroppedPaneDoors: [String] = []
    #endif
    /// Over the surface while it arrives: it takes the touches, so a second fast tap meant for
    /// the bar's button (now under the rising surface) never lands on whatever row or button of
    /// Messages is passing under the finger. Gone once it rests. Done stays in reach through it,
    /// so the arrival can be turned around from Messages itself (the bar is under the surface).
    let surfaceShield = MessagesSurfaceShield()
    /// The card-to-tab zoom running now.
    var zoom: TabGalleryTransition? {
        didSet { if zoom == nil, oldValue != nil { onZoomEnd() } }
    }
    /// A zoom ended: the window may be ready for a mention row's tap again (set by the window).
    var onZoomEnd: () -> Void = {}
    var zoomSource: MessagesZoomSource?
    /// Side-pane ticket captured when the running zoom started, used to gate its ending.
    var zoomTicket: IntentGate.Ticket?
    /// Signpost door carried into `messagesOpenEnded` from a late card offer.
    var zoomDoor: StaticString?
    /// Bumped when a zoom is replaced, so a late end is ignored.
    var zoomGeneration = 0
    /// The generation of the last zoom Back runs into a chat's card (`messagesBeginBack`): that
    /// zoom puts Messages on screen, not a page.
    var backZoomGeneration: Int?
    /// A page asked for while Back's zoom runs, whether it asked to animate, and its side-pane
    /// ticket: it gets its room once the zoom lands (`messagesBackEnded`), so the zoom's end never
    /// covers it (second round 13).
    var pageAskedDuringBack: (ask: PageAsk, animated: Bool, ticket: IntentGate.Ticket)?
    /// The zoom running now is Back's, into a chat's card.
    var isZoomingBack: Bool { zoom != nil && backZoomGeneration == zoomGeneration }
    /// A card's link is with iOS, which may hand it to its app (`messagesOpenPost`): a second
    /// tap meanwhile does nothing.
    var isOfferingCardToApp = false
    var openInterval: OSSignpostIntervalState?
    /// Messages was connected to this window (`startMessagesIfNeeded`), once.
    var didStart = false
    /// The post viewer: a card's post over the chat (`BrowserViewController+PostViewer`).
    let viewer = PostViewerShellState()
}

/// How a Messages entry path handles its side-pane / surface step while always running dev's
/// non-pane content flow (sheet close, post-viewer dismiss, Passport when signed out, conversation
/// selection, Add Friends).
private enum MessagesPaneAction: Sendable {
    case cause(PaneCause)
    /// Pane step already dropped because the receiving window changed or had no bound ticket;
    /// still signposts `door` and runs all non-pane content unconditionally.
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

    /// Whether Messages has an entry in this window: the chip, the pane's section.
    var hasMessages: Bool { messagesModel != nil }

    // MARK: Opening Messages

    /// Captures this window's current side-pane intent ticket for deferred work outside `ShellUI`
    /// (such as notification opens waiting for a conversation to arrive).
    public func sidePaneTicket() -> IntentGate.Ticket {
        sidePaneUI.ticket()
    }

    /// Emits the stale-intent signpost when deferred work outside `ShellUI` drops its pane effect
    /// (e.g. a notification whose wait finished in a different window).
    public func dropStalePaneIntent(door: StaticString) {
        #if DEBUG
        messagesUI.debugDroppedPaneDoors.append("\(door)")
        #endif
        Signposts.signposter.emitEvent(Signposts.staleIntentDropped, "\(door, privacy: .public)")
    }

    /// Prepares a deferred Passport sign-in or sign-up Messages delivery: captures the originating
    /// browser and its side-pane ticket synchronously when the action starts, and at delivery
    /// resolves `frontBrowser()` (matching dev's window choice), using `.late(ticket, door: "passport")`
    /// when the originating window is still in front or calling
    /// `openMessagesDroppingPane(door: "passport.otherWindow")` on the front browser otherwise.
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

    /// The Messages chip: the Passport screen until the account has a username (signed out, the
    /// profile to finish, a session to sign in again), else Messages, beside the page where the
    /// side pane can show and full screen elsewhere. An account still making its keys opens
    /// Messages: a finished sign-up or sign-in lands there instead of on the Passport again.
    @discardableResult
    func showMessages(opening conversation: UUID? = nil, revealing message: UUID? = nil, cause: PaneCause) -> Bool {
        showMessages(opening: conversation, revealing: message, pane: .cause(cause))
    }

    /// Dev's `showMessages(opening:)` flow with only the pane/surface step gated by `pane`:
    /// conversation selection in the current layout's controller, post-viewer dismissal, and
    /// signed-out Passport presentation always run.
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
        // Just unfolded, Messages may still be the full window's until it follows the layout, which
        // carries what the surface shows into the pane: that is what is asked for now. Before the
        // viewer goes: the end of its zoom makes Messages follow at once.
        if conversation != nil || resetToList, messagesShowsInPane, messagesSurfaceHoldsMessages {
            Self.messagesLand(messagesUI.surface, on: conversation)
        }
        // Another conversation was asked for (a notification's tap or link): the viewer over this one goes.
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

    /// Opens a conversation by the engine's id (the Passport's `prepareOpenConversation`, a
    /// notification's tap, a countdown Live Activity tap): Messages comes up on it. Follows dev's
    /// exact sheet-dismissal and `showMessages(opening:)` flow; when `cause` is `.late` and stale,
    /// only the pane step is skipped (and signposted) while the conversation is still selected /
    /// recorded (C5).
    @discardableResult
    public func openMessages(conversationID: String, messageID: String? = nil, cause: PaneCause) -> Bool {
        openMessages(conversationID: conversationID, messageID: messageID, pane: .cause(cause))
    }

    /// Runs dev's `openMessages(conversationID:)` content flow while dropping only the side-pane
    /// change (when a deferred open lands on another window or without a bound ticket; C4, C5).
    public func openMessagesDroppingPane(conversationID: String, messageID: String? = nil, door: StaticString) {
        _ = openMessages(conversationID: conversationID, messageID: messageID, pane: .drop(door))
    }

    @discardableResult
    private func openMessages(conversationID: String, messageID: String? = nil, pane: MessagesPaneAction) -> Bool {
        guard let id = UUID(uuidString: conversationID) else {
            return showMessages(pane: pane)
        }
        let message = messageID.flatMap(UUID.init(uuidString:))
        // From a Passport over a sheet (Settings, Site Comments): the Passport has gone, and the
        // sheet under it closes too, so the conversation never opens behind it (Messages doesn't
        // show while a sheet is up).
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

    /// Messages on its list (a sign-in just finished): what the chip opens.
    @discardableResult
    public func openMessages(cause: PaneCause) -> Bool {
        showMessages(pane: .cause(cause))
    }

    /// Runs dev's `showMessages()` content flow while dropping only the side-pane change (e.g. a
    /// Passport sign-in or sign-up whose originating window closed before completion).
    public func openMessagesDroppingPane(door: StaticString) {
        _ = showMessages(pane: .drop(door))
    }

    /// The window has finished launching and is on screen: a notification's open can land.
    public var canOpenMessages: Bool { tabsUI.isLaunchDone && view.window != nil && messagesUI.zoom == nil }

    /// A notification's tap (or a Messages link from a Live Activity): whatever sheet is up closes
    /// first, then the conversation opens (scrolled to `messageID` when given), or the Messages
    /// list when `conversationID` is nil (a tap never does nothing because something else was on
    /// screen). Matches dev's flow; only the pane change is gated on `cause` (C4, C5).
    public func openMessagesFromNotification(conversationID: String?, messageID: String? = nil, cause: PaneCause) {
        let deferred = MessagesPaneAction.cause(cause).deferred(on: self, defaultDoor: "notification")
        openMessagesFromNotification(conversationID: conversationID, messageID: messageID, pane: deferred)
    }

    /// Runs dev's `openMessagesFromNotification(conversationID:)` content flow while dropping only
    /// the side-pane change (when the notification's window closed/changed or never bound; C4, C5).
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

    /// A friend request's tap: Messages on its list, then Add Friends over it, where the requests
    /// are answered (docs/decisions.md, "Friend-request notifications"). Matches dev's flow; only
    /// the Messages pane change is gated, so Add Friends always presents once (C3).
    public func showMessagesRequests(cause: PaneCause) {
        let deferred = MessagesPaneAction.cause(cause).deferred(on: self, defaultDoor: "notification.requests")
        showMessagesRequests(pane: deferred)
    }

    /// Runs dev's `showMessagesRequests()` content flow (closing sheets and presenting Add Friends
    /// once) while dropping only the Messages pane change (when the receiving window changed or had
    /// no bound ticket; C3, C4).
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

    /// Runs `open` once whatever sheet is up has closed, and the address field has ended.
    func afterSheetsClose(_ open: @escaping () -> Void) {
        let root = navigationController ?? self
        if isEditingAddress { endAddressEditing() }
        guard root.presentedViewController != nil else { return open() }
        root.dismiss(animated: true, completion: open)
    }

    /// A connection that is still gone a few seconds after Messages opens is said in the list;
    /// the moment it takes to connect is not.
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
        // Plain Team's cards open their places in this window (`+HelpPlaces`).
        controller.helpPlaces = self
        controller.onOpenPost = { [weak self, weak controller] post in
            guard let controller else { return }
            self?.messagesOpenPost(post, from: controller, cause: .user)
        }
        controller.onCoveredAgain = { [weak self] conversation, messages in
            // A hidden message's post goes with its visit (docs/state-rules.md, "Messages:
            // hidden messages"): no zoom back to a card that is covered now.
            guard let self, let post = self.messagesUI.viewer.post, post.conversation == conversation, messages.contains(post.message) else { return }
            self.dismissPostViewer()
        }
        controller.onOpenLink = { [weak self] url in self?.messagesOpenLink(url, cause: .user) }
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
        // `-PlainPassport setup-list` beside the made-up data: the list's Start Fresh opens the
        // scripted Passport with its confirmation, as the engine's list does (the UI test).
        if MessagesEntry.designScenario != nil, PassportHost.debugScenario == PassportHost.listDebugScenario, controller.onStartFresh == nil {
            controller.onStartFresh = { PassportHost.shared.present()?.askStartFresh() }
            controller.onUseAnotherDevice = { PassportHost.shared.present()?.showJoinCode() }
        }
        // The made-up data's captures show the header as a signed-in person sees it: the Passport's
        // picture trailing (it opens nothing there).
        if MessagesEntry.designScenario != nil, controller.onShowPassport == nil { controller.onShowPassport = {} }
        #endif
        // Safety's menu items (Report, Block), where the engine is the real one.
        if let adapter = model as? MessagesServiceModel {
            let safety = MessagesSafety(engine: adapter.service)
            // A ban met while reporting or blocking: the Passport shows the notice.
            safety.onBanned = { [weak controller] _ in
                guard let controller else { return }
                MessagesEntry.showPassport?(controller)
            }
            // Sheets and confirmations go over whatever is on top (the Info sheet, a menu's
            // own controller): presenting from a controller that already presents does nothing.
            let presenter: () -> UIViewController? = { [weak controller] in
                guard var top: UIViewController = controller else { return nil }
                while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
                return top
            }
            controller.messageMenuItems = { [weak adapter] conversation, message in
                // Report… only where the sheet has something to send: someone else's message with
                // text, a card, media or a file, under 30 days old, not hidden (the sheet's rule).
                guard let item = adapter?.engineMessage(message, in: conversation), safety.offersReport(on: item) else { return [] }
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
            // A group member's row and someone else's reaction: Report… and Block, the DM's own
            // items (App Review 1.2). A member's report reads the group; a reaction's sends the
            // reaction itself, its emoji the content.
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
        // Check Code on a key change row: the Passport's scanner (its found card accepts a match).
        controller.onCheckCode = { _ in PassportHost.shared.presentScanner() }
        // A mention of someone else tapped (group mentions, docs/research/group-mentions-design.md
        // §3.4): their person card, from this phone's own lists, as a commenter's name opens it;
        // no request. Nil until the Passport is installed: the group's Info instead.
        controller.makePersonCard = { account, handle in PassportHost.shared.commenterCard(accountID: account, handle: handle) }
        return controller
    }

    // MARK: One state, drawn

    /// Messages is open in this window: the window's side request is open on Messages
    /// (`SidePaneUIState`), and Messages exists here. The one fact the bar's Messages button, the
    /// side pane and the full-screen surface are drawn from; nothing else stores it (owner,
    /// 2026-12-09: "the app state should drive the button state, not this sync thing";
    /// docs/decisions.md, "A control never stores the state it shows").
    var isMessagesOpen: Bool { sidePaneUI.isRequested && sidePaneUI.section == .messages && hasMessages }

    /// Where an open Messages shows is the layout's to say, not the state's: beside the page
    /// where the side pane can show, over the whole window elsewhere.
    var messagesShowsInPane: Bool { duo.layout?.sidePaneAvailable == true }

    /// The full-window surface is still Messages' place on screen: up, or still drawn (a zoom
    /// left it there, or the window widened and Messages has not followed yet).
    var messagesSurfaceHoldsMessages: Bool {
        guard let surface = messagesUI.surface else { return false }
        return messagesUI.surfaceTarget || !surface.view.isHidden
    }

    /// Which Messages is on show, the pane's or the full window's: the one place that says it, from
    /// what the window shows now, so a chat never stays out of sight because a move forgot to say
    /// that it is back (owner, 2026-12-23: the pane closed and opened again, or the Duo folded and
    /// unfolded, left every chat in it unread, with a notice for each message). Asked after each
    /// change of the side request, the layout, the switcher and the surface; saying the same again
    /// does nothing. While the surface still holds Messages after an unfold the pane is not on
    /// show: the chat it held before the fold is never read on its way out. A post over the full
    /// window's Messages covers its chat, which has not left: covered first, so a fold with a post
    /// open reads nothing on the way.
    func updateWhichMessagesShows() {
        let covered = isShowingPostViewer && messagesUI.viewer.coversMessages
        if covered { messagesUI.surface?.isCovered = true }
        messagesUI.surface?.isShown = messagesUI.surfaceTarget && isMessagesSurfaceOpen && !isShowingGallery
        sidePaneUI.controller?.messages?.isShown = isMessagesInPane && !messagesSurfaceHoldsMessages && !isShowingGallery
        // Uncovered a turn later: a post often goes because Messages leaves, or another chat was
        // asked for, in this same turn (Open as Tab, a notification), and the chat left behind is
        // not read on the way.
        guard !covered, messagesUI.surface?.isCovered == true else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !(isShowingPostViewer && messagesUI.viewer.coversMessages) else { return }
            messagesUI.surface?.isCovered = false
        }
    }

    /// Messages is open and fills the window (a phone, the Duo closed).
    var isMessagesSurfaceOpen: Bool { isMessagesOpen && duo.layout != nil && !messagesShowsInPane }

    /// Messages has the window's keys, as a sheet does: its full-window surface is open, or
    /// Back's zoom is taking the screen to a chat (second round 15: ⌘L during it was lost).
    var messagesOwnsTheKeys: Bool { isMessagesSurfaceOpen || messagesUI.isZoomingBack }

    /// The one way Messages opens or closes. It only changes the state (`SidePaneUIState.set`);
    /// the surface, the pane and the bar follow from the change, in the same turn
    /// (`sideRequestDidChange`). Asked for what already is, nothing happens.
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

    /// The window's side request changed (`SidePaneUIState.onChange`): what is drawn from it
    /// follows now. The surface first, then the bar: the Messages button's face, the page's
    /// buttons resting beside the Duo's vertical bar.
    func sideRequestDidChange() {
        // Before the first layout nothing is on screen to draw; that layout draws it.
        guard isViewLoaded, duo.layout != nil else { return }
        renderMessagesSurface()
        updateWhichMessagesShows()
        darkPagesFollowCover()
        if messagesShowsInPane {
            // Messages left the pane (another section, the pane closed): a post beside it goes.
            if !isMessagesOpen, isShowingPostViewer { postViewerLeavesWithMessages() }
            // The pane is moving: only the button's face, so nothing else lays out under the
            // spring (its end redraws the bar, `setSidePane`).
            rules = currentRules()
            applyMessagesEntry()
        } else {
            updateButtons()
        }
    }

    /// Draws the full-screen surface from the state: on screen while Messages is open where the
    /// pane cannot show, gone otherwise. A child of the browser, not a modal sheet: a post's tab
    /// grows out of its card inside the same view, as from the switcher.
    ///
    /// Called on every change of the state and of the layout's form. It rises from the bottom
    /// edge and leaves the same way, on one value (`surfaceDriver`): asked to turn around
    /// mid-way, it does, from where it is. Its end only reads what was last drawn; it never
    /// writes the state. (Before 2026-12-09 each show and hide ran its own `UIView.animate` on
    /// the same transform with its own completion, and three fast taps left the surface off
    /// screen with the state open.)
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
                // The page under it gets its keys back (a hardware keyboard: Space scrolls it).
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
            // The zoom has the views (and the bar) where they belong.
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
        // Messages is the screen: the bar steps out with it, and comes back with it, on the
        // same value (no fade of its own to end at another time).
        if !isShowingGallery { chromeFollowsGalleryRun() }
        let place: (CGFloat) -> Void = { [weak self, weak surface] progress in
            guard let self, let surface else { return }
            // The height is read each frame: a rotation mid-way keeps it on the edge.
            let away = (1 - min(max(progress, 0), 1)) * view.bounds.height
            Self.offsetMessagesSurface(surface.view, by: away)
            // The clock turns as the surface's edge passes its middle, both ways.
            setMessagesHoldsClock(away < max(1, view.safeAreaInsets.top / 2))
            // Arriving, within 1 pt of its place it looks still and is hit-tested where it is
            // drawn: the shield goes now, not at the spring's rest about 0.2 s later, so a tap on
            // what shows is taken (lead, 2026-12-16: the Plain Team run lost row taps to it).
            if self.messagesUI.surfaceTarget { self.messagesUI.surfaceShield.drawn(away: away) }
            // Under the switcher the bar is the switcher's to place (it came up mid-way).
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
            // The bar fades with the surface, never cut away first (ui-motion §4.4): its place
            // is set now, so inside the fade only its opacity changes.
            let chromeFollows = !isShowingGallery
            if chromeFollows { chromeGlass.transform = CGAffineTransform(translationX: 0, y: min(max(target, 0), 1) * Spacing.xl) }
            surface.view.isHidden = false
            // The surface's fade is its own animation, filled backwards: it begins only once Core
            // Animation commits it, and until then, without the fill, the surface reads (and is
            // drawn by any reader of its presentation) at its end opacity: a fade in from
            // nothing read whole for a frame on the 17 under Reduce Motion (2026-12-10).
            let layer = surface.view.layer
            // From nothing when it was hidden (its presentation may still hold the opacity it
            // rested at); from what is drawn when a fade is cut short. A tap in the same turn
            // as the one that showed it (fast taps, 4@0 on the 17 under Reduce Motion,
            // 2026-12-10) finds it shown in the model but not yet drawn: its presentation is
            // still hidden, or none yet for a surface made this turn, so that is nothing too.
            let from: Float = fromHidden ? 0 : layer.presentation().map { $0.isHidden ? 0 : $0.opacity } ?? 0
            CATransaction.begin()
            // Once the fade and the bar's are over, or cut short (a newer move, a settle).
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
            // The clock turns once, halfway, when what comes is most of what shows.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Motion.crossfadeDuration / 2))
                guard let self, messagesUI.surfaceGeneration == generation else { return }
                UIView.animate(withDuration: Motion.crossfadeDuration / 2) { self.setMessagesHoldsClock(wanted) }
            }
            CATransaction.commit()
            return
        }
        // A fade cut short (Reduce Motion turned off mid-way) is over: the slide shows it whole.
        surface.view.layer.removeAnimation(forKey: "opacity")
        surface.view.alpha = 1
        // From rest it starts off screen, before it shows.
        place(driver.value)
        surface.view.isHidden = false
        // Its clock starts at the first frame it is drawn: making Messages and laying it out in
        // this turn never eats the start of the rise (it came up most of the way in one frame),
        // and a slow frame later moves it on by two frames at most.
        driver.animate(
            to: target, spring: wanted ? Motion.surfaceArriveSpring : Motion.surfaceLeaveSpring, fromFirstFrame: true,
            in: view, onFrame: place, completion: rest
        )
    }

    /// Messages' paper is what the clock stands on, whatever private screen is under it.
    private func setMessagesHoldsClock(_ holds: Bool) {
        guard messagesUI.holdsClock != holds else { return }
        messagesUI.holdsClock = holds
        setNeedsStatusBarAppearanceUpdate()
    }

    /// The surface fills the window on every layout pass, and while it moves: by bounds and
    /// center, so a window that turns mid-way still ends with Messages over all of it,
    /// whatever autoresizing did meanwhile.
    func layoutMessagesSurface() {
        guard let surface = messagesUI.surface?.view, messagesUI.zoom == nil else { return }
        let size = view.bounds.size
        let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        if surface.bounds.size != size { surface.bounds.size = size }
        if surface.center != center { surface.center = center }
    }

    /// The window's scene left the screen mid-way (`sidePaneSceneDidEnterBackground`): the surface
    /// is put where the state says, so nothing comes back half way.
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

    /// Shows the surface `away` points down from its place, on screen only: the view itself
    /// stays where it rests (no transform), so its safe area, its keyboard and its touches are
    /// those of the resting surface from the first frame. (Moved by its transform, it was laid
    /// out off screen with no safe area and kept that at rest: its header sat under the status
    /// bar, Done out of reach.) One constant animation per frame holds the offset; none at rest.
    private static func offsetMessagesSurface(_ surface: UIView, by away: CGFloat) {
        let key = "plain.messagesSurface.offset"
        guard away != 0 else { return surface.layer.removeAnimation(forKey: key) }
        let hold = CABasicAnimation(keyPath: "transform.translation.y")
        hold.fromValue = away
        hold.toValue = away
        hold.duration = 3600
        hold.isRemovedOnCompletion = false
        // Each frame's hold replaces the last one and begins only once Core Animation commits
        // it: until then, without a backward fill, the surface reads (and hit-tests, in the
        // shield's `doneHit`) at its resting place for a moment. It held there once, after a
        // slow frame, on `max` (f1, 2026-12-10).
        hold.fillMode = .both
        surface.layer.add(hold, forKey: key)
    }

    /// The surface's motion ended. Only the newest move's end acts, and on what was last drawn,
    /// never on what its own call asked for.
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

    /// Runs what waited for the surface to come to rest (`hideMessagesSurface(completion:)`).
    func runAfterSurfaceRest() {
        let waiting = messagesUI.afterSurfaceRest
        messagesUI.afterSurfaceRest = []
        for run in waiting { run() }
    }

    /// Builds and attaches the hidden full-screen Messages surface once, matching dev's creation
    /// in `showMessagesSurface`, without showing it or changing side-pane state.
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

    /// Asks for Messages over the whole window (a phone, the Duo closed). Refused while a card's
    /// zoom runs, under the switcher and under a sheet that is not the page sheet: then nothing
    /// changes, the button included.
    @discardableResult
    private func showMessagesSurface(opening conversation: UUID?, revealing message: UUID? = nil, animated: Bool, cause: PaneCause) -> Bool {
        showMessagesSurface(opening: conversation, revealing: message, animated: animated, pane: .cause(cause))
    }

    /// Dev's `showMessagesSurface(opening:animated:)` flow with only the surface-showing step
    /// gated by `pane`: creating the hidden surface and opening `conversation` in it still run
    /// when the pane step is dropped.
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

    /// Asks for the page back from the full-screen Messages. Beside the page (the pane) Messages
    /// stays: the pane has its own close.
    /// - Parameter completion: runs once Messages has come to rest (at once when it was not on
    ///   screen or could not leave): a Plain Team card's place opens after it.
    @discardableResult
    func hideMessagesSurface(animated: Bool, cause: PaneCause, completion: (() -> Void)? = nil) -> Bool {
        guard sidePaneUI.allows(cause) else {
            completion?()
            return false
        }
        // Messages leaves the screen: the viewer over it goes first.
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

    /// The window's width changed sides (a fold, an unfold, an iPad resize), or a card's zoom
    /// ended after one: where Messages shows follows the layout.
    ///
    /// Takes no `PaneCause` because it only reconciles presentation to the CURRENT request
    /// (`sidePaneUI.isRequested`/`section`) and enforces layout-only constraints (closing the
    /// surface when a narrow window cannot show Messages over the gallery or a sheet, or leaving
    /// Full Width when unfolding a carried post viewer into the page area). It cannot be called by
    /// deferred work to alter a user's pane choice (`messages-placement.md`, "Fold, unfold, iPad
    /// resize, windows"). Safe to call at any time: it acts only while what is on screen is not
    /// what the state and the layout say.
    func messagesFollowLayout() {
        let state = messagesUI
        // A card's zoom has the surface: its end calls this again.
        guard hasMessages, state.zoom == nil, duo.layout != nil else { return }
        if !messagesShowsInPane, isMessagesOpen, !state.surfaceTarget {
            // What cannot have Messages over it now keeps the screen, and Messages is closed
            // (the state says so, and the button with it), as a tap there would be refused.
            let sheetUp = presentedViewController != nil && !(presentedViewController is PageSheetController)
            if isShowingGallery || sheetUp {
                // A post beside the chat is Messages', and goes with it: the layout pass before
                // this one may already have moved it over Messages for the narrow window, where
                // it would stay with Messages closed (independent round 27).
                dismissPostViewer()
                // The switcher over the chat no longer has it to go back to: Done shows the page.
                tabsUI.gallery?.leavesToWhatItCovered = false
                sidePaneUI.reconcileForLayout(requested: false)
                return saveSidePaneState()
            }
        }
        state.surfaceMotion = .instant
        defer { state.surfaceMotion = .animated }
        // Whether anything on screen had to follow: only then is the bar drawn again (at a
        // launch nothing has, and nothing extra runs).
        var acted = false
        if messagesShowsInPane {
            var carried: UUID?
            var surfaceLeft = false
            // A post at rest over the chat goes with Messages into the page area beside the pane
            // (below). That area must be in sight: the pane comes back at its rest width, not the
            // whole width. Set before the pane is laid out, so nothing waits on the resize.
            if isMessagesOpen, postViewerCanMoveBesidePane { sidePaneUI.reconcileForLayout(takesOver: false) }
            // The surface is still up (drawn for the narrow window, or left there by a zoom).
            if let surface = state.surface, state.surfaceTarget || !surface.view.isHidden {
                let conversation = surface.openConversation
                surfaceLeft = true
                renderMessagesSurface()
                carried = conversation
                acted = true
            }
            // The pane's Messages shows what the surface showed (the chat, or the list) while it
            // is still out of sight, so the chat it held before the fold never counts as on
            // screen, nor is marked read, on its way out.
            if isMessagesOpen, surfaceLeft { Self.messagesLand(sidePaneUI.controller?.messages, on: carried) }
            // Open, with no pane on screen yet (it was never made in this window, or is hidden).
            if isMessagesOpen, sidePaneUI.controller?.view.isHidden != false {
                makeSidePaneIfNeeded().show(.messages)
                reconcileSidePanePresentation(open: true, animated: false)
                acted = true
            } else if isMessagesOpen, surfaceLeft {
                // The layout already showed the pane again (`applySidePaneLayout`) but left its
                // Messages out of sight while the surface held it: it shows now, after the surface
                // kept its draft and the chat landed, so the draft and what counts as read follow
                // the chat.
                sidePaneUI.controller?.show(.messages)
            }
            if isMessagesOpen, let carried { sidePaneUI.controller?.messages?.open(carried, animated: false) }
            // A zoom's end wrote the state without moving the pane (the window widened while
            // it ran): the pane's column follows the state.
            if !sidePaneUI.isAnimating, (duo.layout?.sidePaneColumn != nil) != sidePaneUI.isRequested {
                acted = true
                if sidePaneUI.controller != nil {
                    reconcileSidePanePresentation(open: sidePaneUI.isRequested, animated: false)
                } else {
                    updateDuoLayout()
                    updatePageInsets()
                }
            }
            // In a split the pane covers the second page: the first one, beside it, has the focus,
            // as when the pane opens (`openSidePane`); the bar and a post beside the chat are its.
            // The layout moved the focus, so a post carried below stays.
            if acted, isMessagesInPane, isSplit, session.tabs.focusedPane != 0 { focusPane(0, keepingPostViewer: true) }
            // A post open over the chat goes with Messages into the page area beside the pane, as
            // one opened there shows (an unfold keeps what was on screen). One that cannot (no
            // pane, or not at rest) goes, as before.
            if surfaceLeft, !carryPostViewerBesidePane() { dismissPostViewer() }
            // The pane's own state is kept again (over the whole window it was not).
            if acted { saveSidePaneState() }
        } else if isMessagesOpen, !state.surfaceTarget {
            if isEditingAddress { endAddressEditing() }
            let conversation = sidePaneUI.controller?.messages?.openConversation
            // The surface shows what the pane showed while it is still out of sight (as the
            // other way round, above), then comes up.
            Self.messagesLand(state.surface, on: conversation)
            renderMessagesSurface()
            if let conversation { state.surface?.open(conversation, animated: false) }
            // A post open beside the pane is over Messages now (`layoutPostViewer`), as one
            // opened here would be: it stays on top, not under the surface that just came up.
            if isShowingPostViewer, let viewerView = state.viewer.view, !viewerView.isHidden {
                layoutPostViewer()
                view.bringSubviewToFront(viewerView)
            }
            acted = true
        }
        updateWhichMessagesShows()
        if acted { updateButtons() }
    }

    /// A comment's card or link (`SiteCommentLink`) opens its thread at that comment, over the
    /// site in a new tab; Messages on a phone steps aside for it. False for any other address.
    private func messagesOpenSiteComment(_ url: URL, cause: PaneCause) -> Bool {
        guard let target = SiteCommentLink.target(of: url), siteCommentsHooks.messages != nil else { return false }
        // As any page asked for: over the page Messages leaves; beside it a Full Width pane gives
        // the page its room (second round 7: the site stayed covered).
        givePageItsRoom(for: .outside, animated: false, cause: cause)
        openSiteComments(host: target.host, comment: target.comment)
        return true
    }

    /// Where Messages lands after a fold or an unfold shows `conversation`, or the list with
    /// none. Called while it is out of sight: only what it shows then is marked on screen.
    private static func messagesLand(_ messages: MessagesViewController?, on conversation: UUID?) {
        guard let messages else { return }
        if let conversation { messages.open(conversation, animated: false) } else { messages.showList(animated: false) }
    }

    /// A link or a post's card tapped in a held notice's chat: as from the chat in Messages.
    func openInAppNoticeLink(_ url: URL) {
        // The chat was held over the switcher: the page shows, not the cards over it.
        if isShowingGallery { dismissGalleryFading() }
        messagesOpenLink(url, cause: .user)
    }

    /// A link in a message: a new tab over Messages' place. On a phone Messages steps aside for
    /// it; beside the page (the pane) it stays, and gives the page its room
    /// (`givePageItsRoom(for: .chat, cause:)`).
    private func messagesOpenLink(_ url: URL, cause: PaneCause) {
        if messagesOpenSiteComment(url, cause: cause) { return }
        givePageItsRoom(for: .chat, cause: cause)
        // Loading before it shows, as a link from another app does: a tab that only carries its
        // address was left blank under the leaving surface (UI test, 2026-12-09).
        let tab = session.tabs.newTab(url: url)
        tab.load(url)
        show(tab)
    }

    // MARK: Launch

    /// After launch has settled: the post tabs' ways back are read, and what a capture run
    /// asked for opens.
    ///
    /// Also when the app's service arrives (`MessagesEntry.service`, set after the first frame):
    /// whichever comes last connects the window, once.
    public func startMessagesIfNeeded() {
        // A pane built before the service (open at a cold launch) offers Messages now.
        if hasMessages {
            sidePaneUI.controller?.messagesDidArrive()
            // Messages exists from now: a side request already open on it counts as Messages
            // open, and is drawn where the layout shows it, the button with it.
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
        // Where Messages belongs on this screen: the pane beside the page, or the full screen.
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

    /// The address a card's post opens at, and its tab shows. A platform whose own mobile page
    /// plays signed out with no wall opens that page (YouTube; owner, 2026-12-05). Instagram,
    /// TikTok and X open in the post frame (docs/research/messages.md §4; `openPost(_:in:)`),
    /// whose address is the post's own, without tracking parameters.
    static func postAddress(for card: PostCard) -> URL {
        FramedPost(card)?.url ?? card.url
    }

    /// A card was tapped: its post opens in a new tab. From the full-screen surface the tab grows
    /// out of the card (the switcher's card-to-tab zoom) and the bar comes in over the end of it;
    /// from the side pane the post opens in the page beside the conversation.
    func messagesOpenPost(_ post: MessagesPost, from controller: MessagesViewController, cause: PaneCause) {
        let state = messagesUI
        guard state.zoom == nil, !isShowingGallery, !state.isOfferingCardToApp else { return }
        if presentedViewController != nil { return }
        let url = Self.postAddress(for: post.card)
        // A mention card opens its kept page (comment mentions, design §3, "The card in the chat").
        if let mention = messagesMentionCard(post), siteCommentsHooks.messages != nil {
            let signpost = CommentMentionSignpost(source: "card")
            // As any page asked for: over the page Messages leaves; beside it a Full Width pane
            // gives the page its room.
            givePageItsRoom(for: .outside, animated: false, cause: cause)
            openSiteComments(host: mention.host, comment: mention.comment, mention: (mention.page, signpost))
            return
        }
        if messagesOpenSiteComment(url, cause: cause) { return }
        // iOS first: the app that claims the link opens it, as a link tapped anywhere would
        // (owner, 2026-12-08: "if a link opens to an app go to the app"). Only a universal link
        // opens, with nothing on screen when no app claims it (4 to 161 ms, app-links §3); then
        // the post opens in Plain.
        let original = post.card.url
        guard let scheme = original.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return messagesOpenPostInPlain(post, from: controller, cause: cause)
        }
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

    /// Creates (once) and updates the `debug.cardOffers` accessibility element when
    /// `-PlainAppLinkAnswer` is set, so UI tests can observe card offer starts and answers.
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

    /// A card's post opens in Plain: no app took its link.
    private func messagesOpenPostInPlain(
        _ post: MessagesPost, from controller: MessagesViewController, cause: PaneCause
    ) {
        let state = messagesUI
        guard state.zoom == nil, !isShowingGallery, presentedViewController == nil else { return }
        let url = Self.postAddress(for: post.card)
        // The post opens in the viewer over the chat, never in a new tab (owner, 2026-12-07;
        // docs/research/post-viewing.md). What follows is the post tab this replaced: kept for an
        // address the viewer does not load.
        if openPostViewer(post, from: controller, cause: cause) { return }
        guard controller === state.surface, isMessagesSurfaceOpen else {
            // Beside the page: the conversation stays where it is.
            Signposts.signposter.emitEvent(Signposts.messagesOpenPost, "pane")
            let beside = isMessagesInPane
            let openContent = {
                let tab = self.session.tabs.newTab(url: url)
                self.openPost(post.card, in: tab)
                // Loading before it shows, unless a post frame is its page: one that only carries its
                // address stays blank.
                if !tab.showsPostFrame { tab.load(url) }
                self.show(tab)
            }
            switch cause {
            case .user:
                openContent()
                if beside { givePageItsRoom(for: .chat, cause: .user) }
            case .late(let ticket, let door):
                sidePaneUI.finish(LateWork(ticket: ticket), door: door, content: openContent, pane: {
                    if beside { self.givePageItsRoom(for: .chat, cause: .late(ticket, door: door)) }
                })
            }
            return
        }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesOpenPost)
        let firstFrame = Signposts.signposter.beginInterval(Signposts.messagesOpenPostFirstFrame)
        controller.view.endEditing(true)
        // A tab with its address from the start: an empty one would open the search field.
        let tab = session.tabs.newTab(url: url)
        // Before it shows: a framed post's tab loads nothing but the embed.
        openPost(post.card, in: tab)
        // Loading before it shows, unless a post frame is its page: one that only carries its
        // address stays blank.
        if !tab.showsPostFrame { tab.load(url) }
        show(tab)
        MessagesEntry.openers[tab.id] = MessagesOpener(conversation: post.conversation, message: post.message)
        saveMessagesOpeners()
        // `show` put the page on top: the conversation is still the screen until the zoom covers it.
        view.bringSubviewToFront(controller.view)
        let top = session.pool.obscuredTop(for: tab)
        let picture = controller.postPicture(for: post.message)
        let snapshot = messagesPostPicture(picture, for: tab, size: webContainer.bounds.size, top: top)
        // The bar starts gone (Messages covered it) and arrives as the page lands.
        setChromeGalleryProgress(1)
        state.zoomGeneration += 1
        let generation = state.zoomGeneration
        state.zoomTicket = cause.ticket ?? sidePaneUI.ticket()
        state.zoomDoor = if case .late(_, let door) = cause { door } else { nil }
        let source = MessagesZoomSource(controller)
        state.zoomSource = source
        let transition = TabGalleryTransition(
            itemID: post.message, source: source, container: view, snapshot: snapshot,
            pageFrame: pageClip.convert(pageClip.bounds, to: view), contentTop: top, from: .gallery,
            fades: controller.postFrame(for: post.message, in: view) == nil,
            signposts: (Signposts.messagesOpenPost, Signposts.messagesOpenPostFirstFrame),
            interval: interval, firstFrameInterval: firstFrame
        ) { [weak self, weak tab] end in
            self?.messagesOpenEnded(at: end, tab: tab, picture: picture, generation: generation)
        }
        transition.onReverse = { [weak self] end, staggered in
            self?.setChromeHiddenForGallery(end == .gallery, animated: true, staggered: staggered)
        }
        view.bringSubviewToFront(chromeGlass)
        state.zoom = transition
        transition.run()
        setChromeHiddenForGallery(false, animated: true)
    }

    private func messagesOpenEnded(at end: TabGalleryTransition.End, tab: Tab?, picture: UIImage?, generation: Int) {
        let state = messagesUI
        guard generation == state.zoomGeneration, let surface = state.surface else { return }
        state.zoom = nil
        state.zoomSource = nil
        let ticket = state.zoomTicket ?? sidePaneUI.ticket()
        state.zoomTicket = nil
        let zoomDoor = state.zoomDoor
        state.zoomDoor = nil
        // The window may have changed sides while the zoom ran: where Messages shows follows.
        defer { messagesFollowLayout() }
        switch end {
        case .page:
            // The tab is the screen; Messages waits under it, at the card (gated against newer
            // pane choices while the zoom ran).
            if setMessagesOpen(false, motion: .placed, cause: .late(ticket, door: zoomDoor ?? "messagesOpenEnded")) {
                surface.view.isHidden = true
            } else if isMessagesSurfaceOpen {
                view.bringSubviewToFront(surface.view)
                setChromeHiddenForGallery(true, animated: false)
            }
            if let tab, tab === currentTab {
                holdMessagesPostPicture(
                    messagesPostPicture(picture, for: tab, size: webContainer.bounds.size, top: session.pool.obscuredTop(for: tab)), over: tab
                )
            }
        case .gallery:
            // Turned back to the card mid-way: the tab goes.
            if isShowingGallery {
                if setMessagesOpen(false, motion: .placed, cause: .late(ticket, door: zoomDoor ?? "messagesOpenEnded.gallery")) {
                    surface.view.isHidden = true
                }
                setChromeHiddenForGallery(false, animated: false)
            } else {
                view.bringSubviewToFront(surface.view)
                setChromeHiddenForGallery(true, animated: false)
            }
            if let tab {
                MessagesEntry.openers[tab.id] = nil
                saveMessagesOpeners()
                if session.tabs.existingTab(tab.id) != nil { closeTab(tab, offer: .undoOnly) }
            }
        }
    }

    /// Keeps the card's picture over the new post tab until its page can take over, never a blank
    /// page (`PictureHold`, the launch picture's rules), so the zoom lands on what stays.
    private func holdMessagesPostPicture(_ cover: UIView, over tab: Tab) {
        cover.frame = webContainer.bounds
        webContainer.addSubview(cover)
        let hold = PictureHold(cover: cover, tab: tab, pool: session.pool, shownAt: .now, arrivedAt: .now)
        launchUI.postHolds.append(hold)
        hold.run(isCurrent: { [weak self] tab in self?.currentTab === tab }) { [weak self, weak cover, weak hold] _ in
            self?.launchUI.postHolds.removeAll { $0 === hold }
            hold?.removeBacking(animated: true)
            guard let cover else { return }
            Motion.animate(Motion.quick, changes: { cover.alpha = 0 }, completion: Motion.ensured(Motion.quickSpring) { cover.removeFromSuperview() })
        }
    }

    /// The post as its card shows it, sized like the page: the card's picture under the strip a
    /// floating bar covers, on the page's ground. The moving page's stand-in until it paints. A
    /// post that opens in Plain's post frame gets the frame's own stand-in (its header, its
    /// ground), so the zoom lands on what stays.
    private func messagesPostPicture(_ image: UIImage?, for tab: Tab, size: CGSize, top: CGFloat) -> UIView {
        if tab.showsPostFrame, let post = tab.postFrame?.post {
            return PostFrameView.standIn(for: post, picture: image, size: size, top: top)
        }
        let picture = UIView(frame: CGRect(origin: .zero, size: size))
        picture.backgroundColor = Palette.surface
        picture.clipsToBounds = true
        if let image, image.size.width > 0 {
            let imageView = UIImageView(image: image)
            imageView.contentMode = .scaleAspectFill
            imageView.frame = CGRect(x: 0, y: top, width: size.width, height: size.width * image.size.height / image.size.width)
            picture.addSubview(imageView)
        }
        return picture
    }

    // MARK: Tab back to card

    /// A post tab on its first page goes back to its conversation.
    func messagesReturnsToConversation(_ tab: Tab) -> Bool {
        MessagesEntry.openers[tab.id] != nil
    }

    /// Back on a post tab's first page: the page zooms back into its card, or fades when the
    /// card is gone (unsent, or the conversation with it: then the list shows).
    func messagesBackToConversation(_ tab: Tab, cause: PaneCause) {
        let state = messagesUI
        guard state.zoom == nil, !isShowingGallery, presentedViewController == nil, tab === currentTab else { return }
        guard let transition = messagesBeginBack(tab) else {
            // No zoom (Messages is beside the page now, or the page could not be pictured): Back
            // still goes, to the conversation the post came from.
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

    /// Puts Messages under the page, at the message, and makes the zoom back (not yet running:
    /// the button runs it, the edge swipe drives it). Nil when it cannot run now.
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
            // After a relaunch: the surface is made for the way back.
            guard let made = makeMessagesController(style: .fullScreen) else { return nil }
            surface = made
            addChild(surface)
            view.addSubview(surface.view)
            surface.didMove(toParent: self)
            state.surface = surface
        }
        // A move of the surface still running (Messages leaving after Done) stops now, and its
        // end with it: Back takes the surface (second round 15: the leave's end hid it after
        // Back had shown it, and Messages ended open with nothing on screen). The bar stays
        // where the move left it: Back's own run takes it from there (Codex r51: a settle
        // snapped it home first).
        if state.surfaceDriver.isRunning || surface.view.layer.animation(forKey: "opacity") != nil {
            state.surfaceGeneration += 1
            _ = state.surfaceDriver.stop()
            surface.view.layer.removeAnimation(forKey: "opacity")
            Self.offsetMessagesSurface(surface.view, by: 0)
            state.surfaceShield.removeFromSuperview()
            // What waited for that move's rest (a card's place) is dropped: Back is the newer
            // intent, and a place opening under its zoom would cover it (Codex r34).
            state.afterSurfaceRest = []
        }
        surface.view.isHidden = false
        surface.view.alpha = 1
        surface.view.transform = .identity
        // Under the page until the zoom lands: not on screen yet for what it reads.
        updateWhichMessagesShows()
        view.insertSubview(surface.view, belowSubview: chromeGlass)
        surface.view.frame = view.bounds
        // The card on screen (the conversation reopens at it): zoom. Gone: the page fades.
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
        // Messages owns the keys from here: the page shrinking away gives them up (Codex r62:
        // Return on its focused link navigated it mid-swipe and turned Back around).
        messagesTakesTheKeys()
        return transition
    }

    /// Whether a back that landed may close `tab`: still on screen, with no page of its own to
    /// go back to, not in Reader.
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
        // `messagesBeginBack` took the keys from the page: whatever the end, once it is settled,
        // a page on screen gets them back (Codex r63: landing wide or on another tab, Messages
        // never covered it, so nothing else would give them back). Not under Messages.
        defer { claimKeyFocusIfFree() }
        // The window may have changed sides while the zoom ran: where Messages shows follows.
        // (Runs last: after the page asked for, below, has had its room.)
        defer { messagesFollowLayout() }
        // A page asked for while the zoom ran (from outside, a link's menu) was the newer
        // intent: Messages does not come up over it (below), and the rest of its room (Full
        // Width, the post viewer) comes through the one door before the layout moves anything.
        defer {
            if let asked {
                givePageItsRoom(for: asked.ask, animated: asked.animated, cause: .late(asked.ticket, door: "messagesBackEnded.pageAsked"))
            }
        }
        switch end {
        case .gallery:
            // The switcher came up meanwhile: it is the screen; Messages steps aside.
            guard !isShowingGallery else {
                if setMessagesOpen(false, motion: .placed, cause: .late(ticket, door: "messagesBackEnded.gallery")) || !isMessagesSurfaceOpen {
                    surface.view.isHidden = true
                }
                setChromeHiddenForGallery(false, animated: false)
                return
            }
            // Messages lands only on the screen Back left. Another tab on screen now (a tab
            // picked, a key, Switch to Window), its tab gone from the window (Codex r50) or a
            // page asked for meanwhile (⌘L included: Messages owns the keys) is the newer
            // intent, whatever door it came by: Messages does not take that screen (second
            // round 13, Codex r48, second round 14: each door found one at a time).
            let landsOnItsTab = tab.map { $0 === currentTab && session.tabs.existingTab($0.id) != nil } ?? false
            if asked != nil || !landsOnItsTab {
                if messagesShowsInPane {
                    // The window widened meanwhile: the full-window card has no place; it goes
                    // as a short swipe's does.
                    if setMessagesOpen(false, motion: .placed, cause: .late(ticket, door: "messagesBackEnded.widened")) || !isMessagesSurfaceOpen {
                        surface.view.isHidden = true
                    }
                    setChromeHiddenForGallery(false, animated: true)
                } else if setMessagesOpen(true, motion: .placed, cause: .late(ticket, door: "messagesBackEnded.leave")) {
                    // Landed in the card, it leaves over the page at once, one move.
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
                // In the card: Messages is the screen now, and the tab goes, unless it changed
                // meanwhile (navigated, Reader): then it stays, under it.
                view.bringSubviewToFront(surface.view)
                // The bar stays out: Messages is the screen.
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
            // Back on the page (the swipe let go short): Messages leaves and the bar returns.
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
        // No zoom from the full site: Back shows the frame first (`postBackToConversation`).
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

    /// Written off the main thread: the encoding is not the main thread's work.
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
                // A long-lived store never grows without bound: closed tabs' entries are few and
                // small, and past this many the store starts over.
                guard pairs.count <= 200 else { return [:] }
                for (key, opener) in pairs { if let id = UUID(uuidString: key) { openers[id] = opener } }
                return openers
            }.value
            // What this launch already recorded wins.
            MessagesEntry.openers.merge(stored) { current, _ in current }
            // A restored post tab's Back now goes to its conversation.
            self?.updateButtons()
        }
    }

    // MARK: The page sheet

    /// The Messages chip, first among the app's places: for everyone, in every mode. Unread
    /// shows as a second line ("2 new"), the same count as the red dots on the pill's glyph and
    /// More, and the start screen's badge (`MessagesUnreadWatch`).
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

    /// Send in Plain: the page as a card to a conversation, with an explicit Send. Shows on a
    /// regular page once there is someone to send to (`ControlRules.sendInPlain`).
    func sendInPlainMenuItem(_ rules: ControlRules) -> UIAction? {
        guard rules.sendInPlain, let model = messagesModel, !model.conversations.isEmpty else { return nil }
        let action = UIAction(title: String(localized: "Send in Plain"), image: UIImage(systemName: "paperplane")) { [weak self] _ in
            self?.showSendInPlain(source: "row")
        }
        action.accessibilityIdentifier = "menu.sendInPlain"
        return action
    }

    /// Send in Messages for a card made elsewhere (a Site Comment): the same sheet, with that
    /// card, over `presenter`. Site Comments' `sendInMessages` hook.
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

    /// Send in Plain's line, once the messages have left (or could not): "Sent" is never said
    /// for a message still on this phone.
    func confirmSends(_ sent: [ChatSend]) {
        guard let model = messagesModel, let first = sent.first else { return }
        // Each chat's thread stays loaded while its message is watched.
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
                // Held until the other side accepts: it has not reached them.
                line = String(localized: "Waiting for \(held.name) to accept")
                haptic = nil
            } else if states.contains(where: { $0 == nil || $0 == .sending }) {
                line = sent.count == 1 ? String(localized: "Waiting to send to \(first.name)") : String(localized: "Waiting to send")
                haptic = nil
            } else {
                line = sent.count == 1 ? String(localized: "Sent to \(first.name)") : String(localized: "Sent to \(sent.count) chats")
            }
            self.showToastWhenFree(isFailure: unsent != nil) { [weak self] in self?.showSendOutcome(line, haptic: haptic, unsent: unsent) }
        }
    }

    /// What became of a send. One that failed waits in its chat, with Try Again: Show opens it.
    private func showSendOutcome(_ line: String, haptic: Haptic?, unsent: UUID?) {
        tabsUI.toast.show(line, button: unsent == nil ? nil : String(localized: "Show"), haptic: haptic) { [weak self] in
            self?.showMessages(opening: unsent, cause: .user)
        }
    }

    /// The Passport and Site Comments meet Messages here, once per window, when the app gave a
    /// service: the Passport behind the chip while signed out, its friends and requests screens
    /// behind the list's rows, a conversation it opens, and Site Comments' Send in Messages. A hook the app already set is left alone.
    private func connectPassport() {
        guard MessagesEntry.designScenario == nil, let service = MessagesEntry.service else { return }
        if !PassportHost.shared.isInstalled { installPassport(messages: service) }
        let passport: (UIViewController) -> Void = { _ in _ = PassportHost.shared.present() }
        if MessagesEntry.showPassport == nil { MessagesEntry.showPassport = passport }
        if MessagesEntry.startFresh == nil { MessagesEntry.startFresh = { _ in PassportHost.shared.present()?.askStartFresh() } }
        if MessagesEntry.useAnotherDevice == nil { MessagesEntry.useAnotherDevice = { _ in PassportHost.shared.present()?.showJoinCode() } }
        if MessagesEntry.scanJoinCode == nil { MessagesEntry.scanJoinCode = { _ in PassportHost.shared.present()?.scanJoinCode() } }
        // Each row opens the screen it names, not the Passport's home (review M27).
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

    /// The Send in Plain sheet for the page on screen.
    func showSendInPlain(source: String) {
        guard let model = messagesModel, let url = pageAddress, presentedViewController == nil else { return }
        Signposts.signposter.emitEvent(Signposts.messagesSendPage, "\(source)")
        let title = currentTab?.title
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

/// The conversation as the card zoom's source: the gallery's requirements, answered by Messages
/// (`TabGalleryUI.CardZoomSource`).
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

    /// The card's picture has no edge of its own.
    func thumbnailBorder(for id: UUID) -> (width: CGFloat, color: CGColor?) { (0, nil) }
    func setTransitionEdgeHidden(for id: UUID?) {}

    /// The history zooms as one surface with the card; the header and the composer fade. The
    /// paper ground stays, so the zoomed history never runs under the status bar.
    var transitionContent: [UIView] { controller.postTransitionContent }

    func setTransitionLock(_ locked: Bool) {
        controller.setPostLocked(locked)
    }

    /// A conversation has no title rows over its cards, no backdrop and no card shadow.
    func setHeaderFade(_ fade: CGFloat) {}
    func setBackdropFade(_ fade: CGFloat) {}
    func setTransitionShadowFade(_ fade: CGFloat, for id: UUID) {}
    func endTransitionShadowFade(for id: UUID) {}
    func stopTransitionFades() {}

    /// Its header and composer are on screen already, or cost nothing to draw.
    func setControlsHeld(_ held: Bool) {}

    /// Cards never overlap here.
    var transitionStacksCards: Bool { false }
    var transitionHost: UIView { controller.postHost }
    var transitionCardWidth: CGFloat { controller.postCardWidth }
    func holdLaterCards(above id: UUID, in clip: UIView) -> [UIView] { [] }
    func returnHeldCards() {}
}

/// Messages as the side pane's fourth section, beside Reader, Find and History.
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

    /// Messages' interface, once its model is here. A section shown before the service (the pane
    /// open at a cold launch, on Messages) is empty for the moment until it arrives, then fills
    /// with a crossfade (`SidePaneController.messagesDidArrive`).
    func attachIfNeeded() {
        guard isViewLoaded, messages == nil, let messages = browser?.makeMessagesController(style: .pane) else { return }
        // Until the window says that it shows.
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

/// The shield over Messages while it arrives (`MessagesShellState.surfaceShield`): it takes
/// every touch but those on Messages' own Done, which turns the arrival around.
///
/// The surface rises by a presentation-only offset (`offsetMessagesSurface`): UIKit hit-tests
/// Messages at its resting place, so Done's real target sits where the finger cannot see it.
/// The shield takes every touch itself, and a tap on Done where it is on screen this frame
/// fires Done (codex review, 2026-12-10: a hole at Done's resting place swallowed the visible
/// Done and let a tap on the empty top fire it early). A press on Done that is still down when
/// Messages comes to rest ends on Done: the shield lets new touches through and leaves when
/// that finger lifts (`leave`).
final class MessagesSurfaceShield: UIView {
    /// The press that went down on Done where it was drawn: its touch, where, and Done.
    private var pressed: (touch: ObjectIdentifier, at: CGPoint, done: UIControl)?
    /// Messages is at rest: new touches pass through, and the shield goes when `pressed` ends.
    private var isLeaving = false

    /// The surface it covers. In a UI test's launch only (Debug, `TestIsolation`), its
    /// accessibility value says `arriving` while the shield takes touches and `settled` once taps
    /// reach Messages, a signal the test waits for before it taps (lead, 2026-12-16: never a lost
    /// tap and a retap, never a fixed wait). Never otherwise: VoiceOver would read it.
    private weak var covered: UIView?

    private static var saysArrival: Bool {
        #if DEBUG
        TestIsolation.isActive
        #else
        false
        #endif
    }

    /// Messages arrives (again): the shield takes every touch.
    func arrive(over surface: UIView) {
        isLeaving = false
        lastAway = .infinity
        covered = surface
        if Self.saysArrival { surface.accessibilityValue = "arriving" }
    }

    /// Taps reach Messages from now on.
    private func settle() {
        if Self.saysArrival { covered?.accessibilityValue = "settled" }
    }

    /// How far from its place Messages was last drawn while it arrives.
    private var lastAway = CGFloat.infinity

    /// A frame of the arrival, `away` points from its place: within 1 pt and coming in (never
    /// still moving out, as a reopen right after a close does at first, its spring keeping the
    /// close's speed: Codex, 2026-12-16), Messages looks still and is hit-tested where it is
    /// drawn, so the shield goes.
    func drawn(away: CGFloat) {
        defer { lastAway = away }
        // Coming in means a real earlier frame farther out: never the first frame of an arrival
        // (a reopen right after a close keeps the close's outward speed for a few frames: Codex).
        guard superview != nil, !isLeaving, away < 1, lastAway.isFinite, away <= lastAway else { return }
        leave()
    }

    /// Messages came to rest (or within 1 pt of it): the shield goes now, or once the press on
    /// Done lifts. Closing Messages removes it at once (`removeFromSuperview`), the press with it.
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

    /// A finger down at `point` (the shield's own coordinates, as touches come): held when it
    /// is on Done as drawn.
    @discardableResult
    private func press(_ touch: AnyObject, at point: CGPoint) -> Bool {
        guard pressed == nil, !isLeaving, let done = doneHit(at: point) else { return false }
        pressed = (ObjectIdentifier(touch), point, done)
        done.isHighlighted = true
        return true
    }

    /// The finger lifts: Done fires when it was held and did not travel (a tap, not a drag).
    @discardableResult
    private func lift(_ touch: AnyObject, at point: CGPoint) -> Bool {
        guard let held = pressed, held.touch == ObjectIdentifier(touch) else { return false }
        // The shield first (it may be leaving), then Done: closing Messages finds it gone.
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

    /// Done, when `point` (in the shield's own coordinates, as touches come) is on it as drawn.
    private func doneHit(at point: CGPoint) -> UIControl? {
        guard let done = visibleDone(),
              Self.onScreenRect(of: done, in: self).insetBy(dx: -Spacing.s, dy: -Spacing.s).contains(point) else { return nil }
        return done
    }

    #if DEBUG
    /// The tap script's finger (`D`, `H`, `U`): a stand-in for a `UITouch`, through the same
    /// press and lift.
    private let debugFinger = NSObject()
    private var debugSpot: CGPoint?

    /// The tap script's `D`: a finger where Done will rest, then one where it is drawn this
    /// frame, both routed by the window as touches are, each pressed and lifted. "fired" when
    /// the window gives both to the shield, the resting spot holds nothing and the drawn spot
    /// fires Done; else the step that failed ("atRest": the two spots overlap, too late in the
    /// rise to tell them apart). Under Reduce Motion Messages fades in place, so only the drawn
    /// spot is tapped: "firedInPlace".
    func debugTapDone() -> String {
        let down = debugPressDone(checkingRest: true)
        guard down == "held" || down == "heldInPlace" else { return down }
        let up = debugLiftDone()
        guard up == "fired" else { return up }
        return down == "held" ? "fired" : "firedInPlace"
    }

    /// Done is drawn wholly inside the window this frame (the tap script's `D` waits for it).
    func debugDoneIsOnScreen() -> Bool {
        guard let window, let done = visibleDone() else { return false }
        let drawn = convert(Self.onScreenRect(of: done, in: self), to: window)
        return window.bounds.contains(drawn)
    }

    /// The tap script's `H`: a finger down on Done where it is drawn, held. "held", or the
    /// step that failed. `checkingRest`: first a press where Done will rest must hold nothing.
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

    /// The tap script's `U`: the held finger lifts where it went down. "firedAfterRest" when
    /// Messages had come to rest under it (the shield was leaving), "fired" while it still
    /// arrived, "lost" when nothing was held any more.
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

    /// `view`'s rect as drawn this frame (the presentation tree, the rise's offset included), in
    /// `space`'s own coordinates (the model tree, where touches are reported).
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

/// Tracks the receiving window and side-pane ticket for a notification tap from receipt
/// (synchronously before any async push-thread lookup or cold-launch window creation; B2).
///
/// - When a browser already exists at receipt (`frontBrowser != nil`), the pending target binds
///   immediately to that browser and its current ticket, storing `hadBrowserAtReceipt = true` by
///   value so later deallocation of that browser never flips the flag to false.
/// - When no browser exists at receipt (`frontBrowser == nil`), `hadBrowserAtReceipt = false` is
///   stored by value and the target is registered as unbound. The first browser that calls
///   `registerBrowser(_:)` binds every waiting unbound target to `(browser,
///   browser.sidePaneTicket())` immediately (its initial ticket, before any user input),
///   independently of whether push-thread lookup has finished.
/// - Delivery never captures a fresh ticket after lookup.
@MainActor
public final class NotificationTargetBinder {
    @MainActor
    public final class PendingTarget {
        /// Whether a browser window already existed when the notification arrived (stored by value).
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
            /// Target bound to `frontBrowser`: open with the captured ticket (never a fresh one).
            case open(ticket: IntentGate.Ticket)
            /// Target never bound to a browser, or bound to another/released browser: drop only the
            /// pane effect and route content to `contentBrowser` (`frontBrowser`, matching dev; C4).
            case dropPane(door: StaticString, contentBrowser: BrowserViewController?)
        }

        /// Resolves how to deliver to `frontBrowser`, never minting a fresh ticket after lookup (B2).
        /// When unbound or targeting another/released window, drops only the pane effect and routes
        /// content to `frontBrowser` to match dev's window choice (C4).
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

    /// Registers a pending notification target synchronously at receipt.
    public func begin(frontBrowser: BrowserViewController?) -> PendingTarget {
        let target = PendingTarget(browser: frontBrowser, ticket: frontBrowser?.sidePaneTicket())
        if !target.wasBound {
            unbound.removeAll { $0.value == nil }
            unbound.append(WeakTarget(value: target))
        }
        return target
    }

    /// Registers a pending target already captured on `browser` with `ticket` (a URL link received
    /// by `SceneDelegate` whose side-pane ticket was captured at receipt).
    public func begin(browser: BrowserViewController, ticket: IntentGate.Ticket) -> PendingTarget {
        PendingTarget(browser: browser, ticket: ticket)
    }

    /// Binds every waiting unbound cold-launch notification target to `browser`'s initial ticket
    /// when that browser registers, before any user input arrives (B2).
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

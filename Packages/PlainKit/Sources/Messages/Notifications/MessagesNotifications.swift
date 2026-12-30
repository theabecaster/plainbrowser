#if os(iOS)
import BrowserCore
import Foundation
import MessagesCore
import Observation
import PerfSignposts
import PlainShared
#if canImport(UIKit)
import UIKit
#endif
import UserNotifications

/// The app's side of Messages' notifications: the device token, the inline reply, taps on rows,
/// what shows while Plain is active, and clearing rows and the badge as the user reads.
///
/// The app target owns `UIApplication`: it passes `registerForRemoteNotifications` in and forwards
/// the token to `didRegister(token:)`.
@MainActor
public final class MessagesNotifications: NSObject, UNUserNotificationCenterDelegate {
    public private(set) static var current: MessagesNotifications?
    /// A token that arrived before `install`.
    private static var earlyToken: Data?

    let service: MessagesService
    private let secrets: (any SecretStore)?
    private let environment: MessagesSharedEnvironment?
    private let outbox: (any HandoffOutbox)?
    private var importing = false
    private var importAgain = false
    private var activeObserver: (any NSObjectProtocol)?
    private let registerForRemote: @MainActor () -> Void
    private let keepAlive: @MainActor () -> (@MainActor () -> Void)
    private let open: @MainActor (_ conversationID: String) -> Void
    private let openRequests: @MainActor () -> Void
    /// Nil: a tap on a mention row opens the chat, as any row.
    private let openCommentMention: (@MainActor (CommentMentionTap, String?) -> Void)?
    private let openNotices: @MainActor () -> Void
    private let openSite: @MainActor (_ host: String) -> Void
    private let siteUpdated: @MainActor () -> Void
    private let accountUpdated: @MainActor () -> Void
    /// Runs when a tap is handled, before any async lookup, to capture the receiving window;
    /// returns the delivery closure.
    private let prepareOpen: (@MainActor () -> (@MainActor (_ conversationID: String) -> Void))?
    private let prepareOpenRequests: (@MainActor () -> (@MainActor () -> Void))?
    /// Resolves a push thread ref to its conversation id.
    private let resolveThread: @MainActor (String) async -> String?
    private var center: UNUserNotificationCenter { .current() }
    private let badgeCenter: any BadgeCenter
    private var token: Data?
    private var registeredFor: String?
    private var asked = false
    private var lastUnread: [String: Int] = [:]
    /// Chats read while the engine had not caught up: their rows wait (`NotificationRows.cleared`).
    private var readOwed: Set<String> = []
    /// What each chat hid at the last sweep, in memory only: a launch sweeps once anyway.
    private var sweptListed: [ID16: NotificationRows.Hiding]?
    private var sweptAhead: [ID16: NotificationRows.Hiding]?
    private var sweeping = false
    private var sweepAgain = false
    /// The incoming requests' askers the request rows were last cleared against.
    private var clearedRequests: Set<String>?
    /// Nil in delegate tests.
    let effectsRunner: CountdownEffectsRunner?
    private var wasSignedInForCountdowns = false
    private var lastCountdownAccountTag: String?
    private var timeObserver: (any NSObjectProtocol)?
    /// The message at a place in a chat, for a push the extension could not open.
    lazy var pushedMessage: @MainActor (_ conversation: String, _ seq: UInt64) async -> PushedMessage = { [service] in
        await service.pushedMessage(conversationID: $0, seq: $1)
    }
    lazy var clearRows: @MainActor ([String]) -> Void = { [weak self] in self?.clear(conversations: $0) }
    /// Shows a push that came while Plain is in front in the app's own card; set by the app once a
    /// window can.
    public var showInApp: (@MainActor (InAppNotice) -> Void)?
    /// Plain's notifications off, and Show Previews: Never, in the Settings app.
    var alertSettings: @MainActor () async -> (alertsOff: Bool, previewsOff: Bool) = {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return (settings.alertSetting == .disabled, settings.showPreviewsSetting == .never)
    }
    /// The pushes in the order they came, and the last one shown for each card: one that had to
    /// wait for its message never takes the place of a newer one.
    private var inAppPushes = 0
    private var inAppShown: [String: Int] = [:]
    /// By chat, the push whose message was read or unsent while its notice waited or showed.
    private var inAppOver: [String: InAppPush] = [:]
    /// The notice last asked about: one that shows is asked about four times a second.
    private var inAppAsked: (push: InAppPush, at: ContinuousClock.Instant)?
    /// When Plain last came to the front: a push from before it is the unread mark's.
    private var activeSince = Date.distantPast

    /// - Parameters:
    ///   - secrets: the shared Keychain store; nil in a fixtures run, which then clears nothing.
    ///   - environment: nil in a fixtures run, which then imports nothing.
    ///   - outbox: nil sends the Share extension's records through `MessagesService.send`.
    ///   - keepAlive: begins a background task for an inline reply's send and returns its end.
    ///   - openRequests: shows the friend requests, in Add Friends.
    ///   - accountUpdated: the account update arrived while Plain is in front: read Notices again.
    ///   - siteUpdated: a site claim's push arrived while Plain is in front.
    @discardableResult
    public static func install(
        service: MessagesService, secrets: (any SecretStore)?, environment: MessagesSharedEnvironment?,
        outbox: (any HandoffOutbox)? = nil,
        registerForRemote: @escaping @MainActor () -> Void,
        keepAlive: @escaping @MainActor () -> (@MainActor () -> Void) = { {} },
        open: @escaping @MainActor (_ conversationID: String) -> Void,
        openRequests: @escaping @MainActor () -> Void = {},
        openCommentMention: (@MainActor (CommentMentionTap, String?) -> Void)? = nil,
        openNotices: @escaping @MainActor () -> Void = {},
        accountUpdated: @escaping @MainActor () -> Void = {},
        openSite: @escaping @MainActor (_ host: String) -> Void = { _ in },
        siteUpdated: @escaping @MainActor () -> Void = {},
        prepareOpen: (@MainActor () -> (@MainActor (_ conversationID: String) -> Void))? = nil,
        prepareOpenRequests: (@MainActor () -> (@MainActor () -> Void))? = nil,
        effectsRunner: CountdownEffectsRunner? = nil
    ) -> MessagesNotifications {
        let n = MessagesNotifications(
            service: service, secrets: secrets, environment: environment, outbox: outbox, registerForRemote: registerForRemote,
            keepAlive: keepAlive, open: open, openRequests: openRequests, openCommentMention: openCommentMention,
            openNotices: openNotices, accountUpdated: accountUpdated, openSite: openSite, siteUpdated: siteUpdated,
            prepareOpen: prepareOpen, prepareOpenRequests: prepareOpenRequests,
            effectsRunner: effectsRunner
        )
        current = n
        // An isolated test run never asks for permission, registers a token, or touches the owner's
        // badge and delivered notifications.
        guard !TestIsolation.isActive else { return n }
        n.center.delegate = n
        n.center.setNotificationCategories(Set([category, commentMentionCategory, requestCategory] + CountdownNotifications.categories))
        n.token = earlyToken
        n.observe()
        n.watchHandoff()
        n.watchSnapshot()
        // By name: this engine target does not import UIKit.
        n.activeObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationDidBecomeActiveNotification"), object: nil, queue: .main
        ) { _ in
            Task { @MainActor in MessagesNotifications.current?.appBecameActive() }
        }
        // A time change moves the App Group offset, Live Activity stale dates and pending
        // reminders.
        n.timeObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationSignificantTimeChangeNotification"), object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                MessagesNotifications.current?.handleTimeChange()
                // Open chats convert their countdowns' ends again.
                MessagesNotifications.current?.service.reloadOpenThreads()
            }
        }
        return n
    }

    /// Internal for the delegate tests; the app uses `install`.
    init(
        service: MessagesService, secrets: (any SecretStore)?, environment: MessagesSharedEnvironment?,
        outbox: (any HandoffOutbox)?, registerForRemote: @escaping @MainActor () -> Void,
        keepAlive: @escaping @MainActor () -> (@MainActor () -> Void), open: @escaping @MainActor (String) -> Void,
        openRequests: @escaping @MainActor () -> Void = {},
        openCommentMention: (@MainActor (CommentMentionTap, String?) -> Void)? = nil,
        openNotices: @escaping @MainActor () -> Void = {},
        accountUpdated: @escaping @MainActor () -> Void = {},
        openSite: @escaping @MainActor (_ host: String) -> Void = { _ in },
        siteUpdated: @escaping @MainActor () -> Void = {},
        prepareOpen: (@MainActor () -> (@MainActor (_ conversationID: String) -> Void))? = nil,
        prepareOpenRequests: (@MainActor () -> (@MainActor () -> Void))? = nil,
        resolveThread: (@MainActor (String) async -> String?)? = nil,
        badgeCenter: any BadgeCenter = SystemBadgeCenter(),
        effectsRunner: CountdownEffectsRunner? = nil
    ) {
        self.openCommentMention = openCommentMention
        self.openNotices = openNotices
        self.accountUpdated = accountUpdated
        self.openSite = openSite
        self.siteUpdated = siteUpdated
        self.badgeCenter = badgeCenter
        self.effectsRunner = effectsRunner
        self.service = service
        self.secrets = secrets
        self.environment = environment
        self.outbox = outbox
        self.registerForRemote = registerForRemote
        self.keepAlive = keepAlive
        self.open = open
        self.openRequests = openRequests
        self.prepareOpen = prepareOpen
        self.prepareOpenRequests = prepareOpenRequests
        self.resolveThread = resolveThread ?? { [service] thread in await service.conversationID(forPushThread: thread) }
        super.init()
    }

    /// Safe before `install`.
    public static func didRegister(token: Data) {
        if let current { current.didRegister(token: token) } else { earlyToken = token }
    }

    /// One action, Reply, and "New message" under hidden previews.
    static var category: UNNotificationCategory {
        UNNotificationCategory(
            identifier: NotificationChoices.category,
            actions: [
                UNTextInputNotificationAction(
                    identifier: NotificationChoices.replyAction, title: String(localized: "Reply"), options: [],
                    textInputButtonTitle: String(localized: "Send"), textInputPlaceholder: String(localized: "Message", comment: "Placeholder of a message field (a noun)")
                ),
            ],
            intentIdentifiers: ["INSendMessageIntent"],
            hiddenPreviewsBodyPlaceholder: NotificationChoices.genericBody,
            options: []
        )
    }

    /// A mention card's row. No actions: a Reply under "Mentioned you on …" would read as a public
    /// reply.
    static var commentMentionCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: NotificationChoices.commentMentionCategory, actions: [], intentIdentifiers: ["INSendMessageIntent"],
            hiddenPreviewsBodyPlaceholder: NotificationChoices.genericBody, options: []
        )
    }

    /// A friend request's row: no actions.
    static var requestCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: NotificationChoices.requestCategory, actions: [], intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: NotificationChoices.requestGenericBody, options: []
        )
    }

    // MARK: The Share extension's records

    /// Sends what the Share extension queued to the outbox. Call when the app becomes active; also
    /// runs when Messages becomes ready and when the extension says it wrote a record. When not
    /// ready it only prunes expired records.
    public func importHandoff() {
        guard let environment, service.account != .loading, !service.isSignOutQuarantined else { return }
        if importing {
            importAgain = true
            return
        }
        importing = true
        Task {
            repeat {
                importAgain = false
                await service.importHandoff(environment: environment, outbox: outbox)
            } while importAgain
            importing = false
        }
    }

    private func watchHandoff() {
        guard let environment else { return }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in Task { @MainActor in MessagesNotifications.current?.importHandoff() } },
            environment.handoffNotification as CFString, nil, .deliverImmediately
        )
    }

    /// Sweeps after each snapshot the engine writes, whatever the list said: a row the extension
    /// delivered from the file before it goes too.
    private func watchSnapshot() {
        guard let environment else { return }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), nil,
            { _, _, _, _, _ in Task { @MainActor in MessagesNotifications.current?.sweepHidden() } },
            environment.trustNotification as CFString, nil, .deliverImmediately
        )
    }

    // MARK: Following the service

    /// Re-runs on every change of the account, the conversations or the unread count.
    private func observe() {
        withObservationTracking {
            apply()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    func apply() {
        let account = service.account.account
        let ready: Bool = if case .ready = service.account { true } else { false }
        followReads(clears: ready && account != nil)

        if ready, let account {
            if !asked {
                asked = true
                registerIfAuthorized()
            }
            sendToken(for: account.id)
            importHandoff()
            followHiding()
            reconcileRequests()
            if !wasSignedInForCountdowns {
                wasSignedInForCountdowns = true
                Task { [weak self] in
                    guard let self else { return }
                    if let tag = await self.service.countdownAccountTag() {
                        self.lastCountdownAccountTag = tag
                    }
                }
                reconcileCountdowns()
            }
        }
        let badge = NotificationBadge.rule(
            account: service.account, connection: service.connection, unread: service.unreadCount,
            signOutQuarantined: service.isSignOutQuarantined
        )
        if badge == .clear {
            // No account here any more: the next sign-in registers its token again.
            asked = false
            registeredFor = nil
            clearedRequests = nil
            readOwed = []
            if wasSignedInForCountdowns {
                wasSignedInForCountdowns = false
                let tag = lastCountdownAccountTag
                lastCountdownAccountTag = nil
                clearCountdowns(accountTag: tag)
            }
        }
        applyBadge(badge)
    }

    func applyBadge(_ badge: NotificationBadge) {
        switch badge {
        case .leave:
            break
        case .set(let count):
            badgeCenter.setBadge(count)
        case .clear:
            badgeCenter.setBadge(0)
            badgeCenter.removeAllRows()
        }
    }

    /// With no account here, clears again at each return to Plain: a push sent before the server
    /// learned of the sign-out may have badged the icon and left a row.
    func clearIfSignedOut() {
        let badge = NotificationBadge.rule(
            account: service.account, connection: service.connection, unread: service.unreadCount,
            signOutQuarantined: service.isSignOutQuarantined
        )
        if badge == .clear {
            applyBadge(.clear)
            let tag = lastCountdownAccountTag
            lastCountdownAccountTag = nil
            clearCountdowns(accountTag: tag)
        }
    }

    /// Asks iOS for the device token when notifications are allowed, and never prompts. Runs when
    /// Messages becomes ready, each time Plain becomes active (a grant made in the Settings app)
    /// and after the Passport's prompt.
    public func registerIfAuthorized() {
        guard !TestIsolation.isActive, case .ready = service.account else { return }
        Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional || status == .ephemeral else { return }
            registerForRemote()
        }
    }

    /// Observed here; nothing needs to call it.
    public func appBecameActive() {
        guard !TestIsolation.isActive else { return }
        activeSince = Date()
        clearIfSignedOut()
        registerIfAuthorized()
        importHandoff()
        // Rows the extension delivered after the last sweep, from a snapshot written just before
        // it.
        sweepHidden()
        // A request row delivered while Plain was away, after its request was answered, goes now.
        clearedRequests = nil
        reconcileRequests()
        // Clears `startRefused` too.
        if let runner = effectsRunner {
            Task { await runner.handleForeground() }
        }
    }

    /// `force`: routes as a time change.
    func reconcileCountdowns(force: Bool = false) {
        guard !TestIsolation.isActive, let runner = effectsRunner else { return }
        Task {
            if force {
                await runner.handleTimeChange()
            } else {
                await runner.handleReady()
            }
        }
    }

    func handleTimeChange() {
        guard !TestIsolation.isActive, let runner = effectsRunner else { return }
        Task { await runner.handleTimeChange() }
    }

    func clearCountdowns(accountTag: String? = nil) {
        guard !TestIsolation.isActive, let runner = effectsRunner else { return }
        Task {
            if let accountTag, !accountTag.isEmpty {
                await runner.handleSignOut(accountTag: accountTag)
            } else {
                await runner.schedulePass()
            }
        }
    }

    private func didRegister(token: Data) {
        self.token = token
        if case .ready(let account) = service.account { sendToken(for: account.id) }
    }

    /// Hands the token over once per account and token.
    private func sendToken(for account: String) {
        guard let token else { return }
        let key = account + ":" + token.base64EncodedString()
        guard registeredFor != key else { return }
        registeredFor = key
        service.registerPushToken(token, sandbox: PushEnvironment.isSandbox())
    }

    // MARK: Clearing

    /// Sweeps when what a chat hides changed: at the tap, ahead of the store, and again when the
    /// published list shows it, which comes after the extension's snapshot was written
    /// (`MessagesEngine` writes it before it publishes the list).
    private func followHiding() {
        let (listed, ahead) = hidingNow()
        guard listed != sweptListed || ahead != sweptAhead else { return }
        sweepHidden()
    }

    /// Each chat's hiding: as the published list says, and with this device's changes the list may
    /// not show yet.
    private func hidingNow() -> (listed: [ID16: NotificationRows.Hiding], ahead: [ID16: NotificationRows.Hiding]) {
        var listed: [ID16: NotificationRows.Hiding] = [:]
        for c in service.conversations {
            guard let id = ID16(uuidString: c.id.lowercased()) else { continue }
            listed[id] = NotificationRows.Hiding(media: c.hidesMedia, marks: Set(c.hiddenMessageIDs.compactMap { ID16(uuidString: $0.lowercased()) }))
        }
        var ahead = listed
        for (id, on) in service.hidesMediaAhead where on {
            guard let c = ID16(uuidString: id.lowercased()) else { continue }
            ahead[c, default: .init(media: false, marks: [])].media = true
        }
        for (message, change) in service.hiddenAhead where change.hidden {
            guard let c = ID16(uuidString: change.conversationID.lowercased()), let m = ID16(uuidString: message.lowercased()) else { continue }
            var hiding = ahead[c] ?? .init(media: false, marks: [])
            hiding = .init(media: hiding.media, marks: hiding.marks.union([m]), marked: true)
            ahead[c] = hiding
        }
        return (listed, ahead)
    }

    /// Removes every delivered row that shows what its chat hides now
    /// (`NotificationRows.revealing`). One sweep at a time; a change meanwhile runs it once more. A
    /// row the extension delivers after this goes at the next one.
    private func sweepHidden() {
        guard !TestIsolation.isActive else { return }
        guard !sweeping else {
            sweepAgain = true
            return
        }
        let (listed, ahead) = hidingNow()
        sweptListed = listed
        sweptAhead = ahead
        guard ahead.values.contains(where: \.any) else { return }
        sweeping = true
        Task.detached(priority: .utility) {
            let center = UNUserNotificationCenter.current()
            let gone = NotificationRows.revealing(await center.deliveredNotifications().compactMap(NotificationPresenter.shown), chats: ahead)
            if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: gone) }
            await self.swept()
        }
    }

    /// Read here: a conversation whose unread count this process saw go to zero. A count that was
    /// never above zero says nothing: the app may not have fetched yet what a push showed.
    func followReads(clears: Bool) {
        let counts = Dictionary(service.conversations.map { ($0.id, $0.unreadCount) }, uniquingKeysWith: { a, _ in a })
        let read = counts.filter { $0.value == 0 && (lastUnread[$0.key] ?? 0) > 0 }.map(\.key)
        lastUnread = counts
        guard clears else { return }
        clearRows(NotificationRows.cleared(
            read: read, owed: &readOwed, unread: counts, connected: service.connection == .connected, isVisible: service.isVisible
        ))
    }

    private func swept() {
        sweeping = false
        guard sweepAgain else { return }
        sweepAgain = false
        sweepHidden()
    }

    /// Removes the delivered rows of these conversations. A row's thread is the conversation's push
    /// ref, recomputed here.
    private func clear(conversations ids: [String]) {
        guard let secrets, !ids.isEmpty else { return }
        // A row that arrives while this runs is a newer, unread message and stays.
        let readAt = Date()
        Task.detached(priority: .utility) {
            let center = UNUserNotificationCenter.current()
            guard let secret = try? secrets.read(.pushSecret) else { return }
            let threads = Set(ids.compactMap(ID16.init(uuidString:)).map { PushRef.ref(pushSecret: secret, conversation: $0) })
            let delivered = await center.deliveredNotifications()
            let gone = delivered.filter { threads.contains($0.request.content.threadIdentifier) && $0.date <= readAt }
                .map(\.request.identifier)
            if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: gone) }
        }
    }

    /// Request rows go once their request is answered, here or on another device: judged only once
    /// the engine has caught up, so a list still loading never clears a row.
    private func reconcileRequests() {
        guard case .ready = service.account, service.connection == .connected else { return }
        let asking = Set(service.requests.filter { $0.direction == .incoming }.map { $0.from.id.lowercased() })
        guard asking != clearedRequests else { return }
        clearedRequests = asking
        clearRequests(keeping: asking)
    }

    /// Removes the request rows whose asker is not among `asking`. A row the extension could not
    /// open names no asker; it goes once nothing waits.
    private func clearRequests(keeping asking: Set<String>) {
        let readAt = Date()
        Task.detached(priority: .utility) {
            let center = UNUserNotificationCenter.current()
            let gone = await center.deliveredNotifications().filter { n in
                let content = n.request.content
                guard content.categoryIdentifier == NotificationChoices.requestCategory, n.date <= readAt else { return false }
                return NotificationRows.requestAnswered(
                    requester: content.userInfo[NotificationChoices.requesterKey] as? String, asking: asking
                )
            }.map(\.request.identifier)
            if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: gone) }
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    // Both methods are the completion-handler forms, never `async` ones. The compiler calls an
    // `async` method's completion handler where the method ends: off the main thread for a
    // `nonisolated` one, and UIKit's handler for a response raises
    // (NSInternalInconsistencyException) there, which crashes every tap on a notification. A
    // main-actor `async` one does not compile: the system's objects are not Sendable. So
    // `didReceive` retains the response into a main-actor task, reads what it needs there (UIKit's
    // `targetScene` included), and each method calls its handler once on the main actor.

    /// While Plain is active the system presents nothing. Plain's own card shows the push
    /// (`InAppNoticeRules`); the account update is read into Notices (`presented`).
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let content = notification.request.content
        let isAccountUpdate = NotificationChoices.isAccountUpdate(category: content.categoryIdentifier, userInfo: content.userInfo)
        let site = Self.site(category: content.categoryIdentifier, userInfo: content.userInfo)
        nonisolated(unsafe) let done = completionHandler
        // The one exception: the reminder at zero shows while Plain is active, since Plain is often
        // open on a page.
        let reminder = notification.request.identifier.hasPrefix(CountdownNotifications.reminderPrefix)
        let chat = content.userInfo[NotificationChoices.conversationKey] as? String
        let push = InAppPush(
            identifier: notification.request.identifier, category: content.categoryIdentifier, title: content.title,
            body: content.body, sounds: content.sound != nil, thread: content.threadIdentifier,
            userInfo: content.userInfo, deliveredAt: notification.date
        )
        Task { @MainActor in
            self.presented(isAccountUpdate: isAccountUpdate, site: site)
            defer { self.offerInApp(push) }
            // Not over its own chat on screen: the bubble's "Now" says it there.
            let onScreen = chat.map { self.service.isVisible($0) } ?? false
            done(reminder && !onScreen ? [.banner, .list, .sound] : [])
        }
    }

    /// The account update has Notices read again, so an answer or a ban shows where the person is.
    func presented(isAccountUpdate: Bool, site: String? = nil) {
        if isAccountUpdate { accountUpdated() }
        if site != nil { siteUpdated() }
    }

    /// The site a claim's push names: a push with no category and a `site` that is a thread's key.
    nonisolated static func site(category: String, userInfo: [AnyHashable: Any]) -> String? {
        NotificationChoices.site(category: category, userInfo: userInfo)
    }

    private func offerInApp(_ push: InAppPush) {
        guard let showInApp else { return }
        switch push.kind {
        case .accountUpdate, .reminder, .empty: return
        case .message, .mention, .request, .other: break
        }
        inAppPushes += 1
        let number = inAppPushes
        Task {
            let (alertsOff, previewsOff) = await alertSettings()
            var conversation = push.conversation, message = PushedMessage.missing
            if push.isUnopened {
                conversation = await resolveThread(push.thread)
                // The push can come before the message itself.
                let deadline = ContinuousClock.now + .seconds(FixedChoices.inAppNoticeMessageWait)
                if let id = conversation, let seq = push.seq {
                    message = await pushedMessage(id, seq)
                    while message == .missing, ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(100))
                        message = await pushedMessage(id, seq)
                    }
                }
            }
            // Read last, after every wait: a sign-out, a mute or a hide meanwhile counts.
            let chatID = conversation
            @MainActor func judged(_ message: PushedMessage) -> (InAppNoticeRules.App, InAppNotice?) {
                let app = InAppNoticeRules.App(
                    account: inAppAccount,
                    alertsOff: alertsOff, previewsOff: previewsOff, activeSince: activeSince, conversation: chatID,
                    chat: chatID.flatMap { inAppChat($0) }, message: message,
                    isOnScreen: chatID.map { service.isVisible($0) } ?? false
                )
                return (app, InAppNoticeRules.notice(for: push, app: app))
            }
            let (app, made) = judged(message)
            guard let notice = made, number > inAppShown[notice.key] ?? 0 else {
                return InAppNoticeLog.say("push \(push.logName): DROPPED by the rules or a newer one: \(push.kind), alerts off \(alertsOff), chat \(app.chat != nil), unread \(app.chat?.unread ?? 0), on screen \(app.isOnScreen), account \(app.account != nil), before this return \(push.deliveredAt < app.activeSince)")
            }
            inAppShown[notice.key] = number
            showInApp(notice)
            if push.isUnopened, let id = conversation, let seq = push.seq { await followInApp(notice, in: id, seq: seq, number: number, judged: { judged($0).1 }) }
        }
    }

    /// While a notice whose push could not be opened waits or shows: "New message" gives way to its
    /// message's words once they are here, and it goes once that message is read or unsent.
    private func followInApp(_ notice: InAppNotice, in chat: String, seq: UInt64, number: Int, judged: @MainActor (PushedMessage) -> InAppNotice?) async {
        var awaitsWords = notice.awaitsWords
        let deadline = ContinuousClock.now + .seconds(FixedChoices.inAppNoticeFollowed)
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
            // A newer one of its chat took its place, or it has left the screen.
            guard inAppShown[notice.key] == number else { return }
            if let inAppAsked, inAppAsked.push.isSame(as: notice.push), ContinuousClock.now - inAppAsked.at > .seconds(1) { return }
            let message = await pushedMessage(chat, seq)
            guard inAppShown[notice.key] == number else { return }
            if message == .over {
                inAppOver[notice.key] = notice.push
                return
            }
            guard awaitsWords, case .message = message else { continue }
            awaitsWords = false
            guard var late = judged(message), late.body != notice.body else { continue }
            late.isLate = true
            showInApp?(late)
        }
    }

    private func inAppChat(_ id: String) -> InAppNoticeRules.Chat? {
        guard let c = service.conversations.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else { return nil }
        let hiding = ID16(uuidString: id.lowercased()).flatMap { hidingNow().ahead[$0] } ?? .init(media: c.hidesMedia, marks: [])
        return .init(
            title: c.title, isGroup: c.kind == .group, isMuted: (c.mutedUntil ?? .distantPast) > Date(), unread: c.unreadCount,
            hiding: hiding, isBlocked: c.kind == .dm && c.peer?.isBlocked == true
        )
    }

    private var inAppAccount: String? {
        service.isSignOutQuarantined || !service.account.isReady ? nil : service.account.account?.id
    }

    /// For a card that waits or shows: whether it still may, and still has something to say.
    public func inAppStanding(_ notice: InAppNotice) -> InAppNoticeRules.Standing {
        inAppAsked = (notice.push, .now)
        let standing = InAppNoticeRules.standing(of: notice, account: inAppAccount, chat: notice.conversation.flatMap(inAppChat))
        if standing != .gone, let over = inAppOver[notice.key], over.isSame(as: notice.push) { return .over }
        return standing
    }

    /// Exactly what a tap on its notification does.
    public func open(_ notice: InAppNotice, sceneID: String?) {
        var response = ReceivedResponse(
            category: notice.push.category, conversation: notice.conversation, originAccount: notice.push.originAccount,
            thread: notice.push.thread, action: UNNotificationDefaultActionIdentifier, commentMention: notice.push.commentMention,
            sceneID: sceneID
        )
        response.site = notice.push.site
        Task { await respond(to: response) }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        nonisolated(unsafe) let raw = response
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
            let received = ReceivedResponse(raw)
            await self.respond(to: received)
            done()
        }
    }

    /// What a response says, read from the system's objects (which are not Sendable).
    struct ReceivedResponse: Sendable {
        let category: String
        let conversation: String?
        let originAccount: String?
        let thread: String
        let action: String
        let text: String?
        /// What the extension made the row with.
        var made: NotificationRows.Made?
        /// A countdown's row: its message's client id.
        var message: String?
        var countdownKey: String?
        var senderAccountID: String?
        var accountTag: String?
        var identifier = ""
        let commentMention: CommentMentionTap?
        /// The scene iOS showed for the tap (`targetScene`), when UIKit provided one.
        let sceneID: String?
        /// No category and no `p` (api §12b).
        let isAccountUpdate: Bool
        var site: String?

        init(
            category: String, userInfo: [AnyHashable: Any] = [:], thread: String = "", action: String, text: String? = nil
        ) {
            self.category = category
            conversation = userInfo[NotificationChoices.conversationKey] as? String
            originAccount = userInfo[NotificationChoices.originAccountKey] as? String
            self.thread = thread
            self.action = action
            self.text = text
            made = NotificationRows.Made(userInfo: userInfo)
            message = userInfo[CountdownNotifications.messageKey] as? String
            countdownKey = userInfo[CountdownNotifications.keyKey] as? String
            senderAccountID = userInfo[CountdownNotifications.senderKey] as? String
            accountTag = userInfo[CountdownNotifications.accountTagKey] as? String
            commentMention = NotificationComposer.commentMentionTap(category: category, userInfo: userInfo)
            sceneID = nil
            isAccountUpdate = NotificationChoices.isAccountUpdate(category: category, userInfo: userInfo)
            site = MessagesNotifications.site(category: category, userInfo: userInfo)
        }

        @MainActor
        init(_ response: UNNotificationResponse) {
            let content = response.notification.request.content
            isAccountUpdate = NotificationChoices.isAccountUpdate(category: content.categoryIdentifier, userInfo: content.userInfo)
            site = MessagesNotifications.site(category: content.categoryIdentifier, userInfo: content.userInfo)
            category = content.categoryIdentifier
            conversation = content.userInfo[NotificationChoices.conversationKey] as? String
            originAccount = content.userInfo[NotificationChoices.originAccountKey] as? String
            thread = content.threadIdentifier
            action = response.actionIdentifier
            text = (response as? UNTextInputNotificationResponse)?.userText
            made = NotificationRows.Made(userInfo: content.userInfo)
            message = content.userInfo[CountdownNotifications.messageKey] as? String
            countdownKey = content.userInfo[CountdownNotifications.keyKey] as? String
            senderAccountID = content.userInfo[CountdownNotifications.senderKey] as? String
            accountTag = content.userInfo[CountdownNotifications.accountTagKey] as? String
            identifier = response.notification.request.identifier
            commentMention = NotificationComposer.commentMentionTap(category: content.categoryIdentifier, userInfo: content.userInfo)
            #if canImport(UIKit)
            sceneID = response.targetScene?.session.persistentIdentifier
            #else
            sceneID = nil
            #endif
        }

        init(
            category: String, conversation: String? = nil, originAccount: String? = nil, thread: String = "", action: String, text: String? = nil,
            message: String? = nil, countdownKey: String? = nil, senderAccountID: String? = nil,
            accountTag: String? = nil, identifier: String = "",
            commentMention: CommentMentionTap? = nil, sceneID: String? = nil, isAccountUpdate: Bool = false
        ) {
            self.category = category
            self.conversation = conversation
            self.originAccount = originAccount
            self.thread = thread
            self.action = action
            self.text = text
            self.message = message
            self.countdownKey = countdownKey
            self.senderAccountID = senderAccountID
            self.accountTag = accountTag
            self.identifier = identifier
            self.commentMention = commentMention
            self.sceneID = sceneID
            self.isAccountUpdate = isAccountUpdate
        }
    }

    /// The caller tells the system it is done after this returns.
    func respond(to response: ReceivedResponse) async {
        if response.isAccountUpdate {
            guard response.action == UNNotificationDefaultActionIdentifier else { return }
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            openNotices()
            return
        }
        if let site = response.site {
            guard response.action == UNNotificationDefaultActionIdentifier else { return }
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            openSite(site)
            return
        }
        if response.category == NotificationChoices.requestCategory {
            guard response.action == UNNotificationDefaultActionIdentifier else { return }
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            let deliver = prepareOpenRequests?() ?? openRequests
            deliver()
            return
        }
        if response.category == CountdownNotifications.senderReminderCategory || response.category == CountdownNotifications.reminderCategory {
            await openReminder(response)
            return
        }
        guard NotificationChoices.isMessageCategory(response.category) else { return }
        if response.category == CountdownNotifications.category, let answer = CountdownNotifications.answer(forAction: response.action) {
            await answerCountdown(answer, response: response)
            return
        }
        // A mention row without a valid route, or a build without one, opens the chat.
        if response.action == UNNotificationDefaultActionIdentifier, let tap = response.commentMention, let openCommentMention {
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            openCommentMention(tap, response.sceneID)
            return
        }
        await handle(
            action: response.action, text: response.text, conversation: response.conversation,
            originAccount: response.originAccount, thread: response.thread, made: response.made
        )
    }

    private func handle(
        action: String, text: String?, conversation direct: String?, originAccount: String?, thread: String, made: NotificationRows.Made?
    ) async {
        switch action {
        case NotificationChoices.replyAction:
            let text = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let interval = Signposts.signposter.beginInterval(Signposts.messagesNotificationReply)
            defer { Signposts.signposter.endInterval(Signposts.messagesNotificationReply, interval) }
            // The outbox runs now, under a background task: Plain may be in the background or not
            // running, where the loop that runs while Plain is active does not. A slow network
            // leaves the reply in the outbox for the next run.
            let end = keepAlive()
            defer { end() }
            let outcome = await service.replyFromNotification(
                text, conversationID: direct, pushThread: thread, originAccount: originAccount, answering: made,
                within: TimeInterval(NotificationChoices.replyWait)
            )
            await tellNotSent(outcome, text: text, originAccount: originAccount)
        case UNNotificationDefaultActionIdentifier:
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            // Captured before any await: the thread lookup may drain a network queue.
            let deliver = prepareOpen?() ?? open
            // A generic row's ref names its conversation, once the engine is up. None found: Plain
            // opens where it was.
            let found: String? = if let direct { direct } else { await resolveThread(thread) }
            if let found { deliver(found) }
        default:
            break
        }
    }

    /// In, Late or Can't from a notification. `fromRow` only when the action came from the
    /// countdown reminder's own row (`countdown.<tag>.<key>`); an action on the incoming message's
    /// notification passes `notificationID` instead, so it never consumes a reminder that has not
    /// rung, and a rejected tap removes the row by its real identifier.
    private func answerCountdown(_ answer: CountdownAnswer, response: ReceivedResponse) async {
        let parsedReminder = CountdownNotifications.parseReminderID(response.identifier)
        let isReminderRow = parsedReminder != nil && parsedReminder?.isLegacy == false
        let expectedAccountTag: String? = if let tag = response.accountTag, !tag.isEmpty {
            tag
        } else {
            parsedReminder?.accountTag
        }
        // Acts only with an account tag matching the signed-in account; untagged and legacy rows do
        // nothing.
        guard let expectedAccountTag,
              !expectedAccountTag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(expectedAccountTag)
        else { return }
        let end = keepAlive()
        defer { end() }
        // Tap intake, journal drain and outbox send share one deadline inside the ~30 s iOS grants
        // a notification action.
        let deadline = ContinuousClock.now + .seconds(CountdownChoices.notificationAnswerBudgetSeconds)
        func remainingBudgetSeconds() -> TimeInterval {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return 0 }
            let (seconds, attoseconds) = remaining.components
            return TimeInterval(seconds) + TimeInterval(attoseconds) / 1_000_000_000_000_000_000
        }
        let unreadTarget: CountdownUnreadTarget? = if let conv = response.conversation, !conv.isEmpty,
            let msg = response.message, !msg.isEmpty,
            let sender = response.senderAccountID, !sender.isEmpty
        {
            CountdownUnreadTarget(
                conversationServerID: conv,
                targetClientID: msg,
                targetSenderAccountID: sender
            )
        } else {
            nil
        }
        if let runner = effectsRunner {
            let key = response.countdownKey ?? parsedReminder?.key
            if let key, !key.isEmpty {
                let incomingNotificationID: String? = isReminderRow ? nil : response.identifier
                let accepted: Bool
                if answer == .out {
                    accepted = await runner.handleCant(
                        key: key,
                        fromRow: isReminderRow,
                        notificationID: incomingNotificationID,
                        expectedAccountTag: expectedAccountTag,
                        unreadTarget: unreadTarget,
                        requireAccountTag: true
                    )
                    if accepted {
                        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "notification")
                    }
                } else {
                    accepted = await runner.handleAnswer(
                        answer,
                        for: key,
                        fromRow: isReminderRow,
                        notificationID: incomingNotificationID,
                        expectedAccountTag: expectedAccountTag,
                        unreadTarget: unreadTarget,
                        requireAccountTag: true
                    )
                }
                guard accepted else { return }
                let drainBudget = remainingBudgetSeconds()
                if drainBudget > 0 {
                    _ = await runner.waitUntilSettled(within: drainBudget)
                }
                let sendBudget = remainingBudgetSeconds()
                if sendBudget > 0 {
                    _ = await service.sendDueNow(within: sendBudget)
                }
                return
            }
        }
        let currentTag = await service.countdownAccountTag()
        guard CountdownActivityRecord.matchesAccountTag(currentTag, cardAccountTag: expectedAccountTag) else { return }
        guard let message = response.message, let conversation = response.conversation else { return }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "notification")
        do {
            try await service.answerCountdown(answer, messageID: message, conversationID: conversation)
            let sendBudget = remainingBudgetSeconds()
            if sendBudget > 0 {
                _ = await service.sendDueNow(within: sendBudget)
            }
        } catch {
            center.removeDeliveredNotifications(withIdentifiers: [response.identifier])
        }
        // The reminder is set before Plain may be suspended.
        await reconcileCountdownsAndWait()
    }

    /// Awaited, since the background time of a notification action ends after it.
    public func reconcileCountdownsAndWait() async {
        guard !TestIsolation.isActive, let runner = effectsRunner else { return }
        await runner.runPassAndWait()
    }

    /// Opens the reminder's chat; the sender's Nudge first puts the mentions of who said Late or
    /// nothing into the chat's draft.
    private func openReminder(_ response: ReceivedResponse) async {
        guard let conversation = response.conversation else { return }
        if response.action == CountdownNotifications.nudgeAction, let key = response.countdownKey {
            let handles = await service.countdownNudgeHandles(key: key, conversationID: conversation)
            if !handles.isEmpty {
                Signposts.signposter.emitEvent(Signposts.messagesCountdownNudge, "\(handles.count)")
                service.setDraft(handles.map { "@" + $0 }.joined(separator: " ") + " ", for: conversation)
            }
        }
        Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
        open(conversation)
    }

    /// A reply that did not reach the outbox says so in one row: kept as the chat's draft, or, with
    /// nowhere to keep it, the words themselves. A stale reply (another account or missing origin)
    /// posts nothing.
    private func tellNotSent(_ outcome: MessagesService.NotificationReply, text: String, originAccount: String?) async {
        let content = UNMutableNotificationContent()
        content.title = NotificationChoices.replyNotSentTitle
        switch outcome {
        case .sent, .queued, .stale:
            return
        case .keptAsDraft(let conversation):
            content.body = NotificationChoices.replyKeptAsDraft
            if let conversation {
                content.categoryIdentifier = NotificationChoices.category
                // Shows no message: no sweep ever takes it for one that is hidden now.
                var info: [AnyHashable: Any] = [
                    NotificationChoices.conversationKey: conversation,
                    NotificationRows.Made.key: NotificationRows.Made().userInfo,
                ]
                if let originAccount { info[NotificationChoices.originAccountKey] = originAccount }
                content.userInfo = info
            }
        case .notKept:
            content.body = text
        }
        content.interruptionLevel = .active
        try? await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

/// The notification center's delegate from launch until Messages exists. iOS hands a cold launch's
/// notification response only to a delegate set before launch finishes, and the app makes Messages
/// after the first frame. A response makes Messages now (`start`, which installs
/// `MessagesNotifications` as the delegate) and goes to it. Installing touches no disk, Keychain or
/// network.
@MainActor
public final class MessagesLaunchReceiver: NSObject, UNUserNotificationCenterDelegate {
    private static var shared: MessagesLaunchReceiver?
    private let start: @MainActor () -> Void

    /// Internal for the delegate tests; the app uses `install`.
    init(start: @escaping @MainActor () -> Void) {
        self.start = start
    }

    /// From `application(_:didFinishLaunchingWithOptions:)`. An isolated test run leaves the center
    /// alone.
    public static func install(start: @escaping @MainActor () -> Void) {
        guard !TestIsolation.isActive, UNUserNotificationCenter.current().delegate == nil else { return }
        let receiver = MessagesLaunchReceiver(start: start)
        shared = receiver
        UNUserNotificationCenter.current().delegate = receiver
    }

    // The completion-handler forms, as `MessagesNotifications`' are: the handler must run on the
    // main thread.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in done([]) }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        nonisolated(unsafe) let raw = response
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
            let received = MessagesNotifications.ReceivedResponse(raw)
            self.start()
            await MessagesNotifications.current?.respond(to: received)
            done()
        }
    }
}

/// The part of the notification center that the badge rule drives, so tests never touch the real
/// badge or rows.
@MainActor
protocol BadgeCenter: AnyObject {
    func setBadge(_ count: Int)
    func removeAllRows()
}

@MainActor
final class SystemBadgeCenter: BadgeCenter {
    nonisolated init() {}

    func setBadge(_ count: Int) {
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in }
    }

    func removeAllRows() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
}

/// What other modules call without holding the coordinator.
public enum MessagesPush {
    /// Gets the device token if notifications are now allowed. Never prompts. Safe to call at any
    /// time, any number of times.
    @MainActor public static func registerIfAuthorized() {
        MessagesNotifications.current?.registerIfAuthorized()
    }
}

extension NotificationChoices {
    /// How long an inline reply keeps the app awake for its send (seconds). iOS gives a
    /// notification action about 30 s.
    public static let replyWait = 15
}
#endif

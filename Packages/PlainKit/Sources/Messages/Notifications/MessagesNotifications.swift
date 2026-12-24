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

/// The app's side of Messages' notifications (notifications spec §4, §5): getting the device
/// token once notifications are allowed and handing it to `MessagesService`, the inline reply, a
/// tap on a row, showing nothing while Plain is active, and clearing rows and the badge as the
/// user reads.
///
/// The app target owns `UIApplication`: it passes `registerForRemoteNotifications` in, and
/// forwards the token it gets back to `didRegister(token:)`.
@MainActor
public final class MessagesNotifications: NSObject, UNUserNotificationCenterDelegate {
    /// The one instance, so the app delegate's token callback reaches it whenever it was made.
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
    /// Starts a background task (`UIApplication.beginBackgroundTask`); the closure it returns ends it.
    private let keepAlive: @MainActor () -> (@MainActor () -> Void)
    private let open: @MainActor (_ conversationID: String) -> Void
    private let openRequests: @MainActor () -> Void
    /// A tap on a mention row (comment mentions, design §3): the app's pending route. Nil opens
    /// the chat, as any row.
    private let openCommentMention: (@MainActor (CommentMentionTap, String?) -> Void)?
    /// Shows Notices (a tap on the account update, docs/messages-api.md §12b).
    private let openNotices: @MainActor () -> Void
    /// Shows a site's comments (a tap on a site claim's push, docs/messages-api.md §13).
    private let openSite: @MainActor (_ host: String) -> Void
    /// A site claim's push arrived while Plain is in front: the claims read again (no banner).
    private let siteUpdated: @MainActor () -> Void
    /// The account update arrived while Plain is in front: Notices read again (no banner).
    private let accountUpdated: @MainActor () -> Void
    /// Synchronous capture hooks run when a notification tap is handled, BEFORE any async lookup
    /// (such as `service.conversationID(forPushThread:)`), returning the delivery closure (F1).
    private let prepareOpen: (@MainActor () -> (@MainActor (_ conversationID: String) -> Void))?
    private let prepareOpenRequests: (@MainActor () -> (@MainActor () -> Void))?
    /// Resolves a push thread ref to its conversation id; injectable in tests for suspended lookup (B2).
    private let resolveThread: @MainActor (String) async -> String?
    private var center: UNUserNotificationCenter { .current() }
    /// The badge and the delivered rows (`NotificationBadge`); a fake in the tests.
    private let badgeCenter: any BadgeCenter
    private var token: Data?
    private var registeredFor: String?
    private var asked = false
    private var lastUnread: [String: Int] = [:]
    /// Chats read while the engine had not caught up: their rows wait (`NotificationRows.cleared`).
    private var readOwed: Set<String> = []
    /// What each chat hid at the last sweep: the published list's, and with this device's
    /// changes still on their way to the store. In memory only: a launch sweeps once anyway.
    private var sweptListed: [ID16: NotificationRows.Hiding]?
    private var sweptAhead: [ID16: NotificationRows.Hiding]?
    private var sweeping = false
    private var sweepAgain = false
    /// The incoming requests' askers the request rows were last cleared against.
    private var clearedRequests: Set<String>?
    /// Process-wide countdown effects runner (build/l2-design-plan.md §5.1, §5.2); nil in delegate tests.
    let effectsRunner: CountdownEffectsRunner?
    private var wasSignedInForCountdowns = false
    private var lastCountdownAccountTag: String?
    private var timeObserver: (any NSObjectProtocol)?
    /// The message at a place in a chat, for a push the extension could not open. A fake in the tests.
    lazy var pushedMessage: @MainActor (_ conversation: String, _ seq: UInt64) async -> PushedMessage = { [service] in
        await service.pushedMessage(conversationID: $0, seq: $1)
    }
    /// Removes these chats' delivered rows. A value for the tests, as `pushedMessage`.
    lazy var clearRows: @MainActor ([String]) -> Void = { [weak self] in self?.clear(conversations: $0) }
    /// Shows a push that came while Plain is in front in the app's own card
    /// (docs/research/in-app-notices.md); set by the app once a window can.
    public var showInApp: (@MainActor (InAppNotice) -> Void)?
    /// Plain's notifications off, and Show Previews: Never, in the Settings app. A value so the
    /// tests, whose process has no notification center, can say.
    var alertSettings: @MainActor () async -> (alertsOff: Bool, previewsOff: Bool) = {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return (settings.alertSetting == .disabled, settings.showPreviewsSetting == .never)
    }
    /// The pushes in the order they came, and the last one shown for each card: one that had to wait
    /// for its message never takes the place of a newer one.
    private var inAppPushes = 0
    private var inAppShown: [String: Int] = [:]
    /// By chat, the push whose message was read or unsent while its notice waited or showed.
    private var inAppOver: [String: InAppPush] = [:]
    /// The notice last asked about: one that shows is asked about four times a second.
    private var inAppAsked: (push: InAppPush, at: ContinuousClock.Instant)?
    /// When Plain last came to the front: a push from before it is the unread mark's.
    private var activeSince = Date.distantPast

    /// - Parameters:
    ///   - secrets: the shared Keychain store (for the push refs that name rows); nil in a
    ///     fixtures run, which then clears nothing.
    ///   - environment: the App Group and its names, for the Share extension's records; nil in a
    ///     fixtures run, which then imports nothing.
    ///   - outbox: the engine's outbox for the Share extension's records; nil sends them through
    ///     `MessagesService.send` (see `ServiceHandoffOutbox`).
    ///   - registerForRemote: `UIApplication.shared.registerForRemoteNotifications()`.
    ///   - keepAlive: begins a background task for an inline reply's send and returns its end.
    ///   - open: shows a conversation (a tap on its notification).
    ///   - openRequests: shows the friend requests, in Add Friends (a tap on a request's row).
    ///   - openCommentMention: a tap on a mention row (comment mentions): the app's pending route.
    ///   - openNotices: shows Notices (a tap on the account update).
    ///   - accountUpdated: the account update arrived while Plain is in front (read Notices again).
    ///   - openSite: shows a site's comments (a tap on a site claim's push).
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
        // An isolated test run never asks for permission, registers a token, or touches the
        // owner's badge and delivered notifications.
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
        // A time change: updates App Group offset, Live Activity staleDates, and pending reminders
        // from server time (l2-design-plan §5.2 item 12; chat-timer-plan §14.8 R21).
        n.timeObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationSignificantTimeChangeNotification"), object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                MessagesNotifications.current?.handleTimeChange()
                // Open chats convert their countdowns' ends again (code review B2 #15).
                MessagesNotifications.current?.service.reloadOpenThreads()
            }
        }
        return n
    }

    /// Internal, not private, for the delegate tests (`NotificationDelegateTests`); the app uses `install`.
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

    /// From `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`. Safe before `install`.
    public static func didRegister(token: Data) {
        if let current { current.didRegister(token: token) } else { earlyToken = token }
    }

    /// The `msg` category (wire §13): one action, Reply, and "New message" under hidden previews.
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

    /// The `msg.cm` category: a mention card's row (comment mentions, design §3). No actions (a
    /// Reply under "Mentioned you on …" would read as a public reply); `msg`'s words under hidden
    /// previews.
    static var commentMentionCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: NotificationChoices.commentMentionCategory, actions: [], intentIdentifiers: ["INSendMessageIntent"],
            hiddenPreviewsBodyPlaceholder: NotificationChoices.genericBody, options: []
        )
    }

    /// The `req` category: a friend request's row. No actions; "New friend request" under hidden
    /// previews.
    static var requestCategory: UNNotificationCategory {
        UNNotificationCategory(
            identifier: NotificationChoices.requestCategory, actions: [], intentIdentifiers: [],
            hiddenPreviewsBodyPlaceholder: NotificationChoices.requestGenericBody, options: []
        )
    }

    // MARK: The Share extension's records

    /// Call when the app becomes active: what the Share extension queued goes to the outbox
    /// (docs/messages-storage.md S6.21). Also runs when Messages becomes ready and when the
    /// extension says it wrote a record while Plain was running. When not ready (signed out,
    /// ended, etc.), only prunes expired handoff records without importing or deleting live ones (A6).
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

    /// Each snapshot the engine writes (a Darwin notification it posts after the write): a sweep,
    /// whatever the list said. A write that ends after the list was published (one under way
    /// when the change came) is seen to as well, and a row the extension delivered from the file
    /// before it goes (Codex code round 9).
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
            // Once per readiness: the token, if notifications are already allowed.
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
            // No account here any more (Sign Out, Delete Account, a session ended elsewhere, a
            // ban): the next sign-in registers its token again.
            asked = false
            registeredFor = nil
            clearedRequests = nil
            readOwed = []
            // Its countdowns' reminders and cards go with it (chat-timer-plan §14 P11).
            if wasSignedInForCountdowns {
                wasSignedInForCountdowns = false
                let tag = lastCountdownAccountTag
                lastCountdownAccountTag = nil
                clearCountdowns(accountTag: tag)
            }
        }
        applyBadge(badge)
    }

    /// Sets the badge and removes rows as `NotificationBadge` says. Internal for the tests.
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

    /// With no account here, clears again: a push sent before the server learned of the sign-out
    /// (offline, or still on its way) re-badged the icon and left a row while Plain was away.
    /// Runs at each return to Plain. Internal for the tests.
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

    /// Asks iOS for the device token when notifications are allowed, and never prompts: the one
    /// permission prompt is the Passport's, after the first send. Runs when Messages becomes
    /// ready, each time Plain becomes active (a grant made in the Settings app) and when the
    /// Passport's prompt was answered (`MessagesPush.registerIfAuthorized()`).
    public func registerIfAuthorized() {
        guard !TestIsolation.isActive, case .ready = service.account else { return }
        Task {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional || status == .ephemeral else { return }
            registerForRemote()
        }
    }

    /// Plain became active (observed here; nothing needs to call it): a permission granted in
    /// Settings meanwhile gets its token, and what the Share extension queued goes to the outbox.
    public func appBecameActive() {
        guard !TestIsolation.isActive else { return }
        activeSince = Date()
        clearIfSignedOut()
        registerIfAuthorized()
        importHandoff()
        // Rows the extension delivered after the last sweep (one it was building from a
        // snapshot written just before), judged now.
        sweepHidden()
        // A request row delivered while Plain was away, after its request was answered, goes now.
        clearedRequests = nil
        reconcileRequests()
        // Trigger 2 (l2-design-plan §5.2): foreground clears startRefused and runs a pass.
        if let runner = effectsRunner {
            Task { await runner.handleForeground() }
        }
    }

    /// Schedules a serial countdown effects pass (`force`: routes as a time change; §5.2 item 12).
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

    /// Trigger 12 (l2-design-plan §5.2): significant time / timezone change.
    func handleTimeChange() {
        guard !TestIsolation.isActive, let runner = effectsRunner else { return }
        Task { await runner.handleTimeChange() }
    }

    /// Signed out (or the session ended): routes through `CountdownEffectsRunner` (§5.2 item 8, §14 P11).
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

    /// Sweeps when what a chat hides changed: at the tap (this device's change, ahead of the
    /// store), and again when the published list shows it, which comes after the extension's
    /// snapshot was written (`MessagesEngine` writes it before it publishes the list). A change
    /// from another phone arrives the same way, as a list change.
    private func followHiding() {
        let (listed, ahead) = hidingNow()
        guard listed != sweptListed || ahead != sweptAhead else { return }
        sweepHidden()
    }

    /// Each chat's hiding: as the published list says, and with the Hides and Hide Media set here
    /// that the list may not show yet.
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

    /// Removes every delivered row that shows what its chat hides now (`NotificationRows.revealing`:
    /// each row says what it was made with). No clock and nothing stored: a row the extension
    /// delivers after this goes at the next sweep, the extension's next run, or Plain's next
    /// return. One at a time; a change meanwhile runs it once more.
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

    /// Read here: a conversation whose unread count this process saw go to zero. A count that
    /// was never above zero says nothing (the app may not have fetched yet what a push showed).
    /// Internal for the tests, whose process has no notification center for all of `apply`.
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

    /// Removes the delivered rows of conversations just read here (§5 "Clearing": read on this
    /// device). The thread of a row is the conversation's push ref, recomputed here.
    private func clear(conversations ids: [String]) {
        guard let secrets, !ids.isEmpty else { return }
        // Only rows delivered before the read: one that arrives while this runs is a newer,
        // unread message and stays.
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
    /// the engine has caught up, so a list still loading never clears a row; again on each return
    /// to Plain (`appBecameActive`), for a row that arrived after its request was answered.
    private func reconcileRequests() {
        guard case .ready = service.account, service.connection == .connected else { return }
        let asking = Set(service.requests.filter { $0.direction == .incoming }.map { $0.from.id.lowercased() })
        guard asking != clearedRequests else { return }
        clearedRequests = asking
        clearRequests(keeping: asking)
    }

    /// Removes the delivered request rows whose request no longer waits: its asker is not among
    /// `asking`. A row the extension could not open names no asker; it goes once nothing waits.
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
    // (NSInternalInconsistencyException) there. A nonisolated async `didReceive` crashed every tap
    // on a notification in TestFlight 2612070100 (2026-12-07). A main-actor `async` one does not
    // compile: the system's objects are not Sendable. So `didReceive` retains the response into a
    // main-actor task, reads what it needs on the main actor inside the task (including UIKit's
    // `targetScene`), and each method still calls its handler once on the main actor (Codex round
    // 60, item 4).

    /// While Plain is active the system presents nothing: no banner, list row or sound (§5
    /// "Presentation override"). Plain's own card shows the push where the person is
    /// (`InAppNoticeRules`); the account update is read into Notices (`presented`).
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let content = notification.request.content
        let isAccountUpdate = NotificationChoices.isAccountUpdate(category: content.categoryIdentifier, userInfo: content.userInfo)
        let site = Self.site(category: content.categoryIdentifier, userInfo: content.userInfo)
        nonisolated(unsafe) let done = completionHandler
        // The one exception (chat-timer-plan §5.2): the reminder at zero shows while Plain is
        // active, since Plain is often open on a page.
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

    /// A push that came while Plain is in front: the account update has Notices read again, so
    /// an answer or a ban shows where the person is (the in-app toast tells them). Internal for
    /// the delegate tests.
    func presented(isAccountUpdate: Bool, site: String? = nil) {
        if isAccountUpdate { accountUpdated() }
        if site != nil { siteUpdated() }
    }

    /// The site a claim's push names: a push with no category and a `site` that is a thread's key.
    nonisolated static func site(category: String, userInfo: [AnyHashable: Any]) -> String? {
        NotificationChoices.site(category: category, userInfo: userInfo)
    }

    /// Hands the push to the app's card when the rules let it show.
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

    /// While a notice whose push could not be opened waits or shows: "New message" gives way to
    /// its message's words once they are here, and it goes once that message is read or unsent.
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

    /// A tap on the card: exactly what a tap on its notification does.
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
        /// What the extension made the row with: the message it shows and its sender.
        var made: NotificationRows.Made?
        /// A countdown's row: its message (client id), key, sender account id, and account tag.
        var message: String?
        var countdownKey: String?
        var senderAccountID: String?
        var accountTag: String?
        var identifier = ""
        /// A mention row's tap, when its `userInfo` names one (comment mentions, design §3).
        let commentMention: CommentMentionTap?
        /// The scene iOS showed for the tap (`targetScene`), when UIKit provided one.
        let sceneID: String?
        /// The moderation push: no category and no `p` (api §12b).
        let isAccountUpdate: Bool
        /// A site claim's push: the site it names.
        var site: String?

        /// For the delegate tests.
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

    /// Acts on a response; the caller then tells the system it is done.
    func respond(to response: ReceivedResponse) async {
        if response.isAccountUpdate {
            // The account update: Notices, where the change is (design §4).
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
            // A friend request's row: Add Friends, where the requests are answered.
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
        // A mention row with a valid route goes to the app's pending route; anything else (a
        // row without one, a build without the route) opens the chat.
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
            // The same send as the composer's (the store and the outbox), and the outbox runs now,
            // under a background task: Plain may be in the background or not running at all,
            // where the loop that runs while Plain is active does not. A slow network leaves it
            // in the outbox for the next run. A generic row's conversation is found once the
            // engine is up (review N3).
            let end = keepAlive()
            defer { end() }
            let outcome = await service.replyFromNotification(
                text, conversationID: direct, pushThread: thread, originAccount: originAccount, answering: made,
                within: TimeInterval(NotificationChoices.replyWait)
            )
            await tellNotSent(outcome, text: text, originAccount: originAccount)
        case UNNotificationDefaultActionIdentifier:
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            // Capture the receiving window and its side-pane ticket synchronously BEFORE any await
            // (including `service.conversationID(forPushThread:)`, which may drain a network queue; F1).
            let deliver = prepareOpen?() ?? open
            // A generic row carries no conversation id: its ref names it, found once the engine
            // is up. None found: Plain opens where it was.
            let found: String? = if let direct { direct } else { await resolveThread(thread) }
            if let found { deliver(found) }
        default:
            break
        }
    }

    /// In, Late or Can't from a countdown notification (chat-timer-plan §5.2; l2-design-plan §5.2
    /// items 5–6): routes through `CountdownEffectsRunner`. `fromRow` is true only when the action
    /// came from the countdown reminder's own row (`countdown.<tag>.<key>`); actions on the
    /// incoming countdown message notification pass `fromRow: false` and `notificationID` so they
    /// never consume an unrang reminder and a rejected tap removes the incoming row by its real
    /// identifier.
    private func answerCountdown(_ answer: CountdownAnswer, response: ReceivedResponse) async {
        let parsedReminder = CountdownNotifications.parseReminderID(response.identifier)
        let isReminderRow = parsedReminder != nil && parsedReminder?.isLegacy == false
        let expectedAccountTag: String? = if let tag = response.accountTag, !tag.isEmpty {
            tag
        } else {
            parsedReminder?.accountTag
        }
        // External countdown actions act only when they carry a non-empty account tag matching the
        // signed-in account; untagged or legacy rows do nothing (no journal, no pass, no send; F5).
        guard let expectedAccountTag,
              !expectedAccountTag.isEmpty,
              !CountdownAccountEffectsStore.isWildcardSignOutTag(expectedAccountTag)
        else { return }
        let end = keepAlive()
        defer { end() }
        // F3: bounded tap intake + journal drain + outbox send all share one background deadline
        // safely inside the ~30 s window iOS grants a background notification action.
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
        // The reminder is set before Plain may be suspended (Neon review B #3).
        await reconcileCountdownsAndWait()
    }

    /// One pass, awaited (the background time of a notification action ends after it).
    public func reconcileCountdownsAndWait() async {
        guard !TestIsolation.isActive, let runner = effectsRunner else { return }
        await runner.runPassAndWait()
    }

    /// A tap on a reminder opens its chat; the sender's Nudge first puts the mentions of who said
    /// Late or nothing into the chat's draft, for the sender to finish and send (§4.1, L5).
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

    /// A reply that did not reach the outbox says so, in one row (never silent): kept as the
    /// chat's draft (a tap opens the chat, when it is known), or, with nowhere to keep it, the
    /// words themselves. A stale reply (another account or missing origin) posts nothing.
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

/// The notification center's delegate from launch until Messages exists. iOS hands a cold
/// launch's notification response (a tap, or an inline Reply in a background launch with no
/// window) only to a delegate set before launch finishes, and the app makes Messages after the
/// first frame. A response makes Messages now (`start`, which installs `MessagesNotifications`,
/// the center's delegate from then on) and goes to it. Installing costs nothing at launch: no
/// disk, Keychain or network.
@MainActor
public final class MessagesLaunchReceiver: NSObject, UNUserNotificationCenterDelegate {
    private static var shared: MessagesLaunchReceiver?
    private let start: @MainActor () -> Void

    /// Internal, not private, for the delegate tests (`NotificationDelegateTests`); the app uses `install`.
    init(start: @escaping @MainActor () -> Void) {
        self.start = start
    }

    /// From `application(_:didFinishLaunchingWithOptions:)`. An isolated test run leaves the
    /// center alone, as `MessagesNotifications` does.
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

/// The part of the notification center that the badge rule drives (`NotificationBadge`), so the
/// tests check it with a fake and never touch the real badge or rows.
@MainActor
protocol BadgeCenter: AnyObject {
    func setBadge(_ count: Int)
    func removeAllRows()
}

/// The system's center. Both calls return at once; iOS does the work off the main thread.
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
    /// After the permission prompt was answered (the Passport's, after the first send): gets the
    /// device token if notifications are now allowed and hands it to `MessagesService`. Never
    /// prompts. Safe to call at any time, any number of times.
    @MainActor public static func registerIfAuthorized() {
        MessagesNotifications.current?.registerIfAuthorized()
    }
}

extension NotificationChoices {
    /// How long an inline reply keeps the app awake for its send (seconds). iOS gives a
    /// notification action about 30 s; a send normally takes well under one.
    public static let replyWait = 15
}
#endif

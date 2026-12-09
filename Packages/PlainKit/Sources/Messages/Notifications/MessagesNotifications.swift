#if os(iOS)
import BrowserCore
import Foundation
import MessagesCore
import Observation
import PerfSignposts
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
    private var activeObserver: (any NSObjectProtocol)?
    private let registerForRemote: @MainActor () -> Void
    /// Starts a background task (`UIApplication.beginBackgroundTask`); the closure it returns ends it.
    private let keepAlive: @MainActor () -> (@MainActor () -> Void)
    private let open: @MainActor (_ conversationID: String) -> Void
    private let openRequests: @MainActor () -> Void
    private var center: UNUserNotificationCenter { .current() }
    /// The badge and the delivered rows (`NotificationBadge`); a fake in the tests.
    private let badgeCenter: any BadgeCenter
    private var token: Data?
    private var registeredFor: String?
    private var asked = false
    private var lastUnread: [String: Int] = [:]
    /// What each chat hid at the last sweep: the published list's, and with this device's
    /// changes still on their way to the store. In memory only: a launch sweeps once anyway.
    private var sweptListed: [ID16: NotificationRows.Hiding]?
    private var sweptAhead: [ID16: NotificationRows.Hiding]?
    private var sweeping = false
    private var sweepAgain = false
    /// The incoming requests' askers the request rows were last cleared against.
    private var clearedRequests: Set<String>?
    /// The countdowns' reminders are being reconciled (one at a time; another run follows).
    private var countdownTask: Task<Void, Never>?
    private var countdownRunning = false
    private var clearedCountdowns = false
    private var countdownDirty = false
    /// A sign-out's clearing waits for the pass on its way, then runs alone (code review B2 #9).
    private var countdownClear = false
    /// The next zero or settle: one more pass then (B2 #11).
    private var countdownBoundary: Task<Void, Never>?
    private var timeObserver: (any NSObjectProtocol)?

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
    @discardableResult
    public static func install(
        service: MessagesService, secrets: (any SecretStore)?, environment: MessagesSharedEnvironment?,
        outbox: (any HandoffOutbox)? = nil,
        registerForRemote: @escaping @MainActor () -> Void,
        keepAlive: @escaping @MainActor () -> (@MainActor () -> Void) = { {} },
        open: @escaping @MainActor (_ conversationID: String) -> Void,
        openRequests: @escaping @MainActor () -> Void = {}
    ) -> MessagesNotifications {
        let n = MessagesNotifications(
            service: service, secrets: secrets, environment: environment, outbox: outbox, registerForRemote: registerForRemote,
            keepAlive: keepAlive, open: open, openRequests: openRequests
        )
        current = n
        // An isolated test run never asks for permission, registers a token, or touches the
        // owner's badge and delivered notifications.
        guard !TestIsolation.isActive else { return n }
        n.center.delegate = n
        n.center.setNotificationCategories(Set([category, requestCategory] + CountdownNotifications.categories))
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
        // A time change: every pending reminder is set again from server time (chat-timer-plan §14.8 R21).
        n.timeObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name("UIApplicationSignificantTimeChangeNotification"), object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                MessagesNotifications.current?.reconcileCountdowns(force: true)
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
        openRequests: @escaping @MainActor () -> Void = {}, badgeCenter: any BadgeCenter = SystemBadgeCenter()
    ) {
        self.badgeCenter = badgeCenter
        self.service = service
        self.secrets = secrets
        self.environment = environment
        self.outbox = outbox
        self.registerForRemote = registerForRemote
        self.keepAlive = keepAlive
        self.open = open
        self.openRequests = openRequests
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
                    identifier: NotificationChoices.replyAction, title: "Reply", options: [],
                    textInputButtonTitle: "Send", textInputPlaceholder: "Message"
                ),
            ],
            intentIdentifiers: ["INSendMessageIntent"],
            hiddenPreviewsBodyPlaceholder: NotificationChoices.genericBody,
            options: []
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
    /// extension says it wrote a record while Plain was running.
    public func importHandoff() {
        guard let environment, !importing, case .ready = service.account else { return }
        importing = true
        Task {
            await service.importHandoff(environment: environment, outbox: outbox)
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
        // Read here: a conversation whose unread count this process saw go to zero. A count that
        // was never above zero says nothing (the app may not have fetched yet what a push showed).
        let counts = Dictionary(service.conversations.map { ($0.id, $0.unreadCount) }, uniquingKeysWith: { a, _ in a })
        let read = counts.filter { $0.value == 0 && (lastUnread[$0.key] ?? 0) > 0 }.map(\.key)
        lastUnread = counts

        if ready, let account {
            // Once per readiness: the token, if notifications are already allowed.
            if !asked {
                asked = true
                registerIfAuthorized()
            }
            sendToken(for: account.id)
            importHandoff()
            clear(conversations: read)
            followHiding()
            reconcileRequests()
            // Read here so every change of messages (a local answer, a drain) reconciles.
            _ = service.countdownRevision
            reconcileCountdowns()
        }
        let badge = NotificationBadge.rule(account: service.account, connection: service.connection, unread: service.unreadCount)
        if badge == .clear {
            // No account here any more (Sign Out, Delete Account, a session ended elsewhere, a
            // ban): the next sign-in registers its token again.
            asked = false
            registeredFor = nil
            clearedRequests = nil
            // Its countdowns' reminders and cards go with it (chat-timer-plan §14 P11).
            if !clearedCountdowns {
                clearedCountdowns = true
                clearCountdowns()
            }
        } else {
            clearedCountdowns = false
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
        let badge = NotificationBadge.rule(account: service.account, connection: service.connection, unread: service.unreadCount)
        if badge == .clear { applyBadge(.clear) }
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
        clearIfSignedOut()
        registerIfAuthorized()
        importHandoff()
        // Rows the extension delivered after the last sweep (one it was building from a
        // snapshot written just before), judged now.
        sweepHidden()
        // A request row delivered while Plain was away, after its request was answered, goes now.
        clearedRequests = nil
        reconcileRequests()
        reconcileCountdowns()
    }

    /// The reminders at zero follow the countdowns (chat-timer-plan §13.3): coalesced, so a burst
    /// of changes makes one pass. `force`: every pending one is set again (a time change, R21).
    /// One pass at a time: a request during a pass marks it dirty and one more pass follows, so an
    /// older pass never lands after a newer one. `force` is accepted for the time change: every
    /// pass sets each armed reminder again from server time anyway (R21).
    func reconcileCountdowns(force: Bool = false) {
        guard !TestIsolation.isActive else { return }
        countdownDirty = true
        runCountdownPasses()
    }

    private func runCountdownPasses() {
        guard !countdownRunning else { return }
        countdownRunning = true
        countdownTask = Task { @MainActor [weak self] in
            // Coalesced: a burst of changes makes one pass after it settles.
            try? await Task.sleep(for: .milliseconds(300))
            while let self, self.countdownDirty || self.countdownClear {
                if self.countdownClear {
                    self.countdownClear = false
                    await self.clearCountdownsNow()
                    continue
                }
                // R2: never from a half-read queue; a cancel may be on the next page. Bounded.
                for _ in 0..<150 where await self.service.countdownCatchingUp() {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                self.countdownDirty = false
                let next = await CountdownReminders.reconcile(service: self.service, center: self.center, openConversation: self.service.visibleConversationID)
                self.countdownBoundary?.cancel()
                self.countdownBoundary = next.map { seconds in
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(seconds + 0.5))
                        guard !Task.isCancelled else { return }
                        self?.reconcileCountdowns()
                    }
                }
            }
            self?.countdownRunning = false
        }
    }

    /// Signed out (or the session ended): every reminder and card of the account goes (§14 P11).
    func clearCountdowns() {
        guard !TestIsolation.isActive else { return }
        countdownBoundary?.cancel()
        countdownClear = true
        runCountdownPasses()
    }

    private func clearCountdownsNow() async {
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(CountdownNotifications.reminderPrefix) }
        let delivered = await center.deliveredNotifications().map(\.request.identifier).filter { $0.hasPrefix(CountdownNotifications.reminderPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending)
        center.removeDeliveredNotifications(withIdentifiers: delivered)
        CountdownReminders.passed?()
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
    // compile: the system's objects are not Sendable. So each method reads what it needs where
    // the system called it, and calls the handler itself, once, on the main actor.

    /// While Plain is active nothing is presented: no banner, list row or sound, for every case
    /// (§5 "Presentation override"). The app shows the message itself.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        nonisolated(unsafe) let done = completionHandler
        // The one exception (chat-timer-plan §5.2): the reminder at zero shows while Plain is
        // active, since Plain is often open on a page.
        let reminder = notification.request.identifier.hasPrefix(CountdownNotifications.reminderPrefix)
        let chat = notification.request.content.userInfo[NotificationChoices.conversationKey] as? String
        Task { @MainActor in
            // Not over its own chat on screen: the bubble's "Now" says it there.
            let onScreen = chat != nil && MessagesNotifications.current?.service.visibleConversationID == chat
            done(reminder && !onScreen ? [.banner, .list, .sound] : [])
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let received = ReceivedResponse(response)
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
            await self.respond(to: received)
            done()
        }
    }

    /// What a response says, read from the system's objects (which are not Sendable).
    struct ReceivedResponse: Sendable {
        let category: String
        let conversation: String?
        let thread: String
        let action: String
        let text: String?
        /// A countdown's row: its message (client id); a reminder: its countdown's key.
        var message: String?
        var countdownKey: String?
        var identifier = ""

        init(_ response: UNNotificationResponse) {
            let content = response.notification.request.content
            category = content.categoryIdentifier
            conversation = content.userInfo[NotificationChoices.conversationKey] as? String
            thread = content.threadIdentifier
            action = response.actionIdentifier
            text = (response as? UNTextInputNotificationResponse)?.userText
            message = content.userInfo[CountdownNotifications.messageKey] as? String
            countdownKey = content.userInfo[CountdownNotifications.keyKey] as? String
            identifier = response.notification.request.identifier
        }

        init(category: String, conversation: String?, thread: String, action: String, text: String?) {
            self.category = category
            self.conversation = conversation
            self.thread = thread
            self.action = action
            self.text = text
        }
    }

    /// Acts on a response; the caller then tells the system it is done.
    func respond(to response: ReceivedResponse) async {
        if response.category == NotificationChoices.requestCategory {
            // A friend request's row: Add Friends, where the requests are answered.
            guard response.action == UNNotificationDefaultActionIdentifier else { return }
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            openRequests()
            return
        }
        if response.category == CountdownNotifications.category, let answer = CountdownNotifications.answer(forAction: response.action) {
            await answerCountdown(answer, response: response)
            return
        }
        if response.category == CountdownNotifications.senderReminderCategory || response.category == CountdownNotifications.reminderCategory {
            await openReminder(response)
            return
        }
        guard response.category == NotificationChoices.category || response.category == CountdownNotifications.category else { return }
        await handle(action: response.action, text: response.text, conversation: response.conversation, thread: response.thread)
    }

    private func handle(action: String, text: String?, conversation direct: String?, thread: String) async {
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
                text, conversationID: direct, pushThread: thread, within: TimeInterval(NotificationChoices.replyWait)
            )
            await tellNotSent(outcome, text: text)
        case UNNotificationDefaultActionIdentifier:
            Signposts.signposter.emitEvent(Signposts.messagesNotificationOpen)
            // A generic row carries no conversation id: its ref names it, found once the engine
            // is up. None found: Plain opens where it was.
            let found: String? = if let direct { direct } else { await service.conversationID(forPushThread: thread) }
            if let found { open(found) }
        default:
            break
        }
    }

    /// In, Late or Can't from a countdown's row (chat-timer-plan §5.2): answered in the background
    /// like Reply, usable on a locked phone (D7). On a countdown that ended or stopped it does
    /// nothing but take the stale row away (§14.8 R14).
    private func answerCountdown(_ answer: CountdownAnswer, response: ReceivedResponse) async {
        guard let message = response.message, let conversation = response.conversation else { return }
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswer, "notification")
        let end = keepAlive()
        defer { end() }
        do {
            try await service.answerCountdown(answer, messageID: message, conversationID: conversation)
            _ = await service.sendDueNow(within: TimeInterval(NotificationChoices.replyWait))
        } catch {
            center.removeDeliveredNotifications(withIdentifiers: [response.identifier])
        }
        // The reminder is set before Plain may be suspended (Neon review B #3).
        await reconcileCountdownsAndWait()
    }

    /// One pass, awaited (the background time of a notification action ends after it).
    public func reconcileCountdownsAndWait() async {
        reconcileCountdowns()
        await countdownTask?.value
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
    /// words themselves.
    private func tellNotSent(_ outcome: MessagesService.NotificationReply, text: String) async {
        let content = UNMutableNotificationContent()
        content.title = NotificationChoices.replyNotSentTitle
        switch outcome {
        case .sent, .queued:
            return
        case .keptAsDraft(let conversation):
            content.body = NotificationChoices.replyKeptAsDraft
            if let conversation {
                content.categoryIdentifier = NotificationChoices.category
                // Shows no message: no sweep ever takes it for one that is hidden now.
                content.userInfo = [NotificationChoices.conversationKey: conversation, NotificationRows.Made.key: NotificationRows.Made().userInfo]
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
        let received = MessagesNotifications.ReceivedResponse(response)
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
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
    /// How long a notification's tap waits on a cold launch for the window, the account and the
    /// conversation (seconds). Launch and the queue's first page take a second or two; past this
    /// Messages opens on its list rather than keep the person waiting on nothing.
    public static let openWait = 10
}
#endif

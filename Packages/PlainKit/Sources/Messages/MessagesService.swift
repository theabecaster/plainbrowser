import BrowserCore
import Foundation
import MessagesCore
import Observation

/// The seam between Messages' engine and its UI (docs/research/messages.md §8, "The app").
///
/// The UI reads the observable properties and calls the methods; it never sees the store, the
/// network or a key. Everything below this class runs off the main thread and hands over whole
/// values.
///
/// One instance per app process: `MessagesService.live(…)` in the app, `MessagesService.preview()`
/// for UI work and UI tests (`-PlainMessagesFixtures`).
@Observable
@MainActor
public final class MessagesService {
    /// The launch argument that makes the app use `preview()`.
    public nonisolated static let fixturesArgument = "-PlainMessagesFixtures"
    public nonisolated static var wantsFixtures: Bool { ProcessInfo.processInfo.arguments.contains(fixturesArgument) }

    // MARK: State

    public private(set) var account: MessagesAccountState = .loading
    public private(set) var connection: MessagesConnection = .offline
    /// Accepted conversations, newest activity first. Requests are in `requests`, not here.
    public private(set) var conversations: [ConversationSummary] = []
    /// Incoming requests first, then the ones this account sent that still wait.
    public private(set) var requests: [FriendRequest] = []
    /// The people this account has an accepted DM with, by handle.
    public private(set) var friends: [Friend] = []
    /// Unread messages across accepted conversations: the chip's "2 new" and the app badge.
    public private(set) var unreadCount = 0

    /// Every account this one blocked, not only friends.
    public private(set) var blockedAccountIDs: Set<String> = []
    /// The rule the ban names (docs/messages-moderation.md §7.4), when `account` is `.banned`
    /// and the server said which.
    public private(set) var bannedRule: Int?
    /// The session's account id, nil signed out; kept while banned, when `account` names none
    /// (Remove My Name works for a banned account, comment mentions design §1.4).
    public private(set) var sessionAccountID: String?

    /// How this device signed in; nil signed out.
    public private(set) var signInMethod: SignInMethod?
    public private(set) var profile = MessagesProfile()
    /// Own messages not delivered to the server yet: Sign Out says they will be lost.
    public private(set) var unsentCount = 0
    /// 22 base64url characters of this account's key fingerprint (protocol §13), for the code's
    /// `k`. Nil until the device has its keys.
    public private(set) var codeFingerprint: String?
    /// How setting up this device stands while `account` is `.settingUp` (review B3).
    public private(set) var setupStep: MessagesSetupStep = .publishing
    /// Why the session ended, when the server said: the line on "Sign in again", or on the
    /// signed-out Passport after the account was deleted elsewhere. Nil once read.
    public private(set) var sessionEnd: MessagesSessionEnd?
    /// Uploads and downloads under way, by message id: how far each has come (0 to 1).
    public private(set) var transfers: [String: Double] = [:]
    /// Who is typing now, by conversation id, the first to start first. A conversation nobody
    /// types in has no entry. Never stored, and gone with the connection.
    public private(set) var typing: [String: [Friend]] = [:]
    /// Comments whose Delete Messages is still repeating for want of a definite answer (comment
    /// mentions, design §2.2 step 5): an open or reopened thread keeps them hidden.
    public internal(set) var commentsDeleting: Set<UUID> = []
    /// How many pending Deletes were refused in the end so far: an open thread follows it and
    /// reads the new refusals (`readCommentDeleteRefusals`).
    public internal(set) var commentDeleteRefusalCount = 0
    /// The refusals some open thread has not read yet, oldest first, each with its place in the
    /// count. Every open thread reads each one; none takes one from another.
    @ObservationIgnored var commentDeleteRefusals: [(count: Int, comment: UUID)] = []
    /// Each open thread's reader, and the count it has read up to.
    @ObservationIgnored var commentDeleteRefusalReaders: [UUID: Int] = [:]
    /// How many Deletes the server confirmed so far: an open thread follows it and reads the new
    /// confirmations (`readCommentDeleteConfirmations`; Codex round 49, item 2).
    public internal(set) var commentDeleteConfirmCount = 0
    /// The confirmations some open thread has not read yet, oldest first, each with its place in
    /// the count. Every open thread reads each one; none takes one from another.
    @ObservationIgnored var commentDeleteConfirms: [(count: Int, comment: UUID)] = []
    /// Each open thread's confirmation reader, and the count it has read up to.
    @ObservationIgnored var commentDeleteConfirmReaders: [UUID: Int] = [:]
    /// How many pending Deletes Clear History discarded so far: open sheets follow it and read the
    /// cancelled ids (`readCommentDeleteCancellations`; Codex round 53, item 3).
    public internal(set) var commentDeleteCancelCount = 0
    /// The cancellations some open thread has not read yet, oldest first, each with its place in
    /// the count.
    @ObservationIgnored var commentDeleteCancels: [(count: Int, comment: UUID)] = []
    /// Each open thread's cancellation reader, and the count it has read up to.
    @ObservationIgnored var commentDeleteCancelReaders: [UUID: Int] = [:]
    /// How many Remove My Name calls succeeded so far: an open comment sheet follows it and reads
    /// the new removals (`readCommentNameRemovals`; independent round 45, item 2).
    public internal(set) var commentNameRemovalCount = 0
    /// The removals some open comment sheet has not read yet, oldest first, each with its place
    /// in the count.
    @ObservationIgnored var commentNameRemovals: [(count: Int, removal: CommentNameRemoval)] = []
    /// Each open comment sheet's removal reader, and the count it has read up to.
    @ObservationIgnored var commentNameRemovalReaders: [UUID: Int] = [:]
    /// Use Another Device (key-recovery-design §4): whether a scan can work for this phone, the
    /// code screen's state, and the codes the account's other devices show now.
    public private(set) var joinAvailability: JoinAvailability = .none
    public private(set) var joinCode: JoinCodeState = .idle
    public private(set) var pendingJoins: [PendingJoin] = []
    /// Why setup is not moving, for the card's line; nil while it moves.
    public private(set) var setupProblem: SetupProblem?
    /// This device holds the account key a scan brought: Sign Out says it forgets it.
    public private(set) var holdsJoinedKey = false

    @ObservationIgnored let backend: any MessagesBackend
    /// Process-wide countdown effects runner attached at app startup (nil for preview/unit fixtures).
    @ObservationIgnored public private(set) var countdownEffects: CountdownEffectsRunner?
    /// Process-wide countdown intake journal attached at app startup (nil for preview/unit fixtures).
    @ObservationIgnored public private(set) var countdownIntakeJournal: CountdownIntakeJournal?
    @ObservationIgnored private var threads: [String: WeakThread] = [:]
    /// How many times each conversation's messages changed (`messagesCommitted` and
    /// `messagesChanged`), by lowercase id.
    @ObservationIgnored private var messageChanges: [String: Int] = [:]
    /// Lists received so far: a hide set ahead ends only with a list received after it (`settle`).
    @ObservationIgnored private var listGeneration = 0
    /// The change that set each value ahead ("media:" or "mark:" and the id): only it ends it.
    @ObservationIgnored private var aheadTokens: [String: UUID] = [:]
    @ObservationIgnored private var pump: Task<Void, Never>?
    /// When the engine was last told the person is typing, by conversation.
    @ObservationIgnored private var typingTold: [String: ContinuousClock.Instant] = [:]

    init(backend: any MessagesBackend) {
        self.backend = backend
        let events = backend.events()
        pump = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.apply(event)
            }
        }
    }

    isolated deinit { pump?.cancel() }

    func apply(_ event: MessagesBackendEvent) {
        switch event {
        case .account(let state):
            if account != state { account = state }
        case .connection(let state):
            if connection != state { connection = state }
        case .conversations(let list):
            listGeneration += 1
            if conversations != list { conversations = list }
            // A muted conversation keeps its own count in the list but raises no badge
            // (notifications §5: muted rows do not count), except a mention of this account or
            // a reply to it in a muted group, which still alerts and so still counts.
            let now = Date()
            let unread = list.reduce(0) { $0 + ($1.mutedUntil.map { $0 > now } == true ? min($1.unreadMentions, $1.unreadCount) : $1.unreadCount) }
            if unreadCount != unread { unreadCount = unread }
        case .requests(let list):
            if requests != list { requests = list }
        case .friends(let list):
            if friends != list { friends = list }
        case .blocked(let ids):
            if blockedAccountIDs != ids { blockedAccountIDs = ids }
        case .bannedRule(let rule):
            if bannedRule != rule { bannedRule = rule }
        case .sessionAccountID(let id):
            if sessionAccountID != id { sessionAccountID = id }
        case .signInMethod(let method):
            if signInMethod != method { signInMethod = method }
        case .profile(let value):
            if profile != value { profile = value }
        case .photos(let files):
            ProfilePhotos.shared.set(files)
        case .photo(let id, let file):
            ProfilePhotos.shared.put(file, for: id)
        case .unsentCount(let count):
            if unsentCount != count { unsentCount = count }
        case .codeFingerprint(let value):
            if codeFingerprint != value { codeFingerprint = value }
        case .setupStep(let step):
            if setupStep != step { setupStep = step }
        case .sessionEnd(let end):
            if sessionEnd != end { sessionEnd = end }
        case .messagesCommitted(let ids):
            // Mark the committed batch before the network acknowledgement returns (Codex round 46,
            // item 1); the thread reload still waits for `.messagesChanged`.
            for id in ids { messageChanges[id.lowercased(), default: 0] += 1 }
        case .messagesChanged(let id):
            messageChanges[id.lowercased(), default: 0] += 1
            threads[id]?.thread?.reload()
        case .transfer(_, let message, let fraction):
            if transfers[message] != fraction { transfers[message] = fraction }
        case .typing(let id, let people):
            let value = people.isEmpty ? nil : people
            if typing[id] != value { typing[id] = value }
        case .commentsDeleting(let ids):
            if commentsDeleting != ids { commentsDeleting = ids }
        case .commentDeleteRefused(let id):
            commentDeleteRefused(id)
        case .commentDeleteConfirmed(let id):
            commentDeleteConfirmed(id)
        case .commentDeletesCancelled(let ids):
            commentDeletesCancelled(ids)
        case .commentNameRemoved(let commentID, let accountID):
            commentNameRemoved(commentID, accountID: accountID)
        case .joinAvailability(let value):
            if joinAvailability != value { joinAvailability = value }
        case .joinCode(let value):
            if joinCode != value { joinCode = value }
        case .pendingJoins(let list):
            if pendingJoins != list { pendingJoins = list }
        case .setupProblem(let value):
            if setupProblem != value { setupProblem = value }
        case .joinedKey(let value):
            if holdsJoinedKey != value { holdsJoinedKey = value }
        }
    }

    /// How many times this conversation's messages have changed so far (an unsend, a delete, an
    /// arrival). A mention row's tap looks its card up at one count and opens the page only at
    /// the same count (design §3 step 3, "again in the opening turn").
    public func messageChangeCount(for conversationID: String) -> Int { messageChanges[conversationID.lowercased()] ?? 0 }

    // MARK: Lifecycle

    /// Attaches the process-wide `CountdownIntakeJournal` to both the service and its engine.
    /// Engine installation hops to the engine's actor executor so the main thread takes no lock.
    public func attachCountdownIntakeJournal(_ journal: CountdownIntakeJournal?) {
        countdownIntakeJournal = journal
        guard let engine = backend as? MessagesEngine else { return }
        Task { await engine.attachCountdownIntakeJournal(journal) }
    }

    /// Attaches the process-wide `CountdownEffectsRunner` to both the service and its engine.
    /// Engine installation hops to the engine's actor executor so the main thread takes no lock.
    public func attachCountdownEffects(_ runner: CountdownEffectsRunner?) {
        countdownEffects = runner
        guard let engine = backend as? MessagesEngine else { return }
        if let runner {
            engine.beginCountdownEffectsAttach()
            Task { await engine.attachCountdownEffects(runner, fromServiceHop: true) }
        } else {
            Task { await engine.attachCountdownEffects(nil) }
        }
    }

    /// Returns the signed-in account's opaque countdown tag off the main thread, or nil when
    /// signed out or when the per-install secret is unreadable.
    public func countdownAccountTag() async -> String? {
        await (backend as? MessagesEngine)?.countdownAccountTag()
    }

    /// Call when the app becomes active and when it leaves the foreground. The event stream is
    /// held only while active (docs/messages-api.md §6, client rule 1). Nothing runs at launch
    /// before this.
    public func setActive(_ active: Bool) {
        Task { await backend.setActive(active) }
    }

    /// The APNs device token, from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    public func registerPushToken(_ token: Data, sandbox: Bool) {
        Task { await backend.registerPushToken(token, sandbox: sandbox) }
    }

    // MARK: Authorized requests (for features that share Messages' account, like Site Comments)

    /// The API host of this build's environment (`FixedChoices.messagesAPI`).
    public nonisolated var apiBaseURL: URL { backend.apiBaseURL }
    /// The `Plain-Client` header value, for example `ios/412/1`.
    public nonisolated var clientHeader: String { backend.clientHeader }

    /// Sends `request` on Messages' URLSession with `Authorization: Bearer <token>` of the bound
    /// session and the `Plain-Client` header. Returns any HTTP status rather than throwing it.
    /// Throws `.notSignedIn` with no bound session and `.offline` on a transport failure. A 401
    /// `session_invalid` answer ends the session here as it does for Messages' own calls (the
    /// account state becomes `.signInAgain`), and is still returned.
    public nonisolated func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await backend.authorizedData(for: request)
    }

    /// Sends `request` with any session's token, bound or not and banned too (the account's own
    /// Notices, docs/messages-api.md §12b). Throws `.notSignedIn` with no session, a transport's
    /// `URLError` as it is (no connection or a timeout: the caller tells them apart), `.offline`
    /// for any other transport failure; a 401 ends the session as for Messages' own calls.
    public nonisolated func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await backend.accountData(for: request)
    }

    // MARK: Account

    /// The nonce for `ASAuthorizationAppleIDRequest.nonce` (docs/messages-auth.md §4.2). Hash it
    /// with SHA-256 for the request as Apple requires; pass this raw value back to `signInWithApple`.
    public func appleNonce() async throws -> String { try await backend.appleNonce(purpose: .signIn) }

    /// Finishes Sign in with Apple. Throws `.inviteRequired` for a new account behind the invite
    /// gate: show the code field and call again with `inviteCode` (the same token and nonce).
    /// `name` is the one Apple shared (only on the first sign-in with that Apple Account): a new
    /// account keeps it as its profile's name until the person changes it.
    public func signInWithApple(
        identityToken: String, authorizationCode: String, nonce: String, inviteCode: String? = nil, name: String? = nil
    ) async throws {
        try await backend.signInWithApple(
            identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, inviteCode: inviteCode, name: name
        )
    }

    /// Plain Dev against the dev server only: an account without Apple, for tests and the
    /// simulator (docs/decisions.md, "Messages: dev sign-in"). Throws `.notAllowed` elsewhere.
    public func signInForDevelopment(name: String) async throws { try await backend.signInForDevelopment(name: name) }

    public func checkHandle(_ handle: String) async throws -> HandleAvailability { try await backend.checkHandle(handle) }
    public func setHandle(_ handle: String) async throws { try await backend.setHandle(handle) }

    /// Signs out and removes Messages' data and keys from this device. Offline, the data goes at
    /// once and the server is told when Plain next can reach it (review M15).
    public func signOut() async throws { try await backend.signOut() }

    /// Sets Messages up again on this iPhone with a new account key, after the person chose to
    /// (`setupStep == .keyMissing`). Throws `.reauthRequired` when the sign-in is not fresh:
    /// reauthenticate, then call again.
    public func replaceAccountKey() async throws { try await backend.replaceAccountKey() }

    /// Try Again: setup runs once more.
    public func retrySetup() { Task { await backend.retrySetup() } }

    // MARK: Use Another Device (key-recovery-design §4)

    /// Asks whether a scan can work for this phone (the card's Use Another Device).
    public func refreshJoinAvailability() { Task { await backend.refreshJoinAvailability() } }
    /// The code screen opened (`isPad`: the code names the device's kind for the other screen).
    public func startJoinCode(isPad: Bool) { Task { await backend.startJoinCode(isPad: isPad) } }
    /// The code screen closed: its codes end, and the other devices' rows go.
    public func stopJoinCode() { Task { await backend.stopJoinCode() } }
    /// The codes the account's other devices show now (a device opening Plain after the event).
    public func refreshLiveJoins() { Task { await backend.refreshLiveJoins() } }
    /// A scanned join code: what to ask, or why not.
    public func inspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest { try await backend.inspectJoin(text: text) }
    /// Allow, after Face ID or the passcode: sends the sealed key and waits for the new device.
    public func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome { try await backend.allowJoin(request) }

    /// The session-ended line was read.
    public func clearSessionEnd() {
        sessionEnd = nil
        Task { await backend.clearSessionEnd() }
    }

    /// After `.differentAccount`: erase this device's Messages data and use the account just
    /// signed in to, or keep everything as it was.
    public func confirmAccountSwitch() async throws { try await backend.confirmAccountSwitch() }
    public func cancelAccountSwitch() async { await backend.cancelAccountSwitch() }

    /// iOS woke Plain in the background (`BGAppRefreshTask`): keeps prekeys fresh so friends can
    /// still write after weeks without Plain open, and finishes a sign-out that was offline.
    public func backgroundRefresh() async { await backend.backgroundRefresh() }

    // MARK: People and requests

    /// Exact match only (docs/messages-api.md §4). Throws `.notFound`.
    public func lookUp(handle: String) async throws -> Friend { try await backend.lookUp(handle: handle) }

    /// The DM with this person, created if this device has none. The first message sent into a
    /// new one is the request the other side sees.
    public func openConversation(with friend: Friend) async throws -> String {
        try await backend.openConversation(withAccount: friend.id)
    }

    public func accept(_ request: FriendRequest) async throws { try await backend.accept(requestID: request.id) }
    public func delete(_ request: FriendRequest) async throws { try await backend.delete(requestID: request.id) }
    public func block(accountID: String) async throws {
        try await backend.setBlocked(true, accountID: accountID)
    }
    public func unblock(accountID: String) async throws { try await backend.setBlocked(false, accountID: accountID) }

    /// The device's block list with handles resolved, `isBlocked` true on each.
    public func blockedPeople() async throws -> [Friend] { try await backend.blockedPeople() }

    // MARK: Safety and preferences

    /// Reports messages (docs/messages-protocol.md §12, docs/messages-moderation.md §5.1). The
    /// report is built from the evidence this device kept for each message, each applied edit
    /// included with its message's role, signed, stored, then sent. True: the server took it.
    /// False: it is queued on this device and sends by itself. Throws `.rateLimited`, `.banned`,
    /// `.notFound` when a chosen message's evidence is gone (older than 30 days), or `.tooLong`
    /// when the chosen messages and their edits make more than 10 items. Context is trimmed to
    /// the limits by itself. `seenThroughSeq` is `MessagesThread.latestSeq` as it was when the
    /// reporter looked: evidence that landed later (an edit while the sheet is open) is not sent.
    public func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64? = nil
    ) async throws -> Bool {
        try await backend.report(
            conversationID: conversationID, category: category, note: note, reportedAccountIDs: reportedAccountIDs,
            chosenMessageIDs: chosenMessageIDs, contextMessageIDs: contextMessageIDs, seenThroughSeq: seenThroughSeq
        )
    }

    /// The read-receipts switch (plan §5): on by default, off both ways.
    public func readReceipts() async -> Bool { await backend.readReceipts() }

    /// Sets the switch on this device and tells the account's other devices (`sync prefs`).
    public func setReadReceipts(_ on: Bool) async throws { try await backend.setReadReceipts(on) }

    /// Asks the server for the account's status: the ban's rule, or nil when the account is
    /// active. Refreshes `bannedRule`.
    @discardableResult
    public func banRule() async throws -> Int? {
        let rule = try await backend.banRule()
        if bannedRule != rule { bannedRule = rule }
        return rule
    }

    // MARK: One conversation

    /// The conversation's messages, paged. One shared instance per conversation while anything
    /// holds it; it loads its first window at once.
    public func thread(for conversationID: String) -> MessagesThread {
        if let thread = threads[conversationID]?.thread { return thread }
        let thread = MessagesThread(conversationID: conversationID, backend: backend)
        threads = threads.filter { $0.value.thread != nil }
        threads[conversationID] = WeakThread(thread: thread)
        thread.reload()
        return thread
    }

    /// Sends. The bubble is in the thread before this returns (`sendMs`, optimistic); the outbox
    /// delivers it and retries by itself. Returns the message's id.
    @discardableResult
    public func send(_ message: OutgoingMessage, in conversationID: String) -> String {
        let (id, now) = showOptimistic(message, in: conversationID)
        save(message, id: id, sentAt: now, in: conversationID)
        return id
    }

    /// The conversation a generic notification row names by its push ref (a tap at a cold
    /// launch, before the list has loaded; review N3). Nil when this account has no such one.
    public func conversationID(forPushThread thread: String) async -> String? {
        await backend.conversationID(forPushThread: thread)
    }

    /// What became of an inline reply typed on a notification.
    public enum NotificationReply: Equatable, Sendable {
        /// It left the device.
        case sent
        /// Stored; the outbox sends it on its next run.
        case queued
        /// It could not be stored as a message: it is the conversation's draft, or (nil) becomes
        /// the draft once a connection finds the conversation.
        case keptAsDraft(conversationID: String?)
        /// Nothing could keep it: the text exists only in this answer.
        case notKept
    }

    /// An inline reply from a notification (notifications §5), with Plain in the background or
    /// not running at all. The row's conversation id, or the conversation its push ref names,
    /// found once the engine is up (a generic "New message" row carries no id; review N3). The
    /// message is stored, then the outbox runs until it has left or `seconds` pass. A reply that
    /// cannot be stored is kept as a draft, so nothing typed is lost without notice.
    public func replyFromNotification(
        _ text: String, conversationID direct: String?, pushThread: String, within seconds: TimeInterval
    ) async -> NotificationReply {
        let found: String? = if let direct { direct } else { await backend.conversationID(forPushThread: pushThread) }
        if let found {
            // The store's own change reloads an open thread: no optimistic bubble that could be
            // left on "Sending" with nothing behind it.
            let now = Date()
            let id = Identifiers.makeClientID(nowMs: UInt64(max(0, now.timeIntervalSince1970 * 1000))).uuidString
            if await backend.send(OutgoingMessage(text: text), id: id, sentAt: now, conversationID: found) {
                return await backend.sendDueNow(within: seconds) ? .sent : .queued
            }
        }
        return await backend.keepNotificationReply(text, conversationID: found, pushThread: pushThread) ? .keptAsDraft(conversationID: found) : .notKept
    }

    private func showOptimistic(_ message: OutgoingMessage, in conversationID: String) -> (id: String, at: Date) {
        let now = Date()
        let id = Identifiers.makeClientID(nowMs: UInt64(max(0, now.timeIntervalSince1970 * 1000))).uuidString
        if let me = account.account {
            let thread = threads[conversationID]?.thread
            var item = MessageItem(
                id: id, conversationID: conversationID,
                sender: .init(accountID: me.id, handle: me.handle, isMe: true), sentAt: now,
                content: Self.optimisticContent(message),
                reply: message.replyTo.flatMap { target in thread?.quote(of: target) }, delivery: .sending
            )
            // The ring is there from the tap, provisional until the server answers
            // (chat-timer-plan §14 P1): no pop when the stored copy replaces it.
            if let c = message.countdown, message.attachments.isEmpty {
                item.countdown = MessageCountdown(
                    key: "", phase: .running, end: now.addingTimeInterval(TimeInterval(c.durationS)), durationS: c.durationS, extensions: 0,
                    answers: [], myAnswer: nil, isMine: true, isProvisional: true
                )
                // Nothing typed: the words say it, beside a link's card when there is one, as the
                // stored copy will (Neon review B #8).
                if message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if case .card(let card, _) = item.content { item.content = .card(card, text: c.emptyText) } else { item.content = .text(c.emptyText) }
                }
            }
            thread?.insertOptimistic(item)
        }
        return (id, now)
    }

    /// What the bubble shows before the store answers: the picked items with their small
    /// pictures, uploading.
    nonisolated static func optimisticContent(_ message: OutgoingMessage) -> MessageItem.Content {
        let text = message.text.isEmpty ? nil : message.text
        let items = message.attachments.enumerated().map { index, a in
            MessageAttachment(
                index: index, kind: a.kind == .photo ? .photo : a.kind == .video ? .video : .file, width: a.width ?? 0, height: a.height ?? 0,
                durationMs: a.durationMs, thumb: a.thumb, file: a.kind == .file ? nil : a.file, state: .uploading, name: a.name,
                mimeType: a.mimeType ?? "application/octet-stream",
                byteSize: Int64((try? a.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            )
        }
        if let file = items.first, file.kind == .file { return .file(file, text: text) }
        if !items.isEmpty { return .media(items, text: text) }
        return message.card.map { .card($0, text: text) } ?? .text(message.text)
    }

    /// Stores a send. One that could not be stored shows "Not Delivered" and keeps what it
    /// carries, so Retry stores it again (it never sits on "Sending" with nothing behind it).
    private func save(_ message: OutgoingMessage, id: String, sentAt: Date, in conversationID: String) {
        Task {
            guard await !backend.send(message, id: id, sentAt: sentAt, conversationID: conversationID) else { return }
            threads[conversationID]?.thread?.markUnsaved(id, message: message, sentAt: sentAt)
        }
    }

    /// Sends what the outbox holds now, while Plain is in the background (an inline reply from a
    /// notification). True once no own message is left on its way.
    public func sendDueNow(within seconds: TimeInterval) async -> Bool {
        await backend.sendDueNow(within: seconds)
    }

    /// Tries a "Not Delivered" message again.
    public func retry(_ message: MessageItem) {
        if let thread = threads[message.conversationID]?.thread, let unsaved = thread.takeUnsaved(message.id) {
            return save(unsaved.message, id: message.id, sentAt: unsaved.sentAt, in: message.conversationID)
        }
        Task { await backend.retry(messageID: message.id, conversationID: message.conversationID) }
    }

    /// Throws `.tooLate` outside the 15 minutes or after 5 edits, `.tooLong` over the text limit.
    public func edit(_ message: MessageItem, text: String, mentions: [OutgoingMention] = []) async throws {
        try await backend.edit(messageID: message.id, conversationID: message.conversationID, text: text, mentions: mentions)
    }

    /// Loads an attachment that waits for a tap (a large video, a file).
    public func loadAttachment(_ message: MessageItem, index: Int) {
        Task { await backend.loadAttachment(messageID: message.id, index: index, conversationID: message.conversationID) }
    }

    /// Throws `.tooLate` after 2 minutes (`MessagesRules.unsendWindowMs`).
    public func unsend(_ message: MessageItem) async throws {
        try await backend.unsend(messageID: message.id, conversationID: message.conversationID)
    }

    /// Sets this account's reaction on a message; nil removes it. One reaction per person.
    public func react(_ emoji: String?, to message: MessageItem) async throws {
        try await backend.react(emoji: emoji, messageID: message.id, conversationID: message.conversationID)
    }

    /// Answers a countdown (In, Late, Can't; nil takes the answer back) (chat-timer-plan §13.2).
    /// When `countdownEffects` is attached, routes through the runner first so Can't / In / Late
    /// fast paths run at once before awaiting network work (l2-design-plan §5.2 items 5–6).
    public func answerCountdown(_ answer: CountdownAnswer?, to message: MessageItem) async throws {
        if let runner = countdownEffects, let key = message.countdown?.key, !key.isEmpty {
            if answer == .out {
                await runner.handleCant(key: key, fromRow: false)
            } else {
                await runner.handleAnswer(answer, for: key, fromRow: false)
            }
            return
        }
        try await backend.answerCountdown(answer, messageID: message.id, conversationID: message.conversationID)
    }

    /// The sender's +5 Min or Cancel Countdown (chat-timer-plan §13.1); `words` is what the change
    /// message says ("+5 min", "Cancelled the countdown").
    public func changeCountdown(_ change: CountdownChange, of message: MessageItem, words: String) async throws {
        try await backend.changeCountdown(messageID: message.id, conversationID: message.conversationID, change: change, words: words)
    }

    /// An answer from a notification's button (chat-timer-plan §5.2): by ids, Plain may have just
    /// been launched in the background.
    public func answerCountdown(_ answer: CountdownAnswer, messageID: String, conversationID: String) async throws {
        if let runner = countdownEffects,
           let key = await backend.countdownKey(messageID: messageID, conversationID: conversationID),
           !key.isEmpty
        {
            if answer == .out {
                await runner.handleCant(key: key, fromRow: false)
            } else {
                await runner.handleAnswer(answer, for: key, fromRow: false)
            }
            return
        }
        try await backend.answerCountdown(answer, messageID: messageID, conversationID: conversationID)
    }

    public func ownCountdownCounts(conversationID: String) async -> (hour: Int, day: Int) {
        await backend.ownCountdownCounts(conversationID: conversationID)
    }

    /// Every open conversation reads again: a wall-clock change moves where a countdown's end
    /// falls on this phone's clock.
    public func reloadOpenThreads() {
        for entry in threads.values { entry.thread?.reload() }
    }

    /// Whether the engine is reading the queue now: reminders wait for it (§14.8 R2).
    public func countdownCatchingUp() async -> Bool { await backend.countdownCatchingUp() }
    public func countdownDrainsCompleted() async -> Int { await backend.countdownDrainsCompleted() }
    public func countdownCatchUp() async { await backend.countdownCatchUp() }

    /// The Live Activities push-to-start token, nil while they are off (countdowns tier B).
    public func registerActivityToken(_ token: Data?) {
        Task { await backend.registerActivityToken(token) }
    }

    public func countdownNudgeHandles(key: String, conversationID: String) async -> [String] {
        await backend.countdownNudgeHandles(key: key, conversationID: conversationID)
    }

    /// Removes a message from this device only.
    public func deleteLocally(_ message: MessageItem) {
        if let thread = threads[message.conversationID]?.thread, thread.takeUnsaved(message.id) != nil {
            return thread.dropOptimistic(message.id)
        }
        Task { await backend.deleteLocally(messageID: message.id, conversationID: message.conversationID) }
    }

    /// Accept on a key change row ("Ana's identity changed."): her new key is trusted, what
    /// she sent meanwhile shows, and what waited for her goes. Every device of the account
    /// follows.
    /// `devicesOnly`: what the row showed ("Ana's devices changed.").
    public func acceptKeyChange(of accountID: String, devicesOnly: Bool) {
        Task { await backend.acceptKeyChange(accountID: accountID, devicesOnly: devicesOnly) }
    }

    // MARK: Conversation state

    public func draft(for conversationID: String) async -> String { await backend.draft(conversationID: conversationID) }

    /// Kept on this device. The empty string clears it.
    public func setDraft(_ text: String, mentions: [OutgoingMention] = [], for conversationID: String) {
        Task { await backend.setDraft(text, mentions: mentions, conversationID: conversationID) }
    }

    /// Call when a conversation comes on screen and when it leaves. While visible, what arrives
    /// is read at once and the server holds its pushes.
    public func setVisible(_ visible: Bool, conversationID: String) {
        if visible { visibleConversationID = conversationID } else if visibleConversationID == conversationID { visibleConversationID = nil }
        Task { await backend.setVisible(visible, conversationID: conversationID) }
    }

    /// Moves with every change of messages: the countdowns' reminder pass observes it.
    public private(set) var countdownRevision = 0

    /// The conversation on screen now, if any: a countdown's reminder is not shown over its own chat
    /// (chat-timer-plan §5.2), where the bubble's "Now" says it.
    @ObservationIgnored public private(set) var visibleConversationID: String?

    /// The composer's text changed and is not empty (true, on every change), or the field was
    /// cleared (false). Sending a message and leaving the conversation end it by themselves.
    public func setTyping(_ typing: Bool, conversationID: String) {
        // A keystroke costs a lookup here: the engine hears "typing" once a second at most
        // (it sends one every 5 s), and "stopped" only after a "typing".
        let now = ContinuousClock.now
        if typing {
            if let told = typingTold[conversationID], now - told < .seconds(1) { return }
            typingTold[conversationID] = now
        } else {
            guard typingTold.removeValue(forKey: conversationID) != nil else { return }
        }
        Task { await backend.setTyping(typing, conversationID: conversationID) }
    }

    public func markRead(_ conversationID: String) {
        Task { await backend.markRead(conversationID: conversationID) }
    }

    /// `until` nil unmutes; `.distantFuture` mutes always.
    public func setMuted(until: Date?, conversationID: String) async throws {
        try await backend.setMuted(until: until, conversationID: conversationID)
    }

    /// Pins or unpins the conversation on every device of the account.
    public func setPinned(_ pinned: Bool, conversationID: String) {
        Task { await backend.setPinned(pinned, conversationID: conversationID) }
    }

    /// Hide Media: the chat's photos, videos, files and links stay covered until shown.
    public func setHidesMedia(_ on: Bool, conversationID: String) {
        let id = conversationID.lowercased(), key = "media:" + id, token = UUID()
        hidesMediaAhead[id] = on
        aheadTokens[key] = token
        let since = listGeneration
        Task {
            let stored = await backend.setHidesMedia(on, conversationID: conversationID)
            await settle(conversationID: id, hides: on, stored: stored, listSince: since, isCurrent: { $0.aheadTokens[key] == token }) { list in
                list.hidesMedia == on
            } thread: { _ in true } end: {
                $0.hidesMediaAhead[id] = nil
                $0.aheadTokens[key] = nil
            }
        }
    }

    /// Marks a message hidden on every device of the account, or takes the mark away.
    public func setHidden(_ hidden: Bool, messageID: String, conversationID: String) {
        let id = messageID.lowercased(), chat = conversationID.lowercased(), key = "mark:" + id, token = UUID()
        hiddenAhead[id] = HiddenAhead(conversationID: chat, hidden: hidden)
        aheadTokens[key] = token
        let since = listGeneration
        Task {
            let stored = await backend.setHidden(hidden, messageID: messageID, conversationID: conversationID)
            await settle(conversationID: chat, hides: hidden, stored: stored, listSince: since, isCurrent: { $0.aheadTokens[key] == token }) { list in
                // The list's marks and its line come from one read: the mark there, the line too.
                list.hiddenMessageIDs.contains { $0.lowercased() == id } == hidden
            } thread: { messages in
                // An unsent message holds nothing left to hide: its "Message unsent" row is safe.
                messages.first { $0.id.lowercased() == id }.map { item in
                    if case .unsent = item.content, hidden { return true }
                    return item.isHidden == hidden
                } ?? true
            } end: {
                $0.hiddenAhead[id] = nil
                $0.aheadTokens[key] = nil
            }
        }
    }

    // MARK: Hiding, ahead of the store

    /// A Hide or Unhide made on this device that the published messages may not show yet.
    public struct HiddenAhead: Equatable, Sendable {
        public var conversationID: String
        public var hidden: Bool
    }

    /// Hide Media and Hide as set on this device, until the store's write is published: every
    /// reader (a conversation, the list, its search, Report) applies them in the tap's frame,
    /// not after the round trip (docs/decisions.md, "Hidden messages"). Keyed by conversation
    /// and by message id, both lowercased; each goes once the published list and the chat's open
    /// thread show it (`settle`).
    public private(set) var hidesMediaAhead: [String: Bool] = [:]
    public private(set) var hiddenAhead: [String: HiddenAhead] = [:]

    /// When a value set ahead ends (Codex code round 5: never on time alone). A hide ends only
    /// once a list published after the tap and the chat's open thread, read again after the
    /// write, both show it; a hide the store did not take stays for as long as this process runs
    /// (fail closed: covered, nothing shown without the ask). An unhide the store did not take
    /// ends at once, and one the published state never shows (another phone hid it again) ends
    /// after `messagesHiddenUnhideWaits` tries: either way what the store says, covered, wins.
    /// A newer change of the same thing takes over: only the change that set the value ahead may
    /// end it (`isCurrent`, a token per change, never the value: on, off, on again is three).
    private func settle(
        conversationID: String, hides: Bool, stored: Bool, listSince: Int,
        isCurrent: (MessagesService) -> Bool, list: (ConversationSummary) -> Bool,
        thread: ([MessageItem]) -> Bool, end: (MessagesService) -> Void
    ) async {
        guard stored else {
            if !hides, isCurrent(self) { end(self) }
            return
        }
        var tries = 0
        while isCurrent(self) {
            var threaded = true
            if let open = threads.first(where: { $0.key.lowercased() == conversationID })?.value.thread {
                threaded = await open.refresh() && thread(open.messages)
            }
            // Judged after the last wait: the list as it is now.
            let listed = listGeneration > listSince && (conversations.first { $0.id.lowercased() == conversationID }.map(list) ?? true)
            if listed, threaded {
                if isCurrent(self) { end(self) }
                return
            }
            tries += 1
            if !hides, tries >= FixedChoices.messagesHiddenUnhideWaits {
                if isCurrent(self) { end(self) }
                return
            }
            try? await Task.sleep(for: .seconds(FixedChoices.messagesHiddenAheadSeconds))
        }
    }

    /// A Hide (or Hide Media) set here is still on its way into this chat's published messages:
    /// a reader that cannot tell which message it touches holds back what it would show.
    public func hidesAhead(in conversationID: String, published hidesMedia: Bool) -> Bool {
        let id = conversationID.lowercased()
        if hidesMediaAhead[id] == true, !hidesMedia { return true }
        return hiddenAhead.values.contains { $0.conversationID == id && $0.hidden }
    }

    /// Marks the conversation unread (or not) on every device of the account.
    public func setMarkedUnread(_ unread: Bool, conversationID: String) {
        Task { await backend.setMarkedUnread(unread, conversationID: conversationID) }
    }

    /// Removes the conversation from this account's devices. Others keep theirs.
    public func deleteConversation(_ conversationID: String) async throws {
        try await backend.deleteConversation(conversationID: conversationID)
    }

    private struct WeakThread { weak var thread: MessagesThread? }
}

/// One conversation's messages, a window at a time: the newest `pageSize` first, older ones on
/// `loadEarlier()`. Get it from `MessagesService.thread(for:)` and keep it while the conversation
/// is open.
@Observable
@MainActor
public final class MessagesThread {
    public static let pageSize = 60

    public let conversationID: String
    /// Oldest first. Ids are stable from the send tap on, so one batched diff per update works.
    public private(set) var messages: [MessageItem] = []
    public private(set) var hasEarlier = false
    /// False until the first window has been read from the store.
    public private(set) var isLoaded = false
    /// The highest conversation `seq` this device had processed when `messages` was last read.
    /// A report sheet keeps the value it opened with and passes it as `seenThroughSeq`.
    public private(set) var latestSeq: Int64 = 0

    /// Every account this one blocked, not only friends.
    public private(set) var blockedAccountIDs: Set<String> = []
    /// The rule the ban names (docs/messages-moderation.md §7.4), when `account` is `.banned`
    /// and the server said which.
    public private(set) var bannedRule: Int?

    /// How this device signed in; nil signed out.
    public private(set) var signInMethod: SignInMethod?
    public private(set) var profile = MessagesProfile()
    /// Own messages not delivered to the server yet: Sign Out says they will be lost.
    public private(set) var unsentCount = 0
    /// 22 base64url characters of this account's key fingerprint (protocol §13), for the code's
    /// `k`. Nil until the device has its keys.
    public private(set) var codeFingerprint: String?

    @ObservationIgnored let backend: any MessagesBackend
    @ObservationIgnored private var limit = MessagesThread.pageSize
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var optimistic: [MessageItem] = []
    @ObservationIgnored private var unsaved: [String: (message: OutgoingMessage, sentAt: Date)] = [:]

    init(conversationID: String, backend: any MessagesBackend) {
        self.conversationID = conversationID
        self.backend = backend
    }

    /// Reads one more page of older messages. Returns when they are in `messages`.
    public func loadEarlier() async {
        guard hasEarlier else { return }
        limit += Self.pageSize
        await load()
    }

    public func message(_ id: String) -> MessageItem? { messages.first { $0.id == id } }

    func reload() {
        Task { await load() }
    }

    func insertOptimistic(_ item: MessageItem) {
        optimistic.append(item)
        messages.append(item)
    }

    /// A send the store did not take: its bubble says "Not Delivered", and Retry stores it again.
    func markUnsaved(_ id: String, message: OutgoingMessage, sentAt: Date) {
        unsaved[id] = (message, sentAt)
        guard let i = optimistic.firstIndex(where: { $0.id == id }) else { return }
        optimistic[i].delivery = .failed
        if let j = messages.firstIndex(where: { $0.id == id }) { messages[j].delivery = .failed }
    }

    /// The unsaved send behind a "Not Delivered" bubble, taken for a Retry or a Cancel. Its
    /// bubble goes back to "Sending".
    func takeUnsaved(_ id: String) -> (message: OutgoingMessage, sentAt: Date)? {
        guard let entry = unsaved.removeValue(forKey: id) else { return nil }
        if let i = optimistic.firstIndex(where: { $0.id == id }) { optimistic[i].delivery = .sending }
        if let j = messages.firstIndex(where: { $0.id == id }) { messages[j].delivery = .sending }
        return entry
    }

    func dropOptimistic(_ id: String) {
        optimistic.removeAll { $0.id == id }
        messages.removeAll { $0.id == id }
    }

    /// A reply's quote before the store has it: hidden as its marked target is, so covering the
    /// target covers the quote too (Hide Media's targets are judged where the quote shows).
    func quote(of id: String) -> MessageItem.ReplyQuote? {
        message(id).map { .init(messageID: id, sender: $0.sender, text: $0.text, isHidden: $0.isHidden) }
    }

    /// Reads the window again and waits for it. False when a newer read started meanwhile, so
    /// what `messages` holds is not yet this read's.
    func refresh() async -> Bool { await load() }

    @discardableResult
    private func load() async -> Bool {
        generation += 1
        let mine = generation
        let page = await backend.messages(conversationID: conversationID, limit: limit)
        // A newer read started meanwhile: its answer wins.
        guard mine == generation else { return false }
        // An optimistic bubble stays until the store has it.
        let stored = Set(page.items.map(\.id))
        optimistic.removeAll { stored.contains($0.id) }
        let merged = page.items + optimistic
        if messages != merged { messages = merged }
        if hasEarlier != page.hasEarlier { hasEarlier = page.hasEarlier }
        if latestSeq != page.latestSeq { latestSeq = page.latestSeq }
        if !isLoaded { isLoaded = true }
        return true
    }
}

/// Notices' live transport (docs/messages-api.md §12b): Messages' session, any of the
/// account's. In this file: a `Sendable` conformance must sit beside the class.
extension MessagesService: NoticesTransport {}

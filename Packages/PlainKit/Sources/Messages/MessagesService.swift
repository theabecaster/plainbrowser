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
    /// The launch argument that makes the app use `preview()`. Debug builds only: Release never
    /// reads it (App Store audit A13).
    public nonisolated static let fixturesArgument = "-PlainMessagesFixtures"
    public nonisolated static var wantsFixtures: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(fixturesArgument)
        #else
        false
        #endif
    }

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

    /// The quick reactions' row: the defaults, adapted to the emoji this account reacts with
    /// (`ReactionUses.quickRow`; any-emoji-reactions). Ready before any hold: the menu reads it.
    public private(set) var quickReactions = QuickReactions.defaults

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
    /// Bumped, by lowercased conversation id, whenever a chat's messages or gallery pins change:
    /// an open gallery reads what it has loaded again.
    public private(set) var galleryRevisions: [String: Int] = [:]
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
    /// True while a remembered explicit Sign Out intent quarantines the current session: the UI
    /// shows `.loading` while Sign Out finishes, and notifications/badge treat the account as signed out.
    public private(set) var isSignOutQuarantined = false

    @ObservationIgnored let backend: any MessagesBackend
    /// Plain Team's account and key on this server (`FixedChoices.plainTeam`); nil: none.
    @ObservationIgnored public var plainTeamAnchor: FixedChoices.PlainTeamAnchor?
    /// Whether Plain Team's key as this phone pinned it is the shipped one: read from the store
    /// whenever the conversations change, so a chat knows it before its first frame (nil: not
    /// known yet, no key pinned or no Plain Team on this server).
    public internal(set) var plainTeamTrust: Bool?
    /// The cloud's offer as last read in this run (outer nil: not read yet).
    @ObservationIgnored public internal(set) var lastTeamAssist: TeamAssistOffer??
    /// Plain Team trust reads: each takes a ticket; only a newer one than the last kept is kept.
    @ObservationIgnored var plainTeamTrustTickets = 0
    @ObservationIgnored var plainTeamTrustKept = 0
    /// Where Plain Team's help log lives on this phone: inside Messages' own folder, so signing
    /// out or deleting the account erases it with everything else (design §10.1).
    @ObservationIgnored public var teamHelpDirectory: URL?
    /// The help log's one owner on this phone: every help chat reads and writes through it, and
    /// the service erases through it (Codex r22, r23). It reads and writes nothing while the
    /// engine owes an erase or cannot say.
    @ObservationIgnored public let teamLog: TeamLogStore
    /// Plain Team's AI answers (`team_a`) as they arrive; the help chat keeps only those it waits for.
    @ObservationIgnored public var onTeamAnswer: (@MainActor (TeamAnswer) -> Void)?
    /// Reads the answers Plain Team's chat shows (its owner sets it): they live in the help log,
    /// not among the messages.
    @ObservationIgnored public var shownTeamAnswers: (@MainActor (String) async -> [ReportedAnswer])?
    /// Time to drop envelopes past their 30 days: the help chats held open drop their own.
    @ObservationIgnored public var onTeamEvidenceExpiry: (@MainActor () -> Void)?
    /// Every change of the account's state (sign-in, sign-out, a deleted account): Plain Team's
    /// help chats end with the account they belong to.
    @ObservationIgnored public var onAccountChange: (@MainActor (MessagesAccountState) -> Void)?
    /// The chat with Plain Team was deleted, here or on another phone: help chats held open end
    /// here (their log is erased by the service, `eraseTeamHelpIfOwed`).
    /// The leases given are those of the chats to close; nil: every help chat.
    @ObservationIgnored public var onTeamChatCleared: (@MainActor (Set<Int>?) -> Void)?
    /// The last call queued on the help log's owner (`inTeamLog`).
    @ObservationIgnored var teamLogTail: Task<Void, Never>?
    /// Ends when every call queued on the help log's owner so far has run: a help chat opens its
    /// log after them (Codex r29).
    public var teamLogQueued: Task<Void, Never>? { teamLogTail }
    /// The waits between tries of a help-log erase that cannot finish yet (reviews r24, r25); the
    /// last repeats while the account stays. Tests shorten them.
    @ObservationIgnored var teamHelpEraseRetries: [Duration] = [
        .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(60), .seconds(120),
    ]
    /// Process-wide countdown effects runner attached at app startup (nil for preview/unit fixtures).
    @ObservationIgnored public private(set) var countdownEffects: CountdownEffectsRunner?
    /// Process-wide countdown intake journal attached at app startup (nil for preview/unit fixtures).
    @ObservationIgnored public private(set) var countdownIntakeJournal: CountdownIntakeJournal?
    @ObservationIgnored private var threads: [String: WeakThread] = [:]
    /// How many times each conversation's messages changed (`messagesCommitted` and
    /// `messagesChanged`), by lowercase id.
    @ObservationIgnored private var messageChanges: [String: Int] = [:]
    /// Maximum number of removal entries retained per conversation in `galleryRemovals`.
    nonisolated static let galleryRemovalLogLimit = 256
    private struct GalleryRemovalEntry {
        var seq: Int
        var messages: [UUID]
    }
    /// Monotonic removal sequence per lowercased conversation id (`galleryRemoved(in:since:)`).
    @ObservationIgnored private var galleryRemovalSeq: [String: Int] = [:]
    /// Bounded per-conversation removal log, ascending by `seq`.
    @ObservationIgnored private var galleryRemovals: [String: [GalleryRemovalEntry]] = [:]
    /// Lists received so far: a hide set ahead ends only with a list received after it (`settle`).
    @ObservationIgnored private var listGeneration = 0
    /// The change that set each value ahead ("media:" or "mark:" and the id): only it ends it.
    @ObservationIgnored private var aheadTokens: [String: UUID] = [:]
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var quarantinePump: Task<Void, Never>?
    /// When the engine was last told the person is typing, by conversation.
    @ObservationIgnored private var typingTold: [String: ContinuousClock.Instant] = [:]

    init(backend: any MessagesBackend) {
        self.backend = backend
        teamLog = TeamLogStore(
            gate: backend.teamLogGate ?? TeamLogGate(),
            eraseState: { [backend] in await backend.teamHelpEraseState() },
            acknowledge: { [backend] in await backend.teamHelpErased($0) }
        )
        let events = backend.events()
        pump = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.apply(event)
            }
        }
        let quarantine = backend.signOutQuarantinedStream()
        quarantinePump = Task { [weak self] in
            for await quarantined in quarantine {
                guard let self else { return }
                if self.isSignOutQuarantined != quarantined { self.isSignOutQuarantined = quarantined }
            }
        }
    }

    isolated deinit {
        pump?.cancel()
        quarantinePump?.cancel()
    }

    func apply(_ event: MessagesBackendEvent) {
        switch event {
        case .account(let state):
            if account != state {
                // Signed out, or another account (review r27): the help log's leases, held writes
                // and erase under way end with the account, so nothing in flight writes it again.
                // Only on leaving a ready account: at launch nothing is in flight, and a chat
                // opened right away keeps its lease.
                if account.isReady, !state.isReady || state.account?.id != account.account?.id {
                    // At once: a help chat made before this, whose open reaches the log's owner
                    // after the retire, still opens as the account that left (job 20).
                    teamLog.leave()
                    inTeamLog { await $0.retire(left: true) }
                }
                // Another account's Plain Team trust and offer are not this one's: read again.
                if state.account?.id != account.account?.id {
                    plainTeamTrust = nil
                    lastTeamAssist = nil
                    // A read for the account that left is never kept.
                    plainTeamTrustKept = plainTeamTrustTickets
                    // Another account's emoji are not this one's: the defaults until its own come.
                    if quickReactions != .defaults { quickReactions = .defaults }
                    if !transfers.isEmpty { transfers = [:] }
                }
                account = state
                if case .signedOut = state { galleryRemovals.removeAll() }
                onAccountChange?(state)
                // A delete from another phone applied while nothing listened (a relaunch) is
                // still owed its erase.
                if state.isReady {
                    eraseTeamHelpIfOwed()
                    expireTeamEvidence()
                }
            }
        case .connection(let state):
            if connection != state { connection = state }
        case .conversations(let list):
            listGeneration += 1
            // The trust first: a Plain Team row shows only once it is known (`MessagesServiceModel`).
            refreshPlainTeamTrust(then: list)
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
        case .profile:
            refreshProfile()
        case .photos(let files):
            let changed = ProfilePhotos.shared.files != files
            ProfilePhotos.shared.set(files)
            // A countdown card shows its sender's photo: a new one redraws it.
            if changed, let runner = countdownEffects { Task { await runner.schedulePass() } }
        case .photo(let id, let file):
            let changed = ProfilePhotos.shared.file(for: id) != file
            ProfilePhotos.shared.put(file, for: id)
            if changed, let runner = countdownEffects { Task { await runner.schedulePass() } }
        case .unsentCount(let count):
            if unsentCount != count { unsentCount = count }
        case .codeFingerprint(let value):
            if codeFingerprint != value { codeFingerprint = value }
        case .setupStep(let step):
            if setupStep != step { setupStep = step }
        case .sessionEnd(let end):
            if sessionEnd != end { sessionEnd = end }
        case .messagesCommitted(let ids, let removedMessages):
            // Mark the committed batch before the network acknowledgement returns (Codex round 46,
            // item 1); record removed message ids before bumping `galleryRevisions` so open
            // galleries and their gate see an unsend, delete or link-removing edit right away,
            // while the thread reload still waits for `.messagesChanged`.
            recordGalleryRemovals(removedMessages)
            var bumped = Set<String>()
            for id in ids {
                let key = id.lowercased()
                if bumped.insert(key).inserted {
                    messageChanges[key, default: 0] += 1
                    galleryRevisions[key, default: 0] += 1
                }
            }
            for (id, messages) in removedMessages where !messages.isEmpty {
                let key = id.lowercased()
                if bumped.insert(key).inserted {
                    messageChanges[key, default: 0] += 1
                    galleryRevisions[key, default: 0] += 1
                }
            }
        case .messagesChanged(let id):
            messageChanges[id.lowercased(), default: 0] += 1
            threads[id]?.thread?.reload()
            galleryRevisions[id.lowercased(), default: 0] += 1
        case .transfer(_, let message, let fraction):
            if transfers[message] != fraction { transfers[message] = fraction }
        case .typing(let id, let people):
            let value = people.isEmpty ? nil : people
            if typing[id] != value { typing[id] = value }
        case .teamAnswer(let answer):
            onTeamAnswer?(answer)
        case .teamChatCleared:
            teamChatDeleted()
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
        case .quickReactions(let row):
            if quickReactions != row { quickReactions = row }
        }
    }

    private func refreshProfile() {
        let value = backend.publishedProfile
        if profile != value { profile = value }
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
        if active, account.isReady { expireTeamEvidence() }
        Task { await backend.setActive(active) }
    }

    /// Whether the network costs nothing (`NetworkPath.isFree`): the open chat's large videos load.
    public func setNetworkIsFree(_ free: Bool) {
        Task { await (backend as? MessagesEngine)?.setNetworkIsFree(free) }
    }

    /// Returns when no photo, video or file is on its way up any more.
    public func mediaSendsEnd() async { await (backend as? MessagesEngine)?.mediaSendsEnd() }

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
    public func signOut() async throws {
        defer { refreshProfile() }
        try await backend.signOut()
    }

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
    public func confirmAccountSwitch() async throws {
        defer { refreshProfile() }
        try await backend.confirmAccountSwitch()
    }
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
    /// `profile`: a person as People Nearby showed them, reported with no message needed (one
    /// reported account; `conversationID` empty when there is no conversation with them).
    /// `answers`: Plain Team's answers among the ids, only in its own chat (`teamAnswers`).
    public func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64? = nil, profile: ReportedProfile? = nil,
        answers: [ReportedAnswer] = []
    ) async throws -> Bool {
        var answers = answers, contextMessageIDs = contextMessageIDs
        if !answers.isEmpty {
            // Judged again now, as a message is against the store: an answer whose chat was deleted
            // while the sheet was open, or that passed its 30 days, does not go.
            let left = Set(await teamAnswers(in: conversationID).filter { Date().timeIntervalSince($0.shownAt) < TeamLogEvidence.keep }.map(\.id))
            let gone = Set(answers.map(\.id)).subtracting(left)
            guard gone.isDisjoint(with: chosenMessageIDs) else { throw MessagesError.notFound }
            answers.removeAll { gone.contains($0.id) }
            contextMessageIDs.removeAll { gone.contains($0) }
        }
        return try await backend.report(
            conversationID: conversationID, category: category, note: note, reportedAccountIDs: reportedAccountIDs,
            chosenMessageIDs: chosenMessageIDs, contextMessageIDs: contextMessageIDs, seenThroughSeq: seenThroughSeq, profile: profile, answers: answers
        )
    }

    /// When someone's current reaction on a message was sent, if a report can send it: it is
    /// still the emoji shown, and this device keeps its signed envelope (someone else's, under 30
    /// days). Nil otherwise.
    public func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date? {
        await backend.reportableReaction(reaction, conversationID: conversationID)
    }

    /// The group lines (someone else's new name or photo) a report can send: this device keeps
    /// their signed envelope (30 days). Lines from before that was kept are not among them.
    public func reportableNoticeIDs(in conversationID: String) async -> Set<String> {
        await backend.reportableNoticeIDs(in: conversationID)
    }

    /// Plain Team's answers as its chat shows them now, for a report; empty for any other chat.
    public func teamAnswers(in conversationID: String) async -> [ReportedAnswer] {
        guard isPlainTeamChat(conversationID) else { return [] }
        return await shownTeamAnswers?(conversationID) ?? []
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
        // Plain Team takes no messages: its chat asks on the phone, and only Send to Abe sends
        // (docs/research/team-friend-design.md §2.1).
        if isPlainTeamChat(conversationID) { return Identifiers.makeClientID(nowMs: UInt64(Date().timeIntervalSince1970 * 1000)).uuidString }
        let (id, now) = showOptimistic(message, in: conversationID)
        save(message, id: id, sentAt: now, in: conversationID)
        return id
    }

    /// The conversation a generic notification row names by its push ref (a tap at a cold
    /// launch, before the list has loaded; review N3). Nil when this account has no such one.
    public func conversationID(forPushThread thread: String) async -> String? {
        await backend.conversationID(forPushThread: thread)
    }

    /// The message a push names by its chat and its place there.
    func pushedMessage(conversationID: String, seq: UInt64) async -> PushedMessage {
        await backend.pushedMessage(conversationID: conversationID, seq: seq)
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
        /// The notification came from another account or carried no origin: nothing was sent or kept.
        case stale
    }

    /// An inline reply from a notification (notifications §5), with Plain in the background or
    /// not running at all. The row's conversation id, or the conversation its push ref names,
    /// found once the engine is up (a generic "New message" row carries no id; review N3). The
    /// message is stored, then the outbox runs until it has left or `seconds` pass. A reply that
    /// cannot be stored is kept as a draft, so nothing typed is lost without notice. A reply
    /// whose notification came from another account (or carries no origin) returns `.stale`.
    /// `answering`: what the notification was made with. The chat is read up to its message.
    public func replyFromNotification(
        _ text: String, conversationID direct: String?, pushThread: String, originAccount: String?, answering: NotificationRows.Made? = nil,
        within seconds: TimeInterval
    ) async -> NotificationReply {
        // The store's own change reloads an open thread: no optimistic bubble that could be
        // left on "Sending" with nothing behind it.
        switch await backend.replyFromNotification(
            text, conversationID: direct, pushThread: pushThread, originAccount: originAccount, answering: answering, within: seconds
        ) {
        case .sent: .sent
        case .queued: .queued
        case .keptAsDraft(let conversationID): .keptAsDraft(conversationID: conversationID)
        case .notKept: .notKept
        case .stale: .stale
        }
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
    /// A send cancelled during staging removes its optimistic bubble cleanly.
    private func save(_ message: OutgoingMessage, id: String, sentAt: Date, in conversationID: String) {
        let saving = Task {
            switch await backend.sendOutcome(message, id: id, sentAt: sentAt, conversationID: conversationID) {
            case .stored:
                break
            case .cancelled:
                threads[conversationID]?.thread?.dropOptimistic(id)
            case .failed:
                threads[conversationID]?.thread?.markUnsaved(id, message: message, sentAt: sentAt)
            }
        }
        savesInFlight[id] = saving
        Task {
            await saving.value
            if savesInFlight[id] == saving { savesInFlight[id] = nil }
        }
    }

    /// Sends on their way to the engine, by message id. A Delete or Undo Send pressed before the
    /// engine has one reaches the engine first: it finds no message and leaves an early cancel
    /// there (`PendingAdmissions`), and the send ends `.cancelled` as it arrives (feedback:
    /// "Delete or Undo pressed before a new send reaches the engine").
    @ObservationIgnored private var savesInFlight: [String: Task<Void, Never>] = [:]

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

    /// Loads an attachment by its message's ids: the gallery's items are not in a loaded thread.
    public func loadAttachment(messageID: String, index: Int, conversationID: String) {
        Task { await backend.loadAttachment(messageID: messageID, index: index, conversationID: conversationID) }
    }

    // MARK: Gallery (docs/research/chat-gallery-design.md)

    public func galleryPage(_ tab: GalleryTab, conversationID: String, after cursor: GalleryCursor?, includeHidden: Bool) async -> GalleryPage {
        await backend.galleryPage(tab, conversationID: conversationID, after: cursor, includeHidden: includeHidden)
    }

    public func galleryPinned(_ tab: GalleryTab, conversationID: String, includeHidden: Bool) async -> [GalleryItem] {
        await backend.galleryPinned(tab, conversationID: conversationID, includeHidden: includeHidden)
    }

    /// One item as the store has it now, nil when it is gone: the gallery's gate asks this for
    /// the item an action names, one message read whatever the gallery has loaded.
    public func galleryItem(key: String, conversationID: String) async -> GalleryItem? {
        await backend.galleryItem(key: key, conversationID: conversationID)
    }

    /// The messages that mention a saved package's code, newest first; a local index, not synced.
    public func packageMentions(key: String) async -> [PackageMention] {
        await backend.packageMentions(key: key)
    }

    /// Pins or unpins an item for the user, on every device of the account. The gallery reads
    /// again once the store has it.
    public func setGalleryPinned(_ pinned: Bool, key: String, conversationID: String) async -> Bool {
        let stored = await backend.setGalleryPinned(pinned, key: key, conversationID: conversationID)
        galleryRevisions[conversationID.lowercased(), default: 0] += 1
        return stored
    }

    /// Messages known to have been removed (unsent, deleted/discarded, or edited to drop a link)
    /// in `conversationID` since `cursor` (`nil` reads only the current cursor). O(delta) on main.
    public func galleryRemoved(in conversationID: String, since cursor: Int?) -> GalleryRemoved {
        let key = conversationID.lowercased()
        let current = galleryRemovalSeq[key] ?? 0
        guard let cursor, cursor < current else {
            return GalleryRemoved(cursor: current)
        }
        guard let log = galleryRemovals[key], let oldest = log.first?.seq else {
            return GalleryRemoved(cursor: current, overflowed: true)
        }
        let overflowed = oldest > cursor + 1
        var messages = Set<UUID>()
        for entry in log.reversed() {
            guard entry.seq > cursor else { break }
            messages.formUnion(entry.messages)
        }
        return GalleryRemoved(cursor: current, messages: messages, overflowed: overflowed)
    }

    /// Number of entries currently retained in `conversationID`'s removal log (for tests).
    func galleryRemovalLogCount(for conversationID: String) -> Int {
        galleryRemovals[conversationID.lowercased()]?.count ?? 0
    }

    private func recordGalleryRemovals(_ removed: [String: [UUID]]) {
        for (conversationID, messages) in removed where !messages.isEmpty {
            let key = conversationID.lowercased()
            let seq = (galleryRemovalSeq[key] ?? 0) + 1
            galleryRemovalSeq[key] = seq
            var log = galleryRemovals[key] ?? []
            log.append(GalleryRemovalEntry(seq: seq, messages: messages))
            if log.count > Self.galleryRemovalLogLimit {
                log.removeFirst(log.count - Self.galleryRemovalLogLimit)
            }
            galleryRemovals[key] = log
        }
    }

    /// Throws `.tooLate` after 2 minutes (`MessagesRules.unsendWindowMs`).
    public func unsend(_ message: MessageItem) async throws {
        // Read before the engine is asked: the send may end (cancelled) while it answers.
        let sending = savesInFlight[message.id] != nil
        do {
            if try await backend.unsendOutcome(messageID: message.id, conversationID: message.conversationID) {
                threads[message.conversationID]?.thread?.dropOptimisticIfPending(message.id)
            }
        } catch MessagesError.notFound where sending {
            // The send had not reached the engine: it is cancelled as it does, and its bubble goes.
        }
    }

    /// Undo Send by ids, for a message no thread has loaded (the gallery's).
    public func unsend(messageID: String, conversationID: String) async throws {
        try await backend.unsend(messageID: messageID, conversationID: conversationID)
    }

    /// Sets this account's reaction on a message; nil removes it. One reaction per person.
    public func react(_ emoji: String?, to message: MessageItem) async throws {
        try await backend.react(emoji: emoji, messageID: message.id, conversationID: message.conversationID)
    }

    /// Who reacted to a message with what, for the reactions' card: read off the main thread when
    /// it opens, never for a conversation's rows. Only people this account may see. The engine reads its store;
    /// the preview names its made-up people. Ids in any case: the store keeps them in lowercase
    /// and `ID16` reads only that form, and a Foundation `UUID`'s text is uppercase.
    public func reactors(messageID: String, author: String, conversationID: String) async -> [MessageItem.Reaction] {
        if let preview = backend as? PreviewBackend {
            return await preview.reactors(conversationID: conversationID.lowercased(), messageID: messageID.lowercased())
        }
        guard let engine = backend as? MessagesEngine else { return [] }
        return await engine.reactors(
            conversationID: conversationID.lowercased(), messageID: messageID.lowercased(), author: author.lowercased()
        )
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

    /// The countdown running in a chat now, with its sender (the composer, owner 2026-12-15).
    public func runningCountdown(conversationID: String) async -> RunningCountdown? {
        await backend.runningCountdown(conversationID: conversationID)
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

    /// Removes a message from this device only. For an in-flight optimistic send, waits for the
    /// backend to confirm cancellation or durable deletion before removing the bubble (C6).
    public func deleteLocally(_ message: MessageItem) {
        if let thread = threads[message.conversationID]?.thread, thread.takeUnsaved(message.id) != nil {
            thread.dropOptimistic(message.id)
            if let uuid = UUID(uuidString: message.id) {
                recordGalleryRemovals([message.conversationID: [uuid]])
                galleryRevisions[message.conversationID.lowercased(), default: 0] += 1
            }
            return
        }
        Task {
            if await backend.deleteLocallyOutcome(messageID: message.id, conversationID: message.conversationID) {
                threads[message.conversationID]?.thread?.dropOptimisticIfPending(message.id)
            }
        }
    }

    /// Delete for Me (delete-for-me-menus): a message that left goes from every phone of the
    /// account, by its ids, so a gallery item older than the loaded thread goes too. `account`
    /// is the tap's: nothing happens once another account is signed in. True when it committed.
    public func deleteForMe(messageID: String, conversationID: String, account: String) async -> Bool {
        let done = await backend.deleteForMe(messageID: messageID, conversationID: conversationID, account: account)
        if done { threads[conversationID]?.thread?.dropOptimisticIfPending(messageID) }
        return done
    }

    /// Accept on a key change row ("Ana's identity changed."): her new key is trusted, what
    /// she sent meanwhile shows, and what waited for her goes. Every device of the account
    /// follows.
    /// `changeID`: the change the row showed. Throws when it did not go through; the row still asks.
    public func acceptKeyChange(of accountID: String, changeID: String) async throws {
        try await backend.acceptKeyChange(accountID: accountID, changeID: changeID)
    }

    // MARK: Conversation state

    public func draft(for conversationID: String) async -> String { await backend.draft(conversationID: conversationID) }

    /// Kept on this device. The empty string clears it.
    public func setDraft(_ text: String, mentions: [OutgoingMention] = [], for conversationID: String) {
        Task { await backend.setDraft(text, mentions: mentions, conversationID: conversationID) }
    }

    /// Call each time a conversation comes on screen and when it leaves. Coming, it is read; while
    /// visible, what arrives is read at once and the server holds its pushes.
    public func setVisible(_ visible: Bool, conversationID: String) {
        if visible { visibleConversations.insert(conversationID.lowercased()) } else { visibleConversations.remove(conversationID.lowercased()) }
        if visible { visibleConversationID = conversationID } else if visibleConversationID == conversationID { visibleConversationID = visibleConversations.first }
        visibleOrder += 1
        Task { [visibleOrder] in await backend.setVisible(visible, conversationID: conversationID, order: visibleOrder) }
    }

    /// Moves with every change of messages: the countdowns' reminder pass observes it.
    public private(set) var countdownRevision = 0

    /// The conversation shown last of those on screen, if any: the app gives it to the countdowns'
    /// effects (`Plain/AppMessages.swift`). Whether one chat is on screen: `isVisible`.
    @ObservationIgnored public private(set) var visibleConversationID: String?
    @ObservationIgnored private var visibleOrder = 0
    /// Every conversation on screen, one a window.
    @ObservationIgnored private var visibleConversations: Set<String> = []
    public func isVisible(_ conversationID: String) -> Bool { visibleConversations.contains(conversationID.lowercased()) }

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

    /// The pinned conversations in the order the person put them, on every device of the account.
    public func setPinOrder(_ conversationIDs: [String]) {
        Task { await backend.setPinOrder(conversationIDs) }
    }

    /// Hide Media: the chat's photos, videos, files and links stay covered until shown.
    /// One-time moments this account has had (`MessagesBackend.isTaught`).
    public func isTaught(_ topic: String) async -> Bool { await backend.isTaught(topic) }
    public func markTaught(_ topic: String) async { await backend.markTaught(topic) }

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
    public nonisolated static let pageSize = 60

    public let conversationID: String
    /// Oldest first. Ids are stable from the send tap on, so one batched diff per update works.
    /// Set without a compare: the Observation macro's own setter compares an Equatable value
    /// with `!=` before it tells observers, which walks a long window's unchanged messages on the
    /// main actor for a reaction near its end (Codex review on 120de01ff, class A). Every caller
    /// sets it only when the window changed.
    public private(set) var messages: [MessageItem] {
        get {
            access(keyPath: \.messages)
            return storedMessages
        }
        set {
            withMutation(keyPath: \.messages) { storedMessages = newValue }
        }
    }
    @ObservationIgnored private var storedMessages: [MessageItem] = []
    /// How many of `messages`, from the start, are the store's: the bubbles of sends it does not
    /// have yet follow them (`optimistic`, as `shownOptimistic` was when they were put there).
    @ObservationIgnored private var storedCount = 0
    @ObservationIgnored private var shownOptimistic: [MessageItem] = []
    /// A window made off the main actor for the sends' bubbles is on its way.
    @ObservationIgnored private var showingOptimistic = false

    /// Changes `messages` in place (a delete of one the store does not have), without a copy.
    private func changeMessages(_ change: (inout [MessageItem]) -> Void) {
        withMutation(keyPath: \.messages) { change(&storedMessages) }
    }

    /// The store's messages, then the sends' bubbles as they are now. Within
    /// `FixedChoices.messagesMeasureOnMainLimit`, here at once; above it, off the main actor: the
    /// window and what the screen makes of it (`derive`) are made there, and the main actor puts
    /// them in place (Codex review on 72a3e659d: a send copied the 3,000 messages, and the adapter
    /// walked them, on the main actor; class A of the chat-send-scroll lane). With limit 0, every
    /// non-empty window runs off the main actor.
    private func showOptimistic() {
        guard optimistic != shownOptimistic else { return }
        if storedMessages.count <= FixedChoices.messagesMeasureOnMainLimit {
            #if DEBUG
            statsForTests.optimisticHere += 1
            #endif
            messages = Array(storedMessages.prefix(storedCount)) + optimistic
            shownOptimistic = optimistic
            return
        }
        #if DEBUG
        statsForTests.optimisticOff += 1
        #endif
        guard !showingOptimistic else { return }
        showingOptimistic = true
        Task {
            await makeOptimisticOffMain()
            showingOptimistic = false
        }
    }

    private func makeOptimisticOffMain() async {
        while optimistic != shownOptimistic {
            let window = storedMessages, count = min(storedCount, storedMessages.count), waiting = optimistic
            let last = derived, version = derivedVersion, make = self.derive
            let (merged, output) = await Task.detached(priority: .userInitiated) {
                let merged = Array(window[..<count]) + waiting
                return (merged, make?(merged, last))
            }.value
            #if DEBUG
            let resumed = ContinuousClock.now
            defer { statsForTests.optimisticHopMs += Self.ms(ContinuousClock.now - resumed) }
            #endif
            // A read, a cut or another send moved the window meanwhile: made again from it.
            guard Self.sameStorage(storedMessages, window), storedCount == count, derivedVersion == version, optimistic == waiting else {
                releaseOffMain((merged, output, window, last))
                continue
            }
            messages = merged
            if let output { derived = Derived(items: merged, output: output) }
            shownOptimistic = waiting
            releaseOffMain((window, last))
        }
    }
    public private(set) var hasEarlier = false
    /// False until the first window has been read from the store.
    public private(set) var isLoaded = false
    /// The highest conversation `seq` this device had processed when `messages` was last read.
    /// A report sheet keeps the value it opened with and passes it as `seenThroughSeq`.
    public private(set) var latestSeq: Int64 = 0

    @ObservationIgnored let backend: any MessagesBackend
    @ObservationIgnored private var limit = MessagesThread.pageSize
    /// Reads started, the one whose answer `messages` holds, and the last read that may no longer
    /// show (the window's size changed after it began: `loadEarlier`, `dropEarlier`). A read
    /// shows when it is newer than the one shown, so messages that keep coming never hold back
    /// every answer (Codex review on c532467f0: "the newest read wins" showed nothing while each
    /// read was overtaken by the next).
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var shownRead = 0
    @ObservationIgnored private var lastVoidRead = 0
    @ObservationIgnored private var optimistic: [MessageItem] = []
    /// Where the last read's newest page begins (the engine's `newestPage`): the cut back to one page.
    @ObservationIgnored private var newestPage: String?
    @ObservationIgnored private var unsaved: [String: (message: OutgoingMessage, sentAt: Date)] = [:]
    /// What the screen makes of a window (the adapter's bubbles' messages), worked out off the
    /// main actor with each read, from the last one's: a message that comes in costs the main
    /// actor what it changed, not the 3,000 messages read (chat-send-scroll lane).
    @ObservationIgnored public var derive: (@Sendable (_ items: [MessageItem], _ last: Derived?) -> any Sendable)?
    /// The last read's window and what `derive` made of it. `messages` holds the same array
    /// (its storage) until something changes it on the main actor (a send, a cut).
    @ObservationIgnored public private(set) var derived: Derived? {
        didSet { derivedVersion &+= 1 }
    }
    /// Counts each new `derived`: a read whose conversion began from an older one makes it again.
    @ObservationIgnored private var derivedVersion = 0
    #if DEBUG
    /// Called when a read's off-main work is back, before it shows: a test holds a read there.
    @ObservationIgnored var readAnsweredForTests: (@MainActor () async -> Void)?
    /// Called when a read's check of the anchors is back, before it changes anything.
    @ObservationIgnored var anchorsCheckedForTests: (@MainActor () async -> Void)?
    /// Per-thread counts and main-actor hop times for optimistic bubbles and reads
    /// (`ConversationStateCostTests`).
    struct StatsForTests: Equatable, Sendable {
        var optimisticHere = 0
        var optimisticOff = 0
        var optimisticHopMs: Double = 0
        var loadHopMs: Double = 0
    }
    @ObservationIgnored private(set) var statsForTests = StatsForTests()

    func resetStatsForTests() {
        statsForTests = StatsForTests()
    }

    private func finishMainSlice(_ started: inout ContinuousClock.Instant?) {
        guard let start = started else { return }
        statsForTests.loadHopMs += Self.ms(ContinuousClock.now - start)
        started = nil
    }

    private nonisolated static func ms(_ duration: Duration) -> Double {
        Double(duration.components.attoseconds) / 1e15 + Double(duration.components.seconds) * 1000
    }
    #endif
    public struct Derived: Sendable {
        public let items: [MessageItem]
        public let output: any Sendable
    }

    init(conversationID: String, backend: any MessagesBackend) {
        self.conversationID = conversationID
        self.backend = backend
    }

    // MARK: Leases

    /// Each screen on this conversation, by its own id, and the messages it holds the window by
    /// (class C of the chat-send-scroll lane): the first of its rows, and of the rows a menu holds
    /// back (none: it shows only the newest page). The window keeps each, and everything newer,
    /// whatever comes in. Screens share the one window, so no screen's cut takes a page another
    /// shows, on screen or not (lead, 2026-12-11: two windows cut each other's pages, and an
    /// off-screen one asked for the cut). By id, in the store's order: a sender's clock can tie
    /// or run backwards (Codex review on 72a3e659d), so no date decides which is older.
    @ObservationIgnored private var leases: [UUID: [String]] = [:]
    /// Counts `loadEarlier()` calls (before the read starts and once it lands), and the count at
    /// which each lease was last set: a page read by `loadEarlier` stays protected until every
    /// lease that existed when it was read has been set again after it (`cutToLeases`).
    @ObservationIgnored private var earlierLoads = 0
    @ObservationIgnored private var leaseLoadCounts: [UUID: Int] = [:]
    /// Leases ended: a late word from a screen that closed never makes one again.
    @ObservationIgnored private var endedLeases: Set<UUID> = []
    /// Anchors that gave way since the thread was made: the window reached its cap
    /// (`FixedChoices.messagesThreadCap`) with messages still coming, or an anchor's message went
    /// (deleted for everyone) and the next newer took its place. Tests read it.
    public private(set) var anchorsMoved = 0

    /// A screen shows the window from each of `anchors` on (after each change it shows). Once a
    /// lease is ended (`endLease`), a late call for it changes nothing.
    public func setLease(_ lease: UUID, anchors: [String]) {
        guard !endedLeases.contains(lease) else { return }
        if leases[lease] != anchors { leases[lease] = anchors }
        leaseLoadCounts[lease] = earlierLoads
    }

    /// The screen closed: its pages are let go unless another screen shows them. Safe to call
    /// more than once (the screen's teardown, then its deinit).
    public func endLease(_ lease: UUID) {
        guard !endedLeases.contains(lease) else { return }
        endedLeases.insert(lease)
        leaseLoadCounts.removeValue(forKey: lease)
        guard leases.removeValue(forKey: lease) != nil else { return }
        cutToLeases()
    }

    /// The anchors that hold the window, for tests.
    var leaseAnchorsForTests: [UUID: [String]] { leases }

    /// Reads one more page of older messages, up to the cap. Returns when they are in `messages`.
    /// The loaded page is protected from another screen's cut until every lease that existed when
    /// it was read has been set again after it (`cutToLeases`).
    public func loadEarlier() async {
        guard hasEarlier, limit < capacity else { return }
        limit = min(capacity, limit + Self.pageSize)
        earlierLoads += 1
        // A read of the smaller window still on its way never shows: it would take the rows asked for.
        lastVoidRead = generation
        if await load() { earlierLoads += 1 }
    }

    /// Back at the newest message after reading far up: the earlier pages are let go, so each
    /// change reads and shows one page again, not the whole way up (chat-send-scroll lane). They
    /// come back a page at a time, as before.
    /// The window is cut here and now, on the main actor, while the person is at the newest
    /// message (a read would answer later, when they may have gone back up into those pages); a
    /// read of the new limit follows, and any read still on its way for the old one loses to it.
    /// The cut is where the last read said one page begins (a page counts stored rows: a run of
    /// photo changes is one item, joins and key changes are none), so the read that follows holds
    /// every row kept; it can only add, above them, a notice the cut left out.
    /// `lease`: the screen at its newest message. Its anchor goes to the newest page, and the
    /// window is cut to what every screen still shows: nothing, while another shows older pages or
    /// was last set before the latest `loadEarlier` (the cut is skipped and happens at a later
    /// `dropEarlier`).
    public func dropEarlier(lease: UUID) {
        guard !endedLeases.contains(lease) else { return }
        leases[lease] = []
        leaseLoadCounts[lease] = earlierLoads
        cutToLeases()
    }

    /// The most the window holds, in stored rows (`FixedChoices.messagesThreadCap`).
    public nonisolated static var cap: Int { FixedChoices.messagesThreadCap }
    /// This thread's cap: a test's smaller one, so it reaches it with a few pages.
    private var capacity: Int {
        #if DEBUG
        if let capForTests { return capForTests }
        #endif
        return Self.cap
    }
    #if DEBUG
    @ObservationIgnored var capForTests: Int?
    #endif

    /// Cuts the window back to its newest page when no screen shows anything older: every
    /// anchor is in that page (found by id, from the end: the main actor walks a page, not the
    /// window), and every open lease was set after the latest `loadEarlier` (so another screen's
    /// cut cannot drop a page before the requester measures it and sets its new lease). An anchor
    /// not in the window at all holds it too, until a read places it.
    private func cutToLeases() {
        guard limit > Self.pageSize else { return }
        guard leases.keys.allSatisfy({ (leaseLoadCounts[$0] ?? 0) >= earlierLoads }) else { return }
        let anchors = leases.values.joined()
        guard !anchors.isEmpty else { return dropEarlier() }
        let window = storedMessages
        guard let newestPage, let start = window.lastIndex(where: { $0.id == newestPage }) else { return }
        let page = Set(window[start...].lazy.map(\.id))
        if anchors.allSatisfy({ page.contains($0) }) { dropEarlier() }
    }

    private func dropEarlier() {
        guard limit > Self.pageSize else { return }
        limit = Self.pageSize
        // Found from the end (it is a page from it), and the pages let go off the main actor: the
        // cut costs the main actor the page it keeps, not the 3,000 messages read (class A of the
        // chat-send-scroll lane: it walked and freed them here).
        if let newestPage, let first = messages.lastIndex(where: { $0.id == newestPage }), first > 0 {
            let all = messages
            messages = Array(all[first...])
            storedCount = max(0, storedCount - first)
            releaseOffMain(all)
            hasEarlier = true
        }
        // A read of the old limit still on its way would put the pages back: it never shows.
        lastVoidRead = generation
        reload()
    }

    public func message(_ id: String) -> MessageItem? { messages.first { $0.id == id } }

    func reload() {
        Task { await load() }
    }

    func insertOptimistic(_ item: MessageItem) {
        optimistic.append(item)
        showOptimistic()
    }

    /// A send the store did not take: its bubble says "Not Delivered", and Retry stores it again.
    func markUnsaved(_ id: String, message: OutgoingMessage, sentAt: Date) {
        guard let i = optimistic.firstIndex(where: { $0.id == id }) else { return }
        unsaved[id] = (message, sentAt)
        optimistic[i].delivery = .failed
        showOptimistic()
    }

    /// The unsaved send behind a "Not Delivered" bubble, taken for a Retry or a Cancel. Its
    /// bubble goes back to "Sending".
    func takeUnsaved(_ id: String) -> (message: OutgoingMessage, sentAt: Date)? {
        guard let entry = unsaved.removeValue(forKey: id) else { return nil }
        if let i = optimistic.firstIndex(where: { $0.id == id }) {
            optimistic[i].delivery = .sending
            showOptimistic()
        }
        return entry
    }

    func dropOptimistic(_ id: String) {
        unsaved.removeValue(forKey: id)
        guard optimistic.contains(where: { $0.id == id }) else {
            // The store has it already: out of the window here (a rare Cancel that raced the store).
            if let index = storedMessages.firstIndex(where: { $0.id == id }) {
                changeMessages { list in _ = list.remove(at: index) }
                if index < storedCount { storedCount -= 1 }
            }
            return
        }
        optimistic.removeAll { $0.id == id }
        showOptimistic()
    }

    func dropOptimisticIfPending(_ id: String) {
        guard optimistic.contains(where: { $0.id == id }) else { return }
        dropOptimistic(id)
    }

    /// A reply's quote before the store has it: hidden as its marked target is, so covering the
    /// target covers the quote too (Hide Media's targets are judged where the quote shows).
    func quote(of id: String) -> MessageItem.ReplyQuote? {
        message(id).map { .init(messageID: id, sender: $0.sender, text: $0.text, isHidden: $0.isHidden) }
    }

    /// Reads the window again and waits for it. True when `messages` holds this read's answer or a
    /// newer one's; false when a newer read is still on its way, or the window's size changed.
    func refresh() async -> Bool { await load() }

    /// Whether two windows share one array (no compare of their messages).
    private static func sameStorage(_ a: [MessageItem], _ b: [MessageItem]) -> Bool {
        a.count == b.count && a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
    }

    @discardableResult
    /// Where each screen's anchors stand in a read (`leases`), by the store's order: the window
    /// before the read (`before`) says which messages came after an anchor. In the read: it
    /// stays. Gone, with the next newer message that is still there found past the read's first
    /// (or the read is the whole history): it went (deleted for everyone, an expired hidden
    /// message), and that next newer takes its place, in this read. Gone, with that message the
    /// read's first or not in it: it slid out above, as messages came in; `slid`, and the anchor
    /// gives way to the oldest message read if no more may be read. `cameIn`: how many came in
    /// after the newest message of `before` that is still there.
    nonisolated static func checkAnchors(
        _ anchors: [UUID: [String]], in items: [MessageItem], hasEarlier: Bool, before: [MessageItem]
    ) -> (slid: Bool, moved: [UUID: [String]], cameIn: Int) {
        guard let first = items.first else { return (false, [:], 0) }
        var index: [String: Int] = [:]
        index.reserveCapacity(items.count)
        for (position, item) in items.enumerated() { index[item.id] = position }
        var cameIn = Self.pageSize
        for item in before.reversed() {
            if let position = index[item.id] {
                cameIn = items.count - 1 - position
                break
            }
        }
        var wanted: Set<String> = []
        for list in anchors.values { wanted.formUnion(list) }
        var was: [String: Int] = [:]
        for (position, item) in before.enumerated() where wanted.contains(item.id) && index[item.id] == nil { was[item.id] = position }
        var slid = false
        var moved: [UUID: [String]] = [:]
        for (lease, list) in anchors {
            var changed = list
            for (slot, id) in list.enumerated() where index[id] == nil {
                // The next newer message of the window before that is still in the read.
                var next: Int?
                if let start = was[id] {
                    for item in before[(start + 1)...] {
                        if let position = index[item.id] {
                            next = position
                            break
                        }
                    }
                }
                if let next, next > 0 || !hasEarlier {
                    changed[slot] = items[next].id
                } else if !hasEarlier {
                    changed[slot] = first.id
                } else {
                    slid = true
                    changed[slot] = first.id
                }
            }
            if changed != list { moved[lease] = changed }
        }
        return (slid, moved, cameIn)
    }

    private func load() async -> Bool {
        generation += 1
        let mine = generation
        #if DEBUG
        var mainStart: ContinuousClock.Instant?
        defer { finishMainSlice(&mainStart) }
        #endif
        var read = await backend.messages(conversationID: conversationID, limit: limit)
        #if DEBUG
        mainStart = ContinuousClock.now
        #endif
        // Every screen's oldest message stays in the window (`leases`): one that slid out (messages
        // came in since the last read) is read again, a page larger, a bounded number of times;
        // one deleted gives way to the next newer; past the cap or the rereads, an anchor gives
        // way to the oldest message read. Worked out off the main actor.
        var rereads = 0
        while mine > shownRead, mine > lastVoidRead {
            let anchors = leases.filter { !$0.value.isEmpty }
            guard !anchors.isEmpty else { break }
            let items = read.items, hasEarlier = read.hasEarlier, before = storedMessages
            #if DEBUG
            finishMainSlice(&mainStart)
            #endif
            let check = await Task.detached(priority: .userInitiated) {
                Self.checkAnchors(anchors, in: items, hasEarlier: hasEarlier, before: before)
            }.value
            #if DEBUG
            await anchorsCheckedForTests?()
            mainStart = ContinuousClock.now
            #endif
            // The window changed while the check ran (a cut, a page more, a newer read shown): this
            // read never shows, so it neither grows the window nor moves an anchor (Codex review
            // on 72a3e659d).
            guard mine > shownRead, mine > lastVoidRead else { break }
            if check.slid, rereads < FixedChoices.messagesLeaseRereads, limit < capacity {
                // First by as many as came in (the window then holds what it did, and them), then
                // a page more.
                limit = min(capacity, limit + (rereads == 0 ? max(1, check.cameIn) : Self.pageSize))
                rereads += 1
                releaseOffMain(read)
                #if DEBUG
                finishMainSlice(&mainStart)
                #endif
                read = await backend.messages(conversationID: conversationID, limit: limit)
                #if DEBUG
                mainStart = ContinuousClock.now
                #endif
                continue
            }
            // Only a lease as the check saw it: a screen that moved its own since keeps its word.
            for (lease, list) in check.moved where leases[lease] == anchors[lease] {
                leases[lease] = list
                anchorsMoved += 1
            }
            break
        }
        let page = read
        // A newer read already showed, or the window's size changed since this one began: it
        // never shows (and its page, as long as the history, goes off the main actor).
        guard mine > shownRead, mine > lastVoidRead else {
            releaseOffMain(page)
            return shownRead >= mine
        }
        if let derive {
            // Off the main actor: which waiting bubbles the store has now, the window, whether it
            // changed (a compare that walks it when an edit is near the end), and what the screen
            // makes of it. The main actor only puts the results in place.
            while true {
                let previous = messages, last = derived, lastVersion = derivedVersion, optimisticBefore = optimistic
                #if DEBUG
                finishMainSlice(&mainStart)
                #endif
                let (stillWaiting, merged, changed, output) = await Task.detached(priority: .userInitiated) {
                    // An optimistic bubble stays until the store has it.
                    var stillWaiting = optimisticBefore
                    if !stillWaiting.isEmpty {
                        let stored = Set(page.items.map(\.id))
                        stillWaiting.removeAll { stored.contains($0.id) }
                    }
                    let merged = stillWaiting.isEmpty ? page.items : page.items + stillWaiting
                    let changed = previous != merged
                    let stale = last.map { $0.items != merged } ?? true
                    return (stillWaiting, merged, changed, stale ? derive(merged, last) : nil)
                }.value
                #if DEBUG
                await readAnsweredForTests?()
                mainStart = ContinuousClock.now
                #endif
                guard mine > shownRead, mine > lastVoidRead else {
                    // A newer read showed meanwhile: this one's page, window and conversion, and the
                    // window and conversion it began from, as long as the history, go off the
                    // main actor too (Codex reviews on aa347c39c, c532467f0 and 9931d0444).
                    releaseOffMain((page, merged, output, previous, last))
                    return shownRead >= mine
                }
                // The compare and the conversion were made from what showed when this read began.
                // An older read that showed meanwhile, or a send or its failure here, moved that:
                // they are made again from what shows now, off the main actor (Codex review on
                // 9931d0444: after an older read showed a reaction, a newer one that saw it gone
                // found "nothing changed" and left it). Storage, not contents: a change here
                // copies the window, since `previous` holds it.
                guard Self.sameStorage(messages, previous), derivedVersion == lastVersion else {
                    releaseOffMain((merged, output, previous, last))
                    continue
                }
                if optimistic != optimisticBefore {
                    // A send (or its failure) since this read began: the bubbles the store has go,
                    // the new one stays. Past `FixedChoices.messagesMeasureOnMainLimit`, made again
                    // off the main actor with it (a send never makes the main actor copy the window).
                    let stored = Set(optimisticBefore.lazy.map(\.id)).subtracting(stillWaiting.lazy.map(\.id))
                    optimistic.removeAll { stored.contains($0.id) }
                    if merged.count > FixedChoices.messagesMeasureOnMainLimit {
                        releaseOffMain((merged, output, previous, last))
                        continue
                    }
                    messages = optimistic.isEmpty ? page.items : page.items + optimistic
                    storedCount = page.items.count
                    shownOptimistic = optimistic
                    if let output { derived = Derived(items: merged, output: output) }
                } else {
                    optimistic = stillWaiting
                    storedCount = page.items.count
                    shownOptimistic = stillWaiting
                    if changed {
                        // The same array in both: the screen finds its messages made, in a step.
                        messages = merged
                        if let output { derived = Derived(items: merged, output: output) }
                    } else if let output {
                        derived = Derived(items: previous, output: output)
                    }
                }
                // The window and the screen's messages just replaced, and the page and window this
                // read made (kept, or not when nothing changed or a send came meanwhile), are as
                // long as the history: their last references go off the main actor, so a message
                // coming in never frees a history's worth on it (Codex reviews on 3ed2fb811 and
                // c532467f0). What is kept is already held twice (`messages` and `derived`), so
                // this hold for a moment copies nothing more on a send.
                releaseOffMain((previous, last, page, merged, output))
                break
            }
        } else {
            // An optimistic bubble stays until the store has it.
            if !optimistic.isEmpty {
                let stored = Set(page.items.map(\.id))
                optimistic.removeAll { stored.contains($0.id) }
            }
            let merged = optimistic.isEmpty ? page.items : page.items + optimistic
            if messages != merged { messages = merged }
            storedCount = page.items.count
            shownOptimistic = optimistic
        }
        shownRead = mine
        if hasEarlier != page.hasEarlier { hasEarlier = page.hasEarlier }
        if latestSeq != page.latestSeq { latestSeq = page.latestSeq }
        newestPage = page.newestPage
        if !isLoaded { isLoaded = true }
        return true
    }
}

/// Messages known to have been removed (unsent, deleted/discarded, or edited to drop a link) in
/// a conversation since an earlier removal cursor (`MessagesService.galleryRemoved(in:since:)`).
public struct GalleryRemoved: Equatable, Sendable {
    public var cursor: Int
    public var messages: Set<UUID>
    /// True when removals since the caller's cursor exceeded the bounded removal log so older
    /// removed message ids were evicted before the caller read them.
    public var overflowed: Bool

    public init(cursor: Int = 0, messages: Set<UUID> = [], overflowed: Bool = false) {
        self.cursor = cursor
        self.messages = messages
        self.overflowed = overflowed
    }
}

/// Notices' live transport (docs/messages-api.md §12b): Messages' session, any of the
/// account's. In this file: a `Sendable` conformance must sit beside the class.
extension MessagesService: NoticesTransport {}

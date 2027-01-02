import BrowserCore
import Foundation
import MessagesCore
import Observation

/// The seam between Messages' engine and its UI. The UI reads the observable properties and calls
/// the methods; it never sees the store, the network or a key. Everything below this class runs off
/// the main thread and hands over whole values.
///
/// One instance per app process: `MessagesService.live(…)`, or `MessagesService.preview()` for UI
/// work and UI tests.
@Observable
@MainActor
public final class MessagesService {
    /// The launch argument that makes the app use `preview()`. Debug builds only: Release never
    /// reads it.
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

    /// The defaults, adapted to the emoji this account reacts with (`ReactionUses.quickRow`).
    public private(set) var quickReactions = QuickReactions.defaults

    /// Every account this one blocked, not only friends.
    public private(set) var blockedAccountIDs: Set<String> = []
    /// The rule the ban names (docs/messages-moderation.md §7.4), when the server said which.
    public private(set) var bannedRule: Int?
    /// Nil signed out; kept while banned, when `account` names none (Remove My Name works for a
    /// banned account).
    public private(set) var sessionAccountID: String?

    public private(set) var signInMethod: SignInMethod?
    public private(set) var profile = MessagesProfile()
    /// Own messages not delivered to the server yet: Sign Out says they will be lost.
    public private(set) var unsentCount = 0
    /// 22 base64url characters of this account's key fingerprint (protocol §13). Nil until the
    /// device has its keys.
    public private(set) var codeFingerprint: String?
    public private(set) var setupStep: MessagesSetupStep = .publishing
    /// Why the session ended, when the server said. Nil once read.
    public private(set) var sessionEnd: MessagesSessionEnd?
    /// Messages sent while this device was away are gone for good: the list says so until it was
    /// read (`lossSeen`).
    public private(set) var hasLoss = false
    public private(set) var history: MessagesHistoryState = .here
    @ObservationIgnored private var historyTold = 0
    /// Uploads under way, by message id: how far each has come (0 to 1).
    public private(set) var transfers: [String: Double] = [:]
    /// What is on its way here, by message id and item: how much of each has come (0 to 1).
    public private(set) var loads: [String: [Int: Double]] = [:]
    /// By conversation id, the first to start first. A conversation nobody types in has no entry.
    public private(set) var typing: [String: [Friend]] = [:]
    /// Bumped, by lowercased conversation id, whenever a chat's messages or gallery pins change.
    public private(set) var galleryRevisions: [String: Int] = [:]
    /// Comments whose Delete is still repeating for want of a definite answer: a thread keeps them
    /// hidden.
    public internal(set) var commentsDeleting: Set<UUID> = []
    /// Refused Deletes so far: a change tells an open thread to read them
    /// (`readCommentDeleteRefusals`).
    public internal(set) var commentDeleteRefusalCount = 0
    /// The refusals some open thread has not read yet, oldest first, each with its place in the
    /// count.
    @ObservationIgnored var commentDeleteRefusals: [(count: Int, comment: UUID)] = []
    /// Each open thread's reader, and the count it has read up to.
    @ObservationIgnored var commentDeleteRefusalReaders: [UUID: Int] = [:]
    /// Confirmed Deletes, delivered to open threads as the refusals are.
    public internal(set) var commentDeleteConfirmCount = 0
    @ObservationIgnored var commentDeleteConfirms: [(count: Int, comment: UUID)] = []
    @ObservationIgnored var commentDeleteConfirmReaders: [UUID: Int] = [:]
    /// Pending Deletes Clear History discarded, delivered as the refusals are.
    public internal(set) var commentDeleteCancelCount = 0
    @ObservationIgnored var commentDeleteCancels: [(count: Int, comment: UUID)] = []
    @ObservationIgnored var commentDeleteCancelReaders: [UUID: Int] = [:]
    /// Remove My Name calls that succeeded, delivered as the refusals are.
    public internal(set) var commentNameRemovalCount = 0
    @ObservationIgnored var commentNameRemovals: [(count: Int, removal: CommentNameRemoval)] = []
    @ObservationIgnored var commentNameRemovalReaders: [UUID: Int] = [:]
    // Use Another Device.
    public private(set) var joinAvailability: JoinAvailability = .none
    public private(set) var joinCode: JoinCodeState = .idle
    public private(set) var pendingJoins: [PendingJoin] = []
    public private(set) var setupProblem: SetupProblem?
    /// This device holds the account key a scan brought: Sign Out says it forgets it.
    public private(set) var holdsJoinedKey = false
    /// A remembered Sign Out intent quarantines the session: the UI shows `.loading` while Sign Out
    /// finishes, and notifications and the badge treat the account as signed out.
    public private(set) var isSignOutQuarantined = false

    @ObservationIgnored let backend: any MessagesBackend
    /// Plain Team's account and key on this server (`FixedChoices.plainTeam`); nil: none.
    @ObservationIgnored public var plainTeamAnchor: FixedChoices.PlainTeamAnchor?
    /// Whether Plain Team's pinned key is the shipped one, read whenever the conversations change
    /// so a chat knows it before its first frame. Nil: not known yet, no key pinned or no Plain
    /// Team on this server.
    public internal(set) var plainTeamTrust: Bool?
    /// The cloud's offer as last read in this run (outer nil: not read yet).
    @ObservationIgnored public internal(set) var lastTeamAssist: TeamAssistOffer??
    /// Plain Team trust reads: each takes a ticket; only a newer one than the last kept is kept.
    @ObservationIgnored var plainTeamTrustTickets = 0
    @ObservationIgnored var plainTeamTrustKept = 0
    /// Inside Messages' own folder, so signing out or deleting the account erases it with
    /// everything else.
    @ObservationIgnored public var teamHelpDirectory: URL?
    /// The help log's one owner on this phone: every help chat reads, writes and erases through it.
    /// It reads and writes nothing while the engine owes an erase or cannot say.
    @ObservationIgnored public let teamLog: TeamLogStore
    /// Plain Team's AI answers (`team_a`) as they arrive; the help chat keeps only those it waits for.
    @ObservationIgnored public var onTeamAnswer: (@MainActor (TeamAnswer) -> Void)?
    /// Reads the answers Plain Team's chat shows: they live in the help log, not among the
    /// messages.
    @ObservationIgnored public var shownTeamAnswers: (@MainActor (String) async -> [ReportedAnswer])?
    /// Time to drop envelopes past their 30 days: the help chats held open drop their own.
    @ObservationIgnored public var onTeamEvidenceExpiry: (@MainActor () -> Void)?
    /// Every change of the account's state: Plain Team's help chats end with their account.
    @ObservationIgnored public var onAccountChange: (@MainActor (MessagesAccountState) -> Void)?
    /// The chat with Plain Team was deleted: help chats held open end here. The leases of the chats
    /// to close; nil: every one.
    @ObservationIgnored public var onTeamChatCleared: (@MainActor (Set<Int>?) -> Void)?
    /// The last call queued on the help log's owner (`inTeamLog`).
    @ObservationIgnored var teamLogTail: Task<Void, Never>?
    /// Ends when every call queued on the help log's owner so far has run: a help chat opens its
    /// log after them.
    public var teamLogQueued: Task<Void, Never>? { teamLogTail }
    /// The waits between tries of a help-log erase that cannot finish yet; the last repeats while
    /// the account stays.
    @ObservationIgnored var teamHelpEraseRetries: [Duration] = [
        .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(60), .seconds(120),
    ]
    @ObservationIgnored public private(set) var countdownEffects: CountdownEffectsRunner?
    @ObservationIgnored public private(set) var countdownIntakeJournal: CountdownIntakeJournal?
    @ObservationIgnored private var threads: [String: WeakThread] = [:]
    /// How many times each conversation's messages changed, by lowercase id.
    @ObservationIgnored private var messageChanges: [String: Int] = [:]
    nonisolated static let galleryRemovalLogLimit = 256
    private struct GalleryRemovalEntry {
        var seq: Int
        var messages: [UUID]
    }
    @ObservationIgnored private var galleryRemovalSeq: [String: Int] = [:]
    /// Ascending by `seq`.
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
                // The help log's leases, held writes and erase under way end with the account, so
                // nothing in flight writes it again. Only on leaving a ready account: at launch a
                // chat opened right away keeps its lease.
                if account.isReady, !state.isReady || state.account?.id != account.account?.id {
                    // At once: a help chat whose open reaches the log's owner after the retire
                    // still opens as the account that left.
                    teamLog.leave()
                    inTeamLog { await $0.retire(left: true) }
                }
                if state.account?.id != account.account?.id {
                    plainTeamTrust = nil
                    lastTeamAssist = nil
                    // A read for the account that left is never kept.
                    plainTeamTrustKept = plainTeamTrustTickets
                    if quickReactions != .defaults { quickReactions = .defaults }
                    if hasLoss { hasLoss = false }
                    if !transfers.isEmpty { transfers = [:] }
                    if !loads.isEmpty { loads = [:] }
                }
                account = state
                if case .signedOut = state { galleryRemovals.removeAll() }
                onAccountChange?(state)
                // A delete from another phone applied while nothing listened is still owed its
                // erase.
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
            // A muted conversation raises no badge, except for a mention of this account or a reply
            // to it in a group.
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
            // Removals before `galleryRevisions` is bumped, so open galleries see a removal right
            // away. The thread reloads on `.messagesChanged`, once the read state and the late cards
            // are settled.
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
        case .load(let message, let index, let fraction):
            guard loads[message]?[index] != fraction else { break }
            var items = loads[message] ?? [:]
            items[index] = fraction
            loads[message] = items.isEmpty ? nil : items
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
        case .loss(let value):
            if hasLoss != value { hasLoss = value }
        case .history(let value):
            historyTold += 1
            let told = historyTold, open = value == .here && history != .here ? threads.values.compactMap(\.thread) : []
            guard !open.isEmpty else {
                if history != value { history = value }
                break
            }
            // An open chat shows what came before the wait ends, or it would be blank in between.
            Task {
                for thread in open { _ = await thread.load() }
                if told == historyTold { history = value }
            }
        case .quickReactions(let row):
            if quickReactions != row { quickReactions = row }
        }
    }

    private func refreshProfile() {
        let value = backend.publishedProfile
        if profile != value { profile = value }
    }

    /// How many times this conversation's messages have changed so far. A mention row's tap looks
    /// its card up at one count and opens the page only at the same count.
    public func messageChangeCount(for conversationID: String) -> Int { messageChanges[conversationID.lowercased()] ?? 0 }

    // MARK: Lifecycle

    /// Attaches the journal to the service and its engine, on the engine's executor so the main
    /// thread takes no lock.
    public func attachCountdownIntakeJournal(_ journal: CountdownIntakeJournal?) {
        countdownIntakeJournal = journal
        guard let engine = backend as? MessagesEngine else { return }
        Task { await engine.attachCountdownIntakeJournal(journal) }
    }

    /// Attaches the runner to the service and its engine, on the engine's executor so the main
    /// thread takes no lock.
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

    /// The signed-in account's opaque countdown tag; nil when signed out or when the per-install
    /// secret is unreadable.
    public func countdownAccountTag() async -> String? {
        await (backend as? MessagesEngine)?.countdownAccountTag()
    }

    /// Call when the app becomes active and when it leaves the foreground. The event stream is held
    /// only while active (docs/messages-api.md §6, client rule 1). Nothing runs before this.
    public func setActive(_ active: Bool) {
        if active, account.isReady { expireTeamEvidence() }
        Task { await backend.setActive(active) }
    }

    /// Whether the network costs nothing (`NetworkPath.isFree`): the open chat's large videos load.
    public func setNetworkIsFree(_ free: Bool) {
        Task { await (backend as? MessagesEngine)?.setNetworkIsFree(free) }
    }

    /// Returns when nothing the person sent is due or on its way any more.
    public func sendsEnd() async { await (backend as? MessagesEngine)?.sendsEnd() }

    /// The APNs device token, from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    public func registerPushToken(_ token: Data, sandbox: Bool) {
        Task { await backend.registerPushToken(token, sandbox: sandbox) }
    }

    // MARK: Authorized requests (for features that share Messages' account, like Site Comments)

    public nonisolated var apiBaseURL: URL { backend.apiBaseURL }
    /// The `Plain-Client` header value, for example `ios/412/1`.
    public nonisolated var clientHeader: String { backend.clientHeader }

    /// Sends `request` with the bound session's token and the `Plain-Client` header. Returns any
    /// HTTP status rather than throwing it. Throws `.notSignedIn` with no bound session and
    /// `.offline` on a transport failure. A 401 `session_invalid` ends the session here (the
    /// account becomes `.signInAgain`), and is still returned.
    public nonisolated func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await backend.authorizedData(for: request)
    }

    /// Sends `request` with any session's token, bound or not and banned too (docs/messages-api.md
    /// §12b). Throws `.notSignedIn` with no session, a transport's `URLError` as it is, `.offline`
    /// for any other transport failure. A 401 ends the session.
    public nonisolated func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await backend.accountData(for: request)
    }

    // MARK: Account

    /// The nonce for `ASAuthorizationAppleIDRequest.nonce` (docs/messages-auth.md §4.2). Hash it
    /// with SHA-256 for the request; pass this raw value back to `signInWithApple`.
    public func appleNonce() async throws -> String { try await backend.appleNonce(purpose: .signIn) }

    /// Finishes Sign in with Apple. Throws `.inviteRequired` for a new account behind the invite
    /// gate: call again with `inviteCode` and the same token and nonce. `name` is the one Apple
    /// shared (only on the first sign-in with that Apple Account).
    public func signInWithApple(
        identityToken: String, authorizationCode: String, nonce: String, inviteCode: String? = nil, name: String? = nil
    ) async throws {
        try await backend.signInWithApple(
            identityToken: identityToken, authorizationCode: authorizationCode, nonce: nonce, inviteCode: inviteCode, name: name
        )
    }

    /// The dev server only: an account without Apple (docs/decisions.md, "Messages: dev sign-in").
    /// Throws `.notAllowed` elsewhere.
    public func signInForDevelopment(name: String) async throws { try await backend.signInForDevelopment(name: name) }

    public func checkHandle(_ handle: String) async throws -> HandleAvailability { try await backend.checkHandle(handle) }
    public func setHandle(_ handle: String) async throws { try await backend.setHandle(handle) }

    /// Signs out and removes Messages' data and keys from this device. Offline, the data goes at
    /// once and the server is told when Plain next can reach it.
    public func signOut() async throws {
        defer { refreshProfile() }
        try await backend.signOut()
    }

    /// Sets Messages up again on this iPhone with a new account key (`setupStep == .keyMissing`).
    /// Throws `.reauthRequired` when the sign-in is not fresh: reauthenticate, then call again.
    public func replaceAccountKey() async throws { try await backend.replaceAccountKey() }

    public func retrySetup() { Task { await backend.retrySetup() } }

    // MARK: Use Another Device

    /// Asks whether a scan can work for this phone (the card's Use Another Device).
    public func refreshJoinAvailability() { Task { await backend.refreshJoinAvailability() } }
    /// `isPad`: the code names the device's kind for the other screen.
    public func startJoinCode(isPad: Bool) { Task { await backend.startJoinCode(isPad: isPad) } }
    /// The code screen closed: its codes end, and the other devices' rows go.
    public func stopJoinCode() { Task { await backend.stopJoinCode() } }
    /// The codes the account's other devices show now (a device opening Plain after the event).
    public func refreshLiveJoins() { Task { await backend.refreshLiveJoins() } }
    /// A scanned join code: what to ask, or why not.
    public func inspectJoin(text: String) async throws(JoinRefusal) -> JoinRequest { try await backend.inspectJoin(text: text) }
    /// Allow, after Face ID or the passcode: sends the sealed key and waits for the new device.
    public func allowJoin(_ request: JoinRequest) async throws(JoinRefusal) -> JoinOutcome { try await backend.allowJoin(request) }

    public func clearSessionEnd() {
        sessionEnd = nil
        Task { await backend.clearSessionEnd() }
    }

    public func lossSeen() {
        hasLoss = false
        Task { await backend.lossSeen() }
    }

    /// After `.differentAccount`: erase this device's Messages data and use the account just signed
    /// in to.
    public func confirmAccountSwitch() async throws {
        defer { refreshProfile() }
        try await backend.confirmAccountSwitch()
    }
    public func cancelAccountSwitch() async { await backend.cancelAccountSwitch() }

    /// iOS woke Plain in the background: keeps prekeys fresh so friends can still write after weeks
    /// without Plain open, collects what they wrote, and finishes a sign-out that was offline.
    public func backgroundRefresh() async { await backend.backgroundRefresh() }

    // MARK: People and requests

    /// Exact match only (docs/messages-api.md §4). Throws `.notFound`.
    public func lookUp(handle: String) async throws -> Friend { try await backend.lookUp(handle: handle) }

    /// The DM with this person, created if this device has none. The first message sent into a new
    /// one is the request the other side sees.
    public func openConversation(with friend: Friend) async throws -> String {
        try await backend.openConversation(withAccount: friend.id)
    }

    public func accept(_ request: FriendRequest) async throws { try await backend.accept(requestID: request.id) }
    public func delete(_ request: FriendRequest) async throws { try await backend.delete(requestID: request.id) }
    public func block(accountID: String) async throws {
        try await backend.setBlocked(true, accountID: accountID)
    }
    public func unblock(accountID: String) async throws { try await backend.setBlocked(false, accountID: accountID) }

    public func blockedPeople() async throws -> [Friend] { try await backend.blockedPeople() }

    // MARK: Safety and preferences

    /// Reports messages (docs/messages-protocol.md §12, docs/messages-moderation.md §5.1), from the
    /// evidence this device kept. True: the server took it. False: it is queued on this device and
    /// sends by itself. Throws `.rateLimited`, `.banned`, `.notFound` when a chosen message's
    /// evidence is gone (older than 30 days), or `.tooLong` when the chosen messages and their
    /// edits make more than 10 items.
    ///
    /// `seenThroughSeq` is `MessagesThread.latestSeq` as it was when the reporter looked: evidence
    /// that landed later is not sent. `profile`: a person as People Nearby showed them, with no
    /// message needed; `conversationID` is empty without a conversation. `answers`: Plain Team's
    /// answers among the ids, only in its own chat.
    public func report(
        conversationID: String, category: Int, note: String, reportedAccountIDs: [String], chosenMessageIDs: [String],
        contextMessageIDs: [String], seenThroughSeq: Int64? = nil, profile: ReportedProfile? = nil,
        answers: [ReportedAnswer] = []
    ) async throws -> Bool {
        var answers = answers, contextMessageIDs = contextMessageIDs
        if !answers.isEmpty {
            // Judged again now: an answer whose chat was deleted while the sheet was open, or that
            // passed its 30 days, does not go.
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

    /// When someone's current reaction was sent, if a report can send it: it is still the emoji
    /// shown, and this device keeps its signed envelope (under 30 days). Nil otherwise.
    public func reportableReaction(_ reaction: ReportedReactionID.Parts, conversationID: String) async -> Date? {
        await backend.reportableReaction(reaction, conversationID: conversationID)
    }

    /// The group lines a report can send: this device keeps their signed envelope (30 days).
    public func reportableNoticeIDs(in conversationID: String) async -> Set<String> {
        await backend.reportableNoticeIDs(in: conversationID)
    }

    /// Plain Team's answers as its chat shows them now, for a report; empty for any other chat.
    public func teamAnswers(in conversationID: String) async -> [ReportedAnswer] {
        guard isPlainTeamChat(conversationID) else { return [] }
        return await shownTeamAnswers?(conversationID) ?? []
    }

    /// On by default, off both ways.
    public func readReceipts() async -> Bool { await backend.readReceipts() }

    public func setReadReceipts(_ on: Bool) async throws { try await backend.setReadReceipts(on) }

    /// Asks the server for the ban's rule, nil when the account is active. Refreshes `bannedRule`.
    @discardableResult
    public func banRule() async throws -> Int? {
        let rule = try await backend.banRule()
        if bannedRule != rule { bannedRule = rule }
        return rule
    }

    // MARK: One conversation

    /// One shared instance per conversation while anything holds it; it loads its first window at
    /// once.
    public func thread(for conversationID: String) -> MessagesThread {
        if let thread = threads[conversationID]?.thread { return thread }
        let thread = MessagesThread(conversationID: conversationID, backend: backend)
        threads = threads.filter { $0.value.thread != nil }
        threads[conversationID] = WeakThread(thread: thread)
        thread.reload()
        return thread
    }

    /// Sends. The bubble is in the thread before this returns; the outbox delivers it and retries
    /// by itself. Returns the message's id.
    @discardableResult
    public func send(_ message: OutgoingMessage, in conversationID: String) -> String {
        // Plain Team takes no messages: its chat asks on the phone, and only Send to Abe sends.
        if isPlainTeamChat(conversationID) { return Identifiers.makeClientID(nowMs: UInt64(Date().timeIntervalSince1970 * 1000)).uuidString }
        let (id, now) = showOptimistic(message, in: conversationID)
        save(message, id: id, sentAt: now, in: conversationID)
        return id
    }

    /// The conversation a generic notification row names by its push ref. Nil when this account has
    /// no such one.
    public func conversationID(forPushThread thread: String) async -> String? {
        await backend.conversationID(forPushThread: thread)
    }

    func pushedMessage(conversationID: String, seq: UInt64) async -> PushedMessage {
        await backend.pushedMessage(conversationID: conversationID, seq: seq)
    }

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

    /// An inline reply from a notification, with Plain in the background or just launched. The
    /// message is stored, then the outbox runs until it has left or `seconds` pass. A reply that
    /// cannot be stored is kept as a draft. `.stale` when the notification came from another
    /// account or carries no origin. `answering`: what the notification was made with; the chat is
    /// read up to its message.
    public func replyFromNotification(
        _ text: String, conversationID direct: String?, pushThread: String, originAccount: String?, answering: NotificationRows.Made? = nil,
        within seconds: TimeInterval
    ) async -> NotificationReply {
        // The store's own change reloads an open thread: no optimistic bubble that could be left on
        // "Sending".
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
            // Provisional until the server answers, so the ring does not pop in when the stored
            // copy replaces it.
            if let c = message.countdown, message.attachments.isEmpty {
                item.countdown = MessageCountdown(
                    key: "", phase: .running, end: now.addingTimeInterval(TimeInterval(c.durationS)), durationS: c.durationS, extensions: 0,
                    answers: [], myAnswer: nil, isMine: true, isProvisional: true
                )
                // Nothing typed: the words say it, as the stored copy will.
                if message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if case .card(let card, _) = item.content { item.content = .card(card, text: c.emptyText) } else { item.content = .text(c.emptyText) }
                }
            }
            thread?.insertOptimistic(item)
        }
        return (id, now)
    }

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

    /// Stores a send. One that could not be stored shows "Not Delivered" and keeps what it carries,
    /// so Retry stores it again. A send cancelled during staging removes its bubble.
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
    /// engine has the message leaves an early cancel there (`PendingAdmissions`), and the send ends
    /// `.cancelled` as it arrives.
    @ObservationIgnored private var savesInFlight: [String: Task<Void, Never>] = [:]

    /// Sends what the outbox holds now, in the background. True once no own message is left on its
    /// way.
    public func sendDueNow(within seconds: TimeInterval) async -> Bool {
        await backend.sendDueNow(within: seconds)
    }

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

    public func loadAttachment(_ message: MessageItem, index: Int) {
        Task { await backend.loadAttachment(messageID: message.id, index: index, conversationID: message.conversationID) }
    }

    /// Loads an attachment by its message's ids: the gallery's items are not in a loaded thread.
    public func loadAttachment(messageID: String, index: Int, conversationID: String) {
        Task { await backend.loadAttachment(messageID: messageID, index: index, conversationID: conversationID) }
    }

    // MARK: Gallery

    public func galleryPage(_ tab: GalleryTab, conversationID: String, after cursor: GalleryCursor?, includeHidden: Bool) async -> GalleryPage {
        await backend.galleryPage(tab, conversationID: conversationID, after: cursor, includeHidden: includeHidden)
    }

    public func galleryPinned(_ tab: GalleryTab, conversationID: String, includeHidden: Bool) async -> [GalleryItem] {
        await backend.galleryPinned(tab, conversationID: conversationID, includeHidden: includeHidden)
    }

    /// One item as the store has it now, nil when it is gone, whatever the gallery has loaded.
    public func galleryItem(key: String, conversationID: String) async -> GalleryItem? {
        await backend.galleryItem(key: key, conversationID: conversationID)
    }

    /// The messages that mention a saved package's code, newest first; a local index, not synced.
    public func packageMentions(key: String) async -> [PackageMention] {
        await backend.packageMentions(key: key)
    }

    /// On every device of the account.
    public func setGalleryPinned(_ pinned: Bool, key: String, conversationID: String) async -> Bool {
        let stored = await backend.setGalleryPinned(pinned, key: key, conversationID: conversationID)
        galleryRevisions[conversationID.lowercased(), default: 0] += 1
        return stored
    }

    /// Messages removed (unsent, deleted, or edited to drop a link) since `cursor`; nil reads only
    /// the current cursor.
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
        // Read before the engine is asked: the send may end while it answers.
        let sending = savesInFlight[message.id] != nil
        do {
            if try await backend.unsendOutcome(messageID: message.id, conversationID: message.conversationID) {
                threads[message.conversationID]?.thread?.dropOptimisticIfPending(message.id)
            }
        } catch MessagesError.notFound where sending {
            // The send had not reached the engine: it is cancelled as it does.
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

    /// Who reacted to a message with what. Only people this account may see. Ids in any case: the
    /// store keeps them in lowercase and `ID16` reads only that form.
    public func reactors(messageID: String, author: String, conversationID: String) async -> [MessageItem.Reaction] {
        if let preview = backend as? PreviewBackend {
            return await preview.reactors(conversationID: conversationID.lowercased(), messageID: messageID.lowercased())
        }
        guard let engine = backend as? MessagesEngine else { return [] }
        return await engine.reactors(
            conversationID: conversationID.lowercased(), messageID: messageID.lowercased(), author: author.lowercased()
        )
    }

    /// Answers a countdown; nil takes the answer back. Goes through the effects runner first, so
    /// the card changes before any network work.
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

    /// The sender's +5 Min or Cancel Countdown; `words` is what the change message says.
    public func changeCountdown(_ change: CountdownChange, of message: MessageItem, words: String) async throws {
        try await backend.changeCountdown(messageID: message.id, conversationID: message.conversationID, change: change, words: words)
    }

    /// An answer from a notification's button, by ids: Plain may have just been launched in the
    /// background.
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

    public func runningCountdown(conversationID: String) async -> RunningCountdown? {
        await backend.runningCountdown(conversationID: conversationID)
    }

    /// A wall-clock change moves where a countdown's end falls on this phone's clock.
    public func reloadOpenThreads() {
        for entry in threads.values { entry.thread?.reload() }
    }

    /// Whether the engine is reading the queue now: reminders wait for it.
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

    /// Removes a message from this device only. The bubble of a send still on its way goes once the
    /// backend confirms.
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

    /// Removes a message from every phone of the account. `account` is the tap's: nothing happens
    /// once another account is signed in. True when it committed.
    public func deleteForMe(messageID: String, conversationID: String, account: String) async -> Bool {
        let done = await backend.deleteForMe(messageID: messageID, conversationID: conversationID, account: account)
        if done { threads[conversationID]?.thread?.dropOptimisticIfPending(messageID) }
        return done
    }

    /// Accept on a key change row: the new key is trusted, what the person sent meanwhile shows,
    /// and what waited for them goes, on every device of the account. `changeID`: the change the
    /// row showed. Throws when it did not go through; the row still asks.
    public func acceptKeyChange(of accountID: String, changeID: String) async throws {
        try await backend.acceptKeyChange(accountID: accountID, changeID: changeID)
    }

    // MARK: Conversation state

    public func draft(for conversationID: String) async -> String { await backend.draft(conversationID: conversationID) }

    /// Kept on this device. The empty string clears it.
    public func setDraft(_ text: String, mentions: [OutgoingMention] = [], for conversationID: String) {
        Task { await backend.setDraft(text, mentions: mentions, conversationID: conversationID) }
    }

    /// Call when a conversation comes on screen and when it leaves. While visible, what arrives is
    /// read at once and the server holds its pushes.
    public func setVisible(_ visible: Bool, conversationID: String) {
        if visible { visibleConversations.insert(conversationID.lowercased()) } else { visibleConversations.remove(conversationID.lowercased()) }
        if visible { visibleConversationID = conversationID } else if visibleConversationID == conversationID { visibleConversationID = visibleConversations.first }
        visibleOrder += 1
        Task { [visibleOrder] in await backend.setVisible(visible, conversationID: conversationID, order: visibleOrder) }
    }

    public private(set) var countdownRevision = 0

    /// The conversation shown last of those on screen, if any. Whether one chat is on screen:
    /// `isVisible`.
    @ObservationIgnored public private(set) var visibleConversationID: String?
    @ObservationIgnored private var visibleOrder = 0
    @ObservationIgnored private var visibleConversations: Set<String> = []
    public func isVisible(_ conversationID: String) -> Bool { visibleConversations.contains(conversationID.lowercased()) }

    /// True on every change of a composer that is not empty, false when it was cleared. Sending and
    /// leaving end it by themselves.
    public func setTyping(_ typing: Bool, conversationID: String) {
        // A keystroke costs a lookup here: the engine hears "typing" once a second at most, and
        // "stopped" only after a "typing".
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

    public func setPinned(_ pinned: Bool, conversationID: String) {
        Task { await backend.setPinned(pinned, conversationID: conversationID) }
    }

    public func setPinOrder(_ conversationIDs: [String]) {
        Task { await backend.setPinOrder(conversationIDs) }
    }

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

    public func setHidden(_ hidden: Bool, messageID: String, conversationID: String) {
        let id = messageID.lowercased(), chat = conversationID.lowercased(), key = "mark:" + id, token = UUID()
        hiddenAhead[id] = HiddenAhead(conversationID: chat, hidden: hidden)
        aheadTokens[key] = token
        let since = listGeneration
        Task {
            let stored = await backend.setHidden(hidden, messageID: messageID, conversationID: conversationID)
            await settle(conversationID: chat, hides: hidden, stored: stored, listSince: since, isCurrent: { $0.aheadTokens[key] == token }) { list in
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

    public struct HiddenAhead: Equatable, Sendable {
        public var conversationID: String
        public var hidden: Bool
    }

    /// Hide Media and Hide as set on this device, until the published list and the chat's open
    /// thread show them (`settle`): every reader applies them in the tap's frame
    /// (docs/decisions.md, "Hidden messages"). Keyed by lowercased conversation and message id.
    public private(set) var hidesMediaAhead: [String: Bool] = [:]
    public private(set) var hiddenAhead: [String: HiddenAhead] = [:]

    /// Ends a value set ahead, never on time alone. A hide ends only once a list published after
    /// the tap and the chat's open thread, read again after the write, both show it; a hide the
    /// store did not take stays for as long as this process runs (fail closed). An unhide the store
    /// did not take ends at once, and one the published state never shows ends after
    /// `messagesHiddenUnhideWaits` tries: covered wins. Only the change that set the value may end
    /// it (`isCurrent`, a token per change, not the value: on, off, on again is three).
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

    /// A Hide set here is still on its way into this chat's published messages: a reader that
    /// cannot tell which message it touches holds back what it would show.
    public func hidesAhead(in conversationID: String, published hidesMedia: Bool) -> Bool {
        let id = conversationID.lowercased()
        if hidesMediaAhead[id] == true, !hidesMedia { return true }
        return hiddenAhead.values.contains { $0.conversationID == id && $0.hidden }
    }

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
    /// Oldest first. Ids are stable from the send tap on. Set without a compare: the Observation
    /// macro's own setter compares an Equatable value first, which would walk a long window on the
    /// main actor. Set it only when the window changed.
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
    /// How many of `messages`, from the start, are the store's: the sends it does not have yet
    /// follow them (`optimistic`).
    @ObservationIgnored private var storedCount = 0
    @ObservationIgnored private var shownOptimistic: [MessageItem] = []
    @ObservationIgnored private var showingOptimistic = false

    /// Changes `messages` in place (a delete of one the store does not have), without a copy.
    private func changeMessages(_ change: (inout [MessageItem]) -> Void) {
        withMutation(keyPath: \.messages) { change(&storedMessages) }
    }

    /// The store's messages, then the sends' bubbles as they are now. Above
    /// `FixedChoices.messagesMeasureOnMainLimit` the window and what the screen makes of it
    /// (`derive`) are made off the main actor, so a send never copies a long window there.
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
    /// The highest conversation `seq` this device had processed when `messages` was last read. A
    /// report sheet keeps the value it opened with and passes it as `seenThroughSeq`.
    public private(set) var latestSeq: Int64 = 0

    @ObservationIgnored let backend: any MessagesBackend
    @ObservationIgnored private var limit = MessagesThread.pageSize
    /// Reads started, the one whose answer `messages` holds, and the last read that may no longer
    /// show (the window's size changed after it began). A read shows when it is newer than the one
    /// shown; "only the newest shows" would show nothing while messages keep coming.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var shownRead = 0
    @ObservationIgnored private var lastVoidRead = 0
    @ObservationIgnored private var optimistic: [MessageItem] = []
    /// Where the last read's newest page begins (the engine's `newestPage`): the cut back to one page.
    @ObservationIgnored private var newestPage: String?
    @ObservationIgnored private var unsaved: [String: (message: OutgoingMessage, sentAt: Date)] = [:]
    /// What the screen makes of a window, worked out off the main actor with each read from the
    /// last one's, so a new message costs the main actor only what it changed.
    @ObservationIgnored public var derive: (@Sendable (_ items: [MessageItem], _ last: Derived?) -> any Sendable)?
    /// The last read's window and what `derive` made of it. `messages` shares the array's storage
    /// until something changes it on the main actor.
    @ObservationIgnored public private(set) var derived: Derived? {
        didSet { derivedVersion &+= 1 }
    }
    @ObservationIgnored private var derivedVersion = 0
    #if DEBUG
    /// Called when a read's off-main work is back, before it shows: a test holds a read there.
    @ObservationIgnored var readAnsweredForTests: (@MainActor () async -> Void)?
    /// Called when a read's check of the anchors is back, before it changes anything.
    @ObservationIgnored var anchorsCheckedForTests: (@MainActor () async -> Void)?
    /// A read that began has not shown yet.
    var isReadingForTests: Bool { generation > shownRead }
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
    /// (none: it shows only the newest page). The window keeps each, and everything newer. Screens
    /// share the one window, so no screen's cut takes a page another shows. By id, in the store's
    /// order: a sender's clock can tie or run backwards, so no date decides which is older.
    @ObservationIgnored private var leases: [UUID: [String]] = [:]
    /// Counts `loadEarlier()` calls (before the read starts and once it lands), and the count at
    /// which each lease was last set (`cutToLeases`).
    @ObservationIgnored private var earlierLoads = 0
    @ObservationIgnored private var leaseLoadCounts: [UUID: Int] = [:]
    /// Leases ended: a late word from a screen that closed never makes one again.
    @ObservationIgnored private var endedLeases: Set<UUID> = []
    /// Anchors that gave way: the window reached its cap with messages still coming, or an anchor's
    /// message was deleted and the next newer took its place.
    public private(set) var anchorsMoved = 0

    /// A screen shows the window from each of `anchors` on. Call it after each change the screen
    /// shows.
    public func setLease(_ lease: UUID, anchors: [String]) {
        guard !endedLeases.contains(lease) else { return }
        if leases[lease] != anchors { leases[lease] = anchors }
        leaseLoadCounts[lease] = earlierLoads
    }

    /// The screen closed: its pages are let go unless another screen shows them. Safe to call more
    /// than once.
    public func endLease(_ lease: UUID) {
        guard !endedLeases.contains(lease) else { return }
        endedLeases.insert(lease)
        leaseLoadCounts.removeValue(forKey: lease)
        guard leases.removeValue(forKey: lease) != nil else { return }
        cutToLeases()
    }

    var leaseAnchorsForTests: [UUID: [String]] { leases }

    /// Reads one more page of older messages, up to the cap. Returns when they are in `messages`.
    /// The page is protected from another screen's cut until every lease has been set again after
    /// it (`cutToLeases`).
    public func loadEarlier() async {
        guard hasEarlier, limit < capacity else { return }
        limit = min(capacity, limit + Self.pageSize)
        earlierLoads += 1
        // A read of the smaller window still on its way never shows: it would take the rows asked for.
        lastVoidRead = generation
        if await load() { earlierLoads += 1 }
    }

    /// The screen `lease` is back at its newest message: the earlier pages are let go, unless
    /// another screen shows them or was last set before the latest `loadEarlier`.
    ///
    /// The window is cut now, on the main actor, because a read would answer later, when the person
    /// may have gone back up. The cut is where the last read said one page begins (a page counts
    /// stored rows, not items), so the read that follows holds every row kept and can only add
    /// above them.
    public func dropEarlier(lease: UUID) {
        guard !endedLeases.contains(lease) else { return }
        leases[lease] = []
        leaseLoadCounts[lease] = earlierLoads
        cutToLeases()
    }

    /// The most the window holds, in stored rows.
    public nonisolated static var cap: Int { FixedChoices.messagesThreadCap }
    private var capacity: Int {
        #if DEBUG
        if let capForTests { return capForTests }
        #endif
        return Self.cap
    }
    #if DEBUG
    @ObservationIgnored var capForTests: Int?
    #endif

    /// Cuts the window back to its newest page when every anchor is in that page and every open
    /// lease was set after the latest `loadEarlier` (so another screen's cut cannot drop a page
    /// before its requester has shown it). An anchor not in the window holds it too, until a read
    /// places it.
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
        // Found from the end, and the pages let go off the main actor: the cut costs the main actor
        // one page, not the history.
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

    /// Takes the unsaved send behind a "Not Delivered" bubble, for a Retry or a Cancel. Its bubble
    /// goes back to "Sending".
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
            // A Cancel that raced the store.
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

    /// A reply's quote before the store has it: hidden as its marked target is. Hide Media's
    /// targets are judged where the quote shows.
    func quote(of id: String) -> MessageItem.ReplyQuote? {
        message(id).map { .init(messageID: id, sender: $0.sender, text: $0.text, isHidden: $0.isHidden) }
    }

    /// Reads the window again and waits for it. False when a newer read is still on its way, or the
    /// window's size changed.
    func refresh() async -> Bool { await load() }

    private static func sameStorage(_ a: [MessageItem], _ b: [MessageItem]) -> Bool {
        a.count == b.count && a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } }
    }

    @discardableResult
    /// Where each screen's anchors stand in a read, by the store's order; `before` is the window
    /// before it. An anchor still in the read stays. One gone whose next newer message is found
    /// past the read's first (or the read is the whole history) was deleted: that message takes its
    /// place. Otherwise it slid out above as messages came in (`slid`), and gives way to the oldest
    /// message read if no more may be read. `cameIn`: how many came in after the newest message of
    /// `before` that is still there.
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

    fileprivate func load() async -> Bool {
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
        // Every screen's oldest message stays in the window: one that slid out is read again, a
        // page larger, a bounded number of times; past that or the cap, it gives way to the oldest
        // message read.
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
            // The window changed while the check ran: this read never shows, so it neither grows
            // the window nor moves an anchor.
            guard mine > shownRead, mine > lastVoidRead else { break }
            if check.slid, rereads < FixedChoices.messagesLeaseRereads, limit < capacity {
                // First by as many as came in, then a page more.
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
            // A screen that moved its own lease since keeps its word.
            for (lease, list) in check.moved where leases[lease] == anchors[lease] {
                leases[lease] = list
                anchorsMoved += 1
            }
            break
        }
        let page = read
        // A newer read already showed, or the window's size changed. The page, as long as the
        // history, is freed off the main actor.
        guard mine > shownRead, mine > lastVoidRead else {
            releaseOffMain(page)
            return shownRead >= mine
        }
        if let derive {
            // Off the main actor: which waiting bubbles the store has now, the window, whether it
            // changed, and what the screen makes of it.
            while true {
                let previous = messages, last = derived, lastVersion = derivedVersion, optimisticBefore = optimistic
                #if DEBUG
                finishMainSlice(&mainStart)
                #endif
                let (stillWaiting, merged, changed, output) = await Task.detached(priority: .userInitiated) {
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
                    // A newer read showed meanwhile: what this one made is freed off the main actor
                    // too.
                    releaseOffMain((page, merged, output, previous, last))
                    return shownRead >= mine
                }
                // An older read that showed meanwhile, or a send or its failure here, moved what
                // this read compared with: made again from what shows now, or a change could be
                // taken for "nothing changed". Storage, not contents: a change here copies the
                // window, since `previous` holds it.
                guard Self.sameStorage(messages, previous), derivedVersion == lastVersion else {
                    releaseOffMain((merged, output, previous, last))
                    continue
                }
                if optimistic != optimisticBefore {
                    // A send (or its failure) since this read began: the bubbles the store has go,
                    // the new one stays. A long window is made again off the main actor.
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
                        // The same array in both, so the two share storage.
                        messages = merged
                        if let output { derived = Derived(items: merged, output: output) }
                    } else if let output {
                        derived = Derived(items: previous, output: output)
                    }
                }
                // The replaced window and this read's page are as long as the history: their last
                // references go off the main actor, so a message coming in never frees that much on
                // it.
                releaseOffMain((previous, last, page, merged, output))
                break
            }
        } else {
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

/// Messages removed in a conversation since an earlier cursor
/// (`MessagesService.galleryRemoved(in:since:)`).
public struct GalleryRemoved: Equatable, Sendable {
    public var cursor: Int
    public var messages: Set<UUID>
    /// Older removals were evicted from the bounded log before the caller read them.
    public var overflowed: Bool

    public init(cursor: Int = 0, messages: Set<UUID> = [], overflowed: Bool = false) {
        self.cursor = cursor
        self.messages = messages
        self.overflowed = overflowed
    }
}

/// Notices' live transport (docs/messages-api.md §12b). In this file: a `Sendable` conformance must
/// sit beside the class.
extension MessagesService: NoticesTransport {}

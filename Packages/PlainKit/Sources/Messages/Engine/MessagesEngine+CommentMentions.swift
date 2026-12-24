import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite

// Comment mentions on the writer's phone (docs/research/comment-mentions-design.md §2.2, §2.3,
// §1.4): the frozen recipients, the cards a post's answer authorizes, a lost answer settled by
// reading the comment, a Delete within 2 minutes owned here until the server's answer is
// definite, the 24-hour count, and Remove My Name's record. The rows live in the Messages store
// (`m16.comment-mentions`), so Sign Out and Delete Account take them with everything else.

/// `comment_mention.state` (design §2.2): `waiting ⇄ idle`, `waiting → queued`, any but `queued`
/// → `cancelled`, `queued → unsent`. Raw values are never renumbered.
enum CommentMentionState: Int64 {
    /// A post of this comment may have landed and is not reconciled.
    case waiting = 0
    /// The last word was "not there" (a refusal, or `not_found` after 10 minutes).
    case idle = 1
    /// Its card is in the outbox.
    case queued = 2
    /// Left out for safety, or at a retry.
    case cancelled = 3
    /// The comment was deleted within 2 minutes and the card taken back (D5).
    case unsent = 4
}

/// What freezing a post's recipients came to (design §2.2 step 1).
enum CommentMentionFreeze: Sendable, Equatable {
    /// No recipients and no rows: the post only posts.
    case none
    /// The comment has rows to settle. `earlierUnknown`: an earlier post of this comment may have
    /// landed (read before this one was marked), so a refusal of this one proves nothing.
    case frozen(earlierUnknown: Bool)
    /// The reservations could not be written: the post must not be sent (a name is never
    /// published without its notification work).
    case failed
}

/// What a lookup of one's comment found.
enum CommentLookup: Sendable {
    case found(Comment)
    case notFound
    case failed
}

/// What one `DELETE /v1/comments/{id}` came to (design §2.2 step 5).
enum CommentDeleteResult: Sendable, Equatable {
    case deleted
    /// A definite no: the comment is still there (as far as this request goes).
    case refused(CommentsError)
    /// The request never left the phone (no connection, no host, no route).
    case notSent
    /// It may have reached the server: a timeout, a connection lost mid-request, a server error.
    case unknown
}

/// The comments calls the engine makes: a seam, so tests script the server.
protocol CommentMentionsRemote: Sendable {
    func one(host: String, id: UUID) async -> CommentLookup
    func delete(_ id: UUID) async -> CommentDeleteResult
    /// Nil: no answer (offline, a session that could not be used).
    func mine(_ id: UUID) async -> Bool?
    func removeMention(_ id: UUID) async -> Result<Void, CommentsError>
    func names(cursor: String?) async -> Result<CommentNamesPage, CommentsError>
}

/// The reads' session: where the API is, and nothing signed in. A read never carries the
/// account (`CommentsClient`), so it holds no reference back to the engine.
struct CommentsReadSession: SiteCommentsSession, Sendable {
    let apiBaseURL: URL
    let clientHeader: String

    func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { throw MessagesError.notSignedIn }
}

/// The session and store a piece of comment work began under: an answer that comes back after a
/// Sign Out, a same-store session replacement, or once another account is signed in, writes
/// nothing and reports nothing to the session now active.
struct CommentWorkSession: Sendable {
    let key: SessionKey
    let store: MessagesStore
}

/// The Clears of comment mentions, readable from any queue: a Clear moves `generation` and
/// counts itself `running` before it submits the removal of the rows. A write that must not
/// outlive a Clear begun after a point checks `unchanged(since:)` inside its own transaction:
/// the store runs one write at a time, so it either commits before the Clear's removal (which
/// then takes it) or sees the Clear and writes nothing.
final class CommentClearFence: @unchecked Sendable {
    private let lock = NSLock()
    private var _generation = 0
    private var _running = 0

    var generation: Int { lock.withLock { _generation } }
    var running: Int { lock.withLock { _running } }

    func begin() { lock.withLock { _generation += 1; _running += 1 } }

    /// True when no other Clear is running.
    func end() -> Bool { lock.withLock { _running -= 1; return _running == 0 } }

    /// No Clear has begun since `generation` was read, and none is running.
    func unchanged(since generation: Int) -> Bool { lock.withLock { _generation == generation && _running == 0 } }
}

/// The session and store a request of comment work must be signed as (`MessagesEngine
/// .sending(as:_:)`). The work holds that store for as long as its requests run, so the store
/// is never freed and its identifier never reused meanwhile; `sessionKey` additionally enforces
/// session identity across same-store replacements and storeless sessions (M2).
enum CommentRequestAccount {
    @TaskLocal static var store: ObjectIdentifier?
    @TaskLocal static var sessionKey: SessionKey?
}

extension MessagesEngine {
    nonisolated static func commentKey(_ id: UUID) -> String { id.uuidString.lowercased() }

    /// The session and store comment work starts under; nil signed out or without a store.
    func commentWorkSession() -> CommentWorkSession? {
        guard let s = scope, let store = s.store else { return nil }
        return CommentWorkSession(key: s.key, store: store.base)
    }

    /// The live lease-checked store for `work`, or nil once signed out, replaced (even same-store),
    /// or switched to another account.
    func currentStore(for work: CommentWorkSession) -> SessionStore? {
        guard let s = scope, s.key == work.key, let store = s.store, store.base === work.store else { return nil }
        return store
    }

    /// Still the live session `work` began under: no Sign Out, replacement, or other account since.
    func isCurrent(_ work: CommentWorkSession) -> Bool {
        currentStore(for: work) != nil
    }

    /// Runs `body` with its requests bound to `work`'s session and store: `authorizedData` signs
    /// one only while that session is still live, so a post that reaches the network after a Sign
    /// Out, same-store session replacement, or switch of account is never sent as the successor
    /// (it fails as not signed in). When `work` is nil, `sessionKey` still binds the request.
    nonisolated static func sending<T: Sendable>(
        as work: CommentWorkSession?, _ body: () async -> T
    ) async -> T {
        await sending(as: work, sessionKey: work?.key, body)
    }

    nonisolated static func sending<T: Sendable>(
        as work: CommentWorkSession?, sessionKey: SessionKey?, _ body: () async -> T
    ) async -> T {
        let key = work?.key ?? sessionKey
        let storeID = work.map { ObjectIdentifier($0.store) }
        return await MessagesEngine.$bound.withValue(key) {
            await CommentRequestAccount.$sessionKey.withValue(key) {
                await CommentRequestAccount.$store.withValue(storeID) {
                    await body()
                }
            }
        }
    }

    // MARK: The calls

    func lookUpComment(host: String, id: UUID) async -> CommentLookup {
        if let commentsRemote { return await commentsRemote.one(host: host, id: id) }
        let reader = commentsReader ?? CommentsClient(session: CommentsReadSession(apiBaseURL: apiBaseURL, clientHeader: clientHeader))
        commentsReader = reader
        do {
            guard let answer = try await reader.oneAnswer(host: host, id: id) else { return .notFound }
            return .found(answer.comment)
        } catch {
            return .failed
        }
    }

    func sendCommentDelete(_ id: UUID) async -> CommentDeleteResult {
        if let commentsRemote { return await commentsRemote.delete(id) }
        guard let token else { return .notSent }
        let request: URLRequest
        do { request = try await api.request("DELETE", "/v1/comments/\(Self.commentKey(id))", token: token) } catch {
            return .notSent
        }
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await config.transport.data(for: request) } catch {
            return Self.neverLeft(error) ? .notSent : .unknown
        }
        if (200..<300).contains(response.statusCode) { return .deleted }
        if response.statusCode >= 500 { return .unknown }
        handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
        return .refused(CommentsWire.error(status: response.statusCode, body: data))
    }

    /// Reads `token` (and builds the request) before its first suspension point, so a caller's
    /// `isCurrent(session)` check immediately before calling binds the request to that session
    /// (Codex round 44, item 4).
    func askCommentMine(_ id: UUID) async -> Bool? {
        if let commentsRemote { return await commentsRemote.mine(id) }
        guard let token else { return nil }
        guard let request = try? await api.request("GET", "/v1/comments/\(Self.commentKey(id))/mine", token: token) else { return nil }
        guard let answer = try? await config.transport.data(for: request) else { return nil }
        let (data, response) = answer
        guard response.statusCode == 200 else {
            if response.statusCode < 500 {
                handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
            }
            return nil
        }
        return (try? JSONDecoder().decode(CommentsWire.Mine.self, from: data))?.present
    }

    func sendRemoveMention(_ id: UUID, token used: String? = nil) async -> Result<Void, CommentsError> {
        if let commentsRemote { return await commentsRemote.removeMention(id) }
        guard let token = used ?? self.token else { return .failure(.notSignedIn) }
        let request: URLRequest
        do { request = try await api.request("DELETE", "/v1/comments/\(Self.commentKey(id))/mention", token: token) } catch {
            return .failure(.notSignedIn)
        }
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await config.transport.data(for: request) } catch { return .failure(.offline) }
        if (200..<300).contains(response.statusCode) { return .success(()) }
        if response.statusCode >= 500 { return .failure(.offline) }
        handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
        return .failure(CommentsWire.error(status: response.statusCode, body: data))
    }

    /// The request never left the phone: the system reports no connection, no host or no route
    /// before anything was sent. Anything else may have reached the server.
    nonisolated static func neverLeft(_ error: any Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    // MARK: Steps 1 to 4: the post and its cards

    func postComment(
        _ draft: CommentMentionDraft, post: @escaping @Sendable () async -> Result<Comment, CommentsError>
    ) async -> Result<Comment, CommentsError> {
        await boot()
        guard let originKey = await withSession(orElse: nil, { Self.bound ?? self.current.key }) else {
            return .failure(.notSignedIn)
        }
        // Its own task: a sheet that closes (and cancels its work) never stops the post's answer
        // from deciding the cards (design §2.2, edge case 17). Bound to its originating session
        // before freezing reservations and kept through authorization, delivery, and cleanup (M2).
        let task = Self.$bound.withValue(originKey) {
            Task { await self.runPost(draft, originKey: originKey, post: post) }
        }
        return await task.value
    }

    private func runPost(
        _ draft: CommentMentionDraft, originKey: SessionKey, post: @Sendable () async -> Result<Comment, CommentsError>
    ) async -> Result<Comment, CommentsError> {
        await boot()
        return await Self.$bound.withValue(originKey) {
            let prep: Result<(key: String, workSession: CommentWorkSession?, frozen: CommentMentionFreeze), CommentsError> =
                await self.withSession(orElse: .failure(.notSignedIn)) {
                    guard let liveScope = self.scope else { return .failure(.notSignedIn) }
                    // The account that tapped Post, checked before anything is written: from here the work
                    // is bound to its session and store, and the request is signed only as it.
                    if let account = draft.account, liveScope.stored?.accountID.lowercased() != account.lowercased() {
                        return .failure(.notSignedIn)
                    }
                    let key = Self.commentKey(draft.commentID)
                    let workSession = self.commentWorkSession()
                    let frozen = await self.freezeCommentMentions(draft)
                    // The reservations commit before the post is sent; not written, the post fails with
                    // today's line ("Couldn't post.") and Try Again freezes them again.
                    if frozen == .failed { return .failure(.server) }
                    if let work = self.commentMentionAfterFreeze { await work() }
                    // Signed out, replaced (even same-store), or another account while the reservations
                    // were written: the draft is that session's, and nothing is sent (the sheet keeps the words).
                    guard self.scope?.key == originKey else { return .failure(.notSignedIn) }
                    if let workSession, !self.isCurrent(workSession) { return .failure(.notSignedIn) }
                    return .success((key, workSession, frozen))
                }
            let key: String
            let workSession: CommentWorkSession?
            let frozen: CommentMentionFreeze
            switch prep {
            case .success(let prepared):
                key = prepared.key
                workSession = prepared.workSession
                frozen = prepared.frozen
            case .failure(let error):
                return .failure(error)
            }
            // No rows of this comment: the post only posts, bound to the originating session key
            // even when no store exists (M2).
            guard case .frozen(let earlierUnknown) = frozen, let workSession else {
                return await Self.sending(as: workSession, sessionKey: originKey, post)
            }
            self.commentPostsInFlight[key, default: 0] += 1
            let result = await Self.sending(as: workSession, sessionKey: originKey, post)
            // Signed out, replaced (even same-store), quarantined, or another account meanwhile:
            // retired work never writes under the successor's lease or touches its in-flight count.
            guard let activeStore = self.currentStore(for: workSession), !self.signOutQuarantined else { return result }
            self.commentPostsInFlight[key] = (self.commentPostsInFlight[key] ?? 1) - 1
            if self.commentPostsInFlight[key] == 0 { self.commentPostsInFlight[key] = nil }
            switch result {
            case .success(let comment):
                await self.deliverCommentMentions(comment, host: draft.host)
            case .failure(let error):
                await self.postFailed(key, error, earlierUnknown: earlierUnknown, store: activeStore)
            }
            // A card whose enqueue failed, or a lost answer, leaves its row `waiting`.
            self.scheduleCommentUpkeep()
            return result
        }
    }

    /// Step 1: one row per recipient, upserted: the reservation, keyed by comment and recipient.
    /// Unless `queued` or `unsent` an existing row takes this Post's page and time and goes
    /// `waiting`; a new one is `waiting` with no `client_id` (minted when its card first enters
    /// the outbox, step 2). A row whose friend is no longer in the set is `cancelled`.
    @discardableResult
    func freezeCommentMentions(_ draft: CommentMentionDraft) async -> CommentMentionFreeze {
        var named = [String]()
        for account in draft.recipients.map({ $0.lowercased() }) where ID16(uuidString: account) != nil && !named.contains(account) {
            named.append(account)
        }
        guard let store, let own else { return named.isEmpty ? .none : .failed }
        let key = Self.commentKey(draft.commentID)
        let host = draft.host
        let page = CommentMentionRules.page(draft.page, host: host) == nil ? nil : draft.page
        let me = own.account.uuidString
        let recipients = Array(named.filter { $0 != me }.prefix(FixedChoices.commentMentionsPerComment))
        let now = nowMs
        let chosen = recipients
        // Every row this post may settle is marked as possibly sent (`post_unknown`) in the same
        // transaction, before the request leaves: an answer that is lost is never forgotten, even
        // when nothing can be written after it. What was marked before this post is read first.
        let done = await store.attempt("messages.commentMentionFreeze") { db -> (rows: Bool, earlierUnknown: Bool) in
            let earlierUnknown = try db.int("SELECT 1 FROM comment_mention WHERE comment_id = ? AND post_unknown = 1 LIMIT 1", [key]) != nil
            let existing = try Row.fetchAll(
                db, sql: "SELECT recipient_account, state FROM comment_mention WHERE comment_id = ?", arguments: [key]
            ).map { (account: $0["recipient_account"] as String, state: $0["state"] as Int64) }
            for row in existing {
                if chosen.contains(row.account) {
                    try db.execute(
                        sql: """
                            UPDATE comment_mention SET page = ?, last_attempt_at = ?, state = ?, post_unknown = 1
                            WHERE comment_id = ? AND recipient_account = ? AND state NOT IN (?, ?)
                            """,
                        arguments: [
                            page, Int64(now), CommentMentionState.waiting.rawValue, key, row.account,
                            CommentMentionState.queued.rawValue, CommentMentionState.unsent.rawValue,
                        ]
                    )
                } else {
                    try db.execute(
                        sql: "UPDATE comment_mention SET state = ? WHERE comment_id = ? AND recipient_account = ? AND state IN (?, ?)",
                        arguments: [
                            CommentMentionState.cancelled.rawValue, key, row.account, CommentMentionState.waiting.rawValue,
                            CommentMentionState.idle.rawValue,
                        ]
                    )
                }
            }
            for account in chosen where !existing.contains(where: { $0.account == account }) {
                // Skip if this device already holds an outgoing mention card for this comment in
                // that DM so a very late retry after pruning never sends a second card (independent
                // round 44, item 3).
                let alreadySent = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT m.card_data FROM message m
                        JOIN conversation c ON c.id = m.conversation_id JOIN contact p ON p.id = c.peer_contact_id
                        JOIN contact a ON a.id = m.author_id
                        WHERE c.kind = 0 AND p.account_id = ? AND a.account_id = ? AND m.kind = ? AND m.state != ?
                          AND m.card_url LIKE '%/' || ?
                        """,
                    arguments: [account, me, StoredMessageKind.card.rawValue, StoredMessageState.unsent.rawValue, key]
                ).contains {
                    ($0["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredCardData.self, from: $0) }?.mention == true
                }
                if alreadySent { continue }
                try db.execute(
                    sql: """
                        INSERT INTO comment_mention (comment_id, host, page, created_at, last_attempt_at, recipient_account, state, post_unknown)
                        VALUES (?, ?, ?, ?, ?, ?, ?, 1)
                        """,
                    arguments: [key, host, page, Int64(now), Int64(now), account, CommentMentionState.waiting.rawValue]
                )
            }
            return (try db.int("SELECT 1 FROM comment_mention WHERE comment_id = ? LIMIT 1", [key]) != nil, earlierUnknown)
        }
        guard let done else { return chosen.isEmpty ? .none : .failed }
        return done.rows ? .frozen(earlierUnknown: done.earlierUnknown) : .none
    }

    /// Step 3, and step 4's unknown outcome. The rows were marked possibly sent before the post
    /// left (`freezeCommentMentions`), so an unknown outcome needs no write: they stay `waiting`
    /// and the reconcile decides. A refusal of a post whose id had no earlier unknown outcome,
    /// with no other post of it on its way: the rows go `idle` (that write failing leaves them
    /// `waiting`, and the reconcile settles them). After an earlier unknown outcome a refusal
    /// proves nothing (the lost one may have landed): they stay `waiting`.
    private func postFailed(_ key: String, _ error: CommentsError, earlierUnknown: Bool, store: SessionStore) async {
        switch error {
        case .offline, .server: return
        default: break
        }
        guard !earlierUnknown, commentPostsInFlight[key] == nil else { return }
        await store.attempt("messages.commentMentionPostFailed") { db -> Void in
            try db.execute(
                // Definite: this post did not land, and no earlier one may have.
                sql: "UPDATE comment_mention SET state = ?, post_unknown = 0 WHERE comment_id = ? AND state = ?",
                arguments: [CommentMentionState.idle.rawValue, key, CommentMentionState.waiting.rawValue]
            )
        }
    }

    /// Step 2: the server's answer (a 201, a retry's 201, or the comment found by `one`). Each
    /// `waiting` row is checked for safety only (still a friend, not blocked, in the answer's
    /// `mentions`); a row that fails is `cancelled`, nobody is added or promoted. Each row that
    /// passes becomes one card in its DM: the recheck (`claimCommentMention`), a fresh
    /// `client_id`, the message and its outbox row and `queued` commit in one transaction, so a
    /// Clear History and Data or a confirmed Delete in between sends nothing; the DM's saved
    /// draft stays. Returns the cards queued.
    @discardableResult
    func deliverCommentMentions(_ comment: Comment, host: String) async -> Int {
        guard let startStore = store, let own, comment.authorID?.lowercased() == own.account.uuidString,
              let link = SiteCommentLink.url(host: host, comment: comment.id) else { return 0 }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.commentsMentionSend, id: signposter.makeSignpostID())
        let key = Self.commentKey(comment.id)
        let mentioned = comment.mentions.map { Set($0.map { $0.accountID.lowercased() }) }
        let waits = waitsSQL()
        struct Pass: Sendable {
            var account: String
            var page: String?
            var conversation: String
        }
        let passes = await startStore.attempt("messages.commentMentionAnswer") { db -> [Pass] in
            var passes = [Pass]()
            let rows = try Row.fetchAll(
                db, sql: "SELECT recipient_account, page FROM comment_mention WHERE comment_id = ? AND state = ?",
                arguments: [key, CommentMentionState.waiting.rawValue]
            )
            for row in rows {
                let account: String = row["recipient_account"]
                // An answer without `mentions` (the feature off, an older server) authorizes no
                // card: the server stored no mention and readers see plain words.
                var conversation: String?
                if mentioned?.contains(account) == true { conversation = try Self.friendDM(account, waits: waits, in: db) }
                guard let conversation else {
                    try Self.cancelCommentMention(key, account: account, in: db)
                    continue
                }
                passes.append(Pass(account: account, page: row["page"], conversation: conversation))
            }
            return passes
        } ?? []
        if !passes.isEmpty, let work = commentMentionBeforeEnqueue { await work() }
        var queued = 0
        for pass in passes {
            guard let activeStore = self.store, activeStore.base === startStore.base else { break }
            let account = pass.account, conversation = pass.conversation
            // The card carries the reservation's page as the enqueue's transaction finds it: a Try
            // Again that changed it meanwhile (the page left out) makes this card stale, and it
            // is built once more from the row as it is now (review C2 item 6). Stale again, the
            // row stays `waiting`: that Try Again's own answer, or the reconcile, sends it.
            var page = pass.page
            for attempt in 0..<2 {
                var card = MessageCard(url: link, title: host, caption: comment.body, handle: comment.handle ?? own.handle)
                card.commentMention = CommentMentionCard(page: CommentMentionRules.page(page, host: host))
                let client = Identifiers.makeClientID(nowMs: nowMs)
                let expected = page
                let storedCard = await self.store(
                    OutgoingMessage(text: "", card: card), id: client.uuidString, conversationID: conversation, keepsDraft: true,
                    condition: { db in
                        try Self.claimCommentMention(key, account: account, conversation: conversation, client: client, page: expected, waits: waits, in: db)
                    }
                )
                if storedCard {
                    queued += 1
                    break
                }
                guard attempt == 0 else { break }
                guard let readStore = self.store, readStore.base === startStore.base else { break }
                // Not stored: still `waiting` with another page is a stale card; anything else
                // (settled, cancelled, under a Delete, a failed write) waits for its own path.
                let now: [String?]? = try? await readStore.read { db in
                    try Row.fetchAll(
                        db, sql: "SELECT page FROM comment_mention WHERE comment_id = ? AND recipient_account = ? AND state = ?",
                        arguments: [key, account, CommentMentionState.waiting.rawValue]
                    ).map { $0["page"] as String? }
                }
                guard let current = now?.first, current != page else { break }
                page = current
            }
        }
        signposter.endInterval(Signposts.commentsMentionSend, interval, "\(queued)")
        return queued
    }

    /// In the transaction that puts a mention card in the outbox: the reservation still
    /// `waiting` (not cleared, not settled meanwhile) with the `page` the card carries, no
    /// retraction of its comment, and still eligible (its DM the friend's, accepted, the friend
    /// not blocked). Passing, it takes the card's fresh `client_id` and goes `queued`; no longer
    /// eligible, `cancelled`; under a Delete still pending it stays `waiting` (a refused Delete
    /// leaves the comment, and the reconcile sends it then); with another page (a Try Again
    /// changed it) it stays as it is, for a card built from it. False: nothing is stored.
    nonisolated static func claimCommentMention(
        _ key: String, account: String, conversation: String, client: ID16, page: String?, waits: String, in db: Database
    ) throws -> Bool {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT page FROM comment_mention WHERE comment_id = ? AND recipient_account = ? AND state = ?",
            arguments: [key, account, CommentMentionState.waiting.rawValue]
        ), (row["page"] as String?) == page else { return false }
        if let phase = try db.int("SELECT phase FROM comment_retraction WHERE comment_id = ?", [key]) {
            if phase == 1 { try cancelCommentMention(key, account: account, in: db) }
            return false
        }
        guard try friendDM(account, waits: waits, in: db) == conversation else {
            try cancelCommentMention(key, account: account, in: db)
            return false
        }
        try db.execute(
            sql: "UPDATE comment_mention SET client_id = ?, state = ? WHERE comment_id = ? AND recipient_account = ? AND state = ?",
            arguments: [client.bytes, CommentMentionState.queued.rawValue, key, account, CommentMentionState.waiting.rawValue]
        )
        return true
    }

    nonisolated static func cancelCommentMention(_ key: String, account: String, in db: Database) throws {
        try db.execute(
            sql: "UPDATE comment_mention SET state = ? WHERE comment_id = ? AND recipient_account = ? AND state = ?",
            arguments: [CommentMentionState.cancelled.rawValue, key, account, CommentMentionState.waiting.rawValue]
        )
    }

    /// The server id of this account's DM with `account` when they are friends on this phone: an
    /// active DM, not a request either way, the peer not blocked. Nil otherwise.
    nonisolated static func friendDM(_ account: String, waits: String, in db: Database) throws -> String? {
        try String.fetchOne(
            db,
            sql: """
                SELECT c.server_id FROM conversation c JOIN contact p ON p.id = c.peer_contact_id
                WHERE c.kind = 0 AND c.state = ? AND NOT \(waits) AND p.account_id = ?
                  AND NOT EXISTS (SELECT 1 FROM block b WHERE b.account_id = p.account_id)
                ORDER BY c.last_activity_at DESC LIMIT 1
                """,
            arguments: [StoredConversationState.active.rawValue, account]
        )
    }

    /// Step 4: each comment with `waiting` rows and no post of it in flight is read once
    /// (`one`). Found and written by this account: step 2. `not_found` once the last attempt is
    /// over 10 minutes old: `idle` (younger: asked again later). A failed read: next run.
    /// `waiting` rows never expire.
    func reconcileCommentMentions() async {
        guard let session = commentWorkSession(), let startStore = currentStore(for: session), own != nil else { return }
        let rows = (try? await startStore.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT comment_id, host, max(last_attempt_at) AS last FROM comment_mention WHERE state = ? GROUP BY comment_id, host",
                arguments: [CommentMentionState.waiting.rawValue]
            ).map { (key: $0["comment_id"] as String, host: $0["host"] as String, last: UInt64($0["last"] as Int64)) }
        }) ?? []
        for row in rows where commentPostsInFlight[row.key] == nil {
            guard let id = UUID(uuidString: row.key) else { continue }
            let lookup = await lookUpComment(host: row.host, id: id)
            // Signed out or another account meanwhile: these rows are not its.
            guard let activeStore = currentStore(for: session) else { return }
            switch lookup {
            case .found(let comment) where comment.authorID?.lowercased() == own?.account.uuidString:
                // A post that started meanwhile decides with its own answer.
                guard commentPostsInFlight[row.key] == nil else { continue }
                await deliverCommentMentions(comment, host: row.host)
            case .found, .notFound:
                let now = nowMs
                guard now >= row.last, now - row.last > UInt64(FixedChoices.commentMentionUnknownAfter * 1000),
                      commentPostsInFlight[row.key] == nil else { continue }
                await activeStore.attempt("messages.commentMentionIdle") { db -> Void in
                    try db.execute(
                        sql: "UPDATE comment_mention SET state = ? WHERE comment_id = ? AND state = ? AND last_attempt_at <= ?",
                        arguments: [CommentMentionState.idle.rawValue, row.key, CommentMentionState.waiting.rawValue, Int64(row.last)]
                    )
                }
            case .failed:
                continue
            }
        }
    }

    /// `idle` rows from an earlier run of the app go at the engine's start (design §2.2 step 4).
    func dropIdleCommentMentions() async {
        await store?.attempt("messages.commentMentionStart") { db -> Void in
            try db.execute(sql: "DELETE FROM comment_mention WHERE state = ?", arguments: [CommentMentionState.idle.rawValue])
        }
    }

    /// Rows past 24 hours in `queued`, `cancelled` or `unsent`, retractions whose cards were
    /// taken back once their 24 hours ended, and Remove My Name marks whose card this device no
    /// longer holds (the card's chat or message is gone; design §1.4: the mark lives with the card).
    func pruneCommentMentions() async {
        let since = Int64(nowMs) - Int64(FixedChoices.commentMentionWindow * 1000)
        await store?.attempt("messages.commentMentionPrune") { db -> Void in
            try db.execute(
                sql: "DELETE FROM comment_mention WHERE state IN (?, ?, ?) AND created_at < ?",
                arguments: [
                    CommentMentionState.queued.rawValue, CommentMentionState.cancelled.rawValue, CommentMentionState.unsent.rawValue, since,
                ]
            )
            try db.execute(sql: "DELETE FROM comment_retraction WHERE phase = 1 AND unsends_done = 1 AND tapped_at < ?", arguments: [since])
            try db.execute(sql: """
                DELETE FROM comment_mention_removed
                WHERE NOT EXISTS (SELECT 1 FROM message m WHERE m.card_url LIKE '%/' || comment_mention_removed.comment_id)
                """)
        }
    }

    // MARK: The 24-hour count (design §2.3)

    /// For each friend, in the last 24 hours: this device's `waiting` rows (other comments' only;
    /// each counts once, it has no card yet) plus the union, by `client_id`, of its `queued` and
    /// `unsent` rows (other comments' only) and the mention cards from this account it holds in
    /// that DM. A card and its row count once.
    func commentMentionCounts(accountIDs: [String], excluding commentID: UUID?) async -> [String: Int] {
        await withSession(orElse: [:]) {
            guard let store = self.store, let own = self.own else { return [:] }
            let since = Int64(self.nowMs) - Int64(FixedChoices.commentMentionWindow * 1000)
            let excluded = commentID.map(Self.commentKey) ?? ""
            var excludedHost: String?
            if commentID != nil {
                excludedHost = (try? await store.read { db in
                    try String.fetchOne(db, sql: "SELECT host FROM comment_mention WHERE comment_id = ? LIMIT 1", arguments: [excluded])
                }) ?? nil
            }
            let excludedURL = commentID.flatMap { id in excludedHost.flatMap { SiteCommentLink.url(host: $0, comment: id)?.absoluteString } }
            let me = own.account.uuidString
            let accounts = Array(Set(accountIDs.map { $0.lowercased() }))
            return (try? await store.read { db -> [String: Int] in
                var out = [String: Int]()
                for account in accounts {
                    let waiting = try db.int(
                        "SELECT count(*) FROM comment_mention WHERE recipient_account = ? AND state = ? AND created_at >= ? AND comment_id != ?",
                        [account, CommentMentionState.waiting.rawValue, since, excluded]
                    ) ?? 0
                    var clients = Set<Data>()
                    for row in try Row.fetchAll(
                        db,
                        sql: """
                            SELECT client_id FROM comment_mention
                            WHERE recipient_account = ? AND state IN (?, ?) AND client_id IS NOT NULL AND created_at >= ? AND comment_id != ?
                            """,
                        arguments: [account, CommentMentionState.queued.rawValue, CommentMentionState.unsent.rawValue, since, excluded]
                    ) {
                        clients.insert(row["client_id"])
                    }
                    for row in try Row.fetchAll(
                        db,
                        sql: """
                            SELECT m.client_id, m.card_url, m.card_data FROM message m
                            JOIN conversation c ON c.id = m.conversation_id JOIN contact p ON p.id = c.peer_contact_id
                            JOIN contact a ON a.id = m.author_id
                            WHERE c.kind = 0 AND p.account_id = ? AND a.account_id = ? AND m.kind = ? AND m.sent_at >= ?
                            """,
                        arguments: [account, me, StoredMessageKind.card.rawValue, since]
                    ) {
                        let url: String? = row["card_url"]
                        guard url != excludedURL,
                              (row["card_data"] as Data?).flatMap({ try? JSONDecoder().decode(StoredCardData.self, from: $0) })?.mention == true
                        else { continue }
                        clients.insert(row["client_id"])
                    }
                    out[account] = Int(waiting) + clients.count
                }
                return out
            }) ?? [:]
        }
    }

    // MARK: Step 5: a Delete within 2 minutes (D5)

    /// The window: from the comment's own time (its UUIDv7) to the Delete tap, on the same clock.
    nonisolated static func withinDeleteWindow(_ id: UUID, tappedAtMs: UInt64) -> Bool {
        guard let made = ID16(uuidString: commentKey(id)).flatMap(Identifiers.clientIDTimestamp) else { return false }
        return tappedAtMs <= made || tappedAtMs - made <= UInt64(FixedChoices.commentMentionDeleteWindow * 1000)
    }

    /// `account`: the account that tapped Delete (its id). The Delete is bound to it, checked
    /// before anything is written: once another account (or none) is signed in, nothing is sent.
    func deleteComment(_ id: UUID, host: String, tappedAt: Date, account: String? = nil) async -> CommentDeleteOutcome {
        let tap = UInt64(max(0, tappedAt.timeIntervalSince1970 * 1000))
        guard Self.withinDeleteWindow(id, tappedAtMs: tap) else { return .outsideWindow }
        await boot()
        // Its own task, as a post's: the delete is the engine's from here, whatever the sheet does.
        // One at a time per comment: a second tap (another sheet) joins the one under way.
        // Bound to the originating session before coalescing (including task creation and completion
        // cleanup) so an old completion after session replacement never touches the successor's
        // `commentDeletesInFlight` or `commentDeleteTasks` (M1).
        return await withSession(orElse: .notDeleted(.notSignedIn)) {
            await self.coalescedDelete(Self.commentKey(id)) {
                await self.runDelete(id, host: host, tappedAtMs: tap, account: account)
            }
        }
    }

    /// `account` (an account id), when given, is the one signed in now. Nil asks nothing.
    func isSignedIn(as account: String?) -> Bool {
        guard let account else { return true }
        return session?.accountID.lowercased() == account.lowercased()
    }

    /// Runs `work`, the one Delete of `key` under way, or joins the one already running. The
    /// check and the registration happen in one turn of the actor, before any suspension, bound
    /// to the originating session so completion cleanup never crosses sessions (M1).
    private func coalescedDelete(
        _ key: String, _ work: @escaping @Sendable () async -> CommentDeleteOutcome
    ) async -> CommentDeleteOutcome {
        guard let originKey = scope?.key else { return .notDeleted(.notSignedIn) }
        if let running = commentDeleteTasks[key] {
            commentDeleteJoins += 1
            return await running.task.value
        }
        commentDeleteRun += 1
        let run = commentDeleteRun
        let task = Self.$bound.withValue(originKey) {
            Task { await work() }
        }
        commentDeleteTasks[key] = (run, task)
        let outcome = await task.value
        if scope?.key == originKey, commentDeleteTasks[key]?.run == run {
            commentDeleteTasks[key] = nil
        }
        return outcome
    }

    private func runDelete(_ id: UUID, host: String, tappedAtMs tap: UInt64, account: String?) async -> CommentDeleteOutcome {
        await boot()
        // The account that tapped, checked in the turn the work is bound to its store.
        guard isSignedIn(as: account), let session = commentWorkSession() else { return .notDeleted(.notSignedIn) }
        let key = Self.commentKey(id)
        // What the first claim read of an earlier request: a claim made again after a Clear
        // finds either no row (the Clear took it: a fresh Delete) or the row this run wrote.
        var firstEarlier: Bool?
        while true {
            // A Delete tapped during a Clear History and Data is not lost: it claims its row once
            // the Clear has ended, and goes.
            await commentClearsEnded()
            guard let activeStore = currentStore(for: session) else { return .notDeleted(.notSignedIn) }
            let clears = commentClearGeneration
            let sentAt = nowMs
            // The row, when this request leaves, and that it may have left (`unknown`), are
            // written before it goes: a kill, or an answer lost while nothing can be written,
            // never leaves an older time for `/mine` to settle against, nor a row that forgot a
            // request may have landed. What an earlier request left is read first: only a first
            // request's definite failure brings the comment back.
            let claim: (existed: Bool, unknown: Bool)? = await activeStore.attempt("messages.commentRetraction") { db in
                let unknown = try db.int("SELECT unknown FROM comment_retraction WHERE comment_id = ? AND phase = 0", [key])
                try db.execute(
                    sql: "INSERT OR IGNORE INTO comment_retraction (comment_id, host, tapped_at) VALUES (?, ?, ?)",
                    arguments: [key, host, Int64(tap)]
                )
                try db.execute(sql: "UPDATE comment_retraction SET unknown = 1 WHERE comment_id = ? AND phase = 0", arguments: [key])
                try Self.recordDeleteSent(key, at: sentAt, in: db)
                return (unknown != nil, unknown == 1)
            }
            guard let claim else { return .notDeleted(.server) }
            if let work = commentDeleteAfterClaim { await work() }
            let earlier = firstEarlier.map { claim.existed && $0 } ?? claim.unknown
            if firstEarlier == nil { firstEarlier = claim.unknown }
            // A Clear or a Sign Out since the claim was read: the request does not leave without
            // its row (the check and the request's start are one turn of the actor).
            guard mayDispatchCommentDelete(session, clears: clears) else { continue }
            publishCommentsDeleting()
            commentDeletesInFlight.insert(key)
            let result = await sendCommentDelete(id)
            commentDeletesInFlight.remove(key)
            let outcome = await settleDelete(key, id: id, result: result, sentAt: sentAt, earlierUnknown: earlier, session: session)
            // A Delete not yet definite, a confirmation or a take-back that failed: still owed.
            if isCurrent(session) { scheduleCommentUpkeep() }
            return outcome
        }
    }

    /// A DELETE claimed under `session`, its claim read when the Clears were at `clears`, may
    /// leave now: still that account, no Clear begun since and none running. Every DELETE (a
    /// sheet's first and the upkeep's repeats) passes it in the actor turn its request starts,
    /// and a Clear moves `commentClearGeneration` before it suspends, so no request leaves once
    /// a Clear may have removed its row.
    func mayDispatchCommentDelete(_ session: CommentWorkSession, clears: Int) -> Bool {
        isCurrent(session) && commentClearFence.unchanged(since: clears)
    }

    /// Returns once no Clear History and Data is running.
    func commentClearsEnded() async {
        while commentClearsRunning > 0 {
            await withCheckedContinuation { commentClearWaiters.append($0) }
        }
    }

    /// The upkeep's claimed repeat of a DELETE: not sent when a Clear or a Sign Out came after
    /// the claim was read (`mayDispatchCommentDelete`). Nil: not sent.
    private func sendClaimedDelete(_ key: String, id: UUID, clears: Int, session: CommentWorkSession) async -> CommentDeleteResult? {
        if let work = commentDeleteAfterClaim { await work() }
        guard mayDispatchCommentDelete(session, clears: clears) else { return nil }
        commentDeletesInFlight.insert(key)
        let result = await sendCommentDelete(id)
        commentDeletesInFlight.remove(key)
        return result
    }

    /// A DELETE of `key` leaves at `ms`: recorded before it is sent (never moved back).
    nonisolated static func recordDeleteSent(_ key: String, at ms: UInt64, in db: Database) throws {
        try db.execute(
            sql: "UPDATE comment_retraction SET last_sent_at = max(coalesce(last_sent_at, 0), ?) WHERE comment_id = ? AND phase = 0",
            arguments: [Int64(ms), key]
        )
    }

    /// Applies one DELETE's result to its retraction row, in the store the request was sent from.
    /// `earlierUnknown`: a request before this one may have landed (read before this one was
    /// marked as possibly sent).
    private func settleDelete(
        _ key: String, id: UUID, result: CommentDeleteResult, sentAt: UInt64, earlierUnknown: Bool, session: CommentWorkSession
    ) async -> CommentDeleteOutcome {
        // Signed out or another account meanwhile: the row went with the old store, as below.
        guard let readStore = currentStore(for: session) else { return result == .deleted ? .deleted : .pending }
        let pending = ((try? await readStore.read { db in
            try db.int("SELECT 1 FROM comment_retraction WHERE comment_id = ? AND phase = 0", [key])
        }) ?? nil) != nil
        // The row ended meanwhile (another request confirmed it, or the account's data went).
        guard pending, let writeStore = currentStore(for: session) else { return result == .deleted ? .deleted : .pending }
        switch result {
        case .deleted:
            await confirmRetraction(key, id: id, session: session)
            return .deleted
        case .unknown:
            // Marked before it left: nothing to write.
            return .pending
        case .notSent, .refused:
            var error = CommentsError.offline
            if case .refused(let e) = result { error = e }
            if !earlierUnknown {
                // The first request: definite. The comment comes back, the cards stay. A row
                // that could not be ended is still `deleting`: the upkeep sends the DELETE again,
                // so the comment stays hidden rather than come back and go later.
                let ended: Void? = await writeStore.attempt("messages.commentRetractionEnd") { db -> Void in
                    try db.execute(sql: "DELETE FROM comment_retraction WHERE comment_id = ? AND phase = 0", arguments: [key])
                }
                guard ended != nil else { return .pending }
                publishCommentsDeleting()
                // Every open sheet hears it, not only the one that tapped: another may have hidden
                // the comment while the request was on its way.
                emit(.commentDeleteRefused(id))
                return .notDeleted(error)
            }
            // After an unknown outcome it proves nothing: the comment's own state settles it.
            await writeStore.attempt("messages.commentRetractionMine") { db -> Void in
                try db.execute(sql: "UPDATE comment_retraction SET needs_mine = 1 WHERE comment_id = ? AND phase = 0", arguments: [key])
                if result != .notSent {
                    try db.execute(
                        sql: "UPDATE comment_retraction SET last_sent_at = max(coalesce(last_sent_at, 0), ?) WHERE comment_id = ?",
                        arguments: [Int64(sentAt), key]
                    )
                }
            }
            return .pending
        }
    }

    /// Each run online: a `deleting` row not in flight sends its DELETE again (an earlier one's
    /// fate is unknown, the app may have been killed) until a definite answer; one that needs it
    /// asks `GET …/mine` no sooner than 10 minutes after the last DELETE left. A confirmed row
    /// whose cards were not taken back yet takes them back.
    func settleCommentRetractions() async {
        await withSession(orElse: ()) {
            await self.performSettleCommentRetractions()
        }
    }

    private func performSettleCommentRetractions() async {
        guard let session = commentWorkSession(), let startStore = currentStore(for: session), own != nil else { return }
        struct Pending: Sendable {
            var key: String
            var needsMine: Bool
            var lastSent: UInt64
        }
        let rows: [Pending] = (try? await startStore.read { db -> [Pending] in
            try Row.fetchAll(db, sql: "SELECT comment_id, needs_mine, coalesce(last_sent_at, tapped_at) AS last FROM comment_retraction WHERE phase = 0")
                .map { row -> Pending in
                    Pending(key: row["comment_id"] as String, needsMine: (row["needs_mine"] as Int64) == 1, lastSent: UInt64(row["last"] as Int64))
                }
        }) ?? []
        for row in rows where !commentDeletesInFlight.contains(row.key) && commentDeleteTasks[row.key] == nil {
            guard let id = UUID(uuidString: row.key) else { continue }
            if let work = commentRetractionBeforeRequest { await work() }
            if row.needsMine {
                let now = nowMs
                guard now >= row.lastSent, now - row.lastSent >= UInt64(FixedChoices.commentMentionDeleteSettleAfter * 1000) else { continue }
                // No suspension between this check and `askCommentMine` reading `token`: binds
                // the request to `session` (Codex round 44, item 4).
                guard isCurrent(session) else { return }
                // No answer (offline, a session that cannot be used): asked again next run.
                let answer = await askCommentMine(id)
                // Signed out or another account meanwhile: neither the row nor the sheet is its.
                guard let activeStore = currentStore(for: session) else { return }
                guard let present = answer else { continue }
                if !present {
                    await confirmRetraction(row.key, id: id, session: session)
                } else {
                    let key = row.key
                    let ended: Bool? = await activeStore.attempt("messages.commentRetractionRefused") { db -> Bool in
                        guard try db.int("SELECT 1 FROM comment_retraction WHERE comment_id = ? AND phase = 0", [key]) != nil else { return false }
                        try db.execute(sql: "DELETE FROM comment_retraction WHERE comment_id = ? AND phase = 0", arguments: [key])
                        return true
                    }
                    // Not stored: still pending, and said nowhere; the next run asks again. Gone
                    // meanwhile (a Clear): nothing to say.
                    guard ended == true else { continue }
                    publishCommentsDeleting()
                    emit(.commentDeleteRefused(id))
                }
            } else {
                // A row nobody is sending: whatever became of the request before, its outcome
                // is unknown. This attempt is recorded before it leaves; not recorded, it waits.
                // The claim needs the row still pending (a Clear, or another request that settled
                // it meanwhile, leaves nothing to repeat), and a Clear after it, before the request
                // leaves, cancels it (`sendClaimedDelete`).
                guard let activeStore = currentStore(for: session) else { return }
                let sentAt = nowMs
                let clears = commentClearGeneration
                let claimed = await activeStore.attempt("messages.commentRetractionRepeat") { db -> Bool in
                    guard try db.int("SELECT 1 FROM comment_retraction WHERE comment_id = ? AND phase = 0", [row.key]) != nil else { return false }
                    try db.execute(sql: "UPDATE comment_retraction SET unknown = 1 WHERE comment_id = ? AND phase = 0", arguments: [row.key])
                    try Self.recordDeleteSent(row.key, at: sentAt, in: db)
                    return true
                }
                guard claimed == true else { continue }
                // Registered as the comment's one Delete: a tap of Delete meanwhile joins it.
                let key = row.key
                _ = await coalescedDelete(key) {
                    guard let result = await self.sendClaimedDelete(key, id: id, clears: clears, session: session) else { return .pending }
                    // The row's earlier request, whatever became of it, may have landed.
                    return await self.settleDelete(key, id: id, result: result, sentAt: sentAt, earlierUnknown: true, session: session)
                }
                guard isCurrent(session) else { return }
            }
        }
        // Confirmed, killed before the unsends (edge case 52g): no second DELETE, the unsends.
        guard let owedStore = currentStore(for: session) else { return }
        let owed = (try? await owedStore.read { db in
            try String.fetchAll(db, sql: "SELECT comment_id FROM comment_retraction WHERE phase = 1 AND unsends_done = 0")
        }) ?? []
        for key in owed {
            if let id = UUID(uuidString: key) { await takeBackMentionCards(key, id: id, session: session) }
        }
    }

    /// `confirmed`: the comment is gone. Its rows: `queued` → `unsent`, `waiting` and `idle` →
    /// `cancelled`; then every mention card of it from this account is taken back.
    private func confirmRetraction(_ key: String, id: UUID, session: CommentWorkSession) async {
        guard let activeStore = currentStore(for: session) else { return }
        await activeStore.attempt("messages.commentRetractionConfirmed") { db -> Void in
            try db.execute(sql: "UPDATE comment_retraction SET phase = 1 WHERE comment_id = ?", arguments: [key])
            try db.execute(
                sql: "UPDATE comment_mention SET state = ? WHERE comment_id = ? AND state = ?",
                arguments: [CommentMentionState.unsent.rawValue, key, CommentMentionState.queued.rawValue]
            )
            try db.execute(
                sql: "UPDATE comment_mention SET state = ? WHERE comment_id = ? AND state IN (?, ?)",
                arguments: [CommentMentionState.cancelled.rawValue, key, CommentMentionState.waiting.rawValue, CommentMentionState.idle.rawValue]
            )
        }
        guard isCurrent(session) else { return }
        publishCommentsDeleting()
        // Publish the confirmed deletion directly so open sheets never depend on observing the
        // pending-delete set transition (Codex round 49, item 2).
        emit(.commentDeleteConfirmed(id))
        await takeBackMentionCards(key, id: id, session: session)
    }

    /// Takes back every **mention card** (never an ordinary comment card) from this account whose
    /// `url` names the comment, through the existing unsend path: a card that never left the
    /// outbox is dropped, one whose upload may have landed waits for its `seq`. Only within the
    /// recipients' 24 hours from the tap; past them the unsends are skipped. The work is done
    /// (`unsends_done`) only once every card has a durable outcome: its unsend stored, or a
    /// definite no (gone, already unsent, past its window). A read or a write that failed
    /// leaves it owed, and the next upkeep runs it again. Signed out or another account
    /// meanwhile, it stops: the unsend path writes to the store signed in now.
    /// True once the work is done and stored.
    @discardableResult
    private func takeBackMentionCards(_ key: String, id: UUID, session: CommentWorkSession) async -> Bool {
        // One pass per comment at a time: one asked meanwhile runs after it, on the cards as they
        // are then, and only the last pass's outcome is stored (Codex code rounds 40 and 41: an
        // older pass that read the cards before a late one arrived marked the take-back done).
        if commentTakeBacksRunning[key] != nil {
            commentTakeBacksRunning[key] = true
            return false
        }
        commentTakeBacksRunning[key] = false
        defer { commentTakeBacksRunning[key] = nil }
        while true {
            guard let settled = await takeBackPass(key, id: id, session: session) else { return false }
            if commentTakeBacksRunning[key] == true {
                commentTakeBacksRunning[key] = false
                continue
            }
            guard let activeStore = currentStore(for: session) else { return false }
            // Done only when every card has its outcome; not done, owed in the store as well.
            let flag = settled ? 1 : 0
            let stored: Void? = await activeStore.attempt("messages.commentRetractionDone") { db -> Void in
                try db.execute(sql: "UPDATE comment_retraction SET unsends_done = ? WHERE comment_id = ? AND phase = 1", arguments: [flag, key])
            }
            if commentTakeBacksRunning[key] == true {
                commentTakeBacksRunning[key] = false
                continue
            }
            return settled && stored != nil
        }
    }

    /// One take-back pass: true once every card has a durable outcome, false when one is still
    /// owed, nil when it stopped (signed out, another account, the store unreadable).
    private func takeBackPass(_ key: String, id: UUID, session: CommentWorkSession) async -> Bool? {
        guard let activeStore = currentStore(for: session), let own else { return nil }
        let signposter = Signposts.signposter
        let interval = signposter.beginInterval(Signposts.commentsMentionUnsend, id: signposter.makeSignpostID())
        var count = 0
        defer { signposter.endInterval(Signposts.commentsMentionUnsend, interval, "\(count)") }
        let row: (host: String, tapped: UInt64)?
        do {
            row = try await activeStore.read { db in
                try Row.fetchOne(db, sql: "SELECT host, tapped_at FROM comment_retraction WHERE comment_id = ? AND phase = 1", arguments: [key])
                    .map { (host: $0["host"] as String, tapped: UInt64($0["tapped_at"] as Int64)) }
            }
        } catch {
            Self.logFailure("messages.commentRetractionRead", error)
            return nil
        }
        if let row, nowMs <= row.tapped + UInt64(FixedChoices.commentMentionWindow * 1000),
           let url = SiteCommentLink.url(host: row.host, comment: id)?.absoluteString {
            guard let readStore = currentStore(for: session), let cards = await ownMentionCards(url: url, own: own.account, in: readStore) else { return nil }
            if let work = commentTakeBackAfterRead { await work() }
            var settled = true
            for card in cards {
                guard isCurrent(session) else { return nil }
                do {
                    try await unsendMessage(messageID: card.message, conversationID: card.conversation, retracting: true)
                    count += 1
                } catch let error as MessagesError where [.notFound, .notAllowed, .tooLate].contains(error) {
                    // A definite no: nothing of that card is left to take back.
                    Self.logFailure("messages.commentMentionUnsend", error)
                } catch {
                    Self.logFailure("messages.commentMentionUnsend", error)
                    settled = false
                }
            }
            return settled
        }
        return true
    }

    /// This account's mention cards naming `url` that are not unsent: (client id, conversation).
    /// Nil when they could not be read.
    private func ownMentionCards(url: String, own: ID16, in store: SessionStore) async -> [(message: String, conversation: String)]? {
        try? await store.read { db -> [(message: String, conversation: String)] in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT m.client_id, m.card_data, c.server_id FROM message m JOIN conversation c ON c.id = m.conversation_id
                    JOIN contact a ON a.id = m.author_id
                    WHERE m.card_url = ? AND a.account_id = ? AND m.kind = ? AND m.state != ?
                    """,
                arguments: [url, own.uuidString, StoredMessageKind.card.rawValue, StoredMessageState.unsent.rawValue]
            ).compactMap { r in
                guard (r["card_data"] as Data?).flatMap({ try? JSONDecoder().decode(StoredCardData.self, from: $0) })?.mention == true,
                      let client = ID16(blob: r["client_id"] as Data) else { return nil }
                return (message: client.uuidString, conversation: r["server_id"] as String)
            }
        }
    }

    /// A mention card of a confirmed retraction that reached this device after it (a self copy
    /// from another of the account's phones) is taken back on arrival, for 24 hours. The
    /// take-back is reopened first (`unsends_done = 0`, written before any unsend), so an unsend
    /// that fails stays owed and the upkeep runs it again; it is done again only once every card
    /// has a durable outcome (`takeBackMentionCards`). A read that fails is owed the same way.
    func takeBackLateMentionCards() async {
        // One scan at a time: one asked meanwhile runs after it, so only the last scan, which
        // saw every card, sets or clears what is owed (Codex code round 41).
        if commentLateScanRunning {
            commentLateScanAgain = true
            return
        }
        commentLateScanRunning = true
        defer { commentLateScanRunning = false }
        repeat {
            commentLateScanAgain = false
            await lateTakeBackScan()
        } while commentLateScanAgain
    }

    private func lateTakeBackScan() async {
        guard let session = commentWorkSession(), let startStore = currentStore(for: session), let own else { return }
        let since = Int64(nowMs) - Int64(FixedChoices.commentMentionWindow * 1000)
        let read = try? await startStore.read { db in
            try Row.fetchAll(db, sql: "SELECT comment_id, host FROM comment_retraction WHERE phase = 1 AND tapped_at >= ?", arguments: [since])
                .map { (key: $0["comment_id"] as String, host: $0["host"] as String) }
        }
        guard isCurrent(session) else { return }
        // A failed read: what it would have found is owed all the same.
        var owed = read == nil
        var reopened = false
        for row in read ?? [] {
            guard let id = UUID(uuidString: row.key), let url = SiteCommentLink.url(host: row.host, comment: id)?.absoluteString else { continue }
            guard let readStore = currentStore(for: session) else { return }
            if let cards = await ownMentionCards(url: url, own: own.account, in: readStore), cards.isEmpty { continue }
            guard let writeStore = currentStore(for: session) else { return }
            let key = row.key
            let stored: Void? = await writeStore.attempt("messages.commentRetractionReopen") { db -> Void in
                try db.execute(sql: "UPDATE comment_retraction SET unsends_done = 0 WHERE comment_id = ? AND phase = 1", arguments: [key])
            }
            reopened = reopened || stored != nil
            let done = await takeBackMentionCards(key, id: id, session: session)
            // Not done: owed in memory too, whatever the store says. An older pass that read
            // the cards before this one's arrived may still mark the take-back done in the
            // store after this reopen (Codex code round 40, item 1); the engine keeps it until
            // a run finishes it (a relaunch's connect runs this again).
            if !done { owed = true }
            guard isCurrent(session) else { return }
        }
        commentLateTakeBackOwed = owed
        // An unsend that failed leaves the take-back owed.
        if reopened || owed { scheduleCommentUpkeep() }
    }

    /// The comments whose Delete is still being repeated, for every sheet. The one way they are
    /// published: each publication is bound to the store it read and to its place in line, so
    /// one begun before a Sign Out, a switch of account or a Clear, or overtaken by a later one,
    /// is dropped. A read that fails says nothing: the last word stands (never "nothing is
    /// pending", which would show a comment whose Delete may have landed), and the upkeep,
    /// armed for it, reads again.
    func publishCommentsDeleting() {
        guard let s = scope else { return }
        s.commentsDeletingGeneration += 1
        guard let store = s.store else {
            s.commentsDeletingKnown = nil
            emit(.commentsDeleting([]))
            return
        }
        let key = s.key
        let generation = s.commentsDeletingGeneration
        commentsDeletingUnderWay += 1
        Task {
            defer { self.commentsDeletingUnderWay -= 1 }
            let ids = await self.readCommentsDeleting(store)
            await self.inSession(key) {
                await self.finishCommentsDeletingPublish(generation: generation, storeBase: store.base, ids: ids)
            }
        }
    }

    private func finishCommentsDeletingPublish(generation: Int, storeBase: MessagesStore, ids: Set<UUID>?) {
        guard let s = scope, generation == s.commentsDeletingGeneration, s.store?.base === storeBase else { return }
        guard let ids else {
            s.commentsDeletingStale = true
            scheduleCommentUpkeep()
            return
        }
        s.commentsDeletingStale = false
        s.commentsDeletingKnown = (storeBase, ids)
        emit(.commentsDeleting(ids))
    }

    /// For a new subscriber, before the account (a restart's reopened thread keeps them hidden
    /// from its first read): the last word published for the store signed in now, else a read
    /// that no Sign Out, switch, Clear or later publication overtook. Nil when none could be had;
    /// a publication follows once the upkeep reads again.
    func commentsDeletingForSubscriber() async -> Set<UUID>? {
        await withSession(orElse: []) {
            for _ in 0 ..< 3 {
                guard let store = current.store else { return [] }
                if let known = current.commentsDeletingKnown, known.store === store.base { return known.ids }
                let key = current.key
                let generation = current.commentsDeletingGeneration
                let ids = await readCommentsDeleting(store)
                guard current.key == key, current.live, !signOutQuarantined else { return nil }
                guard generation == current.commentsDeletingGeneration, current.store?.base === store.base else { continue }
                guard let ids else {
                    current.commentsDeletingStale = true
                    scheduleCommentUpkeep()
                    return nil
                }
                current.commentsDeletingKnown = (store.base, ids)
                return ids
            }
            return nil
        }
    }

    /// The pending Deletes as stored; nil when they could not be read.
    private func readCommentsDeleting(_ store: SessionStore) async -> Set<UUID>? {
        if let fail = commentsDeletingReadFails {
            let shouldFail = await fail()
            if shouldFail { return nil }
        }
        let keys = try? await store.read({ db in
            try String.fetchAll(db, sql: "SELECT comment_id FROM comment_retraction WHERE phase = 0")
        })
        if let work = commentsDeletingAfterRead { await work() }
        guard let keys else { return nil }
        return Set(keys.compactMap(UUID.init(uuidString:)))
    }

    // MARK: The upkeep

    /// At each connect, and every `commentUpkeepEvery` while something waits and Plain is
    /// online: lost answers reconciled, Deletes repeated or settled, old rows pruned.
    func commentMentionsUpkeep() async {
        guard let s = scope, !s.commentUpkeepRunning, s.store != nil, s.token != nil else { return }
        s.commentUpkeepRunning = true
        await Self.$bound.withValue(s.key) {
            // The pending Deletes could not be read last time: read and publish them again.
            if s.commentsDeletingStale { publishCommentsDeleting() }
            // A banned account keeps its session for the comments API (Delete, `/mine`) but sends
            // nothing through Messages: only its Deletes are settled, so a comment never stays
            // hidden for good. The cards wait for an account that may send again.
            if s.stored?.banned == true {
                await settleCommentRetractions()
                s.commentUpkeepRunning = false
                scheduleCommentUpkeep()
                return
            }
            await pruneCommentMentions()
            await reconcileCommentMentions()
            await settleCommentRetractions()
            // A self copy stored just before a kill, its take-back never reopened.
            await takeBackLateMentionCards()
            s.commentUpkeepRunning = false
            scheduleCommentUpkeep()
        }
    }

    /// One later run, while work is still owed and Plain is in front and connected. The one
    /// place that decides whether comment work is owed: a `waiting` reservation (a lost answer,
    /// a card whose enqueue failed), a Delete not yet definite, or a take-back not done (a
    /// confirmation or an unsend that failed to store, or a late card's take-back that could be
    /// neither reopened nor finished, held in memory). Every delivery and retraction step
    /// calls it when it ends, whatever it managed, so nothing owed waits for a reconnect: a
    /// recipient's 24 hours for an unsend can run out meanwhile.
    func scheduleCommentUpkeep() {
        guard let s = scope, let every = commentUpkeepEvery, let store = s.store else { return }
        // Armed already: its check may have read before this step's write, so it looks again
        // once it is done (an armed wait runs the upkeep anyway).
        guard s.commentUpkeepTask == nil else {
            s.commentUpkeepRecheck = true
            return
        }
        s.commentUpkeepRecheck = false
        s.commentUpkeepRun += 1
        let key = s.key
        let run = s.commentUpkeepRun, sleep = config.sleep, lateOwed = s.commentLateTakeBackOwed || s.commentsDeletingStale
        let customCheck = commentOwedCheck
        s.commentUpkeepTask = Task { [weak self] in
            // A read that fails says nothing about the work: it counts as owed, and the run
            // after the wait looks again.
            let stored: Bool
            if let customCheck {
                stored = (try? await customCheck(store.base)) ?? true
            } else {
                stored = (try? await Self.commentWorkOwed(store)) ?? true
            }
            let owed = lateOwed || stored
            guard owed else {
                if let self {
                    await self.inSession(key) {
                        await self.finishCommentUpkeepNothingOwed(run)
                    }
                }
                return
            }
            await sleep(every)
            guard !Task.isCancelled, let self else { return }
            await self.inSession(key) {
                await self.runScheduledCommentUpkeep(run)
            }
        }
    }

    private func finishCommentUpkeepNothingOwed(_ run: Int) {
        _ = endCommentUpkeepWait(run, nothingOwed: true)
    }

    private func runScheduledCommentUpkeep(_ run: Int) async {
        guard endCommentUpkeepWait(run, nothingOwed: false), commentUpkeepCanRun() else { return }
        await commentMentionsUpkeep()
    }

    /// Whether the store holds comment work still owed.
    @Sendable nonisolated static func commentWorkOwed(_ store: MessagesStore) async throws -> Bool {
        try await store.read { db in try commentWorkOwed(in: db) }
    }

    private nonisolated static func commentWorkOwed(_ store: SessionStore) async throws -> Bool {
        try await store.read { db in try commentWorkOwed(in: db) }
    }

    private nonisolated static func commentWorkOwed(in db: Database) throws -> Bool {
        try db.int("SELECT 1 FROM comment_mention WHERE state = 0 LIMIT 1") != nil
            || db.int("SELECT 1 FROM comment_retraction WHERE phase = 0 OR unsends_done = 0 LIMIT 1") != nil
    }

    /// The upkeep may run now: Plain in front and Messages connected, or the account banned (its
    /// loops stop, but its Deletes and `/mine` still answer).
    func commentUpkeepCanRun() -> Bool {
        guard active, token != nil else { return false }
        return connection == .connected || session?.banned == true
    }

    /// The armed wait `run` ends. False: it is no longer the current one (a Sign Out cancelled
    /// it). A check that found nothing owed looks again when a step asked meanwhile.
    @discardableResult
    private func endCommentUpkeepWait(_ run: Int, nothingOwed: Bool) -> Bool {
        guard run == commentUpkeepRun else { return false }
        commentUpkeepTask = nil
        if nothingOwed, commentUpkeepRecheck { scheduleCommentUpkeep() }
        return true
    }

    /// Sign Out, Delete Account: the rows went with the store; what was in memory goes too.
    func resetCommentMentions() {
        guard scope != nil else { return }
        commentUpkeepTask?.cancel()
        commentUpkeepTask = nil
        commentUpkeepRun += 1
        commentUpkeepRecheck = false
        commentLateTakeBackOwed = false
        commentPostsInFlight = [:]
        commentDeletesInFlight = []
        commentDeleteTasks = [:]
        commentsDeletingGeneration += 1
        commentsDeletingKnown = nil
        commentsDeletingStale = false
        emit(.commentsDeleting([]))
    }

    /// Clear History and Data: every row of comment mentions goes. False when they could not
    /// be removed: the clear reports it, nothing is said to be gone, and the pending Deletes are
    /// published as they still stand. It waits for the store a launch is still opening; no
    /// store open while its files are there (one that failed to open) is a failure too, since
    /// its rows would come back with it. Signed out, nothing kept: nothing is held, so it is done.
    @discardableResult
    func clearCommentMentions() async -> Bool {
        await boot()
        return await withSession(orElse: false) {
            guard let store = self.store else { return !self.storeFilesExist() }
            // From here no DELETE leaves (`mayDispatchCommentDelete`): one whose claim was read
            // before now, or claims while this runs, could find its row gone. Moved in the turn that
            // asks for the removal, so no request can start between the rows' removal and this mark.
            self.commentClearFence.begin()
            defer {
                if self.commentClearFence.end() {
                    let waiters = self.commentClearWaiters
                    self.commentClearWaiters = []
                    for waiter in waiters { waiter.resume() }
                }
            }
            let discarded: [String]? = await store.attempt("messages.commentMentionClear") { db -> [String] in
                let pending = try String.fetchAll(db, sql: "SELECT comment_id FROM comment_retraction WHERE phase = 0")
                try db.execute(sql: "DELETE FROM comment_mention")
                try db.execute(sql: "DELETE FROM comment_retraction")
                try db.execute(sql: "DELETE FROM comment_mention_removed")
                return pending
            }
            guard let discarded, let activeStore = self.store, activeStore.sameLease(store) else {
                self.publishCommentsDeleting()
                return false
            }
            let cancelled = Set(discarded.compactMap(UUID.init(uuidString:)))
                .union(self.commentDeletesInFlight.compactMap(UUID.init(uuidString:)))
            self.commentDeletesInFlight = []
            self.commentsDeletingGeneration += 1
            self.commentsDeletingKnown = (store.base, [])
            self.commentsDeletingStale = false
            self.emit(.commentsDeleting([]))
            // Tell open sheets which pending deletes Clear History discarded so they release local
            // hiding and re-read their window (Codex round 53, item 3).
            if !cancelled.isEmpty { self.emit(.commentDeletesCancelled(Array(cancelled))) }
            return true
        }
    }

    // MARK: Remove My Name (design §1.4)

    /// The mark is written only to the store of the account that asked: an answer that comes
    /// back after a Sign Out, or once another account is signed in, is not that account's (its
    /// own name may still be in the comment), so it writes nothing and reports no success.
    /// `account`: the account that tapped (its id). The request goes only while it is signed
    /// in: checked in the turn the request starts, so it is never sent as another account.
    func removeMyName(fromComment id: UUID, account: String? = nil) async -> Result<Void, CommentsError> {
        await boot()
        return await withSession(orElse: .failure(.notSignedIn)) {
            // Single owner of `comments.mention.remove` across the sheet, Messages and Passport
            // (Codex round 48, item 5).
            let signposter = Signposts.signposter
            let interval = signposter.beginInterval(Signposts.commentsMentionRemove, id: signposter.makeSignpostID())
            defer { signposter.endInterval(Signposts.commentsMentionRemove, interval) }
            guard isSignedIn(as: account) else { return .failure(.notSignedIn) }
            guard let workSession = commentWorkSession() else {
                // A banned account on a fresh install has no store: bind to the session token
                // captured before the request and skip the local card mark (Codex round 45, item 2).
                guard let s = scope, let session = s.stored, !session.invalid, let capturedToken = s.token else { return .failure(.notSignedIn) }
                let removedAccount = (account ?? session.accountID).lowercased()
                let result = await sendRemoveMention(id, token: capturedToken)
                guard s.live, !signOutQuarantined, s.token == capturedToken else { return .failure(.notSignedIn) }
                if case .success = result {
                    emit(.commentNameRemoved(commentID: id, accountID: removedAccount))
                }
                return result
            }
            // A Clear History and Data from here on removes every mark: one begun before the
            // answer is written leaves none (the card offers it again; a repeat is a harmless 204).
            let removedAccount = (account ?? own?.account.uuidString ?? session?.accountID)?.lowercased()
            let clears = commentClearGeneration
            let result = await sendRemoveMention(id)
            guard isCurrent(workSession), !signOutQuarantined else { return .failure(.notSignedIn) }
            guard case .success = result else { return result }
            // Publish the server-confirmed removal independently of the local card-mark write so open
            // sheets always converge to plain `@handle` (Codex round 53, item 2).
            if let removedAccount { emit(.commentNameRemoved(commentID: id, accountID: removedAccount)) }
            if let work = commentRemovalBeforeWrite { await work() }
            guard let writeStore = currentStore(for: workSession), !signOutQuarantined else { return .failure(.notSignedIn) }
            let key = Self.commentKey(id)
            let now = nowMs
            let fence = commentClearFence
            let written = await writeStore.attempt("messages.commentMentionRemoved") { db -> [String]? in
                // Checked in the write itself: a Clear begun since the request leaves no mark.
                guard fence.unchanged(since: clears) else { return nil }
                try db.execute(
                    sql: "INSERT OR REPLACE INTO comment_mention_removed (comment_id, removed_at) VALUES (?, ?)", arguments: [key, Int64(now)]
                )
                return try String.fetchAll(
                    db,
                    sql: "SELECT DISTINCT c.server_id FROM message m JOIN conversation c ON c.id = m.conversation_id WHERE m.card_url LIKE ?",
                    arguments: ["%/" + key]
                )
            }
            // The server removed the name, but this phone could not keep that: a failure the person
            // can try again (the server's removal answers the same every time), never a success the
            // card would not show.
            guard let written else { return .failure(.server) }
            // A Clear came first: no mark (the card offers it again; a repeat is a harmless 204).
            guard let conversations = written else { return result }
            if isCurrent(workSession), !signOutQuarantined {
                for conversation in conversations { emit(.messagesChanged(conversationID: conversation)) }
            }
            return result
        }
    }

    // MARK: Your Name in Comments (design §1.4a)

    /// A page of the comments that show the account's name. Bound to the account that opened
    /// the list, as every comment write is: the read goes only while it is signed in, and an
    /// answer that comes back after a Sign Out or an account switch is not that account's, so
    /// it is not given.
    func namesInComments(cursor: String?, account: String?) async -> Result<CommentNamesPage, CommentsError> {
        await boot()
        return await withSession(orElse: .failure(.notSignedIn)) {
            guard isSignedIn(as: account) else { return .failure(.notSignedIn) }
            guard let workSession = commentWorkSession() else {
                // A banned account on a fresh install has no store: bind to the session token
                // captured before the request (Codex round 45, item 2).
                guard let s = scope, let session = s.stored, !session.invalid, let capturedToken = s.token else { return .failure(.notSignedIn) }
                let result = await fetchNames(cursor: cursor, token: capturedToken)
                guard s.live, !signOutQuarantined, s.token == capturedToken else { return .failure(.notSignedIn) }
                return result
            }
            let result = await fetchNames(cursor: cursor)
            guard isCurrent(workSession), !signOutQuarantined else { return .failure(.notSignedIn) }
            return result
        }
    }

    func fetchNames(cursor: String?, token used: String? = nil) async -> Result<CommentNamesPage, CommentsError> {
        if let commentsRemote { return await commentsRemote.names(cursor: cursor) }
        guard let token = used ?? self.token else { return .failure(.notSignedIn) }
        var path = "/v1/comments/mentions"
        if let cursor, let escaped = cursor.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-_"))) {
            path += "?cursor=" + escaped
        }
        let request: URLRequest
        do { request = try await api.request("GET", path, token: token) } catch {
            return .failure(.notSignedIn)
        }
        let data: Data, response: HTTPURLResponse
        do { (data, response) = try await config.transport.data(for: request) } catch { return .failure(.offline) }
        guard response.statusCode == 200 else {
            if response.statusCode >= 500 { return .failure(.offline) }
            handleSessionError(MessagesAPI.error(status: response.statusCode, data: data, response: response), token: token)
            return .failure(CommentsWire.error(status: response.statusCode, body: data))
        }
        guard let names = try? JSONDecoder().decode(CommentsWire.Names.self, from: data) else { return .failure(.server) }
        return .success(names.page)
    }

    // MARK: The tap's check (design §3 step 3)

    func commentMentionTarget(for tap: CommentMentionTap) async -> CommentMentionTarget? {
        await boot()
        return await withSession(orElse: nil) {
            guard let store = self.store, let own = self.own, tap.accountID.lowercased() == own.account.uuidString,
                  let conversation = ID16(uuidString: tap.conversationID.lowercased()), let client = ID16(uuidString: tap.messageID.lowercased())
            else { return nil }
            let waits = self.waitsSQL()
            return (try? await store.read { db -> CommentMentionTarget? in
                guard let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT m.state, m.kind, m.card_url, m.card_data, c.kind AS c_kind, c.state AS c_state, c.hides_media, \(waits) AS waits,
                          a.account_id AS author,
                          EXISTS (SELECT 1 FROM block b WHERE b.account_id = a.account_id) AS blocked
                        FROM message m JOIN conversation c ON c.id = m.conversation_id JOIN contact a ON a.id = m.author_id
                        WHERE c.server_id = ? AND m.client_id = ? AND a.id = c.peer_contact_id
                        """,
                    arguments: [conversation.uuidString, client.bytes]
                ) else { return nil }
                guard (row["state"] as Int64) != StoredMessageState.unsent.rawValue, (row["kind"] as Int64) == StoredMessageKind.card.rawValue,
                      (row["hides_media"] as Int64) == 0,
                      try db.int("SELECT 1 FROM hidden_mark WHERE conversation = ? AND message = ?", [conversation.uuidString, client.uuidString]) == nil,
                      CommentMentionRules.isMentionCard(
                          isDM: (row["c_kind"] as Int64) == 0, isAccepted: (row["c_state"] as Int64) == StoredConversationState.active.rawValue,
                          isRequest: (row["waits"] as Int64) == 1, senderBlocked: (row["blocked"] as Int64) == 1
                      ),
                      let extras = (row["card_data"] as Data?).flatMap({ try? JSONDecoder().decode(StoredCardData.self, from: $0) }),
                      let target = CommentMentionRules.target(url: row["card_url"], mention: extras.cardMention),
                      target.host == tap.host, target.comment == tap.comment
                else { return nil }
                return target
            }) ?? nil
        }
    }
}

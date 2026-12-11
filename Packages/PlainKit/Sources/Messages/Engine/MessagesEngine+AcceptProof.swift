import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// An accept is proved by the friend's phone (docs/messages-protocol.md §10A, docs/messages-api.md
// §8 "Accept proofs"). This account asked; the other member's accept counts when one of their
// devices signed it: an accept statement, or a message they wrote in the DM. The server's bare
// word counts only until the cut-over (`FixedChoices.messagesAcceptProofRequiredFromMs`).
extension MessagesEngine {
    enum AcceptVerdict: Sendable {
        /// A device of the other member signed the accept of this DM's request.
        case proven
        /// No statement came. The server's word: an accept only before the cut-over.
        case bare
        /// A statement came and does not hold: never an accept.
        case refused
    }

    static let acceptLatchFile = "accept-proof-required"

    /// A message the DM's other member wrote, held by this device: checked when it was stored
    /// (protocol §8), or brought by the account's own history log. Never a placeholder for a
    /// message that could not be opened (its sender is the server's word) or a line of Plain's own.
    /// `c` is the conversation's alias.
    static let peerWroteSQL = """
        EXISTS (SELECT 1 FROM message pw WHERE pw.conversation_id = c.id AND pw.author_id = c.peer_contact_id
                AND pw.seq IS NOT NULL AND pw.kind IN (0, 1, 2, 5, 6))
        """

    /// The DM's other member made it: its first stored commit, checked when it was stored, is
    /// theirs, and their signed word. `EXISTS`, so a DM with no commit or no peer reads as not theirs.
    static let peerMadeSQL = """
        EXISTS (SELECT 1 FROM membership_change mc WHERE mc.conversation_id = c.id AND mc.actor_id = c.peer_contact_id
                AND mc.version = (SELECT min(version) FROM membership_change WHERE conversation_id = c.id))
        """

    /// A DM `c` with no proof that its other member accepted: no statement kept (`accept_proven`),
    /// no message of theirs, and not made by them. Read where it is needed, never stored.
    static let unprovenSQL = "(c.kind = 0 AND c.accept_proven = 0 AND NOT \(peerWroteSQL) AND NOT \(peerMadeSQL))"

    /// Whether conversation `c` waits for its other member's accept, as a SQL condition for the
    /// moment it is made. `outgoing_request` is the server's word that a request is pending.
    /// Past the cut-over a DM without proof waits whatever that word is: nothing was rewritten
    /// when the date came, so nothing can be missed, raced or left in a queue (protocol §10A).
    func waitsSQL() -> String { acceptNeedsProof() ? "(c.outgoing_request = 1 OR \(Self.unprovenSQL))" : "(c.outgoing_request = 1)" }

    /// The cut-over outside the account's data: a file beside the store that Sign Out leaves, so
    /// a phone that passed the date stays past it for the next account and after a clock set back.
    private var phoneLatch: URL? { config.directory?.appending(path: Self.acceptLatchFile) }

    /// Whether a bare accept, the server's word, no longer counts
    /// (`FixedChoices.messagesAcceptProofRequiredFromMs`). One way: a phone that passed the date
    /// once stays past it, whatever its clock says later. Nothing else happens at the date.
    func acceptNeedsProof() -> Bool {
        if !acceptLatched {
            if !acceptLatchRead {
                acceptLatchRead = true
                if let phoneLatch, FileManager.default.fileExists(atPath: phoneLatch.path) { (acceptLatched, acceptLatchKept) = (true, true) }
            }
            if !acceptLatched {
                guard nowMs >= acceptProofFrom else { return false }
                acceptLatched = true
            }
        }
        // Written until it is there (a write that failed goes again at the next question).
        if !acceptLatchKept {
            // A left session's engine writes no root file (`fence`): the next engine latches.
            if let phoneLatch { acceptLatchKept = fence.whileOpen { (try? Data().write(to: phoneLatch)) != nil } ?? false } else { acceptLatchKept = true }
        }
        return true
    }

    /// The one gate (protocol §10A): asked just before an outbox item is posted, for every
    /// item, whatever state it was queued, held, sealed, failed or revived in. Not posted, and
    /// kept in the queue as held until the accept is proved (or, before the cut-over, until
    /// the server's word):
    /// - this account's name and photo (`profile`) for a DM that waits, unless it goes with a
    ///   message of this account's (a request shows who wrote);
    /// - past the cut-over, a photo or file message in a DM without proof: its bundle carries
    ///   the keys of what was uploaded, so nothing an upload did before matters.
    func mayPost(_ item: OutboxItem) async -> Bool {
        let condition: String
        switch try? Body.parse(item.content.body) {
        case .profile? where item.kind == .control && item.content.withMessage != true: condition = waitsSQL()
        case .media?, .file?:
            guard acceptNeedsProof() else { return true }
            condition = Self.unprovenSQL
        default: return true
        }
        guard let store else { return false }
        return (try? await store.read { db in
            try db.int("SELECT 1 FROM conversation c WHERE c.id = ? AND c.kind = 0 AND \(condition)", [item.conversationRow]) == nil
        }) ?? false
    }

    /// What a statement the server handed over is worth for the DM with `peer` (protocol §10A
    /// "Checking one"). The acceptor's device key comes from the lists this device accepted for
    /// them, never from a pin held for review (`bootstrapDeviceKey`). A device none of them
    /// names is looked up: the current list once, then the account's earlier lists (a restored
    /// phone knows only the newest, and the friend may have accepted on a phone since replaced).
    func judgeAccept(_ proof: Wire.AcceptProof?, conversation: ID16, peer: ID16) async -> AcceptVerdict {
        guard let proof else { return .bare }
        guard case .signed(let signed) = proof, let own, let create = await chain(of: conversation)?.receive.first?.commit,
              signed.answers(create, own: own.account, peer: peer, nowMs: nowMs)
        else { return .refused }
        let device = signed.statement.acceptorDevice
        await loadPins([peer])
        if historicalKey(peer, device) == nil, trust[peer]?.state != .changed { _ = try? await refreshDevices(peer) }
        await learnEarlierDevices([(peer, device)])
        guard let key = trust[peer]?.bootstrapDeviceKey(device), signed.isSigned(by: key) else { return .refused }
        return .proven
    }

    /// Whether this device holds proof that the DM's other member accepted, with no statement
    /// from the server: one kept before, a message they wrote, or their own create commit.
    func acceptProved(_ conversation: ID16) async -> Bool {
        guard let store else { return false }
        return (try? await store.read { db in
            try db.int("SELECT 1 FROM conversation c WHERE c.server_id = ? AND c.kind = 0 AND NOT \(Self.unprovenSQL)", [conversation.uuidString]) != nil
        }) ?? false
    }

    /// Proof that the DM's other member accepted, in the caller's transaction: kept, and a wait
    /// ends. True when a wait ended (the caller then runs `didAccept`, once). `waits`: `waitsSQL()`.
    nonisolated static func noteProvenAccept(conversationRow id: Int64, waits: String, nowMs: UInt64, in db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT \(waits) AS waits, p.account_id, p.state FROM conversation c
                JOIN contact p ON p.id = c.peer_contact_id WHERE c.id = ? AND c.kind = 0
                """,
            arguments: [id]
        ), (row["state"] as Int64) != StoredContactState.deleted.rawValue, let account = ID16(uuidString: row["account_id"] as String)
        // Deleted accounts accept nothing (the server lists their memberships as accepted).
        else { return false }
        try db.execute(sql: "UPDATE conversation SET accept_proven = 1 WHERE id = ? AND accept_proven = 0", arguments: [id])
        guard (row["waits"] as Int64) == 1 else { return false }
        try applyAccept(conversationRow: id, by: account, nowMs: nowMs, in: db)
        return true
    }

    // MARK: The one who accepts

    /// This device's statement that its person accepted the DM's request, signed now. Nil where
    /// none can be made: not a DM, or one this account created (nobody asked this account).
    func signedAccept(_ conversation: ID16) async -> SignedAccept? {
        guard let own, let deviceKey, let create = await chain(of: conversation)?.receive.first?.commit,
              create.commit.kind == .dm, create.commit.op == .create, create.commit.actorAccount != own.account,
              create.commit.role(of: own.account) != nil
        else { return nil }
        let statement = AcceptStatement(
            conversationID: conversation, requestHash: create.commitHash, requesterAccount: create.commit.actorAccount,
            acceptorAccount: own.account, acceptorDevice: own.device, issuedAt: nowMs
        )
        return try? SignedAccept(signing: statement, with: deviceKey)
    }

    /// DM `c`'s other member is not blocked by this account.
    static let notBlockedSQL = "NOT EXISTS (SELECT 1 FROM contact p JOIN block b ON b.account_id = p.account_id WHERE p.id = c.peer_contact_id)"

    /// What lets this device sign for DM `c` with no tap (owner 2026-12-08): a record, stored on
    /// this device, that its person tapped Accept here for a group request from the DM's other
    /// member (`accepted_contact_id`: who had added them, written at that tap), a group still
    /// shown here, and no record that they ever left or deleted that group or this DM here
    /// (`accept_refused`). One kind of evidence, read from the store in the transaction that
    /// uses it. Nothing the server reports and no commit it echoes or withholds is part of it.
    static let groupAcceptSQL = """
        (c.accept_refused = 0 AND EXISTS (SELECT 1 FROM conversation g WHERE g.kind = 1 AND g.state = 0
            AND g.accept_refused = 0 AND g.accepted_contact_id = c.peer_contact_id))
        """

    /// A statement this device owes for DM `c`: the person accepted it here (an Accept that
    /// finished on this device, or the group record above), it is a conversation, the mark of
    /// that accept still stands, and the other member is not blocked.
    static let owedSQL = "c.kind = 0 AND c.state = 0 AND c.accept_owed != 0 AND \(notBlockedSQL) AND (c.accepted_contact_id = c.peer_contact_id OR \(groupAcceptSQL))"

    /// What the person's delete, decline or leave of a conversation stores on this device, at
    /// that moment: nothing is owed for it, and it is never evidence again.
    static let refusedSQL = "accept_owed = 0, accepted_contact_id = 0, accept_refused = 1"

    /// `POST …/accept` at the person's Accept, with this device's statement where one can be
    /// made (a DM the other account created). The conversation carries a mark made here for this
    /// one Accept while the request is on its way (`accept_owed`): deleting the request, a newer
    /// request or a block removes it, and `finishAccept` finishes only while it stands. Any
    /// failure, a lost answer too, removes it: the person sees the Accept fail and taps again.
    /// Returns the mark, and whether the server holds the statement.
    func postAccept(_ conversation: ID16, token: String) async throws(APIError) -> (mark: Int64?, held: Bool) {
        guard let signed = await signedAccept(conversation) else {
            try await api.run("POST", "/v1/conversations/\(conversation.uuidString)/accept", token: token)
            return (nil, false)
        }
        // The mark is set only for a DM still shown here whose other member is not blocked, in
        // one write, just before the statement goes: a delete or a block that came first (while
        // a reply's upload was asking, say) leaves nothing to sign.
        let mark = Int64.random(in: 1...Int64.max)
        // Not stored: nothing is signed or sent, and the Accept fails for the person to try again.
        let marked = (await store?.attempt("messages.acceptOwed") { db -> Bool in
            try db.execute(
                sql: "UPDATE conversation AS c SET accept_owed = ? WHERE c.server_id = ? AND c.kind = 0 AND c.state IN (0, 1) AND \(Self.notBlockedSQL)",
                arguments: [mark, conversation.uuidString]
            )
            return db.changesCount == 1
        }) ?? false
        guard marked else { throw APIError.http(status: 403, code: "not_allowed", body: Data(), retryAfter: nil) }
        do {
            let answer: Wire.AcceptResponse? = try await api.callOptional(
                "POST", "/v1/conversations/\(conversation.uuidString)/accept", token: token, body: Wire.AcceptRequest(signed)
            )
            return (mark, answer?.proof == true)
        } catch {
            await clearOwedAccept(conversation, mark: mark)
            throw error
        }
    }

    /// A block of `account`: an Accept made here for a request of theirs is taken back.
    nonisolated static func dropOwedAccepts(of account: String, in db: Database) throws {
        try db.execute(
            sql: "UPDATE conversation SET accept_owed = 0 WHERE accept_owed != 0 AND kind = 0 AND peer_contact_id IN (SELECT id FROM contact WHERE account_id = ?)",
            arguments: [account]
        )
    }

    /// Only the debt of that one accept.
    private func clearOwedAccept(_ conversation: ID16, mark: Int64) async {
        // Lost, the statement is offered again at the next connect (`sendOwedAccepts`), which
        // the server answers as it answered this one.
        await store?.attempt("messages.clearOwedAccept") { db -> Void in
            try db.execute(sql: "UPDATE conversation SET accept_owed = 0 WHERE server_id = ? AND accept_owed = ?", arguments: [conversation.uuidString, mark])
        }
    }

    /// At each connect: the statements the server does not hold yet go again, each signed anew
    /// (`owedSQL`). Only the statement: nothing here changes what a conversation is on this
    /// device, so a request whose Accept never got its answer stays a request, for the person.
    func sendOwedAccepts() async {
        guard let store, !owedAcceptsRunning else { return }
        owedAcceptsRunning = true
        defer { owedAcceptsRunning = false }
        let epoch = sessionEpoch
        let owed = (try? await store.read { db in
            try Row.fetchAll(
                db, sql: "SELECT c.server_id, c.accept_owed FROM conversation c WHERE \(Self.owedSQL) LIMIT ?", arguments: [FixedChoices.messagesRequestRecheckLimit]
            ).map { (id: $0["server_id"] as String, mark: $0["accept_owed"] as Int64) }
        }) ?? []
        for row in owed {
            guard epoch == sessionEpoch else { return }
            if let id = ID16(uuidString: row.id) { await sendOwedAccept(id, mark: row.mark) }
        }
    }

    /// One owed statement. What it stands on (`owedSQL`, with this mark) is read again from the
    /// store after it is signed and just before it goes: taken back meanwhile (a delete, a
    /// leave, a block, a newer request), nothing goes. The mark is cleared when the server holds
    /// the statement or refuses it; no answer leaves it owed.
    private func sendOwedAccept(_ conversation: ID16, mark: Int64) async {
        guard let store else { return }
        guard let signed = await signedAccept(conversation) else {
            await clearOwedAccept(conversation, mark: mark)
            return
        }
        let stands = (try? await store.read { db in
            try db.int("SELECT 1 FROM conversation c WHERE c.server_id = ? AND c.accept_owed = ? AND \(Self.owedSQL)", [conversation.uuidString, mark]) != nil
        }) ?? false
        guard stands else { return }
        do {
            let answer: Wire.AcceptResponse? = try await authed { token throws(APIError) in
                try await self.api.callOptional("POST", "/v1/conversations/\(conversation.uuidString)/accept", token: token, body: Wire.AcceptRequest(signed))
            }
            if answer?.proof == true { await clearOwedAccept(conversation, mark: mark) }
        } catch {
            if !error.isUnknownOutcome { await clearOwedAccept(conversation, mark: mark) }
        }
    }

    /// A DM the other account made, shown here as a conversation with no tap (the server shows
    /// no request where it says this account accepted its maker before, api §8): this device
    /// signs the accept by itself only on the group record (`groupAcceptSQL`), marked owed in
    /// the one write that reads it. No record: nothing is signed, and the one who asked waits
    /// for this person's own word (a message, or an Accept where a request is shown).
    func autoAccept(_ conversation: ID16) async {
        guard let store else { return }
        let mark = Int64.random(in: 1...Int64.max)
        // Lost, nothing is signed; the DM is looked at again when it is next written to.
        let marked = (await store.attempt("messages.autoAccept") { db -> Bool in
            try db.execute(
                sql: """
                    UPDATE conversation AS c SET accept_owed = ? WHERE c.server_id = ? AND c.kind = 0 AND c.state = 0 AND c.accept_owed = 0
                      AND \(Self.notBlockedSQL) AND \(Self.groupAcceptSQL)
                    """,
                arguments: [mark, conversation.uuidString]
            )
            return db.changesCount == 1
        }) ?? false
        if marked { await sendOwedAccept(conversation, mark: mark) }
    }
}

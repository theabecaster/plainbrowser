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

    static let acceptLatchKey = "accept.proof-required"

    /// A message the DM's other member wrote, held by this device: checked when it was stored
    /// (protocol §8), or brought by the account's own history log. Never a placeholder for a
    /// message that could not be opened (its sender is the server's word) or a line of Plain's own.
    /// `c` is the conversation's alias.
    static let peerWroteSQL = """
        EXISTS (SELECT 1 FROM message pw WHERE pw.conversation_id = c.id AND pw.author_id = c.peer_contact_id
                AND pw.seq IS NOT NULL AND pw.kind IN (0, 1, 2, 5, 6))
        """

    /// Whether a bare accept no longer counts. One way: a phone that passed the date once stays
    /// past it, whatever its clock says later. The first time, every DM this account created
    /// whose accept was never proved waits again (`requireProofs`).
    func acceptProofRequired() async -> Bool {
        if acceptLatched { return true }
        guard let store else { return false }
        if !acceptLatchRead {
            let stored = try? await store.read { db in try db.engineValue(Self.acceptLatchKey) != nil }
            // Unread (the store failed): asked again next time, never taken as "not yet".
            guard let stored else { return nowMs >= acceptProofFrom }
            acceptLatchRead = true
            if stored { acceptLatched = true }
            if acceptLatched { return true }
        }
        guard nowMs >= acceptProofFrom else { return false }
        acceptLatched = true
        await requireProofs()
        return true
    }

    /// The cut-over, once: a DM this account created that no longer waits, with no proof that
    /// the other member accepted, waits again. An accept taken on the server's word before the
    /// date does not outlive it. The connect's recheck then asks the server for each statement.
    private func requireProofs() async {
        guard let store, let own else { return }
        let candidates = (try? await store.read { db in
            try String.fetchAll(db, sql: """
                SELECT c.server_id FROM conversation c
                WHERE c.kind = 0 AND c.state = 0 AND c.outgoing_request = 0 AND c.accept_proven = 0 AND NOT \(Self.peerWroteSQL)
                """)
        }) ?? []
        var asked: [String] = []
        for id in candidates {
            guard let conversation = ID16(uuidString: id), let create = await chain(of: conversation)?.receive.first?.commit,
                  create.commit.actorAccount == own.account
            else { continue }
            asked.append(id)
        }
        let waits = asked
        _ = try? await store.write { db in
            try db.setEngineValue(Self.acceptLatchKey, Data([1]))
            for id in waits {
                try db.execute(
                    sql: "UPDATE conversation SET outgoing_request = 1 WHERE server_id = ? AND outgoing_request = 0 AND accept_proven = 0", arguments: [id]
                )
            }
        }
        guard !waits.isEmpty else { return }
        await publishAll()
        for id in waits { emit(.messagesChanged(conversationID: id)) }
    }

    /// What a statement the server handed over is worth for the DM with `peer` (protocol §10A
    /// "Checking one"). The acceptor's device key comes from the lists this device accepted for
    /// them; a device none of them names is looked up once.
    func judgeAccept(_ proof: Wire.AcceptProof?, conversation: ID16, peer: ID16) async -> AcceptVerdict {
        guard let proof else { return .bare }
        guard case .signed(let signed) = proof, let own, let create = await chain(of: conversation)?.receive.first?.commit,
              signed.answers(create, own: own.account, peer: peer, nowMs: nowMs)
        else { return .refused }
        let device = signed.statement.acceptorDevice
        await loadPins([peer])
        if historicalKey(peer, device) == nil, trust[peer]?.state != .changed { _ = try? await refreshDevices(peer) }
        guard let key = historicalKey(peer, device), signed.isSigned(by: key) else { return .refused }
        return .proven
    }

    /// Whether this DM's accept is proved without any statement: the other member made the DM
    /// (their create commit is their signed word), or this device holds a message they wrote.
    func acceptEvident(_ conversation: ID16) async -> Bool {
        guard let store, let own else { return false }
        if let create = await chain(of: conversation)?.receive.first?.commit, create.commit.kind == .dm, create.commit.actorAccount != own.account {
            return true
        }
        return (try? await store.read { db in
            try db.int("SELECT 1 FROM conversation c WHERE c.server_id = ? AND c.kind = 0 AND (c.accept_proven = 1 OR \(Self.peerWroteSQL))", [conversation.uuidString]) != nil
        }) ?? false
    }

    /// Proof that the DM's other member accepted, in the caller's transaction: kept, and a wait
    /// ends. True when a wait ended (the caller then runs `didAccept`, once).
    nonisolated static func noteProvenAccept(conversationRow id: Int64, nowMs: UInt64, in db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT c.outgoing_request, c.accept_proven, p.account_id, p.state FROM conversation c
                JOIN contact p ON p.id = c.peer_contact_id WHERE c.id = ? AND c.kind = 0
                """,
            arguments: [id]
        ) else { return false }
        if (row["accept_proven"] as Int64) == 0 { try db.execute(sql: "UPDATE conversation SET accept_proven = 1 WHERE id = ?", arguments: [id]) }
        // Deleted accounts accept nothing (the server lists their memberships as accepted).
        guard (row["outgoing_request"] as Int64) == 1, (row["state"] as Int64) != StoredContactState.deleted.rawValue,
              let account = ID16(uuidString: row["account_id"] as String)
        else { return false }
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

    /// `POST …/accept` for a request the person accepted on this device, with its statement where
    /// one can be made. The conversation is marked owed first, in the store, and the mark goes
    /// when the server says it holds the statement, or refuses: a server from before proofs (204),
    /// a lost answer or a quit in between leaves it owed, and each connect sends it again
    /// (`sendOwedAccepts`) once the request is accepted on this device.
    func postAccept(_ conversation: ID16, token: String) async throws(APIError) {
        guard let signed = await signedAccept(conversation) else {
            try await api.run("POST", "/v1/conversations/\(conversation.uuidString)/accept", token: token)
            return
        }
        _ = try? await store?.write { db in
            try db.execute(sql: "UPDATE conversation SET accept_owed = 1 WHERE server_id = ? AND kind = 0", arguments: [conversation.uuidString])
        }
        do {
            let answer: Wire.AcceptResponse? = try await api.callOptional(
                "POST", "/v1/conversations/\(conversation.uuidString)/accept", token: token, body: Wire.AcceptRequest(signed)
            )
            guard answer?.proof == true else { return }
        } catch {
            // The server answered and took nothing: the person sees the failure and accepts
            // again, or does not. Only an unknown outcome (the request may have arrived) stays owed.
            if !error.isUnknownOutcome { await clearOwedAccept(conversation) }
            throw error
        }
        await clearOwedAccept(conversation)
    }

    private func clearOwedAccept(_ conversation: ID16) async {
        _ = try? await store?.write { db in
            try db.execute(sql: "UPDATE conversation SET accept_owed = 0 WHERE server_id = ?", arguments: [conversation.uuidString])
        }
    }

    /// At each connect: the statements the server does not hold yet go again, each signed anew.
    /// Only for accepts the person made on this device (`accept_owed`): a row that says another
    /// device accepted is the server's word, and this device signs nothing on it.
    func sendOwedAccepts() async {
        guard let store, !owedAcceptsRunning else { return }
        owedAcceptsRunning = true
        defer { owedAcceptsRunning = false }
        let owed = (try? await store.read { db in
            try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE accept_owed = 1 AND kind = 0 AND state = 0 LIMIT ?", arguments: [FixedChoices.messagesRequestRecheckLimit])
        }) ?? []
        for id in owed.compactMap(ID16.init(uuidString:)) {
            _ = try? await authed { token throws(APIError) in try await self.postAccept(id, token: token) }
        }
    }
}

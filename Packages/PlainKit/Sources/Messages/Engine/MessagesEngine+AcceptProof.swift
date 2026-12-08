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
    static let acceptLatchFile = "accept-proof-required"

    /// A message the DM's other member wrote, held by this device: checked when it was stored
    /// (protocol §8), or brought by the account's own history log. Never a placeholder for a
    /// message that could not be opened (its sender is the server's word) or a line of Plain's own.
    /// `c` is the conversation's alias.
    static let peerWroteSQL = """
        EXISTS (SELECT 1 FROM message pw WHERE pw.conversation_id = c.id AND pw.author_id = c.peer_contact_id
                AND pw.seq IS NOT NULL AND pw.kind IN (0, 1, 2, 5, 6))
        """

    /// The cut-over as the store holds it, for the transaction that would apply a bare accept:
    /// false once the sweep (`requireProofs`) committed. Either that transaction commits first
    /// and the sweep sees what it did, or it runs after and applies nothing.
    nonisolated static func bareAcceptCounts(in db: Database) throws -> Bool { try db.engineValue(acceptLatchKey) == nil }

    /// The cut-over outside the account's data: a file beside the store that Sign Out leaves, so
    /// a phone that passed the date stays past it for the next account and after a clock set back.
    private var phoneLatch: URL? { config.directory?.appending(path: Self.acceptLatchFile) }

    /// Whether a bare accept no longer counts. One way: a phone that passed the date once stays
    /// past it, whatever its clock says later. The first time, every DM this account created
    /// whose accept was never proved waits again (`requireProofs`): every caller waits for that
    /// one sweep, and until it is stored each call tries it again while the answer is already
    /// yes (`acceptSweepDone` says whether it is).
    func acceptProofRequired() async -> Bool {
        if acceptLatchStored { return true }
        guard let store else { return acceptLatched || nowMs >= acceptProofFrom }
        let epoch = sessionEpoch
        if !acceptLatchRead {
            let stored = try? await store.read { db in try db.engineValue(Self.acceptLatchKey) != nil }
            guard epoch == sessionEpoch else { return true }
            // Unread (the store failed): asked again next time, never taken as "not yet".
            guard let stored else { return acceptLatched || nowMs >= acceptProofFrom }
            acceptLatchRead = true
            if stored {
                acceptLatched = true
                acceptLatchStored = true
                keepPhoneLatch()
                return true
            }
            if let phoneLatch, FileManager.default.fileExists(atPath: phoneLatch.path) { acceptLatched = true }
        }
        if acceptLatchStored { return true }
        if !acceptLatched {
            guard nowMs >= acceptProofFrom else { return false }
            acceptLatched = true
        }
        let sweep = acceptSweep ?? Task { await self.requireProofs() }
        acceptSweep = sweep
        let done = await sweep.value
        if acceptSweep == sweep { acceptSweep = nil }
        if done, epoch == sessionEpoch { acceptLatchStored = true }
        return true
    }

    /// Whether nothing waits on the cut-over's sweep: before the date, or once it is stored.
    /// Between the two (the sweep failed, and is tried again) nothing is told to anyone on an
    /// accept that may be unproved.
    func acceptSweepDone() async -> Bool {
        guard await acceptProofRequired() else { return true }
        return acceptLatchStored
    }

    /// The phone's mark, written again whenever the store holds the cut-over and the file is not
    /// there (the write failed, or Plain quit between the two).
    private func keepPhoneLatch() {
        guard let phoneLatch, !FileManager.default.fileExists(atPath: phoneLatch.path) else { return }
        try? Data().write(to: phoneLatch)
    }

    /// The cut-over, once: a DM this account created that no longer waits, with no proof that
    /// the other member accepted, waits again. An accept taken on the server's word before the
    /// date does not outlive it. The connect's recheck then asks the server for each statement.
    /// One transaction decides and stores the mark; false when it did not commit (tried again).
    /// A DM whose creator cannot be read waits too: the recheck ends that when it can. Whatever
    /// its state here (a request, deleted): a state is the server's word, and may change.
    private func requireProofs() async -> Bool {
        guard let store, let own else { return false }
        // Those that wait already too: what was queued for them on an accept that no longer
        // counts leaves the queue with the rest.
        let unproved = """
            SELECT c.server_id FROM conversation c
            WHERE c.kind = 0 AND c.accept_proven = 0 AND NOT \(Self.peerWroteSQL)
            """
        guard let candidates = try? await store.read({ db in try String.fetchAll(db, sql: unproved) }) else { return false }
        // DMs the other member made: their create commit is their word, nobody waits there.
        var theirs = Set<String>()
        for id in candidates {
            if let conversation = ID16(uuidString: id), let create = await chain(of: conversation)?.receive.first?.commit,
               create.commit.kind == .dm, create.commit.actorAccount != own.account {
                theirs.insert(id)
            }
        }
        let exempt = theirs
        guard let waits = try? await store.write({ db -> [String] in
            var asked = [String]()
            for id in try String.fetchAll(db, sql: unproved) where !exempt.contains(id) {
                try db.execute(sql: "UPDATE conversation SET outgoing_request = 1 WHERE server_id = ? AND outgoing_request = 0", arguments: [id])
                if db.changesCount == 1 { asked.append(id) }
                // This account's name and photo, queued on the accept that no longer counts and
                // not yet gone: they go when the accept is proved.
                try Self.dropQueuedProfiles(conversation: id, in: db)
            }
            try db.setEngineValue(Self.acceptLatchKey, Data([1]))
            return asked
        }) else { return false }
        keepPhoneLatch()
        guard !waits.isEmpty else { return true }
        await publishAll()
        for id in waits { emit(.messagesChanged(conversationID: id)) }
        return true
    }

    /// Removes `profile` controls still waiting to be sent to a DM, and owes the profile again.
    nonisolated static func dropQueuedProfiles(conversation: String, in db: Database) throws {
        let queued = try Row.fetchAll(
            db, sql: """
                SELECT o.id, o.content FROM outbox o JOIN conversation c ON c.id = o.conversation_id
                WHERE c.server_id = ? AND c.kind = 0 AND o.kind = ? AND o.state IN (0, 1, 2)
                """,
            arguments: [conversation, StoredOutboxKind.control.rawValue]
        ).map { (id: $0["id"] as Int64, content: $0["content"] as Data) }
        var dropped = false
        for item in queued {
            guard let content = try? JSONDecoder().decode(OutboxContent.self, from: item.content),
                  case .profile? = try? Body.parse(content.body)
            else { continue }
            try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [item.id])
            dropped = true
        }
        if dropped { try db.execute(sql: "UPDATE conversation SET profile_sent = 0 WHERE server_id = ?", arguments: [conversation]) }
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
    /// (`sendOwedAccepts`). The mark is a number made here for this one Accept (`accept_owed`):
    /// deleting the request, a newer request or a block removes it, and nothing the server says
    /// brings it back.
    /// `retrying`: the mark of an owed Accept. It signs only while that mark still stands.
    /// Returns the mark, and whether the server holds the statement.
    @discardableResult
    func postAccept(_ conversation: ID16, token: String, retrying: Int64? = nil, auto: Bool = false) async throws(APIError) -> (mark: Int64?, held: Bool) {
        guard let signed = await signedAccept(conversation) else {
            if let retrying {
                await clearOwedAccept(conversation, mark: retrying)
                throw APIError.transport
            }
            try await api.run("POST", "/v1/conversations/\(conversation.uuidString)/accept", token: token)
            return (nil, false)
        }
        let fresh = Int64.random(in: 1...Int64.max)
        let mark = (try? await store?.write { db -> Int64? in
            if let retrying {
                return try db.int("SELECT 1 FROM conversation c WHERE c.server_id = ? AND c.accept_owed = ? AND \(Self.owedSQL)", [conversation.uuidString, retrying]) != nil ? retrying : nil
            }
            if auto {
                // With no tap: only while the DM still stands as `autoAccept` found it.
                try db.execute(sql: "UPDATE conversation AS c SET accept_owed = ? WHERE c.server_id = ? AND \(Self.autoSQL)", arguments: [fresh, conversation.uuidString])
                return db.changesCount == 1 ? fresh : nil
            }
            try db.execute(sql: "UPDATE conversation SET accept_owed = ? WHERE server_id = ? AND kind = 0", arguments: [fresh, conversation.uuidString])
            return fresh
        }) ?? nil
        // Taken back meanwhile (deleted, blocked, a newer request): nothing is signed.
        if retrying != nil || auto, mark == nil { throw APIError.transport }
        do {
            let answer: Wire.AcceptResponse? = try await api.callOptional(
                "POST", "/v1/conversations/\(conversation.uuidString)/accept", token: token, body: Wire.AcceptRequest(signed)
            )
            guard answer?.proof == true else { return (mark, false) }
        } catch {
            // The server answered and took nothing: the person sees the failure and accepts
            // again, or does not. Only an unknown outcome (the request may have arrived) stays owed.
            if !error.isUnknownOutcome, let mark { await clearOwedAccept(conversation, mark: mark) }
            throw error
        }
        // The caller finishes and clears this same mark in one write (`finishAccept(owed:)`).
        return (mark, true)
    }

    /// An owed Accept that still stands, for conversation `c`: not deleted, and its sender not
    /// blocked.
    static let owedSQL = """
        c.kind = 0 AND c.state IN (0, 1) AND c.accept_owed != 0
        AND NOT EXISTS (SELECT 1 FROM contact p JOIN block b ON b.account_id = p.account_id WHERE p.id = c.peer_contact_id)
        """

    /// A block of `account`: an Accept made here for a request of theirs is taken back.
    nonisolated static func dropOwedAccepts(of account: String, in db: Database) throws {
        try db.execute(
            sql: "UPDATE conversation SET accept_owed = 0 WHERE accept_owed != 0 AND kind = 0 AND peer_contact_id IN (SELECT id FROM contact WHERE account_id = ?)",
            arguments: [account]
        )
    }

    /// Only the debt of that one Accept.
    private func clearOwedAccept(_ conversation: ID16, mark: Int64) async {
        _ = try? await store?.write { db in
            try db.execute(sql: "UPDATE conversation SET accept_owed = 0 WHERE server_id = ? AND accept_owed = ?", arguments: [conversation.uuidString, mark])
        }
    }

    /// At each connect: the statements the server does not hold yet go again, each signed anew.
    /// Only for accepts the person made on this device (`accept_owed`): a row that says another
    /// device accepted is the server's word, and this device signs nothing on it. An Accept whose
    /// answer never came (the request still shows here) is finished the same way. Each is looked
    /// at again just before it is signed, and finished only while its own mark still stands: one
    /// the person has since deleted, one a newer request replaced, or one whose sender they
    /// blocked is neither sent nor finished.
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
            guard let id = ID16(uuidString: row.id) else { continue }
            let mark = row.mark
            guard let answer = try? await authed({ token throws(APIError) in try await self.postAccept(id, token: token, retrying: mark) }),
                  epoch == sessionEpoch
            else { continue }
            if let mark = answer.mark { await finishAccept(id, owed: (mark, answer.held)) }
        }
    }

    // MARK: Accepted before, in a group

    /// A DM `c` that may get this device's statement with no tap: shown as a conversation, never
    /// deleted or declined by this account, its other member not blocked, nothing owed for it
    /// already, and no message of this account's in it (that message is the proof).
    static let autoSQL = """
        c.kind = 0 AND c.state = 0 AND c.accept_refused = 0 AND c.accept_owed = 0
        AND NOT EXISTS (SELECT 1 FROM contact p JOIN block b ON b.account_id = p.account_id WHERE p.id = c.peer_contact_id)
        AND NOT EXISTS (SELECT 1 FROM message m WHERE m.conversation_id = c.id AND m.author_id != c.peer_contact_id
                        AND m.seq IS NOT NULL AND m.kind IN (0, 1, 2, 5, 6))
        """

    /// The accounts this device can prove its person accepted, from groups: every member of a
    /// group shown as a conversation here in which this account acted by itself, for it — an
    /// Accept tapped on this device, a message of its own, or its own commit that made the group
    /// or added someone. Who is in the group comes from its signed commits. A group this account
    /// ever left by its own commit (declining a group request is leaving) proves nothing, whoever
    /// added it again. Never from a state the server reported: that is no act.
    func acceptedInGroups() async -> Set<ID16> {
        guard let store, let own else { return [] }
        let account = own.account
        let groups = (try? await store.read { db -> [(id: String, acted: Bool)] in
            guard let me = try db.int("SELECT id FROM contact WHERE account_id = ?", [account.uuidString]) else { return [] }
            return try Row.fetchAll(
                db, sql: """
                    SELECT c.server_id, (c.accepted_here = 1 OR EXISTS (
                        SELECT 1 FROM message m WHERE m.conversation_id = c.id AND m.author_id = ? AND m.seq IS NOT NULL AND m.kind IN (0, 1, 2, 5, 6))) AS acted
                    FROM conversation c WHERE c.kind = 1 AND c.state = 0
                    """,
                arguments: [me]
            ).map { (id: $0["server_id"] as String, acted: ($0["acted"] as Int64) == 1) }
        }) ?? []
        var out = Set<ID16>()
        for group in groups {
            guard let id = ID16(uuidString: group.id), let chain = await chain(of: id) else { continue }
            // Its own commits, those the server has not echoed yet too (a leave just made).
            let mine = (chain.receive + chain.ahead).map(\.commit.commit).filter { $0.actorAccount == account }
            let members = chain.receiveState.members.map(\.account)
            guard members.contains(account), !mine.contains(where: { $0.op == .leave }),
                  group.acted || mine.contains(where: { $0.op == .create || $0.op == .add })
            else { continue }
            out.formUnion(members)
        }
        out.remove(account)
        return out
    }

    /// A DM the other account made with this one, which this account accepted before in a group
    /// they share (`acceptedInGroups`): this device signs the accept of the DM's request by
    /// itself, so the one who asked does not wait for a tap nobody is shown (owner 2026-12-08).
    /// Only on what this device holds; the server saying they share a group signs nothing.
    /// Never for a DM the person deleted or declined, or a blocked account (`autoSQL`).
    /// `accepted`: the set already worked out, for a pass over many DMs.
    func autoAccept(_ conversation: ID16, accepted: Set<ID16>? = nil) async {
        guard let store, let own, let create = await chain(of: conversation)?.receive.first?.commit,
              create.commit.kind == .dm, create.commit.op == .create, create.commit.actorAccount != own.account
        else { return }
        let peer = create.commit.actorAccount
        let open = (try? await store.read { db in
            try db.int("SELECT 1 FROM conversation c WHERE c.server_id = ? AND \(Self.autoSQL)", [conversation.uuidString]) != nil
        }) ?? false
        guard open else { return }
        let known: Set<ID16>
        if let accepted { known = accepted } else { known = await acceptedInGroups() }
        guard known.contains(peer) else { return }
        // Marked owed in the write that checks it once more; a failure goes again at a connect.
        guard let answer = try? await authed({ token throws(APIError) in try await self.postAccept(conversation, token: token, auto: true) }),
              let mark = answer.mark
        else { return }
        await finishAccept(conversation, owed: (mark, answer.held))
    }

    /// Once per device: DMs made before this build could sign by itself get their statement.
    func autoAcceptOnce() async {
        guard let store else { return }
        let key = "accept.auto-scan"
        guard (try? await store.read({ db in try db.engineValue(key) == nil })) == true else { return }
        let epoch = sessionEpoch
        let dms = (try? await store.read { db in
            try String.fetchAll(db, sql: "SELECT c.server_id FROM conversation c WHERE \(Self.autoSQL)")
        }) ?? []
        if !dms.isEmpty {
            let accepted = await acceptedInGroups()
            if !accepted.isEmpty {
                for id in dms.compactMap(ID16.init(uuidString:)) {
                    guard epoch == sessionEpoch else { return }
                    await autoAccept(id, accepted: accepted)
                }
            }
        }
        guard epoch == sessionEpoch else { return }
        _ = try? await store.write { db in try db.setEngineValue(key, Data([1])) }
    }
}

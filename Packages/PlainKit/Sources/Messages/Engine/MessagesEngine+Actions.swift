import BrowserCore
import Foundation
import MessagesCore
import PerfSignposts
import PlainSQLite
import Synchronization

extension MessagesEngine {
    private func conversationID(_ id: String) throws -> ID16 {
        guard let c = ID16(uuidString: id) else { throw MessagesError.notFound }
        return c
    }

    /// A message row found by the id the UI knows it by (its client id) within a conversation.
    struct MessageRef: Sendable {
        let rowID: Int64
        let conversationRow: Int64
        let author: ID16
        let authorContact: Int64
        let clientID: ID16
        let seq: UInt64?
        let sentAt: UInt64
        let kind: StoredMessageKind
        let state: StoredMessageState
        let editCount: Int
        let body: String?
    }

    nonisolated static func messageRef(_ messageID: String, conversation: ID16, in db: Database) throws -> MessageRef? {
        guard let client = ID16(uuidString: messageID), let conversationRow = try db.conversationRowID(conversation) else { return nil }
        guard let r = try Row.fetchOne(
            db,
            sql: """
                SELECT m.id, m.author_id, m.seq, m.sent_at, m.kind, m.state, m.edit_count, m.body, c.account_id
                FROM message m JOIN contact c ON c.id = m.author_id WHERE m.conversation_id = ? AND m.client_id = ?
                ORDER BY m.id LIMIT 1
                """,
            arguments: [conversationRow, client.bytes]
        ), let author = ID16(uuidString: r["account_id"]) else { return nil }
        return MessageRef(
            rowID: r["id"], conversationRow: conversationRow, author: author, authorContact: r["author_id"], clientID: client,
            seq: (r["seq"] as Int64?).map { UInt64($0) }, sentAt: UInt64(r["sent_at"] as Int64),
            kind: StoredMessageKind(rawValue: r["kind"]) ?? .unsupported, state: StoredMessageState(rawValue: r["state"]) ?? .received,
            editCount: Int(r["edit_count"] as Int64), body: r["body"]
        )
    }

    // MARK: People

    func lookUp(handle: String) async throws -> Friend {
        try await withSession {
            let wanted = handle.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
            guard !wanted.isEmpty, wanted.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_") }) else {
                throw MessagesError.notFound
            }
            do {
                let answer: Wire.HandleResponse = try await authed { token throws(APIError) in
                    try await self.api.call("GET", "/v1/handles/\(wanted)", token: token)
                }
                await noteHandle(answer.handle, of: answer.accountID)
                return await friend(answer.accountID, handle: answer.handle)
            } catch { throw surfaced(error) }
        }
    }

    func friend(_ account: ID16, handle: String? = nil) async -> Friend {
        guard let store, let own else { return Friend(id: account.uuidString, handle: handle ?? "") }
        let dm = Identifiers.dmConversationID(own.account, account)
        let row = try? await store.read { db -> (handle: String?, name: String?, blocked: Bool, hasDM: Bool) in
            let c = try Row.fetchOne(db, sql: "SELECT handle, display_name FROM contact WHERE account_id = ?", arguments: [account.uuidString])
            let blocked = try db.int("SELECT 1 FROM block WHERE account_id = ?", [account.uuidString]) != nil
            let hasDM = try db.int("SELECT 1 FROM conversation WHERE server_id = ? AND state IN (0, 1)", [dm.uuidString]) != nil
            return (c?["handle"], c?["display_name"], blocked, hasDM)
        }
        return Friend(
            id: account.uuidString, handle: handle ?? row?.handle ?? "", name: row?.name,
            conversationID: row?.hasDM == true ? dm.uuidString : nil, isBlocked: row?.blocked ?? false
        )
    }

    func openConversation(withAccount accountID: String) async throws -> String {
        try await withSession {
            guard let peer = ID16(uuidString: accountID), let own, peer != own.account else { throw MessagesError.notFound }
            return try await createDM(with: peer).uuidString
        }
    }

    func accept(requestID: String) async throws {
        try await withSession {
            let conversation = try conversationID(requestID)
            guard store != nil else { throw MessagesError.notSignedIn }
            do {
                // With this device's signed statement (protocol §10A): the one who asked takes the
                // accept from it, not from the server's word.
                let answer = try await authed { token throws(APIError) in try await self.postAccept(conversation, token: token) }
                await finishAccept(conversation, owed: answer.mark.map { ($0, answer.held) })
            } catch { throw surfaced(error) }
        }
    }

    /// The server took the person's Accept: the request is a conversation here, and its sender a
    /// friend. `owed`: a DM's, with the mark of this Accept; it finishes only while that mark still
    /// stands (the request was not deleted or replaced, nor its sender blocked, meanwhile), in one
    /// write with clearing it when the server holds the statement (`held`).
    func finishAccept(_ conversation: ID16, owed: (mark: Int64, held: Bool)? = nil) async {
        guard let store else { return }
        // Lost, the request stays one here until the server's `conversation_state` row moves it, or
        // the person taps Accept again.
        let done = (await store.attempt("messages.finishAccept") { db -> Bool in
            var wasRequest = true
            if let owed {
                guard let state = try Int64.fetchOne(
                    db, sql: "SELECT c.state FROM conversation c WHERE c.server_id = ? AND c.kind = 0 AND c.state IN (0, 1) AND c.accept_owed = ? AND \(Self.notBlockedSQL)",
                    arguments: [conversation.uuidString, owed.mark]
                ) else { return false }
                if owed.held { try db.execute(sql: "UPDATE conversation SET accept_owed = 0 WHERE server_id = ?", arguments: [conversation.uuidString]) }
                // A reply had made it a conversation: only the statement was owed.
                wasRequest = state == StoredConversationState.request.rawValue
            }
            // Whom this device's own Accept took: a DM's other member, or who had added this
            // account to the group. What a statement is owed and signed on.
            try db.execute(
                sql: """
                    UPDATE conversation SET state = 0, accepted_contact_id = coalesce(CASE kind WHEN 0 THEN peer_contact_id ELSE added_by_contact_id END, 0)
                    WHERE server_id = ? AND state IN (0, 1)
                    """,
                arguments: [conversation.uuidString]
            )
            try db.execute(
                sql: "UPDATE contact SET state = 1 WHERE state = 0 AND id IN (SELECT peer_contact_id FROM conversation WHERE server_id = ?)",
                arguments: [conversation.uuidString]
            )
            return wasRequest
        }) ?? false
        guard done else { return }
        await sendProfileIfNeeded(conversation)
        await recheckHeldInConversation(conversation)
        await publishAll()
        // A group's photo is fetched from Accept on, never before.
        Task { await self.fetchPendingGroupPhotos() }
        emit(.messagesChanged(conversationID: conversation.uuidString))
        notifyCountdownDrained()
    }

    private func recheckHeldInConversation(_ conversation: ID16) async {
        await recheckHeldInLine(.conversation(conversation))
    }

    func delete(requestID: String) async throws {
        try await withSession {
            try await performDeleteRequest(requestID: requestID)
        }
    }

    private func performDeleteRequest(requestID: String) async throws {
        let conversation = try conversationID(requestID)
        guard let s = scope, let startStore = s.store else { throw MessagesError.notSignedIn }
        let row = try await startStore.read { db in
            try Row.fetchOne(db, sql: "SELECT id, kind, request_generation FROM conversation WHERE server_id = ?", arguments: [conversation.uuidString])
                .map { (id: $0["id"] as Int64, kind: $0["kind"] as Int64, generation: $0["request_generation"] as Int64?) }
        }
        try s.checkLive()
        guard let row else { throw MessagesError.notFound }
        if row.kind == 1 {
            // Deleting a group request is leaving the group (wire §8).
            try await changeGroup(conversationID: requestID, change: .leave)
            return
        }
        guard let refuseStore = s.store, startStore.sameLease(refuseStore) else { throw MessagesError.notSignedIn }
        // Stored before anything is sent: an Accept whose answer is still on its way finishes
        // nothing after this. Not stored: nothing is sent, and the person can try again.
        do {
            try await refuseStore.write("messages.refuseOnDelete") { db -> Void in try db.execute(sql: "UPDATE conversation SET \(Self.refusedSQL) WHERE id = ?", arguments: [row.id]) }
        } catch { throw surfaced(error) }
        do {
            // The generation fences a delayed delete against a newer request (wire §8).
            var generation = row.generation.map { UInt64($0) }
            if generation == nil {
                let info: Wire.ConversationResponse = try await authed { token throws(APIError) in
                    try await self.api.call("GET", "/v1/conversations/\(conversation.uuidString)", token: token)
                }
                generation = info.generation
            }
            let current = generation ?? 0
            try await authed { token throws(APIError) in
                try await self.api.run(
                    "DELETE", "/v1/conversations/\(conversation.uuidString)/request", token: token,
                    body: Wire.RequestDelete(generation: current)
                )
            }
        } catch { throw surfaced(error) }
        guard s.live, let deleteStore = s.store, startStore.sameLease(deleteStore) else { return }
        // Lost, the server's `conversation_state` row (deleted) clears it here.
        let removed = await deleteStore.attempt("messages.deleteRequest") { db -> [ID16] in
            let ids = try Self.forgetTargets(row.id, server: conversation, through: nil, in: db).map(\.client)
            try Self.clearConversation(row.id, in: db)
            try db.execute(sql: "UPDATE conversation SET state = 3, \(Self.refusedSQL) WHERE id = ?", arguments: [row.id])
            return ids
        }
        if let removed, !removed.isEmpty {
            emit(.messagesCommitted(conversationIDs: [conversation.uuidString], removedMessages: Self.removedMessageUUIDs([conversation: removed])))
        }
        notifyCountdownDeleteConversation()
        await cancelOrphanedUploads()
        await sweepAttachmentFiles()
        await publishAll()
    }

    func setBlocked(_ blocked: Bool, accountID: String) async throws {
        try await withSession {
            guard let s = scope, let account = ID16(uuidString: accountID), let startStore = s.store else { throw MessagesError.notFound }
            s.blocksInFlight += 1
            // Before the server hears of it: a body to Plain Team answered from now on may have
            // been dropped by the block, so it settles as refused (`settle`).
            let blocksTeam = blocked && account == config.plainTeam
            if blocksTeam { s.teamBlocksInFlight += 1 }
            defer {
                if blocksTeam { s.teamBlocksInFlight -= 1 }
                s.blocksInFlight -= 1
                s.blockChanges += 1
            }
            do {
                try await authed { token throws(APIError) in
                    try await self.api.run(blocked ? "PUT" : "DELETE", "/v1/blocks/\(account.uuidString)", token: token)
                }
            } catch { throw surfaced(error) }
            try s.checkLive()
            let preparedCut: PreparedBlockCut?
            if blocked {
                preparedCut = await prepareBlockCut(for: accountID)
            } else {
                preparedCut = nil
            }
            try s.checkLive()
            guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
            let now = nowMs
            let sampledNow = sampledServerNowMs
            let team = config.plainTeam
            // Not stored: the person is told it did not work, so a block never looks made while
            // messages from that person still show.
            let appliedCutLc: Int64?
            do {
                appliedCutLc = try await writeStore.write("messages.setBlocked") { db -> Int64? in
                    if blocked {
                        // One spelling for every account id in the store (`ID16.uuidString`): the
                        // reads compare them as they are.
                        try db.execute(sql: "INSERT OR IGNORE INTO block (account_id, blocked_at) VALUES (?, ?)", arguments: [account.uuidString, Int64(now)])
                        try Self.dropOwedAccepts(of: account.uuidString, in: db)
                        if account == team, let team {
                            try Self.teamForgetBlocked(nowMs: now, in: db)
                            try Self.withdrawTeamBodies(team: team, serverSince: nil, nowMs: now, in: db)
                        }
                        if let preparedCut {
                            return try Self.applyBlockCutInTransaction(
                                accountTag: preparedCut.accountTag,
                                senderAccountID: accountID,
                                preallocatedCutLc: preparedCut.cutLc,
                                nowMs: now,
                                sampledNowMs: sampledNow,
                                in: db
                            )
                        }
                        return nil
                    } else {
                        try db.execute(sql: "DELETE FROM block WHERE account_id = ?", arguments: [account.uuidString])
                        return nil
                    }
                }
            } catch { throw surfaced(error) }
            if let preparedCut, let appliedCutLc {
                finishBlockCutJournalSync(accountTag: preparedCut.accountTag, cutLc: appliedCutLc)
            }
            if blocked {
                await typingEnded(byBlocked: account)
                if let preparedCut, let appliedCutLc {
                    await appendJournalBlockCutIfNeeded(
                        accountTag: preparedCut.accountTag,
                        senderAccountID: accountID,
                        cutLc: appliedCutLc,
                        nowMs: now
                    )
                }
                notifyCountdownBlock()
            } else {
                notifyCountdownSchedulePass()
                friendMayBeBack(account, .ask)
            }
            // A notice to Plain Team waits while it is blocked.
            if account == config.plainTeam { await flushTeamForget() }
            await publishAll()
        }
    }

    func blockedPeople() async throws -> [Friend] {
        try await withSession {
            guard let store else { throw MessagesError.notSignedIn }
            let accounts = try await store.read { db in try String.fetchAll(db, sql: "SELECT account_id FROM block ORDER BY blocked_at DESC") }
            var out = [Friend]()
            for account in accounts.compactMap(ID16.init(uuidString:)) {
                var f = await friend(account)
                // A block made on another device may name an account this one has never seen.
                if f.handle.isEmpty, let answer = try? await refreshDevices(account) { f.handle = answer.handle ?? "" }
                f.isBlocked = true
                out.append(f)
            }
            return out
        }
    }

    // MARK: Sending

    @discardableResult
    func send(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async -> Bool {
        await sendOutcome(message, id: id, sentAt: sentAt, conversationID: conversationID) == .stored
    }

    /// Rolls back an admission's transaction when cancellation already won (`claimCommit()`).
    struct AdmissionCancelled: Error {}

    private func parseSendClientID(_ id: String) -> ID16? { // test seam
        sendClientIDParsesForTest &+= 1 // test seam
        return ID16(uuidString: id)
    }

    private func parseSendConversationID(_ conversationID: String) -> ID16? { // test seam
        sendConversationIDParsesForTest &+= 1 // test seam
        return ID16(uuidString: conversationID)
    }

    @discardableResult
    func sendOutcome(_ message: OutgoingMessage, id: String, sentAt: Date, conversationID: String) async -> SendStoreOutcome {
        await withSession(orElse: .failed) {
            // A reply to a conversation still in the queue (a push showed its first message while
            // Plain was closed): the queue first, then once more. Whether it was here is read
            // before the first try: the stream may store it just after that try, and a look
            // afterwards would give up.
            guard let s = scope,
                  let client = parseSendClientID(id),
                  let conversation = parseSendConversationID(conversationID)
            else { return .failed }
            // Registered before the first suspension, boot included, so a Delete or Undo Send
            // meanwhile cancels the send before anything commits.
            let admission = s.pendingAdmissions.register(client: client, conversation: conversation)
            defer { admission.unregister() }
            // Until boot has opened the store, not only started.
            await boot()
            guard s.live else { return .failed }
            // Plain Team takes no messages, whatever path a send came by: only its typed bodies go
            // to it.
            if await isPlainTeamDM(conversation) { return .failed }
            if admission.isCancelled {
                emit(.messagesChanged(conversationID: conversationID))
                return .cancelled
            }
            typingEndedBySend(conversation)
            if let hook = sendReadHookForTest { await hook(.conversation) }
            guard s.live else { return .failed }
            if admission.isCancelled {
                emit(.messagesChanged(conversationID: conversationID))
                return .cancelled
            }
            let known = (try? await self.store?.read { db in try db.conversationRowID(conversation) != nil }) ?? false
            guard s.live else { return .failed }
            if admission.isCancelled {
                emit(.messagesChanged(conversationID: conversationID))
                return .cancelled
            }
            let first = await storeParsedOutcome(
                message, client: client, conversation: conversation, conversationID: conversationID, admission: admission
            )
            if first != .failed { return first }
            guard s.live else { return .failed }
            if admission.isCancelled {
                emit(.messagesChanged(conversationID: conversationID))
                return .cancelled
            }
            guard token != nil, !known, !admission.hasClaimedCommit else { return .failed }
            _ = await drainQueue()
            guard s.live else { return .failed }
            // The queue may have brought the conversation: a notification reply to Plain Team then
            // stays a draft (`replyFromNotification`).
            if await isPlainTeamDM(conversation) { return .failed }
            if admission.isCancelled {
                emit(.messagesChanged(conversationID: conversationID))
                return .cancelled
            }
            return await storeParsedOutcome(
                message, client: client, conversation: conversation, conversationID: conversationID, admission: admission
            )
        }
    }

    /// Stores a message and its outbox row in one transaction, under the id given. True once both
    /// are durable, or when this device already holds a message with that id.
    /// - Parameter sealed: a bundle the Share extension sealed and stored for this id before it
    ///   posted it (storage S6.21): the outbox row starts `sealed` with those bytes, so the first
    ///   post from here is the identical bundle and the server's dedup key answers with the first
    ///   `seq`.
    /// - Parameter uploaded: the card's picture as the Share extension uploaded it. The stored body
    ///   carries that ref from the start, so a seal made here after stale prekeys is the same card.
    /// - Parameter answered: the caller holds the server's answer for that bundle and settles the
    ///   row right after: the outbox waits `messagesHandoffSettleWait` before it may post it.
    /// - Parameter keepsDraft: the person did not write it in the composer: the chat's draft stays.
    /// - Parameter condition: runs first in the transaction, once the conversation is found; false
    ///   stores nothing (what it wrote commits).
    @discardableResult
    func store(
        _ message: OutgoingMessage, id: String, conversationID: String, sealed: Data? = nil, answered: Bool = false,
        uploaded: HandoffRecord.Picture? = nil, fromShare: Bool = false, keepsDraft: Bool = false,
        condition: (@Sendable (Database) throws -> Bool)? = nil
    ) async -> Bool {
        let outcome = await storeOutcome(
            message, id: id, conversationID: conversationID, sealed: sealed, answered: answered,
            uploaded: uploaded, fromShare: fromShare, keepsDraft: keepsDraft, condition: condition
        )
        return outcome == .stored
    }

    @discardableResult
    func storeOutcome(
        _ message: OutgoingMessage, id: String, conversationID: String, sealed: Data? = nil, answered: Bool = false,
        uploaded: HandoffRecord.Picture? = nil, fromShare: Bool = false, keepsDraft: Bool = false,
        condition: (@Sendable (Database) throws -> Bool)? = nil, admission existingAdmission: PendingAdmissions.Handle? = nil
    ) async -> SendStoreOutcome {
        guard let client = existingAdmission?.client ?? parseSendClientID(id),
              let conversation = existingAdmission?.conversation ?? parseSendConversationID(conversationID)
        else { return .failed }
        return await storeParsedOutcome(
            message, client: client, conversation: conversation, conversationID: conversationID,
            sealed: sealed, answered: answered, uploaded: uploaded, fromShare: fromShare,
            keepsDraft: keepsDraft, condition: condition, admission: existingAdmission
        )
    }

    @discardableResult
    func storeParsedOutcome(
        _ message: OutgoingMessage, client: ID16, conversation: ID16, conversationID: String,
        sealed: Data? = nil, answered: Bool = false, uploaded: HandoffRecord.Picture? = nil,
        fromShare: Bool = false, keepsDraft: Bool = false,
        condition: (@Sendable (Database) throws -> Bool)? = nil, admission: PendingAdmissions.Handle? = nil
    ) async -> SendStoreOutcome {
        await boot()
        guard let s = scope, let startStore = s.store, let own = s.own,
              let senderTs = Identifiers.clientIDTimestamp(client)
        else { return .failed }
        // Only new optimistic sends register a cancellable admission. Handoff imports pass none, so
        // a replay of an existing client id never intercepts Undo Send or Delete on the committed
        // row.
        if admission?.isCancelled == true {
            admission?.unregister()
            if s.live { emit(.messagesChanged(conversationID: conversationID)) }
            return .cancelled
        }
        if let hook = sendReadHookForTest { await hook(.store) }
        guard s.live, startStore.sameLease(s.store) else { return .failed }
        if admission?.isCancelled == true {
            admission?.unregister()
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        }
        let now = nowMs
        let limit = MessagesRules.maxTextScalars
        let message = Self.linkAsTextUnlessHTTPS(message)
        // The picked names and the typed `@handle`s of current members, never this account or
        // someone it blocked. Only a group has mentions: a DM goes with no range and no `ping`. A
        // message from the Share extension goes as it was sealed (`ShareSender.body`), with
        // neither, so a seal made here is the same bundle.
        let mentionable: Mentionable
        if fromShare {
            mentionable = Mentionable(allowed: [], handles: [])
        } else {
            let chain = await chain(of: conversation)
            let members = chain?.kind == .group ? Set(chain?.sendState.members.map(\.account) ?? []) : []
            mentionable = await mentionableHandles(members: members)
            guard s.live, startStore.sameLease(s.store) else { return .failed }
            if admission?.isCancelled == true {
                admission?.unregister()
                emit(.messagesChanged(conversationID: conversationID))
                return .cancelled
            }
        }
        // A countdown, never with attachments: typed words get the line old builds read, inside the
        // text limit (the names are fitted in what is left, so every range stays on its name); with
        // nothing typed the text says it ("On in 10 min").
        let wanted = message.attachments.isEmpty
            ? message.countdown.flatMap { (Int(MessagesRules.countdownMinSeconds)...Int(MessagesRules.countdownMaxSeconds)).contains($0.durationS) ? $0 : nil }
            : nil
        let line = wanted.map { CountdownBody.line(BodyEncoder.clean($0.words)) }
        let mentioned = Self.mentions(in: message, mentionable: mentionable, own: own.account, limit: limit - (line?.suffix.unicodeScalars.count ?? 0))
        if !message.attachments.isEmpty {
            return await storeMedia(
                message, client: client, conversation: conversation, conversationID: conversationID,
                text: mentioned.text, ranges: mentioned.ranges, admission: admission
            )
        }
        var draft = mentioned.text
        var mentionRanges = mentioned.ranges
        var countdown: CountdownBody.Countdown?
        if let c = wanted, let line {
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                draft = BodyEncoder.clean(c.emptyText)
                mentionRanges = []
                countdown = .init(durationS: UInt64(c.durationS), line: nil)
            } else {
                draft += line.suffix
                countdown = .init(durationS: UInt64(c.durationS), line: line.units)
            }
        }
        let countdownMember = countdown
        let text = draft
        guard !text.isEmpty || message.card != nil else { return .failed }

        var card: BodyEncoder.Card?
        var extras: Data?
        if let c = message.card {
            let mention = c.commentMention.map { CardMention(page: $0.page?.absoluteString) }
            card = BodyEncoder.Card(
                url: c.url.absoluteString, title: c.title, caption: c.caption, author: c.authorName, handle: c.handle,
                video: c.isVideo ? true : nil, durationMs: c.durationSeconds.map { UInt64($0) * 1000 }, mention: mention
            )
            extras = try? JSONEncoder().encode(StoredCardData(
                handle: c.handle, video: c.isVideo ? true : nil, durationMs: c.durationSeconds.map { UInt64($0) * 1000 },
                imageAspect: c.imageAspect, thumb: c.imageThumb, mention: mention != nil ? true : nil, page: mention?.page
            ))
        }
        var onServer: (up: Uploaded, file: String?, w: Int, h: Int)?
        if let uploaded, card != nil, let jpeg = message.cardImage, let up = uploaded.uploaded, let ref = uploaded.ref {
            card?.imageRef = ref
            onServer = (up, saveCardImage(jpeg, id: up.id), uploaded.width, uploaded.height)
        }
        let keptPicture = onServer
        let firstCard = card
        let cardExtras = extras
        let hasPicture = card != nil && message.cardImage != nil && keptPicture == nil
        // The server learns the countdown's key and length from the bundle, never words.
        let countdownStart = countdownMember.map {
            Wire.BundleRequest.CountdownStart(key: CountdownBody.key(conversation: conversation, sender: own.account, clientID: client), durationS: $0.durationS)
        }
        // A picture still to upload adds its ref and thumbnail later: room is kept for it, so the
        // set of ranges fitted now is the set that goes.
        let fitted = BodyEncoder.fitting(mentionRanges, text: text, reserve: hasPicture ? BodyEncoder.cardPictureReserve : 0) { ranges in
            firstCard.map { BodyEncoder.card($0, text: text, ranges: ranges, countdown: countdownMember) }
                ?? BodyEncoder.text(text, mentions: BodyEncoder.handleIDs(ranges, in: text), ranges: ranges, countdown: countdownMember)
        }.ranges
        let pings = BodyEncoder.ids(fitted)
        let listed = BodyEncoder.handleIDs(fitted, in: text)
        let storedMentions = StoredMentions.bind(fitted, to: text.isEmpty ? nil : text)
        @Sendable func content(_ card: BodyEncoder.Card?, reply: (ID16, ID16)?) -> OutboxContent {
            var c = OutboxContent(
                body: card.map { BodyEncoder.card($0, text: text, ranges: fitted, countdown: countdownMember) }
                    ?? BodyEncoder.text(text, mentions: listed, ranges: fitted, countdown: countdownMember),
                envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone, replyClientID: reply?.0.uuidString,
                replyAuthor: reply?.1.uuidString, pingAccounts: pings.map(\.uuidString)
            )
            c.countdownStart = countdownStart
            return c
        }

        let sealedBundle = sealed.flatMap { try? Wire.decode(Wire.BundleRequest.self, from: $0) }
        enum Stored: Sendable { case unknownConversation, declined, exists, cancelled, new(conversationRow: Int64, messageID: Int64, reply: (ID16, ID16)?) }
        let sampledServerNow = sampledServerNowMs
        let plainTeam = config.plainTeam
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return .failed }
        if admission?.isCancelled == true {
            admission?.unregister()
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        }
        // The bubble and its outbox row commit together, so a quit can neither lose the send nor
        // leave a bubble that never goes. Not stored: false, and the caller keeps the words.
        let draftsBefore = s.draftWrites
        if !keepsDraft { holdDraftRetry(conversationID, by: 1) }
        defer { if !keepsDraft { holdDraftRetry(conversationID, by: -1) } }
        let stored: Stored
        do {
            stored = try await writeStore.write { db -> Stored in
                if admission?.isCancelled == true { return .cancelled }
                guard let conversationRow = try db.conversationRowID(conversation) else { return .unknownConversation }
                // Checked again in the transaction: the stream may have made the chat Plain Team's
                // meanwhile.
                if try Self.isTeamChat(conversationRow, team: plainTeam, in: db) { return .declined }
                if let condition, try !condition(db) { return .declined }
                let me = try db.contactID(own.account, nowMs: now)
                // The id was used before (a handoff record imported twice, a message already
                // consumed).
                if let existing = try db.int("SELECT id FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationRow, me, client.bytes]) {
                    // This device's own copy came from the queue first, and a copy of one's own
                    // message fetches no picture: the bubble keeps the one the record brought.
                    if let kept = keptPicture,
                       try db.int("SELECT 1 FROM message WHERE id = ? AND state != 4 AND card_url IS NOT NULL", [existing]) != nil,
                       try db.int("SELECT 1 FROM attachment WHERE message_id = ? AND kind = 2", [existing]) == nil {
                        try Self.insertCardImage(kept.up, w: kept.w, h: kept.h, fileName: kept.file, messageID: existing, nowMs: now, in: db)
                    }
                    // The copy does not name the devices, the bundle does. A share is no reply.
                    if let sealedBundle,
                       try db.int("SELECT 1 FROM message WHERE id = ? AND state != 4", [existing]) != nil,
                       try db.int("SELECT 1 FROM sent_record WHERE client_id = ?", [client.bytes]) == nil {
                        try Self.keepSent(sealedBundle, of: content(firstCard, reply: nil), kind: .message, message: existing, conversationRow: conversationRow, in: db)
                    }
                    return .exists
                }
                if try db.int("SELECT 1 FROM replay WHERE sender_account = ? AND client_id = ?", [own.account.uuidString, client.bytes]) != nil
                    || Self.isDeletedForMe(conversation, own.account, client, in: db)
                { return .exists }
                var reply: (client: ID16, author: ID16, row: Int64, authorContact: Int64)?
                if let target = message.replyTo, let ref = try Self.messageRef(target, conversation: conversation, in: db) {
                    reply = (ref.clientID, ref.author, ref.rowID, ref.authorContact)
                }
                // Last step before writing: claim the commit or roll back.
                if let admission {
                    guard admission.claimCommit() else { throw AdmissionCancelled() }
                }
                try Self.replyAccepts(conversationRow: conversationRow, in: db)
                try db.execute(
                    sql: """
                        INSERT INTO message (conversation_id, author_id, client_id, sort_key, membership_version, sent_at, kind, state, body,
                          card_url, card_title, card_caption, card_author, card_data, reply_to_id, reply_to_author_id, reply_to_client_id, author_device,
                          mentions)
                        VALUES (?, ?, ?, 0, 0, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        conversationRow, me, client.bytes, Int64(senderTs), (firstCard == nil ? StoredMessageKind.text : .card).rawValue,
                        text.isEmpty ? nil : text, firstCard?.url, firstCard?.title, firstCard?.caption, firstCard?.author,
                        cardExtras, reply?.row, reply?.authorContact, reply?.client.bytes, own.device.uuidString, storedMentions,
                    ]
                )
                let messageID = db.lastInsertedRowID
                // Until the server gives it a `seq`, it sorts after every ordered message (S5).
                try db.execute(sql: "UPDATE message SET sort_key = ? WHERE id = ?", arguments: [(Int64(1) << 62) + messageID, messageID])
                try db.execute(sql: "UPDATE conversation SET last_activity_at = max(last_activity_at, ?) WHERE id = ?", arguments: [Int64(now), conversationRow])
                if !keepsDraft { try db.execute(sql: "DELETE FROM draft WHERE conversation_id = ?", arguments: [conversationRow]) }
                let replyTarget = reply.map { ($0.client, $0.author) }
                let outgoing = content(firstCard, reply: replyTarget)
                try Self.recordCountdown(
                    outgoing.body, messageID: messageID, conversationRow: conversationRow, sender: own.account, client: client,
                    createdAtServerMs: sampledServerNow, in: db
                )
                try Self.enqueue(outgoing, kind: .message, clientID: client, conversationRow: conversationRow, messageID: messageID, nowMs: now, in: db)
                if let sealed {
                    try db.execute(
                        sql: "UPDATE outbox SET bundle = ?, state = 2, next_attempt_at = ? WHERE client_id = ? AND state = 1",
                        arguments: [sealed, Int64(now + (answered ? UInt64(FixedChoices.messagesHandoffSettleWait * 1000) : 0)), client.bytes]
                    )
                    if let sealedBundle {
                        try Self.keepSent(sealedBundle, of: outgoing, kind: .message, message: messageID, conversationRow: conversationRow, in: db)
                    }
                }
                if let kept = keptPicture {
                    try Self.insertCardImage(kept.up, w: kept.w, h: kept.h, fileName: kept.file, messageID: messageID, nowMs: now, in: db)
                }
                if hasPicture {
                    // The picture goes up first; if the app dies meanwhile, the card goes without
                    // it once this wait ends.
                    try db.execute(
                        sql: "UPDATE outbox SET next_attempt_at = ? WHERE client_id = ?",
                        arguments: [Int64(now + UInt64(FixedChoices.messagesCardUploadWait * 1000)), client.bytes]
                    )
                }
                return .new(conversationRow: conversationRow, messageID: messageID, reply: replyTarget)
            }
        } catch is AdmissionCancelled {
            stored = .cancelled
        } catch {
            if !(error is StoreRetired) { Self.logFailure("messages.storeMessage", error) }
            noteStoreFailure(.outbox, error, in: writeStore)
            return .failed
        }
        switch stored {
        case .unknownConversation, .declined:
            return .failed
        case .cancelled:
            admission?.unregister()
            guard s.live else { return .failed }
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        case .exists:
            admission?.unregister()
            if keptPicture != nil, s.live { emit(.messagesChanged(conversationID: conversationID)) }
            return .stored
        case .new(_, let messageID, let reply):
            if !keepsDraft { dropUnsavedDraft(conversationID: conversationID, through: draftsBefore) }
            let cancelRequested = admission?.finishCommit() ?? false
            admission?.unregister()
            if cancelRequested {
                // An Undo Send or Delete after `claimCommit()` queued its write behind this commit:
                // it settles before anything is published.
                await writeStore.barrier()
            }
            guard s.live else { return .failed }
            await publishAll()
            guard s.live else { return .failed }
            emit(.messagesChanged(conversationID: conversationID))
            if !cancelRequested, countdownMember != nil {
                countdownWorkLive = true
                notifyCountdownDrained(keys: [CountdownBody.key(conversation: conversation, sender: own.account, clientID: client)])
            }
            var shouldUploadPicture = hasPicture
            if shouldUploadPicture, cancelRequested {
                shouldUploadPicture = (try? await writeStore.read { db in
                    try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [messageID, client.bytes]) != nil
                }) ?? false
            }
            if shouldUploadPicture, var withPicture = card, let jpeg = message.cardImage {
                // Then the stored body gains the picture's ref and goes.
                let ref = await uploadCardImage(jpeg, conversation: conversation, messageID: messageID, client: client)
                guard s.live, let refStore = s.store, startStore.sameLease(refStore) else { return .failed }
                withPicture.imageRef = ref
                let final = content(withPicture, reply: reply)
                let after = nowMs
                // Lost, the stored body goes after its wait as the card without the picture.
                let leftBare = await refStore.attempt("messages.cardPictureRef") { db -> Bool in
                    try db.execute(
                        sql: "UPDATE outbox SET content = ?, next_attempt_at = ? WHERE client_id = ? AND state = 1",
                        arguments: [try JSONEncoder().encode(final), Int64(after), client.bytes]
                    )
                    // The card already left without its ref (`messagesCardUploadWait` ended while
                    // the upload ran). The picture never reaches the others, so this device's
                    // bubble drops it too.
                    let late = ref != nil && db.changesCount == 0
                    // The picture did not go up, or too late: the card goes as its title, host and
                    // text, never failed, and this device's own bubble shows the same.
                    if ref == nil || late, var kept = cardExtras.flatMap({ try? JSONDecoder().decode(StoredCardData.self, from: $0) }) {
                        kept.imageAspect = nil
                        kept.thumb = nil
                        // An unsent message keeps nothing of its card.
                        try db.execute(
                            sql: "UPDATE message SET card_data = ? WHERE id = ? AND client_id = ? AND state != ? AND card_url IS NOT NULL",
                            arguments: [try JSONEncoder().encode(kept), messageID, client.bytes, StoredMessageState.unsent.rawValue]
                        )
                    }
                    if late {
                        // This message's own picture only: after an Undo Send, a later message may
                        // have taken the row number.
                        try db.execute(
                            sql: "DELETE FROM attachment WHERE message_id = ? AND kind = 2 AND direction = 1 AND EXISTS (SELECT 1 FROM message WHERE id = ? AND client_id = ?)",
                            arguments: [messageID, messageID, client.bytes]
                        )
                    }
                    return late
                }
                // Its file goes with its row.
                if leftBare == true { await sweepAttachmentFiles() }
                emit(.messagesChanged(conversationID: conversationID))
            }
            if !cancelRequested {
                await sendProfileIfNeeded(conversation, withMessage: true)
            }
            await publishUnsent()
            wakeOutbox()
            return .stored
        }
    }

    /// Replying in a DM request accepts it (wire §8), as the server does with the reply's bundle,
    /// in the caller's transaction. Every message this account writes goes through here, so no body
    /// kind leaves the request behind. A reply with photos or files also tells the server first, at
    /// its reserve (`reserveAttachment`).
    nonisolated static func replyAccepts(conversationRow: Int64, in db: Database) throws {
        guard try db.int("SELECT state FROM conversation WHERE id = ? AND kind = 0", [conversationRow]) == StoredConversationState.request.rawValue
        else { return }
        try db.execute(sql: "UPDATE conversation SET state = 0 WHERE id = ?", arguments: [conversationRow])
        try db.execute(
            sql: "UPDATE contact SET state = 1 WHERE state = 0 AND id IN (SELECT peer_contact_id FROM conversation WHERE id = ?)",
            arguments: [conversationRow]
        )
    }

    /// A card carries only an https address (protocol §9 `card`): any other link goes as text,
    /// instead of being refused by every device.
    nonisolated static func linkAsTextUnlessHTTPS(_ message: OutgoingMessage) -> OutgoingMessage {
        guard let card = message.card, card.url.scheme?.lowercased() != "https" else { return message }
        var message = message
        let link = card.url.absoluteString
        let note = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The trim takes the leading space off every range.
        let space = CharacterSet.whitespacesAndNewlines
        let lead = String(String.UnicodeScalarView(message.text.unicodeScalars.prefix { space.contains($0) })).utf16.count
        message.mentions = note.isEmpty || note == link ? [] : message.mentions.compactMap { m in
            m.range.location >= lead ? OutgoingMention(accountID: m.accountID, range: NSRange(location: m.range.location - lead, length: m.range.length)) : nil
        }
        message.text = note.isEmpty || note == link ? link : note.contains(link) ? note : note + "\n" + link
        message.card = nil
        message.cardImage = nil
        return message
    }

    /// Current members of the send state, never this account or one it blocked; with their handles
    /// where known (a member with none can still be picked).
    func mentionableHandles(members: Set<ID16>) async -> Mentionable {
        guard let store, let own, !members.isEmpty else { return Mentionable(allowed: [], handles: []) }
        // Not read: nobody. A block the phone could not check never lets a mention through.
        guard let blocked = try? await store.read({ db in try String.fetchSet(db, sql: "SELECT account_id FROM block") }) else {
            return Mentionable(allowed: [], handles: [])
        }
        let allowed = members.filter { $0 != own.account && !blocked.contains($0.uuidString) }
        let handles = (try? await store.read { db in
            try Row.fetchAll(db, sql: "SELECT account_id, handle FROM contact WHERE handle IS NOT NULL").compactMap { r -> (ID16, String)? in
                guard let a = ID16(uuidString: r["account_id"]), allowed.contains(a) else { return nil }
                return (a, r["handle"])
            }
        }) ?? []
        return Mentionable(allowed: allowed, handles: handles)
    }

    struct Mentionable: Sendable {
        var allowed: Set<ID16>
        var handles: [(account: ID16, handle: String)]
    }

    /// A message's text and ranges as they go: picked names first, then typed `@handle`s by place,
    /// at most 32, validated as a reader will.
    nonisolated static func mentions(in message: OutgoingMessage, mentionable: Mentionable, own: ID16, limit: Int) -> MentionedText {
        let picked = message.mentions.filter { m in ID16(uuidString: m.accountID.lowercased()).map(mentionable.allowed.contains) ?? false }
        var mentioned = MentionedText.make(raw: message.text, mentions: picked, limit: limit)
        let typed = MessageMentions.handleRanges(in: mentioned.text, handles: mentionable.handles, besides: mentioned.ranges)
        let kept = MessageMentions.valid(mentioned.ranges + typed, in: mentioned.text)
        let picks = kept.filter(mentioned.ranges.contains)
        let room = max(0, MessageMentions.maxRanges - picks.count)
        mentioned.ranges = (Array(picks.prefix(MessageMentions.maxRanges)) + kept.filter { !picks.contains($0) }.prefix(room)).sorted { $0.start < $1.start }
        return mentioned
    }

    func retry(messageID: String, conversationID: String) async {
        await withSession(orElse: ()) {
            guard let store, let conversation = ID16(uuidString: conversationID) else { return }
            let now = nowMs
            // Lost, the message still shows "Not Delivered" with Retry.
            await store.attempt("messages.retry") { db -> Void in
                guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db), ref.state == .failed else { return }
                try db.execute(sql: "UPDATE message SET state = 0 WHERE id = ?", arguments: [ref.rowID])
                // Items that did not all go up go up again first.
                if try Self.requeueUploads(message: ref.rowID, byPerson: true, nowMs: now, in: db) { return }
                // The same client id: a bundle the server did take answers `duplicate` (wire §5).
                try db.execute(
                    sql: "UPDATE outbox SET state = CASE WHEN bundle IS NULL THEN 1 ELSE 2 END, attempts = 0, next_attempt_at = ?, created_at = ?, last_error = NULL WHERE message_id = ? AND state = 3",
                    arguments: [Int64(now), Int64(now), ref.rowID]
                )
            }
            await publishAll()
            emit(.messagesChanged(conversationID: conversationID))
            kickTransfers()
            wakeOutbox()
        }
    }

    func edit(messageID: String, conversationID: String, text: String, mentions: [OutgoingMention] = []) async throws {
        try await withSession {
            try await performEdit(messageID: messageID, conversationID: conversationID, text: text, mentions: mentions)
        }
    }

    private func performEdit(messageID: String, conversationID: String, text: String, mentions: [OutgoingMention]) async throws {
        guard let s = scope, let startStore = s.store, let own = s.own, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        s.actsBeingStored += 1
        defer { s.actsBeingStored -= 1 }
        let now = nowMs
        // The new text's mentions, cleaned and trimmed as a new message's.
        let chain = await chain(of: conversation)
        let members = chain?.kind == .group ? Set(chain?.sendState.members.map(\.account) ?? []) : []
        let mentioned = Self.mentions(
            in: OutgoingMessage(text: text, mentions: mentions), mentionable: await mentionableHandles(members: members), own: own.account,
            limit: Int.max
        )
        try s.checkLive()
        guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
        let mentionVersion = chain?.sendState.version ?? 0
        let cleaned = mentioned.text
        guard !cleaned.isEmpty else { throw MessagesError.notAllowed }
        guard cleaned.unicodeScalars.count <= MessagesRules.maxTextScalars else { throw MessagesError.tooLong }
        let client = Identifiers.makeClientID(nowMs: now)
        let outcome = try await writeStore.write { db -> (error: MessagesError?, removed: ID16?, countdownKey: String?) in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db) else { return (.notFound, nil, nil) }
            // Text, or a photo's or file's caption (a caption is never added where there is none).
            guard ref.author == own.account, Self.editableKinds.contains(ref.kind.rawValue), ref.kind == .text || !(ref.body ?? "").isEmpty,
                  ref.state != .unsent, ref.state != .failed
            else { return (.notAllowed, nil, nil) }
            // One that waits for a friend never left: the edit becomes its words, at any time.
            let held = try Row.fetchOne(
                db, sql: "SELECT o.id, o.state, o.content FROM outbox o WHERE o.message_id = ? AND o.kind = 0 AND o.bundle IS NULL AND \(Self.heldByFriend("o"))",
                arguments: [ref.rowID]
            )
            guard held != nil || now - min(now, ref.sentAt) <= MessagesRules.editWindowMs, ref.editCount < MessagesRules.maxEdits
            else { return (.tooLate, nil, nil) }
            // A countdown's words keep the line old builds read: the edit field shows them without
            // it, and the edit puts the same line back.
            let edited = try Self.keepingCountdownLine(cleaned, of: ref.rowID, body: ref.body, in: db)
            // The limit counts the line too: the sent text is what the protocol measures.
            guard edited.unicodeScalars.count <= MessagesRules.maxTextScalars else { return (.tooLong, nil, nil) }
            let removedLink = Self.editRemovedLink(from: ref.body, to: edited)
            // Fitted to the body as sent. The line is appended, so the ranges typed in `cleaned`
            // stand in `edited`.
            let ranges = BodyEncoder.fitting(mentioned.ranges, text: edited) {
                BodyEncoder.editText(target: ID16(hi: 0, lo: 0), text: edited, ranges: $0)
            }.ranges
            let editedCountdownKey: String? = (try db.int("SELECT 1 FROM countdown WHERE message_id = ? AND void = 0", [ref.rowID]) != nil)
                ? CountdownBody.key(conversation: conversation, sender: own.account, clientID: ref.clientID) : nil
            if let held {
                // A photo's or file's body is made from the caption once it is up.
                if (held["state"] as Int64) == StoredOutboxState.ready.rawValue {
                    var content = try JSONDecoder().decode(OutboxContent.self, from: held["content"] as Data)
                    content.body = BodyEncoder.foldingEdit(in: content.body, text: edited)
                    try db.execute(sql: "UPDATE outbox SET content = ? WHERE id = ?", arguments: [try JSONEncoder().encode(content), held["id"] as Int64])
                }
                try db.execute(sql: "UPDATE message SET body = ?, mentions = NULL WHERE id = ?", arguments: [edited, ref.rowID])
                // One made before the wait says the old words.
                try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind = ?", arguments: [ref.rowID, StoredOutboxKind.edit.rawValue])
                return (nil, removedLink ? ref.clientID : nil, editedCountdownKey)
            }
            try db.execute(
                sql: "INSERT OR REPLACE INTO message_edit (message_id, edit_index, body, edited_at, seq) VALUES (?, ?, ?, ?, 0)",
                arguments: [ref.rowID, ref.editCount, ref.body, Int64(now)]
            )
            try db.execute(
                sql: "UPDATE message SET body = ?, edit_count = edit_count + 1, edited_at = ?, mentions = ? WHERE id = ?",
                arguments: [edited, Int64(now), StoredMentions.bind(ranges.map { StoredMention(range: $0, named: true) }, to: edited, version: mentionVersion), ref.rowID]
            )
            var content = OutboxContent(
                body: BodyEncoder.editText(target: ref.clientID, text: edited, ranges: ranges), envelopeClass: EnvelopeClass.control.rawValue,
                audience: .members
            )
            content.mentionVersion = mentionVersion
            try Self.enqueue(content, kind: .edit, clientID: client, conversationRow: ref.conversationRow, messageID: ref.rowID, nowMs: now, in: db)
            try Self.followCopies(
                of: ref.rowID, conversationRow: ref.conversationRow, kind: .edit, editedText: edited, editedRanges: ranges, nowMs: now, in: db
            ) { copy, _ in
                (BodyEncoder.editText(target: copy, text: edited, ranges: ranges), nil)
            }
            return (nil, removedLink ? ref.clientID : nil, editedCountdownKey)
        }
        if let error = outcome.error { throw error }
        if let removed = outcome.removed {
            emit(.messagesCommitted(conversationIDs: [conversationID], removedMessages: Self.removedMessageUUIDs([conversation: [removed]])))
        }
        await publishAll()
        emit(.messagesChanged(conversationID: conversationID))
        if let key = outcome.countdownKey { notifyCountdownDrained(keys: [key]) }
        wakeOutbox()
    }

    func unsend(messageID: String, conversationID: String) async throws {
        _ = try await unsendOutcome(messageID: messageID, conversationID: conversationID)
    }

    /// - Parameter retracting: a mention card taken back because its comment was deleted within 2
    ///   minutes. The decision was made at the Delete tap, so the unsend may leave after the
    ///   sender's 2 minutes, within the recipients' 24 hours (protocol §9). The one exception to
    ///   the sender's rule.
    func unsendMessage(messageID: String, conversationID: String, retracting: Bool) async throws {
        _ = try await withSession {
            try await performUnsend(messageID: messageID, conversationID: conversationID, retracting: retracting)
        }
    }

    @discardableResult
    func unsendOutcome(messageID: String, conversationID: String) async throws -> Bool {
        try await withSession {
            try await performUnsend(messageID: messageID, conversationID: conversationID, retracting: false)
        }
    }

    private func performUnsend(messageID: String, conversationID: String, retracting: Bool) async throws -> Bool {
        guard let s = scope, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        s.actsBeingStored += 1
        defer { s.actsBeingStored -= 1 }
        // Wins in memory only if cancellation beat `claimCommit()`; after that the committed
        // message's durable path decides. Before `s.store`, so an Undo while a send awaits boot
        // works.
        if let pendingClient = ID16(uuidString: messageID),
           s.pendingAdmissions.cancel(client: pendingClient, conversation: conversation)
        {
            emit(.messagesChanged(conversationID: conversationID))
            return true
        }
        guard let store = s.store, let own = s.own else { throw MessagesError.notSignedIn }
        let now = nowMs
        let client = Identifiers.makeClientID(nowMs: now)
        durableCancelSubmittedForTest?()
        let outcome = try await store.write { db -> (error: MessagesError?, removed: ID16?, countdownKey: String?) in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db) else { return (.notFound, nil, nil) }
            guard ref.author == own.account, ref.state != .unsent else { return (.notAllowed, nil, nil) }
            let age = now - min(now, ref.sentAt)
            // One that waits for a friend never left, however long ago it was written.
            guard try Self.canUnsend(age: age, confirmed: ref.seq != nil) || (retracting && age <= MessagesRules.unsendAcceptWindowMs)
                || db.int("SELECT 1 FROM outbox o WHERE o.message_id = ? AND o.kind = 0 AND \(Self.heldByFriend("o"))", [ref.rowID]) != nil
            else { return (.tooLate, nil, nil) }
            // Undo Send of a countdown ends its Lock Screen cards on the server too.
            let unsendCountdown: Wire.BundleRequest.CountdownChange? = (try db.int("SELECT 1 FROM countdown WHERE message_id = ? AND void = 0", [ref.rowID]) != nil)
                ? .init(key: CountdownBody.key(conversation: conversation, sender: own.account, clientID: ref.clientID), unsend: true) : nil
            guard let seq = ref.seq else {
                // A sealed bundle may have reached the server, "Not Delivered" included: kept, so
                // the identical bundle goes again and gets the message's `seq`.
                if try db.int(
                    "SELECT 1 FROM outbox WHERE message_id = ? AND kind = 0 AND (state = 2 OR (state = 3 AND last_error = 'no_answer' AND bundle IS NOT NULL))",
                    [ref.rowID]
                ) != nil {
                    // The text goes now, and the unsend follows when the message has its `seq`.
                    try Self.eraseMessage(ref.rowID, in: db)
                    try Self.markUnansweredUnsent(ref.clientID, in: db)
                    try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind IN (1, 3)", arguments: [ref.rowID])
                    // One that gave up tries again now, as Retry would.
                    try db.execute(
                        sql: "UPDATE outbox SET state = 2, attempts = 0, next_attempt_at = ?, created_at = ?, last_error = NULL WHERE message_id = ? AND kind = 0 AND state = 3",
                        arguments: [Int64(now), Int64(now), ref.rowID]
                    )
                    return (nil, ref.clientID, unsendCountdown?.key)
                }
                // It never left this device: it simply goes. Its client id stays in `replay`, so a
                // duplicate handoff import cannot bring it back and send it.
                try db.execute(
                    sql: "INSERT OR IGNORE INTO replay (sender_account, sender_device, client_id, sent_at) VALUES (?, ?, ?, ?)",
                    arguments: [own.account.uuidString, own.device.uuidString, ref.clientID.bytes, Int64(now)]
                )
                try Self.markUnansweredUnsent(ref.clientID, in: db)
                try db.execute(sql: "DELETE FROM outbox WHERE message_id = ?", arguments: [ref.rowID])
                try db.execute(sql: "DELETE FROM message WHERE id = ?", arguments: [ref.rowID])
                try Self.relist(ref.conversationRow, in: db)
                return (nil, ref.clientID, unsendCountdown?.key)
            }
            try Self.eraseMessage(ref.rowID, in: db)
            try db.execute(sql: "DELETE FROM outbox WHERE message_id = ? AND kind IN (1, 3)", arguments: [ref.rowID])
            var content = OutboxContent(
                body: BodyEncoder.unsend(target: ref.clientID, targetSeq: seq), envelopeClass: EnvelopeClass.control.rawValue,
                audience: .members, retractSeq: seq
            )
            content.countdownChange = unsendCountdown
            try Self.enqueue(content, kind: .unsend, clientID: client, conversationRow: ref.conversationRow, messageID: ref.rowID, nowMs: now, in: db)
            try Self.followCopies(of: ref.rowID, conversationRow: ref.conversationRow, kind: .unsend, nowMs: now, in: db) { copy, copySeq in
                (BodyEncoder.unsend(target: copy, targetSeq: copySeq), copySeq)
            }
            return (nil, ref.clientID, unsendCountdown?.key)
        }
        if let error = outcome.error { throw error }
        if let removed = outcome.removed {
            emit(.messagesCommitted(conversationIDs: [conversationID], removedMessages: Self.removedMessageUUIDs([conversation: [removed]])))
        }
        emitTransfer(conversation: conversationID, message: messageID, nil)
        await cancelOrphanedUploads()
        await sweepAttachmentFiles()
        await publishAll()
        emit(.messagesChanged(conversationID: conversationID))
        if let key = outcome.countdownKey { notifyCountdownDrained(keys: [key]) }
        wakeOutbox()
        return true
    }

    func react(emoji: String?, messageID: String, conversationID: String) async throws {
        try await withSession {
            try await performReact(emoji: emoji, messageID: messageID, conversationID: conversationID)
        }
    }

    private func performReact(emoji: String?, messageID: String, conversationID: String) async throws {
        guard let s = scope, let store, let own, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        s.actsBeingStored += 1
        defer { s.actsBeingStored -= 1 }
        let now = nowMs
        let sampledNow = sampledServerNowMs
        let tappedAtMs = sampledNow ?? now
        let client = Identifiers.makeClientID(nowMs: now)
        // Anything but one emoji is refused here as every recipient refuses it (protocol §9
        // `reaction`), never a first character cut from text; nil alone takes the reaction back.
        let one: String?
        if let emoji {
            guard let single = ReactionEmoji.single(emoji) else { throw MessagesError.notAllowed }
            one = single
        } else {
            one = nil
        }
        // On someone else's countdown that runs (server time), 👍, ⏳ and 👎 are the vote, and taking
        // the user's answer emoji back takes the vote back: the answer, its chip and its reminders
        // agree at once.
        let me = own.account
        let vote: (isVote: Bool, answer: CountdownAnswer?) = try await store.read { db in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db), ref.author != me, ref.state != .unsent,
                  let state = try Self.readCountdowns([ref.rowID], conversationRow: ref.conversationRow, me: me.uuidString, in: db)[ref.rowID]?.state,
                  state.terminal == nil, sampledNow.map({ $0 < state.end }) ?? true
            else { return (false, nil) }
            if let one { return CountdownAnswer.allCases.first { $0.emoji == one }.map { (true, $0) } ?? (false, nil) }
            let current: String? = try String.fetchOne(
                db, sql: "SELECT emoji FROM reaction WHERE message_id = ? AND reactor_id = (SELECT id FROM contact WHERE account_id = ?)",
                arguments: [ref.rowID, me.uuidString]
            )
            return CountdownAnswer.allCases.contains { $0.emoji == current } ? (true, nil) : (false, nil)
        }
        if vote.isVote {
            try await answerCountdown(vote.answer, messageID: messageID, conversationID: conversationID)
            return
        }
        // Plain reactions on countdowns take the same FIFO intake as answers, so one never
        // overtakes an earlier In waiting in the journal.
        if let runner = countdownEffectsRunner {
            let targetInfo = try await store.read { db -> (error: MessagesError?, countdownKey: String?) in
                guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db) else {
                    return (.notFound, nil)
                }
                guard ref.state != .unsent, ref.kind != .undecryptable else {
                    return (.notAllowed, nil)
                }
                guard ref.author != own.account else {
                    return (nil, nil)
                }
                let key: String? = try Row.fetchOne(
                    db,
                    sql: "SELECT sender_account, client_id FROM countdown WHERE message_id = ? AND void = 0",
                    arguments: [ref.rowID]
                ).flatMap { r in
                    guard let sender = ID16(uuidString: r["sender_account"] as String),
                          let cid = ID16(blob: r["client_id"] as Data)
                    else { return nil }
                    return CountdownBody.key(conversation: conversation, sender: sender, clientID: cid)
                }
                return (nil, key)
            }
            if let error = targetInfo.error { throw error }
            if let countdownKey = targetInfo.countdownKey {
                let accepted = await runner.handlePlainReaction(
                    key: countdownKey,
                    payload: CountdownPlainReactionPayload(emoji: one, remove: one == nil)
                )
                if accepted {
                    emit(.messagesChanged(conversationID: conversationID))
                    if let one { await noteReactionUse(one) }
                }
                return
            }
        }
        let existingCountdownKey = await countdownKey(messageID: messageID, conversationID: conversationID)
        let accountTag: String? = existingCountdownKey != nil
            ? CountdownAccountTag.make(account: own.account, ensuringIn: config.secrets)
            : nil
        let actionLc: Int64?
        if let accountTag, !accountTag.isEmpty {
            actionLc = await allocateCountdownLc(for: accountTag, in: store.base)
        } else {
            actionLc = nil
        }
        let outcome = try await store.write { db -> (error: MessagesError?, countdownKey: String?, changed: Bool) in
            guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db) else { return (.notFound, nil, false) }
            guard ref.state != .unsent, ref.kind != .undecryptable else { return (.notAllowed, nil, false) }
            let me = try db.contactID(own.account, nowMs: now)
            let existing = try Row.fetchOne(db, sql: "SELECT emoji, seq, client_id, sent_at FROM reaction WHERE message_id = ? AND reactor_id = ?", arguments: [ref.rowID, me])
            let current: String? = existing?["emoji"]
            guard current != one else { return (nil, nil, false) }
            // What a refusal for good puts back: the row this tap replaces. When that row is a tap
            // still on its way, it stands until that tap's own answer (`markFailed` takes a refused
            // one out of the chain).
            let previous: OutboxContent.PreviousReaction? = existing.map { row in
                .init(emoji: row["emoji"], clientID: row["client_id"], seq: row["seq"], sentAt: row["sent_at"])
            }
            // A removal names the emoji it removes (the body needs one grapheme).
            guard let wire = one ?? current else { return (nil, nil, false) }
            try Self.keepLegacyAnswer(messageRow: ref.rowID, reactor: me, in: db)
            try db.execute(
                sql: "INSERT OR REPLACE INTO reaction (message_id, reactor_id, emoji, client_id, seq, sent_at) VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [ref.rowID, me, one, client.bytes, (existing?["seq"] as Int64?) ?? 0, Int64(now)]
            )
            var content = OutboxContent(
                body: BodyEncoder.reaction(target: ref.clientID, targetAuthor: ref.author, emoji: wire, remove: one == nil),
                envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone,
                // Only a reaction that adds tells the author: a removal never shows, and without
                // the filtering entitlement the extension could only show "New message" for it.
                quietAccount: ref.author == own.account || one == nil ? nil : ref.author.uuidString
            )
            content.previousReaction = previous
            let reactedCountdownKey: String? = try Row.fetchOne(
                db,
                sql: "SELECT sender_account, client_id FROM countdown WHERE message_id = ? AND void = 0",
                arguments: [ref.rowID]
            ).flatMap { r in
                guard let sender = ID16(uuidString: r["sender_account"] as String),
                      let cid = ID16(blob: r["client_id"] as Data)
                else { return nil }
                return CountdownBody.key(conversation: conversation, sender: sender, clientID: cid)
            }
            // A reaction to an own countdown that never left answers nothing, and waits behind it: it
            // takes no place among the account's answers, which would wait for it.
            if let key = reactedCountdownKey, let accountTag, !accountTag.isEmpty, let actionLc, ref.author != own.account || ref.seq != nil {
                let read = try Self.readCountdowns([ref.rowID], conversationRow: ref.conversationRow, me: own.account.uuidString, in: db)[ref.rowID]
                let heldEnd = read?.state?.end
                let postEnd = read?.state.map { state in
                    state.terminal == nil && (sampledNow.map { $0 >= state.end } ?? false)
                } ?? false
                let action = CountdownActionRecord(
                    lc: actionLc,
                    key: key,
                    clientID: client.uuidString,
                    value: .none,
                    momentServerMs: sampledNow,
                    sentState: .queued,
                    postEnd: postEnd,
                    unread: false,
                    fromRow: false
                )
                try CountdownActionStore.drainInsert(
                    CountdownDrainInsertRequest(
                        accountTag: accountTag,
                        action: action,
                        clientID: client,
                        tappedAtMs: tappedAtMs,
                        heldEndServerMs: heldEnd,
                        outbox: CountdownActionOutboxPayload(
                            content: content,
                            conversationRow: ref.conversationRow,
                            messageID: ref.rowID,
                            nowMs: now
                        )
                    ),
                    in: db
                )
            } else {
                try Self.enqueue(content, kind: .reaction, clientID: client, conversationRow: ref.conversationRow, messageID: ref.rowID, nowMs: now, in: db)
            }
            return (nil, reactedCountdownKey, true)
        }
        if let error = outcome.error { throw error }
        emit(.messagesChanged(conversationID: conversationID))
        if let key = outcome.countdownKey { notifyCountdownPlainReaction(key: key) }
        wakeOutbox()
        // Not a vote, not a removal: the quick row learns it, after the send.
        if let one, outcome.changed { await noteReactionUse(one) }
    }

    /// Delete for me: gone from this phone now, and from the account's other and later phones
    /// through a deletion record in the history log (protocol §9C kind 4, no words); its words
    /// leave the log. The deletion and its record commit together; the record goes up with the next
    /// history upload.
    func deleteLocally(messageID: String, conversationID: String) async {
        _ = await deleteLocallyOutcome(messageID: messageID, conversationID: conversationID)
    }

    /// Bound to the account signed in at the tap: another one signed in since deletes nothing.
    func deleteForMe(messageID: String, conversationID: String, account: String) async -> Bool {
        await withSession(orElse: false) {
            guard isSignedIn(as: account) else { return false }
            return await deleteLocallyOutcome(messageID: messageID, conversationID: conversationID)
        }
    }

    @discardableResult
    func deleteLocallyOutcome(messageID: String, conversationID: String) async -> Bool {
        await withSession(orElse: false) {
            guard let s = scope, let conversation = ID16(uuidString: conversationID) else { return false }
            // Wins in memory only if cancellation beat `claimCommit()`; after that the durable
            // delete decides. Before `s.store`, so a Delete while a send awaits boot works.
            if let pendingClient = ID16(uuidString: messageID),
               s.pendingAdmissions.cancel(client: pendingClient, conversation: conversation)
            {
                emit(.messagesChanged(conversationID: conversationID))
                return true
            }
            guard let store = s.store else { return false }
            let keys = accountDataKeys()
            let now = nowMs
            durableCancelSubmittedForTest?()
            let deleted = await store.attempt("messages.deleteForMe") { db -> (removed: ID16?, countdownKey: String?) in
                guard let ref = try Self.messageRef(messageID, conversation: conversation, in: db) else { return (nil, nil) }
                let deletedCountdownKey: String? = try Row.fetchOne(
                    db,
                    sql: "SELECT sender_account, client_id FROM countdown WHERE message_id = ? AND void = 0",
                    arguments: [ref.rowID]
                ).flatMap { r in
                    guard let sender = ID16(uuidString: r["sender_account"] as String),
                          let cid = ID16(blob: r["client_id"] as Data)
                    else { return nil }
                    return CountdownBody.key(conversation: conversation, sender: sender, clientID: cid)
                }
                let entry = DeletedEntry(conversation: conversation, author: ref.author, client: ref.clientID, seq: ref.seq ?? 0, at: now)
                let target = try Self.deleteForMe(entry, in: db)
                if let keys, let plain = try? entry.record.plaintext() {
                    let id = keys.recordID(of: entry.record)
                    try db.execute(sql: "INSERT OR IGNORE INTO history_out (record_id, record, created_at) VALUES (?, ?, ?)", arguments: [id, plain, Int64(now)])
                    try db.execute(sql: "INSERT OR IGNORE INTO history_seen (record_id) VALUES (?)", arguments: [id])
                }
                if let target { try Self.noteForget([target], keys: keys, in: db) }
                return (ref.clientID, deletedCountdownKey)
            }
            guard let removed = deleted?.removed else { return false }
            // As soon as the deletion commits, before attachment cleanup or `publishAll` suspends,
            // so a waiting mention tap sees it right away.
            emit(.messagesCommitted(conversationIDs: [conversationID], removedMessages: Self.removedMessageUUIDs([conversation: [removed]])))
            if let hook = applyAfterCommit { await hook() }
            if let key = deleted?.countdownKey { notifyCountdownDrained(keys: [key]) }
            emitTransfer(conversation: conversationID, message: messageID, nil)
            Task { await self.flushHistory() }
            await cancelOrphanedUploads()
            await sweepAttachmentFiles()
            await publishAll()
            emit(.messagesChanged(conversationID: conversationID))
            // What stood behind it is next.
            wakeOutbox()
            return true
        }
    }

    // MARK: Receipts and read state

    struct ReadTarget: Sendable {
        let client: ID16
        let seq: UInt64
        /// Read Receipts was turned off since: it moves the read position here and tells nobody.
        var silent = false
        /// Its write failed before: a `markRead` since may have told its sender already.
        var retried = false
    }

    /// The `read` receipts still waiting in memory never go, as those in the outbox do not
    /// (`dropReadReceipts`).
    func silencePendingReads() {
        guard let s = scope else { return }
        s.readsSilenced += 1
        s.pendingRead = s.pendingRead.mapValues { $0.mapValues { $0.map { ReadTarget(client: $0.client, seq: $0.seq, silent: true, retried: $0.retried) } } }
    }

    /// One `delivered` receipt per sender for what a queue batch stored, and, for the conversation
    /// on screen, the read position and one `read` per sender, in the same transaction (protocol §9
    /// `receipt`). `read` goes only with the switch On and in an active conversation, and stands
    /// for `delivered` too.
    func flushReceipts() async {
        guard await storeReceipts() else { return }
        await sendReadPositionsNow()
        wakeOutbox()
    }

    /// `sendReadPositionsNow` beside the line of batches, which waits for no request of it.
    func sendDueReadPositions() async {
        if scope?.readPositionsDue.isEmpty == false { tellServer() }
    }

    /// Tells the server the positions `storeReceipts` stored, then lets their receipts go.
    func sendReadPositionsNow() async {
        guard let s = scope, !s.readPositionsDue.isEmpty else { return }
        let due = s.readPositionsDue
        s.readPositionsDue = []
        for conversation in due { await sendReadPosition(conversation) }
        wakeOutbox()
    }

    /// The local half of `flushReceipts`: asks nothing of the network, so what is on screen is read
    /// before the lists that show it go out. True when it stored any.
    @discardableResult
    func storeReceipts() async -> Bool {
        guard let s = scope, let store = s.store, !pendingDelivered.isEmpty || !pendingRead.isEmpty else { return false }
        let delivered = pendingDelivered, read = pendingRead
        pendingDelivered = [:]
        pendingRead = [:]
        let now = nowMs, silenced = s.readsSilenced
        // Not stored, they go with the next batch's or the next retry; the messages themselves are
        // stored.
        let flushed: Void? = await store.attempt("messages.flushReceipts") { db -> Void in
            let receiptsOn = try Self.readReceiptsOn(db)
            for conversation in Set(delivered.keys).union(read.keys) {
                guard let row = try Row.fetchOne(db, sql: "SELECT id, state, kind, read_seq FROM conversation WHERE server_id = ?", arguments: [conversation.uuidString])
                else { continue }
                let id: Int64 = row["id"]
                if let targets = read[conversation]?.values.joined(), let seq = targets.map(\.seq).max() {
                    try db.execute(sql: "UPDATE conversation SET read_seq = max(read_seq, ?) WHERE id = ?", arguments: [Int64(seq), id])
                    try Self.recountUnread(id, in: db)
                }
                // A request tells its sender nothing until it is accepted.
                guard (row["state"] as Int64) == StoredConversationState.active.rawValue else { continue }
                let group = (row["kind"] as Int64) == 1
                // A retried read of a DM whose chat was opened again since (`markRead`) went
                // already. Only a retried one: a held message released late is behind the read
                // position too, and nobody was told of it.
                let told = UInt64(max(0, row["read_seq"] as Int64))
                var readNow = receiptsOn ? (read[conversation] ?? [:]).mapValues {
                    $0.filter { !$0.silent && (group || !$0.retried || $0.seq > told) }.map(\.client)
                } : [:]
                if group {
                    // A group: one `read` for the batch, to every other member, with the position
                    // it reached. What it does not name (behind a position already sent, past its
                    // 100) still gets its `delivered`.
                    var named = Set<ID16>()
                    if receiptsOn, let reads = read[conversation] {
                        named = try Self.enqueueGroupRead(
                            id, read: reads.values.joined().filter { !$0.silent }.map { (client: $0.client, seq: Int64($0.seq)) }, nowMs: now, in: db
                        )
                    }
                    readNow = readNow.mapValues { $0.filter { named.contains($0) } }
                }
                var receipts: [(Body.ReceiptState, ID16, [ID16])] = []
                for (sender, clients) in delivered[conversation] ?? [:] {
                    let alsoRead = Set(readNow[sender] ?? [])
                    receipts.append((.delivered, sender, clients.filter { !alsoRead.contains($0) }))
                }
                if !group {
                    for (sender, clients) in readNow { receipts.append((.read, sender, clients)) }
                }
                for (state, sender, clients) in receipts {
                    for chunk in stride(from: 0, to: clients.count, by: 100).map({ Array(clients[$0..<min($0 + 100, clients.count)]) }) {
                        let content = OutboxContent(
                            body: BodyEncoder.receipt(state, targets: chunk), envelopeClass: EnvelopeClass.control.rawValue,
                            audience: .account, toAccount: sender.uuidString
                        )
                        try Self.enqueue(
                            content, kind: .receipt, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: id, messageID: nil,
                            nowMs: now, in: db
                        )
                    }
                }
            }
        }
        guard flushed != nil else {
            guard s.live else { return false }
            // Before what came since; the switch turned meanwhile silences these alone.
            let silent = s.readsSilenced != silenced
            for (conversation, senders) in delivered {
                for (sender, clients) in senders { s.pendingDelivered[conversation, default: [:]][sender, default: []].insert(contentsOf: clients, at: 0) }
            }
            for (conversation, senders) in read {
                for (sender, targets) in senders { s.pendingRead[conversation, default: [:]][sender, default: []].insert(contentsOf: targets.map {
                    ReadTarget(client: $0.client, seq: $0.seq, silent: $0.silent || silent, retried: true)
                }, at: 0) }
            }
            retryOwedWritesLater()
            return false
        }
        s.readPositionsDue.formUnion(read.keys)
        return true
    }

    /// This account's `read` in a group (protocol §9 `receipt`; docs/decisions.md, "Messages: who
    /// has read a group message"): one envelope to every other member's devices, naming the newest
    /// 100 messages just read and the position they reach. Only when the position moves, so it
    /// costs one receipt per reader per new position, never one per message and sender. The caller
    /// has checked Read Receipts and that the group is active. Returns the messages it named.
    @discardableResult
    nonisolated static func enqueueGroupRead(
        _ conversationRow: Int64, read: [(client: ID16, seq: Int64)], nowMs: UInt64, in db: Database
    ) throws -> Set<ID16> {
        guard let seq = read.map(\.seq).max(), let sent = try db.int(
            "SELECT read_seq FROM member WHERE conversation_id = ? AND contact_id = (SELECT self_contact_id FROM account WHERE id = 1) AND left_version IS NULL",
            [conversationRow]
        ), seq > sent else { return [] }
        var seen = Set<ID16>()
        let targets = read.sorted { $0.seq > $1.seq }.map(\.client).filter { seen.insert($0).inserted }.prefix(100)
        let members = try String.fetchAll(
            db,
            sql: """
                SELECT c.account_id FROM member m JOIN contact c ON c.id = m.contact_id
                WHERE m.conversation_id = ? AND m.left_version IS NULL AND m.contact_id != (SELECT self_contact_id FROM account WHERE id = 1)
                  AND c.account_id NOT IN (SELECT account_id FROM block)
                """,
            arguments: [conversationRow]
        )
        // Nobody to tell: the position is not taken as sent.
        guard !members.isEmpty else { return [] }
        try db.execute(
            sql: "UPDATE member SET read_seq = ? WHERE conversation_id = ? AND contact_id = (SELECT self_contact_id FROM account WHERE id = 1) AND left_version IS NULL",
            arguments: [seq, conversationRow]
        )
        let content = OutboxContent(
            body: BodyEncoder.receipt(.read, targets: Array(targets), seq: UInt64(seq)), envelopeClass: EnvelopeClass.control.rawValue,
            audience: .others, toAccounts: members
        )
        try enqueue(content, kind: .receipt, clientID: Identifiers.makeClientID(nowMs: nowMs), conversationRow: conversationRow, messageID: nil, nowMs: nowMs, in: db)
        Signposts.signposter.emitEvent(Signposts.messagesSeenSend)
        return Set(targets)
    }

    func markRead(conversationID: String) async {
        await withSession(orElse: ()) {
            await performMarkRead(conversationID: conversationID)
        }
    }

    /// Read up to one message and no further (a reply from a notification). Its place is the one
    /// stored here, never the notification's, which can come from the sender. A message that is not
    /// here, not in this chat or not from `sender` reads nothing. True when something was read: the
    /// caller tells the server (`sendReadPosition`).
    func markRead(conversationID: String, through message: ID16, from sender: ID16) async -> Bool {
        await withSession(orElse: false) {
            await performMarkRead(conversationID: conversationID, upTo: (message, sender))
        }
    }

    @discardableResult
    private func performMarkRead(conversationID: String, upTo: (message: ID16, sender: ID16)? = nil) async -> Bool {
        guard let store, let conversation = ID16(uuidString: conversationID) else { return false }
        let now = nowMs
        // Refused, the conversation stays unread, as shown, and is marked again while it shows
        // (`startVisibleSignal`) and when next opened. Nil inside: nothing to mark; else whether it
        // was marked unread.
        let session = scope
        let changed = await store.attempt("messages.markRead") { db -> Bool? in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT id, state, kind, read_seq, last_seq, unread_count, marked_unread FROM conversation WHERE server_id = ?", arguments: [conversationID]
            ) else { return nil }
            let id: Int64 = row["id"]
            let readSeq: Int64 = row["read_seq"], lastSeq: Int64 = row["last_seq"]
            var through: Int64?
            if let upTo {
                through = try db.int(
                    """
                    SELECT m.seq FROM message m JOIN contact c ON c.id = m.author_id
                    WHERE m.conversation_id = ? AND m.client_id = ? AND c.account_id = ? AND m.seq IS NOT NULL
                      AND m.kind IN (0, 1, 2, 6)
                    """,
                    [id, upTo.message.bytes, upTo.sender.uuidString]
                )
                if through == nil { return nil }
            }
            // A mark set by hand stands for the whole chat: a read that stops before its end leaves
            // it.
            let isMarked = (row["marked_unread"] as Int64) == 1, readsAll = through.map { $0 >= lastSeq } ?? true
            if let through {
                guard through > readSeq || (isMarked && readsAll) else { return nil }
            } else {
                guard lastSeq > readSeq || (row["unread_count"] as Int64) > 0 || isMarked else { return nil }
            }
            // Only with the switch On and once this device knows the account's choice (protocol
            // §9B).
            let receipts = try Self.readReceiptsOn(db)
            if receipts, (row["state"] as Int64) == StoredConversationState.active.rawValue {
                // `read` goes to each message's sender; in a group, once to every member, with the
                // position.
                let unread = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT m.client_id, m.seq, c.account_id FROM message m JOIN contact c ON c.id = m.author_id
                        WHERE m.conversation_id = ? AND m.state = 3 AND m.kind != 3 AND m.seq > ? AND m.seq <= ? ORDER BY m.seq DESC LIMIT 100
                        """,
                    arguments: [id, readSeq, through ?? .max]
                )
                if (row["kind"] as Int64) == 1 {
                    let read = unread.compactMap { r in ID16(blob: r["client_id"] as Data).map { (client: $0, seq: r["seq"] as Int64) } }
                    try Self.enqueueGroupRead(id, read: read, nowMs: now, in: db)
                } else {
                    var bySender = [String: [ID16]]()
                    for r in unread {
                        if let client = ID16(blob: r["client_id"] as Data) { bySender[r["account_id"], default: []].append(client) }
                    }
                    for (sender, clients) in bySender {
                        let content = OutboxContent(
                            body: BodyEncoder.receipt(.read, targets: clients), envelopeClass: EnvelopeClass.control.rawValue, audience: .account,
                            toAccount: sender
                        )
                        try Self.enqueue(
                            content, kind: .receipt, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: id, messageID: nil, nowMs: now,
                            in: db
                        )
                    }
                }
            }
            if let through {
                try db.execute(sql: "UPDATE conversation SET read_seq = max(read_seq, ?) WHERE id = ?", arguments: [through, id])
                try Self.recountUnread(id, in: db)
                guard readsAll else { return false }
                try db.execute(sql: "UPDATE conversation SET marked_unread = 0 WHERE id = ?", arguments: [id])
            } else {
                try db.execute(sql: "UPDATE conversation SET read_seq = max(read_seq, last_seq), unread_count = 0, marked_unread = 0 WHERE id = ?", arguments: [id])
            }
            // "Marked unread" ends on the account too, in this transaction: the account's record
            // never brings the mark back over a read that stuck here.
            if isMarked { try Self.keepSettings([.mark(conversationID, false)], in: db) }
            return isMarked
        }
        // Owed is the whole chat's read: one up to a message neither owes nor pays it.
        if upTo == nil {
            if changed == nil { session?.readOwed.insert(conversation) } else { session?.readOwed.remove(conversation) }
        }
        guard let wasMarked = changed ?? nil else { return false }
        if wasMarked { Task { await self.syncSettings() } }
        await publishAll()
        if upTo == nil { await sendReadPosition(conversation) }
        wakeOutbox()
        return true
    }

    /// The account's read position (wire §7) moves the badge and the account's other devices.
    func sendReadPosition(_ conversation: ID16) async {
        guard let s = scope, let startStore = s.store, let token = s.token else { return }
        let position = try? await startStore.read { db in
            try Row.fetchOne(db, sql: "SELECT read_seq, read_seq_sent FROM conversation WHERE server_id = ?", arguments: [conversation.uuidString])
                .map { (read: $0["read_seq"] as Int64, sent: $0["read_seq_sent"] as Int64) }
        }
        guard s.live, s.token == token, let position = position ?? nil, position.read > position.sent else { return }
        do {
            _ = try await api.call(
                "POST", "/v1/conversations/\(conversation.uuidString)/read", token: token, body: Wire.ReadPosition(seq: UInt64(position.read)),
                as: Wire.ReadPosition.self
            )
        } catch {
            // No answer: the next connect sends it again (`resendReadPositions`). A refusal is
            // final (the conversation is gone for this account).
            handleSessionError(error, token: token)
            if error.isUnknownOutcome || ["session_invalid", "account_banned", "upgrade_required", "device_required", "rate_limited"].contains(error.code ?? "") {
                return
            }
        }
        guard s.live, s.token == token, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
        // Lost, the position is sent again on the next connect (the server keeps the highest).
        await writeStore.attempt("messages.readPositionSent") { db -> Void in
            try db.execute(
                sql: "UPDATE conversation SET read_seq_sent = max(read_seq_sent, ?) WHERE server_id = ?", arguments: [position.read, conversation.uuidString]
            )
        }
    }

    /// Another device of this account read up to `seq` (the stream's `read` event).
    func noteAccountRead(_ conversation: ID16, seq: UInt64) async {
        guard let store else { return }
        // Lost, the connect's unread summary (`refreshUnread`) brings the position again.
        await store.attempt("messages.accountRead") { db -> Void in
            guard let id = try db.conversationRowID(conversation) else { return }
            try db.execute(sql: "UPDATE conversation SET read_seq = max(read_seq, ?), read_seq_sent = max(read_seq_sent, ?) WHERE id = ?", arguments: [Int64(seq), Int64(seq), id])
            try Self.recountUnread(id, in: db)
        }
        await publishAll()
    }

    /// `order`: the caller's count of what it said. Each call comes on a task of its own, so an
    /// older word may come after a newer one: it changes nothing.
    func setVisible(_ visible: Bool, conversationID: String, order: Int? = nil) async {
        await withSession(orElse: ()) {
            guard let s = scope, let conversation = ID16(uuidString: conversationID) else { return }
            if let order {
                guard order > s.visibleOrder[conversation] ?? .min else { return }
                s.visibleOrder[conversation] = order
            }
            let wasVisible = s.visibleConversations.contains(conversation)
            s.visibleConversations.removeAll { $0 == conversation }
            if visible {
                s.visibleConversations.append(conversation)
                notifyCountdownChatOpen(conversationID: conversation.uuidString)
                // In the background nobody reads it: the return reads what shows then
                // (`setActive`).
                if active { await markRead(conversationID: conversationID) }
                await friendMayBeBack(in: conversation)
                startVisibleSignal()
                askForAwaitedPhotos()
                await syncOpenChatLoads()
            } else if wasVisible {
                s.readOwed.remove(conversation)
                // First: "stopped typing" below can wait for the network.
                await syncOpenChatLoads()
                // Left the conversation: no bubble of this account stays behind.
                await setTyping(false, conversationID: conversationID)
                // For what still shows; ends with nothing on screen.
                startVisibleSignal()
            }
        }
    }

    /// The server holds the pushes of the conversations on screen while the signal repeats (wire
    /// §7), and a read the disk refused is tried again.
    func startVisibleSignal() {
        guard let s = scope else { return }
        let key = Self.bound ?? current.key
        s.visibleTask?.cancel()
        s.visibleTask = nil
        guard !s.visibleConversations.isEmpty else { return }
        s.visibleTask = LifecycleGateContext.$heldEngines.withValue([]) {
            Task { [weak self, sleep = config.sleep] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let outcome = Mutex<(live: Bool, sent: Bool)>((false, false))
                    await self.inSession(key) {
                        // Before the stream is up (a return from the background) it tries again
                        // soon.
                        var sent = true
                        for conversation in await self.visibleConversations {
                            await self.readIfOwed(conversation)
                            if await !self.sendVisible(conversation) { sent = false }
                        }
                        outcome.withLock { $0 = (true, sent) }
                    }
                    let state = outcome.withLock { $0 }
                    guard state.live, !Task.isCancelled else { return }
                    await sleep(state.sent ? FixedChoices.messagesVisibleInterval : FixedChoices.messagesVisibleRetry)
                }
            }
        }
    }

    private func readIfOwed(_ conversation: ID16) async {
        guard active, let s = scope, s.readOwed.contains(conversation), s.visibleConversations.contains(conversation) else { return }
        await performMarkRead(conversationID: conversation.uuidString)
    }

    private func sendVisible(_ conversation: ID16) async -> Bool {
        guard active, let token, connection == .connected else { return false }
        let path = "/v1/conversations/\(conversation.uuidString)/visible"
        await bestEffortAuthed(token: token) { token in
            try await self.api.run("POST", path, token: token)
        }
        return true
    }

    // MARK: Conversation state

    func draft(conversationID: String) async -> String {
        await withSession(orElse: "") {
            guard let store else { return "" }
            if let unsaved = scope?.unsavedDrafts[conversationID] { return unsaved.text }
            return (try? await store.read { db in
                try String.fetchOne(
                    db, sql: "SELECT d.body FROM draft d JOIN conversation c ON c.id = d.conversation_id WHERE c.server_id = ?", arguments: [conversationID]
                )
            } ?? nil) ?? ""
        }
    }

    func setDraft(_ text: String, mentions: [OutgoingMention] = [], conversationID: String) async {
        await withSession(orElse: ()) {
            guard let s = scope, let store = s.store else { return }
            let now = nowMs
            // The draft's names, bound to its text as a message's are.
            let ranges = MessageMentions.valid(mentions.compactMap { m in
                ID16(uuidString: m.accountID.lowercased()).map { MentionRange(account: $0, start: m.range.location, length: m.range.length) }
            }, in: text)
            // A newer draft ends the retry of an older one. Kept until the store has it.
            s.draftWrites += 1
            let write = s.draftWrites
            s.newestDraftWrite[conversationID] = write
            s.unsavedDrafts[conversationID] = UnsavedDraft(text: text, mentions: ranges, write: write)
            let stored: Void? = await store.attempt("messages.setDraft") { db -> Void in
                try Self.writeDraft(text, mentions: ranges, conversationID: conversationID, nowMs: now, in: db)
            }
            if s.unsavedDrafts[conversationID]?.write == write {
                if stored != nil { s.unsavedDrafts[conversationID] = nil } else if s.live { retryOwedWritesLater() }
            }
            await publishAll()
        }
    }

    func setMuted(until: Date?, conversationID: String) async throws {
        try await withSession {
            let conversation = try self.conversationID(conversationID)
            guard let s = scope, let startStore = s.store else { throw MessagesError.notSignedIn }
            // "Always" is a null `until` on the wire and the far future in the store.
            let always = until.map { $0 >= Date.distantFuture.addingTimeInterval(-1) } ?? false
            let untilMs = until.map { UInt64(max(0, min($0.timeIntervalSince1970, 4_000_000_000) * 1000)) }
            do {
                try await authed { token throws(APIError) in
                    if until == nil {
                        try await self.api.run("DELETE", "/v1/conversations/\(conversation.uuidString)/mute", token: token)
                    } else {
                        try await self.api.run(
                            "PUT", "/v1/conversations/\(conversation.uuidString)/mute", token: token, body: Wire.MuteRequest(until: always ? nil : untilMs)
                        )
                    }
                }
            } catch { throw surfaced(error) }
            try s.checkLive()
            guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
            let stored: Int64? = until == nil ? nil : (always ? Int64.max : Int64(untilMs ?? 0))
            // Not stored: the person is told, and trying again repeats the server's call
            // harmlessly.
            do {
                try await writeStore.write("messages.setMuted") { db -> Void in
                    try db.execute(sql: "UPDATE conversation SET muted_until = ? WHERE server_id = ?", arguments: [stored, conversationID])
                }
            } catch { throw surfaced(error) }
            notifyCountdownDrained()
            await publishAll()
        }
    }

    func deleteConversation(conversationID: String) async throws {
        try await withSession {
            try await performDeleteConversation(conversationID: conversationID)
        }
    }

    private func performDeleteConversation(conversationID: String) async throws {
        let conversation = try self.conversationID(conversationID)
        guard let store else { throw MessagesError.notSignedIn }
        let now = nowMs
        let keys = accountDataKeys()
        let team = config.plainTeam
        let gate = teamLogGate
        let waits = waitsSQL()
        // The deletion, the words' removal from the log and the account's record of it commit
        // together, or nothing changes and the person is told.
        let deleted: (through: UInt64, teamHelp: Bool, removed: [ID16])?
        do { deleted = try await store.write("messages.deleteConversation") { db -> (through: UInt64, teamHelp: Bool, removed: [ID16])? in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, last_seq, ingest_seq FROM conversation WHERE server_id = ?", arguments: [conversationID])
            else { return nil }
            let id: Int64 = row["id"]
            // A friend stays one with no chat (wire §8 "Friends"), before the server's list says
            // so.
            try Self.keepFriend(of: id, waits: waits, in: db)
            // Plain Team is told, so it deletes its copy (`flushTeamForget`), and this phone's help
            // log is owed an erase until it is gone: the old log is never read meanwhile.
            try Self.oweTeamForget(id, server: conversation, team: team, nowMs: now, in: db)
            // The delete's own id, in its sync and the settings record.
            let deleteID = Identifiers.makeClientID(nowMs: now)
            let teamHelp = try Self.oweTeamHelpEraseHere(id, team: team, nowMs: now, deleteID: deleteID.uuidString, in: db)
            // Before the erase owed can be read: a help chat made before this delete never opens
            // after it.
            if teamHelp { gate?.chatDeleted() }
            // Up to the newest row this device holds: a name or a photo change read from the
            // history log sits above `last_seq` and `ingest_seq`, and its record carries the
            // photo's key.
            let newest = try db.int("SELECT max(seq) FROM message WHERE conversation_id = ?", [id]) ?? 0
            let through = UInt64(max(row["last_seq"] as Int64, row["ingest_seq"] as Int64, newest))
            // Applied here: the record and its sync, read back, change nothing again.
            try Self.noteChatDelete(conversation, deleteID.uuidString, through: through, in: db)
            let forget = try Self.forgetTargets(id, server: conversation, through: through, in: db)
            // The chat's Hide marks go with its messages, here and in the account's record: a chat
            // started again never carries one from before.
            let marks = try String.fetchAll(db, sql: "SELECT message FROM hidden_mark WHERE lower(conversation) = lower(?)", arguments: [conversationID])
            try db.execute(sql: "DELETE FROM hidden_mark WHERE lower(conversation) = lower(?)", arguments: [conversationID])
            try Self.clearConversation(id, in: db)
            try db.execute(sql: "UPDATE conversation SET state = 3, \(Self.refusedSQL) WHERE id = ? AND state IN (0, 1, 2)", arguments: [id])
            // The account's other devices delete the same messages (protocol §9 `sync`).
            let content = OutboxContent(
                body: BodyEncoder.syncDeleteConversation(conversation, throughSeq: through, deleteID: deleteID),
                envelopeClass: EnvelopeClass.selfCopy.rawValue,
                audience: .own
            )
            try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: id, messageID: nil, nowMs: now, in: db)
            try Self.noteForget(forget, keys: keys, in: db)
            try Self.keepSettings(
                [.clear(conversationID, through), .clearedBy(conversationID, deleteID.uuidString), .pin(conversationID, false),
                 .mark(conversationID, false)] + marks.map { .hideMessage(conversationID, $0, false) },
                in: db
            )
            return (through, teamHelp, forget.map(\.client))
        } } catch { throw surfaced(error) }
        if let removed = deleted?.removed, !removed.isEmpty {
            emit(.messagesCommitted(conversationIDs: [conversationID], removedMessages: Self.removedMessageUUIDs([conversation: removed])))
        }
        if deleted != nil {
            wipeLog()
            dropUnsavedDraft(conversationID: conversationID, through: .max)
            notifyCountdownDeleteConversation()
        }
        await cancelOrphanedUploads()
        await pruneGroupPhotoUploads()
        await sweepAttachmentFiles()
        // The App Group holds only what the store names now, whatever the snapshot's inputs say.
        await writeTrustSnapshotIfNeeded(force: true)
        if deleted != nil {
            Task { await self.flushHistory() }
            Task { await self.syncSettings() }
        }
        await flushTeamForget()
        await publishAll()
        emit(.messagesChanged(conversationID: conversationID))
        if deleted?.teamHelp == true { emit(.teamChatCleared) }
        wakeOutbox()
    }

    // MARK: Profile and preferences

    /// As in force on this phone: Off until it has read the account's choice (`readReceiptsOn`).
    func readReceipts() async -> Bool {
        await withSession(orElse: false) {
            await readReceiptsOn()
        }
    }

    /// The switch belongs to the account (protocol §9B): every device follows.
    func setReadReceipts(_ on: Bool) async throws {
        try await withSession {
            guard store != nil else { throw MessagesError.notSignedIn }
            // Off drops the `read` receipts still waiting, in the same transaction. Not stored: the
            // switch stays as it was and the person is told.
            guard await noteSettings([.readReceipts(on)]) else { throw surfaced(StoreWriteFailed()) }
            if !on {
                // Off: this account neither sends nor shows typing.
                clearTypingIn()
            }
            await publishAll()
        }
    }
}

import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// The store read as the UI's value types (docs/messages-storage.md §8, §9): the conversation
// list, requests, friends, blocks, and one conversation's window of messages.
extension MessagesEngine {
    private static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

    /// What the list's line (and a quote) says for a hidden message: never its words, its
    /// caption, a file's name or a card's title (docs/decisions.md, "Hidden messages").
    nonisolated static func hiddenText(kind: Int64, marked: Bool, attachments: [Int64] = []) -> String {
        if marked { return HiddenLines.message }
        switch StoredMessageKind(rawValue: kind) {
        case .card: return HiddenLines.link
        case .file: return HiddenLines.file
        case .media: return attachments.allSatisfy { $0 == 1 } && !attachments.isEmpty ? HiddenLines.video : HiddenLines.photo
        default: return HiddenLines.message
        }
    }

    /// The photo and video kinds of a media message without a caption, for its line; empty for
    /// any other message (one indexed read, only when the line needs it).
    private nonisolated static func mediaKinds(kind: Int64, body: String?, message: Int64, in db: Database) throws -> [Int64] {
        guard StoredMessageKind(rawValue: kind) == .media, body == nil else { return [] }
        return try Int64.fetchAll(db, sql: "SELECT kind FROM attachment WHERE message_id = ? AND kind IN (0, 1)", arguments: [message])
    }

    /// Whether a message of this kind is hidden by its chat's Hide Media.
    nonisolated static func mediaKind(_ kind: Int64) -> Bool {
        switch StoredMessageKind(rawValue: kind) {
        case .card, .media, .file: true
        default: false
        }
    }

    /// A photo message's line ("2 Photos") is made here, in the reader's language, from its
    /// attachments' kinds (0 photo, 1 video): the stored title was written in the language Plain
    /// had when the message arrived, and is used only when the kinds are not known.
    private nonisolated static func previewText(
        kind: Int64, state: Int64, body: String?, cardTitle: String?, cardCaption: String?, cardURL: String?, mediaKinds: [Int64] = []
    ) -> String {
        if state == StoredMessageState.unsent.rawValue { return String(localized: "Message unsent") }
        switch StoredMessageKind(rawValue: kind) {
        case .text: return body ?? ""
        case .card: return body ?? cardTitle ?? cardCaption ?? cardURL.flatMap { URL(string: $0)?.host() } ?? String(localized: "Link")
        case .media:
            if let body { return body }
            if !mediaKinds.isEmpty { return mediaTitle(videos: mediaKinds.filter { $0 == 1 }.count, total: mediaKinds.count) }
            return cardTitle ?? String(localized: "Photo")
        case .file: return body ?? cardTitle.map { "📎 " + $0 } ?? String(localized: "File")
        case .undecryptable: return String(localized: "Message could not be decrypted")
        default: return String(localized: "Update Plain to see this message.")
        }
    }

    /// Undo Send: 2 minutes from the send (`unsendWindowMs`); a message the server never
    /// confirmed (still going up, or "Not Delivered" though it may have arrived) can be taken back
    /// for as long as a recipient takes an unsend (`unsendAcceptWindowMs`).
    nonisolated static func canUnsend(age: UInt64, confirmed: Bool) -> Bool {
        age <= MessagesRules.unsendWindowMs || (!confirmed && age <= MessagesRules.unsendAcceptWindowMs)
    }

    private nonisolated static func delivery(state: Int64, delivered: Bool, read: Bool, waiting: Bool) -> MessageItem.Delivery {
        switch StoredMessageState(rawValue: state) {
        case .queued: waiting ? .waitingForAccept : .sending
        case .failed: .failed
        default: read ? .read : delivered ? .delivered : .sent
        }
    }

    /// Reads and publishes every list; called after any change. It returns once a round that
    /// began after the call has ended.
    ///
    /// Rounds run one at a time, in one task (the pump). A read suspends, and so does the work
    /// between a read and its lists going out, so two rounds side by side could send the older
    /// read last: a photo just fetched, or a name just changed, stayed unseen until the next
    /// change (the cause of the profile photo tests' timeouts under load). Numbering the calls
    /// alone does not fix that: which data a call holds depends on when its read runs.
    ///
    /// Each call takes a number. The pump runs rounds while a call is not covered; a round
    /// covers every call made before it began, and its read starts after them. So the lists
    /// sent last are never older than the last call whose round could read (a round whose read
    /// fails sends nothing, and still ends the wait of the calls it covered: the next call
    /// publishes). A caller waits for at most the round under way and one more, never for calls
    /// that come after it. A call made from inside a round (a round's own work reaches back
    /// here, through the trust snapshot) only asks for another round and returns: waiting
    /// there would wait for itself. For the same reason a round's work must never await a
    /// detached task that calls this: that task does not carry the round's mark, so it would
    /// wait for a round that cannot start until the one awaiting it ends.
    func publishAll() async {
        guard !signOutQuarantined, let s = scope else { return }
        let key = s.key
        s.publishRequested &+= 1
        let mine = s.publishRequested
        // The pump runs if it does not: a task started during a round carries the round's mark
        // with it (`Task {}` inherits it) and may call this long after that round and the pump
        // ended. The mark only means "do not wait".
        if s.publishPump == nil {
            s.publishPump = Self.$bound.withValue(key) {
                LifecycleGateContext.$heldEngines.withValue([]) {
                    Task { await self.pumpPublishes() }
                }
            }
        }
        if PublishRound.inside { return }
        await withCheckedContinuation { s.publishWaiters.append((target: mine, done: $0)) }
    }

    /// The pump of `publishAll`: rounds, one after another, until every call is covered.
    private func pumpPublishes() async {
        while let s = scope, s.publishCovered < s.publishRequested {
            let target = s.publishRequested
            await PublishRound.$inside.withValue(true) { await publishOnce() }
            guard let s = scope else { return }
            s.publishCovered = target
            let ended = s.publishWaiters.filter { $0.target <= target }
            s.publishWaiters.removeAll { $0.target <= target }
            for waiter in ended { waiter.done.resume() }
        }
        scope?.publishPump = nil
    }

    /// One round of `publishAll`: one read transaction, then its lists.
    private func publishOnce() async {
        guard !signOutQuarantined, let s = scope, let startStore = s.store, let own = s.own else { return }
        if let hook = publishHook, await hook(.beforeRead) == false { return }
        guard s.live, !signOutQuarantined, let readStore = s.store, startStore.sameLease(readStore) else { return }
        let me = own.account.uuidString
        let attachments = attachmentsFolder()
        struct Lists: Sendable {
            var conversations: [ConversationSummary] = []
            var requests: [FriendRequest] = []
            var friends: [Friend] = []
            var blocked: Set<String> = []
            var unsent = 0
            /// Friends' photos as stored: account id and file name.
            var photos: [(account: String, file: String)] = []
            /// Changed contacts with an active conversation that has no waiting row yet.
            var keyRowMissing: Set<String> = []
            /// The quick reactions' row (`ReactionUses.quickRow`).
            var quickReactions: (revision: UInt64, rows: QuickReactions) = (0, .defaults)
        }
        let waits = waitsSQL()
        // Countdowns are read against server time, shown on this phone's clock (§14 G2).
        let serverNow = serverNowMs
        let wallNow = nowMs
        let ownAccount = own.account
        let lists = try? await readStore.read { db -> Lists in
            var out = Lists()
            // Chats that may have a running countdown: only those are folded for their row. The
            // longest a countdown can run is its length plus every +5 Min; a provisional own send
            // has no server time yet.
            let maxExtendMs = Int64(MessagesRules.countdownMaxExtensions) * Int64(MessagesRules.countdownExtendSeconds) * 1000
            let countdownChats = try Int64.fetchSet(
                db,
                sql: """
                    SELECT DISTINCT d.conversation_id FROM countdown d JOIN message m ON m.id = d.message_id
                    WHERE d.void = 0 AND m.state != ? AND (m.server_at IS NULL OR m.server_at + d.duration_s * 1000 + ? > ?)
                    """,
                arguments: [StoredMessageState.unsent.rawValue, maxExtendMs, Int64(clamping: serverNow)]
            )
            // Others' Read shows only while this account sends its own (plan §5, M18).
            let receiptsOn = try Self.readReceiptsOn(db)
            out.blocked = try String.fetchSet(db, sql: "SELECT account_id FROM block")
            out.quickReactions = try Self.quickReactions(in: db, nowMs: wallNow)
            out.unsent = Int(try db.int("SELECT count(*) FROM outbox WHERE kind = 0 AND state IN (0, 1, 2, 6)") ?? 0)
            out.photos = try Row.fetchAll(
                db,
                sql: "SELECT c.account_id, a.file_name FROM contact c JOIN attachment a ON a.id = c.avatar_attachment_id WHERE a.state = 2 AND a.file_name IS NOT NULL"
            ).map { (account: $0["account_id"], file: $0["file_name"]) }
            // Groups' photos, each under its own key (`ProfilePhotos.groupKey`: never a person's).
            // Only an accepted group this account is in: a request shows none until Accept (as
            // a stranger's own photo never shows in a request), and a group left or deleted
            // shows none. And only the picture the newest word names: every phone that holds
            // the same word shows the same thing. The one before it stays on screen only while
            // the new one is on its way; once that fails for good, the group shows none.
            out.photos += try Row.fetchAll(
                db,
                sql: """
                    SELECT c.server_id, a.file_name FROM conversation c JOIN attachment a ON a.id = c.avatar_attachment_id
                    WHERE c.kind = 1 AND c.state = 0 AND a.state = 2 AND a.file_name IS NOT NULL AND c.photo_hash IS NOT NULL
                      AND (a.file_name = 'avatar-' || lower(hex(c.photo_hash)) || '.jpg'
                           OR EXISTS (SELECT 1 FROM attachment p WHERE p.id = c.photo_pending_id AND p.state = 0))
                    """
            ).map { (account: ProfilePhotos.groupKey($0["server_id"]), file: $0["file_name"]) }
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT c.id, c.server_id, c.kind, c.state, c.title, c.unread_count, c.muted_until, c.last_activity_at, \(waits) AS outgoing_request,
                      c.cleared_seq AS cleared,
                      EXISTS (SELECT 1 FROM chat_delete x WHERE x.conversation = c.server_id) AS deleted_before,
                      c.pin_order, c.marked_unread, c.hides_media,
                      p.account_id AS peer_account, p.handle AS peer_handle, p.display_name AS peer_name, p.key_state AS peer_key_state,
                      b.account_id AS adder_account, b.handle AS adder_handle, b.display_name AS adder_name,
                      (SELECT m.role FROM member m JOIN contact s ON s.id = m.contact_id
                        WHERE m.conversation_id = c.id AND m.left_version IS NULL AND s.account_id = ?) AS my_role,
                      (SELECT group_concat(\(ShownName.sql(name: "n.display_name", handle: "n.handle")), ', ') FROM member m JOIN contact n ON n.id = m.contact_id
                        WHERE m.conversation_id = c.id AND m.left_version IS NULL AND n.account_id != ?) AS member_names,
                      d.body AS draft, d.mentions AS draft_mentions,
                      (SELECT count(*) FROM member m WHERE m.conversation_id = c.id AND m.left_version IS NULL) AS members,
                      (SELECT count(*) FROM outbox o WHERE o.conversation_id = c.id AND o.kind = 0 AND o.state = 0) AS waiting,
                      CASE WHEN c.kind = 1 THEN (SELECT count(*) FROM message u
                        WHERE u.conversation_id = c.id AND u.mentions_me = 1 AND u.counted = 1 AND u.state = 3 AND u.seq > c.read_seq) ELSE 0 END AS unread_mentions,
                      CASE WHEN c.state = 2 THEN (SELECT mc.actor_id = (SELECT self_contact_id FROM account WHERE id = 1) FROM membership_change mc
                        WHERE mc.conversation_id = c.id ORDER BY mc.version DESC, mc.seq DESC LIMIT 1) END AS self_acted_last,
                      m.id AS m_id, m.kind AS m_kind, m.state AS m_state, m.body AS m_body, m.card_title, m.card_caption, m.card_url, m.card_author,
                      m.card_data, m.delivered, m.read, m.client_id AS m_client, m.team AS m_team,
                      (SELECT CASE WHEN d.void = 0 THEN coalesce(d.line, 0) END FROM countdown d WHERE d.message_id = m.id) AS m_countdown_line,
                      a.account_id AS m_author
                    FROM conversation c
                    LEFT JOIN contact p ON p.id = c.peer_contact_id
                    LEFT JOIN contact b ON b.id = c.added_by_contact_id
                    LEFT JOIN draft d ON d.conversation_id = c.id
                    LEFT JOIN message m ON m.id = (SELECT id FROM message WHERE conversation_id = c.id AND kind != 3 ORDER BY sort_key DESC LIMIT 1)
                    LEFT JOIN contact a ON a.id = m.author_id
                    WHERE c.state IN (0, 1, 2, 4)
                    ORDER BY c.last_activity_at DESC, c.id DESC
                    """,
                arguments: [me, me]
            )
            // Members whose key change waits for Accept, by conversation (few: a scan of the
            // changed contacts only).
            var keyChanged = [Int64: [Friend]]()
            for r in try Row.fetchAll(
                db,
                sql: """
                    SELECT c.id, p.account_id, p.handle, p.display_name FROM contact p
                    JOIN conversation c ON c.state = 0 AND (c.peer_contact_id = p.id OR EXISTS (
                      SELECT 1 FROM member m WHERE m.conversation_id = c.id AND m.contact_id = p.id AND m.left_version IS NULL))
                    WHERE p.key_state = 2 AND p.account_id != ?
                    ORDER BY p.handle
                    """,
                arguments: [me]
            ) {
                let account: String = r["account_id"]
                keyChanged[r["id"], default: []].append(Friend(
                    id: account, handle: r["handle"] ?? "", name: r["display_name"], isBlocked: out.blocked.contains(account)
                ))
            }
            if !keyChanged.isEmpty {
                out.keyRowMissing = try String.fetchSet(
                    db,
                    sql: """
                        SELECT DISTINCT p.account_id FROM contact p
                        JOIN conversation c ON c.state = 0 AND (c.peer_contact_id = p.id OR EXISTS (
                          SELECT 1 FROM member m WHERE m.conversation_id = c.id AND m.contact_id = p.id AND m.left_version IS NULL))
                        WHERE p.key_state = 2 AND p.account_id != ? AND NOT EXISTS (
                          SELECT 1 FROM key_notice k WHERE k.conversation_id = c.id AND k.contact_id = p.id AND k.accepted_at IS NULL)
                        """,
                    arguments: [me]
                )
            }
            // Hidden marks, by chat (few: what the person hid by hand).
            var hiddenMarks = [String: Set<String>]()
            for r in try Row.fetchAll(db, sql: "SELECT conversation, message FROM hidden_mark") {
                hiddenMarks[r["conversation"], default: []].insert(r["message"])
            }
            var seenFriends = Set<String>()
            // The other members of DMs that are requests, either way: not friends yet.
            var asking = Set<String>()
            for r in rows {
                let id: String = r["server_id"]
                let state = StoredConversationState(rawValue: r["state"]) ?? .active
                let peerAccount: String? = r["peer_account"]
                var peer: Friend?
                if let peerAccount {
                    peer = Friend(
                        id: peerAccount, handle: r["peer_handle"] ?? "", name: r["peer_name"], conversationID: id,
                        isBlocked: out.blocked.contains(peerAccount)
                    )
                }
                let hasMessage = (r["m_kind"] as Int64?) != nil
                let hidesMedia = (r["hides_media"] as Int64) == 1
                let lastClient = ID16(blob: r["m_client"] as Data?)?.uuidString
                let lastMarked = lastClient.map { hiddenMarks[id]?.contains($0) ?? false } ?? false
                let lastUnsent = (r["m_state"] as Int64?) == StoredMessageState.unsent.rawValue
                var preview: String?
                let previewIsHidden = hasMessage && !lastUnsent && (lastMarked || (hidesMedia && Self.mediaKind(r["m_kind"])))
                if previewIsHidden {
                    let kinds = try Int64.fetchAll(db, sql: "SELECT kind FROM attachment WHERE message_id = ? AND kind IN (0, 1)", arguments: [r["m_id"] as Int64])
                    preview = Self.hiddenText(kind: r["m_kind"], marked: lastMarked, attachments: kinds)
                } else if hasMessage {
                    // A countdown's words without the line old builds read (§14 G10).
                    let shownBody = (r["m_body"] as String?).map { body in
                        (r["m_countdown_line"] as Int64?).map { CountdownBody.display(body, line: $0 == 0 ? nil : Int($0)) } ?? body
                    }
                    preview = Self.previewText(
                        kind: r["m_kind"], state: r["m_state"], body: shownBody, cardTitle: r["card_title"], cardCaption: r["card_caption"], cardURL: r["card_url"],
                        mediaKinds: try Self.mediaKinds(kind: r["m_kind"], body: shownBody, message: r["m_id"], in: db)
                    )
                }
                let own = (r["m_author"] as String?) == me
                let waiting = (r["waiting"] as Int64) > 0 || (r["outgoing_request"] as Int64) == 1
                let isGroup = (r["kind"] as Int64) == 1
                if state == .request {
                    // A group request is from the person who added this account.
                    var from = peer
                    if isGroup, let adder: String = r["adder_account"] {
                        from = Friend(id: adder, handle: r["adder_handle"] ?? "", name: r["adder_name"], isBlocked: out.blocked.contains(adder))
                    }
                    // A request from a blocked account is not shown (the server holds its rows too).
                    guard let from, !from.isBlocked else { continue }
                    var request = FriendRequest(
                        id: id, direction: .incoming, from: from, preview: preview, receivedAt: Self.date(r["last_activity_at"]), isGroup: isGroup,
                        groupTitle: isGroup ? (r["title"] as String?) : nil
                    )
                    // A link's card shows as a card, its picture with it once fetched (owner,
                    // 2026-12-07: a request's card shows its picture before the accept).
                    // A DM's only: its one message is the request's, while a group invite's
                    // latest message is anyone's in the group, and stays a line of text.
                    if !isGroup, (r["m_kind"] as Int64?) == StoredMessageKind.card.rawValue, (r["m_state"] as Int64?) != StoredMessageState.unsent.rawValue,
                       let messageID = r["m_id"] as Int64?, let url = (r["card_url"] as String?).flatMap(URL.init(string:)) {
                        let extras = (r["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredCardData.self, from: $0) }
                        let file = try Row.fetchOne(db, sql: "SELECT file_name, state FROM attachment WHERE kind = 2 AND message_id = ?", arguments: [messageID])
                        let fileState = file?["state"] as Int64?
                        request.card = MessageCard(
                            url: url, title: r["card_title"], caption: r["card_caption"], authorName: r["card_author"], handle: extras?.handle,
                            isVideo: extras?.video ?? false, durationSeconds: extras?.durationMs.map { Int($0 / 1000) },
                            imageAspect: extras?.imageAspect, imageThumb: extras?.thumb,
                            imageFile: fileState == 2 ? (file?["file_name"] as String?).flatMap { attachments?.appending(path: $0) } : nil,
                            imageUnavailable: fileState == 3 || fileState == 4
                        )
                        request.text = r["m_body"]
                    }
                    out.requests.append(request)
                    if !isGroup { asking.insert(from.id) }
                    continue
                }
                let title: String
                if isGroup {
                    // A group without a name shows its members.
                    title = (r["title"] as String?) ?? (r["member_names"] as String?) ?? String(localized: "Group")
                } else {
                    title = peer?.shownName ?? ""
                }
                let muted: Int64? = r["muted_until"]
                var summary = ConversationSummary(
                    id: id, kind: isGroup ? .group : .dm, title: title, peer: peer, memberCount: Int(r["members"] as Int64), preview: preview,
                    previewIsOwn: own,
                    previewDelivery: own && hasMessage
                        ? Self.delivery(state: r["m_state"], delivered: (r["delivered"] as Int64?) == 1, read: receiptsOn && (r["read"] as Int64?) == 1, waiting: waiting)
                        : nil,
                    lastActivity: Self.date(r["last_activity_at"]), unreadCount: Int(r["unread_count"] as Int64),
                    draft: (r["draft"] as String?).flatMap { $0.isEmpty ? nil : $0 },
                    mutedUntil: muted.map { $0 == Int64.max ? Date.distantFuture : Self.date($0) }, isWaitingForAccept: waiting
                )
                summary.hidesMedia = hidesMedia
                summary.previewMessageID = lastClient
                summary.previewIsHidden = previewIsHidden
                // Deleted before, here or by another phone of the account (the account's record of
                // the delete reaches a phone that never held the chat: lead, 2026-12-16).
                summary.wasCleared = (r["cleared"] as Int64? ?? 0) > 0 || (r["deleted_before"] as Int64? ?? 0) == 1
                // Plain Team's mark on the last message (stored for its account only): its kind.
                if hasMessage, !own, !lastUnsent, !previewIsHidden, let team = r["m_team"] as String? {
                    summary.previewTeamKind = (try? JSONDecoder().decode(TeamMark.self, from: Data(team.utf8)))?.kind
                }
                summary.hiddenMessageIDs = hiddenMarks[id] ?? []
                summary.isReadOnly = state == .left || state == .unverifiable
                if state == .unverifiable {
                    summary.readOnlyReason = .unverifiable
                } else if state == .left {
                    // Out of the group by this account's own leave (from another of its devices),
                    // or by an admin's remove: the last change's actor says which.
                    summary.readOnlyReason = (r["self_acted_last"] as Int64?) == 1 ? .left : .removed
                }
                summary.isAdmin = isGroup && (r["my_role"] as Int64?) == 1
                summary.pinOrder = (r["pin_order"] as Int64?).map(Int.init)
                summary.isPinned = summary.pinOrder != nil
                summary.isMarkedUnread = (r["marked_unread"] as Int64) == 1
                summary.unreadMentions = Int(r["unread_mentions"] as Int64)
                if let draft = r["draft"] as String?, !draft.isEmpty {
                    summary.draftMentions = StoredMentions.ranges(r["draft_mentions"], for: draft).map {
                        OutgoingMention(accountID: $0.account.uuidString, range: $0.nsRange)
                    }
                }
                summary.keyChanged = keyChanged[r["id"]] ?? []
                let row: Int64 = r["id"]
                if countdownChats.contains(row) {
                    summary.runningCountdown = try Self.runningCountdown(
                        conversationRow: row, me: ownAccount, serverNowMs: serverNow, wallNowMs: wallNow, in: db
                    )
                }
                out.conversations.append(summary)
                if waiting, let peer, !isGroup {
                    asking.insert(peer.id)
                    out.requests.append(FriendRequest(
                        id: id, direction: .outgoing, from: peer, preview: own ? preview : nil, receivedAt: Self.date(r["last_activity_at"])
                    ))
                } else if let peer, !isGroup, state == .active, seenFriends.insert(peer.id).inserted {
                    out.friends.append(peer)
                }
            }
            out.requests.sort { a, b in
                a.direction != b.direction ? a.direction == .incoming : a.receivedAt > b.receivedAt
            }
            // The account's friends with no active DM here (a chat deleted, here or on another
            // phone; a new phone): still friends (api §8 "Friends"), with no chat to open.
            for f in try Row.fetchAll(
                db,
                sql: """
                    SELECT f.account_id, f.handle, k.handle AS known_handle, k.display_name FROM friend f
                    LEFT JOIN contact k ON k.account_id = f.account_id
                    WHERE k.state IS NULL OR k.state != 3
                    """
            ) {
                let account: String = f["account_id"]
                guard account != me, !asking.contains(account), seenFriends.insert(account).inserted else { continue }
                let known: String? = f["known_handle"]
                out.friends.append(Friend(
                    id: account, handle: known.flatMap { $0.isEmpty ? nil : $0 } ?? f["handle"], name: f["display_name"],
                    isBlocked: out.blocked.contains(account)
                ))
            }
            out.friends.sort { $0.handle < $1.handle }
            return out
        }
        guard let lists else { return }
        if let hook = publishHook { _ = await hook(.afterRead) }
        // A waiting key change has its Accept row wherever it is shown (cheap: only while one waits).
        await reconcileKeyNotices(lists.keyRowMissing)
        // The extension's snapshot first: once the list says a chat hides more and its delivered
        // rows go, a push the extension starts reads that already (Codex code round 6).
        await writeTrustSnapshotIfNeeded()
        // Signed out meanwhile: nothing of that account goes out.
        guard s.live, !signOutQuarantined, startStore.sameLease(s.store) else { return }
        emit(.conversations(lists.conversations))
        emit(.requests(lists.requests))
        emit(.friends(lists.friends))
        emit(.blocked(lists.blocked))
        emit(.unsentCount(lists.unsent))
        emitQuickReactions(lists.quickReactions, in: s)
        publishPhotos(friends: lists.photos)
        if let key = s.trust[own.account]?.pinnedKey { emit(.codeFingerprint(SafetyNumber.codeFingerprint(accountKey: key))) }
    }

    func messages(conversationID: String, limit: Int) async -> (items: [MessageItem], hasEarlier: Bool, latestSeq: Int64, newestPage: String?) {
        await withSession(orElse: ([], false, 0, nil)) {
            await loadMessages(conversationID: conversationID, limit: limit)
        }
    }

    private func loadMessages(conversationID: String, limit: Int) async -> (items: [MessageItem], hasEarlier: Bool, latestSeq: Int64, newestPage: String?) {
        guard let store, let own else { return ([], false, 0, nil) }
        let pageSize = MessagesThread.pageSize
        let me = own.account.uuidString
        let ownDevice = own.device
        let accountTag = CountdownAccountTag.make(account: own.account, readingFrom: config.secrets)
        let journalEntries: [CountdownJournalEntry]
        if countdownWorkLive, let accountTag, !accountTag.isEmpty, let journal = countdownIntakeJournal {
            let loaded = try? await journal.entries(for: accountTag)
            journalEntries = loaded ?? []
        } else {
            journalEntries = []
        }
        let now = nowMs
        // Countdowns read against server time, shown on this phone's clock (chat-timer-plan §14 G2).
        let serverNow = serverNowMs
        let sampledNow = sampledServerNowMs
        let wallNow = now
        // HTTP `Date` headers have whole-second resolution, so an in-sync clock naturally differs by
        // up to ~1 s between responses. Apply the wall-clock shift only when server and wall clocks
        // genuinely diverge (beyond `CountdownChoices.dueWindowMs`, §13.4's 2 s tolerance) so a
        // countdown's displayed end never jitters on every response.
        let skewMs: UInt64 = serverNow >= wallNow ? serverNow - wallNow : wallNow - serverNow
        let shift: Bool = skewMs > CountdownChoices.dueWindowMs
        let wall: @Sendable (UInt64) -> UInt64 = { serverMs in
            guard shift else { return serverMs }
            if serverMs >= serverNow { return wallNow + (serverMs - serverNow) }
            return wallNow - min(wallNow, serverNow - serverMs)
        }
        let attachments = attachmentsFolder()
        let waits = waitsSQL()
        let page = try? await store.read { db -> (items: [MessageItem], hasEarlier: Bool, latestSeq: Int64, newestPage: String?) in
            guard let conversation = try Row.fetchOne(
                db,
                sql: """
                    SELECT c.id, c.kind, c.state, \(waits) AS outgoing_request, max(c.ingest_seq, c.last_seq) AS ingest_seq, c.cleared_seq, c.hides_media,
                      EXISTS (SELECT 1 FROM block b JOIN contact p ON p.account_id = b.account_id WHERE p.id = c.peer_contact_id) AS peer_blocked
                    FROM conversation c WHERE c.server_id = ?
                    """,
                arguments: [conversationID]
            ) else { return ([], false, 0, nil) }
            // Comment mentions (design §2.1, rule c): a card is a mention card only in an
            // accepted DM, not a request either way, whose peer is not blocked.
            let mentionCards = CommentMentionRules.isMentionCard(
                isDM: (conversation["kind"] as Int64) == 0, isAccepted: (conversation["state"] as Int64) == StoredConversationState.active.rawValue,
                isRequest: (conversation["outgoing_request"] as Int64) == 1, senderBlocked: (conversation["peer_blocked"] as Int64) == 1
            )
            let namesRemoved = mentionCards ? try String.fetchSet(db, sql: "SELECT comment_id FROM comment_mention_removed") : []
            let latest: Int64 = conversation["ingest_seq"]
            let hidesMedia = (conversation["hides_media"] as Int64) == 1
            let hiddenMarks = try String.fetchSet(db, sql: "SELECT message FROM hidden_mark WHERE conversation = ?", arguments: [conversationID])
            let receiptsOn = try Self.readReceiptsOn(db)
            let conversationRow: Int64 = conversation["id"]
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT m.id, m.client_id, m.seq, m.sort_key, m.sent_at, m.kind, m.state, m.body, m.card_url, m.card_title, m.card_caption, m.card_author,
                      m.card_data, m.edit_count, m.delivered, m.read, m.reply_to_id, m.reply_to_client_id, m.mentions, m.membership_version, m.author_id, m.team,
                      a.account_id, a.handle, a.display_name,
                      (SELECT o.state FROM outbox o WHERE o.message_id = m.id AND o.kind = 0) AS outbox_state
                    FROM message m JOIN contact a ON a.id = m.author_id
                    WHERE m.conversation_id = ? AND NOT (m.kind = ? AND instr(CAST(m.card_data AS TEXT), '"repeated":true') > 0)
                    ORDER BY m.sort_key DESC LIMIT ?
                    """,
                arguments: [conversationRow, StoredMessageKind.system.rawValue, limit + 1]
            )
            let hasEarlier = rows.count > limit
            let window = rows.prefix(limit).reversed()
            let ids = window.map { $0["id"] as Int64 }
            // A group's joins and leaves, from its stored membership changes (their `seq` is the
            // conversation's): the ones inside the window, after this account came in.
            var notices: [(sortKey: Int64, item: MessageItem)] = []
            if (conversation["kind"] as Int64) == 1 {
                let from = hasEarlier ? (window.first?["seq"] as Int64?) ?? Int64.max : 0
                notices = try Self.membershipNotices(
                    conversationRow: conversationRow, conversationID: conversationID, own: own.account, from: max(from, conversation["cleared_seq"] as Int64 + 1),
                    in: db
                )
            }
            // This device's key change rows inside the window ("Ana's identity changed.").
            let keyFrom = hasEarlier ? (window.first?["sort_key"] as Int64?) ?? Int64.max : Int64.min
            let keyNotices = try Self.keyNotices(conversationRow: conversationRow, conversationID: conversationID, from: keyFrom, in: db)
            if !keyNotices.isEmpty {
                // After a membership change at the same place: the key change was noticed later.
                notices = (notices.map { ($0, 0) } + keyNotices.map { ($0, 1) })
                    .sorted { ($0.0.sortKey, $0.1) < ($1.0.sortKey, $1.1) }.map { $0.0 }
            }
            guard !ids.isEmpty || !notices.isEmpty else { return ([], false, latest, nil) }
            let marks = ids.map { _ in "?" }.joined(separator: ",")
            let idArguments = StatementArguments(ids)

            var reactions = [Int64: [(emoji: String, account: String)]]()
            for r in try Row.fetchAll(
                db, sql: "SELECT r.message_id, r.emoji, c.account_id FROM reaction r JOIN contact c ON c.id = r.reactor_id WHERE r.emoji IS NOT NULL AND r.message_id IN (\(marks)) AND c.account_id NOT IN (SELECT account_id FROM block) ORDER BY r.sent_at, r.reactor_id",
                arguments: idArguments
            ) {
                reactions[r["message_id"], default: []].append((r["emoji"], r["account_id"]))
            }
            var edits = [Int64: [String]]()
            for r in try Row.fetchAll(
                db, sql: "SELECT message_id, body FROM message_edit WHERE message_id IN (\(marks)) ORDER BY message_id, edit_index", arguments: idArguments
            ) {
                if let body: String = r["body"] { edits[r["message_id"], default: []].append(body) }
            }
            var leftOut = [Int64: [String]]()
            for r in try Row.fetchAll(
                db,
                sql: """
                    SELECT x.message_id, \(ShownName.sql(name: "c.display_name", handle: "c.handle")) AS shown FROM message_exclusion x
                    JOIN contact c ON c.id = x.contact_id WHERE x.delivered = 0 AND x.message_id IN (\(marks)) ORDER BY shown
                    """,
                arguments: idArguments
            ) {
                if let shown: String = r["shown"] { leftOut[r["message_id"], default: []].append(shown) }
            }
            let media = try Self.attachments(of: ids, directory: attachments, in: db)
            // Countdowns on this page (chat-timer-plan §13): the fold for each, and who the people are.
            let countdowns = try Self.readCountdowns(
                ids,
                conversationRow: conversationRow,
                me: me,
                ownDevice: ownDevice,
                accountTag: accountTag,
                journalEntries: journalEntries,
                serverNowMs: sampledNow,
                wallNowMs: wallNow,
                in: db
            )
            // Change messages (+5, cancel) on this page: drawn as a line only when their countdown's
            // fold accepted them (§13.1); any other stays the reply it is.
            var changes = [Int64: CountdownChange]()
            let changeRows = try Row.fetchAll(
                db,
                sql: """
                    SELECT m.id, m.seq, e.kind, (SELECT t.id FROM message t JOIN contact ta ON ta.id = t.author_id
                      WHERE t.conversation_id = m.conversation_id AND ta.account_id = e.target_sender AND t.client_id = e.target_client) AS target
                    FROM message m JOIN contact a ON a.id = m.author_id
                    JOIN countdown_event e ON e.account = a.account_id AND e.client_id = m.client_id
                    WHERE m.id IN (\(marks)) AND e.kind IN (1, 2) AND m.seq IS NOT NULL
                    """,
                arguments: idArguments
            )
            if !changeRows.isEmpty {
                let targets = try Self.readCountdowns(changeRows.compactMap { $0["target"] as Int64? }, conversationRow: conversationRow, me: me, in: db)
                for r in changeRows {
                    guard let target = r["target"] as Int64?, let state = targets[target]?.state,
                          state.acceptedChanges.contains(UInt64(r["seq"] as Int64)) else { continue }
                    changes[r["id"]] = (r["kind"] as Int64) == StoredCountdownEvent.extend.rawValue ? .extend : .cancel
                }
            }
            var countdownPeople = [String: MessageItem.Sender]()
            var countdownMembers = Set<String>()
            if !countdowns.isEmpty {
                (countdownPeople, countdownMembers) = try Self.countdownPeople(conversationRow: conversationRow, me: me, in: db)
            }
            var files = [Int64: (name: String?, state: Int64)]()
            for r in try Row.fetchAll(
                db, sql: "SELECT message_id, file_name, state FROM attachment WHERE kind = 2 AND message_id IN (\(marks))", arguments: idArguments
            ) {
                files[r["message_id"]] = (r["file_name"], r["state"])
            }
            // Quotes: the targets that are still here.
            let replyIDs = window.compactMap { $0["reply_to_id"] as Int64? }
            var quotes = [Int64: MessageItem.ReplyQuote]()
            if !replyIDs.isEmpty {
                for r in try Row.fetchAll(
                    db,
                    sql: """
                        SELECT m.id, m.client_id, m.state, m.kind, m.body, m.card_title, m.card_caption, m.card_url, a.account_id, a.handle, a.display_name,
                          (SELECT d.line FROM countdown d WHERE d.message_id = m.id AND d.void = 0) AS countdown_line
                        FROM message m JOIN contact a ON a.id = m.author_id WHERE m.id IN (\(replyIDs.map { _ in "?" }.joined(separator: ",")))
                        """,
                    arguments: StatementArguments(replyIDs)
                ) {
                    guard let client = ID16(blob: r["client_id"] as Data) else { continue }
                    let account: String = r["account_id"]
                    let unsent = (r["state"] as Int64) == StoredMessageState.unsent.rawValue
                    let hidden = !unsent && (hiddenMarks.contains(client.uuidString) || (hidesMedia && Self.mediaKind(r["kind"])))
                    quotes[r["id"]] = MessageItem.ReplyQuote(
                        messageID: client.uuidString,
                        sender: .init(accountID: account, handle: r["handle"], name: r["display_name"], isMe: account == me),
                        text: unsent ? nil : Self.previewText(
                            kind: r["kind"], state: r["state"],
                            // A countdown's words without the line old builds read (chat-timer-plan §14 T21).
                            body: (r["body"] as String?).map { CountdownBody.display($0, line: (r["countdown_line"] as Int64?).map { Int($0) }) },
                            cardTitle: r["card_title"], cardCaption: r["card_caption"], cardURL: r["card_url"],
                            mediaKinds: try Self.mediaKinds(kind: r["kind"], body: r["body"], message: r["id"], in: db)
                        ),
                        isHidden: hidden
                    )
                }
            }

            let waiting = (conversation["outgoing_request"] as Int64) == 1
            var items = [MessageItem]()
            items.reserveCapacity(ids.count)
            // Where a face can stand: a message that left, with its place (group-seen). An unsent
            // or unsupported message holds its place with no face (`item` nil).
            var places: [(seq: Int64, item: Int?)] = []
            var sortKeys = [Int64]()
            sortKeys.reserveCapacity(ids.count)
            // Someone changing the group's photo several times in a row is one line, the last:
            // a photo line directly followed by the same person's next one is left out.
            var coalesced = Set<Int64>()
            var lastPhotoLine: (id: Int64, account: String, sortKey: Int64)?
            for r in window {
                let photoLine = (r["kind"] as Int64) == StoredMessageKind.system.rawValue
                    && (r["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredNotice.self, from: $0) }?.photo != nil
                let sortKey: Int64 = r["sort_key"]
                // Directly: with nothing between them, a join, a leave or a key change included.
                if photoLine, let last = lastPhotoLine, last.account == (r["account_id"] as String),
                   !notices.contains(where: { $0.sortKey >= last.sortKey && $0.sortKey < sortKey }) {
                    coalesced.insert(last.id)
                }
                lastPhotoLine = photoLine ? (r["id"], r["account_id"], sortKey) : nil
            }
            for r in window {
                guard let client = ID16(blob: r["client_id"] as Data) else { continue }
                let rowID: Int64 = r["id"]
                if coalesced.contains(rowID) { continue }
                let account: String = r["account_id"]
                let isMe = account == me
                let state = StoredMessageState(rawValue: r["state"]) ?? .received
                let kind = StoredMessageKind(rawValue: r["kind"]) ?? .unsupported
                let sentAt = UInt64(r["sent_at"] as Int64)
                let body: String? = r["body"]
                let content: MessageItem.Content
                if state == .unsent {
                    content = .unsent
                } else {
                    switch kind {
                    case .system:
                        let notice = (r["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredNotice.self, from: $0) }
                        // The same name again: no line.
                        if notice?.repeated == true { continue }
                        if let renamed = notice?.renamed {
                            content = .notice(.renamed(renamed.isEmpty ? nil : renamed))
                        } else if let photo = notice?.photo {
                            content = .notice(.photoChanged(removed: photo.isEmpty))
                        } else {
                            content = .unsupported
                        }
                    case .text: content = .text(CountdownBody.display(body ?? "", line: countdowns[rowID]?.line))
                    case .card:
                        let extras = (r["card_data"] as Data?).flatMap { try? JSONDecoder().decode(StoredCardData.self, from: $0) }
                        let file = files[rowID]
                        guard let url = (r["card_url"] as String?).flatMap(URL.init(string:)) else {
                            content = .unsupported
                            break
                        }
                        var card = MessageCard(
                            url: url, title: r["card_title"], caption: r["card_caption"], authorName: r["card_author"], handle: extras?.handle,
                            isVideo: extras?.video ?? false, durationSeconds: extras?.durationMs.map { Int($0 / 1000) },
                            imageAspect: extras?.imageAspect, imageThumb: extras?.thumb,
                            imageFile: file.flatMap { f in f.state == 2 ? f.name.flatMap { attachments?.appending(path: $0) } : nil },
                            imageUnavailable: file.map { $0.state == 3 || $0.state == 4 } ?? false
                        )
                        if mentionCards, let target = CommentMentionRules.target(url: url.absoluteString, mention: extras?.cardMention) {
                            card.commentMention = CommentMentionCard(
                                page: target.page, nameRemoved: namesRemoved.contains(target.comment.uuidString.lowercased())
                            )
                        }
                        content = .card(card, text: body.map { CountdownBody.display($0, line: countdowns[rowID]?.line) })
                    case .media:
                        let items = media[rowID] ?? []
                        content = items.isEmpty ? .unsupported : .media(items, text: body)
                    case .file:
                        if let file = media[rowID]?.first { content = .file(file, text: body) } else { content = .unsupported }
                    case .undecryptable: content = .unreadable
                    default: content = .unsupported
                    }
                }
                var grouped = [MessageItem.Reaction]()
                for reaction in reactions[rowID] ?? [] {
                    if let i = grouped.firstIndex(where: { $0.emoji == reaction.emoji }) {
                        grouped[i].count += 1
                        grouped[i].senders.append(reaction.account)
                        grouped[i].includesMe = grouped[i].includesMe || reaction.account == me
                    } else {
                        grouped.append(.init(emoji: reaction.emoji, count: 1, includesMe: reaction.account == me, senders: [reaction.account]))
                    }
                }
                if case .notice = content {
                    items.append(MessageItem(
                        id: client.uuidString, conversationID: conversationID,
                        sender: .init(accountID: account, handle: r["handle"], name: r["display_name"], isMe: isMe), sentAt: Self.date(Int64(sentAt)),
                        content: content
                    ))
                    sortKeys.append(r["sort_key"])
                    continue
                }
                let editCount = Int(r["edit_count"] as Int64)
                let held = (r["outbox_state"] as Int64?) == StoredOutboxState.waiting.rawValue
                var reply = (r["reply_to_id"] as Int64?).flatMap { quotes[$0] }
                if reply == nil, let target = ID16(blob: r["reply_to_client_id"] as Data?) {
                    // "Original message not available".
                    reply = MessageItem.ReplyQuote(messageID: target.uuidString, sender: nil, text: nil)
                }
                items.append(MessageItem(
                    id: client.uuidString, conversationID: conversationID,
                    sender: .init(accountID: account, handle: r["handle"], name: r["display_name"], isMe: isMe),
                    sentAt: Self.date(Int64(sentAt)), content: content, reply: reply, reactions: grouped,
                    delivery: isMe
                        ? Self.delivery(
                            state: state.rawValue, delivered: (r["delivered"] as Int64) == 1, read: receiptsOn && (r["read"] as Int64) == 1,
                            waiting: held || (waiting && state == .queued)
                        )
                        : nil,
                    notDeliveredTo: isMe ? leftOut[rowID] ?? [] : [],
                    editCount: editCount, editHistory: (edits[rowID] ?? []).map { CountdownBody.display($0, line: countdowns[rowID]?.line) },
                    canEdit: isMe && (kind == .text || ((kind == .media || kind == .file) && !(body ?? "").isEmpty))
                        && (state == .sent || state == .queued) && editCount < MessagesRules.maxEdits
                        && now - min(now, sentAt) <= MessagesRules.editWindowMs,
                    canUnsend: isMe && state != .unsent && Self.canUnsend(age: now - min(now, sentAt), confirmed: (r["seq"] as Int64?) != nil)
                ))
                items[items.count - 1].isHidden = state != .unsent && hiddenMarks.contains(client.uuidString)
                if state != .unsent { items[items.count - 1].countdownChange = changes[rowID] }
                if state != .unsent, let read = countdowns[rowID] {
                    let countdown = Self.countdownItem(
                        read, me: me, now: serverNow, sampledNow: sampledNow, wall: wall, people: countdownPeople, members: countdownMembers
                    )
                    items[items.count - 1].countdown = countdown
                    if let countdown {
                        items[items.count - 1].reactions = Self.withPendingAnswer(items[items.count - 1].reactions, of: countdown, me: me)
                    }
                }
                // An unsent message keeps no mark: its notice is never Plain Team's words again.
                if !isMe, state != .unsent, let team = (r["team"] as String?).flatMap({ try? JSONDecoder().decode(TeamMark.self, from: Data($0.utf8)) }) {
                    items[items.count - 1].team = team
                }
                if state != .unsent, r["mentions"] as String? != nil {
                    items[items.count - 1].mentions = try Self.mentionSpans(
                        stored: r["mentions"], text: body, author: r["author_id"], conversationRow: conversationRow, version: r["membership_version"], in: db
                    ).map { m in
                        var m = m
                        m.isMe = m.accountID == me
                        return m
                    }
                }
                // A bubble takes faces; "Message unsent" and "Update Plain to see this message." are
                // lines, and a face whose place is one of them shows nowhere: it never steps back
                // onto an older message.
                if let seq = r["seq"] as Int64? {
                    switch content {
                    case .notice: break
                    case .unsent, .unsupported: places.append((seq, nil))
                    default: places.append((seq, items.count - 1))
                    }
                }
                sortKeys.append(r["sort_key"])
            }
            // Where one page would begin: the first message at or after the page's oldest stored
            // row (a run of photo changes counts its rows; joins, leaves and key changes count
            // none, and those before it are left to the read). Only when there is more than a page.
            var newestPage: String?
            let pageRows = min(limit, pageSize)
            if pageRows > 0, rows.count > pageRows {
                let boundary: Int64 = rows[pageRows - 1]["sort_key"]
                if let first = sortKeys.firstIndex(where: { $0 >= boundary }) { newestPage = items[first].id }
            }
            // A group's faces: each member under the last message they read (group-seen). Read
            // Receipts off: nobody's (protocol §9B).
            if (conversation["kind"] as Int64) == 1, receiptsOn, !places.isEmpty {
                try Self.placeFaces(conversationRow: conversationRow, me: me, places: places, items: &items, in: db)
            }
            // The notices take their place among the messages by `seq`.
            if !notices.isEmpty {
                var merged = [MessageItem]()
                merged.reserveCapacity(items.count + notices.count)
                var n = 0
                for (i, item) in items.enumerated() {
                    while n < notices.count, notices[n].sortKey < sortKeys[i] {
                        merged.append(notices[n].item)
                        n += 1
                    }
                    merged.append(item)
                }
                merged += notices[n...].map(\.item)
                items = merged
            }
            return (items, hasEarlier, latest, newestPage)
        }
        return page ?? ([], false, 0, nil)
    }

    /// The user's answer as their reaction from the tap on (answers-as-reactions): an answer still
    /// waiting in the countdown runner's journal (a held clock, a read gate) has no reaction row
    /// yet, so its emoji stands in for the stored one until it drains: the chip is there at once
    /// and the capsules hand over to it. Only on someone else's countdown that runs.
    nonisolated static func withPendingAnswer(_ reactions: [MessageItem.Reaction], of countdown: MessageCountdown, me: String) -> [MessageItem.Reaction] {
        guard !countdown.isMine, countdown.phase == .running else { return reactions }
        let stored = reactions.first { $0.includesMe }?.emoji
        let wanted = countdown.myAnswer?.emoji
        // A stored answer emoji while the user's answer is none: taken back, on its way.
        let answerEmoji = Set(CountdownAnswer.allCases.map(\.emoji))
        guard stored != wanted, wanted != nil || stored.map(answerEmoji.contains) == true else { return reactions }
        let meID = me.lowercased()
        var out = reactions
        if let stored, let i = out.firstIndex(where: { $0.emoji == stored }) {
            out[i].count -= 1
            out[i].includesMe = false
            out[i].senders.removeAll { $0.lowercased() == meID }
            if out[i].count <= 0 { out.remove(at: i) }
        }
        guard let wanted else { return out }
        if let i = out.firstIndex(where: { $0.emoji == wanted }) {
            out[i].count += 1
            out[i].includesMe = true
            out[i].senders.append(meID)
        } else {
            out.append(.init(emoji: wanted, count: 1, includesMe: true, senders: [meID]))
        }
        return out
    }

    /// Puts each member's face under the last message in `places` (ascending `seq`) at or before
    /// their read position: the higher of what their receipts said (`read_seq`) and the newest
    /// message they wrote (writing it, they read up to it). Read from the
    /// messages here, so a message from the queue, the log, a snapshot or an unsent place counts
    /// the same on every phone. A position before the window (earlier pages) shows nothing here;
    /// one at the member's own message shows nothing either (their bubble says it). Not this
    /// account, nobody who left, nobody it blocked.
    nonisolated static func placeFaces(
        conversationRow: Int64, me: String, places: [(seq: Int64, item: Int?)], items: inout [MessageItem], in db: Database
    ) throws {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT c.account_id, c.handle, c.display_name, max(m.read_seq, coalesce((
                  SELECT max(w.seq) FROM message w WHERE w.conversation_id = m.conversation_id AND w.author_id = m.contact_id AND w.kind != 3
                ), 0)) AS position
                FROM member m JOIN contact c ON c.id = m.contact_id
                WHERE m.conversation_id = ? AND m.left_version IS NULL AND c.account_id != ?
                  AND c.account_id NOT IN (SELECT account_id FROM block)
                """,
            arguments: [conversationRow, me]
        )
        var faces: [Int: [MessageItem.Sender]] = [:]
        for r in rows {
            let position: Int64 = r["position"]
            guard position > 0 else { continue }
            // The last place at or before the position.
            var low = 0, high = places.count
            while low < high {
                let mid = (low + high) / 2
                if places[mid].seq <= position { low = mid + 1 } else { high = mid }
            }
            // Before the first place: further back than this page holds, or before anything here.
            guard low > 0, let index = places[low - 1].item else { continue }
            let account: String = r["account_id"]
            guard items[index].sender.accountID != account else { continue }
            faces[index, default: []].append(.init(accountID: account, handle: r["handle"], name: r["display_name"], isMe: false))
        }
        for (index, people) in faces {
            items[index].seenBy = people.sorted { a, b in
                let order = a.shownName.localizedStandardCompare(b.shownName)
                return order == .orderedSame ? a.accountID < b.accountID : order == .orderedAscending
            }
        }
    }

    /// The key change rows of a conversation with `sort_key` at or above `from`, oldest first.
    /// A row waits for Accept while it is the newest of its person's and their contact is still
    /// `changed`; any other is settled.
    nonisolated static func keyNotices(
        conversationRow: Int64, conversationID: String, from: Int64, in db: Database
    ) throws -> [(sortKey: Int64, item: MessageItem)] {
        let rows = try Row.fetchAll(
            db,
            sql: """
                SELECT k.id, k.sort_key, k.at, k.devices, k.quiet, k.accepted_at, c.account_id, c.handle, c.display_name, c.key_state,
                  CASE WHEN k.accepted_at IS NULL AND c.key_state = 2 THEN coalesce(c.candidate_list, c.device_list) END AS change,
                  (SELECT max(n.id) FROM key_notice n WHERE n.conversation_id = k.conversation_id AND n.contact_id = k.contact_id) AS newest
                FROM key_notice k JOIN contact c ON c.id = k.contact_id
                WHERE k.conversation_id = ? AND k.sort_key >= ? ORDER BY k.sort_key, k.id
                """,
            arguments: [conversationRow, from]
        )
        return rows.map { r in
            let id: Int64 = r["id"]
            let pending = (r["accepted_at"] as Int64?) == nil && (r["key_state"] as Int64) == 2 && (r["newest"] as Int64?) == id
            let item = MessageItem(
                id: keyNoticeID(id), conversationID: conversationID,
                sender: .init(accountID: r["account_id"], handle: r["handle"], name: r["display_name"], isMe: false),
                sentAt: date(r["at"]), content: .notice(.keyChanged(.init(
                    isPending: pending, isDevicesOnly: (r["devices"] as Int64) == 1, isQuiet: !pending && (r["quiet"] as Int64) == 1,
                    changeID: pending ? changeID(r["change"]) : nil
                )))
            )
            return (r["sort_key"], item)
        }
    }

    /// The hash of a waiting change's newest list, as the row carries it to Accept.
    nonisolated static func changeID(_ list: Data?) -> String? {
        list.flatMap(SignedBlob.decode).map { Base64URL.encode(Crypto.sha256($0.0 + $0.1).raw) }
    }

    /// A key change row's id: stable, and never a client id (those carry their time in the first
    /// 48 bits, which are zero here).
    nonisolated static func keyNoticeID(_ row: Int64) -> String {
        String(format: "00000000-0000-4000-8000-%012llx", UInt64(row))
    }

    /// The notice rows of a group's membership changes with `seq` at or above `from`, oldest
    /// first: who made it, who joined, who left or was removed. Changes before the last one that
    /// brought this account in are not shown (they were before its time).
    nonisolated static func membershipNotices(
        conversationRow: Int64, conversationID: String, own: ID16, from: Int64, in db: Database
    ) throws -> [(sortKey: Int64, item: MessageItem)] {
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT seq, commit_hash, change FROM membership_change WHERE conversation_id = ? AND received = 1 AND seq > 0 ORDER BY seq",
            arguments: [conversationRow]
        )
        var commits = [(seq: Int64, id: ID16, commit: Commit)]()
        for r in rows {
            guard let (c, sig) = SignedBlob.decode(r["change"] as Data), let signed = try? SignedCommit(c: c, sig: sig),
                  let id = ID16((r["commit_hash"] as Data).prefix(16))
            else { continue }
            commits.append((r["seq"], id, signed.commit))
        }
        // This account's arrival: the group's creation with it in, or the last add of it.
        let joined = commits.last { $0.commit.op == .create || ($0.commit.op == .add && $0.commit.targets.contains(own)) }?.seq ?? 0
        let shown = commits.filter { $0.seq >= max(from, joined) && [.create, .add, .remove, .leave].contains($0.commit.op) }
        guard !shown.isEmpty else { return [] }
        var accounts = Set<String>()
        for c in shown {
            accounts.insert(c.commit.actorAccount.uuidString)
            for t in c.commit.targets { accounts.insert(t.uuidString) }
        }
        var people = [String: (handle: String?, name: String?)]()
        let marks = accounts.map { _ in "?" }.joined(separator: ",")
        for r in try Row.fetchAll(
            db, sql: "SELECT account_id, handle, display_name FROM contact WHERE account_id IN (\(marks))", arguments: StatementArguments(Array(accounts))
        ) {
            people[r["account_id"]] = (r["handle"], r["display_name"])
        }
        func sender(_ account: ID16) -> MessageItem.Sender {
            let p = people[account.uuidString]
            return .init(accountID: account.uuidString, handle: p?.handle, name: p?.name, isMe: account == own)
        }
        return shown.map { c in
            let notice: MessageItem.Notice = switch c.commit.op {
            case .create: .created
            case .add: .added(c.commit.targets.map(sender))
            case .remove: .removed(c.commit.targets.map(sender))
            default: .left
            }
            let item = MessageItem(
                id: c.id.uuidString, conversationID: conversationID, sender: sender(c.commit.actorAccount),
                sentAt: date(Int64(c.commit.issuedAt)), content: .notice(notice)
            )
            return (c.seq, item)
        }
    }
}

// Notification rows the extension could not open (review N3).
extension MessagesEngine {
    /// The conversation whose push ref is `thread` (wire §13), found in the store: computed here,
    /// off the main thread, once the engine has booted (a cold launch's tap or reply can come
    /// before anything else). A conversation whose first message came by push is not stored yet:
    /// the queue is read once, then the store again.
    func conversationID(forPushThread thread: String) async -> String? {
        await boot()
        return await withSession(orElse: nil) {
            guard !thread.isEmpty, let secret = (try? config.secrets.read(.pushSecret)) ?? nil else { return nil }
            func find() async -> String? {
                guard let store else { return nil }
                let ids = (try? await store.read { db in
                    try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE state != ?", arguments: [StoredConversationState.deleted.rawValue])
                }) ?? []
                return ids.first { ID16(uuidString: $0).map { PushRef.ref(pushSecret: secret, conversation: $0) } == thread }
            }
            if let found = await find() { return found }
            guard token != nil, session?.enrolled == true else { return nil }
            _ = await drainQueue()
            return await find()
        }
    }

    /// The message at `seq` of a chat, for a push that could not be opened: that one or none.
    /// Hidden here, by its own mark or by its chat's Hide Media, it is named without its line.
    func pushedMessage(conversationID: String, seq: UInt64) async -> PushedMessage {
        await withSession(orElse: .missing) {
            guard let store, let seq = Int64(exactly: seq) else { return .missing }
            return (try? await store.read { db -> PushedMessage in
                guard let c = try Row.fetchOne(
                    db, sql: "SELECT id, state, read_seq, hides_media, max(ingest_seq, last_seq) AS seen FROM conversation WHERE server_id = ?",
                    arguments: [conversationID]
                ) else { return .missing }
                if seq <= (c["read_seq"] as Int64) { return .over }
                guard let m = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT m.id, m.kind, m.state, m.body, m.client_id, m.card_title, m.card_caption, m.card_url,
                          (SELECT CASE WHEN d.void = 0 THEN coalesce(d.line, 0) END FROM countdown d WHERE d.message_id = m.id) AS countdown_line,
                          EXISTS (SELECT 1 FROM block b WHERE b.account_id = a.account_id) AS blocked,
                          EXISTS (SELECT 1 FROM attachment t WHERE t.message_id = m.id) AS attached
                        FROM message m JOIN contact a ON a.id = m.author_id WHERE m.conversation_id = ? AND m.seq = ?
                        """,
                    arguments: [c["id"] as Int64, seq]
                ) else { return (c["seen"] as Int64) >= seq ? .unnamed : .missing }
                guard (m["blocked"] as Int64) == 0, (m["state"] as Int64) == StoredMessageState.received.rawValue else { return .over }
                let kind: Int64 = m["kind"]
                guard (c["state"] as Int64) == StoredConversationState.active.rawValue, let id = ID16(blob: m["client_id"] as Data?) else { return .unnamed }
                switch StoredMessageKind(rawValue: kind) {
                case .text, .media, .card, .file: break
                default: return .unnamed
                }
                let carriesMedia = Self.mediaKind(kind) || (m["attached"] as Int64) == 1
                let marked = try db.int(
                    "SELECT 1 FROM hidden_mark WHERE lower(conversation) = lower(?) AND lower(message) = lower(?)", [conversationID, id.uuidString]
                ) != nil
                if marked || (carriesMedia && (c["hides_media"] as Int64) == 1) { return .message(id, line: nil, carriesMedia: carriesMedia) }
                let body = (m["body"] as String?).map { body in
                    (m["countdown_line"] as Int64?).map { CountdownBody.display(body, line: $0 == 0 ? nil : Int($0)) } ?? body
                }
                let line = Self.previewText(
                    kind: kind, state: m["state"], body: body, cardTitle: m["card_title"], cardCaption: m["card_caption"], cardURL: m["card_url"],
                    mediaKinds: try Self.mediaKinds(kind: kind, body: body, message: m["id"], in: db)
                )
                return .message(id, line: line, carriesMedia: carriesMedia)
            }) ?? .missing
        }
    }

    /// A notification reply waiting for its conversation (kept in the store, like everything
    /// this device holds, and erased with it).
    struct WaitingReply: Codable, Sendable {
        var thread: String
        var text: String
        var at: UInt64
    }

    static let waitingRepliesKey = "notification.replies"

    /// Keeps an inline reply that could not be stored as a message, so it is never lost: the
    /// conversation's draft, after any draft there, in one transaction. A reply whose conversation
    /// is not known yet (offline at a cold launch) waits in the store and becomes the draft once
    /// a connection finds it (`adoptWaitingReplies`). False when there is no store to keep it in.
    func keepNotificationReply(_ text: String, conversationID: String?, pushThread: String) async -> Bool {
        await boot()
        return await withSession(orElse: false) {
            guard let s = scope, let store = s.store else { return false }
            let now = nowMs
            // A draft the store does not have yet goes in with the reply, ahead of it.
            let unsaved = conversationID.flatMap { id in s.unsavedDrafts[id].map { (id: id, draft: $0) } }
            if let unsaved { holdDraftRetry(unsaved.id, by: 1) }
            defer { if let unsaved { holdDraftRetry(unsaved.id, by: -1) } }
            enum Kept: Sendable { case no, asDraft, waiting }
            // Not stored: false, and the caller says the reply was not sent.
            let kept = await store.attempt("messages.keepReply") { db -> Kept in
                if let conversation = conversationID.flatMap(ID16.init(uuidString:)), let id = try db.conversationRowID(conversation) {
                    if let unsaved {
                        try Self.writeDraft(unsaved.draft.text, mentions: unsaved.draft.mentions, conversationID: unsaved.id, nowMs: now, in: db)
                    }
                    try Self.appendDraft(text, conversationRow: id, nowMs: now, in: db)
                    return .asDraft
                }
                guard !pushThread.isEmpty else { return .no }
                var waiting = try db.engineValue(Self.waitingRepliesKey).flatMap { try? JSONDecoder().decode([WaitingReply].self, from: $0) } ?? []
                waiting.append(WaitingReply(thread: pushThread, text: text, at: now))
                try db.setEngineValue(Self.waitingRepliesKey, try JSONEncoder().encode(waiting))
                return .waiting
            }
            if kept == .asDraft, let unsaved { dropUnsavedDraft(conversationID: unsaved.id, through: unsaved.draft.write) }
            guard let kept, kept != .no else { return false }
            await publishAll()
            return true
        }
    }

    /// An inline reply from a notification (notifications §5, review N3, design §14): bound to
    /// one live session from start to finish. A notification carrying no origin account, or made
    /// for another account, returns `.stale` at once without sending or keeping a draft.
    func replyFromNotification(
        _ text: String, conversationID direct: String?, pushThread: String, originAccount: String?, answering seq: UInt64? = nil,
        within seconds: TimeInterval
    ) async -> NotificationReplyOutcome {
        await boot()
        return await withSession(orElse: .stale) {
            guard let s = scope, s.live,
                  let origin = originAccount, !origin.isEmpty,
                  let account = s.own?.account.uuidString ?? s.stored?.accountID,
                  origin.caseInsensitiveCompare(account) == .orderedSame
            else { return .stale }
            let found: String? = if let direct { direct } else { await conversationID(forPushThread: pushThread) }
            guard s.live else { return .stale }
            // A reply to Plain Team from a notification is never a message (§2.1): it waits in the
            // chat's field, to be asked there.
            if let found, let conversation = ID16(uuidString: found), await isPlainTeamDM(conversation) {
                guard s.live else { return .stale }
                return await keepNotificationReply(text, conversationID: found, pushThread: pushThread) ? .keptAsDraft(conversationID: found) : .notKept
            }
            if let found {
                let now = Date()
                let id = Identifiers.makeClientID(nowMs: UInt64(max(0, now.timeIntervalSince1970 * 1000))).uuidString
                if await send(OutgoingMessage(text: text), id: id, sentAt: now, conversationID: found) {
                    guard s.live else { return .stale }
                    // The reply is stored, whether it leaves now or later: what it answers is read,
                    // and what came after that is not.
                    if let seq { await markRead(conversationID: found, through: seq) }
                    guard s.live else { return .stale }
                    let deadline = ContinuousClock.now + .seconds(seconds)
                    guard await sendDueNow(within: seconds) else { return .queued }
                    if let seq, s.live, let conversation = ID16(uuidString: found) {
                        // Again, for a message this phone has not read from the server yet: the
                        // reply's own place now says that the one it answers is real.
                        await markRead(conversationID: found, through: seq)
                        // In the time the reply left over; not told, the next connect says it.
                        let told = Task { await sendReadPosition(conversation) }
                        let limit = Task {
                            try? await Task.sleep(until: deadline, clock: .continuous)
                            told.cancel()
                        }
                        await told.value
                        limit.cancel()
                    }
                    return .sent
                }
            }
            guard s.live else { return .stale }
            return await keepNotificationReply(text, conversationID: found, pushThread: pushThread) ? .keptAsDraft(conversationID: found) : .notKept
        }
    }

    /// Replies kept for a conversation not known yet become its draft once it is here (after a
    /// connection has read the queue). One whose conversation never comes goes after
    /// `FixedChoices.messagesWaitingReplyKeep`, as the queue row that named it does.
    func adoptWaitingReplies() async {
        guard let s = scope, let store = s.store, let secret = (try? config.secrets.read(.pushSecret)) ?? nil else { return }
        let now = nowMs
        // Drafts the store does not have yet go in ahead of the replies, as in `keepNotificationReply`.
        let unsaved = s.unsavedDrafts
        for conversation in unsaved.keys { holdDraftRetry(conversation, by: 1) }
        defer { for conversation in unsaved.keys { holdDraftRetry(conversation, by: -1) } }
        // Lost, the replies keep waiting and are adopted at the next connection.
        let changed = await store.attempt("messages.adoptReplies") { db -> Set<String>? in
            guard let data = try db.engineValue(Self.waitingRepliesKey),
                  let waiting = try? JSONDecoder().decode([WaitingReply].self, from: data), !waiting.isEmpty
            else { return nil }
            let rows = try Row.fetchAll(db, sql: "SELECT id, server_id FROM conversation WHERE state != ?", arguments: [StoredConversationState.deleted.rawValue])
            var byThread = [String: (row: Int64, server: String)]()
            for r in rows {
                if let id = ID16(uuidString: r["server_id"]) { byThread[PushRef.ref(pushSecret: secret, conversation: id)] = (r["id"], r["server_id"]) }
            }
            var left = [WaitingReply]()
            var adopted = Set<String>()
            for reply in waiting {
                if let chat = byThread[reply.thread] {
                    if adopted.insert(chat.server).inserted, let draft = unsaved[chat.server] {
                        try Self.writeDraft(draft.text, mentions: draft.mentions, conversationID: chat.server, nowMs: now, in: db)
                    }
                    try Self.appendDraft(reply.text, conversationRow: chat.row, nowMs: now, in: db)
                } else if Double(now - min(now, reply.at)) / 1000 < FixedChoices.messagesWaitingReplyKeep {
                    left.append(reply)
                }
            }
            try db.setEngineValue(Self.waitingRepliesKey, left.isEmpty ? nil : try JSONEncoder().encode(left))
            return adopted
        }
        guard let adopted = changed ?? nil, !adopted.isEmpty else { return }
        for conversation in adopted {
            if let draft = unsaved[conversation] { dropUnsavedDraft(conversationID: conversation, through: draft.write) }
        }
        await publishAll()
    }

    /// Adds `text` after the conversation's draft (a line apart), or makes it the draft.
    nonisolated static func appendDraft(_ text: String, conversationRow: Int64, nowMs: UInt64, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO draft (conversation_id, body, updated_at) VALUES (?, ?, ?)
                ON CONFLICT(conversation_id) DO UPDATE SET
                  body = CASE WHEN draft.body = '' THEN excluded.body ELSE draft.body || char(10) || excluded.body END,
                  updated_at = excluded.updated_at
                """,
            arguments: [conversationRow, text, Int64(nowMs)]
        )
    }
}

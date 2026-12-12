import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A group's photo (docs/messages-protocol.md §9 `group_meta`, docs/decisions.md "Messages: group
// photos"). Any member sets or removes it, as any member names the group. It travels as a
// friend's photo does: a sealed attachment whose key is inside a `group_meta` sealed to the
// members' devices, so the server holds ciphertext and never the picture.
//
// One rule orders every word about the photo. A change is ordered at its envelope's `seq`. A
// repeat (the photo said again: to someone added, to the account's own new phone, before the
// server's copy goes) names the change it repeats in `of` and is ordered there, never above its own
// envelope. A phone takes a word whose order is above the one it holds, and at the same order
// only a fresh ref for the same picture. So any two phones that get the same words end on the
// same photo, in whatever order the queue and the history log bring them. Anyone who holds the
// picture may say it again; nobody is special.
extension MessagesEngine {
    // MARK: Receiving

    /// A `group_meta` says something about the group's photo: a photo (`photo`) or none (nil).
    /// `of` nil: a change, ordered at `seq`. `of` set: a repeat, ordered at `min(of, seq)`.
    ///
    /// - Above the order held: taken. A new photo becomes the one on its way (the one shown
    ///   stays until it is here).
    /// - At the order held, the same picture: only its ref is news. A phone that shows the
    ///   picture notes that the server holds a copy until then (`photo_fresh_until`), and keeps
    ///   the ref it checked itself; a phone that does not show it fetches under this ref, in
    ///   place of one that failed or is still on its way.
    /// - At the order held, another picture: two honest phones never say that (a `seq` is one
    ///   change). So that phones still agree when someone lies about `of`, the greater hash
    ///   stands (no photo is the least).
    /// - Below: dropped.
    ///
    /// Returns the attachment row to fetch.
    nonisolated static func applyGroupPhoto(
        _ photo: (ref: AttachmentRef, hash: Bytes32)?, conversation: Int64, by author: Int64, seq: UInt64, of: UInt64? = nil, now: UInt64, in db: Database
    ) throws -> Int64? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT photo_seq, photo_hash, avatar_attachment_id, photo_pending_id FROM conversation WHERE id = ?", arguments: [conversation]
        ) else { return nil }
        let held = UInt64(max(0, row["photo_seq"] as Int64))
        let heldHash: Data? = row["photo_hash"]
        let order = min(of ?? seq, seq)
        let shown: Int64? = row["avatar_attachment_id"], pending: Int64? = row["photo_pending_id"]
        let same = held > 0 && heldHash == photo?.hash.raw
        if order == held, same {
            // The change itself, after a repeat of it: who changed it is known now.
            if of == nil { try db.execute(sql: "UPDATE conversation SET photo_by = coalesce(photo_by, ?) WHERE id = ?", arguments: [author, conversation]) }
            guard let photo else { return nil }
            return try Self.wantGroupPhoto(photo, conversation: conversation, shown: shown, pending: pending, same: true, now: now, in: db)
        }
        guard order > held || (order == held && Self.outranks(photo?.hash.raw, heldHash)) else { return nil }
        // Who said a repeat is not who changed the photo: that stays unknown.
        let author: Int64? = of == nil ? author : nil
        func drop(_ id: Int64?) throws {
            guard let id else { return }
            try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [id])
        }
        guard let photo else {
            try db.execute(
                sql: """
                    UPDATE conversation SET photo_seq = ?, photo_by = ?, photo_hash = NULL, avatar_attachment_id = NULL, photo_pending_id = NULL, photo_repeat = 0,
                      photo_fresh_until = 0
                    WHERE id = ?
                    """,
                arguments: [Int64(order), author, conversation]
            )
            try drop(shown)
            try drop(pending)
            return nil
        }
        // The same picture under a newer order (set again, or said again): what is on its way stays.
        let again = heldHash == photo.hash.raw
        try db.execute(
            sql: """
                UPDATE conversation SET photo_seq = ?, photo_by = CASE WHEN ? THEN coalesce(photo_by, ?) ELSE ? END, photo_hash = ?,
                  photo_fresh_until = CASE WHEN ? THEN photo_fresh_until ELSE 0 END
                WHERE id = ?
                """,
            // A repeat of the picture held keeps who changed it; a change is by its author, also
            // when it names the same picture again. The asks' budget is the group's, whatever
            // picture is named: a member naming new pictures can't make this phone ask more.
            arguments: [Int64(order), again && of != nil, author, author, photo.hash.raw, again, conversation]
        )
        return try Self.wantGroupPhoto(photo, conversation: conversation, shown: shown, pending: pending, same: again, now: now, in: db)
    }

    /// At the same order, whether the word `new` stands over `old` (hashes; nil for no photo).
    nonisolated static func outranks(_ new: Data?, _ old: Data?) -> Bool {
        guard let new else { return false }
        guard let old else { return true }
        return new.lexicographicallyPrecedes(old) == false && new != old
    }

    /// Makes `photo` the one on its way, unless it is the one shown. Returns the row to fetch.
    /// `same`: the word held before named this picture too.
    private nonisolated static func wantGroupPhoto(
        _ photo: (ref: AttachmentRef, hash: Bytes32), conversation: Int64, shown: Int64?, pending: Int64?, same: Bool, now: UInt64, in db: Database
    ) throws -> Int64? {
        let ref = photo.ref
        func drop(_ id: Int64?) throws {
            guard let id else { return }
            try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [id])
        }
        // Only a picture this device would keep: a JPEG or PNG within the limit (§9), not yet
        // deleted on the server. No ref is believed past the server's own life for a file: one
        // that says "never" would otherwise be tried for good.
        let limit = UInt64(AttachmentCipher.sealedLength(plaintextLength: MessagesRules.profilePhotoMaxBytes))
        let usable = (ref.type == .jpeg || ref.type == .png) && ref.size <= limit && ref.expiresAt > now
        let expires = min(ref.expiresAt, now + UInt64(FixedChoices.messagesGroupPhotoRefLife * 1000))
        // The photo shown is this one already: nothing to fetch. The ref this device holds stays
        // the one it fetched or uploaded itself (the only one it knows opens to this picture);
        // the other only says the server has a copy until then, so this device need not send
        // one yet (`checkGroupPhotos`).
        if let shown, try String.fetchOne(db, sql: "SELECT file_name FROM attachment WHERE id = ? AND state = 2", arguments: [shown]) == Self.avatarFile(photo.hash) {
            if pending != nil {
                try db.execute(sql: "UPDATE conversation SET photo_pending_id = NULL WHERE id = ?", arguments: [conversation])
                try drop(pending)
            }
            if usable {
                try db.execute(
                    sql: "UPDATE conversation SET photo_fresh_until = max(photo_fresh_until, ?) WHERE id = ?", arguments: [Int64(clamping: expires), conversation]
                )
            }
            return nil
        }
        guard usable else {
            // Nothing to fetch under this ref. A fetch on its way for another picture goes; one
            // for this picture stays (a repeat brought a ref that works before this word came).
            // And the picture shown is not the one named, with nothing coming in its place:
            // it goes, so that every phone holding this word shows the same (none).
            if !same {
                try db.execute(sql: "UPDATE conversation SET photo_pending_id = NULL, avatar_attachment_id = NULL WHERE id = ?", arguments: [conversation])
                try drop(pending)
                try drop(shown)
            }
            return nil
        }
        // The same ref again while it is on its way.
        if let pending, try String.fetchOne(db, sql: "SELECT server_id FROM attachment WHERE id = ? AND state = 0", arguments: [pending]) == ref.id.uuidString {
            return nil
        }
        // Any other ref takes the place of the one on its way or failed: a ref that never
        // opens can't keep a good one out.
        try drop(pending)
        try db.execute(
            sql: """
                INSERT INTO attachment (message_id, server_id, kind, direction, byte_size, sha256, key, mime, width, height, state, expires_at, updated_at)
                VALUES (NULL, ?, 3, 0, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                """,
            arguments: [
                ref.id.uuidString, Int64(ref.size), ref.sha256.raw, ref.key, ref.type.rawValue, Int64(clamping: ref.w), Int64(clamping: ref.h),
                Int64(clamping: expires), Int64(now),
            ]
        )
        let id = db.lastInsertedRowID
        try db.execute(sql: "UPDATE conversation SET photo_pending_id = ? WHERE id = ?", arguments: [id, conversation])
        return id
    }

    /// The file a photo is kept in, by the SHA-256 of its bytes (a friend's photo uses the same
    /// names, so the same picture is one file).
    nonisolated static func avatarFile(_ hash: Bytes32) -> String { "avatar-\(hash.hex).jpg" }

    // MARK: Forgetting

    /// Everything a group's name and photo leave on this phone, and the one place that removes
    /// it. Used when this account is out of the group (`saveChain`: a leave on another phone,
    /// a removal), when the chat is deleted or left here or its request declined
    /// (`clearConversation`), and when another phone of the account deleted it (`applyClear`:
    /// up to the deleted `seq` while the chat stays visible, and all of it when the delete
    /// leaves the chat deleted here too: a deleted chat keeps no name or photo).
    ///
    /// `through`: nil for all of it; else only the words ordered at or below that `seq` (a
    /// delete made on another phone that leaves the chat visible clears up to there: a name or
    /// a photo given after it stands, and so does a change this phone has not sent yet).
    ///
    /// The list:
    /// - the conversation's columns: the photo's word (`photo_seq`, `photo_hash`, `photo_by`,
    ///   `photo_repeat`, `photo_fresh_until`), the photo shown and the one on its way, `title`
    ///   and `title_seq`;
    /// - the photo's attachment rows, which hold the key of the server's copy;
    /// - its files: `Attachments/avatar-<hash>.jpg` (a row's delete notes it for the sweep;
    ///   a file written for a change still in the outbox is noted here), and the App Group's
    ///   copy (gone at the forced snapshot write every caller makes after its transaction);
    /// - the lines that say a name or a photo, and their records in the account's history log
    ///   (`keys`; a caller that forgets all the chat's messages itself passes nil);
    /// - this phone's `group_meta` rows in the outbox, sent or failed or waiting: they carry
    ///   the name, or the photo's ref with its key;
    /// - in memory, the note of this phone's uploads (`pruneGroupPhotoUploads`, after the
    ///   transaction).
    ///
    /// Not touched: envelopes and history records that wait, opened, for a key or a commit
    /// (`held_envelope`, `history_inbox`, `history_wait`). They hold ordinary messages too, and
    /// removing a group's rows there lost messages for good (a message held for an Accept in a
    /// chat this account was then removed from; a newer message held across a delete made on
    /// another phone). A `group_meta` among them can hold a name or a photo's key until it
    /// drains or expires; when it is opened, `applyBody` ignores it for a chat that is deleted
    /// or left, or at or below `cleared_seq`, and keeps nothing.
    /// Returns the lines it removed, as what the history log is to forget (for a caller that
    /// does the forgetting itself, with the chat's other records).
    @discardableResult
    nonisolated static func forgetGroupWords(_ row: Int64, server: ID16, through: UInt64?, keys: AccountData.Keys?, in db: Database) throws -> [ForgetTarget] {
        guard let c = try Row.fetchOne(db, sql: "SELECT kind, photo_seq, title_seq FROM conversation WHERE id = ?", arguments: [row]), (c["kind"] as Int64) == 1
        else { return [] }
        let limit = through.map { Int64(clamping: $0) }
        // The lines, and their records.
        let lines = "kind = \(StoredMessageKind.system.rawValue) AND (instr(CAST(card_data AS TEXT), '\"renamed\"') > 0 OR instr(CAST(card_data AS TEXT), '\"photo\"') > 0)"
        let within = limit.map { "AND m.seq IS NOT NULL AND m.seq <= \($0)" } ?? ""
        let targets = try Row.fetchAll(
            db,
            sql: "SELECT m.seq, m.author_device, m.client_id, c.account_id FROM message m JOIN contact c ON c.id = m.author_id WHERE m.conversation_id = ? AND \(lines.replacingOccurrences(of: "kind =", with: "m.kind =")) \(within)",
            arguments: [row]
        ).compactMap { r -> ForgetTarget? in
            guard let author = ID16(uuidString: r["account_id"] as String), let client = ID16(blob: r["client_id"] as Data) else { return nil }
            return ForgetTarget(
                conversation: server, seq: (r["seq"] as Int64?).map { UInt64($0) }, author: author,
                device: (r["author_device"] as String?).flatMap(ID16.init(uuidString:)), client: client
            )
        }
        try noteForget(targets, keys: keys, in: db)
        try db.execute(
            sql: "DELETE FROM message WHERE conversation_id = ? AND \(lines) \(limit.map { "AND seq IS NOT NULL AND seq <= \($0)" } ?? "")", arguments: [row]
        )
        // The photo: its word, its rows (with the key), and by them its files.
        if limit == nil || (c["photo_seq"] as Int64) <= limit! { try dropGroupPhoto(row, in: db) }
        // The name.
        if limit == nil || (c["title_seq"] as Int64) <= limit! {
            try db.execute(sql: "UPDATE conversation SET title = NULL, title_seq = 0 WHERE id = ?", arguments: [row])
        }
        // This phone's own words in the outbox, waiting or failed: all of them, or with
        // `through` those that only say again a word at or below it (a change this phone has
        // not sent yet is newer than the delete, and stays). And the picture's file written
        // for a photo among them (the sweep removes it only if no row names it).
        for r in try Row.fetchAll(db, sql: "SELECT id, content FROM outbox WHERE conversation_id = ? AND kind = ?", arguments: [row, StoredOutboxKind.control.rawValue]) {
            guard let content = try? JSONDecoder().decode(OutboxContent.self, from: r["content"] as Data),
                  case .groupMeta(_, let change)? = try? Body.parse(content.body)
            else { continue }
            let of: UInt64? = switch change {
            case .photo(_, _, let of), .noPhoto(let of), .name(_, let of): of
            case .wantPhoto: 0
            }
            if let through {
                guard let of, of <= through else { continue }
            }
            if case .photo(_, let hash, _) = change {
                try db.execute(sql: "INSERT OR IGNORE INTO file_removal (name) VALUES (?)", arguments: [avatarFile(hash)])
            }
            try db.execute(sql: "DELETE FROM outbox WHERE id = ?", arguments: [r["id"] as Int64])
        }
        return targets
    }

    /// The note of this phone's uploads keeps only those whose change is still in the outbox
    /// (after a group's words were forgotten).
    func pruneGroupPhotoUploads() async {
        guard let store, !groupPhotoUploads.isEmpty else { return }
        let queued = (try? await store.read { db -> Set<ID16> in
            var ids = Set<ID16>()
            for data in try Data.fetchAll(db, sql: "SELECT content FROM outbox WHERE kind = ?", arguments: [StoredOutboxKind.control.rawValue]) {
                if let content = try? JSONDecoder().decode(OutboxContent.self, from: data), case .groupMeta(_, .photo(let ref, _, _))? = try? Body.parse(content.body) {
                    ids.insert(ref.id)
                }
            }
            return ids
        }) ?? nil
        guard let queued else { return }
        groupPhotoUploads = groupPhotoUploads.filter { queued.contains($0.key) }
    }

    // MARK: Changing

    /// Sets the group's photo (`jpeg`, a square as the profile's own, made to fit
    /// `profilePhotoMaxBytes`), or removes it (nil). Any member may. Nothing changes on this
    /// device until the group has the change: the photo goes up, its `group_meta` is posted, and
    /// what comes back from the server (at its `seq`, as for every member) is what sets it here.
    /// So this device never shows a photo the group did not get, and never runs ahead of a
    /// change someone else made at the same moment. Returns true once the change is applied
    /// here, false when it is still on its way after `messagesGroupPhotoWait` (it stays in the
    /// outbox and lands when it can: the caller says so, and never that it failed). Throws when
    /// nothing was sent: no network at the start (`offline`), or the server refused it.
    ///
    /// Nothing of a change that did not go stays behind: this device's own copy of the picture
    /// is written only once the change is in the outbox, and leaves again when the server
    /// refuses it (`groupChangeRefused`).
    @discardableResult
    func setGroupPhoto(conversationID: String, jpeg: Data?) async throws -> Bool {
        try await withSession {
            try await applyGroupPhotoChange(conversationID: conversationID, jpeg: jpeg)
        }
    }

    private func applyGroupPhotoChange(conversationID: String, jpeg: Data?) async throws -> Bool {
        guard let s = scope, let own = s.own, let startStore = s.store, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        guard let chain = await chain(of: conversation), chain.kind == .group else { throw MessagesError.notFound }
        try s.checkLive()
        guard chain.sendRefusal(for: own.account) == nil else { throw MessagesError.notAllowed }
        guard connection == .connected else { throw MessagesError.offline }
        let account = own.account

        var ref: Data?
        var photoHash: Bytes32?
        var upload: ID16?
        var bytes: Data?
        if let jpeg {
            // The picture as friends' photos are: a JPEG within the limit that ImageIO reads.
            guard let fitted = Self.fitPhoto(jpeg), fitted.count <= MessagesRules.profilePhotoMaxBytes, Self.imageType(fitted) == "image/jpeg",
                  let size = Self.pixelSize(fitted), size.w <= 4096, size.h <= 4096
            else { throw MessagesError.notAllowed }
            let uploaded: Uploaded
            do { uploaded = try await uploadSealed(fitted, conversation: conversation, kind: .image) } catch { throw surfaced(error) }
            try s.checkLive()
            guard let made = uploaded.ref(w: size.w, h: size.h) else { throw MessagesError.notAllowed }
            (ref, photoHash, upload, bytes) = (made, Crypto.sha256(fitted), uploaded.id, fitted)
        }
        // The membership may have moved while the photo went up: it is sealed at the state now
        // (and at the state it is posted at, `sealedContent`).
        guard let current = await self.chain(of: conversation), current.sendRefusal(for: account) == nil else { throw MessagesError.notAllowed }
        try s.checkLive()
        guard let writeStore = s.store, startStore.sameLease(writeStore) else { throw MessagesError.notSignedIn }
        let body = BodyEncoder.groupPhoto(commit: current.sendState.hash, ref: ref, hash: photoHash)
        let now = nowMs
        let client = Identifiers.makeClientID(nowMs: now)
        let removing = ref == nil
        // Before the row can go out: the outbox may post it, and hear the server's refusal,
        // while this still waits for its own write to return.
        s.groupChangesWaiting.insert(client)
        if let upload, let photoHash { s.groupPhotoUploads[upload] = photoHash }
        defer {
            s.groupChangesWaiting.remove(client)
            s.groupChangesRefused.remove(client)
        }
        let queued: Bool
        do {
            queued = try await writeStore.write("messages.setGroupPhoto") { db -> Bool in
                guard let row = try Row.fetchOne(
                    db, sql: "SELECT id, photo_hash, avatar_attachment_id FROM conversation WHERE server_id = ? AND state = 0", arguments: [conversation.uuidString]
                ) else { throw MessagesError.notFound }
                // No photo to remove: nothing is said.
                if removing, (row["photo_hash"] as Data?) == nil, (row["avatar_attachment_id"] as Int64?) == nil { return false }
                let content = OutboxContent(body: body, envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
                try Self.enqueue(content, kind: .control, clientID: client, conversationRow: row["id"], messageID: nil, nowMs: now, in: db)
                return true
            }
        } catch {
            // Nothing was queued: nothing of the picture is kept.
            if let upload { s.groupPhotoUploads[upload] = nil }
            throw surfaced(error)
        }
        try s.checkLive()
        guard queued else {
            if let upload { s.groupPhotoUploads[upload] = nil }
            return true
        }
        // This device's own copy, under the picture's name: when the change comes back it is
        // here already and is not downloaded (`fetchProfilePhoto`). Best effort: without it
        // the change's own ref is fetched like anyone's.
        if let bytes, let photoHash, let directory = attachmentsDirectory() {
            let path = directory.appending(path: Self.avatarFile(photoHash))
            do {
                if (try? Data(contentsOf: path)).map({ Crypto.sha256($0) }) != photoHash {
                    try bytes.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
            } catch { Self.logFailure("messages.groupPhotoFile", error) }
        }
        wakeOutbox()
        do {
            return try await groupChangeLanded(client, in: conversation, store: writeStore, settles: true)
        } catch {
            // Refused, or the chat went: the refusal may have come before the file was written
            // (the outbox can post while this waits for its own write), so its cleanup found
            // nothing. The file goes now, unless a row names it.
            if let upload { s.groupPhotoUploads[upload] = nil }
            if s.live, let photoHash { await dropUnusedPhotoFile(Self.avatarFile(photoHash)) }
            throw error
        }
    }

    /// Waits until this device's change `client` (a photo, a name) came back from the server and
    /// is applied here: true. False when `messagesGroupPhotoWait` passed first, or the wait
    /// could not go on (the task was cancelled, the store could not be read): the change is
    /// still in the outbox, or posted with its echo on the way, and nothing is claimed about
    /// it. Throws `notAllowed` only for a change the server refused (the outbox drops a refused
    /// control, and says so in `groupChangesRefused`); an item that got no answer is not that
    /// (the outbox tries it again). Throws `notFound` when the chat went meanwhile.
    /// `settles`: a photo's own picture is also waited for, a moment.
    func groupChangeLanded(_ client: ID16, in conversation: ID16, store: SessionStore, settles: Bool) async throws -> Bool {
        guard let s = scope else { throw MessagesError.notSignedIn }
        struct Seen: Sendable { var there = false, landed = false, settled = false }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(FixedChoices.messagesGroupPhotoWait)
        var landedAt: ContinuousClock.Instant?
        while true {
            try s.checkLive()
            guard !Task.isCancelled, store.sameLease(s.store) else { return false }
            let seen: Seen
            do {
                seen = try await store.read { db -> Seen in
                    var seen = Seen()
                    guard let row = try Row.fetchOne(
                        db, sql: "SELECT id, photo_pending_id FROM conversation WHERE server_id = ? AND state = 0", arguments: [conversation.uuidString]
                    ) else { return seen }
                    seen.there = true
                    // The change's line (kept for every change, shown or not).
                    seen.landed = try db.int("SELECT 1 FROM message WHERE conversation_id = ? AND client_id = ?", [row["id"] as Int64, client.bytes]) != nil
                    seen.settled = (row["photo_pending_id"] as Int64?) == nil
                    return seen
                }
            } catch {
                // The store could not say: nothing is claimed.
                Self.logFailure("messages.groupChangeLanded", error)
                return false
            }
            try s.checkLive()
            // The chat was deleted or left while this waited.
            guard seen.there else { throw MessagesError.notFound }
            if seen.landed {
                // Its own picture is on this device: shown within moments. Not waited for long.
                let since = landedAt ?? clock.now
                landedAt = since
                if !settles || seen.settled || clock.now - since > .seconds(2) {
                    // What the screens show is this change before the caller hears of it.
                    await publishAll()
                    try s.checkLive()
                    return true
                }
            } else if s.groupChangesRefused.remove(client) != nil {
                // The server refused it, and it left the outbox (`settle`): nothing was sent.
                throw MessagesError.notAllowed
            } else if clock.now >= deadline {
                return false
            }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
        }
    }

    /// The server refused a control of this device's (`settle`): a change to a group's photo or
    /// name. Whoever waits for it hears, and nothing of a refused photo stays on this device
    /// (its own copy of the picture, the note of its upload).
    func groupChangeRefused(_ item: OutboxItem) {
        guard case .groupMeta(_, let change)? = try? Body.parse(item.content.body) else { return }
        switch change {
        case .photo(let ref, let hash, of: nil):
            if groupChangesWaiting.contains(item.clientID) { groupChangesRefused.insert(item.clientID) }
            groupPhotoUploads[ref.id] = nil
            Task { await self.dropUnusedPhotoFile(Self.avatarFile(hash)) }
        case .noPhoto(of: nil), .name(_, of: nil):
            if groupChangesWaiting.contains(item.clientID) { groupChangesRefused.insert(item.clientID) }
        default: break
        }
    }

    /// A picture's file that no row may name any more goes now (the sweep removes it only when
    /// no attachment row names it).
    func dropUnusedPhotoFile(_ name: String) async {
        guard let store else { return }
        await store.attempt("messages.dropUnusedPhotoFile") { db -> Void in
            try db.execute(sql: "INSERT OR IGNORE INTO file_removal (name) VALUES (?)", arguments: [name])
        }
        await sweepAttachmentFiles()
    }

    // MARK: Sending it again

    /// The group's photo goes out again, as it stands on this device: someone was added (to
    /// the group), this account has a new phone (`to`: this account's phones only), or the server's copy
    /// is about to go (`fresh`: a new copy goes up, and the group hears of it). It says which
    /// change it repeats (`of`: the order this device holds), and is ordered there by whoever
    /// gets it. Under the ref this device holds while the server keeps it
    /// `messagesProfilePhotoMargin` more; else a fresh upload of this device's own copy, which
    /// always goes to the whole group, so that everyone knows the server has one again. When
    /// the newest word is that the group has no photo, that goes instead.
    ///
    /// Nothing goes unless this device shows the picture the newest word named. A send to the
    /// group that can't be made yet (the picture is still coming, no network, the day's uploads
    /// spent) is owed (`photo_repeat`) and made when it can be.
    /// True when something was queued to go.
    @discardableResult
    func repeatGroupPhoto(_ conversation: ID16, to asker: ID16? = nil, fresh: Bool = false) async -> Bool {
        guard let s = scope, let startStore = s.store, let own = s.own, s.stored?.enrolled == true else { return false }
        // One at a time for a group and whom it goes to: an answer to one phone does not hold
        // back the send to the group, or an answer to another.
        let sending = conversation.uuidString + (asker?.uuidString ?? "") + (fresh ? "+" : "")
        guard s.groupPhotoRepeats.insert(sending).inserted else { return false }
        defer { s.groupPhotoRepeats.remove(sending) }
        guard let chain = await chain(of: conversation), chain.kind == .group, chain.sendRefusal(for: own.account) == nil else { return false }
        guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return false }
        struct Held: Sendable {
            let row: Int64, attachment: Int64, hash: Bytes32, file: String, mime: String, w: Int, h: Int, seq: UInt64
            let server: ID16?, key: Data?, digest: Bytes32?, size: Int, expires: UInt64
        }
        enum Word: Sendable { case photo(Held), none(row: Int64, seq: UInt64), coming(row: Int64), nothing }
        let word: Word
        do { word = try await readStore.read { db -> Word in
            guard let c = try Row.fetchOne(
                db, sql: "SELECT id, photo_seq, photo_hash, avatar_attachment_id FROM conversation WHERE server_id = ? AND kind = 1 AND state = 0",
                arguments: [conversation.uuidString]
            ) else { return .nothing }
            let seq = UInt64(max(0, c["photo_seq"] as Int64))
            guard seq > 0 else { return .nothing }
            guard let hash = (c["photo_hash"] as Data?).flatMap(Bytes32.init) else { return .none(row: c["id"], seq: seq) }
            guard let shown: Int64 = c["avatar_attachment_id"], let r = try Row.fetchOne(
                db, sql: "SELECT id, file_name, mime, width, height, server_id, key, sha256, byte_size, expires_at FROM attachment WHERE id = ? AND state = 2 AND kind = 3",
                arguments: [shown]
            ), let file: String = r["file_name"], file == Self.avatarFile(hash)
            else { return .coming(row: c["id"]) }
            return .photo(Held(
                row: c["id"], attachment: r["id"], hash: hash, file: file, mime: r["mime"] ?? "image/jpeg", w: Int((r["width"] as Int64?) ?? 0),
                h: Int((r["height"] as Int64?) ?? 0), seq: seq, server: (r["server_id"] as String?).flatMap(ID16.init(uuidString:)), key: r["key"],
                digest: (r["sha256"] as Data?).flatMap(Bytes32.init), size: Int(r["byte_size"] as Int64),
                expires: UInt64(max(0, (r["expires_at"] as Int64?) ?? 0))
            ))
        } } catch {
            // This device's own failure: what is owed stays owed.
            Self.logFailure("messages.repeatGroupPhotoRead", error)
            return false
        }
        guard s.live, let midStore = s.store, startStore.sameLease(midStore) else { return false }
        let now = nowMs
        func audience(_ whole: Bool) -> (OutboxContent.Audience, String?) { whole || asker == nil ? (.members, nil) : (.account, asker?.uuidString) }
        let held: Held
        switch word {
        case .nothing:
            await midStore.attempt("messages.groupPhotoNotOwed") { db -> Void in
                try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE server_id = ? AND photo_repeat != 0", arguments: [conversation.uuidString])
            }
            return false
        case .coming(let row):
            // The newest picture is not here yet: an older one is never sent in its place.
            // What the group is owed goes once it lands (`groupPhotoLanded`).
            if asker == nil, !fresh {
                await midStore.attempt("messages.groupPhotoOwed") { db -> Void in try db.execute(sql: "UPDATE conversation SET photo_repeat = 1 WHERE id = ?", arguments: [row]) }
            }
            return false
        case .none(let row, let seq):
            // The newest word is that the group has none: that goes again (someone just added
            // who got an older photo from someone else then holds the newer word too).
            guard !fresh else { return false }
            if let asker, chain.sendState.role(of: asker) == nil { return false }
            let commit = chain.sendState.hash
            let (to, account) = audience(false)
            let said = await midStore.attempt("messages.groupPhotoNone") { db -> Bool in
                try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE id = ?", arguments: [row])
                guard try db.int("SELECT 1 FROM conversation WHERE id = ? AND state = 0 AND photo_seq = ? AND photo_hash IS NULL", [row, Int64(seq)]) != nil else { return false }
                let content = OutboxContent(
                    body: BodyEncoder.groupPhoto(commit: commit, ref: nil, hash: nil, of: seq), envelopeClass: EnvelopeClass.control.rawValue,
                    audience: to, toAccount: account
                )
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
                return true
            }
            if said == true, s.live { wakeOutbox() }
            return said == true
        case .photo(let photo): held = photo
        }
        let margin = UInt64(FixedChoices.messagesProfilePhotoMargin * 1000)
        var uploaded: Uploaded?
        var uploadedNow = false
        if !fresh, let server = held.server, let key = held.key, let digest = held.digest, held.expires > now + margin {
            uploaded = Uploaded(id: server, key: key, sha256: digest, sealedSize: held.size, expiresAt: held.expires)
        } else if let directory = attachmentsDirectory(), let bytes = try? Data(contentsOf: directory.appending(path: held.file)),
                  Crypto.sha256(bytes) == held.hash {
            let sessionKey = s.key
            let uploadToken = s.token
            do {
                uploaded = try await uploadSealed(bytes, conversation: conversation, kind: .image)
                uploadedNow = true
            } catch {
                if let uploadToken { handleBestEffortSessionError(error, session: sessionKey, token: uploadToken) }
                Self.logFailure("messages.groupPhotoUpload", error)
            }
        }
        // The state now: the photo or the members may have changed while it went up.
        guard s.live, let current = await self.chain(of: conversation), current.sendRefusal(for: own.account) == nil else { return false }
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return false }
        // Whoever it goes to is a member now (the ref carries the photo's key).
        if let asker, current.sendState.role(of: asker) == nil { return false }
        let commit = current.sendState.hash
        let ref = uploaded?.ref(w: held.w, h: held.h, type: held.mime)
        let made = uploaded
        let isFresh = uploadedNow
        let (to, account) = audience(isFresh)
        let owes = asker == nil && !fresh
        let sent = await writeStore.attempt("messages.repeatGroupPhoto") { db -> Bool in
            // Still the photo shown: a change that came meanwhile is the newest word, and whoever
            // made it sent it to everyone.
            guard try db.int(
                "SELECT 1 FROM conversation WHERE id = ? AND state = 0 AND avatar_attachment_id = ? AND photo_hash = ? AND photo_seq = ?",
                [held.row, held.attachment, held.hash.raw, Int64(held.seq)]
            ) != nil else {
                try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE id = ?", arguments: [held.row])
                return false
            }
            guard let ref, let made else {
                if owes { try db.execute(sql: "UPDATE conversation SET photo_repeat = 1 WHERE id = ?", arguments: [held.row]) }
                return false
            }
            if isFresh {
                try db.execute(
                    sql: "UPDATE attachment SET server_id = ?, byte_size = ?, sha256 = ?, key = ?, expires_at = ?, updated_at = ? WHERE id = ?",
                    arguments: [made.id.uuidString, Int64(made.sealedSize), made.sha256.raw, made.key, Int64(clamping: made.expiresAt), Int64(now), held.attachment]
                )
                try db.execute(
                    sql: "UPDATE conversation SET photo_fresh_until = max(photo_fresh_until, ?) WHERE id = ?", arguments: [Int64(clamping: made.expiresAt), held.row]
                )
            }
            let content = OutboxContent(
                body: BodyEncoder.groupPhoto(commit: commit, ref: ref, hash: held.hash, of: held.seq), envelopeClass: EnvelopeClass.control.rawValue,
                audience: to, toAccount: account
            )
            try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: held.row, messageID: nil, nowMs: now, in: db)
            // What was owed to the group is paid by a send to the group.
            if to == .members { try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE id = ?", arguments: [held.row]) }
            return true
        }
        if sent == true { wakeOutbox() }
        return sent == true
    }

    /// Whether this account changed the group's photo to the one it shows.
    func setGroupPhotoHere(_ conversation: ID16) async -> Bool {
        guard let store, let own else { return false }
        let account = own.account
        return ((try? await store.read { db in
            try db.int(
                "SELECT 1 FROM conversation c JOIN contact p ON p.id = c.photo_by WHERE c.server_id = ? AND p.account_id = ?",
                [conversation.uuidString, account.uuidString]
            )
        }) ?? nil) != nil
    }

    /// This account has a new phone: its groups' photos go to the account's own phones, so the
    /// new one shows them even when the copy its history names is gone from the server.
    func repeatGroupPhotosToOwnPhones() async {
        guard let store, let own else { return }
        let ids: [String] = (try? await store.read { db in
            try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE kind = 1 AND state = 0 AND avatar_attachment_id IS NOT NULL")
        }) ?? []
        for conversation in ids.compactMap(ID16.init(uuidString:)) { await repeatGroupPhoto(conversation, to: own.account) }
        // And the groups' names: one this account learned from a repeat is not in its history
        // log, so the new phone has it from here.
        let named: [String] = (try? await store.read { db in
            try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE kind = 1 AND state = 0 AND title IS NOT NULL AND title_seq > 0")
        }) ?? []
        for conversation in named.compactMap(ID16.init(uuidString:)) {
            guard let chain = await chain(of: conversation), chain.sendRefusal(for: own.account) == nil else { continue }
            await sendGroupName(conversation: conversation, hash: chain.sendState.hash, to: own.account)
        }
        wakeOutbox()
    }

    /// A group's picture landed on this device (`fetchProfilePhoto`): what this device owed the
    /// group while it was coming goes now.
    func groupPhotoLanded(_ conversationRow: Int64) async {
        guard let store else { return }
        let owed = (try? await store.read { db in
            try String.fetchOne(db, sql: "SELECT server_id FROM conversation WHERE id = ? AND photo_repeat = 1 AND state = 0", arguments: [conversationRow])
        }) ?? nil
        if let conversation = owed.flatMap(ID16.init(uuidString:)) { await repeatGroupPhoto(conversation) }
    }

    /// How many days before the server deletes its copy this device uploads a new one: a day
    /// of its own for each picture, from `messagesGroupPhotoRefreshDays`, the same every time.
    /// The first phone to reach its day uploads; the others hear (`photo_fresh_until`) and wait
    /// for the next round, so the group does not upload the same picture thirty times.
    nonisolated static func groupPhotoRefreshLead(device: ID16, photo: Bytes32) -> UInt64 {
        let days = FixedChoices.messagesGroupPhotoRefreshDays
        let mix = Crypto.sha256(device.bytes + photo.raw).raw
        let pick = UInt64(mix[mix.startIndex]) % UInt64(days.count)
        // Day 16 of 30 leaves 14 days; day 23 leaves 7.
        return (UInt64(FixedChoices.messagesGroupPhotoServerDays) - (UInt64(days.lowerBound) + pick)) * 86_400_000
    }

    /// With the profile photos' check (a connect, at most every `messagesProfilePhotoCheck`):
    /// group photos still to fetch are fetched, ones owed to the group are sent, and ones the
    /// server's copy of is about to go get a new copy. Nothing is asked for: a phone that
    /// misses a picture (its word's ref was gone when it came) gets it with the next change or
    /// the next fresh copy, which goes to every member.
    func checkGroupPhotos() async {
        guard let store, let own, session?.enrolled == true else { return }
        let now = nowMs
        struct Kept: Sendable { let conversation: String, hash: Data?, until: Int64 }
        let work = (try? await store.read { db -> (fetch: [Int64], owed: [String], kept: [Kept]) in
            (
                try Int64.fetchAll(
                    db,
                    // Expired ones too: the fetch marks them failed, and the picture shown before
                    // them, which the word no longer names, then goes.
                    sql: "SELECT a.id FROM conversation c JOIN attachment a ON a.id = c.photo_pending_id WHERE c.state = 0 AND a.state = 0"
                ),
                try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE kind = 1 AND state = 0 AND photo_repeat = 1"),
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT c.server_id, c.photo_hash, max(coalesce(a.expires_at, 0), c.photo_fresh_until) AS until
                        FROM conversation c JOIN attachment a ON a.id = c.avatar_attachment_id
                        WHERE c.kind = 1 AND c.state = 0 AND a.state = 2
                        """
                ).map { Kept(conversation: $0["server_id"], hash: $0["photo_hash"], until: $0["until"]) }
            )
        }) ?? (fetch: [], owed: [], kept: [])
        for id in work.fetch { await fetchProfilePhoto(id) }
        for conversation in work.owed.compactMap(ID16.init(uuidString:)) { await repeatGroupPhoto(conversation) }
        for kept in work.kept {
            guard let conversation = ID16(uuidString: kept.conversation), let hash = kept.hash.flatMap(Bytes32.init) else { continue }
            let lead = Self.groupPhotoRefreshLead(device: own.device, photo: hash)
            if UInt64(max(0, kept.until)) < now + lead { await repeatGroupPhoto(conversation, fresh: true) }
        }
    }

    /// The group photos on their way in accepted chats are fetched now (a request was accepted:
    /// nothing of a group is fetched before that).
    func fetchPendingGroupPhotos() async {
        guard let store else { return }
        let now = nowMs
        let ids = (try? await store.read { db in
            try Int64.fetchAll(
                db, sql: "SELECT a.id FROM conversation c JOIN attachment a ON a.id = c.photo_pending_id WHERE c.state = 0 AND a.state = 0 AND a.expires_at > ?",
                arguments: [Int64(now)]
            )
        }) ?? []
        for id in ids { await fetchProfilePhoto(id) }
    }
}

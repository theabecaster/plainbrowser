import BrowserCore
import Foundation
import MessagesCore
import PlainSQLite

// A group's photo (docs/messages-protocol.md §9 `group_meta`, docs/decisions.md "Messages: group
// photos"). Any member sets or removes it, as any member names the group. It travels as a
// friend's photo does: a sealed attachment whose key is inside a `group_meta` sealed to the
// members' devices, so the server holds ciphertext and never the picture. The newest word wins by
// `seq`, so all members end on the same photo. A member keeps the photo it fetched; the server's
// 30 days never take it away, and whoever adds someone (or the photo's keepers, for a new phone)
// sends it again, uploading a fresh copy from their own when the copy they fetched or uploaded
// is about to go.
extension MessagesEngine {
    // MARK: Receiving

    /// A `group_meta` says something about the group's photo: a photo (`photo`) or none (nil).
    ///
    /// A **change** (`of` nil) is ordered at its `seq`: the newest wins, and at the same `seq` it
    /// takes the place of a word that only a repeat brought. A **repeat** says again what the
    /// change at `of` said; nobody can check that claim, so it is taken only where it can do no
    /// harm: by a device with no word at all (added later, new, or one that missed the change);
    /// from an admin, when it is newer than the word held (an admin can remove everyone anyway);
    /// and from anyone when it names the very word held, where all it can do is bring a ref
    /// that still works (the picture is checked against the hash held). So a repeat never
    /// replaces a change a device saw itself.
    ///
    /// A new photo becomes the one on its way (the one shown stays until it is here). Returns
    /// the attachment row to fetch.
    nonisolated static func applyGroupPhoto(
        _ photo: (ref: AttachmentRef, hash: Bytes32)?, conversation: Int64, by author: Int64, seq: UInt64, of: UInt64? = nil, fromAdmin: Bool = false,
        now: UInt64, in db: Database
    ) throws -> Int64? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT photo_seq, photo_hash, photo_provisional, avatar_attachment_id, photo_pending_id FROM conversation WHERE id = ?", arguments: [conversation]
        ) else { return nil }
        let held = UInt64(max(0, row["photo_seq"] as Int64))
        let provisional = (row["photo_provisional"] as Int64) != 0
        // A repeat is ordered where the change it repeats was, never above its own envelope.
        let order = min(of ?? seq, seq)
        if of == nil {
            guard order > held || (order == held && provisional) else { return nil }
        } else if order == held, held > 0, (row["photo_hash"] as Data?) == photo?.hash.raw {
            // The word held, said again: only a ref for a picture this device still lacks.
            guard let photo else { return nil }
            return try Self.repairGroupPhoto(photo, conversation: conversation, row: row, now: now, in: db)
        } else {
            guard order > held, held == 0 || fromAdmin else { return nil }
        }
        let seq = order
        let said = of == nil ? 0 : 1
        // A new word from a change: its picture may be asked for afresh.
        if of == nil { try db.execute(sql: "UPDATE conversation SET photo_asked = 0 WHERE id = ?", arguments: [conversation]) }
        // Who said a repeat is not who set the photo: that stays unknown.
        let author: Int64? = of == nil ? author : nil
        let shown: Int64? = row["avatar_attachment_id"], pending: Int64? = row["photo_pending_id"]
        func drop(_ id: Int64?) throws {
            guard let id else { return }
            try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [id])
        }
        guard let photo else {
            try db.execute(
                sql: """
                    UPDATE conversation SET photo_seq = ?, photo_by = ?, photo_hash = NULL, avatar_attachment_id = NULL, photo_pending_id = NULL, photo_repeat = 0,
                      photo_provisional = ?
                    WHERE id = ?
                    """,
                arguments: [Int64(seq), author, said, conversation]
            )
            try drop(shown)
            try drop(pending)
            return nil
        }
        // What is on its way is for this picture when the word held named it already.
        let sameWord = (row["photo_hash"] as Data?) == photo.hash.raw
        // Who set the photo stays who first named this picture: sending it again is not setting it.
        try db.execute(
            sql: """
                UPDATE conversation SET photo_seq = ?, photo_by = CASE WHEN photo_hash IS ? THEN coalesce(photo_by, ?) ELSE ? END, photo_hash = ?,
                  photo_provisional = ?
                WHERE id = ?
                """,
            arguments: [Int64(seq), photo.hash.raw, author, author, photo.hash.raw, said, conversation]
        )
        return try Self.wantGroupPhoto(photo, conversation: conversation, shown: shown, pending: pending, same: sameWord, now: now, in: db)
    }

    /// The word held, said again under another ref: taken only while this device has no copy of
    /// the picture and none on its way (the ref it had expired, or its fetch was refused).
    private nonisolated static func repairGroupPhoto(
        _ photo: (ref: AttachmentRef, hash: Bytes32), conversation: Int64, row: Row, now: UInt64, in db: Database
    ) throws -> Int64? {
        let shown: Int64? = row["avatar_attachment_id"], pending: Int64? = row["photo_pending_id"]
        if let pending, try db.int("SELECT 1 FROM attachment WHERE id = ? AND state = 0 AND expires_at > ?", [pending, Int64(now)]) != nil { return nil }
        return try Self.wantGroupPhoto(photo, conversation: conversation, shown: shown, pending: pending, same: true, now: now, in: db)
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
        // deleted on the server.
        let limit = UInt64(AttachmentCipher.sealedLength(plaintextLength: MessagesRules.profilePhotoMaxBytes))
        let usable = (ref.type == .jpeg || ref.type == .png) && ref.size <= limit && ref.expiresAt > now
        // The photo shown is this one already: nothing to fetch. The ref this device holds stays
        // the one it fetched or uploaded itself (it is the only one known to open to this
        // picture; a ref from another member's repeat is taken on its word only by those who
        // must fetch it, and checked then).
        if let shown, try String.fetchOne(db, sql: "SELECT file_name FROM attachment WHERE id = ? AND state = 2", arguments: [shown]) == Self.avatarFile(photo.hash) {
            if pending != nil {
                try db.execute(sql: "UPDATE conversation SET photo_pending_id = NULL WHERE id = ?", arguments: [conversation])
                try drop(pending)
            }
            return nil
        }
        guard usable else {
            // Nothing to fetch under this ref. A fetch on its way for another picture goes; one
            // for this picture stays (a repeat brought a ref that works before this word came).
            if pending != nil, !same {
                try db.execute(sql: "UPDATE conversation SET photo_pending_id = NULL WHERE id = ?", arguments: [conversation])
                try drop(pending)
            }
            return nil
        }
        // The same ref again while it is on its way.
        if let pending, try String.fetchOne(db, sql: "SELECT server_id FROM attachment WHERE id = ? AND state = 0", arguments: [pending]) == ref.id.uuidString {
            return nil
        }
        try drop(pending)
        try db.execute(
            sql: """
                INSERT INTO attachment (message_id, server_id, kind, direction, byte_size, sha256, key, mime, width, height, state, expires_at, updated_at)
                VALUES (NULL, ?, 3, 0, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                """,
            arguments: [
                ref.id.uuidString, Int64(ref.size), ref.sha256.raw, ref.key, ref.type.rawValue, Int64(clamping: ref.w), Int64(clamping: ref.h),
                Int64(clamping: ref.expiresAt), Int64(now),
            ]
        )
        let id = db.lastInsertedRowID
        try db.execute(sql: "UPDATE conversation SET photo_pending_id = ? WHERE id = ?", arguments: [id, conversation])
        return id
    }

    /// The file a photo is kept in, by the SHA-256 of its bytes (a friend's photo uses the same
    /// names, so the same picture is one file).
    nonisolated static func avatarFile(_ hash: Bytes32) -> String { "avatar-\(hash.hex).jpg" }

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
    @discardableResult
    func setGroupPhoto(conversationID: String, jpeg: Data?) async throws -> Bool {
        guard let own, let store, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        guard let chain = await chain(of: conversation), chain.kind == .group else { throw MessagesError.notFound }
        guard chain.sendRefusal(for: own.account) == nil else { throw MessagesError.notAllowed }
        guard connection == .connected else { throw MessagesError.offline }
        let account = own.account

        var ref: Data?
        var photoHash: Bytes32?
        var upload: ID16?
        if let jpeg {
            // The picture as friends' photos are: a JPEG within the limit that ImageIO reads.
            guard let fitted = Self.fitPhoto(jpeg), fitted.count <= MessagesRules.profilePhotoMaxBytes, Self.imageType(fitted) == "image/jpeg",
                  let size = Self.pixelSize(fitted), size.w <= 4096, size.h <= 4096
            else { throw MessagesError.notAllowed }
            let hash = Crypto.sha256(fitted)
            let uploaded: Uploaded
            let epoch = sessionEpoch
            do { uploaded = try await uploadSealed(fitted, conversation: conversation, kind: .image) } catch { throw surfaced(error) }
            guard sessionEpoch == epoch else { throw MessagesError.notSignedIn }
            guard let made = uploaded.ref(w: size.w, h: size.h), let directory = attachmentsDirectory() else { throw MessagesError.notAllowed }
            // Only a ref this device uploaded itself is adopted from its own file.
            groupPhotoUploads[uploaded.id] = hash
            upload = uploaded.id
            // This device's own copy, under the picture's name: when the change comes back it
            // is here already and is not downloaded (`fetchProfilePhoto`). Best effort.
            let path = directory.appending(path: Self.avatarFile(hash))
            do {
                if (try? Data(contentsOf: path)).map({ Crypto.sha256($0) }) != hash { try fitted.write(to: path, options: .atomic) }
            } catch { Self.logFailure("messages.groupPhotoFile", error) }
            (ref, photoHash) = (made, hash)
        }
        // The membership may have moved while the photo went up: it is sealed at the state now
        // (and at the state it is posted at, `sealedContent`).
        guard let current = await self.chain(of: conversation), current.sendRefusal(for: account) == nil else { throw MessagesError.notAllowed }
        let body = BodyEncoder.groupPhoto(commit: current.sendState.hash, ref: ref, hash: photoHash)
        let now = nowMs
        let client = Identifiers.makeClientID(nowMs: now)
        let removing = ref == nil
        let queued: Bool
        do {
            queued = try await store.write("messages.setGroupPhoto") { db -> Bool in
                guard let row = try Row.fetchOne(
                    db, sql: "SELECT id, photo_hash, avatar_attachment_id FROM conversation WHERE server_id = ? AND state = 0", arguments: [conversation.uuidString]
                ) else { throw MessagesError.notFound }
                // No photo to remove: nothing is said.
                if removing, (row["photo_hash"] as Data?) == nil, (row["avatar_attachment_id"] as Int64?) == nil { return false }
                let content = OutboxContent(body: body, envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
                try Self.enqueue(content, kind: .control, clientID: client, conversationRow: row["id"], messageID: nil, nowMs: now, in: db)
                return true
            }
        } catch { throw surfaced(error) }
        guard queued else {
            if let upload { groupPhotoUploads[upload] = nil }
            return true
        }
        wakeOutbox()
        // A refusal is kept only while this waits for it.
        groupPhotoWaiting.insert(client)
        defer {
            groupPhotoWaiting.remove(client)
            groupPhotoRefused.remove(client)
        }
        return try await groupPhotoLanded(client, in: conversation, store: store)
    }

    /// Waits until the change `client` came back from the server and is applied here: true.
    /// False when `messagesGroupPhotoWait` passed first, or the wait could not go on (the task
    /// was cancelled, the store could not be read): the change is still in the outbox, or
    /// posted with its echo on the way, and nothing is claimed about it. Throws `notAllowed`
    /// only for a change the server refused (the outbox drops a refused control, and says so
    /// in `groupPhotoRefused`); an item that got no answer is not that (the outbox tries it
    /// again).
    private func groupPhotoLanded(_ client: ID16, in conversation: ID16, store: MessagesStore) async throws -> Bool {
        struct Seen: Sendable { var landed = false, settled = false }
        let epoch = sessionEpoch
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(FixedChoices.messagesGroupPhotoWait)
        var landedAt: ContinuousClock.Instant?
        while true {
            guard sessionEpoch == epoch else { throw MessagesError.notSignedIn }
            guard !Task.isCancelled, self.store === store else { return false }
            let seen: Seen
            do {
                seen = try await store.read { db -> Seen in
                    var seen = Seen()
                    guard let row = try Row.fetchOne(db, sql: "SELECT id, photo_pending_id FROM conversation WHERE server_id = ?", arguments: [conversation.uuidString])
                    else { return seen }
                    // The change's line (kept for every change, shown or not).
                    seen.landed = try db.int("SELECT 1 FROM message WHERE conversation_id = ? AND client_id = ?", [row["id"] as Int64, client.bytes]) != nil
                    seen.settled = (row["photo_pending_id"] as Int64?) == nil
                    return seen
                }
            } catch {
                // The store could not say: nothing is claimed.
                Self.logFailure("messages.groupPhotoLanded", error)
                return false
            }
            if seen.landed {
                // Its own picture is on this device: shown within moments. Not waited for long.
                let since = landedAt ?? clock.now
                landedAt = since
                if seen.settled || clock.now - since > .seconds(2) {
                    // What the screens show is this change before the caller hears of it.
                    await publishAll()
                    guard sessionEpoch == epoch else { throw MessagesError.notSignedIn }
                    return true
                }
            } else if groupPhotoRefused.remove(client) != nil {
                // The server refused it, and it left the outbox (`settle`): nothing was sent.
                throw MessagesError.notAllowed
            } else if clock.now >= deadline {
                return false
            }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
        }
    }

    // MARK: Sending it again

    /// The group's photo goes to the group again, as it stands on this device: someone was added,
    /// a member has a new phone or asked for it, or the server's copy is about to go. It says
    /// which change it repeats (`of`, that change's `seq`), and is ordered there by whoever gets it. Under the ref this device
    /// holds while the server keeps it `messagesProfilePhotoMargin` more; else a fresh upload of
    /// this device's own copy. Nothing goes unless this device shows the photo the newest word
    /// named (never an older one), and holds that word from the change itself: a word that only
    /// a repeat brought (`photo_provisional`) is nobody's to pass on, since an admin's repeat is
    /// believed by phones that saw the changes (Codex round 3). A try that fails (no network, the day's uploads spent) is owed
    /// (`photo_repeat`) and made again at a later connect.
    func repeatGroupPhoto(_ conversation: ID16) async {
        guard let store, let own, session?.enrolled == true else { return }
        guard groupPhotoRepeats.insert(conversation).inserted else { return }
        defer { groupPhotoRepeats.remove(conversation) }
        guard let chain = await chain(of: conversation), chain.kind == .group, chain.sendRefusal(for: own.account) == nil else { return }
        struct Held: Sendable {
            let row: Int64, attachment: Int64, hash: Bytes32, file: String, mime: String, w: Int, h: Int, seq: UInt64
            let server: ID16?, key: Data?, digest: Bytes32?, size: Int, expires: UInt64
        }
        let held: Held?
        do { held = try await store.read { db -> Held? in
            guard let r = try Row.fetchOne(
                db,
                sql: """
                    SELECT c.id, c.photo_hash, c.photo_seq, a.id AS attachment, a.file_name, a.mime, a.width, a.height, a.server_id, a.key, a.sha256, a.byte_size, a.expires_at
                    FROM conversation c JOIN attachment a ON a.id = c.avatar_attachment_id
                    WHERE c.server_id = ? AND c.kind = 1 AND c.state = 0 AND c.photo_provisional = 0 AND a.state = 2 AND a.kind = 3
                    """,
                arguments: [conversation.uuidString]
            ), let hash = (r["photo_hash"] as Data?).flatMap(Bytes32.init), let file: String = r["file_name"], file == Self.avatarFile(hash)
            else { return nil }
            return Held(
                row: r["id"], attachment: r["attachment"], hash: hash, file: file, mime: r["mime"] ?? "image/jpeg", w: Int((r["width"] as Int64?) ?? 0),
                h: Int((r["height"] as Int64?) ?? 0), seq: UInt64(max(1, r["photo_seq"] as Int64)), server: (r["server_id"] as String?).flatMap(ID16.init(uuidString:)), key: r["key"],
                digest: (r["sha256"] as Data?).flatMap(Bytes32.init), size: Int(r["byte_size"] as Int64),
                expires: UInt64(max(0, (r["expires_at"] as Int64?) ?? 0))
            )
        } } catch {
            // This device's own failure: what is owed stays owed.
            Self.logFailure("messages.repeatGroupPhotoRead", error)
            return
        }
        guard let held else {
            // No photo here to send: nothing is owed. When the newest word is that the group
            // has none, that word goes again instead (a repeat of an older photo that reaches
            // someone just added after it is then not the newest they hold).
            let commit = chain.sendState.hash
            let now = nowMs
            let said = await store.attempt("messages.groupPhotoNotOwed") { db -> Bool in
                try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE server_id = ? AND photo_repeat != 0", arguments: [conversation.uuidString])
                guard let r = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT id, photo_seq FROM conversation
                        WHERE server_id = ? AND kind = 1 AND state = 0 AND photo_seq > 0 AND photo_provisional = 0 AND photo_hash IS NULL AND avatar_attachment_id IS NULL
                        """,
                    arguments: [conversation.uuidString]
                ) else { return false }
                let content = OutboxContent(
                    body: BodyEncoder.groupPhoto(commit: commit, ref: nil, hash: nil, of: UInt64(r["photo_seq"] as Int64)),
                    envelopeClass: EnvelopeClass.control.rawValue, audience: .members
                )
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: r["id"], messageID: nil, nowMs: now, in: db)
                return true
            }
            if said == true { wakeOutbox() }
            return
        }
        let now = nowMs
        let margin = UInt64(FixedChoices.messagesProfilePhotoMargin * 1000)
        var uploaded: Uploaded?
        if let server = held.server, let key = held.key, let digest = held.digest, held.expires > now + margin {
            uploaded = Uploaded(id: server, key: key, sha256: digest, sealedSize: held.size, expiresAt: held.expires)
        } else if let directory = attachmentsDirectory(), let bytes = try? Data(contentsOf: directory.appending(path: held.file)),
                  Crypto.sha256(bytes) == held.hash {
            do {
                uploaded = try await uploadSealed(bytes, conversation: conversation, kind: .image)
            } catch {
                Self.logFailure("messages.groupPhotoUpload", error)
            }
        }
        // The state now: the photo or the members may have changed while it went up.
        guard let current = await self.chain(of: conversation), current.sendRefusal(for: own.account) == nil else { return }
        let commit = current.sendState.hash
        let ref = uploaded?.ref(w: held.w, h: held.h, type: held.mime)
        let fresh = uploaded
        let sent = await store.attempt("messages.repeatGroupPhoto") { db -> Bool in
            // Still the photo shown: a change that came meanwhile is the newest word, and whoever
            // made it sent it to everyone.
            guard try db.int(
                "SELECT 1 FROM conversation WHERE id = ? AND state = 0 AND photo_provisional = 0 AND avatar_attachment_id = ? AND photo_hash = ?",
                [held.row, held.attachment, held.hash.raw]
            ) != nil else {
                try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE id = ?", arguments: [held.row])
                return true
            }
            guard let ref, let fresh else {
                try db.execute(sql: "UPDATE conversation SET photo_repeat = 1 WHERE id = ?", arguments: [held.row])
                return false
            }
            try db.execute(
                sql: "UPDATE attachment SET server_id = ?, byte_size = ?, sha256 = ?, key = ?, expires_at = ?, updated_at = ? WHERE id = ?",
                arguments: [fresh.id.uuidString, Int64(fresh.sealedSize), fresh.sha256.raw, fresh.key, Int64(clamping: fresh.expiresAt), Int64(now), held.attachment]
            )
            let content = OutboxContent(
                body: BodyEncoder.groupPhoto(commit: commit, ref: ref, hash: held.hash, of: held.seq), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
            )
            try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: held.row, messageID: nil, nowMs: now, in: db)
            try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE id = ?", arguments: [held.row])
            return true
        }
        if sent == true { wakeOutbox() }
    }

    /// Whether this account keeps the group's photo alive: an admin, or the member who set it.
    /// Keepers send it again to a member's new phone and before the server's copy goes, so a
    /// group always has someone who does, and not every member uploads the same picture.
    func keepsGroupPhoto(_ conversation: ID16) async -> Bool {
        guard let store, let own, let chain = await chain(of: conversation), chain.kind == .group, chain.sendRefusal(for: own.account) == nil else { return false }
        if chain.sendState.isAdmin(own.account) { return true }
        return await setGroupPhotoHere(conversation, store: store, own: own.account)
    }

    /// Whether this account set the photo the group shows.
    func setGroupPhotoHere(_ conversation: ID16) async -> Bool {
        guard let store, let own else { return false }
        return await setGroupPhotoHere(conversation, store: store, own: own.account)
    }

    private func setGroupPhotoHere(_ conversation: ID16, store: MessagesStore, own: ID16) async -> Bool {
        ((try? await store.read { db in
            try db.int(
                "SELECT 1 FROM conversation c JOIN contact p ON p.id = c.photo_by WHERE c.server_id = ? AND p.account_id = ?",
                [conversation.uuidString, own.uuidString]
            )
        }) ?? nil) != nil
    }

    /// A member has a new phone (or this account has): the groups shared with `account` whose
    /// photo this account keeps get it again, so the new phone shows it even when the copy its
    /// history names is gone from the server.
    func repeatGroupPhotos(to account: ID16) async {
        guard let store else { return }
        let ids: [String] = (try? await store.read { db in
            try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT v.server_id FROM conversation v JOIN member m ON m.conversation_id = v.id JOIN contact c ON c.id = m.contact_id
                    WHERE v.kind = 1 AND v.state = 0 AND v.avatar_attachment_id IS NOT NULL AND m.left_version IS NULL AND c.account_id = ?
                    """,
                arguments: [account.uuidString]
            )
        }) ?? []
        for conversation in ids.compactMap(ID16.init(uuidString:)) where await keepsGroupPhoto(conversation) {
            await repeatGroupPhoto(conversation)
        }
    }

    /// With the profile photos' check (a connect, at most every `messagesProfilePhotoCheck`):
    /// group photos still to fetch are fetched, ones owed again are sent, and ones this account
    /// keeps whose ref the server deletes within the margin go up again.
    func checkGroupPhotos() async {
        guard let store, session?.enrolled == true else { return }
        let now = nowMs
        let soon = Int64(clamping: now + UInt64(FixedChoices.messagesProfilePhotoMargin * 1000))
        let work = (try? await store.read { db -> (fetch: [Int64], owed: [String], aging: [String]) in
            (
                try Int64.fetchAll(
                    db, sql: "SELECT a.id FROM conversation c JOIN attachment a ON a.id = c.photo_pending_id WHERE a.state = 0 AND a.expires_at > ?", arguments: [Int64(now)]
                ),
                try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE kind = 1 AND state = 0 AND photo_repeat = 1"),
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT c.server_id FROM conversation c JOIN attachment a ON a.id = c.avatar_attachment_id
                        WHERE c.kind = 1 AND c.state = 0 AND c.photo_repeat = 0 AND a.state = 2 AND coalesce(a.expires_at, 0) < ?
                        """,
                    arguments: [soon]
                )
            )
        }) ?? (fetch: [], owed: [], aging: [])
        // Groups this device has no word about a photo for: a phone that ran a build from
        // before group photos refused the changes that came then, and an answer can be lost.
        // Asked at this check, a few times at most for a group.
        let wordless: [String] = (try? await store.read { db in
            try String.fetchAll(
                db, sql: "SELECT c.server_id FROM conversation c WHERE c.kind = 1 AND c.state = 0 AND c.photo_asked < ? AND \(Self.groupPhotoMissingSQL)",
                arguments: [FixedChoices.messagesGroupPhotoAsks, Int64(clamping: now)]
            )
        }) ?? []
        await askForGroupPhotos(wordless.compactMap(ID16.init(uuidString:)))
        for id in work.fetch { await fetchProfilePhoto(id) }
        for conversation in work.owed.compactMap(ID16.init(uuidString:)) { await repeatGroupPhoto(conversation) }
        for conversation in work.aging.compactMap(ID16.init(uuidString:)) where await keepsGroupPhoto(conversation) {
            await repeatGroupPhoto(conversation)
        }
    }

    // MARK: Asking for it

    /// A group (alias `c`) whose photo this device should ask for: it has no word about one, or
    /// the word names a picture that is neither shown here nor on its way (the ref the word
    /// came with had expired, or could not be fetched, and the repeat that would have brought
    /// another came first and was not taken). Its one argument is the time now.
    nonisolated static let groupPhotoMissingSQL = """
        (c.photo_seq = 0 OR (c.photo_hash IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM attachment a WHERE a.id = c.avatar_attachment_id AND a.state = 2
                          AND a.file_name = 'avatar-' || lower(hex(c.photo_hash)) || '.jpg')
          AND NOT EXISTS (SELECT 1 FROM attachment p WHERE p.id = c.photo_pending_id AND p.state = 0 AND p.expires_at > ?)))
        """

    /// A member's phone asked for the photo (`want_photo`): this account sends it again when it
    /// keeps it, at most once per `messagesGroupPhotoAnswerEvery` for a group. An ask inside
    /// that time is answered when it ends, not dropped.
    func answerGroupPhotoWanted(_ conversation: ID16) async {
        guard await keepsGroupPhoto(conversation) else { return }
        let now = nowMs
        let every = UInt64(FixedChoices.messagesGroupPhotoAnswerEvery * 1000)
        if let last = groupPhotoAnswered[conversation], now < last + every {
            guard groupPhotoAnswerOwed.insert(conversation).inserted else { return }
            let wait = TimeInterval(last + every - now) / 1000
            let epoch = sessionEpoch
            Task { [weak self, sleep = config.sleep] in
                await sleep(wait)
                await self?.answerOwedGroupPhoto(conversation, epoch: epoch)
            }
            return
        }
        // Asked again while that was looked up: one answer.
        if let last = groupPhotoAnswered[conversation], nowMs < last + every { return }
        groupPhotoAnswered[conversation] = nowMs
        await repeatGroupPhoto(conversation)
    }

    private func answerOwedGroupPhoto(_ conversation: ID16, epoch: Int) async {
        groupPhotoAnswerOwed.remove(conversation)
        guard sessionEpoch == epoch else { return }
        groupPhotoAnswered[conversation] = nil
        await answerGroupPhotoWanted(conversation)
    }

    /// Asks these groups for their photo, where this device has no word about it (or holds a
    /// word whose picture it could not get, `groupPhotoMissingSQL`) and has asked
    /// fewer than `messagesGroupPhotoAsks` times (a group that never had a photo has nothing
    /// to answer with, so the asking ends).
    func askForGroupPhotos(_ conversations: [ID16]) async {
        guard let store, let own, session?.enrolled == true else { return }
        var bodies: [(ID16, Data)] = []
        for conversation in conversations {
            guard let chain = await chain(of: conversation), chain.kind == .group, chain.sendRefusal(for: own.account) == nil else { continue }
            bodies.append((conversation, BodyEncoder.groupPhotoWanted(commit: chain.sendState.hash)))
        }
        guard !bodies.isEmpty else { return }
        let now = nowMs
        let asked = bodies
        let sent = await store.attempt("messages.askForGroupPhotos") { db -> Bool in
            var any = false
            for (conversation, body) in asked {
                guard let row = try db.int(
                    "SELECT c.id FROM conversation c WHERE c.server_id = ? AND c.kind = 1 AND c.state = 0 AND c.photo_asked < ? AND \(Self.groupPhotoMissingSQL)",
                    [conversation.uuidString, FixedChoices.messagesGroupPhotoAsks, Int64(clamping: now)]
                ) else { continue }
                let content = OutboxContent(body: body, envelopeClass: EnvelopeClass.control.rawValue, audience: .members)
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row, messageID: nil, nowMs: now, in: db)
                try db.execute(sql: "UPDATE conversation SET photo_asked = photo_asked + 1 WHERE id = ?", arguments: [row])
                any = true
            }
            return any
        }
        if sent == true { wakeOutbox() }
    }
}

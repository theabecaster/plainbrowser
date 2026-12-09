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
    /// The newest word wins, by `seq`. A new photo becomes the one on its way (the one shown
    /// stays until it is here); the same photo again (by its hash) changes nothing shown.
    /// Returns the attachment row to fetch.
    nonisolated static func applyGroupPhoto(
        _ photo: (ref: AttachmentRef, hash: Bytes32)?, conversation: Int64, by author: Int64, seq: UInt64, now: UInt64, in db: Database
    ) throws -> Int64? {
        guard let row = try Row.fetchOne(db, sql: "SELECT photo_seq, avatar_attachment_id, photo_pending_id FROM conversation WHERE id = ?", arguments: [conversation]),
              Int64(seq) > (row["photo_seq"] as Int64)
        else { return nil }
        let shown: Int64? = row["avatar_attachment_id"], pending: Int64? = row["photo_pending_id"]
        func drop(_ id: Int64?) throws {
            guard let id else { return }
            try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [id])
        }
        guard let photo else {
            try db.execute(
                sql: """
                    UPDATE conversation SET photo_seq = ?, photo_by = ?, photo_hash = NULL, avatar_attachment_id = NULL, photo_pending_id = NULL, photo_repeat = 0
                    WHERE id = ?
                    """,
                arguments: [Int64(seq), author, conversation]
            )
            try drop(shown)
            try drop(pending)
            return nil
        }
        let ref = photo.ref
        // Who set the photo stays who first named this picture: sending it again is not setting it.
        try db.execute(
            sql: """
                UPDATE conversation SET photo_seq = ?, photo_by = CASE WHEN photo_hash IS ? THEN coalesce(photo_by, ?) ELSE ? END, photo_hash = ?
                WHERE id = ?
                """,
            arguments: [Int64(seq), photo.hash.raw, author, author, photo.hash.raw, conversation]
        )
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
        guard usable else { return nil }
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
    /// `profilePhotoMaxBytes`), or removes it (nil). Any member may. The photo goes up first: a
    /// change that cannot reach the server is refused here and changes nothing, so this device
    /// never shows a photo the group does not get. Then, in one write, the photo shows here and
    /// its `group_meta` waits in the outbox.
    func setGroupPhoto(conversationID: String, jpeg: Data?) async throws {
        guard let own, let store, let conversation = ID16(uuidString: conversationID) else { throw MessagesError.notSignedIn }
        guard let chain = await chain(of: conversation), chain.kind == .group else { throw MessagesError.notFound }
        guard chain.sendRefusal(for: own.account) == nil else { throw MessagesError.notAllowed }
        let account = own.account

        guard let jpeg else {
            let now = nowMs
            let hash = chain.sendState.hash
            do {
                try await store.write("messages.removeGroupPhoto") { db -> Void in
                    guard let row = try Row.fetchOne(
                        db, sql: "SELECT id, photo_hash, avatar_attachment_id, photo_pending_id FROM conversation WHERE server_id = ? AND state = 0",
                        arguments: [conversation.uuidString]
                    ) else { throw MessagesError.notFound }
                    let id: Int64 = row["id"]
                    // No photo to remove: nothing is said.
                    guard (row["photo_hash"] as Data?) != nil || (row["avatar_attachment_id"] as Int64?) != nil else { return }
                    try db.execute(
                        sql: "UPDATE conversation SET photo_hash = NULL, photo_by = ?, avatar_attachment_id = NULL, photo_pending_id = NULL, photo_repeat = 0 WHERE id = ?",
                        arguments: [try db.contactID(account, nowMs: now), id]
                    )
                    for old in [row["avatar_attachment_id"] as Int64?, row["photo_pending_id"] as Int64?].compactMap({ $0 }) {
                        try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [old])
                    }
                    let content = OutboxContent(
                        body: BodyEncoder.groupPhoto(commit: hash, ref: nil, hash: nil), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
                    )
                    try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: id, messageID: nil, nowMs: now, in: db)
                }
            } catch { throw surfaced(error) }
            await publishAll()
            wakeOutbox()
            await sweepAttachmentFiles()
            return
        }

        // The picture as friends' photos are: a JPEG within the limit that ImageIO reads.
        guard let fitted = Self.fitPhoto(jpeg), fitted.count <= MessagesRules.profilePhotoMaxBytes, Self.imageType(fitted) == "image/jpeg",
              let size = Self.pixelSize(fitted), size.w <= 4096, size.h <= 4096
        else { throw MessagesError.notAllowed }
        let photoHash = Crypto.sha256(fitted)
        let uploaded: Uploaded
        do { uploaded = try await uploadSealed(fitted, conversation: conversation, kind: .image) } catch { throw surfaced(error) }
        guard let ref = uploaded.ref(w: size.w, h: size.h), let directory = attachmentsDirectory() else { throw MessagesError.notAllowed }
        let file = Self.avatarFile(photoHash)
        let path = directory.appending(path: file)
        do {
            if !FileManager.default.fileExists(atPath: path.path) { try fitted.write(to: path, options: .atomic) }
        } catch {
            Self.logFailure("messages.groupPhotoFile", error)
            throw MessagesError.notAllowed
        }
        // The membership may have moved while the photo went up: it is sealed at the state now
        // (and at the state it is posted at, `sealedContent`).
        guard let current = await self.chain(of: conversation), current.sendRefusal(for: account) == nil else { throw MessagesError.notAllowed }
        let commit = current.sendState.hash
        let now = nowMs
        do {
            try await store.write("messages.setGroupPhoto") { db -> Void in
                guard let row = try Row.fetchOne(
                    db, sql: "SELECT id, avatar_attachment_id, photo_pending_id FROM conversation WHERE server_id = ? AND state = 0", arguments: [conversation.uuidString]
                ) else { throw MessagesError.notFound }
                let id: Int64 = row["id"]
                try db.execute(
                    sql: """
                        INSERT INTO attachment (message_id, server_id, kind, direction, byte_size, sha256, key, mime, width, height, state, file_name, expires_at, updated_at)
                        VALUES (NULL, ?, 3, 0, ?, ?, ?, 'image/jpeg', ?, ?, 2, ?, ?, ?)
                        """,
                    arguments: [
                        uploaded.id.uuidString, Int64(uploaded.sealedSize), uploaded.sha256.raw, uploaded.key, Int64(size.w), Int64(size.h), file,
                        Int64(clamping: uploaded.expiresAt), Int64(now),
                    ]
                )
                let shown = db.lastInsertedRowID
                try db.execute(
                    sql: "UPDATE conversation SET avatar_attachment_id = ?, photo_pending_id = NULL, photo_hash = ?, photo_by = ?, photo_repeat = 0 WHERE id = ?",
                    arguments: [shown, photoHash.raw, try db.contactID(account, nowMs: now), id]
                )
                for old in [row["avatar_attachment_id"] as Int64?, row["photo_pending_id"] as Int64?].compactMap({ $0 }) {
                    try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [old])
                }
                let content = OutboxContent(
                    body: BodyEncoder.groupPhoto(commit: commit, ref: ref, hash: photoHash), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
                )
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: id, messageID: nil, nowMs: now, in: db)
            }
        } catch { throw surfaced(error) }
        copyAvatarForExtensions(fitted, name: photoHash.hex)
        await publishAll()
        wakeOutbox()
        await sweepAttachmentFiles()
    }

    // MARK: Sending it again

    /// The group's photo goes to the group again, as it stands on this device: someone was added,
    /// a member has a new phone, or the server's copy is about to go. Under the ref this device
    /// holds while the server keeps it `messagesProfilePhotoMargin` more; else a fresh upload of
    /// this device's own copy. Nothing goes unless this device shows the photo the newest word
    /// named (never an older one). A try that fails (no network, the day's uploads spent) is owed
    /// (`photo_repeat`) and made again at a later connect.
    func repeatGroupPhoto(_ conversation: ID16) async {
        guard let store, let own, session?.enrolled == true else { return }
        guard groupPhotoRepeats.insert(conversation).inserted else { return }
        defer { groupPhotoRepeats.remove(conversation) }
        guard let chain = await chain(of: conversation), chain.kind == .group, chain.sendRefusal(for: own.account) == nil else { return }
        struct Held: Sendable {
            let row: Int64, attachment: Int64, hash: Bytes32, file: String, mime: String, w: Int, h: Int
            let server: ID16?, key: Data?, digest: Bytes32?, size: Int, expires: UInt64
        }
        let held = (try? await store.read { db -> Held? in
            guard let r = try Row.fetchOne(
                db,
                sql: """
                    SELECT c.id, c.photo_hash, a.id AS attachment, a.file_name, a.mime, a.width, a.height, a.server_id, a.key, a.sha256, a.byte_size, a.expires_at
                    FROM conversation c JOIN attachment a ON a.id = c.avatar_attachment_id
                    WHERE c.server_id = ? AND c.kind = 1 AND c.state = 0 AND a.state = 2 AND a.kind = 3
                    """,
                arguments: [conversation.uuidString]
            ), let hash = (r["photo_hash"] as Data?).flatMap(Bytes32.init), let file: String = r["file_name"], file == Self.avatarFile(hash)
            else { return nil }
            return Held(
                row: r["id"], attachment: r["attachment"], hash: hash, file: file, mime: r["mime"] ?? "image/jpeg", w: Int((r["width"] as Int64?) ?? 0),
                h: Int((r["height"] as Int64?) ?? 0), server: (r["server_id"] as String?).flatMap(ID16.init(uuidString:)), key: r["key"],
                digest: (r["sha256"] as Data?).flatMap(Bytes32.init), size: Int(r["byte_size"] as Int64),
                expires: UInt64(max(0, (r["expires_at"] as Int64?) ?? 0))
            )
        }) ?? nil
        guard let held else {
            // No photo here to send (none, or one this device could not fetch): nothing is owed.
            await store.attempt("messages.groupPhotoNotOwed") { db -> Void in
                try db.execute(sql: "UPDATE conversation SET photo_repeat = 0 WHERE server_id = ? AND photo_repeat != 0", arguments: [conversation.uuidString])
            }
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
                "SELECT 1 FROM conversation WHERE id = ? AND state = 0 AND avatar_attachment_id = ? AND photo_hash = ?", [held.row, held.attachment, held.hash.raw]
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
                body: BodyEncoder.groupPhoto(commit: commit, ref: ref, hash: held.hash), envelopeClass: EnvelopeClass.control.rawValue, audience: .members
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
        for id in work.fetch { await fetchProfilePhoto(id) }
        for conversation in work.owed.compactMap(ID16.init(uuidString:)) { await repeatGroupPhoto(conversation) }
        for conversation in work.aging.compactMap(ID16.init(uuidString:)) where await keepsGroupPhoto(conversation) {
            await repeatGroupPhoto(conversation)
        }
    }
}

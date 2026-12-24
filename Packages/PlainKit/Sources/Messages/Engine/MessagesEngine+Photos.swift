import BrowserCore
import Foundation
import ImageIO
import MessagesCore
import PlainSQLite
import UniformTypeIdentifiers

// Profile photos between friends (docs/messages-protocol.md §9 `profile`, docs/decisions.md
// "Messages: profile photos"). The photo goes to each conversation as a sealed attachment beside
// the name; the server holds only ciphertext, for 30 days. A sender sends the same ref again while
// it has `messagesProfilePhotoMargin` left and uploads a fresh one after; a friend keeps the photo
// it fetched until a newer profile changes or removes it, so the server's 30 days never take it
// away.
extension MessagesEngine {
    // MARK: Sending

    /// The photo as friends get it: this device's copy of the account's photo when it is an
    /// image within `profilePhotoMaxBytes`.
    struct FriendPhoto: Sendable {
        let jpeg: Data
        let hash: Bytes32
        let w: Int
        let h: Int
    }

    func photoForFriends() -> FriendPhoto? {
        guard let jpeg = ownPhoto(), jpeg.count <= MessagesRules.profilePhotoMaxBytes, let size = Self.pixelSize(jpeg) else { return nil }
        return FriendPhoto(jpeg: jpeg, hash: Crypto.sha256(jpeg), w: size.w, h: size.h)
    }

    /// A photo too big for friends (one kept from before the limit) made to fit: the same
    /// square, smaller, at falling quality. Nil when it can't be read.
    nonisolated static func fitPhoto(_ jpeg: Data) -> Data? {
        guard jpeg.count > MessagesRules.profilePhotoMaxBytes else { return jpeg }
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: FixedChoices.profilePhotoSide,
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        for quality in [0.8, 0.6, 0.4, 0.25] {
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), out.length <= MessagesRules.profilePhotoMaxBytes { return out as Data }
        }
        return nil
    }

    /// Sends this account's name and photo to a conversation once (names and photos never reach
    /// the server in the clear, protocol §9 `profile`). `profile_sent`: 0 owed, 1 sent, 2 the
    /// name went and the photo is still owed. A photo this device already sent here goes again
    /// under the same ref while the server keeps it long enough; otherwise it is uploaded first,
    /// off this call, and the profile goes after.
    /// `removed`: the person just removed the photo here, so `no_avatar` goes even where this
    /// device never sent one (another phone of the account did).
    /// `withMessage`: a message of this account's goes with it. A DM this account asked for and
    /// the other side has not answered (`outgoing_request`) hears the name only with a message
    /// (a request shows who wrote, protocol §9 `profile`); a bare Add, a rename or a new phone of
    /// theirs tells a stranger nothing, and the name goes when they accept (`request_accepted`).
    /// False only when its write failed: nothing was queued or marked.
    @discardableResult
    func sendProfileIfNeeded(_ conversation: ID16, removed: Bool = false, withMessage: Bool = false) async -> Bool {
        guard let store, let session else { return true }
        let name = session.profileName
        let photo = photoForFriends()
        let now = nowMs
        let margin = UInt64(FixedChoices.messagesProfilePhotoMargin * 1000)
        // Whether the DM waits, as of now; `mayPost` decides again when the item is posted.
        let waits = waitsSQL()
        // Lost, `profile_sent` still says what is owed, and the next message, connect or photo
        // check sends it; an announcement tries again itself (`resumeProfileAnnounce`).
        let needsUpload = await store.attempt("messages.profileQueue") { db -> Bool in
            guard let row = try Row.fetchOne(
                db, sql: """
                    SELECT c.id, c.profile_sent, c.state, \(waits) AS waits, c.profile_photo_ref, c.profile_photo_hash, c.profile_photo_expires
                    FROM conversation c WHERE c.server_id = ?
                    """,
                arguments: [conversation.uuidString]
            ), (row["state"] as Int64) == StoredConversationState.active.rawValue,
            withMessage || (row["waits"] as Int64) == 0,
            // Never to a DM whose other member this account blocked: the server drops it, and
            // nothing here relies on the server for that.
            try db.int(
                """
                SELECT 1 FROM conversation c JOIN contact p ON p.id = c.peer_contact_id JOIN block b ON b.account_id = p.account_id
                WHERE c.id = ? AND c.kind = 0
                """,
                [row["id"] as Int64]
            ) == nil
            else { return false }
            let sent: Int64 = row["profile_sent"]
            guard sent != 1 else { return false }
            let sentHash: Data? = row["profile_photo_hash"]
            let wording: BodyEncoder.ProfilePhoto
            if let photo {
                let expires = UInt64(max(0, (row["profile_photo_expires"] as Int64?) ?? 0))
                guard sentHash == photo.hash.raw, let ref: Data = row["profile_photo_ref"], expires > now + margin else { return true }
                wording = .photo(ref)
            } else {
                // Nothing to say: no name, no photo, and no photo said here before.
                guard !name.isEmpty || sentHash != nil || removed else { return false }
                wording = .none
            }
            let content = OutboxContent(
                body: BodyEncoder.profile(name: name, photo: wording), envelopeClass: EnvelopeClass.control.rawValue, audience: .members,
                withMessage: withMessage ? true : nil
            )
            try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: row["id"], messageID: nil, nowMs: now, in: db)
            try db.execute(sql: "UPDATE conversation SET profile_sent = 1 WHERE id = ?", arguments: [row["id"] as Int64])
            if photo == nil {
                try db.execute(
                    sql: "UPDATE conversation SET profile_photo_ref = NULL, profile_photo_hash = NULL, profile_photo_expires = NULL WHERE id = ?",
                    arguments: [row["id"] as Int64]
                )
            }
            return false
        }
        if needsUpload == true, let s = scope {
            if !s.photoUploadQueue.contains(conversation) { s.photoUploadQueue.append(conversation) }
            if withMessage { s.photoUploadsWithMessage.insert(conversation) }
            if !s.photoUploading {
                let key = s.key
                Self.$bound.withValue(key) {
                    LifecycleGateContext.$heldEngines.withValue([]) {
                        _ = Task { await self.runPhotoUploads() }
                    }
                }
            }
        }
        wakeOutbox()
        return needsUpload != nil
    }

    /// The profile goes to a conversation again (people were added): the photo under the ref
    /// already sent there while the server keeps it.
    func resendProfile(to conversation: ID16) async {
        await store?.attempt("messages.profileAgain") { db -> Void in
            try db.execute(sql: "UPDATE conversation SET profile_sent = 0 WHERE server_id = ? AND profile_sent = 1", arguments: [conversation.uuidString])
        }
        await sendProfileIfNeeded(conversation)
    }

    /// Uploads waiting photos one at a time (a photo change reaches every conversation, and the
    /// server counts 200 uploads a day).
    private func runPhotoUploads() async {
        guard !photoUploading else { return }
        photoUploading = true
        defer { photoUploading = false }
        while !photoUploadQueue.isEmpty {
            let conversation = photoUploadQueue.removeFirst()
            await uploadProfilePhoto(conversation, withMessage: photoUploadsWithMessage.remove(conversation) != nil)
        }
    }

    private func uploadProfilePhoto(_ conversation: ID16, withMessage: Bool) async {
        guard let s = scope, let startStore = s.store, let startToken = s.token else { return }
        guard let photo = photoForFriends() else {
            // Removed meanwhile: the plain path says so.
            await sendProfileIfNeeded(conversation)
            return
        }
        // Asked for twice (a message, then the accept) while an upload ran: the first one sent it.
        let sent = try? await startStore.read { db in
            try db.int("SELECT profile_sent FROM conversation WHERE server_id = ?", [conversation.uuidString])
        }
        guard s.live, startStore.sameLease(s.store), s.token == startToken else { return }
        if sent == 1 { return }
        let sessionKey = s.key
        var uploaded: Uploaded?
        // Already up, from a try whose write failed.
        if let kept = s.profilePhotoUploaded.removeValue(forKey: conversation), kept.hash == photo.hash,
           kept.uploaded.expiresAt > nowMs + UInt64(FixedChoices.messagesProfilePhotoMargin * 1000) {
            uploaded = kept.uploaded
        }
        do {
            if uploaded == nil { uploaded = try await uploadSealed(photo.jpeg, conversation: conversation, kind: .image) }
        } catch {
            handleBestEffortSessionError(error, session: sessionKey, token: startToken)
            // A request not yet accepted (`request_pending`), the day's quota, no network: the
            // name goes now and the photo at the next try (`checkProfilePhotos`).
            Self.logFailure("messages.profilePhotoUpload", error)
        }
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore), s.token == startToken else { return }
        // Changed while it went up: decide again with the new one.
        guard photoForFriends()?.hash == photo.hash, let stored = s.stored else {
            await sendProfileIfNeeded(conversation)
            return
        }
        let name = stored.profileName
        let now = nowMs
        let ref = uploaded?.ref(w: photo.w, h: photo.h)
        let expiresAt = uploaded?.expiresAt
        // Decided again, as at the start: the DM may wait now.
        let waits = waitsSQL(), goesWith: Bool? = withMessage ? true : nil
        let queued: Void? = await writeStore.attempt("messages.profilePhotoQueue") { db -> Void in
            guard let row = try Row.fetchOne(db, sql: "SELECT c.id, c.profile_sent, c.state, \(waits) AS waits FROM conversation c WHERE c.server_id = ?", arguments: [conversation.uuidString]),
                  (row["state"] as Int64) == StoredConversationState.active.rawValue,
                  withMessage || (row["waits"] as Int64) == 0,
                  // Blocked while the photo went up: nothing is told (as `sendProfileIfNeeded`).
                  try db.int(
                      """
                      SELECT 1 FROM conversation c JOIN contact p ON p.id = c.peer_contact_id JOIN block b ON b.account_id = p.account_id
                      WHERE c.id = ? AND c.kind = 0
                      """,
                      [row["id"] as Int64]
                  ) == nil
            else { return }
            let sent: Int64 = row["profile_sent"]
            guard sent != 1 else { return }
            let rowID: Int64 = row["id"]
            if let ref, let expiresAt {
                let content = OutboxContent(
                    body: BodyEncoder.profile(name: name, photo: .photo(ref)), envelopeClass: EnvelopeClass.control.rawValue, audience: .members, withMessage: goesWith
                )
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: rowID, messageID: nil, nowMs: now, in: db)
                try db.execute(
                    sql: "UPDATE conversation SET profile_sent = 1, profile_photo_ref = ?, profile_photo_hash = ?, profile_photo_expires = ? WHERE id = ?",
                    arguments: [ref, photo.hash.raw, Int64(expiresAt), rowID]
                )
            } else if sent == 0 {
                // The name once, saying nothing of the photo: friends keep the one they show.
                let content = OutboxContent(
                    body: BodyEncoder.profile(name: name, photo: .unchanged), envelopeClass: EnvelopeClass.control.rawValue, audience: .members, withMessage: goesWith
                )
                try Self.enqueue(content, kind: .control, clientID: Identifiers.makeClientID(nowMs: now), conversationRow: rowID, messageID: nil, nowMs: now, in: db)
                try db.execute(sql: "UPDATE conversation SET profile_sent = 2 WHERE id = ?", arguments: [rowID])
            }
        }
        guard s.live, startStore.sameLease(s.store), s.token == startToken else { return }
        if queued == nil {
            if let uploaded { s.profilePhotoUploaded[conversation] = (photo.hash, uploaded) }
            oweProfileAnnounce(removed: false, marked: true)
        }
        wakeOutbox()
    }

    /// At a connect, at most every `messagesProfilePhotoCheck`: photos owed to conversations (a
    /// refusal held them back) and photos whose ref the server deletes within the margin go
    /// again, and friends' photos that could not be fetched are fetched.
    func checkProfilePhotos() async {
        guard let store, session?.enrolled == true else { return }
        let now = nowMs
        if let at = photoCheckAt, now - min(now, at) < UInt64(FixedChoices.messagesProfilePhotoCheck * 1000) { return }
        photoCheckAt = now
        let soon = Int64(now + UInt64(FixedChoices.messagesProfilePhotoMargin * 1000))
        let hasPhoto = photoForFriends() != nil
        let work = await store.attempt("messages.photoCheck") { db -> (send: [String], fetch: [Int64]) in
            // Once per device: conversations that heard the name before photos went to friends
            // (an update from a build without them) get the photo too.
            if try db.engineValue("photos.backfilled") == nil {
                try db.setEngineValue("photos.backfilled", Data([1]))
                if hasPhoto {
                    try db.execute(sql: "UPDATE conversation SET profile_sent = 2 WHERE state = 0 AND profile_sent = 1 AND profile_photo_hash IS NULL")
                }
            }
            let send = try String.fetchAll(
                db,
                sql: "SELECT server_id FROM conversation WHERE state = 0 AND (profile_sent = 2 OR (profile_sent = 1 AND profile_photo_expires < ?))",
                arguments: [soon]
            )
            try db.execute(sql: "UPDATE conversation SET profile_sent = 0 WHERE state = 0 AND profile_sent = 1 AND profile_photo_expires < ?", arguments: [soon])
            let fetch = try Int64.fetchAll(
                db, sql: "SELECT a.id FROM contact c JOIN attachment a ON a.id = c.photo_pending_id WHERE a.state = 0 AND a.expires_at > ?", arguments: [Int64(now)]
            )
            return (send, fetch)
        }
        for c in (work?.send ?? []).compactMap(ID16.init(uuidString:)) { await sendProfileIfNeeded(c) }
        for id in work?.fetch ?? [] { await fetchProfilePhoto(id) }
        await checkGroupPhotos()
    }

    /// A message from someone else in a conversation that still owes this account's photo: the
    /// other side may have accepted the request that held it back, so it goes again now.
    func retryOwedPhoto(_ conversation: ID16) {
        Task { await self.sendProfileIfNeeded(conversation) }
    }

    // MARK: Receiving

    /// A friend's `profile` says something about their photo: the newest word wins, by the
    /// envelope's server time, as for names. A new photo becomes the one on its way (the shown
    /// one stays until it is here); none removes both. Returns the attachment row to fetch.
    nonisolated static func applyProfilePhoto(_ photo: Body.ProfilePhoto, contact: Int64, at: UInt64, now: UInt64, in db: Database) throws -> Int64? {
        guard photo != .unchanged,
              let row = try Row.fetchOne(db, sql: "SELECT photo_at, avatar_attachment_id, photo_pending_id FROM contact WHERE id = ?", arguments: [contact]),
              Int64(at) >= (row["photo_at"] as Int64)
        else { return nil }
        let shown: Int64? = row["avatar_attachment_id"], pending: Int64? = row["photo_pending_id"]
        try db.execute(sql: "UPDATE contact SET photo_at = ? WHERE id = ?", arguments: [Int64(at), contact])
        switch photo {
        case .unchanged:
            return nil
        case .none:
            try db.execute(sql: "UPDATE contact SET avatar_attachment_id = NULL, photo_pending_id = NULL WHERE id = ?", arguments: [contact])
            for id in [shown, pending].compactMap({ $0 }) {
                try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [id])
            }
            return nil
        case .photo(let ref):
            func names(_ id: Int64?) throws -> Bool {
                guard let id else { return false }
                return try String.fetchOne(db, sql: "SELECT server_id FROM attachment WHERE id = ?", arguments: [id]) == ref.id.uuidString
            }
            // The same ref again (sent to a new member, a friend's new phone): nothing to fetch.
            if try names(pending) { return nil }
            if try names(shown) {
                // The newest word is the photo shown: an older one on its way never replaces it.
                if let pending {
                    try db.execute(sql: "UPDATE contact SET photo_pending_id = NULL WHERE id = ?", arguments: [contact])
                    try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [pending])
                }
                return nil
            }
            // Only a picture this device would keep: a JPEG or PNG within the limit (§9), not yet
            // deleted.
            let limit = UInt64(AttachmentCipher.sealedLength(plaintextLength: MessagesRules.profilePhotoMaxBytes))
            guard ref.type == .jpeg || ref.type == .png, ref.size <= limit, ref.expiresAt > now else { return nil }
            if let pending { try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [pending]) }
            try db.execute(
                sql: """
                    INSERT INTO attachment (message_id, server_id, kind, direction, byte_size, sha256, key, mime, width, height, state, expires_at, updated_at)
                    VALUES (NULL, ?, 3, 0, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                    """,
                arguments: [
                    ref.id.uuidString, Int64(ref.size), ref.sha256.raw, ref.key, ref.type.rawValue, Int64(ref.w), Int64(ref.h), Int64(ref.expiresAt), Int64(now),
                ]
            )
            let id = db.lastInsertedRowID
            try db.execute(sql: "UPDATE contact SET photo_pending_id = ? WHERE id = ?", arguments: [id, contact])
            return id
        }
    }

    /// Fetches, checks and opens a friend's photo, then shows it in place of the one before. A
    /// newer profile that came meanwhile wins: this one is then dropped.
    func fetchProfilePhoto(_ id: Int64) async {
        guard let s = scope, let startStore = s.store, let token = s.token else { return }
        let sessionKey = s.key
        let now = nowMs
        struct Stored: Sendable {
            let server: ID16, key: Data, digest: Bytes32, size: Int, expires: UInt64, mime: String
        }
        guard let row = (try? await startStore.read({ db -> Stored? in
            guard let r = try Row.fetchOne(
                db, sql: "SELECT server_id, byte_size, sha256, key, expires_at, mime FROM attachment WHERE id = ? AND kind = 3 AND state = 0", arguments: [id]
            ), let server = ID16(uuidString: r["server_id"]), let key: Data = r["key"], let digest = (r["sha256"] as Data?).flatMap(Bytes32.init)
            else { return nil }
            return Stored(
                server: server, key: key, digest: digest, size: Int(r["byte_size"] as Int64), expires: UInt64(max(0, r["expires_at"] as Int64)),
                mime: r["mime"] ?? ""
            )
        })) ?? nil, s.live
        else { return }
        // A row id can be used again after a delete: every step names the attachment's own id too.
        let server = row.server, key = row.key, digest = row.digest, size = row.size
        guard s.photoFetches.insert(server).inserted else { return }
        defer { s.photoFetches.remove(server) }
        func mark(_ state: Int64) async {
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
            let cleared = await writeStore.attempt("messages.friendPhoto") { db -> Bool in
                try db.execute(
                    sql: "UPDATE attachment SET state = ?, updated_at = ? WHERE id = ? AND server_id = ? AND state = 0",
                    arguments: [state, Int64(now), id, server.uuidString]
                )
                // A group's newest photo failed for good: the one before it is not the photo the
                // group's word names, so it goes too, and the group shows none until a ref
                // that works comes. Every phone that holds the word then shows the same.
                guard db.changesCount > 0, let group = try Row.fetchOne(
                    db, sql: "SELECT id, avatar_attachment_id FROM conversation WHERE photo_pending_id = ? AND avatar_attachment_id IS NOT NULL", arguments: [id]
                ) else { return false }
                try db.execute(sql: "UPDATE conversation SET avatar_attachment_id = NULL WHERE id = ?", arguments: [group["id"] as Int64])
                try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [group["avatar_attachment_id"] as Int64])
                return true
            }
            if cleared == true, s.live {
                await publishAll()
                await sweepAttachmentFiles()
            }
        }
        guard row.expires > now else { return await mark(4) }
        var isGroup = false
        // However a group photo's fetch ends (shown or not, thrown or not), the App Group then
        // holds exactly the avatars the store names now: a copy made a moment before the chat
        // was deleted, or for a photo no longer wanted, does not stay. Forced: the snapshot's
        // inputs may not have changed.
        defer { if isGroup, s.live { _ = Self.$bound.withValue(sessionKey) { Task { await self.writeTrustSnapshotIfNeeded(force: true) } } } }
        // Signed object-storage URL responses stay distinct from authenticated Messages API errors:
        // a bucket 401/403 is never a Messages session refusal (C3/A3).
        enum BucketError: Error {
            case transient
            case http(Int)
        }
        do {
            guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return }
            // A group's photo is the one its `group_meta` named by hash, or it is dropped for
            // good (`mark(3)` below): a ref never shows another picture than the one it promised.
            let named: Data?
            let group: (hash: Data?, state: Int64)?
            do {
                group = try await readStore.read { db in
                    try Row.fetchOne(db, sql: "SELECT photo_hash, state FROM conversation WHERE photo_pending_id = ?", arguments: [id])
                        .map { (hash: $0["photo_hash"] as Data?, state: $0["state"] as Int64) }
                }
                named = group?.hash
            } catch {
                // This device's own failure says nothing about the photo: tried again at the next check.
                Self.logFailure("messages.profilePhotoRead", error)
                return
            }
            isGroup = group != nil
            // Nothing of a group is fetched before this account accepted it (its picture comes
            // at Accept, `fetchPendingGroupPhotos`), and nothing for a chat that is gone.
            if let group, group.state != StoredConversationState.active.rawValue { return }
            guard s.live, let directory = attachmentsDirectory() else { return }
            // This device set this photo: its own copy is under the picture's name, and the ref
            // is its own upload, so nothing is downloaded. Anyone else's ref is downloaded and
            // opened: one that does not hold the picture is never kept or sent on.
            var plain: Data?
            if let named, let hash = Bytes32(named), s.groupPhotoUploads.removeValue(forKey: server) == hash, let held = try? Data(contentsOf: directory.appending(path: Self.avatarFile(hash))), Crypto.sha256(held) == hash {
                plain = held
            }
            if plain == nil {
                let answer: Wire.AttachmentDownloadResponse = try await api.call("GET", "/v1/attachments/\(server.uuidString)", token: token)
                guard s.live else { return }
                guard let url = URL(string: answer.url) else { throw BucketError.transient }
                // No further than the sealed size the ref states (round 2 security minor).
                let (object, response) = try await config.transport.data(for: URLRequest(url: url), limit: size)
                guard s.live else { return }
                guard response.statusCode == 200 else { throw BucketError.http(response.statusCode) }
                plain = try AttachmentCipher.open(object, key: key, expectedSize: size, expectedSHA256: digest)
            }
            // Never trusted as an image until ImageIO reads its size and its format is the one
            // the ref states; a sane size only.
            guard let plain, plain.count <= MessagesRules.profilePhotoMaxBytes, Self.imageType(plain) == row.mime,
                  let px = Self.pixelSize(plain), px.w <= 4096, px.h <= 4096
            else { throw MessagesError.notAllowed }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
            let plainHash = Crypto.sha256(plain)
            let hex = plainHash.hex
            if let named, named != plainHash.raw { throw MessagesError.notAllowed }
            let file = "avatar-\(hex).jpg"
            let path = directory.appending(path: file)
            let shown: Bool
            let landedBox = Landed()
            // From here a failure is this device's own (the disk, the store): the photo is the
            // right one, and it is tried again at the next check, never dropped.
            do {
                // The file under this name is this picture, or it is replaced: the name is the
                // picture's hash, and what shows is read from the file.
                if (try? Data(contentsOf: path)).map({ Crypto.sha256($0) }) != plainHash {
                    try plain.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
                shown = try await writeStore.write { db -> Bool in
                    guard try db.int("SELECT 1 FROM attachment WHERE id = ? AND server_id = ?", [id, server.uuidString]) != nil else { return false }
                    // A group's photo (`MessagesEngine+GroupPhoto.swift`): the same steps on its row.
                    if let group = try Row.fetchOne(
                        db, sql: "SELECT id, state, photo_hash, avatar_attachment_id FROM conversation WHERE photo_pending_id = ?", arguments: [id]
                    ) {
                        // Another photo was named while this one came, or the chat was deleted,
                        // left or is a request again: it is not the group's to show.
                        guard (group["photo_hash"] as Data?) == plainHash.raw, (group["state"] as Int64) == StoredConversationState.active.rawValue
                        else { return false }
                        let old: Int64? = group["avatar_attachment_id"]
                        try db.execute(sql: "UPDATE attachment SET state = 2, file_name = ?, updated_at = ? WHERE id = ?", arguments: [file, Int64(now), id])
                        // The picture is here, and the server holds this copy until its ref says.
                        try db.execute(
                            sql: """
                                UPDATE conversation SET avatar_attachment_id = ?, photo_pending_id = NULL,
                                  photo_fresh_until = max(photo_fresh_until, (SELECT coalesce(expires_at, 0) FROM attachment WHERE id = ?))
                                WHERE id = ?
                                """,
                            arguments: [id, id, group["id"] as Int64]
                        )
                        if let old, old != id { try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [old]) }
                        landedBox.row = group["id"] as Int64
                        return true
                    }
                    guard let contact = try db.int("SELECT id FROM contact WHERE photo_pending_id = ?", [id]) else { return false }
                    let old = try db.int("SELECT avatar_attachment_id FROM contact WHERE id = ?", [contact])
                    try db.execute(sql: "UPDATE attachment SET state = 2, file_name = ?, updated_at = ? WHERE id = ?", arguments: [file, Int64(now), id])
                    try db.execute(sql: "UPDATE contact SET avatar_attachment_id = ?, photo_pending_id = NULL WHERE id = ?", arguments: [id, contact])
                    if let old, old != id { try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [old]) }
                    return true
                }
            } catch {
                Self.logFailure("messages.profilePhotoKeep", error)
                // Nothing names the file written above: it goes (unless a row does name it),
                // and it is fetched again at the next check.
                await dropUnusedPhotoFile(file)
                await writeTrustSnapshotIfNeeded(force: true)
                return
            }
            guard s.live else { return }
            // The row names the file from now on. A sweep that ran while the write above waited
            // may have removed it (the same picture's file had just been left by a group or a
            // friend, and no row named it yet): written again, so what the row names is there.
            if shown, (try? Data(contentsOf: path)).map({ Crypto.sha256($0) }) != plainHash {
                do { try plain.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) } catch {
                    Self.logFailure("messages.profilePhotoKeep", error)
                }
            }
            // In the App Group only once the store says the photo is still wanted (the chat may
            // have been deleted while it came).
            if shown { copyAvatarForExtensions(plain, name: hex) }
            // Shown or not, the lists go out: what the App Group holds is then what they name
            // (a copy made for a photo that was replaced or deleted meanwhile leaves).
            await publishAll()
            if shown {
                await sweepAttachmentFiles()
                if let row = landedBox.row { await groupPhotoLanded(row) }
            } else {
                // Not this group's or friend's photo any more: its file goes unless a row names it,
                // and the App Group holds exactly what the snapshot names.
                await dropUnusedPhotoFile(file)
                await writeTrustSnapshotIfNeeded(force: true)
            }
        } catch BucketError.transient {
            // Tried again at the next check.
            Self.logFailure("messages.profilePhotoFetch", APIError.transport)
        } catch BucketError.http(let status) where status == 410 || status == 404 {
            await mark(4)
        } catch BucketError.http(let status) where status == 403 && isGroup {
            await mark(4)
        } catch BucketError.http(let status) where status >= 500 || status == 429 || status == 401 || status == 403 {
            // Bucket response, never a Messages session refusal: tried again at the next check.
            Self.logFailure("messages.profilePhotoFetchRefused", APIError.transport)
        } catch is BucketError {
            await mark(3)
        } catch let error as APIError where error.isUnknownOutcome {
            // Tried again at the next check.
            Self.logFailure("messages.profilePhotoFetch", error)
        } catch let error as APIError where error.status == 401 || error.code == "session_invalid" || error.code == "account_banned" || error.code == "upgrade_required" {
            handleBestEffortSessionError(error, session: sessionKey, token: token)
            Self.logFailure("messages.profilePhotoFetchRefused", error)
        } catch let error as APIError where error.status == 410 || error.status == 404 {
            await mark(4)
        } catch let error as APIError where error.status == 403 && isGroup {
            // A group photo's ref the server will not serve to this device (not this
            // conversation's, or its object is gone): no later try will get it. Failed, so that
            // another ref takes its place and the picture is asked for.
            await mark(4)
        } catch let error as APIError where error.status == 401 || error.status == 403 || error.status == 429 {
            // A session to renew, a wait: tried again at the next check.
            Self.logFailure("messages.profilePhotoFetchRefused", error)
        } catch is URLError {
            // No network, a timeout: tried again at the next check.
        } catch {
            // Not the photo the ref promised: dropped for good.
            await mark(3)
        }
    }

    /// The group whose picture a fetch just stored, out of its store transaction.
    final class Landed: @unchecked Sendable { var row: Int64? }

    /// The MIME type ImageIO reads from the bytes themselves (`image/jpeg`, `image/png`), or nil.
    nonisolated static func imageType(_ data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source) as String?,
              let mime = UTType(type)?.preferredMIMEType
        else { return nil }
        return mime
    }

    // MARK: Publishing

    /// Every photo this device holds, its own included, for the interface's avatars: friends by
    /// account id, and groups' photos by conversation id (both lowercase UUIDs; `friends` holds
    /// both).
    func publishPhotos(friends: [(account: String, file: String)]) {
        guard let own else { return }
        var files = [String: ProfilePhotoFile]()
        if let directory = store?.directory?.appending(path: "Attachments") {
            var missing: [String] = []
            for f in friends where f.file.hasPrefix("avatar-") && f.file.hasSuffix(".jpg") {
                let url = directory.appending(path: f.file)
                // A row that says the picture is here while its file is not (it should never
                // be; a second line behind the sweep's own care): not shown, and fetched again.
                guard FileManager.default.fileExists(atPath: url.path) else {
                    missing.append(f.file)
                    continue
                }
                let id = String(f.file.dropFirst("avatar-".count).dropLast(".jpg".count))
                files[f.account.lowercased()] = ProfilePhotoFile(url: url, id: id)
            }
            if !missing.isEmpty { Task { await self.refetchPhotos(missing: missing) } }
        }
        if let url = ownPhotoURL, let photo = ownPhoto() {
            files[own.account.uuidString.lowercased()] = ProfilePhotoFile(url: url, id: Crypto.sha256(photo).hex)
        }
        guard files != photosPublished else { return }
        photosPublished = files
        emit(.photos(files))
    }

    /// Photos whose row says "here" and whose file is gone are made "to fetch" again (the state
    /// a photo has before its first download: the row not yet stored, and on its way for its
    /// friend or group), and fetched. While the server still has the copy the picture is back
    /// in a moment; past that it fails like any fetch, and the friend shows their initial (a
    /// group, none) until the photo is sent again.
    func refetchPhotos(missing files: [String]) async {
        guard let store, let directory = attachmentsDirectory() else { return }
        let now = nowMs
        let ids = await store.attempt("messages.refetchMissingPhotos") { db -> [Int64] in
            var ids: [Int64] = []
            for file in files where !FileManager.default.fileExists(atPath: directory.appending(path: file).path) {
                for id in try Int64.fetchAll(db, sql: "SELECT id FROM attachment WHERE kind = 3 AND state = 2 AND file_name = ?", arguments: [file]) {
                    try db.execute(sql: "UPDATE attachment SET state = 0, file_name = NULL, updated_at = ? WHERE id = ?", arguments: [Int64(now), id])
                    for table in ["contact", "conversation"] {
                        // What was already on its way gives way to this one.
                        for old in try Int64.fetchAll(
                            db, sql: "SELECT photo_pending_id FROM \(table) WHERE avatar_attachment_id = ? AND photo_pending_id IS NOT NULL AND photo_pending_id != ?",
                            arguments: [id, id]
                        ) {
                            try db.execute(sql: "DELETE FROM attachment WHERE id = ? AND kind = 3", arguments: [old])
                        }
                        try db.execute(sql: "UPDATE \(table) SET photo_pending_id = ?, avatar_attachment_id = NULL WHERE avatar_attachment_id = ?", arguments: [id, id])
                    }
                    ids.append(id)
                }
            }
            return ids
        } ?? []
        for id in ids { await fetchProfilePhoto(id) }
    }

    // MARK: For the extensions (protocol §14)

    /// A small copy in the App Group for the notification's sender picture, named by its
    /// SHA-256 (a reader checks the name against the bytes).
    func copyAvatarForExtensions(_ bytes: Data, name: String) {
        guard scope != nil, let files = config.shared, bytes.count <= MessagesRules.snapshotAvatarMaxBytes else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: files.avatars, withIntermediateDirectories: true)
        let url = files.avatars.appending(path: name)
        guard !fm.fileExists(atPath: url.path) else { return }
        try? bytes.write(to: url, options: .atomic)
        #if os(iOS)
        try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }

    /// The App Group's avatars become exactly `names`: a missing copy is made again from the
    /// stored photo, and a photo no friend shows any more leaves.
    func keepExtensionAvatars(_ names: [String: String]) {
        guard let s = scope, let files = config.shared else { return }
        let fm = FileManager.default
        let attachments = s.store?.directory?.appending(path: "Attachments")
        for (name, file) in names where !fm.fileExists(atPath: files.avatars.appending(path: name).path) {
            if let bytes = attachments.flatMap({ try? Data(contentsOf: $0.appending(path: file)) }) { copyAvatarForExtensions(bytes, name: name) }
        }
        for file in (try? fm.contentsOfDirectory(atPath: files.avatars.path)) ?? [] where names[file] == nil {
            try? fm.removeItem(at: files.avatars.appending(path: file))
        }
    }
}

import BrowserCore
import Foundation
import ImageIO
import MessagesCore
import PlainSQLite
import UniformTypeIdentifiers

// Photos, videos and files (protocol §9 `media` and `file`, wire §9, storage §12). A send stores
// the message, its attachment rows and its outbox item at once (S6.13), then each item is prepared,
// encrypted to a file and uploaded, one after another; once every one is finalized the body is
// written and the outbox item becomes ready. Received ones are rows first and bytes after the
// batch: photos and small videos load by themselves, larger videos and files on a tap (S12.3).
// Preparing, sealing and opening run off the engine's actor.
extension MessagesEngine {
    /// `Attachments/`: stored files (decrypted, S12.2), and `Outgoing/` under it for files on their
    /// way up.
    func attachmentsFolder() -> URL? {
        guard let store else { return nil }
        let directory = (store.directory ?? scratchFolder).appending(path: "Attachments")
        try? FileManager.default.createDirectory(at: directory.appending(path: "Outgoing"), withIntermediateDirectories: true)
        return directory
    }

    /// `scratch/staging-<generation>`: created on the first media operation and removed when the
    /// session retires.
    func ensureStagingFolder(for session: AccountSession, base: URL) -> URL {
        if let existing = session.stagingFolder {
            try? FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
            return existing
        }
        let folder = base.appending(path: "scratch/staging-\(session.key.generation)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        session.stagingFolder = folder
        return folder
    }

    /// Emptied of anything an hour old at launch.
    func transfersFolder() -> URL {
        let directory = (store?.directory ?? scratchFolder).appending(path: "Transfers")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    nonisolated static let editableKinds: Set<Int64> = [StoredMessageKind.text.rawValue, StoredMessageKind.media.rawValue, StoredMessageKind.file.rawValue]

    nonisolated static func mediaTitle(_ items: [AttachmentRef]) -> String {
        mediaTitle(videos: items.filter { $0.type == .mp4 }.count, total: items.count)
    }

    nonisolated static func mediaTitle(videos: Int, total: Int) -> String {
        let photos = total - videos
        switch (photos, videos) {
        case (0, 1): return String(localized: "Video")
        case (1, 0): return String(localized: "Photo")
        case (0, _): return String(localized: "\(videos) Videos")
        case (_, 0): return String(localized: "\(photos) Photos")
        default: return String(localized: "\(photos) Photos, \(videos) Videos")
        }
    }

    // MARK: Sending

    /// Stores a message with photos and videos (one `media` message) or one file. `.stored` once
    /// the message, its rows and its outbox item are durable, or when this device already holds a
    /// message with that id; `.cancelled` when Undo Send or Delete won before the commit; `.failed`
    /// when nothing was stored.
    /// - Parameter ranges: the caption's mentions, counted in `text`.
    func storeMedia(
        _ message: OutgoingMessage, client: ID16, conversation: ID16, conversationID: String? = nil,
        text: String, ranges: [MentionRange] = [],
        admission: PendingAdmissions.Handle? = nil
    ) async -> SendStoreOutcome {
        guard let s = scope, let startStore = s.store, let own = s.own, let folder = attachmentsFolder(), let senderTs = Identifiers.clientIDTimestamp(client) else { return .failed }
        let conversationID = conversationID ?? conversation.uuidString
        // Only new optimistic sends supply an admission.
        if admission?.isCancelled == true {
            admission?.unregister()
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        }
        let attachments = message.attachments
        let isFile = attachments.first?.kind == .file
        guard isFile ? attachments.count == 1 : (1...FixedChoices.messagesMaxMediaItems).contains(attachments.count),
              isFile || attachments.allSatisfy({ $0.kind != .file })
        else { return .failed }
        // Picked files are copied into this session's staging folder off the actor BEFORE any row
        // exists, then moved into `Attachments/Outgoing/` inside one lease-checked write with the
        // message, attachment and outbox rows. Undo Send and Delete cancel until the commit is
        // claimed.
        let outgoing = folder.appending(path: "Outgoing")
        let copies: [(name: String, size: Int)] = attachments.map { a in
            let ext = a.file.pathExtension.isEmpty ? "bin" : a.file.pathExtension.lowercased()
            return (MediaPreparer.name(ext), MediaPreparer.size(of: a.file))
        }
        // A file or video over the server's size never starts (a photo is made small enough).
        let limit = FixedChoices.messagesVideoMaxBytes
        if zip(attachments, copies).contains(where: { a, c in a.kind != .photo && a.isPrepared || a.kind == .file ? AttachmentCipher.sealedLength(plaintextLength: c.size) > limit : false }) {
            return .failed
        }
        // Read at send start, so a draft typed while the copy runs is kept.
        if let hook = sendReadHookForTest { await hook(.draft) }
        guard s.live, startStore.sameLease(s.store) else { return .failed }
        if admission?.isCancelled == true {
            admission?.unregister()
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        }
        // No retry stores the caption after this read of the draft: it would outlive the send.
        holdDraftRetry(conversationID, by: 1)
        defer { holdDraftRetry(conversationID, by: -1) }
        let draftsBefore = s.draftWrites
        let draftRevision: Int64?
        do {
            draftRevision = try await startStore.read { db in
                try db.int(
                    "SELECT d.updated_at FROM draft d JOIN conversation c ON c.id = d.conversation_id WHERE c.server_id = ?",
                    [conversation.uuidString]
                )
            }
        } catch {
            return .failed
        }
        guard s.live, startStore.sameLease(s.store) else { return .failed }
        if admission?.isCancelled == true {
            admission?.unregister()
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        }
        let staging = ensureStagingFolder(for: s, base: startStore.directory ?? scratchFolder)
        let sources = attachments.map(\.file)
        let hook = stagingHook
        let copied = await Task.detached(priority: .userInitiated) { () -> Bool in
            for (source, copy) in zip(sources, copies) {
                do {
                    try FileManager.default.copyItem(at: source, to: staging.appending(path: copy.name))
                } catch {
                    for c in copies { try? FileManager.default.removeItem(at: staging.appending(path: c.name)) }
                    return false
                }
            }
            if let hook { await hook() }
            return true
        }.value
        func removeStaged() {
            for c in copies { try? FileManager.default.removeItem(at: staging.appending(path: c.name)) }
        }
        guard copied else {
            removeStaged()
            return .failed
        }
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else {
            removeStaged()
            return .failed
        }
        if admission?.isCancelled == true {
            admission?.unregister()
            removeStaged()
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        }
        let now = nowMs
        let title = isFile ? MediaPreparer.fileName(attachments[0].name ?? attachments[0].file.lastPathComponent)
            : Self.mediaTitle(videos: attachments.filter { $0.kind == .video }.count, total: attachments.count)
        let expectedDraft = draftRevision
        let beforeClaim = admissionWriteBeforeClaimForTest
        let afterClaim = admissionWriteAfterClaimForTest
        let plainTeam = config.plainTeam
        enum Stored: Sendable { case unknownConversation, declined, exists, cancelled, new(Int64) }
        // Not stored: `.failed`, and the composer keeps the picks.
        admissionWriteSubmittedForTest?()
        let stored: Stored
        do {
            stored = try await writeStore.write { db -> Stored in
                if admission?.isCancelled == true { return .cancelled }
                guard let conversationRow = try db.conversationRowID(conversation) else { return .unknownConversation }
                // Plain Team takes no photos, videos or files. Checked in the transaction: the
                // stream may have made the chat Plain Team's meanwhile.
                if try Self.isTeamChat(conversationRow, team: plainTeam, in: db) { return .declined }
                let me = try db.contactID(own.account, nowMs: now)
                if try db.int("SELECT 1 FROM message WHERE conversation_id = ? AND author_id = ? AND client_id = ?", [conversationRow, me, client.bytes]) != nil
                    || db.int("SELECT 1 FROM replay WHERE sender_account = ? AND client_id = ?", [own.account.uuidString, client.bytes]) != nil
                    || Self.isDeletedForMe(conversation, own.account, client, in: db)
                { return .exists }
                var reply: (client: ID16, author: ID16, row: Int64, authorContact: Int64)?
                if let target = message.replyTo, let ref = try Self.replyRef(target, conversationRow: conversationRow, in: db) { reply = ref }
                // The last step before mutating, moving files or inserting rows: claim the commit
                // or roll back. After it, Undo and Delete take the durable path.
                beforeClaim?()
                if let admission {
                    guard admission.claimCommit() else { throw AdmissionCancelled() }
                }
                afterClaim?()
                try Self.replyAccepts(conversationRow: conversationRow, in: db)
                var moved: [URL] = []
                do {
                    try FileManager.default.createDirectory(at: outgoing, withIntermediateDirectories: true)
                    for copy in copies {
                        let src = staging.appending(path: copy.name)
                        let dst = outgoing.appending(path: copy.name)
                        try FileManager.default.moveItem(at: src, to: dst)
                        moved.append(dst)
                    }
                    try db.execute(
                        sql: """
                            INSERT INTO message (conversation_id, author_id, client_id, sort_key, membership_version, sent_at, kind, state, body,
                              card_title, reply_to_id, reply_to_author_id, reply_to_client_id, author_device, mentions)
                            VALUES (?, ?, ?, 0, 0, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [
                            conversationRow, me, client.bytes, Int64(senderTs), (isFile ? StoredMessageKind.file : .media).rawValue,
                            text.isEmpty ? nil : text, title, reply?.row, reply?.authorContact, reply?.client.bytes, own.device.uuidString,
                            StoredMentions.bind(ranges, to: text.isEmpty ? nil : text),
                        ]
                    )
                    let messageID = db.lastInsertedRowID
                    try db.execute(sql: "UPDATE message SET sort_key = ? WHERE id = ?", arguments: [(Int64(1) << 62) + messageID, messageID])
                    try db.execute(sql: "UPDATE conversation SET last_activity_at = max(last_activity_at, ?) WHERE id = ?", arguments: [Int64(now), conversationRow])
                    if let expectedDraft {
                        try db.execute(
                            sql: "DELETE FROM draft WHERE conversation_id = ? AND updated_at = ?",
                            arguments: [conversationRow, expectedDraft]
                        )
                    }
                    for (position, (a, copy)) in zip(attachments, copies).enumerated() {
                        let kind: StoredAttachmentKind = a.kind == .photo ? .photo : a.kind == .video ? .video : .file
                        let mime = a.kind == .file ? MediaPreparer.mimeType(forName: title, given: a.mimeType) : a.mimeType
                        try db.execute(
                            sql: """
                                INSERT INTO attachment (message_id, position, kind, direction, byte_size, mime, width, height, duration_ms, state, file_name,
                                  title, thumb, prepared, updated_at)
                                VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?, 10, ?, ?, ?, ?, ?)
                                """,
                            arguments: [
                                messageID, position, kind.rawValue, copy.size, mime, a.width, a.height, a.durationMs.map(Int64.init), "Outgoing/" + copy.name,
                                a.kind == .file ? title : nil, a.thumb, a.kind == .file || a.isPrepared, Int64(now),
                            ]
                        )
                    }
                    // The body is written once every item is up; until then the item is `uploading`
                    // (6).
                    let content = OutboxContent(
                        body: BodyEncoder.text(text.isEmpty ? title : text), envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone,
                        replyClientID: reply?.client.uuidString, replyAuthor: reply?.author.uuidString,
                        pingAccounts: BodyEncoder.ids(ranges).map(\.uuidString)
                    )
                    try Self.enqueue(content, kind: .message, clientID: client, conversationRow: conversationRow, messageID: messageID, nowMs: now, in: db)
                    try db.execute(sql: "UPDATE outbox SET state = 6 WHERE client_id = ?", arguments: [client.bytes])
                    return .new(messageID)
                } catch {
                    for dst in moved { try? FileManager.default.removeItem(at: dst) }
                    throw error
                }
            }
        } catch is AdmissionCancelled {
            stored = .cancelled
        } catch {
            if !(error is StoreRetired) { Self.logFailure("messages.storeMedia", error) }
            noteStoreFailure(.outbox, error, in: writeStore)
            removeStaged()
            return .failed
        }
        switch stored {
        case .unknownConversation, .declined:
            removeStaged()
            return .failed
        case .exists:
            admission?.unregister()
            removeStaged()
            return .stored
        case .cancelled:
            admission?.unregister()
            removeStaged()
            guard s.live else { return .failed }
            emit(.messagesChanged(conversationID: conversationID))
            return .cancelled
        case .new:
            // Its caption was the draft: one the disk refused goes with it too.
            dropUnsavedDraft(conversationID: conversationID, through: draftsBefore)
            // Right after the commit, before any suspension, so a later Undo Send or Delete takes
            // the committed message's path. Never `.cancelled` once a row was committed.
            let cancelRequested = admission?.finishCommit() ?? false
            admission?.unregister()
            if cancelRequested {
                // An Undo Send or Delete after `claimCommit()` queued its write behind this commit:
                // it completes before anything is published or transferred.
                await writeStore.barrier()
            }
            guard s.live else { return .failed }
            if !cancelRequested {
                emitTransfer(conversation: conversationID, message: client.uuidString, 0)
            }
            await publishAll()
            guard s.live else { return .failed }
            emit(.messagesChanged(conversationID: conversationID))
            if !cancelRequested {
                await sendProfileIfNeeded(conversation, withMessage: true)
            }
            await publishUnsent()
            kickTransfers()
            return .stored
        }
    }

    private nonisolated static func replyRef(
        _ messageID: String, conversationRow: Int64, in db: Database
    ) throws -> (client: ID16, author: ID16, row: Int64, authorContact: Int64)? {
        guard let client = ID16(uuidString: messageID),
              let r = try Row.fetchOne(
                  db, sql: "SELECT m.id, m.author_id, c.account_id FROM message m JOIN contact c ON c.id = m.author_id WHERE m.conversation_id = ? AND m.client_id = ? ORDER BY m.id LIMIT 1",
                  arguments: [conversationRow, client.bytes]
              ), let author = ID16(uuidString: r["account_id"] as String)
        else { return nil }
        return (client, author, r["id"], r["author_id"])
    }

    // MARK: The transfer loop

    /// Starts the uploads and downloads that are due, and sets a wake for the next retry.
    func kickTransfers() {
        guard let s = scope, !s.picturesWait, s.store != nil, s.token != nil, s.stored?.enrolled == true else { return }
        let key = s.key
        _ = Self.$bound.withValue(key) {
            Task { await self.startDueTransfers() }
        }
    }

    /// The session has its own store again after another was in its place.
    /// - Parameter marked: whether its rows were marked before. What the other one marked or began counts only there.
    func takeBack(_ store: SessionStore?, transfersMarked marked: Bool) {
        current.store = store
        guard !marked else { return }
        current.transfersRecovered = false
        current.places.isReady = false
        kickTransfers()
    }

    nonisolated static func sweepTransfersFolder(
        _ folder: URL,
        now: Date = Date(),
        modificationDate: (URL) -> Date? = {
            try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
        }
    ) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            let url = folder.appending(path: name)
            guard let date = modificationDate(url) else { continue }
            if now.timeIntervalSince(date) > 3600 { try? fm.removeItem(at: url) }
        }
    }

    func startDueTransfers() async {
        // A kick meanwhile leaves the start to the one that marks the rows.
        guard let s = scope, let startStore = s.store, s.token != nil, !s.recoveringTransfers else { return }
        if !s.transfersRecovered {
            // A run that died mid-transfer: its rows try again, and what it left goes. Not stored:
            // tried again after a rest, and nothing starts before it (a row left loading would
            // never load, and a cut upload would go up whole again).
            s.recoveringTransfers = true
            let found = await startStore.attempt("messages.recoverTransfers", { db -> [UploadPlaces.Item] in
                try db.execute(sql: "UPDATE attachment SET state = 0 WHERE state = 1")
                // One that died in a whole upload goes on in parts.
                try db.execute(sql: "UPDATE attachment SET state = 10, whole_cut = CASE WHEN server_id IS NULL THEN 1 ELSE whole_cut END WHERE state = 11")
                return try Row.fetchAll(
                    db,
                    sql: """
                        SELECT a.id, a.file_name, a.byte_size, m.id AS message, m.client_id FROM attachment a JOIN message m ON m.id = a.message_id
                        WHERE a.direction = 1 AND a.state IN (10, 11) AND a.server_id IS NOT NULL AND a.file_name IS NOT NULL
                        """
                ).map {
                    UploadPlaces.Item(
                        name: $0["file_name"], row: $0["id"], size: AttachmentCipher.sealedLength(plaintextLength: Int($0["byte_size"] as Int64)),
                        message: $0["message"], client: $0["client_id"]
                    )
                }
            })
            s.recoveringTransfers = false
            // A store opened anew or lent out meanwhile is not marked, and its kick was left to this one.
            guard startStore.sameLease(s.store) else {
                kickTransfers()
                return
            }
            guard let open = found else {
                wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
                return
            }
            s.transfersRecovered = true
            // Before anything new gets one.
            for item in open { s.places.hold(item) }
            s.places.isReady = true
            await showHeldUploads()
            await sweepAttachmentFiles()
            await resumeCardImages()
        }
        guard s.live else { return }
        if s.uploadTasks.isEmpty, s.loadTasks.isEmpty {
            // A sealed object a crash left behind (S13.1's rule for `.tmp` files).
            let folder = transfersFolder()
            Task.detached(priority: .background) {
                Self.sweepTransfersFolder(folder)
            }
        }
        // Past the cut-over no photo or file goes up in a DM without proof, however its item came
        // to be let go: it is held here, before any is picked, and goes at the proof
        // (`applyAccept`).
        if acceptNeedsProof() {
            guard s.live, let holdStore = s.store, startStore.sameLease(holdStore) else { return }
            // Not stored: no upload starts now (one could go up in a DM that still waits for its
            // proof).
            guard let held = await holdStore.attempt("messages.holdUnprovenUploads", { db -> Int in
                try db.execute(
                    sql: """
                        UPDATE outbox SET last_error = ? WHERE kind = 0 AND state = 6 AND last_error IS NOT ?
                          AND conversation_id IN (SELECT c.id FROM conversation c WHERE \(Self.unprovenSQL))
                        """,
                    arguments: [Self.uploadHeld, Self.uploadHeld]
                )
                return db.changesCount
            }) else {
                wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
                return
            }
            if held > 0 { await publishAll() }
        }
        guard s.live, let readStore = s.store, startStore.sameLease(readStore) else { return }
        let now = Int64(nowMs)
        let furthest = Int64(ReserveWaits.furthest(from: nowMs))
        let due = try? await readStore.read { db -> (uploads: [(message: Int64, client: Data)], loads: [Int64], next: Int64?, ends: Bool) in
            // Messages with no item waiting for its next try, and ones whose every item is up but whose body was never
            // written (a crash between the last finalize and that write).
            let uploads = try Row.fetchAll(
                db,
                sql: """
                    SELECT m.id, m.client_id FROM outbox o JOIN message m ON m.id = o.message_id WHERE o.kind = 0 AND o.state = 6 AND o.message_id IS NOT NULL
                      AND o.last_error IS NOT '\(Self.uploadHeld)' AND NOT \(Self.waitsForFriend("o")) AND (
                      EXISTS (SELECT 1 FROM attachment a WHERE a.message_id = o.message_id AND a.direction = 1 AND a.state IN (10, 11))
                        AND NOT EXISTS (SELECT 1 FROM attachment a WHERE a.message_id = o.message_id AND a.direction = 1 AND a.state IN (10, 11) AND a.next_attempt_at > ? AND a.next_attempt_at <= ?)
                      OR NOT EXISTS (SELECT 1 FROM attachment a WHERE a.message_id = o.message_id AND a.direction = 1 AND a.state IN (10, 11))
                        AND EXISTS (SELECT 1 FROM attachment a WHERE a.message_id = o.message_id AND a.direction = 1)
                    ) ORDER BY o.message_id
                    """,
                arguments: [now, furthest]
            ).map { (message: $0["id"] as Int64, client: $0["client_id"] as Data) }
            let loads = try Int64.fetchAll(
                db,
                sql: "SELECT id FROM attachment WHERE auto = 1 AND state = 0 AND kind IN (0, 1, 4) AND next_attempt_at <= ? ORDER BY id",
                arguments: [now]
            )
            let next = try db.int(
                """
                SELECT min(next_attempt_at) FROM attachment WHERE next_attempt_at > ? AND
                  ((direction = 1 AND state IN (10, 11)) OR (auto = 1 AND state = 0 AND kind IN (0, 1, 4)))
                """,
                [now]
            )
            return (uploads, loads, next, try db.int("SELECT 1 FROM upload_end LIMIT 1") != nil)
        }
        guard s.live, let due else { return }
        if due.ends { endUploads() }
        let key = s.key
        // What iOS cut short waits for the return, whatever else asks for transfers meanwhile.
        if active { s.cutUploads = [] }
        for (message, client) in due.uploads where !s.cutUploads.contains(message) && !s.places.isWaiting(message: message, client: client) {
            if s.uploadTasks[message]?.client == client {
                s.uploadTasks[message]?.lookAgain = true
                continue
            }
            // One of a message that went, whose row number this one has.
            s.uploadTasks[message]?.task.cancel()
            let id = UUID()
            s.uploadTasks[message] = UploadTask(
                id: id, client: client, task: Self.$bound.withValue(key) { Task { await self.upload(message: message, client: client, task: id) } }
            )
        }
        for row in due.loads where s.loadTasks[row] == nil && !s.loadQueue.contains(row) { s.loadQueue.append(row) }
        startQueuedLoads()
        grantPlaces()
        if let next = due.next { wakeTransfers(at: UInt64(next)) }
    }

    func wakeTransfers(at time: UInt64) {
        guard let s = scope, time < s.transferWakeAt else { return }
        let key = Self.bound ?? current.key
        s.transferWake?.cancel()
        s.transferWakeAt = time
        let wait = Double(time - min(time, nowMs)) / 1000
        s.transferWake = Task { [weak self, sleep = config.sleep] in
            await sleep(wait)
            guard !Task.isCancelled, let self else { return }
            await self.inSession(key) { await self.transferWoke() }
        }
    }

    private func transferWoke() async {
        transferWake = nil
        transferWakeAt = .max
        kickTransfers()
        await syncOpenChatLoads()
    }

    func stopTransfers() {
        for running in uploadTasks.values { running.task.cancel() }
        for entry in loadTasks.values { entry.task.cancel() }
        uploadTasks = [:]
        loadTasks = [:]
        loadQueue = []
        scope?.openChatLoads = [:]
        scope?.stoppingLoads = []
        scope?.askedLoads = []
        scope?.openChatWaits = [:]
        scope?.tellingLoads = []
        scope?.nextTries = [:]
        scope?.loadsShown = [:]
        transferWake?.cancel()
        transferWake = nil
        transferWakeAt = .max
    }

    /// Messages unsent, discarded or deleted: their uploads stop now. A download finds its row gone
    /// and keeps nothing.
    func cancelOrphanedUploads() async {
        guard let store else { return }
        let running = uploadTasks
        if !running.isEmpty {
            let live = (try? await store.read { db in
                try Set(Data.fetchAll(
                    db, sql: "SELECT client_id FROM message WHERE state = 0 AND id IN (\(running.map { _ in "?" }.joined(separator: ",")))",
                    arguments: StatementArguments(Array(running.keys))
                ))
            }) ?? Set(running.values.map(\.client))
            for (message, upload) in running where !live.contains(upload.client) {
                upload.task.cancel()
                if uploadTasks[message]?.id == upload.id { uploadTasks[message] = nil }
            }
        }
        await sweepOpenReserves()
        endUploads()
        grantPlaces()
    }

    // MARK: Reserves without an answer

    /// What the last try of this item left, for a try that begins now. Nil when the sealed file is gone
    /// or not whole.
    private func takeOpenReserve(_ name: String) -> OpenReserve? {
        guard let s = scope, var open = s.openReserves[name] else { return nil }
        if let file = open.file, MediaPreparer.size(of: file) != open.size {
            dropOpenReserve(name)
            return nil
        }
        open.idleSince = nil
        s.openReserves[name] = open
        return open
    }

    private func dropOpenReserve(_ name: String) {
        guard let file = scope?.openReserves.removeValue(forKey: name)?.file else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func keepOpenReserve(_ name: String) {
        guard let s = scope else { return }
        s.openReserves[name]?.idleSince = nowMs
        for name in OpenReserve.past(FixedChoices.messagesOpenReservesMaxBytes, in: s.openReserves) { dropOpenReserve(name) }
    }

    /// Those whose item no longer waits to go up. One in use is dropped by its own task.
    private func sweepOpenReserves() async {
        guard let s = scope, let store = s.store, !s.openReserves.isEmpty else { return }
        guard let waiting = try? await store.read({ db in
            try Set(String.fetchAll(
                db,
                sql: """
                    SELECT a.file_name FROM attachment a JOIN outbox o ON o.message_id = a.message_id AND o.kind = 0
                    WHERE o.state = 6 AND a.direction = 1 AND a.state IN (10, 11) AND a.file_name IS NOT NULL
                    """
            ))
        }) else { return }
        for (name, open) in s.openReserves where open.idleSince != nil && !waiting.contains(name) { dropOpenReserve(name) }
    }

    func emitTransfer(conversation: String, message: String, _ fraction: Double?) {
        guard let s = scope else { return }
        if fraction == nil { s.heldUploads.remove(message) }
        // Only forward: ticks can arrive out of order, and a try after a dropped connection starts
        // its bytes again. What ends a transfer (nil) lets the next one start from the beginning.
        if let fraction, let shown = s.transferShown[message], fraction <= shown || (fraction < 1 && fraction - shown < 0.02) { return }
        if fraction == nil, s.transferShown[message] == nil { return }
        s.transferShown[message] = fraction
        emit(.transfer(conversationID: conversation, messageID: message, fraction: fraction))
    }

    private func uploadMoved(_ message: Int64, task: UUID, conversation: String, messageID: String, _ fraction: Double, mayGoBack: Bool, goesUp: Bool) {
        guard let s = scope, s.uploadTasks[message]?.id == task else { return }
        if goesUp { uploadGoesUp(messageID, in: conversation) }
        if mayGoBack, let shown = s.transferShown[messageID], shown > fraction { s.transferShown[messageID] = nil }
        emitTransfer(conversation: conversation, message: messageID, fraction)
    }

    // MARK: Uploads

    struct UploadItem: Sendable {
        let id: Int64
        let position: Int64
        let kind: StoredAttachmentKind
        let state: StoredAttachmentState
        let fileName: String
        let mime: String?
        let width: Int64?
        let height: Int64?
        let durationMs: Int64?
        let title: String?
        let thumb: Data?
        let prepared: Bool
        let attempts: Int64
        /// Of the object once it is finalized; before that, of an open upload in parts.
        var serverID: String?
        var key: Data?
        var sha256: Data?
        var size: Int64
        let expiresAt: Int64?
        var nextAttemptAt: Int64 = 0
        /// A whole upload of it was cut: it goes in parts.
        var isCut = false
        /// Its upload was replaced as often as it may be; only the person's Retry starts the count over.
        var isRefused = false

        /// Prepared, and to go up again.
        func again() -> UploadItem {
            UploadItem(
                id: id, position: position, kind: kind, state: .local, fileName: fileName, mime: mime, width: width, height: height, durationMs: durationMs,
                title: title, thumb: thumb, prepared: true, attempts: 0, serverID: nil, key: nil, sha256: nil,
                size: Int64(AttachmentCipher.plaintextLength(objectLength: Int(size)) ?? Int(size)), expiresAt: nil
            )
        }
    }

    private func endsTooSoon(_ item: UploadItem) -> Bool {
        guard item.state == .finalized, let end = item.expiresAt else { return false }
        return endsTooSoon(UInt64(clamping: end))
    }

    func endsTooSoon(_ end: UInt64) -> Bool {
        Int64(clamping: end) <= Int64(sampledServerNowMs ?? nowMs) + Int64(FixedChoices.messagesUploadedObjectMargin * 1000)
    }

    enum UploadError: Error {
        /// The network or the server for now: tried again on the ladder.
        case transient
        /// The same, and its whole upload did not get through: the next try goes in parts.
        case cut
        /// Its upload in parts ended without an object: another one starts, and no try is counted.
        case replaced
        /// It waits for a place (`UploadPlaces`), with nothing sealed or reserved.
        case placeless
        /// The same, and not before the server's time.
        case later(UInt64)
        /// Not asked, as the server's time for it (`ReserveWaits`) has not come, or asked before the
        /// server's time was over, which was cut (`timeNamed`). No try.
        case waits(UInt64)
        /// It can never go (too large, refused): "Not Delivered".
        case final(String)
        /// The other side has not accepted the request (wire §9 `request_pending`): the message
        /// waits, whole, for the accept. `accepts`: the conversation's `acceptCounts` from before
        /// the reserve asked.
        case held(accepts: Int)
        /// The originating session ended, was banned, or requires an update: no failure is marked
        /// and no retry scheduled.
        case stopped
    }

    private func upload(message: Int64, client expected: Data, task: UUID) async {
        guard let s = scope else { return }
        defer {
            if let own = s.uploadTasks[message], own.id == task {
                s.uploadTasks[message] = nil
                // Not at once: two messages whose tries can't be stored would start each other over
                // and over.
                if own.lookAgain, s.live { wakeTransfers(at: nowMs + UInt64((FixedChoices.messagesTransferRetries.first ?? 0) * 1000)) }
            }
        }
        guard let startStore = s.store, let folder = attachmentsFolder() else { return }
        let sessionKey = Self.bound ?? current.key
        let left = timesLeft
        let read = try? await startStore.read { db -> (items: [UploadItem], client: Data, conversation: String, outboxID: Int64)? in
            guard let m = try Row.fetchOne(
                db,
                sql: "SELECT m.client_id, c.server_id, o.id AS outbox_id FROM message m JOIN conversation c ON c.id = m.conversation_id JOIN outbox o ON o.message_id = m.id AND o.kind = 0 WHERE m.id = ? AND m.client_id = ? AND o.state = 6 AND o.last_error IS NOT '\(Self.uploadHeld)' AND NOT \(Self.waitsForFriend("o"))",
                arguments: [message, expected]
            ) else { return nil }
            let items = try Row.fetchAll(
                db,
                sql: """
                    SELECT id, position, kind, state, file_name, mime, width, height, duration_ms, title, thumb, prepared, attempts, server_id, key, sha256,
                      byte_size, expires_at, next_attempt_at, whole_cut, replaced FROM attachment WHERE message_id = ? AND direction = 1 ORDER BY position
                    """,
                arguments: [message]
            ).compactMap { r -> UploadItem? in
                guard let kind = StoredAttachmentKind(rawValue: r["kind"]), let state = StoredAttachmentState(rawValue: r["state"]),
                      let name: String = r["file_name"] else { return nil }
                return UploadItem(
                    id: r["id"], position: r["position"], kind: kind, state: state, fileName: name, mime: r["mime"], width: r["width"], height: r["height"],
                    durationMs: r["duration_ms"], title: r["title"], thumb: r["thumb"], prepared: (r["prepared"] as Int64) == 1,
                    attempts: r["attempts"], serverID: r["server_id"], key: r["key"], sha256: r["sha256"], size: r["byte_size"], expiresAt: r["expires_at"],
                    nextAttemptAt: r["next_attempt_at"], isCut: (r["whole_cut"] as Int64) == 1, isRefused: (r["replaced"] as Int64) >= Int64(FixedChoices.messagesUploadReplacements)
                )
            }
            return (items, m["client_id"], m["server_id"], m["outbox_id"])
        }
        guard s.live, let read, let client = ID16(blob: read.client), let conversation = ID16(uuidString: read.conversation) else { return }
        let messageID = client.uuidString
        // Cancelled: `uploadTasks` no longer has it, so no late tick starts its bar again after
        // this.
        defer { if Task.isCancelled, s.live { emitTransfer(conversation: conversation.uuidString, message: messageID, nil) } }
        // An item waiting out its retry holds the message: none of them tries before it is due.
        if let wait = read.items.filter({ $0.state != .finalized }).map(\.nextAttemptAt).max(), wait > Int64(nowMs),
           wait <= Int64(ReserveWaits.furthest(from: nowMs)) {
            wakeTransfers(at: UInt64(wait))
            return
        }
        guard await friendTakesUpload(conversation, message: message, outbox: read.outboxID, client: client) else {
            // Another may need the place of an upload that waits now.
            grantPlaces()
            return
        }
        if Task.isCancelled || !s.live { return }
        // An earlier item whose object ends before the message is surely sent goes up again.
        var items = read.items
        let expired = items.indices.filter { endsTooSoon(items[$0]) }
        if !expired.isEmpty {
            for index in expired { items[index] = items[index].again() }
            let renewed = expired.map { items[$0] }
            guard !Task.isCancelled, s.live, let store = s.store, startStore.sameLease(store) else { return }
            let stored = await store.attempt("messages.expiredUpload") { db -> Void in
                for item in renewed {
                    try db.execute(
                        sql: """
                            UPDATE attachment SET state = 10, attempts = 0, next_attempt_at = 0, server_id = NULL, key = NULL, sha256 = NULL, expires_at = NULL,
                              byte_size = ? WHERE id = ? AND file_name = ? AND state = 12
                            """,
                        arguments: [item.size, item.id, item.fileName]
                    )
                }
            }
            guard s.live else { return }
            guard stored != nil else {
                wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
                return
            }
        }
        let way = UploadProgress(sizes: items.map(\.size))
        var refs: [UploadItem] = []
        // An open upload, or one that has a place, first: an earlier item that goes up again may need it.
        let isOpen = items.map { $0.state != .finalized && ($0.serverID != nil || s.places.held[$0.fileName] != nil) }
        for index in items.indices.filter({ isOpen[$0] }) + items.indices.filter({ !isOpen[$0] }) {
            let item = items[index]
            if Task.isCancelled || !s.live { return }
            if item.state == .finalized {
                refs.append(item)
                continue
            }
            let kind = item.kind
            do {
                let done = try await upload(item, message: message, client: expected, folder: folder, conversation: conversation, left: left) { [weak self] step in
                    let mayGoBack = if case .stored = step { true } else { false }
                    let goesUp = if case .uploading(let sent) = step { sent > 0 } else { false }
                    Task {
                        guard let self else { return }
                        await self.inSession(sessionKey) {
                            await self.uploadMoved(
                                message, task: task, conversation: conversation.uuidString, messageID: messageID, way.fraction(item: index, kind: kind, step),
                                mayGoBack: mayGoBack, goesUp: goesUp
                            )
                        }
                        if let hook = await self.uploadProgressHandledForTest {
                            await hook(UploadProgress.within(kind, step))
                        }
                    }
                }
                refs.append(done)
            } catch UploadError.transient {
                if Task.isCancelled || !s.live { return }
                await retryLater(item, message: message, messageID: messageID, conversation: conversation, left: left)
                return
            } catch UploadError.cut {
                if Task.isCancelled || !s.live { return }
                await retryLater(item, message: message, messageID: messageID, conversation: conversation, left: left, isCut: true)
                return
            } catch UploadError.replaced {
                if Task.isCancelled || !s.live { return }
                // The bar starts again at this item.
                if s.transferShown[messageID] != nil { s.transferShown[messageID] = 0 }
                await rest(item, message: message, messageID: messageID, attempts: item.attempts, until: nowMs + UInt64(transferWait(0) * 1000))
                return
            } catch UploadError.placeless {
                guard !Task.isCancelled, s.live else { return }
                // Lost, it starts again all the same (`startDueTransfers` looks for both states).
                await s.store?.attempt("messages.placelessUpload") { db -> Void in
                    try db.execute(sql: "UPDATE attachment SET state = 10 WHERE id = ? AND file_name = ? AND state = 11", arguments: [item.id, item.fileName])
                }
                return
            } catch UploadError.later(let time) {
                if Task.isCancelled || !s.live { return }
                await retryLater(item, message: message, messageID: messageID, conversation: conversation, left: left, notBefore: time)
                return
            } catch UploadError.waits(let time) {
                if Task.isCancelled || !s.live { return }
                await rest(item, message: message, messageID: messageID, attempts: item.attempts, until: time)
                return
            } catch UploadError.final(let reason) {
                if Task.isCancelled || !s.live { return }
                await failUpload(message: message, outbox: read.outboxID, client: client, conversation: conversation, reason: reason)
                return
            } catch UploadError.held(let accepts) {
                if Task.isCancelled || !s.live { return }
                await holdUpload(message: message, outbox: read.outboxID, client: client, conversation: conversation, accepts: accepts)
                return
            } catch UploadError.stopped {
                if s.live { emitTransfer(conversation: conversation.uuidString, message: messageID, nil) }
                return
            } catch {
                if Task.isCancelled || !s.live { return }
                await retryLater(item, message: message, messageID: messageID, conversation: conversation, left: left)
                return
            }
        }
        refs.sort { $0.position < $1.position }
        guard !Task.isCancelled, s.live, let readStore = s.store, startStore.sameLease(readStore) else { return }
        // The others took their time: look at those from earlier once more.
        if items.contains(where: { endsTooSoon($0) }) { return await upload(message: message, client: expected, task: task) }
        // Every item is up: the body, and the outbox item becomes ready.
        let body: Data
        let caption = try? await readStore.read { db -> (body: String?, mentions: String?)? in
            try Row.fetchOne(db, sql: "SELECT body, mentions FROM message WHERE id = ?", arguments: [message]).map { ($0["body"], $0["mentions"]) }
        }
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
        let text: String? = caption?.body
        // Still bound to the caption (an edit meanwhile replaced both).
        let ranges = StoredMentions.ranges(caption?.mentions, for: text)
        let fitted: (body: Data, ranges: [MentionRange])
        if refs.first?.kind == .file, let f = refs.first {
            fitted = BodyEncoder.fitting(ranges, text: text ?? "") { BodyEncoder.file(Self.refMembers(f, includePicture: false), text: text, ranges: $0) }
        } else {
            fitted = BodyEncoder.fitting(ranges, text: text ?? "") { BodyEncoder.media(refs.map { Self.refMembers($0, includePicture: true) }, text: text, ranges: $0) }
        }
        body = fitted.body
        // The ranges that fit with the items' refs: who gets `ping`, and what the sender's own
        // bubble shows, follow them in the same write. A caption edited while the items went up has
        // its own ranges, and its own people to ping.
        let kept = fitted.ranges
        let now = nowMs
        // Not stored: the transfers write the body on their next look (`startDueTransfers`). False:
        // the caption changed (or could not be read) since the body was made, and the next look
        // makes it again.
        let written = await writeStore.attempt("messages.mediaBody", { db -> Bool in
            guard let row = try Row.fetchOne(db, sql: "SELECT content FROM outbox WHERE id = ? AND client_id = ? AND state = 6", arguments: [read.outboxID, client.bytes]),
                  var content = try? JSONDecoder().decode(OutboxContent.self, from: row["content"] as Data)
            else { return true }
            guard caption != nil, try db.int("SELECT 1 FROM message WHERE id = ? AND body IS ? AND mentions IS ?", [message, text, caption?.mentions]) != nil
            else { return false }
            content.body = body
            content.pingAccounts = BodyEncoder.ids(kept).map(\.uuidString)
            // The ranges keep the version they were checked at (a caption edited meanwhile, its
            // edit's).
            let checkedAt = StoredMentions.version(caption?.mentions)
            try db.execute(
                sql: "UPDATE message SET mentions = ? WHERE id = ?",
                arguments: [StoredMentions.bind(kept.map { StoredMention(range: $0, named: true) }, to: text, version: checkedAt), message]
            )
            try db.execute(
                sql: "UPDATE outbox SET content = ?, state = 1, next_attempt_at = ? WHERE id = ? AND client_id = ?",
                arguments: [try JSONEncoder().encode(content), Int64(now), read.outboxID, client.bytes]
            )
            return true
        })
        guard s.live else { return }
        guard written == true else {
            wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
            return
        }
        // The bar stands here until the server has the message; the outbox ends the transfer (nil)
        // with its answer.
        emitTransfer(conversation: conversation.uuidString, message: messageID, FixedChoices.messagesUploadedShare)
        emit(.messagesChanged(conversationID: conversation.uuidString))
        wakeOutbox()
    }

    /// One item: prepared, sealed to a file, reserved, uploaded and finalized. Returns the row as
    /// finalized. A try after one whose reserve or finalize got no answer repeats that request
    /// (`OpenReserve`).
    private func upload(
        _ item: UploadItem, message: Int64, client: Data, folder: URL, conversation: ID16, left: Int, progress: @escaping @Sendable (UploadProgress.Step) -> Void
    ) async throws -> UploadItem {
        guard let s = scope, let startStore = s.store, let token = s.token else { throw UploadError.transient }
        let sessionKey = s.key
        var item = item
        let rowID = item.id
        let now = nowMs
        let original = item.fileName
        if item.serverID != nil {
            s.places.hold(place(of: item, message: message, client: client))
            return try await goOnInParts(item, token: token, progress: progress)
        }
        // The app ended before that was the message's end.
        if item.isRefused { throw UploadError.final("refused") }
        let canGoInParts = sendingFolder() != nil, isCut = item.isCut && canGoInParts
        if isCut, s.picturesWait { throw UploadError.transient }
        let staging = ensureStagingFolder(for: s, base: startStore.directory ?? scratchFolder)
        let afterPrepareFinish = prepareAfterFinishForTest // test seam
        var prepareStarted = false // test seam
        defer { if prepareStarted { afterPrepareFinish?() } } // test seam
        if !item.prepared {
            let source = folder.appending(path: item.fileName)
            let outgoing = folder.appending(path: "Outgoing")
            let kind = item.kind
            let beforePrepare = prepareBeforeCreateHook // test seam
            let afterPrepare = prepareAfterCreateHook // test seam
            let videoForTest = prepareVideoForTest // test seam
            prepareStarted = true // test seam
            let prepared: MediaPreparer.Prepared
            do {
                // Detached work writes only into this session's staging folder.
                let preparing = Task.detached(priority: .utility) {
                    if kind == .video, let videoForTest { return try await videoForTest(source, staging) } // test seam
                    return kind == .video
                        ? try await MediaPreparer.prepareVideo(source, into: staging) { progress(.preparing($0)) }
                        : try MediaPreparer.preparePhoto(
                            source, into: staging,
                            beforeCreateDestination: beforePrepare, afterCreateDestination: afterPrepare
                        ) // test seam
                }
                // An unsent video stops being made smaller at once: it is minutes of work for
                // nothing.
                prepared = try await withTaskCancellationHandler { try await preparing.value } onCancel: { preparing.cancel() }
            } catch MediaPreparer.Failure.tooLarge {
                throw UploadError.final("too_large")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard s.live else { throw CancellationError() }
                // Tried again by itself, then "Not Delivered" with Retry. Across a leaving it is
                // iOS that took the encoder, whatever name it gave the error.
                if MediaPreparer.isInterruption(error) || (kind == .video && wasCutShort(since: left)) { throw UploadError.transient }
                throw UploadError.final("unreadable")
            }
            let stagedFile = prepared.file
            guard !Task.isCancelled, s.live, let writeStore = s.store, startStore.sameLease(writeStore) else {
                try? FileManager.default.removeItem(at: stagedFile)
                throw CancellationError()
            }
            let fileName = stagedFile.lastPathComponent
            let name = "Outgoing/" + fileName
            // One lease-checked write moves the file and updates the row; retired work never
            // touches `Attachments` and cleans up only its own staging file.
            let written = await writeStore.attempt("messages.preparedMedia") { db -> Bool in
                // By its file name too: a row number can be taken again after a delete.
                guard try db.int("SELECT 1 FROM attachment WHERE id = ? AND file_name = ? AND state IN (10, 11)", [rowID, original]) != nil else { return false }
                try FileManager.default.createDirectory(at: outgoing, withIntermediateDirectories: true)
                let destination = outgoing.appending(path: fileName)
                try FileManager.default.moveItem(at: stagedFile, to: destination)
                do {
                    try db.execute(
                        sql: """
                            UPDATE attachment SET prepared = 1, file_name = ?, mime = ?, width = ?, height = ?, duration_ms = ?, thumb = coalesce(?, thumb),
                              byte_size = ?, updated_at = ? WHERE id = ?
                            """,
                        arguments: [
                            name, prepared.mimeType, prepared.width, prepared.height, prepared.durationMs.map(Int64.init), prepared.thumb, prepared.byteSize,
                            Int64(now), rowID,
                        ]
                    )
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
                return true
            }
            guard written == true else {
                try? FileManager.default.removeItem(at: stagedFile)
                throw CancellationError()
            }
            if s.live, startStore.sameLease(s.store) {
                try? FileManager.default.removeItem(at: source)
            }
            item = UploadItem(
                id: item.id, position: item.position, kind: item.kind, state: item.state, fileName: name, mime: prepared.mimeType,
                width: Int64(prepared.width), height: Int64(prepared.height), durationMs: prepared.durationMs.map(Int64.init), title: item.title,
                thumb: prepared.thumb ?? item.thumb, prepared: true, attempts: item.attempts, serverID: nil, key: nil, sha256: nil,
                size: Int64(prepared.byteSize), expiresAt: nil
            )
            emit(.messagesChanged(conversationID: conversation.uuidString))
        }
        let current = item.fileName
        // One that may be up is finalized first, which needs no room: only what holds every request
        // holds it.
        let kept = s.openReserves[current], isUp = kept?.object != nil
        let id = UUID()
        s.places.enter(current, by: id)
        defer { if s.places.leave(current, by: id, keeps: s.openReserves[current] != nil) { grantPlaces() } }
        if let time = await reserveWait(bytes: isUp ? 0 : AttachmentCipher.sealedLength(plaintextLength: Int(item.size))) { throw UploadError.waits(time) }
        guard s.live else { throw CancellationError() }
        // Nothing waits between this and the place: another network asks again only those that wait for
        // one. A reserve that got no answer is repeated as it was, whatever the link is now.
        let goesInParts = isCut || canGoInParts && (kept?.isInParts ?? uploadPace.isSlow)
        // It may have got a place while the link was slow.
        if !goesInParts, s.places.end(current) { grantPlaces() }
        if goesInParts, !isUp { try takePlace(place(of: item, message: message, client: client), by: id) }
        progress(.sealing)
        let earlier = takeOpenReserve(current)
        // What was up went meanwhile: it is sealed and reserved anew.
        if goesInParts, isUp, earlier == nil { try takePlace(place(of: item, message: message, client: client), by: id) }
        var open: OpenReserve
        if let earlier {
            open = earlier
        } else {
            // A key seals once (protocol §9).
            let key = Crypto.random32()
            let plain = folder.appending(path: current)
            let sealedFile = staging.appending(path: MediaPreparer.name("sealed"))
            let sealed: (size: Int, sha256: Bytes32)
            do {
                sealed = try await Task.detached(priority: .utility) { try AttachmentCipher.sealFile(from: plain, to: sealedFile, key: key) }.value
            } catch {
                try? FileManager.default.removeItem(at: sealedFile)
                guard s.live else { throw CancellationError() }
                throw UploadError.final("unreadable")
            }
            let limit = item.kind == .photo ? FixedChoices.messagesPhotoMaxBytes : FixedChoices.messagesVideoMaxBytes
            guard s.live, sealed.size <= limit else {
                try? FileManager.default.removeItem(at: sealedFile)
                throw s.live ? UploadError.final("too_large") : CancellationError()
            }
            open = OpenReserve(
                idempotencyKey: Identifiers.makeClientID(nowMs: nowMs).uuidString, key: key, size: sealed.size, sha256: sealed.sha256,
                isInParts: goesInParts, file: sealedFile
            )
            s.openReserves[current] = open
        }
        // Whether the next try repeats what this one asked.
        var asksAgain = false
        var operation = open.idempotencyKey
        var isRepeated = earlier != nil
        defer {
            if s.openReserves[current]?.idempotencyKey == operation {
                if asksAgain, !Task.isCancelled { keepOpenReserve(current) } else { dropOpenReserve(current) }
            }
        }
        guard s.live, let markStore = s.store, startStore.sameLease(markStore) else { throw CancellationError() }
        await markStore.attempt("messages.uploadingMark") { db -> Void in
            try db.execute(sql: "UPDATE attachment SET state = 11 WHERE id = ? AND file_name = ? AND state = 10", arguments: [rowID, current])
        }
        guard s.live else { throw CancellationError() }
        progress(.uploading(0))
        if let hook = uploadSealedForTest { await hook() } // test seam
        let accepts = s.acceptCounts[conversation] ?? 0
        do {
            try Task.checkCancellation()
            var answer: Wire.AttachmentFinalizeResponse?
            if let object = open.object {
                // The last try heard nothing of its PUT or its finalize: the object may be there whole.
                do {
                    answer = try await finalizeUpload(object, token: token)
                } catch let error as APIError {
                    if let code = error.code, Self.objectEnded.contains(code) {
                        dropOpenReserve(current)
                        return try await upload(item, message: message, client: client, folder: folder, conversation: conversation, left: left, progress: progress)
                    }
                    guard error.code == "not_uploaded", open.file != nil else { throw error }
                    if goesInParts, !open.isInParts {
                        // Without a place the sealed file goes too.
                        try takePlace(place(of: item, message: message, client: client), by: id)
                        // The same sealed bytes, asked for in parts: another request, so another key.
                        open = OpenReserve(
                            idempotencyKey: Identifiers.makeClientID(nowMs: nowMs).uuidString, key: open.key, size: open.size, sha256: open.sha256,
                            isInParts: true, file: open.file
                        )
                        s.openReserves[current] = open
                        (operation, isRepeated) = (open.idempotencyKey, false)
                    }
                }
                try Task.checkCancellation()
                guard s.live else { throw CancellationError() }
            }
            if answer == nil {
                guard let sealedFile = open.file else { throw UploadError.transient }
                // Another item may have been refused since this one was sealed.
                if let time = await reserveWait(bytes: open.size) { throw UploadError.waits(time) }
                if goesInParts, s.picturesWait {
                    // A reserve that got no answer is repeated as it was.
                    asksAgain = isRepeated
                    throw UploadError.transient
                }
                // Files go in the 100 MiB size class: the server never learns an object is a file.
                let reserved: Wire.AttachmentReserveAnswer = try await reserveAttachment(
                    Wire.AttachmentReserveRequest(
                        conversationID: conversation, size: UInt64(open.size), sha256: open.sha256, kind: item.kind == .photo ? .image : .video,
                        resumable: open.isInParts ? true : nil
                    ),
                    token: token, replying: true, idempotencyKey: open.idempotencyKey
                )
                if let id = ID16(blob: client) { uploadGoesUp(id.uuidString, in: conversation.uuidString) }
                if let parts = reserved.parts {
                    let object = SealedObject(row: rowID, serverID: reserved.attachmentID.uuidString, size: open.size, sha256: open.sha256)
                    guard try await keepOpenUpload(sealedFile, as: object, key: open.key, of: current, ends: parts.endsAt) else {
                        asksAgain = true
                        throw UploadError.transient
                    }
                    s.places.hold(place(of: item, message: message, client: client))
                    s.openReserves[current] = nil
                    (item.serverID, item.key, item.sha256) = (object.serverID, open.key, open.sha256.raw)
                    item.size = Int64(AttachmentCipher.plaintextLength(objectLength: open.size) ?? Int(item.size))
                    // A first answer given again says nothing of what came since.
                    return try await goOnInParts(item, token: token, fresh: isRepeated ? nil : parts, progress: progress)
                }
                try Task.checkCancellation()
                // An older server: nothing of it goes in parts.
                s.places.end(current)
                grantPlaces()
                guard s.live, let upload = reserved.upload else { throw s.live ? UploadError.transient : CancellationError() }
                // The first answer, given again, names an address that lives 5 minutes. Only then: a
                // clock that is wrong must not refuse every address.
                if isRepeated, upload.expiresAt <= sampledServerNowMs ?? nowMs {
                    dropOpenReserve(current)
                    return try await self.upload(item, message: message, client: client, folder: folder, conversation: conversation, left: left, progress: progress)
                }
                guard let url = URL(string: upload.url), url.scheme == "https" else { throw UploadError.transient }
                var put = URLRequest(url: url)
                put.httpMethod = upload.method
                for (name, value) in upload.headers { put.setValue(value, forHTTPHeaderField: name) }
                open.object = reserved.attachmentID
                s.openReserves[current] = open
                // Without an answer, or with a 5xx, its bytes may be there.
                asksAgain = true
                let response: HTTPURLResponse, started = ContinuousClock.now
                do {
                    response = try await uploadPace.uploading {
                        try await config.transport.upload(put, fromFile: sealedFile) { fraction in progress(.uploading(fraction)) }
                    }
                } catch {
                    try Task.checkCancellation()
                    if PageSize.isCutOff(error) { uploadPace.wasCutOff(open.size, after: ContinuousClock.now - started) }
                    throw UploadError.cut
                }
                asksAgain = (500..<600).contains(response.statusCode)
                // Cancelled while it went up (Undo Send, a delete): it is never finalized.
                try Task.checkCancellation()
                guard s.live else { throw CancellationError() }
                if (200..<300).contains(response.statusCode) { uploadPace.sent(open.size, in: ContinuousClock.now - started) }
                guard (200..<300).contains(response.statusCode) else {
                    // 400 and 408 are how storage ends a body that stood still: nothing is stored.
                    if [400, 408].contains(response.statusCode) {
                        uploadPace.wasCutOff(open.size, after: ContinuousClock.now - started)
                        throw UploadError.cut
                    }
                    throw asksAgain || response.statusCode == 403 ? UploadError.transient : UploadError.final("refused")
                }
            }
            if let whole = open.file {
                try? FileManager.default.removeItem(at: whole)
                open.file = nil
                s.openReserves[current] = open
            }
            guard let object = open.object else { throw UploadError.transient }
            let final: Wire.AttachmentFinalizeResponse
            if let answer { final = answer } else { final = try await finalizeUpload(object, token: token) }
            guard let done = try await storeFinalized(
                item, SealedObject(row: rowID, serverID: object.uuidString, size: open.size, sha256: open.sha256), key: open.key, expiresAt: final.expiresAt
            ) else {
                asksAgain = true
                throw UploadError.transient
            }
            progress(.done)
            return done
        } catch let error as APIError {
            // Refusals of the Messages API (`reserveAttachment`, `finalize`) go through the
            // originating session's handler first. The signed bucket PUT throws `UploadError` and
            // never lands here.
            let sessionHandled = handleBestEffortSessionError(error, session: sessionKey, token: token)
            let localRefusal: Bool
            if case .noLocalToken = error { localRefusal = true } else { localRefusal = false }
            if sessionHandled || localRefusal || !s.live {
                if s.live, let releaseStore = s.store, startStore.sameLease(releaseStore) {
                    await releaseStore.attempt("messages.stopUpload") { db -> Void in
                        try db.execute(
                            sql: "UPDATE attachment SET state = 10 WHERE id = ? AND file_name = ? AND state = 11",
                            arguments: [rowID, current]
                        )
                    }
                }
                throw UploadError.stopped
            }
            asksAgain = error.isUnknownOutcome || error.code == "idempotency_in_progress" || (error.status == 429 && open.object != nil)
            if case .http(let status, let code, _, let wait?) = error, wait > 0, status == 429 || status >= 500 {
                let (time, isCut) = timeNamed(wait, status: status)
                await noteReserveWait(until: time, bytes: code == "quota" ? open.size : 0, isFailure: status >= 500)
                throw isCut ? UploadError.waits(time) : .later(time)
            }
            if error.isUnknownOutcome { throw UploadError.transient }
            if case .http(let status, let code, _, _) = error {
                // Over the day's quota or the service's budget: later. A refusal of the object:
                // never.
                if status == 429 || status >= 500 || code == "not_uploaded" || code == "idempotency_in_progress" || code == "idempotency_conflict" {
                    throw UploadError.transient
                }
                // A request not accepted yet takes no photos or files: the message waits
                // (`holdUpload`).
                if code == "request_pending" { throw UploadError.held(accepts: accepts) }
                throw UploadError.final(code)
            }
            throw UploadError.transient
        } catch let error as UploadError {
            if case .waits = error { asksAgain = earlier != nil || open.object != nil }
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw UploadError.transient
        }
    }

    /// Nil when it could not be stored: the item finalizes again on its ladder.
    func storeFinalized(_ item: UploadItem, _ object: SealedObject, key: Data, expiresAt: UInt64) async throws -> UploadItem? {
        guard let s = scope, s.live, let store = s.store else { throw CancellationError() }
        let stamp = nowMs
        let finalized = await store.attempt("messages.finalizedMedia") { db -> Bool in
            guard try db.int("SELECT 1 FROM attachment WHERE id = ? AND file_name = ? AND state IN (10, 11)", [item.id, item.fileName]) != nil else { return false }
            try db.execute(
                sql: """
                    UPDATE attachment SET state = 12, server_id = ?, key = ?, sha256 = ?, byte_size = ?, expires_at = ?, whole_cut = 0, replaced = 0,
                      updated_at = ? WHERE id = ?
                    """,
                arguments: [object.serverID, key, object.sha256.raw, object.size, Int64(clamping: expiresAt), Int64(stamp), item.id]
            )
            return true
        }
        guard let finalized else { return nil }
        guard finalized else { throw CancellationError() }
        return UploadItem(
            id: item.id, position: item.position, kind: item.kind, state: .finalized, fileName: item.fileName, mime: item.mime, width: item.width,
            height: item.height, durationMs: item.durationMs, title: item.title, thumb: item.thumb, prepared: true, attempts: item.attempts,
            serverID: object.serverID, key: key, sha256: object.sha256.raw, size: Int64(object.size), expiresAt: Int64(clamping: expiresAt)
        )
    }

    /// The answers to a finalize that say its object is no more (api §9).
    nonisolated static let objectEnded: Set<String> = ["gone", "not_found", "checksum_mismatch"]

    func finalizeUpload(_ object: ID16, token: String, inParts: Bool = false) async throws -> Wire.AttachmentFinalizeResponse {
        if let time = await reserveWait(bytes: 0) { throw UploadError.waits(time) }
        try Task.checkCancellation()
        if inParts, scope?.picturesWait == true { throw UploadError.transient }
        return try await (inParts ? api.ofParts : api).call("POST", "/v1/attachments/\(object.uuidString)/finalize", token: token)
    }

    /// Protocol §9 "Attachment ref".
    private nonisolated static func refMembers(_ item: UploadItem, includePicture: Bool) -> [String: Any] {
        var ref: [String: Any] = [
            "id": item.serverID ?? "", "key": Base64URL.encode(item.key ?? Data()), "sha256": Base64URL.encode(item.sha256 ?? Data()),
            "size": NSNumber(value: item.size), "type": item.mime ?? "application/octet-stream", "expires_at": NSNumber(value: item.expiresAt ?? 0),
        ]
        if includePicture {
            ref["w"] = NSNumber(value: max(1, item.width ?? 1))
            ref["h"] = NSNumber(value: max(1, item.height ?? 1))
            if item.kind == .video { ref["duration_ms"] = NSNumber(value: max(0, item.durationMs ?? 0)) }
            if let thumb = item.thumb, thumb.count <= 2048 { ref["thumb"] = thumb.base64EncodedString() }
        } else {
            ref["name"] = item.title ?? "File"
        }
        return ref
    }

    nonisolated static let reserveWaitsKey = "uploads.reserve-waits"

    /// Until when the server wants no reserve of `bytes`, or no part (`key`). A read that failed holds
    /// nothing back.
    func reserveWait(bytes: Int, key: String = reserveWaitsKey) async -> UInt64? {
        guard let store else { return nil }
        let data = try? await store.read { db in try db.engineValue(key) }
        return data.flatMap { try? JSONDecoder().decode(ReserveWaits.self, from: $0) }?.until(bytes: bytes, now: nowMs)
    }

    func noteReserveWait(until: UInt64, bytes: Int, key: String = reserveWaitsKey, isFailure: Bool = false) async {
        let now = nowMs
        // Lost, this item still waits (`retryLater`); others ask, and are told the same.
        await store?.attempt("messages.reserveWait") { db -> Void in
            var waits = try db.engineValue(key).flatMap { try? JSONDecoder().decode(ReserveWaits.self, from: $0) } ?? ReserveWaits()
            waits.add(until: until, bytes: bytes, now: now, isFailure: isFailure)
            try db.setEngineValue(key, try JSONEncoder().encode(waits))
        }
    }

    /// A transient failure: the item tries again on the ladder, and the message fails past it. The
    /// tries are this item's alone: the message's other items have their own. When Plain left the
    /// screen since this try began (`left`), or is away, iOS cut it short: no step of the ladder,
    /// and it starts again when Plain is back.
    private func retryLater(_ item: UploadItem, message: Int64, messageID: String, conversation: ID16, left: Int, notBefore: UInt64 = 0, isCut: Bool = false) async {
        guard let store else { return }
        let reach = scope?.uploadReach[item.id]
        if wasCutShort(since: left) {
            let clientBytes = ID16(uuidString: messageID)?.bytes ?? Data()
            if !active { scope?.cutUploads.insert(message) }
            // Lost, a row still marked as uploading starts again all the same (`startDueTransfers`
            // looks for both states).
            await store.attempt("messages.uploadCut") { db -> Void in
                guard try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [message, clientBytes]) != nil else { return }
                try Self.noteTry(of: item.id, isCut: isCut, reach: reach, in: db)
                try db.execute(
                    sql: "UPDATE attachment SET next_attempt_at = 0, state = CASE WHEN state = 11 THEN 10 ELSE state END WHERE message_id = ? AND direction = 1 AND state IN (10, 11)",
                    arguments: [message]
                )
            }
            // Away still: `setActive` starts it.
            if active { wakeTransfers(at: nowMs) }
            return
        }
        let ladder = FixedChoices.messagesTransferRetries
        // The server has more of it than when a try was last counted.
        let isFurther = reach.map { $0.bytes > $0.counted } ?? false
        let attempts = (isFurther ? 0 : Int(item.attempts)) + 1
        if attempts > ladder.count {
            let outbox = try? await store.read { db in try db.int("SELECT id FROM outbox WHERE message_id = ? AND kind = 0 AND state = 6", [message]) }
            if let outbox = outbox ?? nil, let client = ID16(uuidString: messageID) {
                await failUpload(message: message, outbox: outbox, client: client, conversation: conversation, reason: "upload_no_answer")
            }
            return
        }
        await rest(item, message: message, messageID: messageID, attempts: Int64(attempts), until: max(nowMs + UInt64(transferWait(attempts - 1) * 1000), notBefore), isCut: isCut, counts: true)
    }

    private func rest(_ item: UploadItem, message: Int64, messageID: String, attempts: Int64, until next: UInt64, isCut: Bool = false, counts: Bool = false) async {
        let reach = scope?.uploadReach[item.id]
        let clientBytes = ID16(uuidString: messageID)?.bytes ?? Data()
        // Lost, the wake below still comes; the ladder's step is counted again next time.
        let stored: Void? = await store?.attempt("messages.uploadRetry") { db -> Void in
            // By its client id: a row number can be taken again after a delete.
            guard try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [message, clientBytes]) != nil else { return }
            try Self.noteTry(of: item.id, isCut: isCut, reach: reach, in: db)
            try db.execute(
                sql: "UPDATE attachment SET attempts = ?, next_attempt_at = ?, state = 10 WHERE id = ? AND message_id = ? AND state IN (10, 11)",
                arguments: [attempts, Int64(next), item.id, message]
            )
        }
        if counts, stored != nil, let reach { noteCounted(reach, of: item.id) }
        await showHeldUploads()
        // The bar waits where it stood: the next try goes on from there.
        wakeTransfers(at: next)
    }

    /// A step of the ladder, moved a little either way.
    func transferWait(_ step: Int) -> TimeInterval {
        FixedChoices.messagesTransferRetries[step] * (1 + FixedChoices.messagesTransferJitter * (config.random() * 2 - 1))
    }

    /// The server's `Retry-After`, never earlier and a little later. That of a 5xx is cut as it is for
    /// sends (`AskedWait`): a try that ends so is none, or five of them would be "Not Delivered" long
    /// before the time the server named.
    func timeNamed(_ wait: TimeInterval, status: Int) -> (time: UInt64, isCut: Bool) {
        let asked = AskedWait(wait, isLimited: status >= 500)
        if asked.time < wait { return (asked.end(now: nowMs, random: config.random()), true) }
        let most = min(wait * FixedChoices.messagesTransferJitter, FixedChoices.messagesTransferServerSpread)
        return (nowMs + UInt64((wait + most * config.random()) * 1000), false)
    }

    private func wasCutShort(since left: Int) -> Bool { !active || timesLeft != left }

    /// Returns when nothing the person sent is due or on its way any more: what the app holds iOS's
    /// short background time for. It only waits: the loops send. What is still waiting then goes
    /// when Plain is back.
    /// - Parameter seconds: the most it waits for sends once no photo or file is on its way up.
    func sendsEnd(within seconds: TimeInterval = FixedChoices.messagesSendsEndLimit) async {
        var deadline = ContinuousClock.now + .seconds(seconds)
        while !Task.isCancelled {
            let (uploads, sends) = await withSession(orElse: (false, false)) { () -> (Bool, Bool) in
                if scope?.uploadTasks.isEmpty == false { return (true, false) }
                return (false, await sendsGoing())
            }
            if uploads {
                deadline = ContinuousClock.now + .seconds(seconds)
            } else if !sends || ContinuousClock.now >= deadline {
                return
            }
            try? await Task.sleep(for: FixedChoices.messagesSendsEndLook)
        }
    }

    /// The mark (`outbox.last_error`) of a message whose photos or file wait for the other side to
    /// accept the request. Its item stays `uploading` (6), so the conversation's later messages
    /// wait behind it, and no upload starts until `releaseHeldUploads`.
    nonisolated static let uploadHeld = "upload_request_pending"

    /// The message waits ("Sends when Ana accepts"), with its files, and goes up at the accept or
    /// at the next connect that finds the request accepted. Never failed.
    ///
    /// When the accept came while the reserve was on its way (`acceptCounts` moved since
    /// `accepts`), the item asks again at once. The count is read just before this write is queued,
    /// and the accept's row raises it before its own write: either this sees the count moved, or
    /// the accept's release runs after the mark is set and finds it.
    private func holdUpload(message: Int64, outbox: Int64, client: ID16, conversation: ID16, accepts: Int) async {
        guard let s = scope, let store = s.store else { return }
        let accepted = (s.acceptCounts[conversation] ?? 0) != accepts
        guard await store.attempt("messages.holdUpload", { db -> Void in
            guard try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [message, client.bytes]) != nil else { return }
            try db.execute(sql: "UPDATE attachment SET state = 10, attempts = 0, next_attempt_at = 0 WHERE message_id = ? AND direction = 1 AND state IN (10, 11)", arguments: [message])
            if accepted { return }
            try db.execute(sql: "UPDATE outbox SET last_error = ? WHERE id = ? AND client_id = ? AND state = 6", arguments: [Self.uploadHeld, outbox, client.bytes])
            try db.execute(sql: "UPDATE conversation SET outgoing_request = 1 WHERE server_id = ?", arguments: [conversation.uuidString])
        }) != nil else {
            // Not stored: the upload asks again after a rest, never at once (it would be refused
            // again and again).
            wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
            return
        }
        guard s.live else { return }
        let key = s.key
        // One more look once this upload's task has ended: the accept may have come, or a release
        // may run while the lists below are published, and a look that finds this task still listed
        // skips the message.
        defer { _ = Self.$bound.withValue(key) { Task { await self.kickTransfers() } } }
        if accepted { return }
        await publishAll()
        // Last, with nothing awaited after it: a late tick must not start the bar again.
        emitTransfer(conversation: conversation.uuidString, message: client.uuidString, nil)
        emit(.messagesChanged(conversationID: conversation.uuidString))
    }

    /// Lets the held photos and files of `conversationRow` (nil: of every conversation) ask the
    /// server again, in the caller's transaction. Each carries the mark of a send that was held, so
    /// its send ends the conversation's wait (`settle`). The caller then calls `kickTransfers`.
    nonisolated static func releaseHeldUploads(conversationRow: Int64? = nil, in db: Database) throws {
        var arguments: [(any DatabaseValueConvertible)?] = [Self.uploadHeld]
        if let conversationRow { arguments.append(conversationRow) }
        try db.execute(
            sql: "UPDATE outbox SET last_error = 'request_pending' WHERE state = 6 AND last_error = ?" + (conversationRow == nil ? "" : " AND conversation_id = ?"),
            arguments: StatementArguments(arguments)
        )
    }

    /// At each connect: the server's word on the requests this device still waits on, in case it
    /// missed an accept. Held photos and files go once the other side is no longer a request (asked
    /// first, so a video is not sealed at every connect only to be refused).
    ///
    /// One small GET per conversation (wire §5), off the connect's path, one pass at a time: a
    /// window of `messagesRequestRecheckLimit` waiting DMs, newest first, which moves on at each
    /// connect, and those holding uploads. The server learns no content, but it does see which
    /// conversations this device still treats as waiting, and when it asks. Only `accepted` ends a
    /// wait: a request still pending, deleted or under a block reads the same here.
    ///
    /// The wait ends on the accepting device's statement (protocol §10A). A bare `accepted` is the
    /// server's word: it counts only before the cut-over (`acceptNeedsProof`).
    func recheckRequests() async {
        guard let s = scope else { return }
        // A connect while a pass runs asks for one more after it: the running pass may have read
        // the server before what this connect would see.
        guard !s.requestRecheckRunning else { s.requestRecheckAgain = true; return }
        s.requestRecheckRunning = true
        repeat {
            s.requestRecheckAgain = false
            await recheckRequestsOnce()
        } while s.live && s.requestRecheckAgain
        s.requestRecheckRunning = false
    }

    private func recheckRequestsOnce() async {
        guard let s = scope, let startStore = s.store, let own = s.own else { return }
        let limit = FixedChoices.messagesRequestRecheckLimit, offset = s.requestRecheckOffset
        let waits = waitsSQL()
        typealias Asked = (row: Int64, id: String, dm: Bool, waiting: Bool, uploads: Bool)
        let (rows, waitingCount) = (try? await startStore.read { db -> ([Asked], Int) in
            let waitingCount = Int(try db.int("SELECT count(*) FROM conversation c WHERE c.kind = 0 AND \(waits)") ?? 0)
            return (try Row.fetchAll(
                db,
                sql: """
                    SELECT c.server_id, c.id, c.kind = 0 AS dm, c.kind = 0 AND \(waits) AS waiting,
                      EXISTS (SELECT 1 FROM outbox o WHERE o.conversation_id = c.id AND o.state = 6 AND o.last_error = ?) AS uploads
                    FROM conversation c
                    WHERE c.id IN (
                        SELECT c.id FROM conversation c WHERE c.kind = 0 AND \(waits) ORDER BY c.last_activity_at DESC, c.id LIMIT ? OFFSET ?
                      )
                       OR c.id IN (SELECT conversation_id FROM outbox WHERE state = 6 AND last_error = ?)
                    """,
                arguments: [Self.uploadHeld, limit, offset, Self.uploadHeld]
            ).map { (row: $0["id"] as Int64, id: $0["server_id"] as String, dm: ($0["dm"] as Int64) == 1, waiting: ($0["waiting"] as Int64) == 1, uploads: ($0["uploads"] as Int64) == 1) }, waitingCount)
        }) ?? ([], 0)
        guard s.live else { return }
        // The next connect looks at the next window; past the last, it starts again from the
        // newest.
        s.requestRecheckOffset = offset + limit < waitingCount ? offset + limit : 0
        var released = false
        for c in rows {
            guard s.live else { return }
            let info: Wire.ConversationResponse? = try? await authed { token throws(APIError) in
                try await self.api.call("GET", "/v1/conversations/\(c.id)", token: token)
            }
            guard s.live, let info else { continue }
            let others = info.members.filter { $0.accountID != own.account }
            if c.dm {
                // The answer must be about this DM: its id, and the one other member whose DM it is
                // (protocol §4). Any other answer does nothing.
                guard info.kind == .dm, others.count == 1, let conversation = ID16(uuidString: c.id), info.id == conversation,
                      Identifiers.dmConversationID(own.account, others[0].accountID) == conversation
                else { continue }
                let verdict = await judgeAccept(others[0].proof, conversation: conversation, peer: others[0].accountID)
                guard s.live else { return }
                if verdict == .refused {
                    // A statement that does not hold: no accept and no release, at any date.
                    Self.log.error("a conversation's accept statement does not hold; ignored")
                    continue
                }
                if c.waiting {
                    if verdict == .proven {
                        await healAccept(conversation, by: others[0].accountID, proven: true)
                    } else if await acceptProved(conversation) {
                        // Proved already by what this device holds (a message of theirs).
                        await healAccept(conversation, by: others[0].accountID, proven: true)
                    } else if others[0].state == .accepted, !acceptNeedsProof() {
                        // The server's word while that still counts.
                        await healAccept(conversation, by: others[0].accountID, proven: false)
                    }
                }
            }
            // Held photos and files ask again once nobody there is a request. In a DM that still
            // waits for a proved accept past the cut-over, that is only the server's word, and they
            // stay held: read in the transaction that would release them.
            if c.uploads, !others.contains(where: { $0.state == .request }) {
                guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return }
                let unproven = acceptNeedsProof() ? Self.unprovenSQL : "0"
                let row = c.row
                // Lost, the next connect's recheck releases them.
                let letGo = (await writeStore.attempt("messages.releaseUploads") { db -> Bool in
                    guard try db.int("SELECT 1 FROM conversation c WHERE c.id = ? AND NOT \(unproven)", [row]) != nil else { return false }
                    try Self.releaseHeldUploads(conversationRow: row, in: db)
                    return true
                }) ?? false
                if letGo { released = true }
            }
        }
        if released, s.live { kickTransfers() }
    }

    /// The server says the other member accepted a request this device still waits on: what the
    /// lost `request_accepted` row would have done. Nothing when the row came meanwhile.
    ///
    /// `accepted` counts only where it can mean an accept. The server must have taken a message of
    /// this account's: some servers list the other side as accepted until the first message (wire
    /// §8), and this account's name would go to someone who never accepted. And the other account
    /// must not be deleted: its memberships are listed as accepted.
    ///
    /// `proven`: the other member's device signed the accept (protocol §10A), so neither doubt
    /// applies; a deleted account still accepts nothing.
    @discardableResult
    private func healAccept(_ conversation: ID16, by account: ID16, proven: Bool) async -> Bool {
        guard let s = scope, let startStore = s.store, let own = s.own else { return false }
        if proven {
            noteAccept(conversation)
            let now = nowMs, waits = waitsSQL()
            // Lost, the next connect's recheck takes the proof again.
            let ended = (await startStore.attempt("messages.healProvenAccept") { db -> Bool in
                guard let id = try db.conversationRowID(conversation) else { return false }
                return try Self.noteProvenAccept(conversationRow: id, waits: waits, nowMs: now, in: db)
            }) ?? false
            guard s.live, ended else { return false }
            didAccept(conversation, by: account)
            await publishAll()
            emit(.messagesChanged(conversationID: conversation.uuidString))
            wakeOutbox()
            kickTransfers()
            return true
        }
        let begun = (try? await startStore.read { db in
            try db.int(
                """
                SELECT 1 FROM conversation c
                WHERE c.server_id = ? AND c.outgoing_request = 1
                  AND NOT EXISTS (SELECT 1 FROM contact WHERE account_id = ? AND state = 3)
                  AND EXISTS (SELECT 1 FROM message m JOIN contact k ON k.id = m.author_id
                              WHERE m.conversation_id = c.id AND k.account_id = ? AND m.seq IS NOT NULL)
                """,
                [conversation.uuidString, account.uuidString, own.account.uuidString]
            ) != nil
        }) ?? false
        // The date may have come while the devices were read: the server's word counts no more.
        guard s.live, begun, let answer = try? await refreshDevices(account), !answer.deleted, !acceptNeedsProof() else { return false }
        guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else { return false }
        noteAccept(conversation)
        let now = nowMs
        let healed = (await writeStore.attempt("messages.healAccept") { db -> Bool in
            guard try db.int(
                "SELECT 1 FROM conversation WHERE server_id = ? AND outgoing_request = 1 AND NOT EXISTS (SELECT 1 FROM contact WHERE account_id = ? AND state = 3)",
                [conversation.uuidString, account.uuidString]
            ) != nil else { return false }
            try Self.applyAccept(conversation: conversation, by: account, nowMs: now, in: db)
            return true
        }) ?? false
        guard s.live, healed else { return false }
        didAccept(conversation, by: account)
        await publishAll()
        emit(.messagesChanged(conversationID: conversation.uuidString))
        wakeOutbox()
        kickTransfers()
        return true
    }

    /// "Not Delivered", with Retry: the files stay for it.
    func failUpload(message: Int64, outbox: Int64, client: ID16, conversation: ID16, reason: String) async {
        guard let store else { return }
        guard await store.attempt("messages.failUpload", { db -> Void in
            guard try db.int("SELECT 1 FROM message WHERE id = ? AND client_id = ?", [message, client.bytes]) != nil else { return }
            try db.execute(sql: "UPDATE message SET state = 2 WHERE id = ? AND state = 0", arguments: [message])
            try db.execute(sql: "UPDATE outbox SET state = 3, last_error = ? WHERE id = ? AND client_id = ? AND state = 6", arguments: [reason, outbox, client.bytes])
            try db.execute(sql: "UPDATE attachment SET state = 10 WHERE message_id = ? AND state = 11", arguments: [message])
        }) != nil else {
            // Not stored: it still shows as sending, and the transfers try again after a rest.
            wakeTransfers(at: nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000))
            return
        }
        if let hook = uploadFailedForTest { await hook() } // test seam
        await sweepOpenReserves()
        grantPlaces()
        await publishAll()
        // Last, with nothing awaited after it: a late tick must not start the bar again.
        emitTransfer(conversation: conversation.uuidString, message: client.uuidString, nil)
        emit(.messagesChanged(conversationID: conversation.uuidString))
    }

    /// Retry on a message whose items did not all go up: they go on from where they stopped.
    /// - Parameter byPerson: a reconnect leaves the count of uploads that ended without an object.
    nonisolated static func requeueUploads(message: Int64, byPerson: Bool, nowMs: UInt64, in db: Database) throws -> Bool {
        guard try db.int("SELECT 1 FROM attachment WHERE message_id = ? AND direction = 1 AND state IN (10, 11)", [message]) != nil else { return false }
        if byPerson { try db.execute(sql: "UPDATE attachment SET replaced = 0 WHERE message_id = ? AND direction = 1", arguments: [message]) }
        try db.execute(sql: "UPDATE attachment SET attempts = 0, next_attempt_at = 0, state = 10 WHERE message_id = ? AND state IN (10, 11)", arguments: [message])
        try db.execute(
            sql: "UPDATE outbox SET state = 6, attempts = 0, last_error = NULL, next_attempt_at = ?, created_at = ? WHERE message_id = ? AND kind = 0 AND state = 3",
            arguments: [Int64(nowMs), Int64(nowMs), message]
        )
        return true
    }

    nonisolated static func keepSentAttachments(message: Int64, in db: Database) throws {
        try db.execute(sql: "UPDATE attachment SET state = 2 WHERE message_id = ? AND direction = 1 AND state = 12", arguments: [message])
    }

    // MARK: Receiving

    /// The attachment rows of a received `media` or `file` body, in its transaction. Returns the
    /// rows that load by themselves.
    nonisolated static func insertIncoming(_ body: Body, messageID: Int64, nowMs: UInt64, in db: Database) throws -> [Int64] {
        guard try db.int("SELECT 1 FROM attachment WHERE message_id = ? AND kind IN (0, 1, 4)", [messageID]) == nil else { return [] }
        var auto: [Int64] = []
        switch body {
        case .media(let items, _):
            for (position, ref) in items.enumerated() {
                let video = ref.type == .mp4
                let loads = video
                    ? AttachmentCipher.plaintextLength(objectLength: Int(ref.size)).map { $0 <= FixedChoices.messagesAutoLoadVideoBytes } == true : !ref.later
                try db.execute(
                    sql: """
                        INSERT INTO attachment (message_id, server_id, position, kind, direction, byte_size, sha256, key, mime, width, height, duration_ms,
                          state, expires_at, thumb, auto, later, updated_at)
                        VALUES (?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        messageID, ref.id.uuidString, position, (video ? StoredAttachmentKind.video : .photo).rawValue, Int64(clamping: ref.size),
                        ref.sha256.raw, ref.key, ref.type.rawValue, Int64(clamping: ref.w), Int64(clamping: ref.h), ref.durationMs.map { Int64(clamping: $0) },
                        Int64(clamping: ref.expiresAt), ref.thumb, loads, ref.later, Int64(nowMs),
                    ]
                )
                if loads { auto.append(db.lastInsertedRowID) }
            }
        case .file(let ref, _):
            try db.execute(
                sql: """
                    INSERT INTO attachment (message_id, server_id, position, kind, direction, byte_size, sha256, key, mime, state, expires_at, title,
                      auto, updated_at)
                    VALUES (?, ?, 0, 4, 0, ?, ?, ?, ?, 0, ?, ?, 0, ?)
                    """,
                arguments: [
                    messageID, ref.id.uuidString, Int64(clamping: ref.size), ref.sha256.raw, ref.key, ref.type, Int64(clamping: ref.expiresAt), ref.name,
                    Int64(nowMs),
                ]
            )
        default:
            break
        }
        return auto
    }

    func startLoads(_ rows: [Int64], conversation: ID16) {
        guard let s = scope, !s.picturesWait else { return }
        for row in rows where s.loadTasks[row] == nil && !s.loadQueue.contains(row) { s.loadQueue.append(row) }
        startQueuedLoads()
    }

    func setNetworkIsFree(_ free: Bool) async {
        guard networkIsFree != free else { return }
        networkIsFree = free
        await withSession(orElse: ()) { await syncOpenChatLoads() }
    }

    /// The newest large videos of the chats on screen load by themselves while the network costs
    /// nothing and Plain is in front; when any of that ends, they stop. A tap makes one the
    /// person's own: it goes on wherever they go. One that failed tries again on the ladder, and
    /// past it waits for a tap.
    func syncOpenChatLoads() async {
        guard let s = scope else { return }
        let open = networkIsFree && active ? s.visibleConversations : []
        for (row, conversation) in s.openChatLoads where !open.contains(conversation) { stopOpenChatLoad(row, in: s) }
        setOpenChatWaits(s.openChatWaits.filter { open.contains($0.value.conversation) }, in: s)
        guard !open.isEmpty, let store = s.store else { return }
        let now = nowMs, known = Set(s.openChatWaits.keys)
        let found = try? await store.read { db -> [(row: Int64, wait: OpenChatWait, size: Int64, next: Int64)] in
            try open.flatMap { conversation -> [(row: Int64, wait: OpenChatWait, size: Int64, next: Int64)] in
                guard let conversationRow = try db.conversationRowID(conversation) else { return [] }
                // The newest few are chosen first and what is missing of them loads: one that is
                // here now never brings an older one in its place.
                return try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, server_id, byte_size, next_attempt_at FROM (
                          SELECT a.id, a.server_id, a.byte_size, a.state, a.key, a.expires_at, a.attempts, a.next_attempt_at FROM attachment a JOIN message m ON m.id = a.message_id
                          WHERE m.conversation_id = ? AND m.state != 4 AND a.kind = 1 AND a.byte_size > ? AND a.state IN (0, 1, 2)
                          ORDER BY m.sort_key DESC, a.position LIMIT ?
                        ) WHERE state = 0 AND key IS NOT NULL AND attempts < ? AND (expires_at = 0 OR expires_at > ?)
                        """,
                    arguments: [
                        conversationRow, Int64(FixedChoices.messagesAutoLoadVideoBytes), FixedChoices.messagesOpenChatVideos,
                        FixedChoices.messagesTransferRetries.count, Int64(now) + 3_600_000,
                    ]
                ).map {
                    (row: $0["id"], wait: OpenChatWait(conversation: conversation, serverID: $0["server_id"] ?? ""), size: $0["byte_size"] ?? 0, next: $0["next_attempt_at"] ?? 0)
                }
            }
        }
        // Left, or on cellular, while the store was read.
        guard s.live, networkIsFree, active, let found else { return }
        var room = roomForOpenChatLoads(in: store)
        // One whose try is just ending, or ended during the read, is not in what was read.
        var waits = s.openChatWaits.filter { s.loadTasks[$0.key] != nil || !known.contains($0.key) }
        for video in found where s.visibleConversations.contains(video.wait.conversation) {
            if s.openChatLoads[video.row] != nil { waits[video.row] = video.wait }
            guard s.loadTasks[video.row] == nil, !s.loadQueue.contains(video.row), video.size <= room else { continue }
            waits[video.row] = video.wait
            guard video.next <= Int64(now) else {
                wakeTransfers(at: UInt64(video.next))
                continue
            }
            room -= video.size
            s.openChatLoads[video.row] = video.wait.conversation
            s.loadQueue.append(video.row)
        }
        startQueuedLoads()
        setOpenChatWaits(waits, in: s)
    }

    /// One that no longer tries by itself says "Tap to load" again, and one that does no longer says it. One
    /// that loads now says so itself.
    private func setOpenChatWaits(_ waits: [Int64: OpenChatWait], in s: AccountSession) {
        let before = s.openChatWaits
        s.openChatWaits = waits
        var changed: Set<ID16> = []
        for (row, wait) in before where waits[row] == nil && s.loadTasks[row] == nil {
            endLoad(wait.serverID)
            changed.insert(wait.conversation)
        }
        for (row, wait) in waits where before[row] == nil && s.loadTasks[row] == nil { changed.insert(wait.conversation) }
        for conversation in changed { emit(.messagesChanged(conversationID: conversation.uuidString)) }
    }

    /// What iOS lets go to things nobody asked for: on a full phone, nothing loads by itself.
    private func roomForOpenChatLoads(in store: SessionStore) -> Int64 {
        guard let folder = store.directory else { return .max }
        // A simulator's disk is the Mac's, which has no such figure.
        #if os(iOS) && !targetEnvironment(simulator)
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForOpportunisticUsageKey])
        return values?.volumeAvailableCapacityForOpportunisticUsage ?? 0
        #else
        _ = folder
        return .max
        #endif
    }

    private func stopOpenChatLoad(_ row: Int64, in s: AccountSession) {
        s.openChatLoads[row] = nil
        s.loadQueue.removeAll { $0 == row }
        guard let running = s.loadTasks[row] else { return }
        s.stoppingLoads.insert(row)
        running.task.cancel()
    }

    func loadAttachment(messageID: String, index: Int, conversationID: String) async {
        await withSession(orElse: ()) {
            guard let s = scope, let store = s.store, let conversation = ID16(uuidString: conversationID), let client = ID16(uuidString: messageID) else { return }
            let running = Set(s.loadTasks.keys)
            // Lost, the tap did nothing and the item still shows "Tap to load".
            let row = await store.attempt("messages.loadAttachment") { db -> Int64? in
                guard let conversationRow = try db.conversationRowID(conversation),
                      let item = try Row.fetchOne(
                          db,
                          sql: """
                          SELECT a.id, a.state FROM attachment a JOIN message m ON m.id = a.message_id
                          WHERE m.conversation_id = ? AND m.client_id = ? AND m.state != 4 AND a.position = ? AND a.kind IN (0, 1, 4) AND a.state IN (0, 1, 3)
                            AND a.key IS NOT NULL AND NOT \(Self.awaitedSQL)
                          ORDER BY m.id LIMIT 1
                          """,
                          arguments: [conversationRow, client.bytes, index]
                      )
                else { return nil }
                let id: Int64 = item["id"]
                // On its way by itself: it goes on, now as the person's own.
                if (item["state"] as Int64) == 1, running.contains(id) {
                    try db.execute(sql: "UPDATE attachment SET auto = 1 WHERE id = ?", arguments: [id])
                    return id
                }
                // A tap asks again: what failed for the network, or never loaded.
                try db.execute(sql: "UPDATE attachment SET state = 0, attempts = 0, next_attempt_at = 0, auto = 1 WHERE id = ?", arguments: [id])
                return id
            }
            guard let row = row ?? nil else { return }
            // Asked for: leaving the chat no longer stops it.
            s.openChatLoads[row] = nil
            s.openChatWaits[row] = nil
            // Told to stop a moment ago: it starts again as soon as that has ended.
            if s.stoppingLoads.contains(row) { s.askedLoads.insert(row) }
            startLoads([row], conversation: conversation)
        }
    }

    private func startQueuedLoads() {
        guard let s = scope else { return }
        let key = s.key
        while s.loadTasks.count < FixedChoices.messagesMaxDownloads, !s.loadQueue.isEmpty {
            let row = s.loadQueue.removeFirst()
            guard s.loadTasks[row] == nil else { continue }
            let id = UUID()
            let task = Self.$bound.withValue(key) {
                Task { await self.download(row, id: id) }
            }
            s.loadTasks[row] = (id: id, task: task)
        }
    }

    private func download(_ row: Int64, id: UUID) async {
        guard let s = scope else { return }
        defer {
            s.tellingLoads.remove(id)
            if s.loadTasks[row]?.id == id {
                s.loadTasks[row] = nil
                let isOpenChats = s.openChatLoads.removeValue(forKey: row) != nil
                if s.askedLoads.remove(row) != nil, s.live { s.loadQueue.append(row) }
                if s.stoppingLoads.remove(row) != nil, s.live {
                    // Its slot is free, and the chat may be open again by now.
                    startQueuedLoads()
                    _ = Self.$bound.withValue(s.key) { Task { await self.syncOpenChatLoads() } }
                } else if !Task.isCancelled, s.live {
                    startQueuedLoads()
                    // One that failed gets its next try's wake here: a wake that came before this
                    // task ended passed it over.
                    if isOpenChats { _ = Self.$bound.withValue(s.key) { Task { await self.syncOpenChatLoads() } } }
                }
                // Not before: a wake passes over a row whose task still runs.
                if let next = s.nextTries.removeValue(forKey: row), s.live { wakeTransfers(at: next) }
            }
        }
        guard let startStore = s.store, let token = s.token, let folder = attachmentsFolder() else { return }
        let sessionKey = Self.bound ?? current.key
        let now = nowMs
        // Nobody asked for it: it loads only because its chat is open (`syncOpenChatLoads`).
        let byItself = s.openChatLoads[row] != nil
        struct Load: Sendable {
            let serverID: String, key: Data, sha256: Data, size: Int64, mime: String, kind: Int64, expiresAt: Int64, attempts: Int64
            let client: Data, conversation: String, auto: Bool, position: Int
            /// Asked for by the id of its first message: only its sender knows more of it.
            let isFirstID: Bool
        }
        let load = await startStore.attempt("messages.claimLoad") { db -> Load? in
            guard let r = try Row.fetchOne(
                db,
                sql: """
                    SELECT a.server_id, a.key, a.sha256, a.byte_size, a.mime, a.kind, a.expires_at, a.attempts, a.auto, a.position, m.client_id, c.server_id AS conversation,
                      a.later = 1 AND a.object_n = 0 AS first_id
                    FROM attachment a JOIN message m ON m.id = a.message_id JOIN conversation c ON c.id = m.conversation_id
                    WHERE a.id = ? AND a.state = 0 AND m.state != 4 AND NOT \(Self.awaitedSQL)
                    """,
                arguments: [row]
            ), let serverID: String = r["server_id"], let key: Data = r["key"], let sha: Data = r["sha256"] else { return nil }
            try db.execute(sql: "UPDATE attachment SET state = 1 WHERE id = ?", arguments: [row])
            return Load(
                serverID: serverID, key: key, sha256: sha, size: r["byte_size"], mime: r["mime"] ?? "", kind: r["kind"], expiresAt: r["expires_at"] ?? 0,
                attempts: r["attempts"], client: r["client_id"], conversation: r["conversation"], auto: (r["auto"] as Int64) == 1,
                position: Int(r["position"] as Int64), isFirstID: (r["first_id"] as Int64) == 1
            )
        }
        guard s.live, let load = load ?? nil, let client = ID16(blob: load.client), let sha256 = Bytes32(load.sha256) else { return }
        let messageID = client.uuidString
        let conversation = load.conversation
        let staging = ensureStagingFolder(for: s, base: startStore.directory ?? scratchFolder)
        emit(.messagesChanged(conversationID: conversation))
        /// The claim goes back, so the item can load again: true once it is written.
        func giveBack() async -> Bool {
            // A task of its own: the store refuses the writes of a cancelled one, and the item
            // would stand as loading. A write the disk refused is tried again after a rest.
            await Task {
                for attempt in 1 ... 3 {
                    guard s.live, let store = s.store, startStore.sameLease(store) else { return false }
                    if let isThere = await store.attempt("messages.releaseLoad", { db -> Bool in
                        try db.execute(sql: "UPDATE attachment SET state = 0 WHERE id = ? AND state = 1 AND server_id = ?", arguments: [row, load.serverID])
                        return db.changesCount > 0
                    }) {
                        if !isThere, s.live, await !isNamedAgain(row, load.serverID) { dropIncoming(row: row, serverID: load.serverID) }
                        return true
                    }
                    if attempt < 3 { await config.sleep(FixedChoices.messagesWriteRetryDelay) }
                }
                return false
            }.value
        }
        /// - Parameter givesUp: past its ladder it waits for a tap, never retrying by itself again.
        func finish(
            state: StoredAttachmentState, stagedFile: URL? = nil, file: String? = nil, retryAt: UInt64? = nil, moved: Bool = false, givesUp: Bool = false
        ) async {
            s.tellingLoads.remove(id)
            func removeStaged() {
                if let stagedFile { try? FileManager.default.removeItem(at: stagedFile) }
            }
            guard s.live, let writeStore = s.store, startStore.sameLease(writeStore) else {
                removeStaged()
                return
            }
            let stamp = nowMs
            // Not stored: tried again after a rest, with the staged file kept; still not stored,
            // the claim goes back so a later pass (or the next launch, `recoverTransfers`) loads it
            // again, and the staged file goes.
            var installed: Bool?
            for attempt in 1 ... 3 {
                guard s.live, let attemptStore = s.store, startStore.sameLease(attemptStore) else {
                    removeStaged()
                    return
                }
                installed = await attemptStore.attempt("messages.installLoad") { db -> Bool in
                    guard try db.int("SELECT 1 FROM attachment WHERE id = ? AND state = 1 AND server_id = ?", [row, load.serverID]) != nil else { return false }
                    var movedDestination: URL?
                    if let stagedFile, let file {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let destination = folder.appending(path: file)
                        try FileManager.default.moveItem(at: stagedFile, to: destination)
                        movedDestination = destination
                    }
                    do {
                        try db.execute(
                            sql: """
                                UPDATE attachment SET state = ?, file_name = ?, attempts = CASE WHEN ? THEN 1 ELSE attempts + ? END, next_attempt_at = ?, updated_at = ?,
                                  key = CASE WHEN ? = 4 AND later = 0 THEN NULL ELSE key END, auto = CASE WHEN ? THEN 0 ELSE auto END WHERE id = ?
                                """,
                            arguments: [state.rawValue, file, moved, retryAt == nil && !givesUp ? 0 : 1, Int64(retryAt ?? 0), Int64(stamp), state.rawValue, givesUp, row]
                        )
                    } catch {
                        if let destination = movedDestination, let stagedFile {
                            if (try? FileManager.default.moveItem(at: destination, to: stagedFile)) == nil {
                                try? FileManager.default.removeItem(at: destination)
                            }
                        }
                        throw error
                    }
                    return true
                }
                if installed != nil || attempt == 3 { break }
                await config.sleep(FixedChoices.messagesWriteRetryDelay)
            }
            if installed == nil, await giveBack() { s.nextTries[row] = nowMs + UInt64(FixedChoices.messagesWriteRetryDelay * 1000) }
            // Unsent or deleted while it came, or failed to install: only the staging file is
            // cleaned up.
            if installed != true { removeStaged() }
            guard s.live else { return }
            // What came stays only for a row that loads again.
            if installed == false || installed == true && state != .remote { dropIncoming(row: row, serverID: load.serverID) }
            // A photo or video that tries again by itself keeps the share it shows.
            if installed != true || retryAt == nil || load.kind == StoredAttachmentKind.file.rawValue || s.stoppingLoads.contains(row) {
                endLoad(load.serverID)
                s.openChatWaits[row] = nil
            } else if let conversation = s.openChatLoads[row] {
                s.openChatWaits[row] = OpenChatWait(conversation: conversation, serverID: load.serverID)
            }
            emit(.messagesChanged(conversationID: conversation))
            if installed == true { s.nextTries[row] = retryAt }
        }
        /// Not on the server, which of a first id says only that its sender is not done: it waits again.
        func gone(_ state: StoredAttachmentState) async {
            if load.isFirstID { await finish(state: .remote, givesUp: true) } else { await finish(state: state) }
        }
        // Gone on the server (S12.1, its hour of margin): "No longer available". A first id's time is
        // that of an upload still on its way.
        guard load.isFirstID || UInt64(max(0, load.expiresAt)) > now + 3_600_000 || load.expiresAt == 0 else { return await finish(state: .expired) }
        let limit = load.kind == StoredAttachmentKind.photo.rawValue ? FixedChoices.messagesPhotoMaxBytes : FixedChoices.messagesVideoMaxBytes
        guard load.size > 0, load.size <= Int64(limit) else { return await finish(state: .failed, givesUp: load.isFirstID) }
        let object = SealedObject(row: row, serverID: load.serverID, size: Int(load.size), sha256: sha256)
        let afterDecrypt = decryptAfterFinishForTest
        var decryptStarted = false
        defer { if decryptStarted { afterDecrypt?() } }
        func releaseClaim() async {
            s.tellingLoads.remove(id)
            _ = await giveBack()
            // In a task of its own, for the same reason.
            await Task { await self.sweepIncoming() }.value
            if s.live {
                endLoad(load.serverID)
                emit(.messagesChanged(conversationID: conversation))
            }
        }
        do {
            let sealedFile: URL
            s.tellingLoads.insert(id)
            do {
                sealedFile = try await fetchSealed(object, token: token, onlyWhereFree: byItself) { here in
                    emitLoad(load.serverID, message: messageID, index: load.position, here * 0.95)
                } progress: { [weak self] fraction in
                    Task {
                        guard let self else { return }
                        await self.inSession(sessionKey) {
                            await self.loadMoved(id, load.serverID, message: messageID, index: load.position, fraction * 0.95)
                        }
                    }
                }
            } catch let error as APIError {
                // Refusals of the download API go through the originating session's handler first.
                let sessionHandled = handleBestEffortSessionError(error, session: sessionKey, token: token)
                let localRefusal: Bool
                if case .noLocalToken = error { localRefusal = true } else { localRefusal = false }
                if sessionHandled || localRefusal || !s.live {
                    await releaseClaim()
                    return
                }
                throw error
            }
            if let hook = incomingBeforeOpenForTest { await hook() }
            guard s.live else { return }
            let ext = Self.fileExtension(mime: load.mime, kind: load.kind)
            let name = MediaPreparer.name(ext)
            // Detached work writes only into this session's staging folder.
            let staged = staging.appending(path: name)
            let key = load.key, size = Int(load.size), kind = load.kind
            let beforeCreate = decryptBeforeCreateHook
            decryptStarted = true
            try await Task.detached(priority: .utility) {
                try AttachmentCipher.openFile(
                    from: sealedFile, to: staged, key: key, expectedSize: size, expectedSHA256: sha256,
                    beforeCreateDestination: beforeCreate
                )
                // Never trusted as a picture until ImageIO reads its size.
                if kind == StoredAttachmentKind.photo.rawValue, !Self.isImage(staged) {
                    try? FileManager.default.removeItem(at: staged)
                    throw AttachmentError.badChunk
                }
            }.value
            guard !Task.isCancelled, s.live else {
                try? FileManager.default.removeItem(at: staged)
                if Task.isCancelled { throw CancellationError() }
                return
            }
            await finish(state: .stored, stagedFile: staged, file: name)
        } catch _ where Task.isCancelled {
            // Stopped (its chat was left): whatever error that came as, it says nothing of the
            // item.
            await releaseClaim()
        } catch is UnwantedObject {
            await releaseClaim()
        } catch let refusal as BucketRefusal {
            switch refusal.status {
            case 429, 500...: await failLoad(row, load.attempts, auto: load.auto, byItself: byItself, moved: gotFurther(object), finish: finish)
            case 410: await gone(.expired)
            default: await gone(.failed)
            }
        } catch let error as APIError where error.isUnknownOutcome || {
            if case .http(let status, _, _, _) = error { return status >= 500 || status == 429 }
            return false
        }() {
            await failLoad(row, load.attempts, auto: load.auto, byItself: byItself, moved: gotFurther(object), finish: finish)
        } catch let error as APIError {
            if case .http(410, _, _, _) = error { return await gone(.expired) }
            await gone(.failed)
        } catch is AttachmentError {
            // A wrong length, hash or chunk: refused whole, and never asked for again.
            await finish(state: .failed, givesUp: load.isFirstID)
        } catch {
            guard s.live else { return }
            await failLoad(row, load.attempts, auto: load.auto, byItself: byItself, moved: gotFurther(object), finish: finish)
        }
    }

    func emitLoad(_ serverID: String, message: String, index: Int, _ fraction: Double) {
        guard let s = scope else { return }
        var shown = s.loadsShown[serverID] ?? LoadShown(message: message, index: index)
        guard shown.tells(fraction, at: .now) else { return }
        s.loadsShown[serverID] = shown
        emit(.load(messageID: message, index: index, fraction: fraction))
    }

    func endLoad(_ serverID: String) {
        guard let shown = scope?.loadsShown.removeValue(forKey: serverID) else { return }
        emit(.load(messageID: shown.message, index: shown.index, fraction: nil))
    }

    /// One late behind its download's end is nobody's.
    private func loadMoved(_ id: UUID, _ serverID: String, message: String, index: Int, _ fraction: Double) {
        guard scope?.tellingLoads.contains(id) == true else { return }
        emitLoad(serverID, message: message, index: index, fraction)
    }

    /// The network: the row goes back to `remote` and, if it loads by itself, tries again on the
    /// ladder, from its start when it got further (`moved`); a tap asks again at any time.
    private func failLoad(
        _ row: Int64, _ attempts: Int64, auto: Bool, byItself: Bool, moved: Bool,
        finish: (StoredAttachmentState, URL?, String?, UInt64?, Bool, Bool) async -> Void
    ) async {
        let ladder = FixedChoices.messagesTransferRetries, attempts = moved ? 0 : attempts
        // Tapped while it loaded by itself: the person's own by now.
        let auto = auto || byItself && scope?.openChatLoads[row] == nil
        // An open chat's video has one try less (`syncOpenChatLoads`): none is promised that never comes.
        let isSpent = Int(attempts) + (auto ? 0 : 1) >= ladder.count
        let next = (auto || byItself) && !isSpent ? nowMs + UInt64(transferWait(Int(attempts)) * 1000) : nil
        await finish(.remote, nil, nil, next, moved && next != nil, next == nil && (auto || byItself))
        await sweepIncoming()
    }

    private nonisolated static func isImage(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }
        return ((p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0) > 0
    }

    /// What Quick Look and AVFoundation go by. A file's comes from its MIME type only, never from
    /// the sender's name, so a name can't make a file open as something else.
    nonisolated static func fileExtension(mime: String, kind: Int64) -> String {
        switch mime {
        case "image/jpeg": return "jpg"
        case "image/png": return "png"
        case "image/heic": return "heic"
        case "video/mp4": return "mp4"
        default:
            return kind == StoredAttachmentKind.file.rawValue ? (MediaFiles.extensionFor(mime: mime) ?? "bin") : "bin"
        }
    }

    // MARK: Reading

    /// - Parameter waiting: rows that try again by themselves though nobody asked for them (`openChatWaits`).
    nonisolated static func attachments(
        of ids: [Int64], directory: URL?, waiting: Set<Int64> = [], in db: Database
    ) throws -> [Int64: [MessageAttachment]] {
        guard !ids.isEmpty else { return [:] }
        var out: [Int64: [MessageAttachment]] = [:]
        for r in try Row.fetchAll(
            db,
            sql: """
                SELECT id, message_id, position, kind, direction, state, file_name, width, height, duration_ms, thumb, title, mime, byte_size,
                  auto = 1 AND (kind IN (0, 1) OR attempts = 0 AND next_attempt_at = 0) AS comes,
                  \(awaitedSQL(nil)) AS awaited
                FROM attachment WHERE kind IN (0, 1, 4) AND message_id IN (\(ids.map { _ in "?" }.joined(separator: ","))) ORDER BY message_id, position
                """,
            arguments: StatementArguments(ids)
        ) {
            guard let kind = MessageAttachment.Kind(rawValue: Int(r["kind"] as Int64)),
                  let stored = StoredAttachmentState(rawValue: r["state"]) else { continue }
            let file = (r["file_name"] as String?).flatMap { directory?.appending(path: $0) }
            let state: MessageAttachment.State = switch stored {
            case .stored, .finalized: file == nil ? .unavailable : .ready
            // One that loads by itself never says "Tap to load": not before its first try, and a photo
            // or video not between two.
            case .remote where (r["awaited"] as Int64) == 1: .awaited
            case .remote: (r["comes"] as Int64) == 1 || waiting.contains(r["id"]) ? .loading : .remote
            case .downloading: .loading
            case .local, .uploading: .uploading
            case .failed where (r["awaited"] as Int64) == 1: .awaited
            case .failed, .expired, .deleted, .cancelled: .unavailable
            }
            let encrypted = Int(r["byte_size"] as Int64)
            // Outgoing files not sealed yet hold their own size; every other row the object's.
            let plain = stored == .local || stored == .uploading ? encrypted : AttachmentCipher.plaintextLength(objectLength: encrypted) ?? encrypted
            out[r["message_id"], default: []].append(MessageAttachment(
                index: Int(r["position"] as Int64), kind: kind, width: Int(r["width"] as Int64? ?? 0), height: Int(r["height"] as Int64? ?? 0),
                durationMs: (r["duration_ms"] as Int64?).map { UInt64(max(0, $0)) }, thumb: r["thumb"],
                file: state == .ready || state == .uploading ? file : nil, state: state, name: r["title"],
                mimeType: r["mime"] ?? "application/octet-stream", byteSize: Int64(plain)
            ))
        }
        return out
    }
}

enum MediaFiles {
    static func extensionFor(mime: String) -> String? {
        let known: [String: String] = [
            "application/pdf": "pdf", "text/plain": "txt", "application/zip": "zip", "text/csv": "csv", "application/json": "json",
            "application/msword": "doc", "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
            "application/vnd.ms-excel": "xls", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
            "application/vnd.ms-powerpoint": "ppt", "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
            "application/vnd.apple.pages": "pages", "application/vnd.apple.numbers": "numbers", "application/vnd.apple.keynote": "key",
            "audio/mpeg": "mp3", "audio/mp4": "m4a", "video/quicktime": "mov", "image/gif": "gif", "image/webp": "webp", "text/html": "txt", "image/svg+xml": "txt", "application/xhtml+xml": "txt", "text/xml": "txt", "application/xml": "txt",
            "text/markdown": "md", "application/rtf": "rtf",
        ]
        if let ext = known[mime] { return ext }
        // Anything a viewer would run as a page (scripts, markup) opens as plain text.
        if mime.contains("html") || mime.contains("xml") || mime.contains("javascript") { return "txt" }
        return UTType(mimeType: mime)?.preferredFilenameExtension.flatMap { $0.allSatisfy { $0.isLetter || $0.isNumber } ? $0 : nil }
    }
}

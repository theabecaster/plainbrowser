import Foundation
import MessagesCore
import PlainSQLite

// Sealed objects on their way up in parts (storage S12.7): each is a file in `Attachments/Sending/`,
// named by its row and the server's id. A key seals once, so every part of one object is read from
// this file.
extension MessagesEngine {
    /// Under `Attachments/`, so it goes with it at a sign-out.
    private func sendingPath() -> URL? { attachmentsFolder()?.appending(path: "Sending") }

    /// Nil when it can't be kept out of the backup: nothing goes up in parts then.
    func sendingFolder() -> URL? { sendingPath().flatMap(unbackedFolder) }

    nonisolated static func sendingName(row: Int64, serverID: String) -> String { "\(row)-\(serverID)" }

    /// Keeps the sealed file and its reservation, in one write: before the first part leaves. Nil when
    /// the folder can't be kept out of the backup: the object then goes up whole.
    ///
    /// `sealed` stays where it is unless this returns a file, so a write that failed is asked for again
    /// and nothing is sealed twice. Throws `UnwantedObject` when the row is gone or has another file.
    /// - Parameter ends: when the server ends the upload, kept as the row's `expires_at`.
    func keepSealed(_ sealed: URL, as object: SealedObject, key: Data, of fileName: String, ends: UInt64) async throws -> URL? {
        guard let s = scope, s.live, let store = s.store else { throw CancellationError() }
        guard let folder = sendingFolder() else { return nil }
        guard MediaPreparer.size(of: sealed) == object.size, let length = AttachmentCipher.plaintextLength(objectLength: object.size) else {
            throw AttachmentError.badLength
        }
        let file = folder.appending(path: Self.sendingName(row: object.row, serverID: object.serverID)), now = nowMs
        let kept = await store.attemptReporting("messages.keepSealed") { db -> Bool in
            // By its file name too: a row number can be taken again after a delete.
            guard try db.int("SELECT 1 FROM attachment WHERE id = ? AND file_name = ? AND direction = 1 AND state IN (10, 11)", [object.row, fileName]) != nil
            else { return false }
            let fm = FileManager.default
            #if os(iOS)
            try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: sealed.path)
            #endif
            // Left by a write that failed.
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            // A second name, not a move: the first one outlives a commit that fails.
            try fm.linkItem(at: sealed, to: file)
            // The length too: the object's is counted from it.
            try db.execute(
                sql: "UPDATE attachment SET server_id = ?, key = ?, sha256 = ?, byte_size = ?, expires_at = ?, updated_at = ? WHERE id = ?",
                arguments: [object.serverID, key, object.sha256.raw, length, Int64(clamping: ends), Int64(now), object.row]
            )
            return true
        }
        guard try kept.get() else { throw UnwantedObject() }
        try? FileManager.default.removeItem(at: sealed)
        guard s.live else { throw CancellationError() }
        s.checkedSending.insert(object.serverID)
        return file
    }

    /// The kept file, when it is the object: its size at each call, its hash once per launch. Nil when
    /// it is missing or damaged: the upload is then replaced, under a fresh key. Throws when it can't be
    /// read, which says nothing of it.
    func keptSealed(_ object: SealedObject) async throws -> URL? {
        guard let s = scope, s.live, let folder = sendingPath() else { throw CancellationError() }
        let file = folder.appending(path: Self.sendingName(row: object.row, serverID: object.serverID))
        do {
            guard try RestOfObject.length(of: file) == object.size else { return nil }
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return nil }
        guard !s.checkedSending.contains(object.serverID) else { return file }
        let isWhole = try await Task.detached(priority: .utility) {
            try AttachmentCipher.isObject(file, size: object.size, sha256: object.sha256)
        }.value
        guard s.live else { throw CancellationError() }
        guard isWhole else { return nil }
        s.checkedSending.insert(object.serverID)
        return file
    }

    func dropSending(row: Int64, serverID: String) {
        guard let folder = sendingPath() else { return }
        scope?.checkedSending.remove(serverID)
        try? FileManager.default.removeItem(at: folder.appending(path: Self.sendingName(row: row, serverID: serverID)))
    }

    /// A file stays only while an item that still goes up names it. The upload of one that waits for a
    /// person ("Not Delivered", held for an accept) is given up once the server has ended it.
    func sweepSending() async {
        guard let s = scope, let store = s.store, let folder = sendingPath() else { return }
        @Sendable func files() -> [URL] { (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] }
        if files().isEmpty {
            // A restored backup brings the rows alone.
            let open = try? await store.read { db in try db.int("SELECT 1 FROM attachment WHERE direction = 1 AND state IN (10, 11) AND server_id IS NOT NULL LIMIT 1") }
            guard open ?? nil != nil else { return }
        }
        // Listed inside the write: a file gets its name in the same write as its row (`keepSealed`).
        let now = Int64(sampledServerNowMs ?? nowMs)
        await store.attempt("messages.sweepSending") { db -> Void in
            try db.execute(
                sql: """
                    UPDATE attachment SET server_id = NULL, key = NULL, sha256 = NULL, expires_at = NULL
                    WHERE direction = 1 AND state IN (10, 11) AND server_id IS NOT NULL AND expires_at <= ?
                      AND NOT EXISTS (SELECT 1 FROM outbox o WHERE o.message_id = attachment.message_id AND o.kind = 0 AND o.state = 6
                                      AND o.last_error IS NOT '\(Self.uploadHeld)')
                    """,
                arguments: [now]
            )
            let named = try Set(Row.fetchAll(
                db, sql: "SELECT id, server_id FROM attachment WHERE direction = 1 AND state IN (10, 11) AND server_id IS NOT NULL"
            ).map { Self.sendingName(row: $0["id"], serverID: $0["server_id"]) })
            for file in files() where !named.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
        }
    }
}

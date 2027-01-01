import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// As after a relaunch: every kept file's hash is checked again.
    fileprivate func forgetCheckedSendingForTest() { scope?.checkedSending = [] }
    fileprivate func stagedForTest(_ data: Data) throws -> URL {
        let folder = ensureStagingFolder(for: try #require(scope), base: scratchFolder)
        let file = folder.appending(path: UUID().uuidString)
        try data.write(to: file)
        return file
    }
}

/// The sealed file of an upload in parts (storage S12.7): kept in one write with its reservation, read
/// again after a relaunch, and gone with its row, whose upload is noted to be ended.
@Suite(.serialized) struct KeptUploadTests {
    private let media = MediaTests()

    /// Ana's file that did not go up: its row waits, and nothing runs.
    private struct Waiting {
        let pair: Pair
        let id: String
        let row: Int64
        let fileName: String
        let plain: Data
        var engine: MessagesEngine { pair.ana.engine }

        func write(_ sql: String, _ arguments: StatementArguments = []) async throws {
            let store = try #require(await engine.store)
            try await store.write { db in try db.execute(sql: sql, arguments: arguments) }
        }

        func names(_ sql: String) async throws -> [String] {
            let store = try #require(await engine.store)
            return try await store.read { db in try String.fetchAll(db, sql: sql) }
        }

        func ended() async throws -> [String] { try await names("SELECT server_id FROM upload_end ORDER BY server_id") }

        func folder() async throws -> URL { try #require(await engine.attachmentsFolder()).appending(path: "Sending") }

        func files() async throws -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: try await folder().path)) ?? []).sorted()
        }

        /// The row's file, sealed in the staging folder.
        func seal() async throws -> (file: URL, object: SealedObject, key: Data) {
            let key = Crypto.random32(), sealed = try AttachmentCipher.seal(plain, key: key)
            let file = try await engine.stagedForTest(sealed)
            return (file, SealedObject(row: row, serverID: ID16.random().uuidString, size: sealed.count, sha256: Crypto.sha256(sealed)), key)
        }

        /// Sealed and kept.
        func keep() async throws -> (file: URL, object: SealedObject, key: Data) {
            let sealed = try await seal()
            let file = try #require(try await engine.keepSealed(sealed.file, as: sealed.object, key: sealed.key, of: fileName, ends: .max))
            return (file, sealed.object, sealed.key)
        }
    }

    private func waiting() async throws -> Waiting {
        let pair = try await Pair.make()
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        await pair.server.refuse("POST /v1/attachments", times: 100, status: 400, code: "refused")
        let id = await media.send([OutgoingAttachment(kind: .file, file: picks.file("a.bin", bytes: 200_000), name: "a.bin")], from: pair.ana, in: pair.conversation)
        try await eventually("it waits for Retry") { await media.item(id, on: pair.ana, in: pair.conversation)?.delivery == .failed }
        let store = try #require(await pair.ana.engine.store)
        let found = try await store.read { db in
            try Row.fetchOne(db, sql: "SELECT id, file_name FROM attachment WHERE direction = 1 AND state = 10").map { (row: $0["id"] as Int64, name: $0["file_name"] as String) }
        }
        let item = try #require(found), folder = try #require(await pair.ana.engine.attachmentsFolder())
        return Waiting(pair: pair, id: id, row: item.row, fileName: item.name, plain: try Data(contentsOf: folder.appending(path: item.name)))
    }

    @Test func theSealedFileIsKeptWithItsRow() async throws {
        let w = try await waiting()
        let sealed = try await w.seal()
        let file = try #require(try await w.engine.keepSealed(sealed.file, as: sealed.object, key: sealed.key, of: w.fileName, ends: .max))
        #expect(!FileManager.default.fileExists(atPath: sealed.file.path))
        #expect(try await w.files() == ["\(w.row)-\(sealed.object.serverID)"])
        #expect(getxattr(try await w.folder().path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0)
        // What the row says is enough to find and open it after a relaunch.
        await w.engine.forgetCheckedSendingForTest()
        let store = try #require(await w.engine.store)
        let stored = try await store.read { db in
            try Row.fetchOne(db, sql: "SELECT server_id, key, sha256, byte_size, state FROM attachment WHERE id = ?", arguments: [w.row]).map {
                (id: $0["server_id"] as String, key: $0["key"] as Data, hash: $0["sha256"] as Data, bytes: $0["byte_size"] as Int64, state: $0["state"] as Int64)
            }
        }
        let row = try #require(stored)
        #expect(row.state == 10 && row.bytes == Int64(w.plain.count))
        let object = SealedObject(
            row: w.row, serverID: row.id, size: AttachmentCipher.sealedLength(plaintextLength: Int(row.bytes)), sha256: try #require(Bytes32(row.hash))
        )
        #expect(try await w.engine.keptSealed(object) == file)
        #expect(try AttachmentCipher.open(Data(contentsOf: file), key: row.key, expectedSize: object.size, expectedSHA256: object.sha256) == w.plain)
        await w.pair.stop()
    }

    /// A write that failed leaves the sealed file to be kept again: its key is not used a second time.
    @Test func aFailedWriteLeavesTheSealedFile() async throws {
        let w = try await waiting()
        let sealed = try await w.seal()
        try await w.pair.ana.failWrites(.update, on: "attachment")
        await #expect(throws: (any Error).self) { try await w.engine.keepSealed(sealed.file, as: sealed.object, key: sealed.key, of: w.fileName, ends: .max) }
        #expect(MediaPreparer.size(of: sealed.file) == sealed.object.size)
        #expect(try await w.names("SELECT server_id FROM attachment WHERE server_id IS NOT NULL AND direction = 1").isEmpty)
        try await w.pair.ana.healWrites(.update, on: "attachment")
        let file = try #require(try await w.engine.keepSealed(sealed.file, as: sealed.object, key: sealed.key, of: w.fileName, ends: .max))
        #expect(try AttachmentCipher.open(Data(contentsOf: file), key: sealed.key, expectedSize: sealed.object.size, expectedSHA256: sealed.object.sha256) == w.plain)
        await w.pair.stop()
    }

    @Test(arguments: ["missing", "cut", "damaged"]) func aFileThatIsNotTheObjectIsNotUsed(how: String) async throws {
        let w = try await waiting()
        let kept = try await w.keep()
        switch how {
        case "missing": try FileManager.default.removeItem(at: kept.file)
        case "cut": try Data(contentsOf: kept.file).dropLast().write(to: kept.file)
        default:
            var bytes = try Data(contentsOf: kept.file)
            bytes[bytes.count / 2] ^= 1
            try bytes.write(to: kept.file)
            await w.engine.forgetCheckedSendingForTest()
        }
        #expect(try await w.engine.keptSealed(kept.object) == nil)
        await w.pair.stop()
    }

    /// The reservation was answered after the delete, or the row has another file now.
    @Test(arguments: ["deleted", "another file"]) func nothingIsKeptForARowThatIsGone(how: String) async throws {
        let w = try await waiting()
        let sealed = try await w.seal()
        if how == "deleted" {
            await w.engine.deleteLocally(messageID: w.id, conversationID: w.pair.conversation)
        } else {
            try await w.write("UPDATE attachment SET file_name = 'Outgoing/other' WHERE id = ?", [w.row])
        }
        await #expect(throws: UnwantedObject.self) { try await w.engine.keepSealed(sealed.file, as: sealed.object, key: sealed.key, of: w.fileName, ends: .max) }
        #expect(try await w.files().isEmpty)
        await w.pair.stop()
    }

    /// Where the folder can't be marked, the object goes up whole.
    @Test func nothingIsKeptInsideTheBackup() async throws {
        let w = try await waiting()
        let sealed = try await w.seal()
        await w.engine.setIncomingIsBackedUpForTest(true)
        #expect(try await w.engine.keepSealed(sealed.file, as: sealed.object, key: sealed.key, of: w.fileName, ends: .max) == nil)
        #expect(MediaPreparer.size(of: sealed.file) == sealed.object.size)
        #expect(try await w.files().isEmpty)
        await w.pair.stop()
    }

    @Test(arguments: ["finalized", "replaced", "deleted"]) func theSweepKeepsOnlyWhatStillGoesUp(end: String) async throws {
        let w = try await waiting()
        let kept = try await w.keep(), folder = try await w.folder(), id = kept.object.serverID
        let incoming = try #require(await w.engine.incomingFolder())
        for name in ["\(w.row)-\(ID16.random().uuidString)", "\(w.row + 1000)-\(id)", "left"] { try Data(count: 10).write(to: folder.appending(path: name)) }
        await w.engine.sweepIncoming()
        #expect(try await w.files().count == 4, "the sweep of what comes down leaves what goes up")
        let coming = incoming.appending(path: "left")
        try Data(count: 10).write(to: coming)
        await w.engine.sweepSending()
        #expect(try await w.files() == ["\(w.row)-\(id)"])
        #expect(FileManager.default.fileExists(atPath: coming.path))
        await w.engine.sweepAttachmentFiles()
        #expect(try await w.files() == ["\(w.row)-\(id)"])
        switch end {
        case "finalized": try await w.write("UPDATE attachment SET state = 12 WHERE id = ?", [w.row])
        case "replaced": try await w.write("UPDATE attachment SET server_id = NULL WHERE id = ?", [w.row])
        default: await w.engine.deleteLocally(messageID: w.id, conversationID: w.pair.conversation)
        }
        await w.engine.sweepAttachmentFiles()
        #expect(try await w.files().isEmpty)
        await w.pair.stop()
    }

    /// The upload of a row that went, or that another took the place of, is noted in the same write.
    @Test(arguments: [10, 11]) func anOpenUploadThatEndsIsNoted(state: Int) async throws {
        let w = try await waiting()
        // A note goes once the server heard of it, which any look at the transfers may ask.
        await w.pair.server.hold("DELETE /v1/attachments/")
        let first = try await w.keep().object.serverID
        try await w.write("UPDATE attachment SET state = ? WHERE id = ?", [state, w.row])
        #expect(try await w.ended().isEmpty)
        let second = try await w.keep().object.serverID
        #expect(try await w.ended() == [first])
        try await w.write("UPDATE attachment SET server_id = NULL WHERE id = ?", [w.row])
        #expect(try await w.ended() == [first, second].sorted())
        let third = try await w.keep().object.serverID
        // The row goes through its message.
        try await w.write("DELETE FROM message WHERE id = (SELECT message_id FROM attachment WHERE id = ?)", [w.row])
        #expect(try await w.ended() == [first, second, third].sorted())
        await w.pair.stop()
    }

    @Test func aFinishedOrReceivedObjectIsNotNoted() async throws {
        let w = try await waiting()
        let id = try await w.keep().object.serverID
        // Finalized under its own id, then sent, then deleted.
        try await w.write("UPDATE attachment SET state = 12, server_id = ? WHERE id = ?", [id, w.row])
        try await w.write("UPDATE attachment SET state = 2 WHERE id = ?", [w.row])
        try await w.write("DELETE FROM attachment WHERE id = ?", [w.row])
        try await w.write("INSERT INTO attachment (server_id, kind, direction, byte_size, state, updated_at) VALUES ('theirs', 4, 0, 1, 0, 0)")
        try await w.write("DELETE FROM attachment WHERE server_id = 'theirs'")
        #expect(try await w.ended().isEmpty)
        await w.pair.stop()
    }

    @Test func aDeleteInTheAppEndsTheUploadAndTakesTheFile() async throws {
        let w = try await waiting()
        let id = try await w.keep().object.serverID
        await w.engine.deleteLocally(messageID: w.id, conversationID: w.pair.conversation)
        try await eventually("the server heard of it") { await w.pair.server.exact("DELETE /v1/attachments/\(id)") == 1 }
        try await eventually("nothing is left to tell") { (try? await w.ended())?.isEmpty == true }
        try await eventually("the file is gone") { (try? await w.files())?.isEmpty == true }
        await w.pair.stop()
    }

    /// The rows of a store from before are open uploads without a reservation.
    @Test func anOlderStoreTakesTheNewColumns() throws {
        let db = try InMemoryDatabase(label: "Plain.Messages") { db in try db.execute(sql: "PRAGMA foreign_keys = ON") }
        try MessagesStore.migrator.migrate(db, upTo: "m29.queue-count")
        try db.bootstrapWrite { db in
            try db.execute(sql: "INSERT INTO attachment (kind, direction, byte_size, state, file_name, updated_at) VALUES (0, 1, 7, 11, 'Outgoing/a', 0)")
        }
        try MessagesStore.migrator.migrate(db)
        let row = try db.bootstrapRead { db in
            try Row.fetchOne(db, sql: "SELECT whole_cut, replaced, byte_size, state FROM attachment").map { [$0["whole_cut"], $0["replaced"], $0["byte_size"], $0["state"]] as [Int64] }
        }
        #expect(row == [0, 0, 7, 11])
    }
}

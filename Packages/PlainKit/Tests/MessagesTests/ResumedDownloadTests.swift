import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// A download that was cut asks only for the rest, and nothing of it is opened before the whole
/// object has its size and hash.
@Suite(.serialized) struct ResumedDownloadTests {
    private let media = MediaTests()
    private let size = 100_000

    private struct Sent {
        let pair: Pair
        let id: String
        let object: ID16
        let sealed: Int
        let folder: URL
        let picks: MediaTests.Picks
    }

    /// Ben has the message with Ana's file, and nothing of the file.
    private func sendFile(folder: URL? = nil) async throws -> Sent {
        let pair = try await Pair.make(folder: folder)
        let picks = MediaTests.Picks()
        try await media.introduce(pair)
        let id = await media.send(
            [OutgoingAttachment(kind: .file, file: picks.file("a.bin", bytes: size), name: "a.bin")], from: pair.ana, in: pair.conversation
        )
        try await eventually("Ben has the message") { MediaTests.file(await media.item(id, on: pair.ben, in: pair.conversation)) != nil }
        let object = try #require(await pair.server.attachments.keys.first)
        let folder = try #require(await pair.ben.engine.incomingFolder())
        return Sent(pair: pair, id: id, object: object, sealed: AttachmentCipher.sealedLength(plaintextLength: size), folder: folder, picks: picks)
    }

    private func load(_ sent: Sent) async {
        await sent.pair.ben.engine.loadAttachment(messageID: sent.id, index: 0, conversationID: sent.pair.conversation)
    }

    private func state(_ sent: Sent) async -> MessageAttachment? {
        MediaTests.file(await media.item(sent.id, on: sent.pair.ben, in: sent.pair.conversation))
    }

    private func parts(_ sent: Sent) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: sent.folder.path)) ?? []
    }

    private func arrives(_ sent: Sent) async throws {
        try await eventually("the file is here") { await state(sent)?.state == .ready }
        let file = try #require(await state(sent)?.file)
        #expect(try Data(contentsOf: file) == Data(contentsOf: sent.picks.folder.appending(path: "a.bin")))
        try await eventually("nothing is left of the download") { parts(sent).isEmpty }
    }

    /// More cuts than the ladder has steps: each brought bytes, so it goes on.
    @Test func everyCutKeepsWhatCame() async throws {
        let sent = try await sendFile()
        let step = 10_000, cuts = FixedChoices.messagesTransferRetries.count + 3
        await sent.pair.server.cutDownloads(after: Array(repeating: step, count: cuts))
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == [""] + (1...cuts).map { "bytes=\($0 * step)-" })
        #expect(await sent.pair.server.bytesServed == sent.sealed)
        #expect(await sent.pair.server.count("GET /v1/attachments/") == 1, "one address serves all of it")
        await sent.pair.stop()
    }

    /// One that brings nothing still ends, and a tap goes on from what is here.
    @Test func withoutBytesTheLadderEnds() async throws {
        let sent = try await sendFile()
        let steps = FixedChoices.messagesTransferRetries.count
        await sent.pair.server.cutDownloads(after: [10_000] + Array(repeating: 0, count: steps))
        await load(sent)
        try await eventually("it waits for a tap") {
            let store = await sent.pair.ben.engine.store
            let waits = try? await store?.read { db in try db.int("SELECT count(*) FROM attachment WHERE kind = 4 AND state = 0 AND auto = 0 AND next_attempt_at = 0") }
            return await sent.pair.server.ranges.count == steps + 1 && waits == 1
        }
        #expect(parts(sent).count == 1)
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges.last == "bytes=10000-")
        await sent.pair.stop()
    }

    private func waitsForATap(_ sent: Sent) async throws {
        try await eventually("it waits for a tap") {
            let store = await sent.pair.ben.engine.store
            return (try? await store?.read { db in
                try db.int("SELECT count(*) FROM attachment WHERE kind = 4 AND state = 0 AND auto = 0 AND next_attempt_at = 0")
            }) == 1
        }
    }

    /// 8 KB and 4 KB in turn are 4 KB more every second time, and never further than 8.
    @Test func aServerThatIgnoresRangesRunsOutOfTries() async throws {
        let sent = try await sendFile()
        await sent.pair.server.ignoreRanges(true)
        await sent.pair.server.cutDownloads(after: (0..<40).map { $0.isMultiple(of: 2) ? 8192 : 4096 })
        await load(sent)
        try await waitsForATap(sent)
        #expect(await sent.pair.server.ranges.count == FixedChoices.messagesTransferRetries.count + 1)
        await sent.pair.stop()
    }

    /// Many tries that bring nothing leave no file.
    @Test func noEmptyFileStays() async throws {
        let sent = try await sendFile()
        await sent.pair.server.cutDownloads(after: Array(repeating: 0, count: 40))
        await load(sent)
        try await waitsForATap(sent)
        #expect(await sent.pair.server.ranges.count == FixedChoices.messagesTransferRetries.count + 1)
        #expect(parts(sent).isEmpty)
        await sent.pair.stop()
    }

    /// A server may send less than the rest, again and again, and less than a step: none is a failure.
    @Test(arguments: [30_000, 512]) func shortPartsGoOn(of most: Int) async throws {
        let sent = try await sendFile()
        let first = sent.sealed - most * 3 + 100
        await sent.pair.server.sendParts(of: most)
        await sent.pair.server.cutDownloads(after: [first])
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == [""] + (0..<3).map { "bytes=\(first + most * $0)-" })
        #expect(sent.pair.sleeps.all.filter { $0 == FixedChoices.messagesTransferRetries[1] }.isEmpty)
        await sent.pair.stop()
    }

    /// Ten small parts are more than the ladder has steps.
    @Test func manySmallPartsAreNotTries() async throws {
        let sent = try await sendFile()
        await sent.pair.server.sendParts(of: 512)
        await sent.pair.server.cutDownloads(after: [sent.sealed - 512 * 10])
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges.count == 11)
        await sent.pair.stop()
    }

    /// Its part went for the bounds: it starts from zero, and each step counts again.
    @Test func afterItsPartWentTheLadderCountsAgain() async throws {
        let sent = try await sendFile()
        let engine = sent.pair.ben.engine, row = try await self.row(sent), steps = FixedChoices.messagesTransferRetries.count
        await sent.pair.server.cutDownloads(after: [60_000] + Array(repeating: 0, count: steps))
        await load(sent)
        try await waitsForATap(sent)
        let part = try #require(parts(sent).first)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: sent.folder.appending(path: part).path)
        try await crowd(sent.folder, of: engine, rows: row + 1 ... row + Int64(FixedChoices.messagesIncomingMaxFiles))
        await engine.sweepIncoming()
        #expect(!parts(sent).contains(part))
        // More cuts than steps, and none as far as it once was.
        await sent.pair.server.cutDownloads(after: Array(repeating: 5000, count: steps + 3))
        await load(sent)
        try await eventually("the file is here") { await state(sent)?.state == .ready }
        await sent.pair.stop()
    }

    /// Its row could not be read: no request, and what is here stays.
    @Test func aFailedLookAtTheRowIsAPassingFailure() async throws {
        let sent = try await sendFile()
        await sent.pair.server.cutDownloads(after: [10_000] + Array(repeating: 0, count: FixedChoices.messagesTransferRetries.count))
        await load(sent)
        try await waitsForATap(sent)
        let asked = await sent.pair.server.ranges.count
        await sent.pair.ben.engine.setIncomingRowFailsForTest(true)
        await load(sent)
        try await waitsForATap(sent)
        #expect(await sent.pair.server.ranges.count == asked)
        #expect(parts(sent).count == 1)
        await sent.pair.ben.engine.setIncomingRowFailsForTest(false)
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges.last == "bytes=10000-")
        await sent.pair.stop()
    }

    /// Between the fetch and the opening the file is the oldest of too many, and a week old.
    @Test func aSweepLeavesAFileThatIsAboutToBeOpened() async throws {
        let sent = try await sendFile()
        let engine = sent.pair.ben.engine, row = try await self.row(sent), folder = sent.folder
        let own = folder.appending(path: "\(row)-\(sent.object.uuidString)"), swept = Mutex(false)
        await engine.setIncomingBeforeOpenForTest {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -FixedChoices.messagesIncomingKeep - 60)], ofItemAtPath: own.path)
            try? await crowd(folder, of: engine, rows: row + 1 ... row + Int64(FixedChoices.messagesIncomingMaxFiles))
            await engine.sweepIncoming()
            swept.withLock { $0 = FileManager.default.fileExists(atPath: own.path) }
            await engine.setIncomingBeforeOpenForTest(nil)
        }
        await load(sent)
        try await eventually("the file is here") { await state(sent)?.state == .ready }
        #expect(swept.withLock { $0 })
        #expect(await sent.pair.server.ranges == [""])
        await sent.pair.stop()
    }

    /// A week old, but its rest is being asked for.
    @Test func ageLeavesARunningDownload() async throws {
        let sent = try await sendFile()
        try await holdAPart(sent)
        let part = try #require(parts(sent).first)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -FixedChoices.messagesIncomingKeep - 60)], ofItemAtPath: sent.folder.appending(path: part).path
        )
        await sent.pair.ben.engine.sweepIncoming()
        #expect(parts(sent) == [part])
        await sent.pair.server.release("GET /bucket/")
        try await arrives(sent)
        await sent.pair.stop()
    }

    /// A load that was stopped leaves its part, within the bounds.
    @Test func aStoppedLoadKeepsTheBounds() async throws {
        let sent = try await sendFile()
        try await holdAPart(sent)
        let engine = sent.pair.ben.engine, row = try await self.row(sent), most = FixedChoices.messagesIncomingMaxFiles
        try await crowd(sent.folder, of: engine, rows: row + 1 ... row + Int64(most))
        #expect(parts(sent).count == most + 1)
        await engine.stopTransfers()
        await sent.pair.server.release("GET /bucket/")
        try await eventually("one went") { parts(sent).count == most }
        await sent.pair.stop()
    }

    /// One that can't be removed still counts, so the next one goes in its place.
    @Test func aFileThatStaysCounts() async throws {
        let sent = try await sendFile()
        let engine = sent.pair.ben.engine, row = try await self.row(sent), most = FixedChoices.messagesIncomingMaxFiles
        try await crowd(sent.folder, of: engine, rows: row + 1 ... row + Int64(most) + 1)
        let stays = sent.folder.appending(path: "\(row + 1)-object-\(row + 1)")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: stays.path)
        await engine.sweepIncoming()
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stays.path)
        #expect(parts(sent).count == most)
        #expect(parts(sent).contains(stays.lastPathComponent) && !parts(sent).contains("\(row + 2)-object-\(row + 2)"))
        await sent.pair.stop()
    }

    /// What is kept in memory for an object goes with its row, also when no file of it is here.
    @Test func nothingIsKeptOfAnObjectWhoseRowIsGone() async throws {
        let sent = try await sendFile()
        await sent.pair.server.cutDownloads(after: Array(repeating: 0, count: FixedChoices.messagesTransferRetries.count + 1))
        await load(sent)
        try await waitsForATap(sent)
        #expect(await sent.pair.ben.engine.objectsRemembered == 1)
        let row = try await self.row(sent)
        try await sent.pair.ben.engine.store?.write { db in try db.execute(sql: "DELETE FROM attachment WHERE id = ?", arguments: [row]) }
        await sent.pair.ben.engine.sweepIncoming()
        #expect(await sent.pair.ben.engine.objectsRemembered == 0)
        await sent.pair.stop()
    }

    @Test func aWholeAnswerStartsFromZero() async throws {
        let sent = try await sendFile()
        await sent.pair.server.ignoreRanges(true)
        await sent.pair.server.cutDownloads(after: [10_000])
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == ["", "bytes=10000-"])
        await sent.pair.stop()
    }

    /// The file fills between the look at its size and the request: a 416, though nothing is gone.
    @Test(arguments: [true, false]) func aFileThatFilledMeanwhileIsNotARefusal(isTheObject: Bool) async throws {
        let sent = try await sendFile()
        let object = try #require(await sent.pair.server.attachments[sent.object]?.bytes)
        let bytes = isTheObject ? object : object + Data([0])
        await sent.pair.server.beforeNextDownload { try bytes.write(to: $0) }
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == ["bytes=\(bytes.count)-"] + (isTheObject ? [] : [""]))
        await sent.pair.stop()
    }

    /// The rest of an object of another size is not joined to the part.
    @Test func theRestOfAnotherSizeStartsFromZero() async throws {
        let sent = try await sendFile()
        await sent.pair.server.claimTotal(sent.sealed + 1)
        await sent.pair.server.cutDownloads(after: [10_000])
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == ["", "bytes=10000-", ""])
        await sent.pair.stop()
    }

    /// One byte short asks for one; cut after the last byte asks for nothing.
    @Test(arguments: [1, 0]) func aCutAtTheLastByte(missing: Int) async throws {
        let sent = try await sendFile()
        await sent.pair.server.cutDownloads(after: [sent.sealed - missing])
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == [""] + (missing == 0 ? [] : ["bytes=\(sent.sealed - 1)-"]))
        #expect(await sent.pair.server.bytesServed == sent.sealed)
        await sent.pair.stop()
    }

    /// Parts that do not make the object: once more from zero, then as any other wrong object.
    @Test(arguments: [true, false]) func partsOfAnotherObjectAreNotOpened(isRightAgain: Bool) async throws {
        let sent = try await sendFile()
        let right = try #require(await sent.pair.server.attachments[sent.object]?.bytes)
        // A run that ends between the two steps leaves this: never the wrong bytes as the new file.
        let between = Mutex<[String: Int]>([:])
        await sent.pair.ben.engine.setIncomingStartsOverForTest { folder in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            between.withLock { $0 = Dictionary(uniqueKeysWithValues: names.map { ($0, MediaPreparer.size(of: folder.appending(path: $0))) }) }
        }
        await sent.pair.server.cutDownloads(after: [10_000])
        await sent.pair.server.hold("GET /bucket/")
        await load(sent)
        try await eventually("asked") { await sent.pair.server.waitingCount("GET /bucket/") == 1 }
        await sent.pair.server.tamper(sent.object, with: Data(repeating: 1, count: right.count))
        await sent.pair.server.releaseOne("GET /bucket/")
        try await eventually("asked for the rest") { await sent.pair.server.waitingCount("GET /bucket/") == 1 }
        await sent.pair.server.tamper(sent.object, with: right)
        await sent.pair.server.releaseOne("GET /bucket/")
        try await eventually("asked once more") { await sent.pair.server.waitingCount("GET /bucket/") == 1 }
        if !isRightAgain { await sent.pair.server.tamper(sent.object, with: Data(repeating: 1, count: right.count)) }
        await sent.pair.server.release("GET /bucket/")
        if isRightAgain {
            try await arrives(sent)
        } else {
            try await eventually("unavailable") { await state(sent)?.state == .unavailable }
            try await eventually("nothing is left of the download") { parts(sent).isEmpty }
        }
        #expect(await sent.pair.server.ranges == ["", "bytes=10000-", ""])
        let left = between.withLock { $0 }
        #expect(left.count == 2 && left.first { $0.key.hasSuffix("-again") }?.value == 0)
        await sent.pair.stop()
    }

    /// The next run finds what such an end left.
    @Test func aRunThatEndedWhileItStartedOverGoesOn() async throws {
        let sent = try await sendFile()
        let row = try await self.row(sent), name = "\(row)-\(sent.object.uuidString)"
        try Data(repeating: 1, count: sent.sealed).write(to: sent.folder.appending(path: name))
        try Data().write(to: sent.folder.appending(path: name + "-again"))
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == [""])
        await sent.pair.stop()
    }

    private func row(_ sent: Sent) async throws -> Int64 {
        try #require(try await sent.pair.ben.engine.store?.read { db in try db.int("SELECT id FROM attachment WHERE kind = 4") })
    }

    /// The first try is cut and the next is held, so a part is there.
    private func holdAPart(_ sent: Sent) async throws {
        await sent.pair.server.cutDownloads(after: [10_000])
        await sent.pair.server.hold("GET /bucket/")
        await load(sent)
        try await eventually("asked") { await sent.pair.server.waitingCount("GET /bucket/") == 1 }
        await sent.pair.server.releaseOne("GET /bucket/")
        try await eventually("asked for the rest") { await sent.pair.server.waitingCount("GET /bucket/") == 1 }
        #expect(parts(sent).count == 1)
    }

    @Test func anUnsentFileTakesItsPartWithIt() async throws {
        let sent = try await sendFile()
        try await holdAPart(sent)
        try await sent.pair.ana.engine.unsend(messageID: sent.id, conversationID: sent.pair.conversation)
        try await eventually("its part is gone") { parts(sent).isEmpty }
        await sent.pair.server.release("GET /bucket/")
        await sent.pair.stop()
        #expect(parts(sent).isEmpty)
    }

    @Test func signingOutTakesThePartWithIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "plain-part-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sent = try await sendFile(folder: root)
        try await holdAPart(sent)
        try await sent.pair.ben.engine.signOut()
        #expect(!FileManager.default.fileExists(atPath: sent.folder.path))
        await sent.pair.server.release("GET /bucket/")
        await sent.pair.stop()
        #expect(!FileManager.default.fileExists(atPath: sent.folder.path))
    }

    /// What a row still wants stays; a file of no row, or one nobody went on with for long, goes.
    @Test func theSweepKeepsOnlyWhatARowWants() async throws {
        let sent = try await sendFile()
        let engine = sent.pair.ben.engine
        let row = try #require(try await engine.store?.read { db in try db.int("SELECT id FROM attachment WHERE kind = 4") })
        let wanted = sent.folder.appending(path: "\(row)-\(sent.object.uuidString)")
        for name in [wanted.lastPathComponent, "\(row)-\(UUID().uuidString)", "\(row + 1000)-\(sent.object.uuidString)", "\(row + 1000)-\(sent.object.uuidString)-again"] {
            try Data(count: 10).write(to: sent.folder.appending(path: name))
        }
        await engine.sweepIncoming()
        #expect(parts(sent) == [wanted.lastPathComponent])
        let old = Date(timeIntervalSinceNow: -FixedChoices.messagesIncomingKeep - 60)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: wanted.path)
        await engine.sweepIncoming()
        #expect(parts(sent).isEmpty)
        await sent.pair.stop()
    }

    /// Rows are read in batches, and of the files they want the newest stay.
    @Test func onlySoManyFilesStay() async throws {
        let sent = try await sendFile()
        let engine = sent.pair.ben.engine, row = try await self.row(sent), most = FixedChoices.messagesIncomingMaxFiles
        let first = row + 1, last = row + Int64(most) + 20
        try await crowd(sent.folder, of: engine, rows: first ... last)
        for id in last + 1 ... last + 600 { try Data(count: 10).write(to: sent.folder.appending(path: "\(id)-object-\(id)")) }
        await engine.sweepIncoming()
        #expect(Set(parts(sent)) == Set((last - Int64(most) + 1 ... last).map { "\($0)-object-\($0)" }))
        await sent.pair.stop()
    }

    /// One that is being fetched counts, and stays although it is the older.
    @Test func aRunningDownloadCountsInTheTotal() async throws {
        let sent = try await sendFile()
        try await holdAPart(sent)
        let engine = sent.pair.ben.engine, row = try await self.row(sent), running = try #require(parts(sent).first)
        try await engine.store?.write { db in
            try db.execute(
                sql: """
                    INSERT INTO attachment (id, message_id, server_id, position, kind, direction, byte_size, sha256, key, mime, state, updated_at)
                    SELECT ?, message_id, 'other', 1, kind, direction, byte_size, sha256, key, mime, 0, updated_at FROM attachment WHERE id = ?
                    """,
                arguments: [row + 1, row]
            )
        }
        let other = sent.folder.appending(path: "\(row + 1)-other")
        try Data().write(to: other)
        // Sparse: they take no room on the disk.
        for file in [sent.folder.appending(path: running), other] {
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: UInt64(FixedChoices.messagesIncomingMaxBytes / 2 + 1))
            try handle.close()
        }
        await engine.sweepIncoming()
        #expect(parts(sent) == [running])
        await sent.pair.server.release("GET /bucket/")
        await sent.pair.stop()
    }

    /// A run can end between making the folder and marking it.
    @Test func theFolderIsKeptOutOfTheBackupAlsoWhenItIsThere() async throws {
        let sent = try await sendFile()
        // The mark itself: the resource value is also true below another folder that has it.
        let mark = "com.apple.metadata:com_apple_backup_excludeItem"
        #expect(removexattr(sent.folder.path, mark, 0) == 0)
        _ = await sent.pair.ben.engine.incomingFolder()
        #expect(getxattr(sent.folder.path, mark, nil, 0, 0, 0) > 0)
        await sent.pair.stop()
    }

    /// Where the folder can't be marked, a download is whole or nothing.
    @Test func withoutThatMarkNoPartIsKept() async throws {
        let sent = try await sendFile()
        await sent.pair.ben.engine.setIncomingIsBackedUpForTest(true)
        await sent.pair.server.cutDownloads(after: [10_000])
        await load(sent)
        try await arrives(sent)
        #expect(await sent.pair.server.ranges == ["", ""])
        await sent.pair.stop()
    }
}

/// Rows and files of other downloads: the first row's is the oldest, and all are older than a new one.
func crowd(_ folder: URL, of engine: MessagesEngine, rows: ClosedRange<Int64>) async throws {
    try await engine.store?.write { db in
        for id in rows {
            try db.execute(
                sql: """
                    INSERT INTO attachment (id, server_id, kind, direction, byte_size, key, state, updated_at) VALUES (?, 'object-' || ?, 4, 0, 10, x'00', 0, 0)
                    """,
                arguments: [id, id]
            )
        }
    }
    for id in rows {
        let file = folder.appending(path: "\(id)-object-\(id)")
        try Data(count: 10).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(id - rows.upperBound) - 10)], ofItemAtPath: file.path)
    }
}

private extension MessagesEngine {
    var objectsRemembered: Int { scope?.downloadReach.count ?? 0 }
}

/// The real transport against an answer scripted by its request.
@Suite(.serialized) struct RestOfObjectTests {
    private let object = Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    private let file = FileManager.default.temporaryDirectory.appending(path: "plain-rest-\(UUID().uuidString)")
    private let shown = Shown()
    private final class Shown: Sendable { let values = Mutex<[Double]>([]) }

    private func download(having: Int?, resuming: Bool = true, _ script: ScriptedObject.Script) async throws -> (status: Int, ranges: [String?]) {
        if let having { try object.prefix(having).write(to: file) }
        ScriptedObject.script.withLock { $0 = script }
        ScriptedObject.ranges.withLock { $0 = [] }
        let request = URLRequest(url: try #require(URL(string: "https://fake.invalid/object")))
        let answer = try await URLSessionTransport(protocolClasses: [ScriptedObject.self]).download(request, limit: object.count, to: file, resuming: resuming) { [shown] fraction in
            shown.values.withLock { $0.append(fraction) }
            // The first bytes are written: now the cut, which else could overtake them.
            ScriptedObject.cut.withLock { let cut = $0; $0 = nil; return cut }?()
        }
        return (answer.statusCode, ScriptedObject.ranges.withLock { $0 })
    }

    private func remove() { try? FileManager.default.removeItem(at: file) }

    @Test func onlyTheRestIsAskedFor() async throws {
        defer { remove() }
        let answer = try await download(having: 20_000, .init(status: 206, range: "bytes 20000-49999/50000", body: object.dropFirst(20_000)))
        #expect(answer.status == 206 && answer.ranges == ["bytes=20000-"])
        #expect(try Data(contentsOf: file) == object)
    }

    @Test func aFirstRequestIsAsBefore() async throws {
        defer { remove() }
        let answer = try await download(having: 0, .init(status: 200, body: object))
        #expect(answer.ranges == [nil])
        #expect(try Data(contentsOf: file) == object)
    }

    @Test func aWholeAnswerReplacesThePart() async throws {
        defer { remove() }
        _ = try await download(having: 20_000, .init(status: 200, body: object))
        #expect(try Data(contentsOf: file) == object)
    }

    @Test(arguments: [nil, "bytes 0-29999/50000", "bytes 20000-49999/60000", "bytes 20000-49999/*", "bytes 20000-50000/50000", "bytes 20000-", "20000-49999/50000"])
    func anotherPartIsRefused(range: String?) async throws {
        defer { remove() }
        await #expect(throws: UnfitRange.self) {
            _ = try await download(having: 20_000, .init(status: 206, range: range, body: object.dropFirst(20_000)))
        }
        #expect(try Data(contentsOf: file) == object.prefix(20_000))
    }

    /// A part that ends before the object does is one, as long as it says.
    @Test func aShortPartIsTaken() async throws {
        defer { remove() }
        let answer = try await download(having: 20_000, .init(status: 206, range: "bytes 20000-29999/50000", body: object[20_000..<30_000]))
        #expect(answer.status == 206)
        #expect(try Data(contentsOf: file) == object.prefix(30_000))
        #expect(shown.values.withLock { $0 }.max() == 0.6, "the share of the object")
    }

    /// Cleanly ended before the end it named, with no length header: a cut, and what came stays.
    @Test func aPartShorterThanItSaysIsACut() async throws {
        defer { remove() }
        await #expect(throws: URLError(.networkConnectionLost)) {
            _ = try await download(having: 20_000, .init(status: 206, range: "bytes 20000-29999/50000", body: object[20_000..<25_000]))
        }
        #expect(try Data(contentsOf: file) == object.prefix(25_000))
        #expect(shown.values.withLock { $0 }.allSatisfy { $0 <= 0.5 })
    }

    /// The transport the test doubles share.
    @Test(arguments: [10_000, 5_000]) func theDefaultTransportAgrees(sent: Int) async throws {
        defer { remove() }
        try object.prefix(20_000).write(to: file)
        let answers = Answers(range: "bytes 20000-29999/50000", body: Data(object[20_000..<20_000 + sent]))
        let request = URLRequest(url: try #require(URL(string: "https://fake.invalid/object")))
        let load = { [shown] in
            _ = try await answers.download(request, limit: 50_000, to: file, resuming: true) { fraction in shown.values.withLock { $0.append(fraction) } }
        }
        if sent == 10_000 { try await load() } else { await #expect(throws: URLError(.networkConnectionLost)) { try await load() } }
        #expect(try Data(contentsOf: file) == object.prefix(20_000 + sent))
        #expect(shown.values.withLock { $0 } == (sent == 10_000 ? [0.6] : []))
    }

    private struct Answers: MessagesTransport {
        let range: String, body: Data
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            (body, HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: ["Content-Range": range])!)
        }
        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) { throw URLError(.unsupportedURL) }
    }

    @Test func aPartLongerThanItSaysIsRefused() async throws {
        defer { remove() }
        await #expect(throws: UnfitRange.self) {
            _ = try await download(having: 20_000, .init(status: 206, range: "bytes 20000-29999/50000", body: object[20_000..<40_000]))
        }
        #expect(try Data(contentsOf: file) == object.prefix(20_000))
    }

    /// A refusal's body is no part of the object.
    @Test func aRefusalLeavesThePart() async throws {
        defer { remove() }
        let answer = try await download(having: 20_000, .init(status: 503, body: Data(count: 100)))
        #expect(answer.status == 503)
        #expect(try Data(contentsOf: file) == object.prefix(20_000))
    }

    @Test(arguments: [true, false]) func aCutKeepsWhatCameOnlyWhenResuming(resuming: Bool) async throws {
        defer { remove() }
        await #expect(throws: URLError.self) {
            _ = try await download(having: resuming ? 0 : nil, resuming: resuming, .init(status: 200, body: object.prefix(30_000), isCut: true))
        }
        #expect((try? Data(contentsOf: file)) == (resuming ? object.prefix(30_000) : nil))
    }

    /// Its owner removed it: the download was given up.
    @Test func aRemovedPartIsNotMadeAgain() async throws {
        await #expect(throws: (any Error).self) { _ = try await download(having: nil, .init(status: 200, body: object)) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}

private final class ScriptedObject: URLProtocol, @unchecked Sendable {
    struct Script: Sendable {
        var status: Int
        var range: String?
        var body: Data
        var isCut = false
    }
    static let script = Mutex(Script(status: 200, body: Data()))
    static let ranges = Mutex<[String?]>([])
    static let cut = Mutex<(@Sendable () -> Void)?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let script = Self.script.withLock { $0 }
        Self.ranges.withLock { $0.append(request.value(forHTTPHeaderField: "Range")) }
        let answer = HTTPURLResponse(url: request.url!, statusCode: script.status, httpVersion: "HTTP/1.1", headerFields: script.range.map { ["Content-Range": $0] })!
        client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
        if script.isCut {
            Self.cut.withLock { $0 = { [self] in client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) } }
        }
        client?.urlProtocol(self, didLoad: Data(script.body))
        if !script.isCut { client?.urlProtocolDidFinishLoading(self) }
    }

    override func stopLoading() {}
}

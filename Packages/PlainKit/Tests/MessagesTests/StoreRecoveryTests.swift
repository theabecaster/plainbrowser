import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Storage S11.4: a damaged `messages.sqlite` ends in a repair or in a new one, never in Messages
/// that stand still; and nothing but sure damage deletes it.
@Suite(.serialized) struct StoreRecoveryTests {
    typealias R = StoreRecovery

    // MARK: The decision

    private static let everything: [R.Evidence] = {
        var all: [R.Evidence] = []
        for marker in R.Marker.allCases {
            for look in [nil] + R.Look.allCases.map(Optional.some) {
                for stage in [nil] + R.Stage.allCases.map(Optional.some) {
                    for repair in [nil] + R.RepairResult.allCases.map(Optional.some) {
                        for wasReset in [false, true] {
                            all.append(.init(marker: marker, look: look, repair: repair, stage: stage, wasReset: wasReset))
                        }
                    }
                }
            }
        }
        return all
    }()

    @Test func onlySureDamageDeletes() {
        #expect(Self.everything.count == 3 * 5 * 4 * 4 * 2)
        for e in Self.everything {
            let sure: Bool = switch (e.marker, e.look) {
            case (.present, _): true
            case (.unreadable, _), (.absent, nil), (.absent, .failed): false
            case (.absent, .empty): !e.wasReset
            case (.absent, .damaged): !e.wasReset && (e.repair == .sound || e.repair == .faulty)
            case (.absent, .opened): !e.wasReset && e.stage == .failedAgain && e.repair == .faulty
            }
            #expect((R.step(e) == .reset) == sure, "\(e)")
        }
    }

    /// Each answer of a look or a repair leads to an end in a few steps.
    @Test func everyRoadEnds() {
        for start in Self.everything {
            for (look, repair) in R.Look.allCases.flatMap({ look in R.RepairResult.allCases.map { (look, $0) } }) {
                var e = start
                var steps = 0
                loop: while steps < 10 {
                    steps += 1
                    switch R.step(e) {
                    case .look: e.look = look
                    case .repair: (e.repair, e.look) = (repair, nil)
                    case .use, .wait, .reset: break loop
                    }
                }
                #expect(steps < 6, "\(start) \(look) \(repair)")
            }
        }
    }

    @Test func onlyTheTwoCodesAreDamage() {
        for code in Int32(1)...28 {
            #expect(R.isDamage(DatabaseError(resultCode: code)) == (code == 11 || code == 26), "\(code)")
        }
        // Of the search index: SQLITE_CORRUPT_VTAB.
        #expect(R.isDamage(DatabaseError(resultCode: 267)))
        for error in [CocoaError(.fileReadUnknown), MessagesError.server(code: "keychain"), StoreResetOwed()] as [any Error] {
            #expect(!R.isDamage(error))
        }
    }

    // MARK: A phone

    struct Phone {
        let server = FakeServer()
        let secrets = InMemorySecretStore()
        let cloud = InMemorySecretStore()
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-store-recovery-\(UUID().uuidString)")

        func launch(_ prepare: (@Sendable (MessagesEngine) async -> Void)? = nil) async -> TestDevice {
            await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, cloud: cloud, keyWait: 0.1,
                prepare: prepare
            )
        }

        func url(_ name: String) -> URL { directory.appending(path: name) }
        func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
        var store: URL { url("messages.sqlite") }
        var note: R.Note? { (try? Data(contentsOf: url("store-check"))).flatMap { try? JSONDecoder().decode(R.Note.self, from: $0) } }
        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    /// Ana's phone, closed, after a chat with Ben, who stays open.
    struct Closed {
        let phone: Phone
        let ben: TestDevice
        let chat: String
        let device: ID16
        let prekeys: Set<ID16>
    }

    static func device(_ d: TestDevice) async -> ID16? { await d.engine.session?.deviceID.flatMap(ID16.init(uuidString:)) }

    /// Everything is in `messages.sqlite` afterwards, nothing in its log.
    static func quit(_ d: TestDevice) async throws {
        try await d.engine.closeForTest()
        _ = await d.engine.store?.wipeLog()
        await d.engine.closeStore()
        await d.probe.stop()
    }

    static func chatted() async throws -> Closed {
        let phone = Phone()
        let ana = await phone.launch()
        try await ana.signUp(name: "ana", handle: "ana")
        await ana.engine.setActive(true)
        let ben = await TestDevice.make(transport: phone.server, baseURL: Pair.base, secret: "x")
        try await ben.signUp(name: "ben", handle: "ben")
        await ben.engine.setActive(true)
        let friend = try await ana.engine.lookUp(handle: "ben")
        let chat = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("from ana", in: chat)
        try await eventually("ben has it") { await ben.texts(in: chat) == ["from ana"] }
        _ = await ben.send("from ben", in: chat)
        try await eventually("ana has both") { await ana.texts(in: chat) == ["from ana", "from ben"] }
        try await eventually("the account's log has both") {
            let store = await ana.engine.store
            return (try? await store?.read { db in
                try db.int("SELECT (SELECT count(*) FROM history_out) + (SELECT count(*) FROM outbox)")
            }) == 0
        }
        let device = try #require(await device(ana))
        try await quit(ana)
        return Closed(phone: phone, ben: ben, chat: chat, device: device, prekeys: Set(try phone.secrets.prekeyIDs()))
    }

    static func ready(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("ready") { await d.probe.account.isReady }
    }

    /// A new device under the same sign-in, with what the account holds, that sends and receives.
    static func expectNew(_ d: TestDevice, after old: Closed) async throws {
        try await ready(d)
        let now = try #require(await device(d))
        #expect(now != old.device)
        #expect(await old.phone.server.devicesOf("ana") == [now], "the old device left the list")
        #expect(old.prekeys.isDisjoint(with: try old.phone.secrets.prekeyIDs()), "the old prekeys are gone")
        #expect(!old.phone.has("store-reset") && !old.phone.has("store-check"))
        #expect(await d.engine.session?.retiringDevices == nil)
        try await eventually("the history is back") { await Set(["from ana", "from ben"]).isSubset(of: d.texts(in: old.chat)) }
        _ = await d.send("again from ana", in: old.chat)
        try await eventually("it sends") { await old.ben.texts(in: old.chat).contains("again from ana") }
        _ = await old.ben.send("again from ben", in: old.chat)
        try await eventually("it receives") { await d.texts(in: old.chat).contains("again from ben") }
    }

    /// The same device with the store it had.
    static func expectSame(_ d: TestDevice, as old: Closed) async throws {
        try await ready(d)
        #expect(await device(d) == old.device)
        #expect(await d.texts(in: old.chat).starts(with: ["from ana", "from ben"]))
        #expect(!old.phone.has("store-reset"))
    }

    // MARK: Damage

    enum Damage: CaseIterable { case noise, cut, empty, missing }

    static func damage(_ url: URL, _ kind: Damage) throws {
        let bytes = try Data(contentsOf: url)
        switch kind {
        case .noise: try Data((0..<bytes.count).map { _ in UInt8.random(in: 0...255) }).write(to: url)
        case .cut: try bytes.prefix(bytes.count / 2).write(to: url)
        case .empty: try Data().write(to: url)
        case .missing: try FileManager.default.removeItem(at: url)
        }
    }

    static func raw<T: Sendable>(_ url: URL, _ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        let pool = try DatabasePool(path: url.path, label: "test") { _ in }
        defer { try? pool.close() }
        return try await pool.writeWithoutTransaction { db in
            defer { _ = try? db.checkpoint(.truncate) }
            return try body(db)
        }
    }

    static func pageSize(_ url: URL) throws -> Int {
        let header = [UInt8](try Data(contentsOf: url).prefix(18))
        let size = Int(header[16]) << 8 | Int(header[17])
        return size == 1 ? 65536 : size
    }

    /// Noise over one page, counted from 1.
    static func damage(page: Int, of url: URL) throws {
        let size = try pageSize(url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64((page - 1) * size))
        try file.write(contentsOf: Data(repeating: 0xA5, count: size))
    }

    /// The first page of the table and of each of its indexes: a query may read either alone.
    static func damage(table: String, of url: URL) async throws {
        let pages = try await raw(url) { db in
            try Int64.fetchAll(db, sql: "SELECT rootpage FROM sqlite_master WHERE tbl_name = ? AND rootpage > 0", arguments: [table])
        }
        try #require(!pages.isEmpty)
        for page in pages { try damage(page: Int(page), of: url) }
    }

    // MARK: A store that does not open

    @Test(.timeLimit(.minutes(2)), arguments: Damage.allCases)
    func aStoreThatIsDamagedOrGoneIsMadeAgain(kind: Damage) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        // An unfinished download and a file of the help chat's log.
        for name in ["Attachments/Incoming", "PlainTeam"] {
            try FileManager.default.createDirectory(at: old.phone.url(name), withIntermediateDirectories: true)
        }
        try Data([1]).write(to: old.phone.url("Attachments/Incoming/part"))
        try Data([1]).write(to: old.phone.url("PlainTeam/kept"))
        try Self.damage(old.phone.store, kind)

        let ana = await old.phone.launch()
        try await Self.expectNew(ana, after: old)
        #expect(!old.phone.has("Attachments/Incoming/part"))
        #expect(old.phone.has("PlainTeam/kept"))
        try await Self.quit(ana)
        try await Self.quit(old.ben)
    }

    enum Trouble: CaseIterable { case noAccess, openFails, markerUnreadable, keyUnreadable, otherType }

    /// Whatever else goes wrong says nothing about the file: it, the keys and the device stay.
    @Test(.timeLimit(.minutes(2)), arguments: Trouble.allCases)
    func anyOtherFailureDeletesNothing(trouble: Trouble) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        let hash = try await Self.raw(old.phone.store) { db in try Data.fetchOne(db, sql: "SELECT device_key_hash FROM account") }
        if trouble == .otherType {
            try await Self.raw(old.phone.store) { db in try db.execute(sql: "UPDATE account SET device_key_hash = 7") }
        }
        let bytes = try Data(contentsOf: old.phone.store)
        let marker = old.phone.url("store-reset")

        switch trouble {
        case .noAccess: try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: old.phone.store.path)
        case .openFails, .otherType: break
        case .markerUnreadable: FileRead.FaultSeam.fail(marker)
        case .keyUnreadable: old.phone.secrets.refusesRead = { $0 == .deviceKey }
        }
        let second = await old.phone.launch { if trouble == .openFails { await $0.setStoreOpenFailuresRemaining(100) } }
        await second.engine.setActive(true)
        #expect(await !second.probe.account.isReady)
        #expect(await second.engine.store == nil)
        try await Self.quit(second)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.phone.store.path)
        FileRead.FaultSeam.clear(marker)
        old.phone.secrets.refusesRead = nil
        #expect(try Data(contentsOf: old.phone.store) == bytes)
        #expect(Set(try old.phone.secrets.prekeyIDs()) == old.prekeys)
        #expect(await old.phone.server.devicesOf("ana") == [old.device])
        try await Self.raw(old.phone.store) { db in try db.execute(sql: "UPDATE account SET device_key_hash = ?", arguments: [hash]) }

        let third = await old.phone.launch()
        try await Self.expectSame(third, as: old)
        try await Self.quit(third)
        try await Self.quit(old.ben)
    }

    /// Damaged twice, but the disk was full for the repair between.
    @Test(.timeLimit(.minutes(2))) func aRepairThatCouldNotRunDeletesNothing() async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try Self.damage(old.phone.store, .noise)
        let damaged = try Data(contentsOf: old.phone.store)
        for _ in 0..<3 {
            let boot = await old.phone.launch { await $0.setStoreRepairAnswer(.unknown) }
            await boot.engine.setActive(true)
            #expect(await !boot.probe.account.isReady)
            try await Self.quit(boot)
            #expect(try Data(contentsOf: old.phone.store) == damaged)
            #expect(Set(try old.phone.secrets.prekeyIDs()) == old.prekeys && !old.phone.has("store-reset"))
        }
        let last = await old.phone.launch()
        try await Self.expectNew(last, after: old)
        try await Self.quit(last)
        try await Self.quit(old.ben)
    }

    // MARK: A reset that stops

    @Test(.timeLimit(.minutes(2)), arguments: 1...4, [false, true])
    func aStopAfterAnyStepIsFinished(step: Int, inTheSameLaunch: Bool) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try Self.damage(old.phone.store, .noise)

        let second = await old.phone.launch { await $0.setStoreResetStopsAfter(step) }
        await second.engine.setActive(true)
        #expect(await !second.probe.account.isReady)
        #expect(old.phone.has("store-reset"))
        #expect(await old.phone.server.devicesOf("ana") == [old.device], "nothing was sent meanwhile")
        #expect(throws: StoreResetOwed.self) { _ = try MessagesStore.open(directory: old.phone.directory) }
        if inTheSameLaunch {
            await second.engine.setActive(false)
            await second.engine.setStoreResetStopsAfter(nil)
            try await Self.expectNew(second, after: old)
            try await Self.quit(second)
        } else {
            try await Self.quit(second)
            let third = await old.phone.launch()
            try await Self.expectNew(third, after: old)
            try await Self.quit(third)
        }
        try await Self.quit(old.ben)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func aKeyThatCannotBeDeletedStopsIt(prekey: Bool) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try Self.damage(old.phone.store, .noise)
        let damaged = try Data(contentsOf: old.phone.store)

        old.phone.secrets.refusesDelete = { item in if case .prekey = item { prekey } else { !prekey && item == .deviceKey } }
        let second = await old.phone.launch()
        await second.engine.setActive(true)
        #expect(await !second.probe.account.isReady)
        #expect(try Data(contentsOf: old.phone.store) == damaged, "the file goes after the keys")
        try await Self.quit(second)
        old.phone.secrets.refusesDelete = nil

        let third = await old.phone.launch()
        try await Self.expectNew(third, after: old)
        try await Self.quit(third)
        try await Self.quit(old.ben)
    }

    /// The keys stay until the session file names the device they belonged to.
    @Test(.timeLimit(.minutes(2))) func aSessionFileThatCannotBeWrittenStopsIt() async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try Self.damage(old.phone.store, .noise)

        let second = await old.phone.launch { await $0.setSessionFileWriteFails(true) }
        await second.engine.setActive(true)
        #expect(await !second.probe.account.isReady)
        #expect(try old.phone.secrets.deviceKey() != nil)
        #expect(Set(try old.phone.secrets.prekeyIDs()) == old.prekeys)
        await second.engine.setActive(false)
        await second.engine.setSessionFileWriteFails(false)
        try await Self.expectNew(second, after: old)
        try await Self.quit(second)
        try await Self.quit(old.ben)
    }

    // MARK: Where else a damaged store is met

    /// No device key: the session enrolls again, and the store it kept is damaged. The server is not
    /// asked to take a device the store could not hold.
    @Test(.timeLimit(.minutes(2))) func anEnrollmentMeetsIt() async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try Self.damage(old.phone.store, .noise)
        try old.phone.secrets.delete(.deviceKey)

        let ana = await old.phone.launch()
        try await Self.expectNew(ana, after: old)
        #expect(await old.phone.server.exact("POST /v1/devices") == 1)
        try await Self.quit(ana)
        try await Self.quit(old.ben)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [nil, 2, 3])
    func aDamagedLedgerIsRecoveredBesideIt(stop: Int?) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try Data("[{\"account\":\"zz\"}]".utf8).write(to: old.phone.url("pending-deletes.json"))
        for _ in 1..<FixedChoices.damagedLedgerRecoveryAttempts {
            let boot = await old.phone.launch()
            await boot.engine.boot()
            try await Self.quit(boot)
        }
        try Self.damage(old.phone.store, .noise)

        let third = await old.phone.launch { await $0.setStoreResetStopsAfter(stop) }
        await third.engine.boot()
        if stop != nil {
            try await Self.quit(third)
            let fourth = await old.phone.launch()
            try await Self.expectNew(fourth, after: old)
            #expect(await !fourth.engine.pendingDeletesUnreadable)
            try await Self.quit(fourth)
        } else {
            try await Self.expectNew(third, after: old)
            #expect(await !third.engine.pendingDeletesUnreadable)
            try await Self.quit(third)
        }
        try await Self.quit(old.ben)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func signOutGoesThroughAndLeavesNoTrace(damaged: Bool) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        let note = R.Note(device: old.device.uuidString, stages: ["queue": .repaired])
        try JSONEncoder().encode(note).write(to: old.phone.url("store-check"))
        if damaged { try Self.damage(old.phone.store, .noise) }

        let ana = await old.phone.launch()
        await ana.engine.boot()
        #expect(old.phone.has("store-check") == !damaged)
        try await ana.engine.signOut()
        #expect(await ana.engine.session == nil)
        for name in ["messages.sqlite", "store-check", "store-reset", "session.json"] { #expect(!old.phone.has(name), "\(name)") }
        try await Self.quit(ana)
        try await Self.quit(old.ben)
    }

    // MARK: Damage inside a store that opens

    /// The search index is written from the messages: a message cannot be stored while it is
    /// damaged, and nothing is lost when it is made again.
    @Test(.timeLimit(.minutes(2))) func aDamagedSearchIndexIsMadeAgain() async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        // The record that lists the index's parts, in a page that is sound.
        let parts = try #require(try await Self.raw(old.phone.store) { db in
            try Data.fetchOne(db, sql: "SELECT block FROM message_search_data WHERE id = 10")
        })
        var bytes = try Data(contentsOf: old.phone.store)
        let place = try #require(bytes.range(of: parts))
        bytes.replaceSubrange(place, with: Data(repeating: 0xFF, count: parts.count))
        try bytes.write(to: old.phone.store)
        _ = await old.ben.send("while it was damaged", in: old.chat)

        let second = await old.phone.launch()
        await second.engine.setActive(true)
        try await eventually("the failure is noted") { old.phone.note?.stages == ["queue": .failed] }
        #expect(await !second.texts(in: old.chat).contains("while it was damaged"))
        try await Self.quit(second)

        let third = await old.phone.launch()
        try await Self.expectSame(third, as: old)
        try await eventually("it is there") { await third.texts(in: old.chat).contains("while it was damaged") }
        #expect(!old.phone.has("store-check"))
        try await Self.quit(third)
        try await Self.quit(old.ben)
    }

    /// An index with an entry the table does not have: `quick_check` says "ok".
    @Test func aWrongOrdinaryIndexIsMadeAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-store-repair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "messages.sqlite")
        let store = try MessagesStore.open(directory: directory)
        try await store.write { db in _ = try db.contactID(ID16.random(), nowMs: 1) }
        _ = await store.wipeLog()
        store.close()
        let page = Int(try #require(try await Self.raw(url) { db in
            try db.int("SELECT rootpage FROM sqlite_master WHERE name = 'sqlite_autoindex_contact_1'")
        }))
        let size = try Self.pageSize(url)
        let range = (page - 1) * size..<page * size
        let before = try Data(contentsOf: url).subdata(in: range)
        try await Self.raw(url) { db in try db.execute(sql: "UPDATE contact SET account_id = 'other'") }
        var bytes = try Data(contentsOf: url)
        bytes.replaceSubrange(range, with: before)
        try bytes.write(to: url)
        #expect(try await Self.raw(url) { db in try String.fetchOne(db, sql: "PRAGMA quick_check") } == "ok")
        #expect(try await Self.raw(url) { db in try String.fetchOne(db, sql: "PRAGMA integrity_check(1)") } != "ok")

        #expect(await R.repair(directory: directory) == .sound)
        #expect(try await Self.raw(url) { db in try String.fetchOne(db, sql: "PRAGMA integrity_check") } == "ok")
        #expect(try await Self.raw(url) { db in try db.int("SELECT count(*) FROM contact WHERE account_id = 'other'") } == 1)
    }

    /// The whole road, for a page under each of the two looks: noted, repaired and met again in the
    /// next launch, and made again in the third.
    @Test(.timeLimit(.minutes(4)), arguments: [("replay", R.Work.queue), ("outbox", R.Work.outbox)])
    func aPageThatHoldsAllWorkEndsInANewStore(table: String, work: R.Work) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try await Self.damage(table: table, of: old.phone.store)
        _ = await old.ben.send("held", in: old.chat)

        for stage in [R.Stage.failed, .failedAgain] {
            let boot = await old.phone.launch()
            await boot.engine.setActive(true)
            try await eventually("noted as \(stage)") { old.phone.note?.stage(of: work) == stage }
            #expect(await boot.probe.account.isReady, "the store is used as before")
            // Met again and again, one launch is one step.
            for _ in 0..<3 {
                _ = await boot.engine.drainQueue()
                _ = await boot.engine.sendDueNow(within: 0.3)
            }
            #expect(old.phone.note?.stage(of: work) == stage)
            #expect(await Self.device(boot) == old.device)
            // A chat is read with its outbox rows, so only the other page leaves it on screen.
            if work == .queue { #expect(await boot.texts(in: old.chat).starts(with: ["from ana", "from ben"])) }
            try await Self.quit(boot)
            let kept = try await Self.raw(old.phone.store) { db in try String.fetchAll(db, sql: "SELECT body FROM message ORDER BY id") }
            #expect(kept.starts(with: ["from ana", "from ben"]), "nothing is deleted on the way")
        }

        let last = await old.phone.launch()
        try await Self.expectNew(last, after: old)
        try await Self.quit(last)
        try await Self.quit(old.ben)
    }

    /// The device key is gone, so a new device takes the store over; the server has that device
    /// before the write fails, at every launch.
    @Test(.timeLimit(.minutes(3))) func aPageThatHoldsTheEnrollmentEndsInANewStore() async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try await Self.damage(table: "outbox", of: old.phone.store)
        try old.phone.secrets.delete(.deviceKey)
        for stage in [R.Stage.failed, .failedAgain] {
            let boot = await old.phone.launch()
            await boot.engine.setActive(true)
            try await eventually("noted as \(stage)") { old.phone.note?.stage(of: .enrollment) == stage }
            #expect(await !boot.probe.account.isReady)
            #expect(await old.phone.server.devicesOf("ana") == [try #require(await Self.device(boot))])
            try await Self.quit(boot)
        }
        #expect(await old.phone.server.exact("POST /v1/devices") == 1, "one device, not one a launch")
        let last = await old.phone.launch()
        try await Self.expectNew(last, after: old)
        try await Self.quit(last)
        try await Self.quit(old.ben)
    }

    /// A note that stayed behind although the store works again: the check has the last word.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func anOldNoteDoesNotResetASoundStore(checkRuns: Bool) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        try JSONEncoder().encode(R.Note(device: old.device.uuidString, stages: ["outbox": .failedAgain])).write(to: old.phone.url("store-check"))
        let ana = await old.phone.launch { if !checkRuns { await $0.setStoreRepairAnswer(.unknown) } }
        try await Self.expectSame(ana, as: old)
        if checkRuns { #expect(!old.phone.has("store-check")) }
        try await Self.quit(ana)
        try await Self.quit(old.ben)
    }

    /// The file could not be removed when the step went through: the next one removes it.
    @Test(.timeLimit(.minutes(2))) func aNoteThatCouldNotBeRemovedGoesWithTheNextStep() async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        let url = old.phone.url("store-check")
        try JSONEncoder().encode(R.Note(device: old.device.uuidString, stages: ["outbox": .repaired])).write(to: url)
        let ana = await old.phone.launch()
        try await Self.ready(ana)
        FileRead.FaultSeam.fail(url)
        defer { FileRead.FaultSeam.clear(url) }
        _ = await ana.send("one", in: old.chat)
        try await eventually("sent") { await old.ben.texts(in: old.chat).contains("one") }
        #expect(old.phone.has("store-check"))
        FileRead.FaultSeam.clear(url)
        _ = await ana.send("two", in: old.chat)
        try await eventually("sent") { await old.ben.texts(in: old.chat).contains("two") }
        try await eventually("removed") { !old.phone.has("store-check") }
        try await Self.quit(ana)
        try await Self.quit(old.ben)
    }

    @Test(.timeLimit(.minutes(2)), arguments: [R.Work.queue, .outbox])
    func aStepThatGoesThroughClearsTheNote(work: R.Work) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        let other = work == .queue ? R.Work.outbox : .queue
        let note = R.Note(device: old.device.uuidString, stages: [work.rawValue: .repaired, other.rawValue: .repaired])
        try JSONEncoder().encode(note).write(to: old.phone.url("store-check"))

        let ana = await old.phone.launch()
        await ana.engine.boot()
        #expect(old.phone.note == note, "opening it proves nothing")
        if work == .outbox {
            try await Self.ready(ana)
            _ = await ana.send("one more", in: old.chat)
            try await eventually("sent") { await old.ben.texts(in: old.chat).contains("one more") }
        } else {
            _ = await old.ben.send("one more", in: old.chat)
            try await Self.ready(ana)
            try await eventually("received") { await ana.texts(in: old.chat).contains("one more") }
        }
        try await eventually("cleared") { old.phone.note?.stage(of: work) == nil }
        try await Self.quit(ana)
        try await Self.quit(old.ben)
    }

    /// Written under another device, or not readable as one: it speaks of no store.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func aNoteThatIsNotThisStoresCountsForNothing(noise: Bool) async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        let other = R.Note(device: ID16.random().uuidString, stages: ["queue": .failedAgain, "outbox": .failedAgain])
        try (noise ? Data([0xFF, 0x00]) : JSONEncoder().encode(other)).write(to: old.phone.url("store-check"))
        let ana = await old.phone.launch()
        try await Self.expectSame(ana, as: old)
        try await Self.quit(ana)
        try await Self.quit(old.ben)
    }

    /// A page that only an old chat's history touches: that history cannot be read, and everything
    /// else goes on. However often it is opened, it is no reason to take the rest away.
    @Test(.timeLimit(.minutes(4))) func aDamagedPageOfOldHistoryNeverResets() async throws {
        let old = try await Self.chatted()
        defer { old.phone.remove() }
        let url = old.phone.store
        // A second chat, long ago: enough rows for pages that hold nothing else.
        try await Self.raw(url) { db in
            try db.execute(sql: """
                INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at)
                VALUES ('\(ID16.random().uuidString)', 0, 0, 1, 1)
                """)
            try db.execute(sql: """
                WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400)
                INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                SELECT (SELECT max(id) FROM conversation), (SELECT min(id) FROM contact), randomblob(16), i, i, 1, i, i, 0, 1,
                  'OLDPAGE' || printf('%04d', i) || ' ' || hex(randomblob(100)) FROM n
                """)
        }
        let bytes = try Data(contentsOf: url)
        let at = try #require(bytes.range(of: Data("OLDPAGE0200 ".utf8)))
        try Self.damage(page: at.lowerBound / Self.pageSize(url) + 1, of: url)
        let oldChat = try await Self.raw(url) { db in
            try String.fetchOne(db, sql: "SELECT server_id FROM conversation ORDER BY id DESC LIMIT 1")
        }
        let read: @Sendable (Database) throws -> Int = { db in
            try String.fetchAll(db, sql: "SELECT body FROM message WHERE conversation_id = (SELECT max(id) FROM conversation)").count
        }
        await #expect(throws: DatabaseError.self, "the damage is where that chat reads") { _ = try await Self.raw(url, read) }

        for launch in 1...5 {
            let ana = await old.phone.launch()
            try await Self.expectSame(ana, as: old)
            for _ in 0..<5 {
                _ = await ana.engine.messages(conversationID: try #require(oldChat), limit: 1000)
            }
            _ = await old.ben.send("ben \(launch)", in: old.chat)
            try await eventually("received") { await ana.texts(in: old.chat).contains("ben \(launch)") }
            _ = await ana.send("ana \(launch)", in: old.chat)
            try await eventually("sent") { await old.ben.texts(in: old.chat).contains("ana \(launch)") }
            #expect(!old.phone.has("store-check"), "launch \(launch)")
            try await Self.quit(ana)
        }
        try await Self.quit(old.ben)
    }
}

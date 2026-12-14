import BrowserCore
import Darwin
import Foundation
@testable import Messages
import MessagesCore
import PlainShared
import PlainSQLite
import Testing

/// L2 step D1 tests: `m19.countdown-effects` migration & backfill, local-state + card persistence
/// & account scoping, `CountdownAccountEffectsStore`, `ServerTime` + `SystemCountdownClock`,
/// `SystemCountdownRecordStore` + backward-compatible `CountdownActivityRecord`, and
/// `EngineCountdownFacts`.
@Suite(.serialized, .timeLimit(.minutes(1))) struct CountdownEffectsStorageTests {
    // MARK: 1. m18 -> m19 Migration & Backfill

    @Test func m18ToM19BackfillsRemindersAndMatchesFreshStore() throws {
        let db = try InMemoryDatabase(label: "Plain.Messages") { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try MessagesStore.migrator.migrate(db, upTo: "m18.countdowns")

        let authorAccount = ID16.random()
        let clientID = Identifiers.makeClientID(nowMs: 1_000)
        let conversationServerID = ID16.random()
        try db.bootstrapWrite { db in
            let author = try db.contactID(authorAccount, nowMs: 1_000)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 1, 0, 1000, 1000)",
                arguments: [conversationServerID.uuidString]
            )
            let convRow = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, 1, 1, 1, 1000, 1000, 0, 3, 'Squads')
                    """,
                arguments: [convRow, author, clientID.bytes]
            )
            let msgRow = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void)
                    VALUES (?, ?, ?, ?, 600, NULL, 0)
                    """,
                arguments: [msgRow, convRow, authorAccount.uuidString, clientID.bytes]
            )
            // Fired row: rem_state should backfill to 4 (consumed) without rem_fire_ms.
            try db.execute(
                sql: "INSERT INTO countdown_local (key, scheduled_for, fired, dismissed, suppressed) VALUES ('k_fired', 1111000, 1, 0, 1)"
            )
            // Scheduled unfired row: rem_state should backfill to 2 (armed) with rem_fire_ms = scheduled_for.
            try db.execute(
                sql: "INSERT INTO countdown_local (key, scheduled_for, fired, dismissed, suppressed) VALUES ('k_sched', 2222000, 0, 0, 0)"
            )
            // Idle row: rem_state stays 0 (none) and rem_fire_ms stays NULL.
            try db.execute(
                sql: "INSERT INTO countdown_local (key, scheduled_for, fired, dismissed, suppressed) VALUES ('k_idle', NULL, 0, 1, 0)"
            )
        }

        try MessagesStore.migrator.migrate(db)

        let applied = try db.bootstrapRead { db in try MessagesStore.migrator.appliedMigrations(db) }
        #expect(applied.last == "m19.countdown-effects")

        let rows = try db.bootstrapRead { db in
            try Row.fetchAll(
                db,
                sql: "SELECT key, rem_state, rem_fire_ms, suppressed FROM countdown_local ORDER BY key"
            ).map { row in
                (
                    key: row["key"] as String,
                    remState: row["rem_state"] as Int64,
                    remFireMs: row["rem_fire_ms"] as Int64?,
                    suppressed: row["suppressed"] as Int64
                )
            }
        }
        #expect(rows.count == 3)
        let firedRow = rows.first { $0.key == "k_fired" }
        let fired = try #require(firedRow)
        #expect(fired.remState == 4 && fired.remFireMs == nil && fired.suppressed == 1)
        let schedRow = rows.first { $0.key == "k_sched" }
        let sched = try #require(schedRow)
        #expect(sched.remState == 2 && sched.remFireMs == 2_222_000)
        let idleRow = rows.first { $0.key == "k_idle" }
        let idle = try #require(idleRow)
        #expect(idle.remState == 0 && idle.remFireMs == nil)

        // Backfilled countdown_known preserves existing countdowns with created_at for 13.4#8left.
        let knownCreatedAt = try db.bootstrapRead { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT created_at FROM countdown_known WHERE sender_account = ? AND client_id = ?",
                arguments: [authorAccount.uuidString, clientID.bytes]
            )
        }
        #expect(knownCreatedAt == 1_000)

        // Reading backfilled rows through CountdownLocalStore adopts them cleanly.
        let loaded = try db.bootstrapRead { db in
            try CountdownLocalStore.readAll(accountTag: "acctA", in: db)
        }
        #expect(loaded["k_fired"]?.rem == .consumed)
        #expect(loaded["k_sched"]?.rem == .armed)
        #expect(loaded["k_sched"]?.remFireServerMs == 2_222_000)
        #expect(loaded["k_idle"]?.rem == CountdownRemState.none)

        // Schema of migrated m18 -> m19 store matches a fresh m19 store byte-for-byte.
        struct SchemaEntry: Equatable, Sendable {
            let type: String
            let name: String
            let table: String
            let sql: String
        }
        func schema(of database: InMemoryDatabase) throws -> [SchemaEntry] {
            try database.bootstrapRead { db in
                try Row.fetchAll(
                    db,
                    sql: "SELECT type, name, tbl_name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name"
                ).map { row in
                    let raw: String? = row["sql"]
                    let normalized = (raw ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                    return SchemaEntry(
                        type: row["type"] as String,
                        name: row["name"] as String,
                        table: row["tbl_name"] as String,
                        sql: normalized
                    )
                }
            }
        }
        let fresh = try InMemoryDatabase(label: "Plain.Messages") { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try MessagesStore.migrator.migrate(fresh)
        #expect(try schema(of: db) == schema(of: fresh))
    }

    // MARK: 2. Local State Round Trip & Account Scoping

    @Test func localStateAndCardRowsRoundTripAndAreAccountScoped() async throws {
        let store = try MessagesStore.inMemory()

        let fullState = CountdownLocalState(
            rem: .arming(fireServerMs: 55_000),
            remFireServerMs: 60_000,
            remRedacted: true,
            verificationEndServerMs: 65_000,
            stopMark: true,
            stopRemoveOpen: true,
            stopEndOpen: ["card-1", "card-3"],
            nseMark: false,
            seenCardIDs: ["card-1", "card-2"],
            seenBoot: 42,
            seenDrainByCardID: ["card-1": 0, "card-2": 7],
            goneBoot: 41,
            endingCardIDs: ["card-1", "card-4"],
            verifiedCardIDs: ["card-2", "card-5"],
            startIntentCardID: "intent-1",
            deliveredEndServerMs: 70_000,
            chatOpened: true,
            rowAnsweredNothing: true
        )
        let removingTrue = CountdownLocalState(rem: .removing(decidedConsumed: true), remFireServerMs: nil)
        let removingFalse = CountdownLocalState(rem: .removing(decidedConsumed: false), remFireServerMs: 80_000)
        let armedState = CountdownLocalState(rem: .armed, remFireServerMs: 90_000)
        let consumedState = CountdownLocalState(rem: .consumed)

        try await CountdownLocalStore.save(fullState, for: "k1", accountTag: "acctA", in: store)
        try await CountdownLocalStore.save(removingTrue, for: "k2", accountTag: "acctA", in: store)
        try await CountdownLocalStore.save(removingFalse, for: "k3", accountTag: "acctA", in: store)
        try await CountdownLocalStore.save(armedState, for: "k4", accountTag: "acctA", in: store)
        try await CountdownLocalStore.save(consumedState, for: "k5", accountTag: "acctA", in: store)

        // Second account writes to the same key "k1" and its own key "kB" in the same store.
        let otherAccountState = CountdownLocalState(
            rem: .consumed,
            stopMark: false,
            seenCardIDs: ["card-b"],
            seenBoot: 99,
            seenDrainByCardID: ["card-b": 3],
            verifiedCardIDs: ["card-b"]
        )
        try await CountdownLocalStore.save(otherAccountState, for: "k1", accountTag: "acctB", in: store)
        try await CountdownLocalStore.save(armedState, for: "kB", accountTag: "acctB", in: store)

        let readA = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)
        #expect(Set(readA.keys) == ["k1", "k2", "k3", "k4", "k5"])
        #expect(readA["k1"] == fullState)
        #expect(readA["k2"] == removingTrue)
        #expect(readA["k3"] == removingFalse)
        #expect(readA["k4"] == armedState)
        #expect(readA["k5"] == consumedState)

        let readB = try await CountdownLocalStore.readAll(accountTag: "acctB", from: store)
        #expect(Set(readB.keys) == ["k1", "kB"])
        #expect(readB["k1"] == otherAccountState)
        #expect(readB["kB"] == armedState)

        let readC = try await CountdownLocalStore.readAll(accountTag: "acctC", from: store)
        #expect(readC.isEmpty)

        // Updating a key replaces its child card rows atomically without touching the other account.
        let reduced = CountdownLocalState(rem: .armed, remFireServerMs: 60_000, seenCardIDs: ["card-2"], seenBoot: 42)
        try await CountdownLocalStore.save(reduced, for: "k1", accountTag: "acctA", in: store)
        let readAAfter = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)
        #expect(readAAfter["k1"] == reduced)
        let readBAfter = try await CountdownLocalStore.readAll(accountTag: "acctB", from: store)
        #expect(readBAfter["k1"] == otherAccountState)
    }

    // MARK: 3. CountdownAccountEffectsStore

    @Test func effectsStoreSignOutErasesAccountEnforcesTTLMigratesSignedInLegacyAndPropagatesFailures() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "plain-cd-effects-\(UUID().uuidString)")
        let storeDir = base.appending(path: "store")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let t0: UInt64 = 10_000_000

        // Seed legacy <dir>.countdowns.json before first read while signed-in SQLite store exists.
        let legacyURL = CountdownAccountEffectsStore.legacyTombstonesURL(forStoreDirectory: storeDir)
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: storeDir)
        let legacyJSON = """
            {"consumed":{"k_legacy_live":\(t0 + 60_000),"k_legacy_expired":\(t0 - 1)},"dismissed":{"k_legacy_dismissed":\(t0 + 60_000)}}
            """
        try Data(legacyJSON.utf8).write(to: legacyURL, options: .atomic)

        // Open a real SQLite store in `storeDir`.
        let sqlStore = try MessagesStore.open(directory: storeDir)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: storeDir)

        // First read for signed-in acctA migrates unexpired legacy consumed keys once, dropping
        // expired & dismissed keys, and deletes the legacy file so another account can never import it.
        let migratedA = await effectsStore.entry(for: "acctA", nowMs: t0)
        #expect(migratedA.consumed.keys.sorted() == ["k_legacy_live"])
        #expect(migratedA.goneBoot.isEmpty)
        #expect(migratedA.signOutOpen == false)
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))

        // acctB never inherits acctA's migrated legacy keys or acctA's entries.
        let initialB = await effectsStore.entry(for: "acctB", nowMs: t0)
        #expect(initialB.consumed.isEmpty && initialB.goneBoot.isEmpty && !initialB.signOutOpen)

        // Record consumed & goneBoot while signed in; check TTL expiry for active entries.
        await effectsStore.recordConsumed(key: "k_a", accountTag: "acctA", nowMs: t0)
        await effectsStore.recordGoneBoot(key: "k_gone_a", boot: 77, accountTag: "acctA", nowMs: t0)
        await effectsStore.recordConsumed(key: "k_b", accountTag: "acctB", nowMs: t0)

        let beforeExpiry = t0 + CountdownChoices.effectsRecordTTLMs - 1
        let activeA = await effectsStore.entry(for: "acctA", nowMs: beforeExpiry)
        #expect(activeA.consumed["k_a"] == t0 + CountdownChoices.effectsRecordTTLMs)
        #expect(activeA.goneBoot["k_gone_a"] == CountdownGoneBootRecord(boot: 77, untilMs: t0 + CountdownChoices.effectsRecordTTLMs))
        let atExpiry = t0 + CountdownChoices.effectsRecordTTLMs
        let expiredA = await effectsStore.entry(for: "acctA", nowMs: atExpiry)
        #expect(expiredA.consumed.isEmpty && expiredA.goneBoot.isEmpty)

        // Lead Ruling A: opening Sign Out erases consumed & goneBoot immediately, leaving ONLY the
        // open sign-out intent across store removal for crash safety.
        try await effectsStore.setSignOutOpen(for: "acctA")
        // Writing consumed/goneBoot while signOutOpen is true is ignored.
        await effectsStore.recordConsumed(key: "k_during_signout", accountTag: "acctA", nowMs: t0)
        await effectsStore.recordGoneBoot(key: "k_gone_during_signout", boot: 77, accountTag: "acctA", nowMs: t0)

        let openTagBefore = await effectsStore.openSignOutAccountTag()
        #expect(openTagBefore == "acctA")

        // Simulate Sign Out removing store files inside `storeDir`.
        sqlStore.close()
        for name in ["messages.sqlite", "messages.sqlite-wal", "messages.sqlite-shm", "Attachments"] {
            try? FileManager.default.removeItem(at: storeDir.appending(path: name))
        }
        #expect(!FileManager.default.fileExists(atPath: storeDir.appending(path: "messages.sqlite").path))

        // Fresh store instance reading from disk sees ONLY signOutOpen == true for acctA (no
        // consumed or goneBoot), while acctB stays isolated.
        let reloaded = CountdownAccountEffectsStore(storeDirectory: storeDir)
        let reloadedA = await reloaded.entry(for: "acctA", nowMs: beforeExpiry)
        #expect(reloadedA.signOutOpen == true)
        #expect(reloadedA.consumed.isEmpty)
        #expect(reloadedA.goneBoot.isEmpty)

        let reloadedB = await reloaded.entry(for: "acctB", nowMs: beforeExpiry)
        #expect(reloadedB.signOutOpen == false)
        #expect(reloadedB.consumed.keys.sorted() == ["k_b"])
        #expect(reloadedB.goneBoot.isEmpty)

        // Closing signOutOpen removes acctA's entire entry durably.
        try await reloaded.completeSignOut(for: "acctA")
        let reloadedAfterClose = CountdownAccountEffectsStore(storeDirectory: storeDir)
        let closedTag = await reloadedAfterClose.openSignOutAccountTag()
        #expect(closedTag == nil)
        let hasEntryA = await reloadedAfterClose.hasEntry(for: "acctA")
        #expect(hasEntryA == false)
        let finalA = await reloadedAfterClose.entry(for: "acctA", nowMs: beforeExpiry)
        #expect(finalA == CountdownAccountEffectsEntry())

        // Once the last account finishes Sign Out, the sibling file itself is deleted from disk.
        try await reloadedAfterClose.completeSignOut(for: "acctB")
        let hasEntryB = await reloadedAfterClose.hasEntry(for: "acctB")
        #expect(hasEntryB == false)
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))
    }

    @Test func effectsStoreDeletesLegacyFileOnSignOutAndPropagatesPersistenceFailures() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "plain-cd-legacy-fail-\(UUID().uuidString)")
        let storeDir = base.appending(path: "store")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let t0: UInt64 = 10_000_000
        let legacyURL = CountdownAccountEffectsStore.legacyTombstonesURL(forStoreDirectory: storeDir)
        let legacyJSON = """
            {"consumed":{"k_old_acct":\(t0 + 60_000)}}
            """
        try Data(legacyJSON.utf8).write(to: legacyURL, options: .atomic)

        // Account A signs out BEFORE ever reading `entry(for:)`: legacy file must be deleted so a
        // later Account B signing in NEVER imports Account A's consumed keys (Lead Ruling A).
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: storeDir)
        try await effectsStore.setSignOutOpen(for: "acctA")
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))
        try await effectsStore.completeSignOut(for: "acctA")

        let sqlStoreB = try MessagesStore.open(directory: storeDir)
        defer { sqlStoreB.close() }
        let entryB = await effectsStore.entry(for: "acctB", nowMs: t0)
        #expect(entryB.consumed.isEmpty && entryB.goneBoot.isEmpty && !entryB.signOutOpen)

        // Write failure must propagate rather than being swallowed (L2 r1 #5).
        effectsStore.setFailWrites(true)
        var openThrew = false
        do {
            try await effectsStore.setSignOutOpen(for: "acctB")
        } catch let err as CountdownAccountEffectsStore.PersistenceError {
            openThrew = (err == .writeFailed)
        }
        #expect(openThrew == true)
        let openTagWhileFailed = await effectsStore.openSignOutAccountTag()
        #expect(openTagWhileFailed == nil)

        effectsStore.setFailWrites(false)
        try await effectsStore.setSignOutOpen(for: "acctB")
        let openTagAfterRecover = await effectsStore.openSignOutAccountTag()
        #expect(openTagAfterRecover == "acctB")

        effectsStore.setFailWrites(true)
        var closeThrew = false
        do {
            try await effectsStore.completeSignOut(for: "acctB")
        } catch let err as CountdownAccountEffectsStore.PersistenceError {
            closeThrew = (err == .writeFailed)
        }
        #expect(closeThrew == true)
        // Open intent remains intact when closing persistence fails.
        let stillOpen = await effectsStore.openSignOutAccountTag()
        #expect(stillOpen == "acctB")

        effectsStore.setFailWrites(false)
        try await effectsStore.completeSignOut(for: "acctB")
        let closedFinal = await effectsStore.openSignOutAccountTag()
        #expect(closedFinal == nil)
    }

    // MARK: 4. ServerTime & SystemCountdownClock

    @Test func serverTimeHasNoWallFallbackIsMonotonicAndResetsOnNewBootSession() throws {
        final class ClockInputs: @unchecked Sendable {
            private let lock = NSLock()
            var continuousNs: UInt64 = 10_000_000_000
            var boot: Int64 = 100
            var wallMs: UInt64 = 5_000_000
            var sampleCallbacks = 0

            func readContinuous() -> UInt64 { lock.withLock { continuousNs } }
            func readBoot() -> Int64 { lock.withLock { boot } }
            func readWall() -> UInt64 { lock.withLock { wallMs } }
            func setContinuous(_ v: UInt64) { lock.withLock { continuousNs = v } }
            func setBoot(_ v: Int64) { lock.withLock { boot = v } }
            func setWall(_ v: UInt64) { lock.withLock { wallMs = v } }
            func noteSample() { lock.withLock { sampleCallbacks += 1 } }
            func callbacks() -> Int { lock.withLock { sampleCallbacks } }
        }

        let inputs = ClockInputs()
        let serverTime = ServerTime(
            continuousNs: { inputs.readContinuous() },
            bootSession: { inputs.readBoot() }
        )
        let clock = SystemCountdownClock(serverTime: serverTime, wallNow: { inputs.readWall() })
        serverTime.onSample = { inputs.noteSample() }

        // Before first sample: nil (no wall-clock fallback, ruling #4).
        #expect(serverTime.bootSession == 100)
        #expect(serverTime.sampledNowMs(wallMs: 5_000_000) == nil)
        #expect(serverTime.serverMinusWallMs(wallMs: 5_000_000) == nil)
        #expect(clock.sampledServerNowMs() == nil)
        #expect(clock.serverMinusWallMs() == nil)
        #expect(clock.wallNowMs() == 5_000_000)

        // Observe sample via HTTP Date header.
        let url = try #require(URL(string: "https://example.com"))
        let response = try #require(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Date": "Wed, 09 Dec 2026 21:43:37 GMT"]
        ))
        serverTime.observe(response)
        #expect(inputs.callbacks() == 1)
        let expectedBase: UInt64 = 1_796_852_617_000
        #expect(serverTime.sampledNowMs(wallMs: 1) == expectedBase)

        // Continuous clock advances server time; arbitrary wall jumps do not move sampledNowMs.
        inputs.setContinuous(15_000_000_000) // +5 s
        inputs.setWall(expectedBase + 10_000) // wall is 5 s ahead of server
        #expect(serverTime.sampledNowMs(wallMs: 999) == expectedBase + 5_000)
        #expect(serverTime.serverMinusWallMs(wallMs: expectedBase + 10_000) == -5_000)
        #expect(clock.sampledServerNowMs() == expectedBase + 5_000)
        #expect(clock.serverMinusWallMs() == -5_000)

        // Monotonic high-water mark: an older server sample never moves sampledNowMs backwards.
        serverTime.observe(serverMs: expectedBase + 2_000)
        #expect(inputs.callbacks() == 2)
        #expect(serverTime.sampledNowMs(wallMs: 0) == expectedBase + 5_000)
        inputs.setContinuous(19_000_000_000) // +4 s -> 2_000 + 4_000 = 6_000 > 5_000
        #expect(serverTime.sampledNowMs(wallMs: 0) == expectedBase + 6_000)

        // New boot session resets sample and high-water mark; nil again until sampled.
        inputs.setBoot(200)
        inputs.setContinuous(1_000_000_000)
        #expect(serverTime.bootSession == 200)
        #expect(clock.bootSession == 200)
        #expect(serverTime.sampledNowMs(wallMs: expectedBase) == nil)
        #expect(serverTime.serverMinusWallMs(wallMs: expectedBase) == nil)
        #expect(clock.sampledServerNowMs() == nil)

        // Fresh sample in new boot session starts cleanly from the new value (old HWM cleared).
        serverTime.observe(serverMs: 900_000)
        #expect(serverTime.sampledNowMs(wallMs: 0) == 900_000)
    }

    // MARK: 5. SystemCountdownRecordStore & CountdownActivityRecord

    @Test func recordStoreDecodesLegacyRecordsRoundTripsAndHandlesUnreadableFiles() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-records-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appending(path: "countdowns.json")

        // 1. Backward-compatible decode of old JSON lacking rev, offset, accountTag, goingNames, isMine.
        let legacyJSON = """
            {"k1":{"key":"k1","conversationID":"c1","messageID":"m1","label":"Squads","sender":"Ana","start":1000.5,"canAnswer":true,"answer":"in"}}
            """
        try Data(legacyJSON.utf8).write(to: fileURL, options: .atomic)

        let decodedLegacy = try JSONDecoder().decode([String: CountdownActivityRecord].self, from: Data(legacyJSON.utf8))
        let legacyRecord = try #require(decodedLegacy["k1"])
        #expect(legacyRecord.key == "k1" && legacyRecord.label == "Squads" && legacyRecord.sender == "Ana")
        #expect(legacyRecord.rev == 0 && legacyRecord.offset == 0 && legacyRecord.accountTag == nil)
        #expect(legacyRecord.goingNames.isEmpty && legacyRecord.isMine == false)

        let store = SystemCountdownRecordStore(url: fileURL)
        let unlockedLegacy = await store.isUnlocked()
        #expect(unlockedLegacy == true)
        let legacyRead = await store.readAll()
        #expect(legacyRead.revCounter == 0)
        let legacyContent = try #require(legacyRead.records["k1"])
        #expect(legacyContent.words == .full)
        #expect(legacyContent.label == "Squads")
        #expect(legacyContent.senderName == "Ana")
        #expect(legacyContent.startServerMs == 1_000_500)
        #expect(legacyContent.serverMinusWallMs == 0)
        #expect(legacyContent.accountTag == "")
        #expect(legacyContent.selection == .going)
        #expect(legacyContent.buttons == true)

        // 2. Full round-trip with rev, server-minus-wall offset, accountTag, and redaction enforcement.
        let full = CountdownRecordContent(
            rev: 5,
            accountTag: "tag-a",
            key: "k-full",
            conversationID: "c1",
            messageID: "m1",
            words: .full,
            label: "Game night",
            senderName: "Ana",
            startServerMs: 1_700_000_500_000,
            selection: .late,
            buttons: true,
            serverMinusWallMs: -3_500,
            goingNames: ["Ben", "Cy"],
            isMine: false
        )
        let redacted = CountdownRecordContent(
            rev: 6,
            accountTag: "tag-a",
            key: "k-redacted",
            conversationID: "c2",
            messageID: "m2",
            words: .redacted,
            label: "Secret words must not persist",
            senderName: "Secret sender",
            startServerMs: 1_700_000_600_000,
            selection: nil,
            buttons: false,
            serverMinusWallMs: 2_000,
            goingNames: ["Hidden"],
            isMine: true
        )
        try await store.write(revCounter: 6, records: ["k-full": full, "k-redacted": redacted])

        let freshStore = SystemCountdownRecordStore(url: fileURL)
        let readBack = await freshStore.readAll()
        #expect(readBack.revCounter == 6)
        #expect(readBack.records["k-full"] == full)
        let readRedacted = try #require(readBack.records["k-redacted"])
        #expect(readRedacted.words == .redacted)
        #expect(readRedacted.label == nil && readRedacted.senderName == nil && readRedacted.goingNames.isEmpty)
        #expect(readRedacted.accountTag == "tag-a" && readRedacted.rev == 6 && readRedacted.isMine == true)
        #expect(readRedacted.serverMinusWallMs == 2_000 && readRedacted.startServerMs == 1_700_000_600_000)

        // Confirm redacted words never landed in the on-disk file.
        let onDiskText = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(!onDiskText.contains("Secret words"))
        #expect(!onDiskText.contains("Secret sender"))
        #expect(!onDiskText.contains("Hidden"))

        // 3. Unreadable due to data protection -> isUnlocked() == false and readAll() returns empty.
        let lockedStore = SystemCountdownRecordStore(url: fileURL) { _ in
            throw CocoaError(.fileReadNoPermission)
        }
        let lockedUnlocked = await lockedStore.isUnlocked()
        #expect(lockedUnlocked == false)
        let lockedRead = await lockedStore.readAll()
        #expect(lockedRead.records.isEmpty)

        let posixLockedStore = SystemCountdownRecordStore(url: fileURL) { _ in
            throw POSIXError(.EPERM)
        }
        let posixUnlocked = await posixLockedStore.isUnlocked()
        #expect(posixUnlocked == false)
        let posixRead = await posixLockedStore.readAll()
        #expect(posixRead.records.isEmpty)

        // 4. Corrupt JSON reads as empty (generic view) while container remains unlocked.
        try Data("not-json".utf8).write(to: fileURL, options: .atomic)
        let corruptUnlocked = await freshStore.isUnlocked()
        #expect(corruptUnlocked == true)
        let corruptRead = await freshStore.readAll()
        #expect(corruptRead.records.isEmpty)

        // 5. Writing empty removes the file; absent file is unlocked and reads empty.
        try await freshStore.write(revCounter: 7, records: [:])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        let emptyUnlocked = await freshStore.isUnlocked()
        #expect(emptyUnlocked == true)
        let emptyRead = await freshStore.readAll()
        #expect(emptyRead.records.isEmpty)
    }

    // MARK: 6. EngineCountdownFacts

    static let fastSleep: @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(5)) }

    private func makePerson(
        _ name: String,
        server: FakeServer,
        secrets: InMemorySecretStore = InMemorySecretStore(),
        directory: URL? = nil
    ) async throws -> (device: TestDevice, secrets: InMemorySecretStore) {
        let d = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets,
            directory: directory, sleep: Self.fastSleep
        )
        try await d.signUp(name: name, handle: name)
        await d.engine.setActive(true)
        try await eventually("stream") {
            let conn = await d.probe.connection
            return conn == .connected
        }
        return (d, secrets)
    }

    private func makeGroup(of ana: TestDevice, with others: [TestDevice]) async throws -> String {
        var ids = [String]()
        for d in others {
            let id = await d.accountID
            ids.append(id)
            _ = try await ana.engine.openConversation(withAccount: id)
        }
        let group = try await ana.engine.createGroup(name: "Game night", memberAccountIDs: ids)
        for d in others {
            try await eventually("the group reaches everyone") {
                let convs = await d.probe.conversations
                return convs.contains { $0.id == group }
            }
        }
        return group
    }

    private func sendCountdown(_ d: TestDevice, _ text: String, seconds: Int, in conversation: String) async -> String {
        let now = await d.engine.nowMs
        let id = Identifiers.makeClientID(nowMs: now).uuidString
        let countdown = OutgoingCountdown(durationS: seconds, words: "\(seconds / 60) min", emptyText: "On in \(seconds / 60) min")
        await d.engine.send(OutgoingMessage(text: text, countdown: countdown), id: id, sentAt: Date(), conversationID: conversation)
        return id
    }

    @Test func engineCountdownFactsMatchesOldPlannerInputTracksLeaveAndFailsClosedWithoutSecret() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let cyPair = try await makePerson("cy", server: server)
        let ana = anaPair.device, ben = benPair.device, cy = cyPair.device
        let group = try await makeGroup(of: ana, with: [ben, cy])

        let msgID = await sendCountdown(ana, "I'm on", seconds: 600, in: group)
        for d in [ana, ben, cy] {
            try await eventually("countdown arrives") {
                let items = await d.engine.messages(conversationID: group, limit: 200).items
                return items.first { $0.id == msgID }?.countdown?.phase == .running
            }
        }

        // Ben answers Going, Cy answers Late.
        try await ben.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        try await cy.engine.answerCountdown(.late, messageID: msgID, conversationID: group)
        try await eventually("Ana sees Ben going") {
            let items = await ana.engine.messages(conversationID: group, limit: 200).items
            let answers = items.first { $0.id == msgID }?.countdown?.answers ?? []
            return answers.contains { $0.person.handle == "ben" && $0.answer == .going }
        }

        let nowMs = await ben.engine.serverNowMs
        let benClock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let anaClock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let cyClock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)

        let benFacts = EngineCountdownFacts(engine: ben.engine, clock: benClock)
        let anaFacts = EngineCountdownFacts(engine: ana.engine, clock: anaClock)
        let cyFacts = EngineCountdownFacts(engine: cy.engine, clock: cyClock)

        // 1. Held countdown produces exact fold fields, lead-time gates, and sender goingNames.
        let benSnap = await benFacts.snapshot()
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let expectedBenTag = CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets)
        #expect(benSnap.signedInAccountTag != nil)
        #expect(benSnap.signedInAccountTag == expectedBenTag)

        let benFoldRaw = benSnap.foldsByKey.values.first { $0.messageID == msgID }
        let benFold = try #require(benFoldRaw)
        let key = benFold.key
        #expect(benFold.conversationID == group)
        #expect(benFold.messageID == msgID)
        #expect(benFold.isGroup == true)
        #expect(benFold.label == "I'm on")
        #expect(benFold.isHidden == false)
        #expect(benFold.isMuted == false)
        #expect(benFold.isMine == false)
        #expect(benFold.effectiveAnswer == .going)
        #expect(benFold.selectionAnswer == .going)
        #expect(benFold.goingNames == ["ben"])
        #expect(benFold.member == true)
        #expect(benFold.senderBlocked == false)
        #expect(benFold.state == .running && benFold.held == true && benFold.void == false)
        #expect(benFold.historyIncomplete == false)
        #expect(!benSnap.leftKeys.contains(key))

        // Lead-time gates on CountdownKeyInput (5 s reminder, 30 s Live Activity).
        let benKeyInput = CountdownKeyInput(
            key: key,
            fold: benFold,
            local: benSnap.localByKey[key] ?? CountdownLocalState(),
            conversationLeft: benSnap.leftKeys.contains(key)
        )
        let cfg = CountdownEffectsConfig.default
        let ctxFull = benFacts.phoneContext(from: benSnap, showPreviewsAlways: true)
        #expect(CountdownEffects.armable(benKeyInput, ctxFull, cfg) == true)
        #expect(CountdownEffects.cardStartable(benKeyInput, totalLiveCards: 0, ctxFull, cfg) == true)

        var ctxTenLeft = ctxFull
        ctxTenLeft.serverNowMs = benFold.endServerMs - 10_000
        #expect(CountdownEffects.armable(benKeyInput, ctxTenLeft, cfg) == true)
        #expect(CountdownEffects.cardStartable(benKeyInput, totalLiveCards: 0, ctxTenLeft, cfg) == false)

        var ctxFourLeft = ctxFull
        ctxFourLeft.serverNowMs = benFold.endServerMs - 4_000
        #expect(CountdownEffects.armable(benKeyInput, ctxFourLeft, cfg) == false)
        #expect(CountdownEffects.cardStartable(benKeyInput, totalLiveCards: 0, ctxFourLeft, cfg) == false)

        // Sender's goingNames and isMine.
        let anaSnap = await anaFacts.snapshot()
        let anaFold = try #require(anaSnap.foldsByKey[key])
        #expect(anaFold.isMine == true)
        #expect(anaFold.goingNames == ["ben"])

        // Hide flips isHidden and redacts computed record.
        let hid = await ben.engine.setHidden(true, messageID: msgID, conversationID: group)
        #expect(hid == true)
        let benHiddenSnap = await benFacts.snapshot()
        let benHiddenFold = try #require(benHiddenSnap.foldsByKey[key])
        #expect(benHiddenFold.isHidden == true)
        let benCtx = benFacts.phoneContext(from: benHiddenSnap, showPreviewsAlways: true)
        let redactedRecord = CountdownEffects.computeRecord(benHiddenFold, benCtx, rev: 1)
        #expect(redactedRecord.words == .redacted && redactedRecord.label == nil && redactedRecord.senderName == nil)

        // recordAnswer delegates to answerCountdown and maps outcomes.
        let senderAttempt = await anaFacts.recordAnswer(.going, for: key, fromRow: false)
        #expect(senderAttempt == .ignoredNotAnswerable)
        let cyAccepted = await cyFacts.recordAnswer(.going, for: key, fromRow: false)
        #expect(cyAccepted == .accepted)
        let cySnapAfterAnswer = await cyFacts.snapshot()
        #expect(cySnapAfterAnswer.foldsByKey[key]?.effectiveAnswer == .going)

        // Late answer past end maps to .ignoredLate.
        cyClock.advanceServer(byMs: 700_000)
        let cyLate = await cyFacts.recordAnswer(.late, for: key, fromRow: false)
        #expect(cyLate == .ignoredLate)

        // 2. Fail closed to "no account" when the secret is unreadable.
        benPair.secrets.refusesRead = { $0 == .countdownTagKey }
        let lockedSnap = await benFacts.snapshot()
        #expect(lockedSnap.signedInAccountTag == nil)
        #expect(lockedSnap.foldsByKey.isEmpty)
        #expect(lockedSnap.localByKey.isEmpty)
        benPair.secrets.refusesRead = nil
        let recoveredSnap = await benFacts.snapshot()
        #expect(recoveredSnap.signedInAccountTag == expectedBenTag)

        // 3. conversationLeft (`leftKeys`, 13.4#8left) is true after leave — both unheld (local
        //    Leave clears messages) and held (removed by admin keeps messages with state == 2).
        try await ben.engine.changeGroup(conversationID: group, change: .leave)
        let benAfterLeave = await benFacts.snapshot()
        #expect(benAfterLeave.foldsByKey[key] == nil)
        #expect(benAfterLeave.leftKeys.contains(key))

        let cyID = await cy.accountID
        try await ana.engine.changeGroup(conversationID: group, change: .remove([cyID]))
        try await eventually("Cy receives removal") {
            let s = await cyFacts.snapshot()
            return s.leftKeys.contains(key)
        }
        let cyAfterRemove = await cyFacts.snapshot()
        #expect(cyAfterRemove.leftKeys.contains(key))
        #expect(cyAfterRemove.foldsByKey[key]?.member == false)

        for d in [ana, ben, cy] { await d.engine.setActive(false) }
    }

    @Test func countdownKnownRetentionPrunesExpiredAndKeepsActiveInLeftKeys() async throws {
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let msgID = await sendCountdown(ana, "Squads", seconds: 600, in: group)
        try await eventually("countdown arrives at Ben") {
            let items = await ben.engine.messages(conversationID: group, limit: 200).items
            return items.first { $0.id == msgID }?.countdown?.phase == .running
        }

        let groupID = try #require(ID16(uuidString: group))
        let anaID = try #require(ID16(uuidString: await ana.accountID))
        let msgClientID = try #require(ID16(uuidString: msgID))
        let activeKey = CountdownBody.key(conversation: groupID, sender: anaID, clientID: msgClientID)

        let benStore = try #require(await ben.engine.store)
        let activeKnown = try await benStore.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT conversation_id, created_at FROM countdown_known WHERE sender_account = ? AND client_id = ?",
                arguments: [anaID.uuidString, msgClientID.bytes]
            ).map { (convRow: $0["conversation_id"] as Int64, createdAt: UInt64(max(0, $0["created_at"] as Int64))) }
        }
        let known = try #require(activeKnown)

        // Ben leaves without answering, so `countdown` is cleared and no `countdown_event` exists:
        // `countdown_known` alone maps `activeKey` to `leftKeys`.
        try await ben.engine.changeGroup(conversationID: group, change: .leave)

        // Seed a second known row in the same left conversation that is past retention (plan G12).
        let expiredClientID = ID16.random()
        let expiredKey = CountdownBody.key(conversation: groupID, sender: anaID, clientID: expiredClientID)
        let snapshotNowMs = known.createdAt + 1_000
        let expiredCreatedAt = Int64(clamping: snapshotNowMs) - Int64(clamping: CountdownChoices.effectsRecordTTLMs)
        try await benStore.write { db in
            try db.execute(
                sql: "INSERT INTO countdown_known (conversation_id, sender_account, client_id, created_at) VALUES (?, ?, ?, ?)",
                arguments: [known.convRow, anaID.uuidString, expiredClientID.bytes, expiredCreatedAt]
            )
        }

        let benClock = FakeClock(serverNowMs: snapshotNowMs, sampled: true, bootSession: 1)
        let benFacts = EngineCountdownFacts(engine: ben.engine, clock: benClock)

        // Row inside retention still maps to `leftKeys`; row past retention is excluded and pruned.
        let snap1 = await benFacts.snapshot()
        #expect(snap1.foldsByKey[activeKey] == nil)
        #expect(snap1.leftKeys.contains(activeKey))
        #expect(!snap1.leftKeys.contains(expiredKey))
        let remainingAfterSnap1 = try await benStore.read { db in
            try Data.fetchAll(db, sql: "SELECT client_id FROM countdown_known WHERE conversation_id = ?", arguments: [known.convRow])
        }
        #expect(remainingAfterSnap1 == [msgClientID.bytes])

        // Once the active row reaches `CountdownChoices.effectsRecordTTLMs`, it is pruned too.
        benClock.advanceServer(byMs: CountdownChoices.effectsRecordTTLMs - 1_000)
        let snap2 = await benFacts.snapshot()
        #expect(!snap2.leftKeys.contains(activeKey))
        let remainingAfterSnap2 = try await benStore.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_known WHERE conversation_id = ?", arguments: [known.convRow])
        }
        #expect(remainingAfterSnap2 == 0)

        for d in [ana, ben] { await d.engine.setActive(false) }
    }

    @Test func countdownKnownRetentionUsesOneClockAndSkipsPruneWhenUnsampled() async throws {
        // 1. Direct store retention boundaries and server_at reconciliation.
        let store = try MessagesStore.inMemory()
        let now: UInt64 = 1_797_000_000_000
        let authorAccount = ID16.random()
        let incomingClient = Identifiers.makeClientID(nowMs: now)
        let outgoingClient = Identifiers.makeClientID(nowMs: now + 1)
        let convServerID = ID16.random()

        let convRow = try await store.write { db -> Int64 in
            let author = try db.contactID(authorAccount, nowMs: now)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 1, 0, ?, ?)",
                arguments: [convServerID.uuidString, Int64(clamping: now), Int64(clamping: now)]
            )
            let conv = db.lastInsertedRowID
            // Incoming countdown stamped with server_at = now.
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, 1, 1, 1, ?, ?, 0, 3, 'Squads')
                    """,
                arguments: [conv, author, incomingClient.bytes, Int64(clamping: now - 10 * MessagesRules.dayMs), Int64(clamping: now)]
            )
            let incomingMsg = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void) VALUES (?, ?, ?, ?, 600, NULL, 0)",
                arguments: [incomingMsg, conv, authorAccount.uuidString, incomingClient.bytes]
            )
            // Outgoing countdown before server acceptance: sent_at is 10 days behind server time,
            // server_at is NULL -> created_at starts NULL (never polluted with wall clock).
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, 2, 1, ?, NULL, 0, 0, 'Outgoing')
                    """,
                arguments: [conv, author, outgoingClient.bytes, Int64(clamping: now - 10 * MessagesRules.dayMs)]
            )
            let outgoingMsg = db.lastInsertedRowID
            try db.execute(
                sql: "INSERT INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void) VALUES (?, ?, ?, ?, 600, NULL, 0)",
                arguments: [outgoingMsg, conv, authorAccount.uuidString, outgoingClient.bytes]
            )
            return conv
        }

        let initialStamps = try await store.read { db -> (incoming: Int64?, outgoingPresent: Bool, outgoing: Int64?) in
            let inc = try Row.fetchOne(
                db,
                sql: "SELECT created_at FROM countdown_known WHERE conversation_id = ? AND client_id = ?",
                arguments: [convRow, incomingClient.bytes]
            ).flatMap { $0["created_at"] as Int64? }
            let outRow = try Row.fetchOne(
                db,
                sql: "SELECT created_at FROM countdown_known WHERE conversation_id = ? AND client_id = ?",
                arguments: [convRow, outgoingClient.bytes]
            )
            return (inc, outRow != nil, outRow.flatMap { $0["created_at"] as Int64? })
        }
        #expect(initialStamps.incoming == Int64(clamping: now))
        #expect(initialStamps.outgoingPresent == true)
        #expect(initialStamps.outgoing == nil)

        // When the server accepts the outgoing message, server_at updates countdown_known.created_at.
        try await store.write { db in
            try db.execute(
                sql: "UPDATE message SET server_at = ? WHERE conversation_id = ? AND client_id = ?",
                arguments: [Int64(clamping: now), convRow, outgoingClient.bytes]
            )
        }
        let settledOutgoing = try await store.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT created_at FROM countdown_known WHERE conversation_id = ? AND client_id = ?",
                arguments: [convRow, outgoingClient.bytes]
            )
        }
        #expect(settledOutgoing == Int64(clamping: now))

        // Unsampled clock (nowMs == nil) never prunes.
        try await CountdownLocalStore.pruneKnown(nowMs: nil, in: store)
        try await CountdownLocalStore.save(CountdownLocalState(rem: .armed), for: "k-unsampled", accountTag: "acctA", nowMs: nil, in: store)
        let afterUnsampled = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_known WHERE conversation_id = ?", arguments: [convRow])
        }
        #expect(afterUnsampled == 2)

        // Row created at `now` survives a prune at `now + 1 day`.
        try await CountdownLocalStore.pruneKnown(nowMs: now + MessagesRules.dayMs, in: store)
        let afterOneDay = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_known WHERE conversation_id = ?", arguments: [convRow])
        }
        #expect(afterOneDay == 2)

        // Row goes at `now + 2 days + 1 ms`.
        try await CountdownLocalStore.pruneKnown(nowMs: now + 2 * MessagesRules.dayMs + 1, in: store)
        let afterTwoDaysPlusOneMs = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_known WHERE conversation_id = ?", arguments: [convRow])
        }
        #expect(afterTwoDaysPlusOneMs == 0)

        // 2. EngineCountdownFacts with an unsampled clock never falls back to a skewed wall clock
        //    to filter or prune `countdown_known`; once sampled, retention runs in sampled server ms.
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let msgID = await sendCountdown(ana, "Ranked", seconds: 600, in: group)
        try await eventually("countdown arrives at Ben") {
            let items = await ben.engine.messages(conversationID: group, limit: 200).items
            return items.first { $0.id == msgID }?.countdown?.phase == .running
        }

        let groupID = try #require(ID16(uuidString: group))
        let anaID = try #require(ID16(uuidString: await ana.accountID))
        let msgClientID = try #require(ID16(uuidString: msgID))
        let activeKey = CountdownBody.key(conversation: groupID, sender: anaID, clientID: msgClientID)
        let benStore = try #require(await ben.engine.store)
        let createdAt = try #require(try await benStore.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT created_at FROM countdown_known WHERE sender_account = ? AND client_id = ?",
                arguments: [anaID.uuidString, msgClientID.bytes]
            ).map { UInt64(max(0, $0)) }
        })

        try await ben.engine.changeGroup(conversationID: group, change: .leave)

        // Unsampled clock with wall time 10 days ahead: snapshot and saveLocalState do not prune.
        let benClock = FakeClock(
            serverNowMs: createdAt,
            wallOffsetMs: 10 * Int64(MessagesRules.dayMs),
            sampled: false,
            bootSession: 1
        )
        let benFacts = EngineCountdownFacts(engine: ben.engine, clock: benClock)
        let unsampledSnap = await benFacts.snapshot()
        #expect(unsampledSnap.leftKeys.contains(activeKey))
        await benFacts.saveLocalState(CountdownLocalState(rem: .armed), for: activeKey, accountTag: unsampledSnap.signedInAccountTag)
        let countWhileUnsampled = try await benStore.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM countdown_known WHERE sender_account = ? AND client_id = ?",
                arguments: [anaID.uuidString, msgClientID.bytes]
            )
        }
        #expect(countWhileUnsampled == 1)

        // Once sampled: survives at createdAt + 1 day, pruned at createdAt + 2 days + 1 ms.
        benClock.sample()
        benClock.advanceServer(byMs: MessagesRules.dayMs)
        let oneDaySnap = await benFacts.snapshot()
        #expect(oneDaySnap.leftKeys.contains(activeKey))
        let countAtOneDay = try await benStore.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM countdown_known WHERE sender_account = ? AND client_id = ?",
                arguments: [anaID.uuidString, msgClientID.bytes]
            )
        }
        #expect(countAtOneDay == 1)

        benClock.advanceServer(byMs: MessagesRules.dayMs + 1)
        let expiredSnap = await benFacts.snapshot()
        #expect(!expiredSnap.leftKeys.contains(activeKey))
        let countAfterExpiry = try await benStore.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT count(*) FROM countdown_known WHERE sender_account = ? AND client_id = ?",
                arguments: [anaID.uuidString, msgClientID.bytes]
            )
        }
        #expect(countAfterExpiry == 0)

        for d in [ana, ben] { await d.engine.setActive(false) }
    }

    /// L2 r1 #8 & #13: `CountdownLocalStore.resetSeenDrainsForNewLaunch` normalizes prior-launch
    /// persisted `seen_drain` sightings to 0, and `SystemCountdownRecordStore.update` /
    /// `removeRecords(forAccountTag:)` serialize atomically on the actor so a stale revision check
    /// cannot resurrect records deleted by sign-out or overwrite a newer redaction.
    @Test func resetSeenDrainsAndSystemRecordStoreAtomicUpdateSerializeWithSignOut() async throws {
        // 1. Persisted seen_drain normalization for launch restart safety (#8).
        let store = try MessagesStore.inMemory()
        try await CountdownLocalStore.save(
            CountdownLocalState(seenCardIDs: ["push-1"], seenBoot: 1, seenDrainByCardID: ["push-1": 9]),
            for: "k1", accountTag: "acctA", in: store
        )
        let beforeReset = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)
        #expect(beforeReset["k1"]?.seenDrainByCardID["push-1"] == 9)
        try await CountdownLocalStore.resetSeenDrainsForNewLaunch(in: store)
        let afterReset = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)
        #expect(afterReset["k1"]?.seenDrainByCardID["push-1"] == 0)

        // 2. Atomic read-modify-write & sign-out deletion on SystemCountdownRecordStore (#13).
        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-rec-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appending(path: "countdowns.json")
        let recordStore = SystemCountdownRecordStore(url: fileURL)

        let baseRecord = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "k1", conversationID: "c1", messageID: "m1",
            words: .full, label: "Dinner", senderName: "Ana", startServerMs: 1_700_000_000_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: ["Ben"], isMine: false
        )
        let seeded = try await recordStore.update { rev, records -> Bool in
            rev += 1
            var rec = baseRecord
            rec.rev = rev
            records["k1"] = rec
            return true
        }
        #expect(seeded == true)
        let snap1 = await recordStore.readAll()
        #expect(snap1.revCounter == 1)
        #expect(snap1.records["k1"]?.label == "Dinner")

        // Sign-out deletion runs through the same actor and advances revCounter even as the file goes.
        let removed = try await recordStore.removeRecords(forAccountTag: "acctA")
        #expect(removed == true)
        let snapAfterSignOut = await recordStore.readAll()
        #expect(snapAfterSignOut.records.isEmpty)
        #expect(snapAfterSignOut.revCounter > snap1.revCounter)

        // A delayed tap that read snap1.revCounter (1) is rejected atomically and leaves no record.
        let staleWrite = try await recordStore.update { rev, records -> Bool in
            guard rev == snap1.revCounter else { return false }
            rev += 1
            var rec = baseRecord
            rec.rev = rev
            records["k1"] = rec
            return true
        }
        #expect(staleWrite == false)
        let finalSnap = await recordStore.readAll()
        #expect(finalSnap.records.isEmpty)
    }

    /// L2 r2 F3 (#4): an in-flight `CountdownAccountEffectsStore` save (`recordConsumed` /
    /// `recordGoneBoot`) or `EngineCountdownFacts.saveLocalState` started before Sign Out must be
    /// dropped if Sign Out completes before it commits — no history for that account may exist on
    /// disk afterwards.
    @Test func inFlightEffectsSaveAfterCompletedSignOutCreatesNoHistoryOnDisk() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f3-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storeDir = base.appending(path: "store", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let t0: UInt64 = 10_000_000
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: storeDir)
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: storeDir)

        // Subcase 1: direct `recordConsumed` & `recordGoneBoot` in flight when Sign Out completes.
        let (entered1, entered1Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        effectsStore.setBeforeRecordWriteHook {
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered1Cont.yield(releaseCont)
            for await _ in releaseStream { break }
        }

        let consumedTask = Task {
            await effectsStore.recordConsumed(key: "k-inflight-consumed", accountTag: "acctA", nowMs: t0)
        }
        let goneTask = Task {
            await effectsStore.recordGoneBoot(key: "k-inflight-gone", boot: 1, accountTag: "acctA", nowMs: t0)
        }

        var iter1 = entered1.makeAsyncIterator()
        let nextRelA = await iter1.next()
        let relA = try #require(nextRelA)
        let nextRelB = await iter1.next()
        let relB = try #require(nextRelB)
        entered1Cont.finish()
        effectsStore.setBeforeRecordWriteHook(nil)

        // Complete Sign Out while both saves are in flight.
        try await effectsStore.setSignOutOpen(for: "acctA")
        try await effectsStore.completeSignOut(for: "acctA")
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        // Let both in-flight saves finish; generation fence must drop both writes.
        relA.yield(); relA.finish()
        relB.yield(); relB.finish()
        await consumedTask.value
        await goneTask.value

        let hasAfterDirect = await effectsStore.hasEntry(for: "acctA")
        #expect(hasAfterDirect == false)
        let reloadedDirect = CountdownAccountEffectsStore(storeDirectory: storeDir)
        let entryAfterDirect = await reloadedDirect.entry(for: "acctA", nowMs: t0)
        #expect(entryAfterDirect.consumed.isEmpty && entryAfterDirect.goneBoot.isEmpty && !entryAfterDirect.signOutOpen)
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        // Subcase 2: `EngineCountdownFacts.saveLocalState` in flight between SQLite save and
        // `effectsStore` write when real `engine.signOut()` + `completeSignOut` finishes.
        let server = FakeServer()
        let benDir = base.appending(path: "ben", directoryHint: .isDirectory)
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ben = benPair.device
        let benEffectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: benDir)
        let benClock = FakeClock(serverNowMs: t0, sampled: true, bootSession: 1)
        let benFacts = EngineCountdownFacts(engine: ben.engine, clock: benClock)
        let snapBefore = await benFacts.snapshot()
        let benTag = try #require(snapBefore.signedInAccountTag)

        let (entered2, entered2Cont) = AsyncStream<AsyncStream<Void>.Continuation>.makeStream()
        benFacts.setBeforeEffectsStoreWriteHook {
            let (releaseStream, releaseCont) = AsyncStream<Void>.makeStream()
            entered2Cont.yield(releaseCont)
            entered2Cont.finish()
            for await _ in releaseStream { break }
        }

        let saveTask = Task {
            await benFacts.saveLocalState(
                CountdownLocalState(rem: .consumed, goneBoot: 1),
                for: "k-engine-inflight",
                accountTag: benTag,
                expectedGeneration: snapBefore.effectsGeneration
            )
        }
        var iter2 = entered2.makeAsyncIterator()
        let nextRel2 = await iter2.next()
        let rel2 = try #require(nextRel2)
        benFacts.setBeforeEffectsStoreWriteHook(nil)

        try await ben.engine.signOut()
        try await ben.engine.countdownEffectsStore.completeSignOut(for: benTag)
        #expect(!FileManager.default.fileExists(atPath: benEffectsURL.path))

        rel2.yield(); rel2.finish()
        await saveTask.value

        let hasBenAfter = await ben.engine.countdownEffectsStore.hasEntry(for: benTag)
        #expect(hasBenAfter == false)
        #expect(!FileManager.default.fileExists(atPath: benEffectsURL.path))
        let benReloaded = CountdownAccountEffectsStore(storeDirectory: benDir)
        let benEntry = await benReloaded.entry(for: benTag, nowMs: t0)
        #expect(benEntry.consumed.isEmpty && benEntry.goneBoot.isEmpty && !benEntry.signOutOpen)
        await ben.engine.setActive(false)
    }

    /// L2 r2 F4b (#5): `SystemCountdownRecordStore.removeRecordsForSignOut` propagates filesystem
    /// delete/write errors (never silently swallowing them) and deletes/verifies cleanly on retry.
    @Test func systemRecordStoreSignOutDeleteThrowsOnFailureAndSucceedsOnRetry() async throws {
        final class FaultToggle: @unchecked Sendable {
            private let lock = NSLock()
            var failRemove = true
            var failWrite = false
            func shouldFailRemove() -> Bool { lock.withLock { failRemove } }
            func shouldFailWrite() -> Bool { lock.withLock { failWrite } }
            func setFailRemove(_ v: Bool) { lock.withLock { failRemove = v } }
            func setFailWrite(_ v: Bool) { lock.withLock { failWrite = v } }
        }
        struct SimulatedIOError: Error {}

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f4b-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appending(path: "countdowns.json")
        let fault = FaultToggle()
        let store = SystemCountdownRecordStore(
            url: fileURL,
            writeFile: { data, url in
                if fault.shouldFailWrite() { throw SimulatedIOError() }
                try data.write(to: url, options: [.atomic])
            },
            removeFile: { url in
                if fault.shouldFailRemove() { throw SimulatedIOError() }
                try FileManager.default.removeItem(at: url)
            }
        )

        let recA = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "kA", conversationID: "c1", messageID: "m1",
            words: .full, label: "Dinner", senderName: "Ana", startServerMs: 1_700_000_000_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )
        let recB = CountdownRecordContent(
            rev: 2, accountTag: "acctB", key: "kB", conversationID: "c2", messageID: "m2",
            words: .full, label: "Lunch", senderName: "Ben", startServerMs: 1_700_000_000_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )
        try await store.write(revCounter: 2, records: ["kA": recA, "kB": recB])

        // Partial delete (keeping acctB) fails when writeFile fails and preserves disk file.
        fault.setFailWrite(true)
        var threwWrite = false
        do {
            try await store.removeRecordsForSignOut(signOutTag: "acctA", keepingAccountTag: nil)
        } catch let err as SystemCountdownRecordStore.SignOutDeleteError {
            threwWrite = (err == .writeFailed)
        }
        #expect(threwWrite == true)
        let afterFailedPartial = await store.readAll()
        #expect(afterFailedPartial.records.keys.sorted() == ["kA", "kB"])

        // Retry after write recovers: acctA gone, acctB preserved.
        fault.setFailWrite(false)
        try await store.removeRecordsForSignOut(signOutTag: "acctA", keepingAccountTag: nil)
        let afterPartialRetry = await store.readAll()
        #expect(afterPartialRetry.records.keys.sorted() == ["kB"])

        // Full file removal (wildcard sign-out while signed out) fails when removeFile fails.
        var threwDelete = false
        do {
            try await store.removeRecordsForSignOut(
                signOutTag: CountdownAccountEffectsStore.anyAccountSignOutTag, keepingAccountTag: nil
            )
        } catch let err as SystemCountdownRecordStore.SignOutDeleteError {
            threwDelete = (err == .deleteFailed)
        }
        #expect(threwDelete == true)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Retry after remove recovers: file is deleted and verified absent.
        fault.setFailRemove(false)
        try await store.removeRecordsForSignOut(
            signOutTag: CountdownAccountEffectsStore.anyAccountSignOutTag, keepingAccountTag: nil
        )
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    /// L2 r2 F5 (data loss): legacy consumed history (`<dir>.countdowns.json`) must NOT be deleted
    /// until the migrated data is durably written and read-back verified in `<dir>.countdown-effects.json`.
    /// When the new write fails (or reading legacy fails), the legacy file remains intact and a later
    /// retry migrates all history without loss; if Sign Out happens first, Ruling A erases it.
    @Test func legacyMigrationKeepsLegacyFileOnWriteFailureAndRetriesWithoutDataLoss() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "plain-cd-f5-\(UUID().uuidString)", directoryHint: .isDirectory)
        let storeDir = base.appending(path: "store", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let t0: UInt64 = 10_000_000
        let legacyURL = CountdownAccountEffectsStore.legacyTombstonesURL(forStoreDirectory: storeDir)
        let effectsURL = CountdownAccountEffectsStore.fileURL(forStoreDirectory: storeDir)
        let legacyJSON = """
            {"consumed":{"k_legacy_one":\(t0 + 120_000),"k_legacy_two":\(t0 + 240_000)}}
            """
        try Data(legacyJSON.utf8).write(to: legacyURL, options: .atomic)

        let sqlStore = try MessagesStore.open(directory: storeDir)
        defer { sqlStore.close() }
        let effectsStore = CountdownAccountEffectsStore(storeDirectory: storeDir)

        // 1. Force the new effects file write to fail: both `entry(for:)` and `recordConsumed`
        //    must keep `legacyURL` intact on disk so history is never lost.
        effectsStore.setFailWrites(true)
        let duringFailure = await effectsStore.entry(for: "acctA", nowMs: t0)
        #expect(duringFailure.consumed.keys.sorted() == ["k_legacy_one", "k_legacy_two"])
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        await effectsStore.recordConsumed(key: "k_new", accountTag: "acctA", nowMs: t0)
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        #expect(!FileManager.default.fileExists(atPath: effectsURL.path))

        // 2. Once writes succeed, a fresh store instance reads the surviving legacy file, durably
        //    writes and verifies `<dir>.countdown-effects.json`, and only then deletes `legacyURL`.
        let recoveredStore = CountdownAccountEffectsStore(storeDirectory: storeDir)
        let migrated = await recoveredStore.entry(for: "acctA", nowMs: t0)
        #expect(migrated.consumed.keys.sorted() == ["k_legacy_one", "k_legacy_two"])
        #expect(FileManager.default.fileExists(atPath: effectsURL.path))
        #expect(!FileManager.default.fileExists(atPath: legacyURL.path))

        // Re-reading from a third fresh instance proves history is durably stored in the new file.
        let verifiedStore = CountdownAccountEffectsStore(storeDirectory: storeDir)
        let verified = await verifiedStore.entry(for: "acctA", nowMs: t0)
        #expect(verified.consumed.keys.sorted() == ["k_legacy_one", "k_legacy_two"])

        // 3. Corrupt/unreadable legacy file is kept on read failure (never deleted blindly) and
        //    erased if Sign Out runs first per Lead Ruling A.
        let storeDir2 = base.appending(path: "store2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: storeDir2, withIntermediateDirectories: true)
        let sqlStore2 = try MessagesStore.open(directory: storeDir2)
        defer { sqlStore2.close() }
        let legacyURL2 = CountdownAccountEffectsStore.legacyTombstonesURL(forStoreDirectory: storeDir2)
        try Data("{not-valid-json".utf8).write(to: legacyURL2, options: .atomic)

        let store2 = CountdownAccountEffectsStore(storeDirectory: storeDir2)
        let badRead = await store2.entry(for: "acctA", nowMs: t0)
        #expect(badRead.consumed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: legacyURL2.path))

        // Sign-out before migration erases the legacy file along with everything else (Ruling A).
        try await store2.setSignOutOpen(for: "acctA")
        #expect(!FileManager.default.fileExists(atPath: legacyURL2.path))
        try await store2.completeSignOut(for: "acctA")
    }

    /// L2 r2 G4: `SystemCountdownRecordStore.write` and `update` report filesystem write and
    /// delete failures by throwing `WriteError` without advancing `revCounter`, and succeed once
    /// the filesystem recovers.
    @Test func systemRecordStoreWriteAndUpdateThrowOnFailureWithoutAdvancingRev() async throws {
        final class FaultToggle: @unchecked Sendable {
            private let lock = NSLock()
            var failWrite = true
            var failRemove = false
            func shouldFailWrite() -> Bool { lock.withLock { failWrite } }
            func shouldFailRemove() -> Bool { lock.withLock { failRemove } }
            func setFailWrite(_ v: Bool) { lock.withLock { failWrite = v } }
            func setFailRemove(_ v: Bool) { lock.withLock { failRemove = v } }
        }
        struct SimulatedIOError: Error {}

        let tempDir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-g4-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appending(path: "countdowns.json")
        let fault = FaultToggle()
        let store = SystemCountdownRecordStore(
            url: fileURL,
            writeFile: { data, url in
                if fault.shouldFailWrite() { throw SimulatedIOError() }
                try data.write(to: url, options: [.atomic])
            },
            removeFile: { url in
                if fault.shouldFailRemove() { throw SimulatedIOError() }
                try FileManager.default.removeItem(at: url)
            }
        )

        let rec = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "k1", conversationID: "c1", messageID: "m1",
            words: .full, label: "Dinner", senderName: "Ana", startServerMs: 1_700_000_000_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )

        // Failing `write` throws `.writeFailed` and does not advance `revCounter`.
        var threwWrite = false
        do {
            try await store.write(revCounter: 1, records: ["k1": rec])
        } catch let err as SystemCountdownRecordStore.WriteError {
            threwWrite = (err == .writeFailed)
        }
        #expect(threwWrite == true)
        let afterFailWrite = await store.readAll()
        #expect(afterFailWrite.revCounter == 0)
        #expect(afterFailWrite.records.isEmpty)

        // Failing `update` also throws `.writeFailed` and does not advance `revCounter`.
        var threwUpdate = false
        do {
            _ = try await store.update { rev, records -> Bool in
                rev += 1
                var stamped = rec
                stamped.rev = rev
                records["k1"] = stamped
                return true
            }
        } catch let err as SystemCountdownRecordStore.WriteError {
            threwUpdate = (err == .writeFailed)
        }
        #expect(threwUpdate == true)
        let afterFailUpdate = await store.readAll()
        #expect(afterFailUpdate.revCounter == 0)
        #expect(afterFailUpdate.records.isEmpty)

        // Recover writes: update succeeds and persists rev 1.
        fault.setFailWrite(false)
        let wrote = try await store.update { rev, records -> Bool in
            rev += 1
            var stamped = rec
            stamped.rev = rev
            records["k1"] = stamped
            return true
        }
        #expect(wrote == true)
        let afterSuccess = await store.readAll()
        #expect(afterSuccess.revCounter == 1)
        #expect(afterSuccess.records["k1"]?.label == "Dinner")

        // Failing empty-records removal throws `.deleteFailed` and preserves revCounter & file.
        fault.setFailRemove(true)
        var threwDelete = false
        do {
            try await store.write(revCounter: 2, records: [:])
        } catch let err as SystemCountdownRecordStore.WriteError {
            threwDelete = (err == .deleteFailed)
        }
        #expect(threwDelete == true)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        let afterFailDelete = await store.readAll()
        #expect(afterFailDelete.revCounter == 1)

        // Recover remove: empty write deletes file cleanly and advances revCounter.
        fault.setFailRemove(false)
        try await store.write(revCounter: 2, records: [:])
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        let afterDelete = await store.readAll()
        #expect(afterDelete.revCounter == 2)
        #expect(afterDelete.records.isEmpty)
    }

    /// L2 I1 #4: `SystemCountdownRecordStore` with a `nil` App Group container URL throws a
    /// distinct `WriteError.missingContainerURL` on write/update (without advancing `revCounter`)
    /// so `CountdownChoices.maxOpFailuresPerPass` and the defer-to-next-trigger rule apply and
    /// `CountdownEffectsRunner` reaches idle cleanly instead of spinning forever.
    @Test func nilAppGroupURLWriteFailsAndRunnerReachesIdle() async throws {
        let store = SystemCountdownRecordStore(url: nil)
        let nowMs: UInt64 = 10_000_000
        let rec = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "k1", conversationID: "c1", messageID: "m1",
            words: .full, label: "Dinner", senderName: "Ana", startServerMs: nowMs - 60_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )

        var threwDirectWrite = false
        do {
            try await store.write(revCounter: 1, records: ["k1": rec])
        } catch let err as SystemCountdownRecordStore.WriteError {
            threwDirectWrite = (err == .missingContainerURL)
        }
        #expect(threwDirectWrite == true)

        var threwDirectUpdate = false
        do {
            _ = try await store.update { rev, records -> Bool in
                rev += 1
                var stamped = rec
                stamped.rev = rev
                records["k1"] = stamped
                return true
            }
        } catch let err as SystemCountdownRecordStore.WriteError {
            threwDirectUpdate = (err == .missingContainerURL)
        }
        #expect(threwDirectUpdate == true)

        let afterDirect = await store.readAll()
        #expect(afterDirect.revCounter == 0)
        #expect(afterDirect.records.isEmpty)

        // Wire `CountdownEffectsRunner` over `SystemCountdownRecordStore(url: nil)`: after
        // `maxOpFailuresPerPass` failed writes, the runner defers the record write to the next
        // trigger and reaches idle cleanly while still arming the countdown's reminder.
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let activityKit = FakeActivityKit(clock: clock, recordStore: FakeRecordStore())
        let facts = FakeFactsSource(initial: CountdownFactsSnapshot(
            signedInAccountTag: "acctA", isForeground: true, drainsCompleted: 1
        ))
        facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m-k1", thread: "t1",
            title: "Ana", senderName: "Ana", senderAccountID: "s1", isGroup: false,
            label: "Dinner", seq: 1, startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000,
            state: .running, held: true, void: false, member: true, deleted: false,
            isMine: false, provisional: false, senderLeft: false, goingNames: [],
            effectiveAnswer: .going, selectionAnswer: .going,
            isHidden: false, isMuted: false, senderBlocked: false, isSuppressed: false,
            historyIncomplete: false
        ))
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: store,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )

        let reachedIdle = try await awaitBounded("runner reaches idle with nil App Group URL") {
            await runner.runPassAndWait()
        }
        guard reachedIdle != nil else {
            await runner.stop()
            return
        }

        let passesRun = await runner.passesRunCount
        let pendingAfterPass = notifications.pendingSnapshot()
        let cardsAfterPass = activityKit.liveSnapshot()
        let recordsAfterPass = await store.readAll()
        #expect(passesRun == 1)
        #expect(pendingAfterPass.count == 1)
        #expect(cardsAfterPass.isEmpty)
        #expect(recordsAfterPass.records.isEmpty)

        await runner.stop()
    }

    // MARK: 7. L3b Step 1: CountdownIntakeJournal, Per-Account lc, and record.lock

    @Test func intakeJournalPersistsEntriesTrimAndNextLcAcrossRelaunch() async throws {
        // Nil App Group directory must fail with `.missingContainerURL`, never falling back silently.
        let nilJournal = CountdownIntakeJournal(directory: nil)
        var nilAppendThrew = false
        do {
            _ = try await nilJournal.appendTap(
                accountTag: "acctA",
                key: "k1",
                answer: .going,
                momentServerMs: 1_000,
                tappedWallMs: 1_100
            )
        } catch let err as CountdownIntakeJournal.Failure {
            nilAppendThrew = (err == .missingContainerURL)
        }
        #expect(nilAppendThrew == true)

        var nilReadLcThrew = false
        do {
            _ = try await nilJournal.allocateReadLc(accountTag: "acctA")
        } catch let err as CountdownIntakeJournal.Failure {
            nilReadLcThrew = (err == .missingContainerURL)
        }
        #expect(nilReadLcThrew == true)

        var nilPeekThrew = false
        do {
            _ = try await nilJournal.peekNextLc(for: "acctA")
        } catch let err as CountdownIntakeJournal.Failure {
            nilPeekThrew = (err == .missingContainerURL)
        }
        #expect(nilPeekThrew == true)

        var nilMarkLostThrew = false
        do {
            try nilJournal.markAllTapsLostSync(for: "acctA")
        } catch let err as CountdownIntakeJournal.Failure {
            nilMarkLostThrew = (err == .missingContainerURL)
        }
        #expect(nilMarkLostThrew == true)

        var nilDropThrew = false
        do {
            try await nilJournal.dropAccountBucket(for: "acctA")
        } catch let err as CountdownIntakeJournal.Failure {
            nilDropThrew = (err == .missingContainerURL)
        }
        #expect(nilDropThrew == true)

        // Real directory: append taps, cuts, readLc, relaunch, trim/move-out, verify nextLc monotonic.
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let journal1 = CountdownIntakeJournal(directory: dir)
        let initialPeek = try await journal1.peekNextLc(for: "acctA")
        #expect(initialPeek == 1)
        let secondPeek = try await journal1.peekNextLc(for: "acctA")
        #expect(secondPeek == 1)

        let tap1 = try await journal1.appendTap(
            accountTag: "acctA",
            key: "k1",
            answer: .going,
            momentServerMs: 10_000,
            fromRow: false,
            unread: false,
            unreadTarget: nil,
            tappedWallMs: 10_100
        )
        let target = CountdownUnreadTarget(
            conversationServerID: "conv-1",
            targetClientID: "msg-1",
            targetSenderAccountID: "sender-1"
        )
        let tap2 = try await journal1.appendTap(
            accountTag: "acctA",
            key: "k2",
            answer: .out,
            momentServerMs: nil,
            fromRow: true,
            unread: true,
            unreadTarget: target,
            tappedWallMs: 10_200
        )
        let cut1 = try await journal1.appendCut(
            accountTag: "acctA",
            scope: .chat,
            key: nil,
            conversationServerID: "conv-1",
            senderAccountID: nil,
            provisionalWallMs: 10_300
        )
        let readLc = try await journal1.allocateReadLc(accountTag: "acctA")

        #expect(tap1.lc == 1)
        #expect(tap2.lc == 2)
        #expect(cut1.lc == 3)
        #expect(readLc == 4)

        // Fresh instance on the same directory simulates app relaunch.
        let journal2 = CountdownIntakeJournal(directory: dir)
        let snap2 = try await journal2.snapshot(for: "acctA")
        #expect(snap2.nextLc == 5)
        #expect(snap2.entries == [tap1, tap2, cut1])
        let head2 = try await journal2.headEntry(for: "acctA")
        #expect(head2 == tap1)

        // Trim single entry (idempotent) and move out remaining entries; nextLc never decreases.
        let removedFirst = try await journal2.removeEntry(accountTag: "acctA", lc: 1)
        #expect(removedFirst == true)
        let removedAgain = try await journal2.removeEntry(accountTag: "acctA", lc: 1)
        #expect(removedAgain == false)
        let movedOut = try await journal2.removeEntries(accountTag: "acctA", throughLc: 3)
        #expect(movedOut == [tap2, cut1])

        // Relaunch again: empty entries, nextLc still 5, next append gets 5.
        let journal3 = CountdownIntakeJournal(directory: dir)
        let entries3 = try await journal3.entries(for: "acctA")
        #expect(entries3.isEmpty)
        let peek3 = try await journal3.peekNextLc(for: "acctA")
        #expect(peek3 == 5)
        let tapAfterTrim = try await journal3.appendTap(
            accountTag: "acctA",
            key: "k3",
            answer: .late,
            momentServerMs: 20_000,
            tappedWallMs: 20_050
        )
        #expect(tapAfterTrim.lc == 5)
        let peekAfter = try await journal3.peekNextLc(for: "acctA")
        #expect(peekAfter == 6)
    }

    @Test func intakeJournalNextLcStrictlyIncreasingAcrossConcurrentInstances() async throws {
        final class PublishGate: @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
        }

        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-journal-conc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Two separate instances on the same directory simulate two processes contending via journal.lock.
        let instanceA = CountdownIntakeJournal(directory: dir)
        let instanceB = CountdownIntakeJournal(directory: dir)

        // 1. Deterministic cross-instance flock overlap check: pause instanceA inside journal.lock
        //    right before publishing lc == 1 while instanceB appends concurrently.
        let gate = PublishGate()
        instanceA.setBeforePublishHook {
            gate.entered.signal()
            _ = gate.release.wait(timeout: .now() + .seconds(5))
        }
        let firstTask = Task {
            try await instanceA.appendTap(
                accountTag: "acctA",
                key: "k-first",
                answer: .going,
                momentServerMs: 1_000,
                tappedWallMs: 1_000
            )
        }
        let entered = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let waitResult = gate.entered.wait(timeout: .now() + .seconds(5))
                cont.resume(returning: waitResult == .success)
            }
        }
        #expect(entered == true)
        let secondTask = Task {
            try await instanceB.appendTap(
                accountTag: "acctA",
                key: "k-second",
                answer: .late,
                momentServerMs: 2_000,
                tappedWallMs: 2_000
            )
        }
        try await Task.sleep(for: .milliseconds(40))
        gate.release.signal()
        let firstEntry = try await firstTask.value
        let secondEntry = try await secondTask.value
        instanceA.setBeforePublishHook(nil)
        #expect(firstEntry.lc == 1)
        #expect(secondEntry.lc == 2)

        // 2. High-contention concurrent burst across both instances (50 allocations -> lc 3...52).
        let burstLcs: [Int64] = try await withThrowingTaskGroup(of: [Int64].self) { group in
            group.addTask {
                var assigned: [Int64] = []
                for idx in 0..<25 {
                    if idx % 5 == 0 {
                        let lc = try await instanceA.allocateReadLc(accountTag: "acctA")
                        assigned.append(lc)
                    } else {
                        let entry = try await instanceA.appendTap(
                            accountTag: "acctA",
                            key: "kA-\(idx)",
                            answer: .going,
                            momentServerMs: UInt64(10_000 + idx),
                            tappedWallMs: UInt64(10_000 + idx)
                        )
                        assigned.append(entry.lc)
                    }
                }
                return assigned
            }
            group.addTask {
                var assigned: [Int64] = []
                for idx in 0..<25 {
                    if idx % 5 == 0 {
                        let lc = try await instanceB.allocateReadLc(accountTag: "acctA")
                        assigned.append(lc)
                    } else {
                        let entry = try await instanceB.appendTap(
                            accountTag: "acctA",
                            key: "kB-\(idx)",
                            answer: .late,
                            momentServerMs: UInt64(20_000 + idx),
                            tappedWallMs: UInt64(20_000 + idx)
                        )
                        assigned.append(entry.lc)
                    }
                }
                return assigned
            }
            var combined: [Int64] = []
            for try await batch in group {
                combined.append(contentsOf: batch)
            }
            return combined
        }

        let allLcs = [firstEntry.lc, secondEntry.lc] + burstLcs
        let uniqueCount = Set(allLcs).count
        let sortedLcs = allLcs.sorted()
        let expectedRange = Array(Int64(1)...Int64(52))
        #expect(allLcs.count == 52)
        #expect(uniqueCount == 52)
        #expect(sortedLcs == expectedRange)

        // Fresh instance sees all 42 persisted taps in strictly increasing lc order and nextLc == 53.
        let relaunched = CountdownIntakeJournal(directory: dir)
        let snap = try await relaunched.snapshot(for: "acctA")
        #expect(snap.nextLc == 53)
        #expect(snap.entries.count == 42)
        let persistedLcs = snap.entries.map { $0.lc }
        let persistedSorted = persistedLcs.sorted()
        #expect(persistedLcs == persistedSorted)
    }

    @Test func intakeJournalMarkLostAndDropBucketAreScopedToAccountAndSurviveRelaunch() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-journal-signout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let journal1 = CountdownIntakeJournal(directory: dir)
        let aTap1 = try await journal1.appendTap(
            accountTag: "acctA", key: "k1", answer: .going, momentServerMs: 1_000, tappedWallMs: 1_000
        )
        let aCut1 = try await journal1.appendCut(
            accountTag: "acctA", scope: .chat, conversationServerID: "c1", provisionalWallMs: 1_100
        )
        let aTap2 = try await journal1.appendTap(
            accountTag: "acctA", key: "k2", answer: .out, momentServerMs: 1_200, tappedWallMs: 1_200
        )
        let bTap1 = try await journal1.appendTap(
            accountTag: "acctB", key: "k1", answer: .late, momentServerMs: 2_000, tappedWallMs: 2_000
        )
        let bCut1 = try await journal1.appendCut(
            accountTag: "acctB", scope: .sender, senderAccountID: "s1", provisionalWallMs: 2_100
        )

        // Mark only acctA's pending taps lost; cuts and acctB must stay untouched across relaunch.
        try journal1.markAllTapsLostSync(for: "acctA")

        let journal2 = CountdownIntakeJournal(directory: dir)
        let entriesA = try await journal2.entries(for: "acctA")
        #expect(entriesA.count == 3)
        #expect(entriesA[0].lc == aTap1.lc && entriesA[0].lost == true)
        #expect(entriesA[1].lc == aCut1.lc && entriesA[1].lost == false)
        #expect(entriesA[2].lc == aTap2.lc && entriesA[2].lost == true)

        let entriesB = try await journal2.entries(for: "acctB")
        #expect(entriesB == [bTap1, bCut1])
        #expect(entriesB[0].lost == false)
        #expect(entriesB[1].lost == false)

        // Drop acctA's bucket; acctB stays intact across relaunch.
        try await journal2.dropAccountBucket(for: "acctA")
        let journal3 = CountdownIntakeJournal(directory: dir)
        let hasA = try await journal3.hasAccountBucket(for: "acctA")
        let hasB = try await journal3.hasAccountBucket(for: "acctB")
        #expect(hasA == false)
        #expect(hasB == true)
        let entriesAAfterDrop = try await journal3.entries(for: "acctA")
        #expect(entriesAAfterDrop.isEmpty)
        let snapBAfterDrop = try await journal3.snapshot(for: "acctB")
        #expect(snapBAfterDrop.nextLc == 3)
        #expect(snapBAfterDrop.entries == [bTap1, bCut1])

        // Dropping the last remaining bucket removes journal.json from disk (Ruling A).
        try await journal3.dropAccountBucket(for: "acctB")
        let journalFile = try #require(journal3.fileURL)
        #expect(!FileManager.default.fileExists(atPath: journalFile.path))

        // Wildcard sign-out marks and drops every account except keepingAccountTag.
        _ = try await journal3.appendTap(
            accountTag: "acctOld", key: "kOld", answer: .going, momentServerMs: 3_000, tappedWallMs: 3_000
        )
        _ = try await journal3.appendTap(
            accountTag: "acctKeep", key: "kKeep", answer: .late, momentServerMs: 3_100, tappedWallMs: 3_100
        )
        try journal3.markAllTapsLostSync(
            for: CountdownAccountEffectsStore.anyAccountSignOutTag,
            keepingAccountTag: "acctKeep"
        )
        let oldAfterWildcard = try await journal3.entries(for: "acctOld")
        let keepAfterWildcard = try await journal3.entries(for: "acctKeep")
        #expect(oldAfterWildcard.count == 1 && oldAfterWildcard[0].lost == true)
        #expect(keepAfterWildcard.count == 1 && keepAfterWildcard[0].lost == false)

        try await journal3.dropAccountBucket(
            for: CountdownAccountEffectsStore.anyAccountSignOutTag,
            keepingAccountTag: "acctKeep"
        )
        let hasOldAfterDrop = try await journal3.hasAccountBucket(for: "acctOld")
        let hasKeepAfterDrop = try await journal3.hasAccountBucket(for: "acctKeep")
        #expect(hasOldAfterDrop == false)
        #expect(hasKeepAfterDrop == true)
    }

    @Test func engineSignOutMarksJournalTapsLostBeforeErasureThenDropsBucketOnFinish() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "plain-cd-signout-journal-\(UUID().uuidString)")
        let storeDir = base.appending(path: "store")
        let journalDir = base.appending(path: "countdowns")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let server = FakeServer()
        let benPair = try await makePerson("ben", server: server, directory: storeDir)
        let ben = benPair.device
        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets))

        _ = try await journal.appendTap(
            accountTag: benTag, key: "k-ben", answer: .going, momentServerMs: 50_000, tappedWallMs: 50_000
        )
        _ = try await journal.appendTap(
            accountTag: "acctOther", key: "k-other", answer: .late, momentServerMs: 50_100, tappedWallMs: 50_100
        )

        final class PreEraseCheckBox: @unchecked Sendable {
            private let lock = NSLock()
            var sawBenTapLost = false
            var sawOtherTapUnmarked = false
            var ran = false

            func record(benLost: Bool, otherUnmarked: Bool) {
                lock.lock()
                defer { lock.unlock() }
                ran = true
                sawBenTapLost = benLost
                sawOtherTapUnmarked = otherUnmarked
            }

            func snapshot() -> (ran: Bool, benLost: Bool, otherUnmarked: Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (ran, sawBenTapLost, sawOtherTapUnmarked)
            }
        }

        let checkBox = PreEraseCheckBox()
        await ben.engine.setBeforeRemoveStoreFiles {
            let benEntries = (try? journal.snapshotSync(for: benTag).entries) ?? []
            let otherEntries = (try? journal.snapshotSync(for: "acctOther").entries) ?? []
            let benLost = benEntries.count == 1 && benEntries[0].lost == true
            let otherUnmarked = otherEntries.count == 1 && otherEntries[0].lost == false
            checkBox.record(benLost: benLost, otherUnmarked: otherUnmarked)
        }

        let nowMs = await ben.engine.serverNowMs
        let clock = FakeClock(serverNowMs: nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(
            engine: ben.engine,
            intakeJournal: journal,
            clock: clock,
            isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: CountdownEffectLock(),
            facts: facts,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        try await ben.engine.signOut()
        await runner.waitUntilIdle()

        let preErase = checkBox.snapshot()
        #expect(preErase.ran == true)
        #expect(preErase.benLost == true)
        #expect(preErase.otherUnmarked == true)

        let relaunchedJournal = CountdownIntakeJournal(directory: journalDir)
        let hasBenBucket = try await relaunchedJournal.hasAccountBucket(for: benTag)
        let hasOtherBucket = try await relaunchedJournal.hasAccountBucket(for: "acctOther")
        let otherEntriesAfter = try await relaunchedJournal.entries(for: "acctOther")
        #expect(hasBenBucket == false)
        #expect(hasOtherBucket == true)
        #expect(otherEntriesAfter.count == 1 && otherEntriesAfter[0].lost == false)

        await runner.stop()
        await ben.engine.setActive(false)
    }

    @Test func intakeJournalReadsDamagedFileStrictlyAndPreservesLcFloor() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-journal-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let journal1 = CountdownIntakeJournal(directory: dir)
        let e1 = try await journal1.appendTap(
            accountTag: "acctA", key: "k1", answer: .going, momentServerMs: 1_000, tappedWallMs: 1_000
        )
        let e2 = try await journal1.appendTap(
            accountTag: "acctA", key: "k2", answer: .late, momentServerMs: 2_000, tappedWallMs: 2_000
        )
        let e3 = try await journal1.appendTap(
            accountTag: "acctA", key: "k3", answer: .out, momentServerMs: 3_000, tappedWallMs: 3_000
        )
        #expect(e1.lc == 1 && e2.lc == 2 && e3.lc == 3)
        #expect(journal1.knownLcFloor(for: "acctA") == 4)

        // 1. Corrupt journal.json with unparseable bytes: both existing and fresh instances must
        //    throw `.corruptJournal` and NEVER silently reset nextLc to 1 or overwrite the file.
        let fileURL = try #require(journal1.fileURL)
        let garbage = Data("{damaged-journal-bytes".utf8)
        try garbage.write(to: fileURL, options: .atomic)

        let journal2 = CountdownIntakeJournal(directory: dir)
        for instance in [journal1, journal2] {
            var entriesCorrupt = false
            do {
                _ = try await instance.entries(for: "acctA")
            } catch let err as CountdownIntakeJournal.Failure {
                entriesCorrupt = (err == .corruptJournal)
            }
            #expect(entriesCorrupt == true)

            var appendCorrupt = false
            do {
                _ = try await instance.appendTap(
                    accountTag: "acctA", key: "k4", answer: .going, momentServerMs: 4_000, tappedWallMs: 4_000
                )
            } catch let err as CountdownIntakeJournal.Failure {
                appendCorrupt = (err == .corruptJournal)
            }
            #expect(appendCorrupt == true)

            var readLcCorrupt = false
            do {
                _ = try await instance.allocateReadLc(accountTag: "acctA")
            } catch let err as CountdownIntakeJournal.Failure {
                readLcCorrupt = (err == .corruptJournal)
            }
            #expect(readLcCorrupt == true)

            var markLostCorrupt = false
            do {
                try instance.markAllTapsLostSync(for: "acctA")
            } catch let err as CountdownIntakeJournal.Failure {
                markLostCorrupt = (err == .corruptJournal)
            }
            #expect(markLostCorrupt == true)
        }
        // Damaged file must not be silently replaced with an empty file, and lc floor stays 4.
        let onDiskAfterDamage = try Data(contentsOf: fileURL)
        #expect(onDiskAfterDamage == garbage)
        #expect(journal1.knownLcFloor(for: "acctA") == 4)

        // 2. Structurally damaged JSON (wrong version or nextLc <= entry.lc) also throws `.corruptJournal`.
        let wrongVersion = Data(#"{"version":99,"accounts":{}}"#.utf8)
        try wrongVersion.write(to: fileURL, options: .atomic)
        var versionCorrupt = false
        do {
            _ = try await journal2.peekNextLc(for: "acctA")
        } catch let err as CountdownIntakeJournal.Failure {
            versionCorrupt = (err == .corruptJournal)
        }
        #expect(versionCorrupt == true)

        let badCounter = Data(
            #"{"version":1,"accounts":{"acctA":{"nextLc":2,"entries":[{"lc":2,"kind":"cut","lost":false,"scope":"chat","provisionalWallMs":100}]}}}"#.utf8
        )
        try badCounter.write(to: fileURL, options: .atomic)
        var counterCorrupt = false
        do {
            _ = try await journal2.entries(for: "acctA")
        } catch let err as CountdownIntakeJournal.Failure {
            counterCorrupt = (err == .corruptJournal)
        }
        #expect(counterCorrupt == true)

        // 3. Even if journal.json is externally reverted to a lower nextLc (1) while journal1 is
        //    running, journal1 preserves its lc floor (4) and refuses to reuse lc 1..3.
        let rolledBack = Data(#"{"version":1,"accounts":{"acctA":{"nextLc":1,"entries":[]}}}"#.utf8)
        try rolledBack.write(to: fileURL, options: .atomic)
        let nextAfterRollback = try await journal1.allocateReadLc(accountTag: "acctA")
        #expect(nextAfterRollback == 4)
        let peekAfterFloor = try await journal2.peekNextLc(for: "acctA")
        #expect(peekAfterFloor == 5)
    }

    @Test func countdownLockOrderEnforcesEffectThenRecordThenJournal() async throws {
        final class LockEventCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [CountdownLockOrder.Event] = []

            func record(_ event: CountdownLockOrder.Event) {
                lock.lock()
                defer { lock.unlock() }
                events.append(event)
            }

            func clear() {
                lock.lock()
                defer { lock.unlock() }
                events.removeAll()
            }

            func snapshot() -> [CountdownLockOrder.Event] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }
        }

        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-lockorder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let recordsURL = dir.appending(path: "countdowns.json")
        let countdownsDir = CountdownIntakeJournal.directoryURL(fromRecordsFileURL: recordsURL)
        let locksDir = countdownsDir?.appending(path: "locks", directoryHint: .isDirectory)

        let effectLock = CountdownEffectLock(lockDirectory: locksDir)
        let recordStore = SystemCountdownRecordStore(url: recordsURL)
        let journal = CountdownIntakeJournal(directory: countdownsDir)

        let collector = LockEventCollector()
        CountdownLockOrder.setObserver { event in
            collector.record(event)
        }
        defer { CountdownLockOrder.setObserver(nil) }

        // 1. Valid global hierarchy: effect (1) -> record (2) -> journal (3).
        let sampleRecord = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "k1", conversationID: "c1", messageID: "m1",
            words: .full, label: "Squads", senderName: "Ana", startServerMs: 1_000_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )
        try await effectLock.withLock(key: "acctA:k1") {
            _ = try await recordStore.update { rev, records -> Int64 in
                rev += 1
                var updated = sampleRecord
                updated.rev = rev
                records["k1"] = updated
                let snap = try? journal.snapshotSync(for: "acctA")
                return snap?.nextLc ?? 0
            }
        }
        let validEvents = collector.snapshot()
        let validExpected: [CountdownLockOrder.Event] = [
            CountdownLockOrder.Event(level: .effect, kind: .acquire),
            CountdownLockOrder.Event(level: .record, kind: .acquire),
            CountdownLockOrder.Event(level: .journal, kind: .acquire),
            CountdownLockOrder.Event(level: .journal, kind: .release),
            CountdownLockOrder.Event(level: .record, kind: .release),
            CountdownLockOrder.Event(level: .effect, kind: .release),
        ]
        #expect(validEvents == validExpected)

        // 2. Journal operations are strict leaves: they only ever acquire and release `.journal`,
        //    never touching `.record` or `.effect` while holding `journal.lock`.
        collector.clear()
        let tap = try await journal.appendTap(
            accountTag: "acctA", key: "k1", answer: .going, momentServerMs: 10_000, tappedWallMs: 10_000
        )
        _ = try await journal.appendCut(
            accountTag: "acctA", scope: .chat, conversationServerID: "c1", provisionalWallMs: 10_100
        )
        _ = try await journal.allocateReadLc(accountTag: "acctA")
        _ = try await journal.removeEntry(accountTag: "acctA", lc: tap.lc)
        try journal.markAllTapsLostSync(for: "acctA")
        try await journal.dropAccountBucket(for: "acctA")

        let leafEvents = collector.snapshot()
        #expect(leafEvents.count == 12)
        var nonJournalSeen = false
        var leafViolationSeen = false
        for event in leafEvents {
            if event.level != .journal { nonJournalSeen = true }
            if case .violation = event.kind { leafViolationSeen = true }
        }
        #expect(nonJournalSeen == false)
        #expect(leafViolationSeen == false)

        // 3. Reverse-order acquisition (record while holding journal; effect while holding record)
        //    must be caught and reported as a lock-order violation.
        collector.clear()
        await CountdownLockOrder.$heldLevels.withValue([.journal]) {
            _ = await recordStore.readAll()
        }
        let reverseRecordEvents = collector.snapshot()
        let expectedReverseRecord = CountdownLockOrder.Event(level: .record, kind: .violation(held: .journal))
        #expect(reverseRecordEvents.contains(expectedReverseRecord))

        collector.clear()
        try await CountdownLockOrder.$heldLevels.withValue([.record]) {
            try await effectLock.withLock(key: "acctA:k2") { () }
        }
        let reverseEffectEvents = collector.snapshot()
        let expectedReverseEffect = CountdownLockOrder.Event(level: .effect, kind: .violation(held: .record))
        #expect(reverseEffectEvents.contains(expectedReverseEffect))
    }

    @Test func recordLockSerializesTwoConcurrentWriters() async throws {
        final class TraceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [String] = []

            func append(_ entry: String) {
                lock.lock()
                defer { lock.unlock() }
                entries.append(entry)
            }

            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return entries
            }
        }

        final class GateBox: @unchecked Sendable {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
        }

        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-recordlock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appending(path: "countdowns.json")
        let lockURL = try #require(SystemCountdownRecordStore.defaultLockURL(for: fileURL))
        let trace = TraceBox()
        let gate = GateBox()

        let store1 = SystemCountdownRecordStore(
            url: fileURL,
            writeFile: { data, url in
                trace.append("w1.start")
                gate.entered.signal()
                _ = gate.release.wait(timeout: .now() + .seconds(5))
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic])
                trace.append("w1.end")
            }
        )
        let store2 = SystemCountdownRecordStore(
            url: fileURL,
            readFile: { url in
                trace.append("w2.read")
                return try Data(contentsOf: url)
            },
            writeFile: { data, url in
                trace.append("w2.write")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic])
            }
        )

        let rec1 = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "k1", conversationID: "c1", messageID: "m1",
            words: .full, label: "First", senderName: "Ana", startServerMs: 1_700_000_000_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )
        let rec2 = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "k2", conversationID: "c2", messageID: "m2",
            words: .full, label: "Second", senderName: "Ben", startServerMs: 1_700_000_100_000,
            selection: .late, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )

        let writer1 = Task {
            try await store1.update { rev, records in
                rev += 1
                var stamped = rec1
                stamped.rev = rev
                records["k1"] = stamped
            }
        }

        // Wait until writer 1 holds record.lock and is paused inside its write hook.
        let enteredInTime = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let result = gate.entered.wait(timeout: .now() + .seconds(5))
                cont.resume(returning: result == .success)
            }
        }
        #expect(enteredInTime == true)

        // Start writer 2 on a second SystemCountdownRecordStore instance targeting the same file.
        let writer2 = Task {
            try await store2.update { rev, records in
                rev += 1
                var stamped = rec2
                stamped.rev = rev
                records["k2"] = stamped
            }
        }

        // While writer 1 holds record.lock, writer 2 must remain blocked before reading or writing.
        try await Task.sleep(for: .milliseconds(50))
        let midTrace = trace.snapshot()
        #expect(midTrace == ["w1.start"])

        // Release writer 1; writer 2 must then acquire record.lock, read k1, and persist both k1 and k2.
        gate.release.signal()
        try await writer1.value
        try await writer2.value

        let finalTrace = trace.snapshot()
        #expect(finalTrace == ["w1.start", "w1.end", "w2.read", "w2.write"])
        #expect(FileManager.default.fileExists(atPath: lockURL.path))

        let finalState = await store2.readAll()
        #expect(finalState.revCounter == 2)
        #expect(finalState.records["k1"]?.label == "First")
        #expect(finalState.records["k2"]?.label == "Second")
    }
}

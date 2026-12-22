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

        try MessagesStore.migrator.migrate(db, upTo: "m19.countdown-effects")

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
        try MessagesStore.migrator.migrate(fresh, upTo: "m19.countdown-effects")
        let migratedSchema = try schema(of: db)
        let freshSchema = try schema(of: fresh)
        #expect(migratedSchema == freshSchema)

        // Continuing to the latest migration lets CountdownLocalStore adopt backfilled rows cleanly.
        try MessagesStore.migrator.migrate(db)
        let loaded = try db.bootstrapRead { db in
            try CountdownLocalStore.readAll(accountTag: "acctA", in: db)
        }
        #expect(loaded["k_fired"]?.rem == .consumed)
        #expect(loaded["k_sched"]?.rem == .armed)
        #expect(loaded["k_sched"]?.remFireServerMs == 2_222_000)
        #expect(loaded["k_idle"]?.rem == CountdownRemState.none)
    }

    // MARK: 2. Local State Round Trip & Account Scoping

    @Test func localStateAndCardRowsRoundTripAndAreAccountScoped() async throws {
        let store = try MessagesStore.inMemory()

        let fullState = CountdownLocalState(
            rem: .arming(fireServerMs: 55_000),
            remFireServerMs: 60_000,
            remRedacted: true,
            verificationEndServerMs: 65_000,
            stopLc: 12,
            stopMark: true,
            stopRemoveOpen: true,
            stopEndOpen: ["card-1", "card-3"],
            nseMark: false,
            seenCardIDs: ["card-1", "card-2"],
            seenBoot: 42,
            seenLcByCardID: ["card-1": 0, "card-2": 7],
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
            seenLcByCardID: ["card-b": 3],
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

    private func makePerson(
        _ name: String,
        server: FakeServer,
        secrets: InMemorySecretStore = InMemorySecretStore(),
        directory: URL? = nil
    ) async throws -> (device: TestDevice, secrets: InMemorySecretStore) {
        let d = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets,
            directory: directory, sleep: CountdownEngineTests.fastSleep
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
        try await eventually("Ana and Ben see Ben going") {
            let anaItems = await ana.engine.messages(conversationID: group, limit: 200).items
            let anaAnswers = anaItems.first { $0.id == msgID }?.countdown?.answers ?? []
            let benItems = await ben.engine.messages(conversationID: group, limit: 200).items
            let benMyAnswer = benItems.first { $0.id == msgID }?.countdown?.myAnswer
            return anaAnswers.contains { $0.person.handle == "ben" && $0.answer == .going } && benMyAnswer == .going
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
        let benEffective = CountdownEffects.resolvedEffectiveAnswer(benFold)
        let benSelection = CountdownEffects.resolvedSelectionAnswer(benFold, benFacts.phoneContext(from: benSnap))
        #expect(benEffective == .going)
        #expect(benSelection == .going)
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

        // Journal drain validates through `CountdownOrder.drainDecision` and maps outcomes.
        let anaTag = try #require(anaSnap.signedInAccountTag)
        let senderEntryRaw = await anaFacts.appendJournalTap(
            accountTag: anaTag, key: key, answer: .going, momentServerMs: nowMs,
            fromRow: false, postEnd: false, unread: false, unreadTarget: nil,
            tappedWallMs: nowMs, preallocatedLc: nil
        )
        let senderEntry = try #require(senderEntryRaw)
        _ = await anaFacts.catchUpForTap(throughLc: senderEntry.lc)
        let senderAttempt = await anaFacts.drainJournalEntry(
            senderEntry, accountTag: anaTag, expectedOwnership: nil, hasOwnDeliveredRow: false
        )
        await anaFacts.removeJournalEntry(accountTag: anaTag, lc: senderEntry.lc)
        #expect(senderAttempt == .drained(affectedKey: key, answerAccepted: false, markRowAnsweredNothing: false, enqueuedOutbox: false))

        let cySnapBefore = await cyFacts.snapshot()
        let cyTag = try #require(cySnapBefore.signedInAccountTag)
        let cyEntryRaw = await cyFacts.appendJournalTap(
            accountTag: cyTag, key: key, answer: .going, momentServerMs: nowMs,
            fromRow: false, postEnd: false, unread: false, unreadTarget: nil,
            tappedWallMs: nowMs, preallocatedLc: nil
        )
        let cyEntry = try #require(cyEntryRaw)
        _ = await cyFacts.catchUpForTap(throughLc: cyEntry.lc)
        let cyAccepted = await cyFacts.drainJournalEntry(
            cyEntry, accountTag: cyTag, expectedOwnership: nil, hasOwnDeliveredRow: false
        )
        await cyFacts.removeJournalEntry(accountTag: cyTag, lc: cyEntry.lc)
        #expect(cyAccepted == .drained(affectedKey: key, answerAccepted: true, markRowAnsweredNothing: false, enqueuedOutbox: true))
        let cySnapAfterAnswer = await cyFacts.snapshot()
        let cyFoldAfterAnswer = try #require(cySnapAfterAnswer.foldsByKey[key])
        let cyEffectiveAfter = CountdownEffects.resolvedEffectiveAnswer(cyFoldAfterAnswer)
        #expect(cyEffectiveAfter == .going)

        // Late answer past end drains as ignored (`answerAccepted == false`).
        cyClock.advanceServer(byMs: 700_000)
        let cyLateMs = cyClock.sampledServerNowMs()
        let cyLateEntryRaw = await cyFacts.appendJournalTap(
            accountTag: cyTag, key: key, answer: .late, momentServerMs: cyLateMs,
            fromRow: false, postEnd: false, unread: false, unreadTarget: nil,
            tappedWallMs: cyClock.wallNowMs(), preallocatedLc: nil
        )
        let cyLateEntry = try #require(cyLateEntryRaw)
        _ = await cyFacts.catchUpForTap(throughLc: cyLateEntry.lc)
        let cyLate = await cyFacts.drainJournalEntry(
            cyLateEntry, accountTag: cyTag, expectedOwnership: nil, hasOwnDeliveredRow: false
        )
        await cyFacts.removeJournalEntry(accountTag: cyTag, lc: cyLateEntry.lc)
        #expect(cyLate == .drained(affectedKey: key, answerAccepted: false, markRowAnsweredNothing: false, enqueuedOutbox: false))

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

    /// L2 r1 #8 & #13 + L3b Step 3: persisted `seen_lc` card sightings stay durable across
    /// relaunch (no launch reset needed), and `SystemCountdownRecordStore.update` /
    /// `removeRecords(forAccountTag:)` serialize atomically on the actor so a stale revision check
    /// cannot resurrect records deleted by sign-out or overwrite a newer redaction.
    @Test func durableSeenLcAndSystemRecordStoreAtomicUpdateSerializeWithSignOut() async throws {
        // 1. Persisted `seen_lc` stays durable in `countdown_card_local` (#8, L3b step 3).
        let store = try MessagesStore.inMemory()
        try await CountdownLocalStore.save(
            CountdownLocalState(seenCardIDs: ["push-1"], seenBoot: 1, seenLcByCardID: ["push-1": 9]),
            for: "k1", accountTag: "acctA", in: store
        )
        let loaded = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)
        #expect(loaded["k1"]?.seenLcByCardID["push-1"] == 9)
        let rawSeenLc = try await store.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT seen_lc FROM countdown_card_local WHERE account_tag = 'acctA' AND key = 'k1' AND activity_id = 'push-1'"
            )
        }
        #expect(rawSeenLc == 9)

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
            signedInAccountTag: "acctA", isForeground: true, readLc: 0, fullReadLc: 0, nextLc: 1
        ))
        facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m-k1", thread: "t1",
            title: "Ana", senderName: "Ana", senderAccountID: "s1", isGroup: false,
            label: "Dinner", seq: 1, startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000,
            state: .running, held: true, void: false, member: true, deleted: false,
            isMine: false, provisional: false, senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false,
            historyIncomplete: false,
            orderState: .synthetic(
                held: true, state: .running, endServerMs: nowMs + 600_000,
                answer: .going, suppressed: false
            )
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
            try await nilJournal.markAllTapsLost(for: "acctA")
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
        var released = false
        defer {
            if !released {
                gate.release.signal()
            }
            instanceA.setBeforePublishHook(nil)
        }
        // debugFileAccessCount rises when instanceB opens journal.lock, just before its flock; the lc order asserted below holds whether or not B has reached flock yet.
        try await eventually("secondTask reaches journal.lock behind instanceA") {
            instanceB.debugFileAccessCount > 0
        }
        released = true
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
        try await journal1.markAllTapsLost(for: "acctA")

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
        try await journal3.markAllTapsLost(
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
        // Finish the initial attach replay and launch orphan sweep deterministically before
        // seeding `benTag` and the foreign `"acctOther"` bucket below; otherwise the delayed
        // attach replay can run the launch orphan sweep concurrently after seeding and drop
        // `"acctOther"` before `signOut()`'s pre-erasure hook runs.
        let initialDelivery = await ben.engine.countdownDeliveryTask
        await initialDelivery?.value
        await runner.handleLaunch()
        await runner.waitUntilIdle()

        // Seed both accounts' journal buckets after initial launch settle so the pre-erasure hook
        // deterministically observes `markAllTapsLostSync` scoping to `benTag` before sign-out's
        // orphan sweep drops foreign buckets.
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

        try await ben.engine.signOut()
        await runner.waitUntilIdle()

        let preErase = checkBox.snapshot()
        #expect(preErase.ran == true)
        #expect(preErase.benLost == true)
        #expect(preErase.otherUnmarked == true)

        // Step 4 orphan-bucket sweep: once signed out (`signedInAccountTag == nil`), the runner's
        // orphan sweep drops every bucket not belonging to the signed-in account (both `benTag`
        // and the foreign orphan `acctOther`). `preErase.otherUnmarked == true` already pinned
        // that pre-erasure `markAllTapsLostSync` only marked `benTag`.
        let relaunchedJournal = CountdownIntakeJournal(directory: journalDir)
        let hasBenBucket = try await relaunchedJournal.hasAccountBucket(for: benTag)
        let hasOtherBucket = try await relaunchedJournal.hasAccountBucket(for: "acctOther")
        #expect(hasBenBucket == false)
        #expect(hasOtherBucket == false)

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
                try await instance.markAllTapsLost(for: "acctA")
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
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-lockorder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let recordsURL = dir.appending(path: "countdowns.json")
        let countdownsDir = CountdownIntakeJournal.directoryURL(fromRecordsFileURL: recordsURL)
        let locksDir = countdownsDir?.appending(path: "locks", directoryHint: .isDirectory)

        let effectLock = CountdownEffectLock(lockDirectory: locksDir)
        let recordStore = SystemCountdownRecordStore(url: recordsURL)
        let journal = CountdownIntakeJournal(directory: countdownsDir)

        let collector = CountdownLockOrder.Recorder()
        try await CountdownLockOrder.$recorder.withValue(collector) {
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

    // MARK: L3b Step 3 — countdown-journal Migration, CountdownActionStore, G12 Retention & Selection

    @Test func m19ToCountdownJournalMigrationBackfillsAndMatchesFreshStore() throws {
        let db = try InMemoryDatabase(label: "Plain.Messages") { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try MessagesStore.migrator.migrate(db, upTo: "m19.countdown-effects")

        let authorAccount = ID16.random()
        let suppressedClient = Identifiers.makeClientID(nowMs: 100_000)
        let unsuppressedClient = Identifiers.makeClientID(nowMs: 100_001)
        let convServerID = ID16.random()
        let suppressedServerAt: Int64 = 5_000_000
        let expectedSuppressedKey = CountdownBody.key(
            conversation: convServerID, sender: authorAccount, clientID: suppressedClient
        )

        try db.bootstrapWrite { db in
            let author = try db.contactID(authorAccount, nowMs: 100_000)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 1, 0, 100000, 100000)",
                arguments: [convServerID.uuidString]
            )
            let convRow = db.lastInsertedRowID

            // Countdown #1: suppressed in m18/m19 -> backfills into `countdown_cut`.
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, 1, 1, 1, 4900000, ?, 0, 3, 'Suppressed')
                    """,
                arguments: [convRow, author, suppressedClient.bytes, suppressedServerAt]
            )
            let msg1 = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void)
                    VALUES (?, ?, ?, ?, 600, NULL, 0)
                    """,
                arguments: [msg1, convRow, authorAccount.uuidString, suppressedClient.bytes]
            )
            try db.execute(sql: "INSERT INTO countdown_suppressed (message_id) VALUES (?)", arguments: [msg1])

            // Countdown #2: not suppressed -> must NOT appear in `countdown_cut`.
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, 2, 2, 1, 4900000, 5000100, 0, 3, 'Active')
                    """,
                arguments: [convRow, author, unsuppressedClient.bytes]
            )
            let msg2 = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void)
                    VALUES (?, ?, ?, ?, 600, NULL, 0)
                    """,
                arguments: [msg2, convRow, authorAccount.uuidString, unsuppressedClient.bytes]
            )

            // `countdown_local`: stop_mark = 1 -> stop_lc = 0; stop_mark = 0 -> stop_lc = NULL.
            try db.execute(
                sql: "INSERT INTO countdown_local (account_tag, key, stop_mark) VALUES ('acctA', 'k_stopped', 1)"
            )
            try db.execute(
                sql: "INSERT INTO countdown_local (account_tag, key, stop_mark) VALUES ('acctA', 'k_running', 0)"
            )

            // `countdown_card_local`: seen_drain = 7 -> seen_lc = 7; seen_drain = NULL -> seen_lc = NULL.
            try db.execute(
                sql: """
                    INSERT INTO countdown_card_local (account_tag, key, activity_id, seen, seen_drain)
                    VALUES ('acctA', 'k_card', 'card-1', 1, 7)
                    """
            )
            try db.execute(
                sql: """
                    INSERT INTO countdown_card_local (account_tag, key, activity_id, seen, seen_drain)
                    VALUES ('acctA', 'k_card', 'card-2', 1, NULL)
                    """
            )
        }

        try MessagesStore.migrator.migrate(db)

        let applied = try db.bootstrapRead { db in try MessagesStore.migrator.appliedMigrations(db) }
        let effectsIndex = try #require(applied.firstIndex(of: "m19.countdown-effects"))
        let journalIndex = try #require(applied.firstIndex(of: "countdown-journal"))
        #expect(journalIndex > effectsIndex)

        // Verify legacy `countdown_suppressed` table and triggers are dropped, and unread target
        // columns exist on `countdown_action`.
        let legacySuppressedObjects = try db.bootstrapRead { db in
            try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE name IN ('countdown_suppressed', 'countdown_suppress_left', 'countdown_suppress_blocked')"
            )
        }
        #expect(legacySuppressedObjects.isEmpty)
        let actionColumns = try db.bootstrapRead { db in
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info('countdown_action')")
        }
        #expect(actionColumns.contains("target_conversation_id"))
        #expect(actionColumns.contains("target_sender"))
        #expect(actionColumns.contains("target_client_id"))

        // 1. Backfill `countdown_suppressed` -> `countdown_cut`.
        let cutRows = try db.bootstrapRead { db in
            try Row.fetchAll(
                db,
                sql: "SELECT account_tag, key, cut_lc, provisional_at_ms, expires_at_ms FROM countdown_cut"
            ).map { row in
                (
                    accountTag: row["account_tag"] as String,
                    key: row["key"] as String,
                    cutLc: row["cut_lc"] as Int64,
                    provisionalAtMs: row["provisional_at_ms"] as Int64?,
                    expiresAtMs: row["expires_at_ms"] as Int64
                )
            }
        }
        #expect(cutRows.count == 1)
        let cut = try #require(cutRows.first)
        #expect(cut.accountTag == "")
        #expect(cut.key == expectedSuppressedKey)
        #expect(cut.cutLc == 0)
        #expect(cut.provisionalAtMs == nil)
        #expect(cut.expiresAtMs == suppressedServerAt + Int64(CountdownChoices.unreadAndCutRetentionMs))

        // Adopted by `CountdownActionStore.readCut` for a signed-in account.
        let adoptedCut = try db.bootstrapRead { db in
            try CountdownActionStore.readCut(accountTag: "acctA", key: expectedSuppressedKey, in: db)
        }
        #expect(adoptedCut?.cutLc == 0)

        // 2. Backfill `stop_mark = 1` -> `stop_lc = 0`.
        let stoppedLc = try db.bootstrapRead { db in
            try Int64.fetchOne(db, sql: "SELECT stop_lc FROM countdown_local WHERE account_tag = 'acctA' AND key = 'k_stopped'")
        }
        let runningLc = try db.bootstrapRead { db in
            try Int64.fetchOne(db, sql: "SELECT stop_lc FROM countdown_local WHERE account_tag = 'acctA' AND key = 'k_running'")
        }
        #expect(stoppedLc == 0)
        #expect(runningLc == nil)

        // 3. Backfill `seen_drain` -> `seen_lc`.
        let card1SeenLc = try db.bootstrapRead { db in
            try Int64.fetchOne(db, sql: "SELECT seen_lc FROM countdown_card_local WHERE account_tag = 'acctA' AND activity_id = 'card-1'")
        }
        let card2SeenLc = try db.bootstrapRead { db in
            try Int64.fetchOne(db, sql: "SELECT seen_lc FROM countdown_card_local WHERE account_tag = 'acctA' AND activity_id = 'card-2'")
        }
        #expect(card1SeenLc == 7)
        #expect(card2SeenLc == nil)

        // 4. Schema of migrated m19 -> countdown-journal matches a fresh store byte-for-byte.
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
        let migratedSchema = try schema(of: db)
        let freshSchema = try schema(of: fresh)
        #expect(migratedSchema == freshSchema)
    }

    @Test func actionCutMetaAndChatCutRoundTripAndAreAccountScoped() async throws {
        let store = try MessagesStore.inMemory()
        let baseMs: UInt64 = 10_000_000
        let endMs: UInt64 = baseMs + 600_000

        let c1 = Identifiers.makeClientID(nowMs: baseMs)
        let c2 = Identifiers.makeClientID(nowMs: baseMs + 1)
        let c3 = Identifiers.makeClientID(nowMs: baseMs + 2)
        let cB = Identifiers.makeClientID(nowMs: baseMs + 3)

        // Account A actions: queued with sampled moment, unread with nil moment (Q7 tapped_at_ms
        // stored separately and never returned as momentServerMs), and postEnd plain reaction.
        let a1 = CountdownActionRecord(
            lc: 1, key: "k1", clientID: c1.uuidString, value: .going,
            momentServerMs: baseMs + 100, sentState: .queued, postEnd: false, unread: false, fromRow: false
        )
        let a2 = CountdownActionRecord(
            lc: 2, key: "k1", clientID: c2.uuidString, value: .out,
            momentServerMs: nil, sentState: .queued, postEnd: false, unread: true, fromRow: true
        )
        let a3 = CountdownActionRecord(
            lc: 3, key: "k1", clientID: c3.uuidString, value: .none,
            momentServerMs: endMs + 50, sentState: .sent(seq: 42), postEnd: true, unread: false, fromRow: false
        )
        let b1 = CountdownActionRecord(
            lc: 1, key: "k1", clientID: cB.uuidString, value: .late,
            momentServerMs: baseMs + 200, sentState: .refused, postEnd: false, unread: false, fromRow: false
        )

        let r1 = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(accountTag: "acctA", action: a1, clientID: c1, tappedAtMs: baseMs + 100, heldEndServerMs: endMs),
            in: store
        )
        let r2 = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(accountTag: "acctA", action: a2, clientID: c2, tappedAtMs: baseMs + 999),
            in: store
        )
        let r3 = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(accountTag: "acctA", action: a3, clientID: c3, tappedAtMs: endMs + 50, heldEndServerMs: endMs),
            in: store
        )
        let rB = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(accountTag: "acctB", action: b1, clientID: cB, tappedAtMs: baseMs + 200, heldEndServerMs: endMs),
            in: store
        )
        #expect(r1.inserted == true && r2.inserted == true && r3.inserted == true && rB.inserted == true)

        let actionsA = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k1", from: store)
        let actionsB = try await CountdownActionStore.readActions(accountTag: "acctB", key: "k1", from: store)
        let actionsC = try await CountdownActionStore.readActions(accountTag: "acctC", key: "k1", from: store)
        #expect(actionsA == [a1, a2, a3])
        #expect(actionsB == [b1])
        #expect(actionsC.isEmpty)
        // Q7: `tapped_at_ms` is persisted for retention while `momentServerMs` stays `nil`.
        let storedA = try await store.read { db in
            try CountdownActionStore.readStoredActions(accountTag: "acctA", key: "k1", in: db)
        }
        #expect(storedA[1].action.momentServerMs == nil)
        #expect(storedA[1].tappedAtMs == baseMs + 999)

        // Cuts: `cut_lc = max`, `raiseProvisionalCutTime` raises time without changing `cut_lc`, account-scoped.
        let cutA1 = try await CountdownActionStore.upsertCut(
            accountTag: "acctA", key: "k1", cutLc: 5, provisionalAtMs: baseMs,
            expiresAtMs: CountdownActionStore.unreadAndCutExpiresAtMs(from: baseMs), in: store
        )
        #expect(cutA1.cutLc == 5 && cutA1.provisionalAtMs == baseMs)
        let cutALower = try await CountdownActionStore.upsertCut(
            accountTag: "acctA", key: "k1", cutLc: 2, provisionalAtMs: baseMs + 100,
            expiresAtMs: CountdownActionStore.unreadAndCutExpiresAtMs(from: baseMs + 100), in: store
        )
        #expect(cutALower.cutLc == 5)
        let cutARaised = try await CountdownActionStore.raiseProvisionalCutTime(
            accountTag: "acctA", key: "k1", provisionalAtMs: baseMs + 500,
            expiresAtMs: CountdownActionStore.unreadAndCutExpiresAtMs(from: baseMs + 500), in: store
        )
        #expect(cutARaised?.cutLc == 5)
        #expect(cutARaised?.provisionalAtMs == baseMs + 500)
        #expect(cutARaised?.expiresAtMs == CountdownActionStore.unreadAndCutExpiresAtMs(from: baseMs + 500))

        _ = try await CountdownActionStore.upsertCut(
            accountTag: "acctB", key: "k1", cutLc: 99, provisionalAtMs: nil,
            expiresAtMs: CountdownActionStore.unreadAndCutExpiresAtMs(from: baseMs), in: store
        )
        let readCutA = try await CountdownActionStore.readCut(accountTag: "acctA", key: "k1", from: store)
        let readCutB = try await CountdownActionStore.readCut(accountTag: "acctB", key: "k1", from: store)
        let readCutC = try await CountdownActionStore.readCut(accountTag: "acctC", key: "k1", from: store)
        #expect(readCutA?.cutLc == 5)
        #expect(readCutB?.cutLc == 99)
        #expect(readCutC == nil)

        // Meta watermarks are account-scoped.
        _ = try await CountdownActionStore.recordQueueReadCompletion(accountTag: "acctA", readLc: 10, reachedHead: true, in: store)
        _ = try await CountdownActionStore.recordQueueReadCompletion(accountTag: "acctB", readLc: 3, reachedHead: false, in: store)
        let metaA = try await CountdownActionStore.readMeta(accountTag: "acctA", from: store)
        let metaB = try await CountdownActionStore.readMeta(accountTag: "acctB", from: store)
        let metaC = try await CountdownActionStore.readMeta(accountTag: "acctC", from: store)
        #expect(metaA == CountdownAccountMeta(readLc: 10, fullReadLc: 10))
        #expect(metaB == CountdownAccountMeta(readLc: 3, fullReadLc: -1))
        #expect(metaC == CountdownAccountMeta(readLc: -1, fullReadLc: -1))

        // Chat leave counters (`countdown_chat_cut`) round-trip and stay account-scoped.
        let chatA1 = try await CountdownActionStore.recordChatLeaveSeen(accountTag: "acctA", conversationServerID: "conv-1", in: store)
        let chatA2 = try await CountdownActionStore.recordChatLeaveSeen(accountTag: "acctA", conversationServerID: "conv-1", in: store)
        _ = try await CountdownActionStore.recordChatLeaveSeen(accountTag: "acctB", conversationServerID: "conv-1", in: store)
        #expect(chatA1 == CountdownChatCutRecord(conversationServerID: "conv-1", leavesSeen: 1, leavesCut: 0))
        #expect(chatA2 == CountdownChatCutRecord(conversationServerID: "conv-1", leavesSeen: 2, leavesCut: 0))
        let advancedA = try await CountdownActionStore.advanceChatLeavesCut(accountTag: "acctA", conversationServerID: "conv-1", to: 1, in: store)
        #expect(advancedA == CountdownChatCutRecord(conversationServerID: "conv-1", leavesSeen: 2, leavesCut: 1))
        let pendingA = try await store.read { db in
            try CountdownActionStore.readPendingChatLeaveCuts(accountTag: "acctA", in: db)
        }
        let pendingB = try await store.read { db in
            try CountdownActionStore.readPendingChatLeaveCuts(accountTag: "acctB", in: db)
        }
        #expect(pendingA == [CountdownChatCutRecord(conversationServerID: "conv-1", leavesSeen: 2, leavesCut: 1)])
        #expect(pendingB == [CountdownChatCutRecord(conversationServerID: "conv-1", leavesSeen: 1, leavesCut: 0)])
        // Pruning acctA never touches acctB's rows.
        _ = try await CountdownActionStore.pruneExpired(
            accountTag: "acctA",
            nowMs: CountdownActionStore.unreadAndCutExpiresAtMs(from: baseMs + 500) + 1_000,
            in: store
        )
        let remainingBActions = try await CountdownActionStore.readActions(accountTag: "acctB", key: "k1", from: store)
        let remainingBCut = try await CountdownActionStore.readCut(accountTag: "acctB", key: "k1", from: store)
        #expect(remainingBActions == [b1])
        #expect(remainingBCut?.cutLc == 99)
    }

    @Test func drainInsertIsIdempotentOnReplayByLcAndClientID() async throws {
        let store = try MessagesStore.inMemory()
        let nowMs: UInt64 = 10_000_000
        let endMs: UInt64 = nowMs + 600_000
        let convServerID = ID16.random()
        let targetAuthor = ID16.random()
        let targetClient = Identifiers.makeClientID(nowMs: nowMs - 10_000)

        let convRow: Int64 = try await store.write { db in
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 1, 0, ?, ?)",
                arguments: [convServerID.uuidString, Int64(nowMs), Int64(nowMs)]
            )
            return db.lastInsertedRowID
        }

        let client1 = Identifiers.makeClientID(nowMs: nowMs)
        let client2 = Identifiers.makeClientID(nowMs: nowMs + 1)
        let body = BodyEncoder.reaction(
            target: targetClient, targetAuthor: targetAuthor,
            emoji: CountdownAnswer.going.emoji, remove: false, answer: .going
        )
        let outboxPayload = CountdownActionOutboxPayload(
            content: OutboxContent(body: body, envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone),
            conversationRow: convRow,
            messageID: nil,
            nowMs: nowMs
        )
        let action1 = CountdownActionRecord(
            lc: 7, key: "k-idem", clientID: client1.uuidString, value: .going,
            momentServerMs: nowMs, sentState: .queued, postEnd: false, unread: false, fromRow: false
        )

        // 1. Initial drain insert writes the action row and enqueues one outbox row atomically.
        let first = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA", action: action1, clientID: client1,
                tappedAtMs: nowMs, heldEndServerMs: endMs, outbox: outboxPayload
            ),
            in: store
        )
        #expect(first == CountdownDrainInsertResult(inserted: true, enqueuedOutbox: true))

        // 2. Exact replay (crash between SQLite commit and journal trim: same lc and same client_id)
        //    must be a complete no-op and never insert a second outbox row.
        let replayExact = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA", action: action1, clientID: client1,
                tappedAtMs: nowMs, heldEndServerMs: endMs, outbox: outboxPayload
            ),
            in: store
        )
        #expect(replayExact == CountdownDrainInsertResult(inserted: false, enqueuedOutbox: false))

        // 3. Replay with a different lc but the SAME client_id is rejected by `countdown_action_client`.
        var sameClientDifferentLc = action1
        sameClientDifferentLc.lc = 8
        let replaySameClient = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA", action: sameClientDifferentLc, clientID: client1,
                tappedAtMs: nowMs, heldEndServerMs: endMs, outbox: outboxPayload
            ),
            in: store
        )
        #expect(replaySameClient == CountdownDrainInsertResult(inserted: false, enqueuedOutbox: false))

        // 4. Replay with the SAME lc but a different client_id is rejected by PK `(account_tag, lc)`
        //    and MUST NOT enqueue a second outbox row with `client2`.
        var sameLcDifferentClient = action1
        sameLcDifferentClient.clientID = client2.uuidString
        let replaySameLc = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA", action: sameLcDifferentClient, clientID: client2,
                tappedAtMs: nowMs, heldEndServerMs: endMs, outbox: outboxPayload
            ),
            in: store
        )
        #expect(replaySameLc == CountdownDrainInsertResult(inserted: false, enqueuedOutbox: false))

        let actionCount = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_action WHERE account_tag = 'acctA'")
        }
        let outboxRows = try await store.read { db in
            try Row.fetchAll(db, sql: "SELECT client_id, countdown_action_lc FROM outbox").map { row in
                (client: ID16(blob: row["client_id"] as Data), lc: row["countdown_action_lc"] as Int64?)
            }
        }
        #expect(actionCount == 1)
        #expect(outboxRows.count == 1)
        #expect(outboxRows.first?.client == client1)
        #expect(outboxRows.first?.lc == 7)
    }

    @Test func promoteUnreadActionsRunsInLcOrderInOneTransaction() async throws {
        struct SimulatedOutboxFailure: Error {}

        let store = try MessagesStore.inMemory()
        let nowMs: UInt64 = 10_000_000
        let endMs: UInt64 = nowMs + 600_000
        let convServerID = ID16.random()
        let targetAuthor = ID16.random()
        let targetClient = Identifiers.makeClientID(nowMs: nowMs - 10_000)

        let convRow: Int64 = try await store.write { db in
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 1, 0, ?, ?)",
                arguments: [convServerID.uuidString, Int64(nowMs), Int64(nowMs)]
            )
            return db.lastInsertedRowID
        }

        // Insert unread taps OUT OF LC ORDER (10, 3, 7) to prove promotion sorts by lc ASC.
        let c10 = Identifiers.makeClientID(nowMs: nowMs + 10)
        let c3 = Identifiers.makeClientID(nowMs: nowMs + 3)
        let c7 = Identifiers.makeClientID(nowMs: nowMs + 7)
        for (lc, cid, ans) in [
            (Int64(10), c10, CountdownJournalAnswer.going),
            (Int64(3), c3, CountdownJournalAnswer.late),
            (Int64(7), c7, CountdownJournalAnswer.out),
        ] {
            let rec = CountdownActionRecord(
                lc: lc, key: "k-promo", clientID: cid.uuidString, value: ans,
                momentServerMs: nowMs, sentState: .queued, postEnd: false, unread: true, fromRow: false
            )
            let inserted = try await CountdownActionStore.drainInsert(
                CountdownDrainInsertRequest(accountTag: "acctA", action: rec, clientID: cid, tappedAtMs: nowMs),
                in: store
            )
            #expect(inserted == CountdownDrainInsertResult(inserted: true, enqueuedOutbox: false))
        }

        // 1. Failure mid-promotion rolls back the ENTIRE transaction (all rows stay unread, 0 outbox).
        var threwMidPromo = false
        do {
            _ = try await CountdownActionStore.promoteUnreadActions(
                accountTag: "acctA", key: "k-promo", answerable: true, heldEndServerMs: endMs, in: store
            ) { stored in
                if stored.action.lc == 7 { throw SimulatedOutboxFailure() }
                let body = BodyEncoder.reaction(
                    target: targetClient, targetAuthor: targetAuthor,
                    emoji: CountdownAnswer.going.emoji, remove: false, answer: .going
                )
                return CountdownActionOutboxPayload(
                    content: OutboxContent(body: body, envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone),
                    conversationRow: convRow, messageID: nil, nowMs: nowMs
                )
            }
        } catch is SimulatedOutboxFailure {
            threwMidPromo = true
        }
        #expect(threwMidPromo == true)
        let unreadAfterRollback = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM countdown_action WHERE account_tag = 'acctA' AND key = 'k-promo' AND unread = 1")
        }
        let outboxAfterRollback = try await store.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM outbox")
        }
        #expect(unreadAfterRollback == 3)
        #expect(outboxAfterRollback == 0)

        // 2. Successful promotion promotes & enqueues in strict ascending lc order [3, 7, 10] in one tx.
        let promoResult = try await CountdownActionStore.promoteUnreadActions(
            accountTag: "acctA", key: "k-promo", answerable: true, heldEndServerMs: endMs, in: store
        ) { stored in
            let ans = stored.action.value.countdownAnswer ?? .going
            let body = BodyEncoder.reaction(
                target: targetClient, targetAuthor: targetAuthor,
                emoji: ans.emoji, remove: false, answer: ans
            )
            return CountdownActionOutboxPayload(
                content: OutboxContent(body: body, envelopeClass: EnvelopeClass.message.rawValue, audience: .everyone),
                conversationRow: convRow, messageID: nil, nowMs: nowMs
            )
        }
        #expect(promoResult == CountdownPromotionResult(
            promotedLcs: [3, 7, 10], ignoredLcs: [], enqueuedLcs: [3, 7, 10], clearStop: false
        ))

        let outboxLcsInOrder = try await store.read { db in
            try Int64.fetchAll(db, sql: "SELECT countdown_action_lc FROM outbox ORDER BY id ASC")
        }
        #expect(outboxLcsInOrder == [3, 7, 10])
        let promotedStored = try await store.read { db in
            try CountdownActionStore.readStoredActions(accountTag: "acctA", key: "k-promo", in: db)
        }
        let expectedHeldDeadline = CountdownActionStore.heldExpiresAtMs(endServerMs: endMs)
        for item in promotedStored {
            #expect(item.action.unread == false)
            #expect(item.action.sentState == .queued)
            #expect(item.expiresAtMs == expectedHeldDeadline)
        }

        // 3. Unanswerable promotion marks actions `.ignored` (never `.refused`, Q2), enqueues 0
        //    outbox rows, and clears stop (`stop_lc`, `stop_mark`, `stop_remove_open`, `stop_end_open`)
        //    in lockstep (Q8).
        let cStop = Identifiers.makeClientID(nowMs: nowMs + 20)
        try await CountdownLocalStore.save(
            CountdownLocalState(
                stopLc: 20, stopMark: true, stopRemoveOpen: true, stopEndOpen: ["card-stop"]
            ),
            for: "k-unanswerable", accountTag: "acctA", in: store
        )
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA",
                action: CountdownActionRecord(
                    lc: 20, key: "k-unanswerable", clientID: cStop.uuidString, value: .out,
                    momentServerMs: nowMs, sentState: .queued, postEnd: false, unread: true, fromRow: false
                ),
                clientID: cStop,
                tappedAtMs: nowMs
            ),
            in: store
        )
        let unansResult = try await CountdownActionStore.promoteUnreadActions(
            accountTag: "acctA", key: "k-unanswerable", answerable: false, heldEndServerMs: endMs, in: store
        )
        #expect(unansResult == CountdownPromotionResult(
            promotedLcs: [20], ignoredLcs: [20], enqueuedLcs: [], clearStop: true
        ))
        let unansActions = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k-unanswerable", from: store)
        #expect(unansActions.count == 1)
        #expect(unansActions[0].unread == false)
        #expect(unansActions[0].sentState == .ignored)
        let localAfterClear = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)["k-unanswerable"]
        #expect(localAfterClear?.stopLc == nil)
        #expect(localAfterClear?.stopMark == false)
        #expect(localAfterClear?.stopRemoveOpen == false)
        #expect(localAfterClear?.stopEndOpen.isEmpty == true)
    }

    @Test func accountMetaWatermarksNeverFallAndTimeoutNeverRaisesFullReadLc() async throws {
        let store = try MessagesStore.inMemory()

        // Default before any read: (-1, -1).
        let initial = try await CountdownActionStore.readMeta(accountTag: "acctA", from: store)
        #expect(initial == CountdownAccountMeta(readLc: -1, fullReadLc: -1))

        // First read times out (reachedHead: false) -> raises read_lc only, full_read_lc stays -1.
        let afterFirstTimeout = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: "acctA", readLc: 3, reachedHead: false, in: store
        )
        #expect(afterFirstTimeout == CountdownAccountMeta(readLc: 3, fullReadLc: -1))

        // Full read to head at lc 5 -> raises both read_lc and full_read_lc to 5.
        let afterFull5 = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: "acctA", readLc: 5, reachedHead: true, in: store
        )
        #expect(afterFull5 == CountdownAccountMeta(readLc: 5, fullReadLc: 5))

        // Stale full read at lc 2 -> neither watermark falls.
        let afterStaleFull = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: "acctA", readLc: 2, reachedHead: true, in: store
        )
        #expect(afterStaleFull == CountdownAccountMeta(readLc: 5, fullReadLc: 5))

        // Timed-out read at lc 9 -> read_lc rises to 9, full_read_lc stays 5 (never raised by timeout).
        let afterTimeout9 = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: "acctA", readLc: 9, reachedHead: false, in: store
        )
        #expect(afterTimeout9 == CountdownAccountMeta(readLc: 9, fullReadLc: 5))

        // Stale timed-out read at lc 4 -> read_lc stays 9, full_read_lc stays 5.
        let afterStaleTimeout = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: "acctA", readLc: 4, reachedHead: false, in: store
        )
        #expect(afterStaleTimeout == CountdownAccountMeta(readLc: 9, fullReadLc: 5))

        // Full read at lc 12 -> both rise to 12.
        let afterFull12 = try await CountdownActionStore.recordQueueReadCompletion(
            accountTag: "acctA", readLc: 12, reachedHead: true, in: store
        )
        #expect(afterFull12 == CountdownAccountMeta(readLc: 12, fullReadLc: 12))
    }

    @Test func retentionG12PrunesAtExactDeadlineAndKeepsOneMsBefore() async throws {
        // Verify G12 constants match spec (1 day; 1 day + 4 h 30 min).
        #expect(CountdownChoices.heldRetentionMs == 86_400_000)
        #expect(CountdownChoices.unreadAndCutRetentionMs == 102_600_000)

        let store = try MessagesStore.inMemory()
        let t0: UInt64 = 10_000_000
        let endMs: UInt64 = t0 + 600_000
        let heldDeadline = endMs + CountdownChoices.heldRetentionMs
        let unreadAndCutDeadline = t0 + CountdownChoices.unreadAndCutRetentionMs

        let cUnread = Identifiers.makeClientID(nowMs: t0)
        let cHeldDone = Identifiers.makeClientID(nowMs: t0 + 1)
        let cHeldBusy1 = Identifiers.makeClientID(nowMs: t0 + 2)
        let cHeldBusy2 = Identifiers.makeClientID(nowMs: t0 + 3)

        // 1. Unread tap with owning stop_lc -> expires at t0 + 1 d 4 h 30 m.
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA",
                action: CountdownActionRecord(
                    lc: 1, key: "k-unread", clientID: cUnread.uuidString, value: .out,
                    momentServerMs: nil, sentState: .queued, postEnd: false, unread: true, fromRow: false
                ),
                clientID: cUnread,
                tappedAtMs: t0
            ),
            in: store
        )
        try await CountdownLocalStore.save(
            CountdownLocalState(stopLc: 1, stopMark: true, stopRemoveOpen: true, stopEndOpen: ["card-u"]),
            for: "k-unread", accountTag: "acctA", in: store
        )

        // 2. Suppression cut -> expires at t0 + 1 d 4 h 30 m.
        _ = try await CountdownActionStore.upsertCut(
            accountTag: "acctA", key: "k-cut", cutLc: 2, provisionalAtMs: t0,
            expiresAtMs: unreadAndCutDeadline, in: store
        )

        // 3. Held finished action -> expires at endMs + 1 d.
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA",
                action: CountdownActionRecord(
                    lc: 3, key: "k-held-done", clientID: cHeldDone.uuidString, value: .going,
                    momentServerMs: t0, sentState: .sent(seq: 11), postEnd: false, unread: false, fromRow: false
                ),
                clientID: cHeldDone,
                tappedAtMs: t0,
                heldEndServerMs: endMs
            ),
            in: store
        )

        // 4. Held key with one finished action AND one queued action -> kept past deadline until
        //    no action for that key is queued or inFlight.
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA",
                action: CountdownActionRecord(
                    lc: 4, key: "k-held-busy", clientID: cHeldBusy1.uuidString, value: .going,
                    momentServerMs: t0, sentState: .sent(seq: 12), postEnd: false, unread: false, fromRow: false
                ),
                clientID: cHeldBusy1,
                tappedAtMs: t0,
                heldEndServerMs: endMs
            ),
            in: store
        )
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: "acctA",
                action: CountdownActionRecord(
                    lc: 5, key: "k-held-busy", clientID: cHeldBusy2.uuidString, value: .late,
                    momentServerMs: t0 + 10, sentState: .queued, postEnd: false, unread: false, fromRow: false
                ),
                clientID: cHeldBusy2,
                tappedAtMs: t0 + 10,
                heldEndServerMs: endMs
            ),
            in: store
        )

        // Unsampled clock (nil) prunes nothing (G2).
        let unsampledSweep = try await CountdownActionStore.pruneExpired(accountTag: "acctA", nowMs: nil, in: store)
        #expect(unsampledSweep == CountdownRetentionResult())

        // 1 ms BEFORE held deadline: everything kept.
        let beforeHeld = try await CountdownActionStore.pruneExpired(
            accountTag: "acctA", nowMs: heldDeadline - 1, in: store
        )
        #expect(beforeHeld == CountdownRetentionResult())
        let doneBeforeHeld = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k-held-done", from: store)
        #expect(doneBeforeHeld.count == 1)

        // AT held deadline: k-held-done pruned; k-held-busy kept because lc 5 is queued.
        let atHeld = try await CountdownActionStore.pruneExpired(
            accountTag: "acctA", nowMs: heldDeadline, in: store
        )
        #expect(atHeld == CountdownRetentionResult(prunedUnreadActions: 0, prunedHeldActions: 1, prunedCuts: 0, clearedStops: 0))
        let doneAfterHeld = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k-held-done", from: store)
        let busyWhileQueued = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k-held-busy", from: store)
        #expect(doneAfterHeld.isEmpty)
        #expect(busyWhileQueued.count == 2)

        // Transitioning lc 5 to inFlight still protects k-held-busy; once sent, both rows prune.
        try await CountdownActionStore.updateSentState(accountTag: "acctA", lc: 5, sentState: .inFlight, in: store)
        let whileInFlight = try await CountdownActionStore.pruneExpired(accountTag: "acctA", nowMs: heldDeadline, in: store)
        #expect(whileInFlight.prunedHeldActions == 0)
        try await CountdownActionStore.updateSentState(accountTag: "acctA", lc: 5, sentState: .sent(seq: 13), in: store)
        let afterBusySent = try await CountdownActionStore.pruneExpired(accountTag: "acctA", nowMs: heldDeadline, in: store)
        #expect(afterBusySent.prunedHeldActions == 2)
        let busyAfterSent = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k-held-busy", from: store)
        #expect(busyAfterSent.isEmpty)

        // 1 ms BEFORE unread/cut deadline: both unread tap and cut kept, and stop stays active.
        let beforeUnread = try await CountdownActionStore.pruneExpired(
            accountTag: "acctA", nowMs: unreadAndCutDeadline - 1, in: store
        )
        #expect(beforeUnread == CountdownRetentionResult())
        let unreadBefore = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k-unread", from: store)
        let cutBefore = try await CountdownActionStore.readCut(accountTag: "acctA", key: "k-cut", from: store)
        let stopBefore = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)["k-unread"]
        #expect(unreadBefore.count == 1)
        #expect(cutBefore != nil)
        #expect(stopBefore?.stopLc == 1 && stopBefore?.stopMark == true)

        // AT unread/cut deadline: both pruned and orphaned stop_lc/stop_mark cleared in lockstep.
        let atUnread = try await CountdownActionStore.pruneExpired(
            accountTag: "acctA", nowMs: unreadAndCutDeadline, in: store
        )
        #expect(atUnread == CountdownRetentionResult(prunedUnreadActions: 1, prunedHeldActions: 0, prunedCuts: 1, clearedStops: 1))
        let unreadAfter = try await CountdownActionStore.readActions(accountTag: "acctA", key: "k-unread", from: store)
        let cutAfter = try await CountdownActionStore.readCut(accountTag: "acctA", key: "k-cut", from: store)
        let stopAfter = try await CountdownLocalStore.readAll(accountTag: "acctA", from: store)["k-unread"]
        #expect(unreadAfter.isEmpty)
        #expect(cutAfter == nil)
        #expect(stopAfter?.stopLc == nil && stopAfter?.stopMark == false && stopAfter?.stopRemoveOpen == false)
        #expect(stopAfter?.stopEndOpen.isEmpty == true)
    }

    @Test func authorDeviceRecordedOnReactionEventAndStopLcMarkStayInLockstep() async throws {
        // 1. Real engine: Q6 `author_device` is stored on `countdown_event` for both incoming
        //    reactions (`MessagesEngine+Apply.swift`) and settled own sends (`MessagesEngine+Outbox.swift`),
        //    plus parked reactions (`recordReactionEvent`).
        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let msgID = await sendCountdown(ana, "Dinner", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let items = await ben.engine.messages(conversationID: group, limit: 200).items
            return items.first { $0.id == msgID }?.countdown?.phase == .running
        }
        try await ben.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        try await eventually("Ana and Ben's self-copy receive Ben's reaction") {
            let anaItems = await ana.engine.messages(conversationID: group, limit: 200).items
            let benItems = await ben.engine.messages(conversationID: group, limit: 200).items
            let anaHas = anaItems.first { $0.id == msgID }?.countdown?.answers.first?.answer == .going
            let benHas = benItems.first { $0.id == msgID }?.countdown?.answers.first?.answer == .going
            return anaHas && benHas
        }

        let benDeviceID = await ben.engine.own?.device.uuidString
        let expectedBenDevice = try #require(benDeviceID)
        let anaStoreOpt = await ana.engine.store
        let anaStore = try #require(anaStoreOpt)
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)
        let anaRecordedDevices = try await anaStore.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT author_device FROM countdown_event WHERE kind = 3 AND author_device IS NOT NULL"
            )
        }
        let benRecordedDevices = try await benStore.read { db in
            try String.fetchAll(
                db,
                sql: "SELECT author_device FROM countdown_event WHERE kind = 3 AND author_device IS NOT NULL"
            )
        }
        #expect(anaRecordedDevices == [expectedBenDevice])
        #expect(benRecordedDevices == [expectedBenDevice])

        // Parked reaction before target arrives (`recordReactionEvent`) also records `author_device`.
        let parkedDevice = ID16.random()
        let parkedClient = Identifiers.makeClientID(nowMs: 1_000)
        let parkedReactor = ID16.random()
        let parkedTargetAuthor = ID16.random()
        let parkedTargetClient = Identifiers.makeClientID(nowMs: 900)
        let parkedBody = BodyEncoder.reaction(
            target: parkedTargetClient, targetAuthor: parkedTargetAuthor,
            emoji: CountdownAnswer.late.emoji, remove: false, answer: .late
        )
        try await benStore.write { db in
            try MessagesEngine.recordReactionEvent(
                parkedBody, emoji: CountdownAnswer.late.emoji, remove: false,
                conversationRow: 1, targetSender: parkedTargetAuthor, targetClient: parkedTargetClient,
                reactor: parkedReactor, client: parkedClient, seq: 99, at: 2_000,
                authorDevice: parkedDevice, in: db
            )
        }
        let parkedStoredDevice = try await benStore.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT author_device FROM countdown_event WHERE account = ? AND client_id = ?",
                arguments: [parkedReactor.uuidString, parkedClient.bytes]
            )
        }
        #expect(parkedStoredDevice == parkedDevice.uuidString)

        // 2. Q8 `stop_lc` and `stop_mark` lockstep in raw SQLite rows and `CountdownLocalState`.
        let memStore = try MessagesStore.inMemory()
        try await CountdownLocalStore.save(
            CountdownLocalState(stopLc: 42, stopMark: true, stopRemoveOpen: true, stopEndOpen: ["c1"]),
            for: "k-stop", accountTag: "acctA", in: memStore
        )
        let rawSet = try await memStore.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT stop_lc, stop_mark, stop_remove_open FROM countdown_local WHERE account_tag = 'acctA' AND key = 'k-stop'"
            ).map { (lc: $0["stop_lc"] as Int64?, mark: $0["stop_mark"] as Int64, removeOpen: $0["stop_remove_open"] as Int64) }
        }
        #expect(rawSet?.lc == 42 && rawSet?.mark == 1 && rawSet?.removeOpen == 1)

        try await memStore.write { db in
            try CountdownActionStore.clearStopInLockstep(accountTag: "acctA", key: "k-stop", in: db)
        }
        let rawCleared = try await memStore.read { db in
            try Row.fetchOne(
                db,
                sql: "SELECT stop_lc, stop_mark, stop_remove_open FROM countdown_local WHERE account_tag = 'acctA' AND key = 'k-stop'"
            ).map { (lc: $0["stop_lc"] as Int64?, mark: $0["stop_mark"] as Int64, removeOpen: $0["stop_remove_open"] as Int64) }
        }
        let cardStopEndCleared = try await memStore.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT stop_end_open FROM countdown_card_local WHERE account_tag = 'acctA' AND key = 'k-stop' AND activity_id = 'c1'"
            )
        }
        #expect(rawCleared?.lc == nil && rawCleared?.mark == 0 && rawCleared?.removeOpen == 0)
        #expect(cardStopEndCleared == 0)
        let loadedCleared = try await CountdownLocalStore.readAll(accountTag: "acctA", from: memStore)["k-stop"]
        #expect(loadedCleared?.stopLc == nil && loadedCleared?.stopMark == false)

        for d in [ana, ben] { await d.engine.setActive(false) }
    }

    @Test func countdownItemMyAnswerUsesCountdownOrderSelection() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-sel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benPair = try await makePerson("ben", server: server)
        let ana = anaPair.device, ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])
        let journal = CountdownIntakeJournal(directory: dir)
        await ben.engine.attachCountdownIntakeJournal(journal)

        let msgID = await sendCountdown(ana, "Board games", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let items = await ben.engine.messages(conversationID: group, limit: 200).items
            return items.first { $0.id == msgID }?.countdown?.phase == .running
        }
        let benItems0 = await ben.engine.messages(conversationID: group, limit: 200).items
        let cd0Opt = benItems0.first { $0.id == msgID }?.countdown
        let cd0 = try #require(cd0Opt)
        let key = cd0.key
        #expect(cd0.myAnswer == nil)

        // 1. Tap shows immediately while outbox is paused (pending `countdown_action`, no outbox overlay).
        await ben.engine.setActive(false)
        try await ben.engine.answerCountdown(.going, messageID: msgID, conversationID: group)
        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets))
        let actionsAfterTap = try await CountdownActionStore.readActions(accountTag: benTag, key: key, from: benStore.base)
        #expect(actionsAfterTap.count == 1 && actionsAfterTap[0].value == .going)

        let benItemsPending = await ben.engine.messages(conversationID: group, limit: 200).items
        let pendingAnswer = benItemsPending.first { $0.id == msgID }?.countdown?.myAnswer
        #expect(pendingAnswer == .going)

        // 2. Stays `.going` after send completes and echoes back into `countdown_event`.
        await ben.engine.setActive(true)
        try await eventually("Ana sees Ben's In answer") {
            let items = await ana.engine.messages(conversationID: group, limit: 200).items
            return items.first { $0.id == msgID }?.countdown?.answers.first?.answer == .going
        }
        let benItemsSent = await ben.engine.messages(conversationID: group, limit: 200).items
        let sentAnswer = benItemsSent.first { $0.id == msgID }?.countdown?.myAnswer
        #expect(sentAnswer == .going)

        // 3. Suppression cut (`cut_lc` above the landed action) hides `myAnswer` while running.
        let nowMs = await ben.engine.serverNowMs
        let cutLc = actionsAfterTap[0].lc + 5
        _ = try await CountdownActionStore.upsertCut(
            accountTag: benTag, key: key, cutLc: cutLc, provisionalAtMs: nil,
            expiresAtMs: CountdownActionStore.unreadAndCutExpiresAtMs(from: nowMs), in: benStore.base
        )
        let benItemsCut = await ben.engine.messages(conversationID: group, limit: 200).items
        let cutAnswer = benItemsCut.first { $0.id == msgID }?.countdown?.myAnswer
        #expect(cutAnswer == nil)

        // 4. An unsettled journal tap shows immediately on top of cut/actions via `CountdownOrder.selection`.
        let tapEntry = try await journal.appendTap(
            accountTag: benTag, key: key, answer: .late, momentServerMs: nowMs, tappedWallMs: nowMs
        )
        let benItemsJournal = await ben.engine.messages(conversationID: group, limit: 200).items
        let journalAnswer = benItemsJournal.first { $0.id == msgID }?.countdown?.myAnswer
        #expect(journalAnswer == .late)
        _ = try await journal.removeEntry(accountTag: benTag, lc: tapEntry.lc)

        // 5. Lifting the cut with a newer local In/Late action (`lc > cutLc`) restores `myAnswer`.
        let liftClient = Identifiers.makeClientID(nowMs: nowMs + 10)
        let liftLc = cutLc + 1
        _ = try await CountdownActionStore.drainInsert(
            CountdownDrainInsertRequest(
                accountTag: benTag,
                action: CountdownActionRecord(
                    lc: liftLc, key: key, clientID: liftClient.uuidString, value: .late,
                    momentServerMs: nowMs, sentState: .queued, postEnd: false, unread: false, fromRow: false
                ),
                clientID: liftClient,
                tappedAtMs: nowMs,
                heldEndServerMs: nowMs + 600_000
            ),
            in: benStore.base
        )
        let benItemsLifted = await ben.engine.messages(conversationID: group, limit: 200).items
        let liftedAnswer = benItemsLifted.first { $0.id == msgID }?.countdown?.myAnswer
        #expect(liftedAnswer == .late)

        for d in [ana, ben] { await d.engine.setActive(false) }
    }

    /// F9 pin (journal.lock): when another holder holds `journal.lock` via POSIX `flock`, both
    /// async and sync callers give up at the configured deadline with `.lockTimedOut` instead of
    /// hanging, and retry cleanly once the external holder releases the lock.
    @Test func f9_journalLockTimesOutAtDeadlineAndRetriesAfterRelease() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-f9-journal-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let journal = CountdownIntakeJournal(directory: dir)
        journal.setLockTimeoutMs(60)
        let lockURL = try #require(journal.lockURL)

        let holderFD = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(holderFD >= 0)
        var holderOpen = true
        defer {
            if holderOpen {
                _ = flock(holderFD, LOCK_UN)
                _ = close(holderFD)
            }
        }
        let locked = flock(holderFD, LOCK_EX | LOCK_NB) == 0
        try #require(locked)

        let asyncResultOpt = try await awaitBounded("F9 journal async appendTap times out boundedly", seconds: 3) { () async -> CountdownIntakeJournal.Failure? in
            do {
                _ = try await journal.appendTap(
                    accountTag: "acctA",
                    key: "k-f9",
                    answer: .going,
                    momentServerMs: 10_000_000,
                    tappedWallMs: 10_000_000
                )
                return nil
            } catch let failure as CountdownIntakeJournal.Failure {
                return failure
            } catch {
                return nil
            }
        }
        let asyncResultInner = try #require(asyncResultOpt)
        let asyncFailure = try #require(asyncResultInner)
        #expect(asyncFailure == CountdownIntakeJournal.Failure.lockTimedOut)

        let syncResultOpt = try await awaitBounded("F9 journal sync snapshotSync times out boundedly", seconds: 3) { () async -> CountdownIntakeJournal.Failure? in
            await Task.detached(priority: .utility) {
                do {
                    _ = try journal.snapshotSync(for: "acctA")
                    return nil
                } catch let failure as CountdownIntakeJournal.Failure {
                    return failure
                } catch {
                    return nil
                }
            }.value
        }
        let syncResultInner = try #require(syncResultOpt)
        let syncFailure = try #require(syncResultInner)
        #expect(syncFailure == CountdownIntakeJournal.Failure.lockTimedOut)

        let syncMarkLostOpt = try await awaitBounded("F9 journal sync markAllTapsLostSync times out immediately", seconds: 3) { () async -> CountdownIntakeJournal.Failure? in
            await Task.detached(priority: .utility) {
                do {
                    try journal.markAllTapsLostSync(for: "acctA")
                    return nil
                } catch let failure as CountdownIntakeJournal.Failure {
                    return failure
                } catch {
                    return nil
                }
            }.value
        }
        let syncMarkLostInner = try #require(syncMarkLostOpt)
        let syncMarkLostFailure = try #require(syncMarkLostInner)
        #expect(syncMarkLostFailure == CountdownIntakeJournal.Failure.lockTimedOut)

        // Release external holder and verify retry succeeds cleanly.
        _ = flock(holderFD, LOCK_UN)
        _ = close(holderFD)
        holderOpen = false

        let retried = try await journal.appendTap(
            accountTag: "acctA",
            key: "k-f9",
            answer: .going,
            momentServerMs: 10_000_000,
            tappedWallMs: 10_000_000
        )
        #expect(retried.lc == CountdownChoices.initialLc)
        let entries = try await journal.entries(for: "acctA")
        try #require(entries.count == 1)
        #expect(entries[0].lc == retried.lc)
    }

    /// F9 pin (record.lock): when another holder holds `record.lock` via POSIX `flock`,
    /// `SystemCountdownRecordStore` fails closed with `WriteError.lockTimedOut` (and `isUnlocked() == false`)
    /// at the deadline instead of hanging, and succeeds on retry once released.
    @Test func f9_recordLockTimesOutAtDeadlineAndRetriesAfterRelease() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-f9-record-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let recordsURL = dir.appending(path: "countdowns.json")
        let store = SystemCountdownRecordStore(url: recordsURL)
        await store.setLockTimeoutMs(60)
        let lockURL = try #require(store.lockURL)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let holderFD = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(holderFD >= 0)
        var holderOpen = true
        defer {
            if holderOpen {
                _ = flock(holderFD, LOCK_UN)
                _ = close(holderFD)
            }
        }
        let locked = flock(holderFD, LOCK_EX | LOCK_NB) == 0
        try #require(locked)

        let sample = CountdownRecordContent(
            rev: 1, accountTag: "acctA", key: "k-f9", conversationID: "c1", messageID: "m1",
            words: .full, label: "Sprint", senderName: "Ana", startServerMs: 10_000_000,
            selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: ["Ben"], isMine: false
        )
        let writeOutcomeOpt = try await awaitBounded("F9 record store write times out boundedly", seconds: 3) { () async -> SystemCountdownRecordStore.WriteError? in
            do {
                try await store.write(revCounter: 1, records: ["k-f9": sample])
                return nil
            } catch let err as SystemCountdownRecordStore.WriteError {
                return err
            } catch {
                return nil
            }
        }
        let writeOutcomeInner = try #require(writeOutcomeOpt)
        let writeError = try #require(writeOutcomeInner)
        #expect(writeError == SystemCountdownRecordStore.WriteError.lockTimedOut)

        let unlockedWhileContended = try await awaitBounded("F9 record store isUnlocked fails closed", seconds: 3) {
            await store.isUnlocked()
        }
        let unlockedFlag = try #require(unlockedWhileContended)
        #expect(unlockedFlag == false)

        // Release external holder and verify retry writes cleanly.
        _ = flock(holderFD, LOCK_UN)
        _ = close(holderFD)
        holderOpen = false

        try await store.write(revCounter: 1, records: ["k-f9": sample])
        let (_, recordsAfter) = await store.readAll()
        #expect(recordsAfter["k-f9"]?.label == "Sprint")
        let unlockedAfter = await store.isUnlocked()
        #expect(unlockedAfter == true)
    }

    /// F9 pin (`CountdownAccountEffectsStore` lock): when another holder holds the effects store's
    /// lock, waiters fail closed with `PersistenceError.lockTimedOut` (and `isSignOutOpenSync == true`)
    /// at the deadline instead of hanging, and succeed on retry once released.
    @Test func f9_effectsStoreLockTimesOutAtDeadlineAndRetriesAfterRelease() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-f9-effects-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = CountdownAccountEffectsStore(url: dir.appending(path: "effects.json"))
        store.setLockTimeoutMs(60)

        let (acquiredStream, acquiredCont) = AsyncStream<Void>.makeStream()
        let (doneStream, doneCont) = AsyncStream<Void>.makeStream()
        let releaseSem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            store.acquireLockForTesting()
            acquiredCont.yield()
            acquiredCont.finish()
            _ = releaseSem.wait(timeout: .now() + .seconds(5))
            store.releaseLockForTesting()
            doneCont.yield()
            doneCont.finish()
        }
        var released = false
        defer {
            if !released {
                releaseSem.signal()
            }
        }
        let gotLockOpt = try await awaitBounded("F9 effects store holder acquires lock", seconds: 3) { () async -> Bool in
            var iter = acquiredStream.makeAsyncIterator()
            let next = await iter.next()
            return next != nil
        }
        let gotLock = try #require(gotLockOpt)
        #expect(gotLock == true)

        let signOutOutcomeOpt = try await awaitBounded("F9 effects store openSignOutSync times out boundedly", seconds: 3) { () async -> CountdownAccountEffectsStore.PersistenceError? in
            await Task.detached(priority: .utility) {
                do {
                    try store.openSignOutSync(for: "acctA")
                    return nil
                } catch let err as CountdownAccountEffectsStore.PersistenceError {
                    return err
                } catch {
                    return nil
                }
            }.value
        }
        let signOutOutcomeInner = try #require(signOutOutcomeOpt)
        let signOutError = try #require(signOutOutcomeInner)
        #expect(signOutError == CountdownAccountEffectsStore.PersistenceError.lockTimedOut)

        let signOutCheckOpt = try await awaitBounded("F9 effects store isSignOutOpen fails closed", seconds: 3) {
            await store.isSignOutOpen(for: "acctA")
        }
        let signOutCheck = try #require(signOutCheckOpt)
        #expect(signOutCheck == true)

        releaseSem.signal()
        released = true
        let holderDoneOpt = try await awaitBounded("F9 effects store holder releases lock", seconds: 3) { () async -> Bool in
            var iter = doneStream.makeAsyncIterator()
            let next = await iter.next()
            return next != nil
        }
        let holderDone = try #require(holderDoneOpt)
        #expect(holderDone == true)

        try await store.setSignOutOpen(for: "acctA")
        let openTag = await store.openSignOutAccountTag(preferred: "acctA")
        #expect(openTag == "acctA")
    }

    /// Cooperative-pool non-starvation regression test: holds countdown locks off-pool (across
    /// `CountdownAccountEffectsStore`, `CountdownIntakeJournal`, and `SystemCountdownRecordStore`),
    /// starts strictly more concurrent waiters than the CPU count (at least 64) with a 5 s lock
    /// deadline, asserts that an unrelated trivial async task on the cooperative pool completes
    /// within 2 s while all waiters are blocked on the locks, and then releases each lock off-pool
    /// and asserts that every waiter finishes boundedly.
    @Test func f9_contendedCountdownLocksNeverStarveCooperativePool() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-pool-starvation-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let waiterCount = max(64, ProcessInfo.processInfo.activeProcessorCount * 4)
        let longDeadlineMs: UInt64 = 5_000

        // Part 1: CountdownAccountEffectsStore (many concurrent waiters across independent actors).
        do {
            struct SeededEffectsStore: Sendable {
                let store: CountdownAccountEffectsStore
                let expected: CountdownAccountEffectsEntry
            }
            let seedNowMs: UInt64 = 10_000_000
            let expectedUntilMs = seedNowMs + CountdownChoices.effectsRecordTTLMs
            var builtStores: [SeededEffectsStore] = []
            builtStores.reserveCapacity(waiterCount)
            for idx in 0..<waiterCount {
                let store = CountdownAccountEffectsStore(url: dir.appending(path: "effects-\(idx).json"))
                store.setLockTimeoutMs(longDeadlineMs)
                let seedKey = "k-pool-\(idx)"
                await store.recordConsumed(key: seedKey, accountTag: "acctA", nowMs: seedNowMs)
                let expected = CountdownAccountEffectsEntry(
                    signOutOpen: false,
                    consumed: [seedKey: expectedUntilMs],
                    goneBoot: [:]
                )
                builtStores.append(SeededEffectsStore(store: store, expected: expected))
            }
            let stores = builtStores

            let (acquiredStream, acquiredCont) = AsyncStream<Void>.makeStream()
            let (doneStream, doneCont) = AsyncStream<Void>.makeStream()
            let releaseSem = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                for item in stores {
                    item.store.acquireLockForTesting()
                }
                acquiredCont.yield()
                acquiredCont.finish()
                _ = releaseSem.wait(timeout: .now() + .seconds(15))
                for item in stores {
                    item.store.releaseLockForTesting()
                }
                doneCont.yield()
                doneCont.finish()
            }
            var released = false
            defer {
                if !released {
                    releaseSem.signal()
                }
            }

            let holderReadyOpt = try await awaitBounded("effects locks acquired off-pool", seconds: 3) { () async -> Bool in
                var iter = acquiredStream.makeAsyncIterator()
                let next = await iter.next()
                return next != nil
            }
            let holderReady = try #require(holderReadyOpt)
            #expect(holderReady == true)

            var builtTasks: [Task<Bool, Never>] = []
            builtTasks.reserveCapacity(waiterCount)
            for item in stores {
                let store = item.store
                let expected = item.expected
                builtTasks.append(Task {
                    let readEntry = await store.entry(for: "acctA", nowMs: seedNowMs)
                    return readEntry == expected
                })
            }
            let waiterTasks = builtTasks
            defer {
                for task in waiterTasks { task.cancel() }
            }

            let probeStart = ContinuousClock.now
            // Brief pause to let waiter tasks reach effects-store lock contention before probing (no per-instance waiter count exists).
            try await Task.sleep(for: .milliseconds(50))
            let probeResultOpt = try await awaitBounded("unrelated cooperative task while effects locks held", seconds: 2) {
                await Task.detached(priority: .userInitiated) { 40 + 2 }.value
            }
            let probeElapsed = ContinuousClock.now - probeStart
            let probeResult = try #require(probeResultOpt)
            #expect(probeResult == 42)
            #expect(probeElapsed < .seconds(2))

            releaseSem.signal()
            released = true
            let holderDoneOpt = try await awaitBounded("effects locks released off-pool", seconds: 3) { () async -> Bool in
                var iter = doneStream.makeAsyncIterator()
                let next = await iter.next()
                return next != nil
            }
            let holderDone = try #require(holderDoneOpt)
            #expect(holderDone == true)

            let completedOpt = try await awaitBounded("all effects store waiters finish after release", seconds: 5) { () async -> Int in
                var count = 0
                for task in waiterTasks {
                    let ok = await task.value
                    if ok { count += 1 }
                }
                return count
            }
            let completed = try #require(completedOpt)
            #expect(completed == waiterCount)
        }

        // Part 2: CountdownIntakeJournal (`journal.lock` held off-pool via POSIX `flock`).
        do {
            let journalDir = dir.appending(path: "journal", directoryHint: .isDirectory)
            let journal = CountdownIntakeJournal(directory: journalDir)
            journal.setLockTimeoutMs(longDeadlineMs)
            _ = try await journal.appendTap(
                accountTag: "acctA",
                key: "k-pool",
                answer: .going,
                momentServerMs: 10_000_000,
                tappedWallMs: 10_000_000
            )
            let lockURL = try #require(journal.lockURL)
            let lockPath = lockURL.path

            let (acquiredStream, acquiredCont) = AsyncStream<Bool>.makeStream()
            let (doneStream, doneCont) = AsyncStream<Void>.makeStream()
            let releaseSem = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    acquiredCont.yield(false)
                    acquiredCont.finish()
                    doneCont.yield()
                    doneCont.finish()
                    return
                }
                let locked = flock(fd, LOCK_EX | LOCK_NB) == 0
                acquiredCont.yield(locked)
                acquiredCont.finish()
                if locked {
                    _ = releaseSem.wait(timeout: .now() + .seconds(15))
                    _ = flock(fd, LOCK_UN)
                }
                _ = close(fd)
                doneCont.yield()
                doneCont.finish()
            }
            var released = false
            defer {
                if !released {
                    releaseSem.signal()
                }
            }

            let lockedOpt = try await awaitBounded("journal lock acquired off-pool", seconds: 3) { () async -> Bool in
                var iter = acquiredStream.makeAsyncIterator()
                let next = await iter.next()
                return next == true
            }
            let locked = try #require(lockedOpt)
            #expect(locked == true)

            var builtJournals: [CountdownIntakeJournal] = []
            builtJournals.reserveCapacity(waiterCount)
            for _ in 0..<waiterCount {
                let instance = CountdownIntakeJournal(directory: journalDir)
                instance.setLockTimeoutMs(longDeadlineMs)
                builtJournals.append(instance)
            }
            let journals = builtJournals

            var builtTasks: [Task<Int, Never>] = []
            builtTasks.reserveCapacity(waiterCount)
            for instance in journals {
                builtTasks.append(Task {
                    let snapshot = try? await instance.snapshot(for: "acctA")
                    return snapshot?.entries.count ?? -1
                })
            }
            let waiterTasks = builtTasks
            defer {
                for task in waiterTasks { task.cancel() }
            }

            let probeStart = ContinuousClock.now
            // Best-effort pause so waiters reach journal.lock before probing; no signal exists for a waiter blocked in flock, and a slow Mac only lets the probe pass sooner, never fail.
            try await Task.sleep(for: .milliseconds(50))
            let probeResultOpt = try await awaitBounded("unrelated cooperative task while journal lock held", seconds: 2) {
                await Task.detached(priority: .userInitiated) { 40 + 2 }.value
            }
            let probeElapsed = ContinuousClock.now - probeStart
            let probeResult = try #require(probeResultOpt)
            #expect(probeResult == 42)
            #expect(probeElapsed < .seconds(2))

            releaseSem.signal()
            released = true
            let holderDoneOpt = try await awaitBounded("journal lock released off-pool", seconds: 3) { () async -> Bool in
                var iter = doneStream.makeAsyncIterator()
                let next = await iter.next()
                return next != nil
            }
            let holderDone = try #require(holderDoneOpt)
            #expect(holderDone == true)

            let completedOpt = try await awaitBounded("all journal waiters finish after release", seconds: 5) { () async -> Int in
                var count = 0
                for task in waiterTasks {
                    let entriesCount = await task.value
                    if entriesCount == 1 { count += 1 }
                }
                return count
            }
            let completed = try #require(completedOpt)
            #expect(completed == waiterCount)
        }

        // Part 3: SystemCountdownRecordStore (`record.lock` held off-pool via POSIX `flock`).
        do {
            let recordsURL = dir.appending(path: "countdowns.json")
            let recordStore = SystemCountdownRecordStore(url: recordsURL)
            await recordStore.setLockTimeoutMs(longDeadlineMs)
            let sample = CountdownRecordContent(
                rev: 1, accountTag: "acctA", key: "k-pool", conversationID: "c1", messageID: "m1",
                words: .full, label: "Sprint", senderName: "Ana", startServerMs: 10_000_000,
                selection: .going, buttons: true, serverMinusWallMs: 0, goingNames: ["Ben"], isMine: false
            )
            try await recordStore.write(revCounter: 1, records: ["k-pool": sample])
            let lockURL = try #require(recordStore.lockURL)
            let lockPath = lockURL.path

            let (acquiredStream, acquiredCont) = AsyncStream<Bool>.makeStream()
            let (doneStream, doneCont) = AsyncStream<Void>.makeStream()
            let releaseSem = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
                guard fd >= 0 else {
                    acquiredCont.yield(false)
                    acquiredCont.finish()
                    doneCont.yield()
                    doneCont.finish()
                    return
                }
                let locked = flock(fd, LOCK_EX | LOCK_NB) == 0
                acquiredCont.yield(locked)
                acquiredCont.finish()
                if locked {
                    _ = releaseSem.wait(timeout: .now() + .seconds(15))
                    _ = flock(fd, LOCK_UN)
                }
                _ = close(fd)
                doneCont.yield()
                doneCont.finish()
            }
            var released = false
            defer {
                if !released {
                    releaseSem.signal()
                }
            }

            let lockedOpt = try await awaitBounded("record lock acquired off-pool", seconds: 3) { () async -> Bool in
                var iter = acquiredStream.makeAsyncIterator()
                let next = await iter.next()
                return next == true
            }
            let locked = try #require(lockedOpt)
            #expect(locked == true)

            var builtRecordStores: [SystemCountdownRecordStore] = []
            builtRecordStores.reserveCapacity(waiterCount)
            for _ in 0..<waiterCount {
                let instance = SystemCountdownRecordStore(url: recordsURL)
                await instance.setLockTimeoutMs(longDeadlineMs)
                builtRecordStores.append(instance)
            }
            let recordStores = builtRecordStores

            var builtTasks: [Task<Bool, Never>] = []
            builtTasks.reserveCapacity(waiterCount)
            for instance in recordStores {
                builtTasks.append(Task {
                    let (_, records) = await instance.readAll()
                    return records["k-pool"]?.label == "Sprint"
                })
            }
            let waiterTasks = builtTasks
            defer {
                for task in waiterTasks { task.cancel() }
            }

            let probeStart = ContinuousClock.now
            // Brief pause to let waiter tasks reach record.lock contention before probing (no per-instance waiter count exists).
            try await Task.sleep(for: .milliseconds(50))
            let probeResultOpt = try await awaitBounded("unrelated cooperative task while record lock held", seconds: 2) {
                await Task.detached(priority: .userInitiated) { 40 + 2 }.value
            }
            let probeElapsed = ContinuousClock.now - probeStart
            let probeResult = try #require(probeResultOpt)
            #expect(probeResult == 42)
            #expect(probeElapsed < .seconds(2))

            releaseSem.signal()
            released = true
            let holderDoneOpt = try await awaitBounded("record lock released off-pool", seconds: 3) { () async -> Bool in
                var iter = doneStream.makeAsyncIterator()
                let next = await iter.next()
                return next != nil
            }
            let holderDone = try #require(holderDoneOpt)
            #expect(holderDone == true)

            let completedOpt = try await awaitBounded("all record store waiters finish after release", seconds: 5) { () async -> Int in
                var count = 0
                for task in waiterTasks {
                    let ok = await task.value
                    if ok { count += 1 }
                }
                return count
            }
            let completed = try #require(completedOpt)
            #expect(completed == waiterCount)
        }
    }

    /// Main-thread proof: drives every `@MainActor` entry point that reaches countdown storage
    /// (`MessagesService.attachCountdownEffects`, UI `answerCountdown(_:to:)` for `.going` and `.out`,
    /// notification-by-ID `answerCountdown(_:messageID:conversationID:)`, `MessagesNotifications.respond(to:)`
    /// on iOS, and `MessagesService.signOut()`) against real `CountdownIntakeJournal`,
    /// `CountdownAccountEffectsStore`, `CountdownEffectLock`, and `SystemCountdownRecordStore`,
    /// proving via the DEBUG lock-acquire counter that zero lock acquires run on the main thread
    /// while all four lock types record nonzero acquires.
    @MainActor
    @Test func mainActorEntryPointsNeverAcquireCountdownLocksOnMainThread() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-main-thread-proof-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaPair = try await makePerson("ana", server: server)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        let locksDir = tempDir.appending(path: "locks", directoryHint: .isDirectory)
        let recordsURL = tempDir.appending(path: "countdowns.json")
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ana = anaPair.device
        let ben = benPair.device
        let group = try await makeGroup(of: ana, with: [ben])

        let msgID = await sendCountdown(ana, "Main thread check", seconds: 600, in: group)
        try await eventually("countdown reaches Ben") {
            let items = await ben.engine.messages(conversationID: group, limit: 200).items
            return items.first { $0.id == msgID }?.countdown?.phase == .running
        }

        let benItems = await ben.engine.messages(conversationID: group, limit: 200).items
        let msgItemOpt = benItems.first { $0.id == msgID }
        let msgItem = try #require(msgItemOpt)
        let cdKey = try #require(msgItem.countdown?.key)
        let baseNowMs = await ben.engine.serverNowMs

        let journal = CountdownIntakeJournal(directory: journalDir)
        await ben.engine.attachCountdownIntakeJournal(journal)
        let effectsStore = ben.engine.countdownEffectsStore
        let recordStore = SystemCountdownRecordStore(url: recordsURL)
        let effectLock = CountdownEffectLock(lockDirectory: locksDir)
        let clock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(
            engine: ben.engine,
            effectsStore: effectsStore,
            intakeJournal: journal,
            clock: clock,
            isForeground: { true }
        )
        let runner = CountdownEffectsRunner(
            notifications: notifications,
            activityKit: activityKit,
            recordStore: recordStore,
            clock: clock,
            lock: effectLock,
            facts: facts,
            scheduleBoundaryTimer: false
        )

        CountdownLockMainThreadCheck.reset()

        let service = MessagesService(backend: ben.engine)
        service.attachCountdownEffects(runner)
        try await eventually("runner attaches to engine") {
            let attached = await ben.engine.countdownEffects
            return attached === runner
        }

        // 1. UI answer path (.going) through @MainActor MessagesService.
        try await service.answerCountdown(.going, to: msgItem)
        let settledIn = try await awaitBounded("runner settles after UI In") {
            await runner.waitUntilSettled()
        }
        try #require(settledIn != nil)

        // 2. Notification-by-ID answer path (.late) through @MainActor MessagesService.
        try await service.answerCountdown(.late, messageID: msgID, conversationID: group)
        let settledLate = try await awaitBounded("runner settles after ID Late") {
            await runner.waitUntilSettled()
        }
        try #require(settledLate != nil)

        // 3. iOS notification action delegate path through @MainActor MessagesNotifications.
        #if os(iOS)
        let anaAccountStr = await ana.accountID
        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTagOpt = CountdownAccountTag.make(account: benAccountID, readingFrom: benPair.secrets)
        let benTag = try #require(benTagOpt)
        let delegate = MessagesNotifications(
            service: service,
            secrets: benPair.secrets,
            environment: nil,
            outbox: nil,
            registerForRemote: {},
            keepAlive: { {} },
            open: { _ in },
            effectsRunner: runner
        )
        let notifResponse = MessagesNotifications.ReceivedResponse(
            category: CountdownNotifications.category,
            conversation: group,
            thread: "",
            action: CountdownNotifications.answerIn,
            message: msgID,
            countdownKey: cdKey,
            senderAccountID: anaAccountStr,
            accountTag: benTag,
            identifier: "push-main-thread-proof-1"
        )
        let respondedOpt = try await awaitBounded("MessagesNotifications.respond completes") {
            await delegate.respond(to: notifResponse)
            await runner.waitUntilSettled()
        }
        try #require(respondedOpt != nil)
        #endif

        // 4. UI Can't fast path (.out) through @MainActor MessagesService.
        try await service.answerCountdown(.out, to: msgItem)
        let settledOut = try await awaitBounded("runner settles after UI Can't") {
            await runner.waitUntilSettled()
        }
        try #require(settledOut != nil)
        _ = cdKey

        // 5. @MainActor Sign Out path (drives synchronous markAllTapsLostSync + openSignOutSync on
        //    MessagesEngine plus async sign-out cleanup across journal, effects store, and record store).
        let signedOutOpt = try await awaitBounded("service.signOut completes") {
            try await service.signOut()
            await ben.engine.waitForCountdownSignOut()
            await runner.waitUntilIdle()
        }
        try #require(signedOutOpt != nil)

        let counts = CountdownLockMainThreadCheck.snapshot()
        #expect(counts.mainThreadAcquires == 0)
        #expect(counts.totalAcquires > 0)
        #expect(counts.intakeJournalAcquires > 0)
        #expect(counts.effectsStoreAcquires > 0)
        #expect(counts.effectLockAcquires > 0)
        #expect(counts.recordStoreAcquires > 0)

        await runner.stop()
        await ben.engine.setActive(false)
        await ana.engine.setActive(false)
    }

    /// F15 pin: upgrading an `m19.countdown-effects` database containing both an unsealed pending
    /// L2 countdown answer (`state = 1`) and a sealed pending L2 countdown answer (`state = 2` with
    /// stored `bundle` bytes) via the existing `"countdown-journal"` migration converts BOTH into
    /// `countdown_action` rows, links `outbox.countdown_action_lc`, preserves the sealed bundle,
    /// leaves non-countdown reactions unlinked, and subjects the migrated answers to the sampled-clock
    /// gate, `lc` dispatch ordering, selection, and expiry drop.
    @Test func f15_countdownJournalMigrationConvertsPendingAndSealedL2Answers() throws {
        let db = try InMemoryDatabase(label: "Plain.Messages") { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        try MessagesStore.migrator.migrate(db, upTo: "m19.countdown-effects")

        let convServerID = ID16.random()
        let senderAccount = ID16.random()
        let cdClient = Identifiers.makeClientID(nowMs: 5_000_000)
        let plainMsgClient = Identifiers.makeClientID(nowMs: 5_000_050)
        let cdKey = CountdownBody.key(conversation: convServerID, sender: senderAccount, clientID: cdClient)

        let unsealedClient = Identifiers.makeClientID(nowMs: 5_001_000)
        let sealedClient = Identifiers.makeClientID(nowMs: 5_002_000)
        let plainReactClient = Identifiers.makeClientID(nowMs: 5_003_000)
        let sealedBundleBytes = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03])

        let unsealedContent = try JSONEncoder().encode(OutboxContent(
            body: BodyEncoder.reaction(
                target: cdClient, targetAuthor: senderAccount,
                emoji: CountdownAnswer.going.emoji, remove: false, answer: .going
            ),
            envelopeClass: EnvelopeClass.message.rawValue,
            audience: .everyone,
            quietAccount: senderAccount.uuidString
        ))
        let sealedContent = try JSONEncoder().encode(OutboxContent(
            body: BodyEncoder.reaction(
                target: cdClient, targetAuthor: senderAccount,
                emoji: CountdownAnswer.late.emoji, remove: false, answer: .late
            ),
            envelopeClass: EnvelopeClass.message.rawValue,
            audience: .everyone,
            quietAccount: senderAccount.uuidString
        ))
        let plainReactContent = try JSONEncoder().encode(OutboxContent(
            body: BodyEncoder.reaction(
                target: plainMsgClient, targetAuthor: senderAccount,
                emoji: "❤️", remove: false
            ),
            envelopeClass: EnvelopeClass.message.rawValue,
            audience: .everyone,
            quietAccount: senderAccount.uuidString
        ))

        try db.bootstrapWrite { db in
            let author = try db.contactID(senderAccount, nowMs: 5_000_000)
            try db.execute(
                sql: "INSERT INTO conversation (server_id, kind, state, last_activity_at, created_at) VALUES (?, 1, 0, 5000000, 5000000)",
                arguments: [convServerID.uuidString]
            )
            let convRow = db.lastInsertedRowID

            // Running countdown message (600 s from 5_000_000 -> ends at 5_600_000).
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, 1, 1, 1, 5000000, 5000000, 0, 3, 'Upgrade fixture')
                    """,
                arguments: [convRow, author, cdClient.bytes]
            )
            let cdMsgRow = db.lastInsertedRowID
            try db.execute(
                sql: """
                    INSERT INTO countdown (message_id, conversation_id, sender_account, client_id, duration_s, line, void)
                    VALUES (?, ?, ?, ?, 600, NULL, 0)
                    """,
                arguments: [cdMsgRow, convRow, senderAccount.uuidString, cdClient.bytes]
            )

            // Non-countdown message for negative control.
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, body)
                    VALUES (?, ?, ?, 2, 2, 1, 5000050, 5000050, 0, 3, 'Plain chat')
                    """,
                arguments: [convRow, author, plainMsgClient.bytes]
            )
            let plainMsgRow = db.lastInsertedRowID

            // L2 pending outbox row #1: unsealed (state = 1, bundle = NULL) In answer.
            try db.execute(
                sql: """
                    INSERT INTO outbox (client_id, conversation_id, message_id, kind, content, state, created_at, next_attempt_at, bundle)
                    VALUES (?, ?, ?, 3, ?, 1, 5001000, 5001000, NULL)
                    """,
                arguments: [unsealedClient.bytes, convRow, cdMsgRow, unsealedContent]
            )
            // L2 pending outbox row #2: sealed (state = 2, bundle = sealedBundleBytes) Late answer.
            try db.execute(
                sql: """
                    INSERT INTO outbox (client_id, conversation_id, message_id, kind, content, state, created_at, next_attempt_at, bundle)
                    VALUES (?, ?, ?, 3, ?, 2, 5002000, 5002000, ?)
                    """,
                arguments: [sealedClient.bytes, convRow, cdMsgRow, sealedContent, sealedBundleBytes]
            )
            // Non-countdown reaction outbox row #3: must stay unlinked (`countdown_action_lc IS NULL`).
            try db.execute(
                sql: """
                    INSERT INTO outbox (client_id, conversation_id, message_id, kind, content, state, created_at, next_attempt_at, bundle)
                    VALUES (?, ?, ?, 3, ?, 1, 5003000, 5003000, NULL)
                    """,
                arguments: [plainReactClient.bytes, convRow, plainMsgRow, plainReactContent]
            )
        }

        // Run the existing `"countdown-journal"` migration (no new migration registered).
        try MessagesStore.migrator.migrate(db)
        let applied = try db.bootstrapRead { db in try MessagesStore.migrator.appliedMigrations(db) }
        let effectsIndex = try #require(applied.firstIndex(of: "m19.countdown-effects"))
        let journalIndex = try #require(applied.firstIndex(of: "countdown-journal"))
        #expect(journalIndex > effectsIndex)

        // 1. Both L2 pending countdown reactions converted to `countdown_action` in `outbox.id` order.
        let migratedActions = try db.bootstrapRead { db in
            try CountdownActionStore.readStoredActions(accountTag: "acctA", key: cdKey, in: db)
        }
        try #require(migratedActions.count == 2)
        #expect(migratedActions[0].action.lc == CountdownChoices.initialLc)
        #expect(migratedActions[0].clientID == unsealedClient)
        #expect(migratedActions[0].action.value == .going)
        #expect(migratedActions[0].action.sentState == .queued)
        #expect(migratedActions[0].action.momentServerMs == nil)
        #expect(migratedActions[0].action.unread == false)
        #expect(migratedActions[0].tappedAtMs == 5_001_000)

        #expect(migratedActions[1].action.lc == CountdownChoices.initialLc + 1)
        #expect(migratedActions[1].clientID == sealedClient)
        #expect(migratedActions[1].action.value == .late)
        #expect(migratedActions[1].action.sentState == .queued)
        #expect(migratedActions[1].action.momentServerMs == nil)
        #expect(migratedActions[1].action.unread == false)
        #expect(migratedActions[1].tappedAtMs == 5_002_000)

        // 2. `outbox.countdown_action_lc` linked for both countdown answers, sealed bundle preserved
        //    intact, and plain non-countdown reaction left unlinked.
        let outboxRows = try db.bootstrapRead { db in
            try Row.fetchAll(
                db,
                sql: "SELECT client_id, state, bundle, countdown_action_lc FROM outbox ORDER BY id ASC"
            ).map { row in
                (
                    client: ID16(blob: row["client_id"] as Data),
                    state: row["state"] as Int64,
                    bundle: row["bundle"] as Data?,
                    actionLc: row["countdown_action_lc"] as Int64?
                )
            }
        }
        try #require(outboxRows.count == 3)
        #expect(outboxRows[0].client == unsealedClient)
        #expect(outboxRows[0].state == StoredOutboxState.ready.rawValue)
        #expect(outboxRows[0].bundle == nil)
        #expect(outboxRows[0].actionLc == migratedActions[0].action.lc)

        #expect(outboxRows[1].client == sealedClient)
        #expect(outboxRows[1].state == StoredOutboxState.sealed.rawValue)
        #expect(outboxRows[1].bundle == sealedBundleBytes)
        #expect(outboxRows[1].actionLc == migratedActions[1].action.lc)

        #expect(outboxRows[2].client == plainReactClient)
        #expect(outboxRows[2].actionLc == nil)

        // 3. New delivery rules govern migrated answers: sampled-clock gate blocks unsampled dispatch,
        //    sampled dispatch picks ascending `lc` order (unsealed lc=1 before sealed lc=2), selection
        //    reflects latest pending answer (`.late`), and adoption transfers `account_tag = ''` cleanly.
        let activeForOutbox = try db.bootstrapRead { db in
            try CountdownActionStore.readActiveActionsForOutbox(accountTag: "acctA", in: db)
        }
        try #require(activeForOutbox.count == 2)
        let unsampledNext = CountdownOrder.nextDispatchableAction(actions: activeForOutbox, sampledServerNowMs: nil)
        let sampledNext = CountdownOrder.nextDispatchableAction(actions: activeForOutbox, sampledServerNowMs: 5_100_000)
        #expect(unsampledNext == nil)
        #expect(sampledNext?.lc == migratedActions[0].action.lc)

        let fold = CountdownOrderFold(held: true, state: .running, endServerMs: 5_600_000)
        let selected = CountdownOrder.selection(
            key: cdKey, journal: [], actions: activeForOutbox, cutLc: nil, fold: fold, serverNowMs: 5_100_000
        )
        #expect(selected.answer == .late)
        let pendingAnswer = try #require(activeForOutbox.first)
        let dropAfterEnd = CountdownOrder.shouldDropAtDispatch(
            action: pendingAnswer, fold: fold, sampledServerNowMs: 5_600_000
        )
        #expect(dropAfterEnd == true)

        let adoptedCount = try db.bootstrapWrite { db in
            try CountdownActionStore.adoptLegacyActions(to: "acctA", in: db)
        }
        #expect(adoptedCount == 2)
        let remainingLegacy = try db.bootstrapRead { db in
            try db.int("SELECT count(*) FROM countdown_action WHERE account_tag = ''") ?? -1
        }
        #expect(remainingLegacy == 0)
        let nextFloor = try db.bootstrapRead { db in
            try CountdownActionStore.durableNextLcFloor(accountTag: "acctA", in: db)
        }
        #expect(nextFloor > migratedActions[1].action.lc)
    }

    /// Delayed retirement pin (Finding 1): when `markCountdownTapsLostBestEffortSync` /
    /// `persistCountdownSignOutBestEffortSync` hits `.lockTimedOut` while `journal.lock` is held,
    /// and the same account is re-adopted and appends new taps during the backoff, letting the
    /// delayed retry run after the lock releases MUST mark the old session's taps lost while
    /// keeping the newer session's taps alive (both epoch-tagged and un-epoched taps).
    @Test func delayedRetirementRetryMarksOldTapsLostAndPreservesNewerSessionTaps() async throws {
        final class RetryGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var released = false
            private var enteredCont: CheckedContinuation<Void, Never>?
            private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

            func onRetry(retiringEpoch: Int, targetEpoch: Int, attempt: Int) async {
                if retiringEpoch == targetEpoch, attempt == 0 {
                    return
                }
                if retiringEpoch == targetEpoch, attempt == 1 {
                    let cont: CheckedContinuation<Void, Never>? = {
                        lock.lock(); defer { lock.unlock() }
                        entered = true
                        let existing = enteredCont
                        enteredCont = nil
                        return existing
                    }()
                    cont?.resume()
                }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let immediate: Bool = {
                        lock.lock(); defer { lock.unlock() }
                        if released { return true }
                        releaseWaiters.append(continuation)
                        return false
                    }()
                    if immediate { continuation.resume() }
                }
            }

            func waitUntilEnteredBackoff() async {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let immediate: Bool = {
                        lock.lock(); defer { lock.unlock() }
                        if entered { return true }
                        enteredCont = continuation
                        return false
                    }()
                    if immediate { continuation.resume() }
                }
            }

            func releaseRetries() {
                let waiters: [CheckedContinuation<Void, Never>] = {
                    lock.lock(); defer { lock.unlock() }
                    released = true
                    let all = releaseWaiters
                    releaseWaiters.removeAll()
                    return all
                }()
                for waiter in waiters { waiter.resume() }
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-retire-retry-\(UUID().uuidString)", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let journalDir = tempDir.appending(path: "journal", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: benDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let benPair = try await makePerson("ben", server: server, directory: benDir)
        let ben = benPair.device
        let journal = CountdownIntakeJournal(directory: journalDir)
        journal.setLockTimeoutMs(50)
        await ben.engine.attachCountdownIntakeJournal(journal)

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTagOpt = CountdownAccountTag.make(account: benAccountID, ensuringIn: benPair.secrets)
        let benTag = try #require(benTagOpt)
        let epoch1 = await ben.engine.currentBatchEpoch
        let oldTokenOpt = await ben.engine.token
        let oldToken = try #require(oldTokenOpt)

        // Seed both an ownership-fenced old tap and an un-epoched old tap under session 1.
        let oldTapOwned = try await journal.appendTap(
            accountTag: benTag,
            key: "k-old-owned",
            answer: .going,
            momentServerMs: 10_000,
            tappedWallMs: 10_000,
            ownership: CountdownIntakeJournal.OwnershipFence(accountTag: benTag, sessionEpoch: epoch1)
        )
        let oldTapUnowned = try await journal.appendTap(
            accountTag: benTag,
            key: "k-old-unowned",
            answer: .late,
            momentServerMs: 10_100,
            tappedWallMs: 10_100
        )

        // Hold `journal.lock` from a test holder to force a retirement lock timeout.
        let lockURL = try #require(journal.lockURL)
        let holderFD = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(holderFD >= 0)
        var holderOpen = true
        let gate = RetryGate()
        defer {
            gate.releaseRetries()
            if holderOpen {
                _ = flock(holderFD, LOCK_UN)
                _ = close(holderFD)
            }
            Task {
                await ben.engine.setOnCountdownTapRetirementRetry(nil)
                await ben.engine.setActive(false)
            }
        }
        let locked = flock(holderFD, LOCK_EX | LOCK_NB) == 0
        try #require(locked == true)

        await ben.engine.setOnCountdownTapRetirementRetry { retiringEpoch, attempt in
            await gate.onRetry(retiringEpoch: retiringEpoch, targetEpoch: epoch1, attempt: attempt)
        }

        // Trigger synchronous best-effort retirement while `journal.lock` is held.
        await ben.engine.handleSessionError(
            APIError.http(
                status: 401,
                code: "session_invalid",
                body: Data(#"{"reason":"device_removed"}"#.utf8),
                retryAfter: nil
            ),
            token: oldToken
        )

        let enteredBackoffOpt = try await awaitBounded("retirement retry enters backoff", seconds: 3) { () async -> Bool in
            await gate.waitUntilEnteredBackoff()
            return true
        }
        let enteredBackoff = try #require(enteredBackoffOpt)
        #expect(enteredBackoff == true)

        // Re-adopt the exact same account while the delayed retry is waiting in backoff.
        try await ben.engine.signInForDevelopment(name: "ben")
        let epoch2 = await ben.engine.currentBatchEpoch
        let readoptedAccount = await ben.engine.session?.accountID
        #expect(readoptedAccount == benAccountStr)
        #expect(epoch2 > epoch1)

        // Release the lock holder, append new taps for the re-adopted session during the backoff,
        // and then release the delayed retry to run against the journal.
        _ = flock(holderFD, LOCK_UN)
        _ = close(holderFD)
        holderOpen = false

        let newTapOwned = try await journal.appendTap(
            accountTag: benTag,
            key: "k-new-owned",
            answer: .going,
            momentServerMs: 20_000,
            tappedWallMs: 20_000,
            ownership: CountdownIntakeJournal.OwnershipFence(accountTag: benTag, sessionEpoch: epoch2)
        )
        let newTapUnowned = try await journal.appendTap(
            accountTag: benTag,
            key: "k-new-unowned",
            answer: .late,
            momentServerMs: 20_100,
            tappedWallMs: 20_100
        )

        gate.releaseRetries()

        try await eventually("delayed retirement retry marks old taps lost") {
            let entries = (try? await journal.entries(for: benTag)) ?? []
            guard entries.count == 4 else { return false }
            return entries[0].lost == true && entries[1].lost == true
        }

        let entriesAfterRetry = try await journal.entries(for: benTag)
        try #require(entriesAfterRetry.count == 4)
        let entry0 = entriesAfterRetry[0]
        let entry1 = entriesAfterRetry[1]
        let entry2 = entriesAfterRetry[2]
        let entry3 = entriesAfterRetry[3]
        #expect(entry0.lc == oldTapOwned.lc)
        #expect(entry0.lost == true)
        #expect(entry1.lc == oldTapUnowned.lc)
        #expect(entry1.lost == true)
        #expect(entry2.lc == newTapOwned.lc)
        #expect(entry2.lost == false)
        #expect(entry3.lc == newTapUnowned.lc)
        #expect(entry3.lost == false)

        // A stale retirement call without an explicit `throughLc` after re-adoption is a no-op
        // for the newer session's taps.
        try await journal.markAllTapsLost(for: benTag, retiringEpoch: epoch1)
        let entriesAfterStale = try await journal.entries(for: benTag)
        try #require(entriesAfterStale.count == 4)
        #expect(entriesAfterStale[2].lost == false)
        #expect(entriesAfterStale[3].lost == false)

        await ben.engine.setOnCountdownTapRetirementRetry(nil)
        await ben.engine.setActive(false)
    }
}

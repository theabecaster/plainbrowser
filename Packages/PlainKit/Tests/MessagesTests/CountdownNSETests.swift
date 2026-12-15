import BrowserCore
import Darwin
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// Tests for L3c step A: `CountdownNSEFiles` (verification records + removal marks) and Plain's
/// runner/facts integration (`nseMark` loading, pre-add verification write, extension rewrite,
/// post-add mark check, G12 sweep, and Sign Out cleanup).
@Suite(.serialized, .timeLimit(.minutes(1))) struct CountdownNSETests {
    private static let accountA = "acctA"
    private static let accountB = "acctB"
    private static let nowMs: UInt64 = 10_000_000

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-nse-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func sampleFold(
        key: String = "k1",
        conversationID: String = "conv-42",
        senderAccountID: String = "sender-7",
        seq: UInt64 = 19,
        endServerMs: UInt64 = nowMs + 600_000,
        answer: CountdownAnswer? = .going
    ) -> CountdownFoldSnapshot {
        CountdownFoldSnapshot(
            key: key,
            conversationID: conversationID,
            messageID: "m-\(key)",
            thread: "t1",
            title: "Ana",
            senderName: "Ana",
            senderAccountID: senderAccountID,
            isGroup: false,
            label: "Dinner",
            seq: seq,
            startServerMs: nowMs - 60_000,
            endServerMs: endServerMs,
            state: .running,
            held: true,
            void: false,
            member: true,
            deleted: false,
            isMine: false,
            provisional: false,
            senderLeft: false,
            goingNames: ["Leo"],
            isHidden: false,
            isMuted: false,
            senderBlocked: false,
            historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: endServerMs, answer: answer)
        )
    }

    private final class FailingVerificationNSEFiles: CountdownNSEFilesLike, @unchecked Sendable {
        enum FakeError: Error { case writeFailed }
        private let base: CountdownNSEFiles
        private let failFlag = Locked(true)

        init(base: CountdownNSEFiles) {
            self.base = base
        }

        var failWrites: Bool {
            get { failFlag.withLock { $0 } }
            set { failFlag.withLock { $0 = newValue } }
        }

        func writeVerification(_ record: CountdownVerificationRecord) throws {
            if failFlag.withLock({ $0 }) {
                throw FakeError.writeFailed
            }
            try base.writeVerification(record)
        }

        func readVerifications(accountTag: String) -> [CountdownVerificationRecord] {
            base.readVerifications(accountTag: accountTag)
        }

        func verification(accountTag: String, key: String) -> CountdownVerificationRecord? {
            base.verification(accountTag: accountTag, key: key)
        }

        func writeMark(accountTag: String, key: String) throws {
            try base.writeMark(accountTag: accountTag, key: key)
        }

        func hasMark(accountTag: String, key: String) -> Bool {
            base.hasMark(accountTag: accountTag, key: key)
        }

        func markedKeys(accountTag: String) -> Set<String> {
            base.markedKeys(accountTag: accountTag)
        }

        func delete(accountTag: String, key: String) {
            base.delete(accountTag: accountTag, key: key)
        }

        func deleteAll(accountTag: String) {
            base.deleteAll(accountTag: accountTag)
        }

        func deleteAll(exceptAccountTag: String?) {
            base.deleteAll(exceptAccountTag: exceptAccountTag)
        }

        func sweep(accountTag: String, keeping: Set<String>) {
            base.sweep(accountTag: accountTag, keeping: keeping)
        }
    }

    // MARK: (a) File Store Round-Trip, Corrupt/Unreadable Skipping, Unsafe Names

    @Test func fileStoreRoundTripsSkipsCorruptAndRejectsUnsafeNames() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = CountdownNSEFiles(directory: tempDir)

        let record1 = CountdownVerificationRecord(
            accountTag: Self.accountA,
            key: "key_One-1",
            conversationID: "c1",
            senderID: "s1",
            seq: 11,
            fireServerMs: 20_000,
            endServerMs: 25_000,
            serverMinusWallMs: -1_500
        )
        let record2 = CountdownVerificationRecord(
            accountTag: Self.accountB,
            key: "key_Two-2",
            conversationID: "c2",
            senderID: "s2",
            seq: 22,
            fireServerMs: 30_000,
            endServerMs: 35_000,
            serverMinusWallMs: 500
        )

        try await CountdownNSEFiles.offMainThrowing {
            try store.writeVerification(record1)
            try store.writeVerification(record2)
            try store.writeMark(accountTag: Self.accountA, key: "key_One-1")
            try store.writeMark(accountTag: Self.accountB, key: "key_Two-2")
        }

        let loaded1 = await CountdownNSEFiles.offMain {
            store.verification(accountTag: Self.accountA, key: "key_One-1")
        }
        let allA = await CountdownNSEFiles.offMain {
            store.readVerifications(accountTag: Self.accountA)
        }
        let hasMarkA = await CountdownNSEFiles.offMain {
            store.hasMark(accountTag: Self.accountA, key: "key_One-1")
        }
        let hasWrongMarkA = await CountdownNSEFiles.offMain {
            store.hasMark(accountTag: Self.accountA, key: "key_Two-2")
        }
        let markedA = await CountdownNSEFiles.offMain {
            store.markedKeys(accountTag: Self.accountA)
        }

        #expect(loaded1 == record1)
        #expect(allA == [record1])
        #expect(hasMarkA == true)
        #expect(hasWrongMarkA == false)
        #expect(markedA == Set(["key_One-1"]))

        // Atomic overwrite updates the verification record in place.
        var updated1 = record1
        updated1.endServerMs = 40_000
        updated1.serverMinusWallMs = 250
        try await CountdownNSEFiles.offMainThrowing {
            try store.writeVerification(updated1)
        }
        let reloaded1 = await CountdownNSEFiles.offMain {
            store.verification(accountTag: Self.accountA, key: "key_One-1")
        }
        #expect(reloaded1 == updated1)

        // Corrupt JSON, mismatched-identity JSON, and unreadable files are skipped cleanly.
        let verifyDir = tempDir.appending(path: "nse/verify", directoryHint: .isDirectory)
        let corruptURL = verifyDir.appending(path: "\(Self.accountA).kCorrupt.json")
        try Data("not-valid-json{".utf8).write(to: corruptURL)

        let mismatchedURL = verifyDir.appending(path: "\(Self.accountA).kMismatch.json")
        let mismatchedData = try JSONEncoder().encode(record2)
        try mismatchedData.write(to: mismatchedURL)

        let unreadableURL = verifyDir.appending(path: "\(Self.accountA).kUnreadable.json")
        let unreadableData = try JSONEncoder().encode(
            CountdownVerificationRecord(
                accountTag: Self.accountA,
                key: "kUnreadable",
                conversationID: "c9",
                senderID: "s9",
                seq: 9,
                fireServerMs: 1,
                endServerMs: 2,
                serverMinusWallMs: 0
            )
        )
        try unreadableData.write(to: unreadableURL)
        #expect(chmod(unreadableURL.path, 0) == 0)
        defer { _ = chmod(unreadableURL.path, 0o600) }

        let afterCorruptAllA = await CountdownNSEFiles.offMain {
            store.readVerifications(accountTag: Self.accountA)
        }
        let corruptDirect = await CountdownNSEFiles.offMain {
            store.verification(accountTag: Self.accountA, key: "kCorrupt")
        }
        let mismatchDirect = await CountdownNSEFiles.offMain {
            store.verification(accountTag: Self.accountA, key: "kMismatch")
        }
        let unreadableDirect = await CountdownNSEFiles.offMain {
            store.verification(accountTag: Self.accountA, key: "kUnreadable")
        }
        #expect(afterCorruptAllA == [updated1])
        #expect(corruptDirect == nil)
        #expect(mismatchDirect == nil)
        #expect(unreadableDirect == nil)

        // Unsafe accountTag / key names are rejected without writing files.
        let unsafeNames = [
            "",
            ".",
            "..",
            ".leadingDot",
            "a/b",
            "../escape",
            "a\\b",
            "a.b",
            "*",
            "has space",
            "nul\0byte",
            String(repeating: "x", count: CountdownChoices.nseMaxNameComponentBytes + 1),
        ]
        for bad in unsafeNames {
            let badTagRecord = CountdownVerificationRecord(
                accountTag: bad,
                key: "kValid",
                conversationID: "c1",
                senderID: "s1",
                seq: 1,
                fireServerMs: 1,
                endServerMs: 2,
                serverMinusWallMs: 0
            )
            let badKeyRecord = CountdownVerificationRecord(
                accountTag: Self.accountA,
                key: bad,
                conversationID: "c1",
                senderID: "s1",
                seq: 1,
                fireServerMs: 1,
                endServerMs: 2,
                serverMinusWallMs: 0
            )
            let badTagVerifyThrew = await CountdownNSEFiles.offMain { () -> Bool in
                do { try store.writeVerification(badTagRecord); return false }
                catch CountdownNSEFiles.Failure.invalidName { return true }
                catch { return false }
            }
            let badKeyVerifyThrew = await CountdownNSEFiles.offMain { () -> Bool in
                do { try store.writeVerification(badKeyRecord); return false }
                catch CountdownNSEFiles.Failure.invalidName { return true }
                catch { return false }
            }
            let badTagMarkThrew = await CountdownNSEFiles.offMain { () -> Bool in
                do { try store.writeMark(accountTag: bad, key: "kValid"); return false }
                catch CountdownNSEFiles.Failure.invalidName { return true }
                catch { return false }
            }
            let badKeyMarkThrew = await CountdownNSEFiles.offMain { () -> Bool in
                do { try store.writeMark(accountTag: Self.accountA, key: bad); return false }
                catch CountdownNSEFiles.Failure.invalidName { return true }
                catch { return false }
            }
            #expect(badTagVerifyThrew == true)
            #expect(badKeyVerifyThrew == true)
            #expect(badTagMarkThrew == true)
            #expect(badKeyMarkThrew == true)
        }

        // delete(accountTag:key:) removes both files for that key without touching other tags.
        await CountdownNSEFiles.offMain {
            store.delete(accountTag: Self.accountA, key: "key_One-1")
        }
        let deletedVerify = await CountdownNSEFiles.offMain {
            store.verification(accountTag: Self.accountA, key: "key_One-1")
        }
        let deletedMark = await CountdownNSEFiles.offMain {
            store.hasMark(accountTag: Self.accountA, key: "key_One-1")
        }
        let otherVerify = await CountdownNSEFiles.offMain {
            store.verification(accountTag: Self.accountB, key: "key_Two-2")
        }
        let otherMark = await CountdownNSEFiles.offMain {
            store.hasMark(accountTag: Self.accountB, key: "key_Two-2")
        }
        #expect(deletedVerify == nil)
        #expect(deletedMark == false)
        #expect(otherVerify == record2)
        #expect(otherMark == true)
    }

    // MARK: (b) Mark File Populates Built Local State's nseMark Scoped to Key and Account Tag

    @Test func markFileSetsLocalStateNseMarkForThatKeyAndAccountTagOnly() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let server = FakeServer()
        let anaSecrets = InMemorySecretStore()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: anaSecrets,
            directory: anaDir, sleep: CountdownEngineTests.fastSleep
        )
        try await ana.signUp(name: "ana", handle: "ana")
        await ana.engine.setActive(true)
        try await eventually("ana stream") {
            let conn = await ana.probe.connection
            return conn == .connected
        }

        let benSecrets = InMemorySecretStore()
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benSecrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        try await ben.signUp(name: "ben", handle: "ben")
        await ben.engine.setActive(true)
        try await eventually("ben stream") {
            let conn = await ben.probe.connection
            return conn == .connected
        }

        let anaAccountStr = await ana.accountID
        let anaAccountID = try #require(ID16(uuidString: anaAccountStr))
        let anaTag = try #require(CountdownAccountTag.make(account: anaAccountID, ensuringIn: anaSecrets))

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benSecrets))
        #expect(anaTag != benTag)

        let anaStoreOpt = await ana.engine.store
        let anaStore = try #require(anaStoreOpt)
        try await CountdownLocalStore.save(CountdownLocalState(rem: .armed), for: "kMarkedA", accountTag: anaTag, in: anaStore.base)
        try await CountdownLocalStore.save(CountdownLocalState(rem: .armed), for: "kUnmarkedA", accountTag: anaTag, in: anaStore.base)

        let benStoreOpt = await ben.engine.store
        let benStore = try #require(benStoreOpt)
        try await CountdownLocalStore.save(CountdownLocalState(rem: .armed), for: "kMarkedA", accountTag: benTag, in: benStore.base)
        try await CountdownLocalStore.save(CountdownLocalState(rem: .armed), for: "kUnmarkedA", accountTag: benTag, in: benStore.base)

        // Write a mark for (anaTag, "kMarkedA") and a mark for (benTag, "kUnmarkedA").
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeMark(accountTag: anaTag, key: "kMarkedA")
            try nseFiles.writeMark(accountTag: benTag, key: "kUnmarkedA")
        }

        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let anaFacts = EngineCountdownFacts(
            engine: ana.engine,
            nseFiles: nseFiles,
            clock: clock,
            isForeground: { true }
        )
        let benFacts = EngineCountdownFacts(
            engine: ben.engine,
            nseFiles: nseFiles,
            clock: clock,
            isForeground: { true }
        )

        let anaSnap = await anaFacts.snapshot()
        let benSnap = await benFacts.snapshot()

        // Ana sees nseMark == true ONLY for "kMarkedA", not for "kUnmarkedA" (marked only for Ben).
        #expect(anaSnap.localByKey["kMarkedA"]?.nseMark == true)
        #expect(anaSnap.localByKey["kUnmarkedA"]?.nseMark == false)
        // Ben sees nseMark == true ONLY for "kUnmarkedA", not for "kMarkedA" (marked only for Ana).
        #expect(benSnap.localByKey["kMarkedA"]?.nseMark == false)
        #expect(benSnap.localByKey["kUnmarkedA"]?.nseMark == true)
    }

    // MARK: (c) Verification Record Exists at notifications.add Time; Failed Write Blocks Add

    @Test func verificationRecordExistsWithPayloadAndFoldValuesWhenAddRuns() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let fold = Self.sampleFold(
            key: "k1",
            conversationID: "conv-verify-1",
            senderAccountID: "sender-verify-9",
            seq: 77,
            endServerMs: Self.nowMs + 600_000
        )
        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        // Shift wall clock by -5_000 ms so serverMinusWallMs is +5_000 ms (non-zero).
        env.clock.jumpWall(byMs: -5_000)
        env.facts.setFold(fold)

        struct ObservedAdd: Sendable {
            var payload: CountdownReminderPayload
            var recordOnDisk: CountdownVerificationRecord?
        }
        let observed = Locked<[ObservedAdd]>([])

        env.notifications.setBeforeAddHook { payload in
            let onDisk = await CountdownNSEFiles.offMain {
                nseFiles.verification(accountTag: payload.accountTag, key: payload.key)
            }
            observed.withLock { $0.append(ObservedAdd(payload: payload, recordOnDisk: onDisk)) }
        }

        await env.runner.runPassAndWait()

        let adds = observed.withLock { $0 }
        #expect(adds.count == 1)
        let firstAdd = try #require(adds.first)
        let record = try #require(firstAdd.recordOnDisk)

        #expect(record.accountTag == Self.accountA)
        #expect(record.key == "k1")
        #expect(record.conversationID == firstAdd.payload.conversationID)
        #expect(record.conversationID == fold.conversationID)
        #expect(record.senderID == firstAdd.payload.senderAccountID)
        #expect(record.senderID == fold.senderAccountID)
        #expect(record.seq == firstAdd.payload.seq)
        #expect(record.seq == fold.seq)
        #expect(record.fireServerMs == firstAdd.payload.fireServerMs)
        #expect(record.endServerMs == fold.endServerMs)
        #expect(record.serverMinusWallMs == 5_000)
    }

    @Test func failedVerificationWriteSkipsAddAndRetriesOnNextPass() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let realFiles = CountdownNSEFiles(directory: tempDir)
        let flakyFiles = FailingVerificationNSEFiles(base: realFiles)

        let fold = Self.sampleFold(key: "kRetry")
        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: flakyFiles)
        env.facts.setFold(fold)

        // First pass: verification write fails -> notifications.add MUST NOT be called.
        await env.runner.runPassAndWait()
        #expect(env.notifications.addAttempts == 0)
        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.facts.localState(for: "kRetry").rem == .none)

        // Clear the failure -> next pass writes the verification record and adds the reminder.
        flakyFiles.failWrites = false
        await env.runner.runPassAndWait()
        #expect(env.notifications.addAttempts == 1)
        #expect(env.notifications.pendingSnapshot().count == 1)
        let record = await CountdownNSEFiles.offMain {
            realFiles.verification(accountTag: Self.accountA, key: "kRetry")
        }
        #expect(record?.endServerMs == fold.endServerMs)
    }

    // MARK: (d) Later Fold End (Extension) Rewrites Verification Record End

    @Test func foldExtensionRewritesVerificationRecordEnd() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let initialEnd = Self.nowMs + 600_000
        let extendedEnd = initialEnd + 300_000
        var fold = Self.sampleFold(key: "kExt", endServerMs: initialEnd)

        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        env.facts.setFold(fold)

        await env.runner.runPassAndWait()
        #expect(env.notifications.addAttempts == 1)
        let before = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kExt")
        }
        let initialRecord = try #require(before)
        #expect(initialRecord.endServerMs == initialEnd)

        // Disable notification authorization so no new notifications.add can happen on the next
        // pass; the extension rewrite in reconcileAll must update the record's endServerMs on disk.
        env.notifications.setSettings(CountdownNotificationSettings(authorizationAllowed: false, showPreviewsAlways: true))
        fold.endServerMs = extendedEnd
        fold.orderState.fold.endServerMs = extendedEnd
        env.facts.setFold(fold)

        await env.runner.runPassAndWait()

        #expect(env.notifications.addAttempts == 1)
        let after = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kExt")
        }
        let updatedRecord = try #require(after)
        #expect(updatedRecord.endServerMs == extendedEnd)
        #expect(updatedRecord.conversationID == initialRecord.conversationID)
        #expect(updatedRecord.senderID == initialRecord.senderID)
        #expect(updatedRecord.seq == initialRecord.seq)
        #expect(updatedRecord.fireServerMs == initialRecord.fireServerMs)
        #expect(env.facts.localState(for: "kExt").verificationEndServerMs == extendedEnd)
    }

    // MARK: (e) Mark Written Between Intent Save and Add Triggers Post-Add Removal & Consumed

    @Test func markBetweenIntentSaveAndAddRemovesPendingAndRecordsConsumed() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let fold = Self.sampleFold(key: "kRace")
        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        env.facts.setFold(fold)

        let sawArmingIntent = Locked(false)
        env.notifications.setBeforeAddHook { payload in
            if case .arming = env.facts.localState(for: payload.key).rem {
                sawArmingIntent.withLock { $0 = true }
            }
            try? await CountdownNSEFiles.offMainThrowing {
                try nseFiles.writeMark(accountTag: payload.accountTag, key: payload.key)
            }
        }

        await env.runner.runPassAndWait()

        let intentWasArming = sawArmingIntent.withLock { $0 }
        let pending = env.notifications.pendingSnapshot()
        let finalRem = env.facts.localState(for: "kRace").rem
        let hitAfterAddRule = env.rulesHit.contains(CountdownEffectsRule.nseMarkAfterAdd)

        #expect(intentWasArming == true)
        #expect(env.notifications.addAttempts == 1)
        #expect(pending.isEmpty)
        #expect(finalRem == .consumed)
        #expect(hitAfterAddRule == true)
    }

    // MARK: (f) G12 Sweep & Sign Out Cleanup

    @Test func retentionSweepDeletesUnbackedKeysAndKeepsKeysWithLocalRows() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let keepRecord = CountdownVerificationRecord(
            accountTag: Self.accountA, key: "kKeep", conversationID: "c1", senderID: "s1",
            seq: 1, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let staleRecord = CountdownVerificationRecord(
            accountTag: Self.accountA, key: "kStale", conversationID: "c1", senderID: "s1",
            seq: 2, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let otherAccountRecord = CountdownVerificationRecord(
            accountTag: Self.accountB, key: "kOther", conversationID: "c2", senderID: "s2",
            seq: 3, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )

        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(keepRecord)
            try nseFiles.writeMark(accountTag: Self.accountA, key: "kKeep")
            try nseFiles.writeVerification(staleRecord)
            try nseFiles.writeMark(accountTag: Self.accountA, key: "kStale")
            try nseFiles.writeVerification(otherAccountRecord)
            try nseFiles.writeMark(accountTag: Self.accountB, key: "kOther")
        }

        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        // Only "kKeep" still has a durable local state row; "kStale" does not.
        env.facts.setLocalState(CountdownLocalState(rem: .consumed), for: "kKeep")

        await env.runner.runPassAndWait()

        let keepVerify = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kKeep")
        }
        let keepMark = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountA, key: "kKeep")
        }
        let staleVerify = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kStale")
        }
        let staleMark = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountA, key: "kStale")
        }
        let otherVerify = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountB, key: "kOther")
        }
        let otherMark = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountB, key: "kOther")
        }

        #expect(keepVerify == keepRecord)
        #expect(keepMark == true)
        #expect(staleVerify == nil)
        #expect(staleMark == false)
        #expect(otherVerify == otherAccountRecord)
        #expect(otherMark == true)
    }

    @Test func signOutDeletesEveryFileOfSigningOutTagAndNoneOfAnotherTag() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let recordA1 = CountdownVerificationRecord(
            accountTag: Self.accountA, key: "k1", conversationID: "c1", senderID: "s1",
            seq: 1, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let recordA2 = CountdownVerificationRecord(
            accountTag: Self.accountA, key: "k2", conversationID: "c1", senderID: "s1",
            seq: 2, fireServerMs: Self.nowMs + 120_000, endServerMs: Self.nowMs + 120_000, serverMinusWallMs: 0
        )
        let recordB1 = CountdownVerificationRecord(
            accountTag: Self.accountB, key: "k1", conversationID: "c2", senderID: "s2",
            seq: 3, fireServerMs: Self.nowMs + 140_000, endServerMs: Self.nowMs + 140_000, serverMinusWallMs: 0
        )

        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(recordA1)
            try nseFiles.writeMark(accountTag: Self.accountA, key: "k1")
            try nseFiles.writeVerification(recordA2)
            try nseFiles.writeMark(accountTag: Self.accountA, key: "k2")
            try nseFiles.writeVerification(recordB1)
            try nseFiles.writeMark(accountTag: Self.accountB, key: "k1")
        }

        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        await env.runner.handleSignOut(accountTag: Self.accountA)
        await env.runner.waitUntilSettled()

        let remainingA = await CountdownNSEFiles.offMain {
            nseFiles.readVerifications(accountTag: Self.accountA)
        }
        let remainingMarksA = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: Self.accountA)
        }
        let remainingB = await CountdownNSEFiles.offMain {
            nseFiles.readVerifications(accountTag: Self.accountB)
        }
        let remainingMarksB = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: Self.accountB)
        }

        #expect(remainingA.isEmpty)
        #expect(remainingMarksA.isEmpty)
        #expect(remainingB == [recordB1])
        #expect(remainingMarksB == Set(["k1"]))
    }

    @Test func engineSignOutDeletesAccountNSEFilesBeforeReturning() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let server = FakeServer()
        let benSecrets = InMemorySecretStore()
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let ben = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: benSecrets,
            directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        try await ben.signUp(name: "ben", handle: "ben")
        await ben.engine.setActive(true)
        try await eventually("ben stream") {
            let conn = await ben.probe.connection
            return conn == .connected
        }

        let benAccountStr = await ben.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        let benTag = try #require(CountdownAccountTag.make(account: benAccountID, ensuringIn: benSecrets))

        let clock = FakeClock(serverNowMs: Self.nowMs, sampled: true, bootSession: 1)
        let notifications = FakeNotificationCenter(clock: clock)
        let recordStore = FakeRecordStore()
        let activityKit = FakeActivityKit(clock: clock, recordStore: recordStore)
        let facts = EngineCountdownFacts(
            engine: ben.engine,
            nseFiles: nseFiles,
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
            nseFiles: nseFiles,
            scheduleBoundaryTimer: false
        )
        await ben.engine.attachCountdownEffects(runner)

        let benRecord = CountdownVerificationRecord(
            accountTag: benTag, key: "kBen", conversationID: "c1", senderID: "s1",
            seq: 5, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let otherRecord = CountdownVerificationRecord(
            accountTag: Self.accountB, key: "kOther", conversationID: "c2", senderID: "s2",
            seq: 6, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(benRecord)
            try nseFiles.writeMark(accountTag: benTag, key: "kBen")
            try nseFiles.writeVerification(otherRecord)
            try nseFiles.writeMark(accountTag: Self.accountB, key: "kOther")
        }

        try await ben.engine.signOut()

        let benVerifyAfter = await CountdownNSEFiles.offMain {
            nseFiles.readVerifications(accountTag: benTag)
        }
        let benMarksAfter = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: benTag)
        }
        let otherVerifyAfter = await CountdownNSEFiles.offMain {
            nseFiles.readVerifications(accountTag: Self.accountB)
        }
        let otherMarksAfter = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: Self.accountB)
        }

        #expect(benVerifyAfter.isEmpty)
        #expect(benMarksAfter.isEmpty)
        #expect(otherVerifyAfter == [otherRecord])
        #expect(otherMarksAfter == Set(["kOther"]))
    }
}

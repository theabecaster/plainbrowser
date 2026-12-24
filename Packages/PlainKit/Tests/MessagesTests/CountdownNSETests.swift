import BrowserCore
import Darwin
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}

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

        func deleteAll(exceptAccountTag: String?, olderThanMs: UInt64?) {
            base.deleteAll(exceptAccountTag: exceptAccountTag, olderThanMs: olderThanMs)
        }

        func sweep(accountTag: String, keeping: Set<String>) {
            base.sweep(accountTag: accountTag, keeping: keeping)
        }
    }

    /// Forwards to a real store and runs a test closure right after `sweep`, the moment a pass has
    /// swept the signed-in account's files and is about to sweep other accounts' files.
    private final class SweepHookNSEFiles: CountdownNSEFilesLike, @unchecked Sendable {
        private let base: CountdownNSEFiles
        private let onSweep = Locked<(@Sendable () -> Void)?>(nil)
        private let sweeps = Locked(0)
        private let verificationReads = Locked(0)
        private let onWriteVerification = Locked<(@Sendable () -> Void)?>(nil)

        init(base: CountdownNSEFiles) { self.base = base }

        /// Runs `hook` once, right after the next verification record is written.
        func setOnNextWriteVerification(_ hook: @escaping @Sendable () -> Void) { onWriteVerification.withLock { $0 = hook } }

        var sweepCount: Int { sweeps.withLock { $0 } }
        var verificationReadCount: Int { verificationReads.withLock { $0 } }
        func setOnSweep(_ hook: @escaping @Sendable () -> Void) { onSweep.withLock { $0 = hook } }

        func writeVerification(_ record: CountdownVerificationRecord) throws {
            try base.writeVerification(record)
            let hook = onWriteVerification.withLock { h -> (@Sendable () -> Void)? in
                let current = h
                h = nil
                return current
            }
            hook?()
        }
        func readVerifications(accountTag: String) -> [CountdownVerificationRecord] { base.readVerifications(accountTag: accountTag) }
        func verification(accountTag: String, key: String) -> CountdownVerificationRecord? {
            verificationReads.withLock { $0 += 1 }
            return base.verification(accountTag: accountTag, key: key)
        }
        func writeMark(accountTag: String, key: String) throws { try base.writeMark(accountTag: accountTag, key: key) }
        func hasMark(accountTag: String, key: String) -> Bool { base.hasMark(accountTag: accountTag, key: key) }
        func markedKeys(accountTag: String) -> Set<String> { base.markedKeys(accountTag: accountTag) }
        func delete(accountTag: String, key: String) { base.delete(accountTag: accountTag, key: key) }
        func deleteAll(accountTag: String) { base.deleteAll(accountTag: accountTag) }
        func deleteAll(exceptAccountTag: String?) { base.deleteAll(exceptAccountTag: exceptAccountTag) }
        func deleteAll(exceptAccountTag: String?, olderThanMs: UInt64?) {
            base.deleteAll(exceptAccountTag: exceptAccountTag, olderThanMs: olderThanMs)
        }
        func sweep(accountTag: String, keeping: Set<String>) {
            base.sweep(accountTag: accountTag, keeping: keeping)
            sweeps.withLock { $0 += 1 }
            let hook = onSweep.withLock { $0 }
            hook?()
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
        let updated1 = CountdownVerificationRecord(
            accountTag: record1.accountTag,
            key: record1.key,
            conversationID: record1.conversationID,
            senderID: record1.senderID,
            seq: record1.seq,
            fireServerMs: record1.fireServerMs,
            endServerMs: 40_000,
            serverMinusWallMs: 250
        )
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
            // Another account's leftovers are deleted once older than nseForeignFileMinAgeMs.
            let oldDate = Date().addingTimeInterval(-(Double(CountdownChoices.nseForeignFileMinAgeMs) / 1_000.0) - 60.0)
            let nseDir = tempDir.appending(path: "nse", directoryHint: .isDirectory)
            try FileManager.default.setAttributes(
                [.modificationDate: oldDate], ofItemAtPath: nseDir.appending(path: "verify/\(Self.accountB).kOther.json").path
            )
            try FileManager.default.setAttributes(
                [.modificationDate: oldDate], ofItemAtPath: nseDir.appending(path: "marks/\(Self.accountB).kOther").path
            )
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
        #expect(otherVerify == nil)
        #expect(otherMark == false)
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

    // MARK: (g) Review Findings Regression Tests

    @Test func storeReadFailureSkipsRetentionSweepAndLeavesFilesInPlace() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let record = CountdownVerificationRecord(
            accountTag: Self.accountA, key: "kLive", conversationID: "c1", senderID: "s1",
            seq: 1, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(record)
            try nseFiles.writeMark(accountTag: Self.accountA, key: "kLive")
        }

        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        // Transient store read failure: localByKey is empty and storeReadFailed is true, so the
        // kept set is unknown and the G12 sweep must skip instead of deleting files.
        env.facts.mutate {
            $0.localByKey = [:]
            $0.localStateRowKeys = nil
            $0.storeReadFailed = true
        }

        await env.runner.runPassAndWait()

        let verifyAfterFailedRead = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kLive")
        }
        let markAfterFailedRead = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountA, key: "kLive")
        }
        #expect(verifyAfterFailedRead == record)
        #expect(markAfterFailedRead == true)

        // Once the store read succeeds and genuinely reports no local rows, the sweep cleans up.
        env.facts.mutate {
            $0.storeReadFailed = false
            $0.localStateRowKeys = []
        }

        await env.runner.runPassAndWait()

        let verifyAfterHealthyRead = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kLive")
        }
        let markAfterHealthyRead = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountA, key: "kLive")
        }
        #expect(verifyAfterHealthyRead == nil)
        #expect(markAfterHealthyRead == false)
    }

    @Test func markWrittenAfterIntentSaveBeforeAddSkipsAddAndRecordsConsumed() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let fold = Self.sampleFold(key: "kPreAddMark")
        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        env.facts.setFold(fold)

        let sawArmingIntent = Locked(false)
        env.facts.setOnSaveLocalHook { local, key, accountTag in
            guard key == "kPreAddMark", let tag = accountTag else { return }
            if case .arming = local.rem {
                sawArmingIntent.withLock { $0 = true }
                try? await CountdownNSEFiles.offMainThrowing {
                    try nseFiles.writeMark(accountTag: tag, key: key)
                }
            }
        }

        await env.runner.runPassAndWait()

        let intentWasArming = sawArmingIntent.withLock { $0 }
        let pending = env.notifications.pendingSnapshot()
        let finalState = env.facts.localState(for: "kPreAddMark")

        #expect(intentWasArming == true)
        #expect(env.notifications.addAttempts == 0)
        #expect(pending.isEmpty)
        #expect(finalState.rem == .consumed)
        #expect(finalState.nseMark == true)
    }

    /// The backfill reads a key's verification record once: after it is known on disk, later
    /// passes do not read it again.
    @Test func backfillReadsAKnownRecordOnlyOnce() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let counted = SweepHookNSEFiles(base: CountdownNSEFiles(directory: tempDir))
        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: counted)
        env.facts.setFold(Self.sampleFold(key: "kOnce"))

        await env.runner.runPassAndWait()
        let armed = env.facts.localState(for: "kOnce").rem
        #expect(armed == .armed)
        await env.runner.runPassAndWait()
        let readsAfterSecond = counted.verificationReadCount
        await env.runner.runPassAndWait()
        await env.runner.runPassAndWait()
        let readsAfterFourth = counted.verificationReadCount

        #expect(readsAfterFourth == readsAfterSecond)
    }

    /// The backfill writes a missing record, then saves the key's verification end. When that
    /// save's store read fails (no rows), it saves nothing instead of a default state over the
    /// key's real one.
    @Test func backfillSavesNothingWhenItsStoreReadFails() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let lockDir = tempDir.appending(path: "locks", directoryHint: .isDirectory)
        let hooked = SweepHookNSEFiles(base: CountdownNSEFiles(directory: tempDir))
        let env = FakeCountdownEnvironment(
            accountTag: Self.accountA, serverNowMs: Self.nowMs, lockDirectory: lockDir, nseFiles: hooked
        )
        env.facts.setFold(Self.sampleFold(key: "kRead"))
        await env.runner.runPassAndWait()
        let armed = env.facts.localState(for: "kRead").rem
        #expect(armed == .armed)

        // An armed reminder without a record (as after an update): the next launch backfills it.
        await CountdownNSEFiles.offMain { hooked.delete(accountTag: Self.accountA, key: "kRead") }
        let facts = env.facts
        let badSaves = Locked(0)
        facts.setOnSaveLocalHook { local, key, _ in
            if key == "kRead", local.rem != .armed { badSaves.withLock { $0 += 1 } }
        }
        hooked.setOnNextWriteVerification { facts.failNextSnapshotReads(1) }
        await env.simulateProcessRelaunch(lockDirectory: lockDir)
        await env.runner.runPassAndWait()

        let backfilled = await CountdownNSEFiles.offMain { hooked.verification(accountTag: Self.accountA, key: "kRead") }
        #expect(backfilled != nil)
        let badSaveCount = badSaves.withLock { $0 }
        #expect(badSaveCount == 0)
        let after = env.facts.localState(for: "kRead").rem
        #expect(after == .armed)
    }

    /// Another account's files left by a Sign Out that raced the extension go at the next sweep
    /// once older than `nseForeignFileMinAgeMs`; fresh ones stay (an account that just signed in).
    @Test func retentionSweepDeletesOldFilesOfOtherAccountTagsAndKeepsFreshOnes() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let keepRecord = CountdownVerificationRecord(
            accountTag: Self.accountA, key: "kKeep", conversationID: "c1", senderID: "s1",
            seq: 1, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let otherRecord = CountdownVerificationRecord(
            accountTag: Self.accountB, key: "kSignedOut", conversationID: "c2", senderID: "s2",
            seq: 2, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let freshOtherRecord = CountdownVerificationRecord(
            accountTag: Self.accountB, key: "kFresh", conversationID: "c3", senderID: "s3",
            seq: 3, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let oldDate = Date().addingTimeInterval(-(Double(CountdownChoices.nseForeignFileMinAgeMs) / 1_000.0) - 60.0)
        let verifyDir = tempDir.appending(path: "nse/verify", directoryHint: .isDirectory)
        let marksDir = tempDir.appending(path: "nse/marks", directoryHint: .isDirectory)

        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(keepRecord)
            try nseFiles.writeMark(accountTag: Self.accountA, key: "kKeep")
            try nseFiles.writeVerification(otherRecord)
            try nseFiles.writeMark(accountTag: Self.accountB, key: "kSignedOut")
            try nseFiles.writeVerification(freshOtherRecord)
            try nseFiles.writeMark(accountTag: Self.accountB, key: "kFresh")
            try FileManager.default.setAttributes(
                [.modificationDate: oldDate], ofItemAtPath: verifyDir.appending(path: "\(Self.accountB).kSignedOut.json").path
            )
            try FileManager.default.setAttributes(
                [.modificationDate: oldDate], ofItemAtPath: marksDir.appending(path: "\(Self.accountB).kSignedOut").path
            )
        }

        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        env.facts.setLocalState(CountdownLocalState(rem: .consumed), for: "kKeep")

        await env.runner.runPassAndWait()

        let keepVerify = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kKeep")
        }
        let keepMark = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountA, key: "kKeep")
        }
        let otherVerify = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountB, key: "kSignedOut")
        }
        let otherMark = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountB, key: "kSignedOut")
        }
        let freshVerify = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountB, key: "kFresh")
        }
        let freshMark = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountB, key: "kFresh")
        }

        #expect(keepVerify == keepRecord)
        #expect(keepMark == true)
        #expect(otherVerify == nil)
        #expect(otherMark == false)
        #expect(freshVerify == freshOtherRecord)
        #expect(freshMark == true)
    }

    /// The other-account sweep runs only while the latest facts still show the same account signed
    /// in: when the account changed during the pass, no other account's file is deleted.
    @Test func otherAccountSweepSkipsWhenTheSignedInAccountChanged() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)
        let otherRecord = CountdownVerificationRecord(
            accountTag: Self.accountB, key: "kB", conversationID: "c2", senderID: "s2",
            seq: 2, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let oldDate = Date().addingTimeInterval(-(Double(CountdownChoices.nseForeignFileMinAgeMs) / 1_000.0) - 60.0)
        let verifyDir = tempDir.appending(path: "nse/verify", directoryHint: .isDirectory)
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(otherRecord)
            try FileManager.default.setAttributes(
                [.modificationDate: oldDate], ofItemAtPath: verifyDir.appending(path: "\(Self.accountB).kB.json").path
            )
        }

        let sweepHooked = SweepHookNSEFiles(base: nseFiles)
        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: sweepHooked)
        env.facts.setLocalState(CountdownLocalState(rem: .consumed), for: "kKeep")
        // Account B signs in while the pass sweeps A's files: the facts read right after the sweep
        // (before the other-account delete) shows B, not the pass's A.
        let facts = env.facts
        sweepHooked.setOnSweep {
            facts.setOneShotSnapshotHook(onCall: 1) { snapshot in
                snapshot.signedInAccountTag = Self.accountB
            }
        }

        await env.runner.runPassAndWait()
        let sweeps = sweepHooked.sweepCount
        #expect(sweeps == 1)

        let otherVerify = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountB, key: "kB")
        }
        #expect(otherVerify == otherRecord)
    }

    @Test func sweepAndSignOutDeleteOldTempFilesAndKeepFreshOnes() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let keepRecord = CountdownVerificationRecord(
            accountTag: Self.accountA, key: "kKeep", conversationID: "c1", senderID: "s1",
            seq: 1, fireServerMs: Self.nowMs + 100_000, endServerMs: Self.nowMs + 100_000, serverMinusWallMs: 0
        )
        let verifyDir = tempDir.appending(path: "nse/verify", directoryHint: .isDirectory)
        let marksDir = tempDir.appending(path: "nse/marks", directoryHint: .isDirectory)
        let oldVerifyTmp = verifyDir.appending(path: ".tmp.old-verify")
        let freshVerifyTmp = verifyDir.appending(path: ".tmp.fresh-verify")
        let oldMarkTmp = marksDir.appending(path: ".tmp.old-mark")
        let freshMarkTmp = marksDir.appending(path: ".tmp.fresh-mark")
        let oldDate = Date().addingTimeInterval(-(Double(CountdownChoices.nseTempFileMaxAgeMs) / 1_000.0) - 60.0)

        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(keepRecord)
            try nseFiles.writeMark(accountTag: Self.accountA, key: "kKeep")
            try Data("old".utf8).write(to: oldVerifyTmp)
            try Data("fresh".utf8).write(to: freshVerifyTmp)
            try Data().write(to: oldMarkTmp)
            try Data().write(to: freshMarkTmp)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldVerifyTmp.path)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldMarkTmp.path)
        }

        let env = FakeCountdownEnvironment(accountTag: Self.accountA, serverNowMs: Self.nowMs, nseFiles: nseFiles)
        env.facts.setLocalState(CountdownLocalState(rem: .consumed), for: "kKeep")

        await env.runner.runPassAndWait()

        struct TempFilePresence: Sendable {
            var oldVerify: Bool
            var freshVerify: Bool
            var oldMark: Bool
            var freshMark: Bool
        }

        let sweepResult = await CountdownNSEFiles.offMain {
            TempFilePresence(
                oldVerify: FileManager.default.fileExists(atPath: oldVerifyTmp.path),
                freshVerify: FileManager.default.fileExists(atPath: freshVerifyTmp.path),
                oldMark: FileManager.default.fileExists(atPath: oldMarkTmp.path),
                freshMark: FileManager.default.fileExists(atPath: freshMarkTmp.path)
            )
        }
        #expect(sweepResult.oldVerify == false)
        #expect(sweepResult.oldMark == false)
        #expect(sweepResult.freshVerify == true)
        #expect(sweepResult.freshMark == true)

        // Direct deleteAll(accountTag:) and deleteAll(exceptAccountTag:) also remove old temp files
        // while keeping fresh ones.
        try await CountdownNSEFiles.offMainThrowing {
            try Data("old".utf8).write(to: oldVerifyTmp)
            try Data().write(to: oldMarkTmp)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldVerifyTmp.path)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldMarkTmp.path)
            nseFiles.deleteAll(accountTag: Self.accountB)
        }
        let afterDeleteAllAccount = await CountdownNSEFiles.offMain {
            TempFilePresence(
                oldVerify: FileManager.default.fileExists(atPath: oldVerifyTmp.path),
                freshVerify: FileManager.default.fileExists(atPath: freshVerifyTmp.path),
                oldMark: FileManager.default.fileExists(atPath: oldMarkTmp.path),
                freshMark: FileManager.default.fileExists(atPath: freshMarkTmp.path)
            )
        }
        #expect(afterDeleteAllAccount.oldVerify == false)
        #expect(afterDeleteAllAccount.oldMark == false)
        #expect(afterDeleteAllAccount.freshVerify == true)
        #expect(afterDeleteAllAccount.freshMark == true)

        // Recreate old temp files alongside the fresh ones, then Sign Out: Sign Out removes the old
        // ones and keeps the fresh ones.
        try await CountdownNSEFiles.offMainThrowing {
            try Data("old".utf8).write(to: oldVerifyTmp)
            try Data().write(to: oldMarkTmp)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldVerifyTmp.path)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldMarkTmp.path)
        }

        await env.runner.handleSignOut(accountTag: Self.accountA)
        await env.runner.waitUntilSettled()

        let signOutResult = await CountdownNSEFiles.offMain {
            TempFilePresence(
                oldVerify: FileManager.default.fileExists(atPath: oldVerifyTmp.path),
                freshVerify: FileManager.default.fileExists(atPath: freshVerifyTmp.path),
                oldMark: FileManager.default.fileExists(atPath: oldMarkTmp.path),
                freshMark: FileManager.default.fileExists(atPath: freshMarkTmp.path)
            )
        }
        #expect(signOutResult.oldVerify == false)
        #expect(signOutResult.oldMark == false)
        // A fresh temp file may be the extension's write in flight: Sign Out leaves it, and a later
        // sweep removes it once it is stale.
        #expect(signOutResult.freshVerify == true)
        #expect(signOutResult.freshMark == true)
    }
}

/// Tests for L3c step B: `CountdownNSERemoval` (chat-timer-plan §13.3 "The extension's removals").
@Suite(.serialized, .timeLimit(.minutes(1))) struct CountdownNSERemovalTests {
    private static let accountA = "acctA"
    private static let accountB = "acctB"
    private static let convA = ID16(hi: 10, lo: 11)
    private static let convB = ID16(hi: 20, lo: 21)
    private static let senderA = ID16(hi: 30, lo: 31)
    private static let senderB = ID16(hi: 40, lo: 41)
    private static let nowMs: UInt64 = 10_000_000

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-nse-rem-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makePlan(
        conversation: ID16? = convA,
        countdown: CountdownPush?
    ) -> NotificationPlan {
        var plan = NotificationPlan(title: "Ana", body: "x", subtitle: nil, sound: false, passive: true)
        plan.conversation = conversation
        plan.countdown = countdown
        return plan
    }

    private static func makeRecord(
        accountTag: String = accountA,
        key: String,
        conversation: ID16 = convA,
        sender: ID16 = senderA,
        seq: UInt64 = 10,
        endServerMs: UInt64 = nowMs + 600_000,
        serverMinusWallMs: Int64 = 0
    ) -> CountdownVerificationRecord {
        CountdownVerificationRecord(
            accountTag: accountTag,
            key: key,
            conversationID: conversation.uuidString,
            senderID: sender.uuidString,
            seq: seq,
            fireServerMs: endServerMs,
            endServerMs: endServerMs,
            serverMinusWallMs: serverMinusWallMs
        )
    }

    private enum RecordedEvent: Equatable, Sendable {
        case writeMark(accountTag: String, key: String)
        case removePending(identifiers: [String], markExistedOnDisk: Bool, lockWasHeld: Bool)
    }

    private final class RecordingNSEFiles: CountdownNSEFilesLike, @unchecked Sendable {
        enum FakeError: Error { case markWriteFailed }
        private let base: CountdownNSEFiles
        private let events: Locked<[RecordedEvent]>
        private let failMarkWrites: Locked<Bool>
        private let verificationReads = Locked(0)

        init(base: CountdownNSEFiles, events: Locked<[RecordedEvent]>, failMarkWrites: Bool = false) {
            self.base = base
            self.events = events
            self.failMarkWrites = Locked(failMarkWrites)
        }

        var verificationReadCount: Int { verificationReads.withLock { $0 } }

        func writeVerification(_ record: CountdownVerificationRecord) throws {
            try base.writeVerification(record)
        }

        func readVerifications(accountTag: String) -> [CountdownVerificationRecord] {
            verificationReads.withLock { $0 += 1 }
            return base.readVerifications(accountTag: accountTag)
        }

        func verification(accountTag: String, key: String) -> CountdownVerificationRecord? {
            verificationReads.withLock { $0 += 1 }
            return base.verification(accountTag: accountTag, key: key)
        }

        func writeMark(accountTag: String, key: String) throws {
            if failMarkWrites.withLock({ $0 }) {
                throw FakeError.markWriteFailed
            }
            try base.writeMark(accountTag: accountTag, key: key)
            events.withLock { $0.append(.writeMark(accountTag: accountTag, key: key)) }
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

        func deleteAll(exceptAccountTag: String?, olderThanMs: UInt64?) {
            base.deleteAll(exceptAccountTag: exceptAccountTag, olderThanMs: olderThanMs)
        }

        func sweep(accountTag: String, keeping: Set<String>) {
            base.sweep(accountTag: accountTag, keeping: keeping)
        }
    }

    private final class RecordingRemover: CountdownPendingReminderRemoving, @unchecked Sendable {
        struct Call: Equatable, Sendable {
            var identifiers: [String]
            var markExistedOnDisk: Bool
            var nseLockHeld: Bool
            var otherLockHeld: Bool
        }

        private let baseFiles: CountdownNSEFiles?
        private let checkAccountTag: String?
        private let checkKey: String?
        private let nseLock: CountdownEffectLock?
        private let otherHolderActive: Locked<Bool>?
        private let lockKey: String?
        private let events: Locked<[RecordedEvent]>?
        private let onCall: (@Sendable (Int, [String]) -> Void)?
        private let recorded = Locked<[Call]>([])

        init(
            baseFiles: CountdownNSEFiles? = nil,
            checkAccountTag: String? = nil,
            checkKey: String? = nil,
            nseLock: CountdownEffectLock? = nil,
            otherHolderActive: Locked<Bool>? = nil,
            lockKey: String? = nil,
            events: Locked<[RecordedEvent]>? = nil,
            onCall: (@Sendable (Int, [String]) -> Void)? = nil
        ) {
            self.baseFiles = baseFiles
            self.checkAccountTag = checkAccountTag
            self.checkKey = checkKey
            self.nseLock = nseLock
            self.otherHolderActive = otherHolderActive
            self.lockKey = lockKey
            self.events = events
            self.onCall = onCall
        }

        func removePending(identifiers: [String]) {
            let markPresent: Bool
            if let baseFiles, let checkAccountTag, let checkKey {
                markPresent = baseFiles.hasMark(accountTag: checkAccountTag, key: checkKey)
            } else {
                markPresent = false
            }
            let nseHeld = lockKey.flatMap { nseLock?.isLocked(key: $0) } ?? false
            let otherHeld = otherHolderActive?.withLock { $0 } ?? false
            let callIndex: Int = recorded.withLock { list in
                list.append(Call(
                    identifiers: identifiers,
                    markExistedOnDisk: markPresent,
                    nseLockHeld: nseHeld,
                    otherLockHeld: otherHeld
                ))
                return list.count
            }
            events?.withLock {
                $0.append(.removePending(
                    identifiers: identifiers,
                    markExistedOnDisk: markPresent,
                    lockWasHeld: nseHeld
                ))
            }
            onCall?(callIndex, identifiers)
        }

        var calls: [Call] { recorded.withLock { $0 } }
    }

    private final class AsyncSignal: @unchecked Sendable {
        private struct State {
            var signaled = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }
        private let state = Locked(State())

        func signal() {
            let toResume: [CheckedContinuation<Void, Never>] = state.withLock { s in
                s.signaled = true
                let list = s.waiters
                s.waiters.removeAll()
                return list
            }
            for cont in toResume {
                cont.resume()
            }
        }

        func wait() async {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let immediate: Bool = state.withLock { s in
                    if s.signaled { return true }
                    s.waiters.append(cont)
                    return false
                }
                if immediate {
                    cont.resume()
                }
            }
        }
    }

    // MARK: (a) Matching Cancel Writes Mark First, Then Removes Twice

    @Test func cancelWritesMarkThenRemovesTwiceMarkFirst() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let realFiles = CountdownNSEFiles(directory: tempDir)
        let lock = CountdownEffectLock(lockDirectory: tempDir.appending(path: "locks", directoryHint: .isDirectory))

        let record = Self.makeRecord(key: "k1", seq: 10, endServerMs: Self.nowMs + 60_000, serverMinusWallMs: 5_000)
        try await CountdownNSEFiles.offMainThrowing {
            try realFiles.writeVerification(record)
        }

        let events = Locked<[RecordedEvent]>([])
        let recordingFiles = RecordingNSEFiles(base: realFiles, events: events)
        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.accountA, key: "k1")
        let remover = RecordingRemover(
            baseFiles: realFiles,
            checkAccountTag: Self.accountA,
            checkKey: "k1",
            nseLock: lock,
            lockKey: lockKey,
            events: events
        )
        let cancelPlan = Self.makePlan(countdown: .change(targetKey: "k1", sender: Self.senderA, seq: 11, isCancel: true))

        await CountdownNSERemoval.remove(
            for: cancelPlan,
            accountTag: Self.accountA,
            nseFiles: recordingFiles,
            lock: lock,
            remover: remover,
            wallNowMs: Self.nowMs,
            deadline: ContinuousClock.now + .seconds(5)
        )

        let expectedID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "k1")
        let timeline = events.withLock { $0 }
        try #require(timeline.count == 3)
        #expect(timeline[0] == .writeMark(accountTag: Self.accountA, key: "k1"))
        #expect(timeline[1] == .removePending(identifiers: [expectedID], markExistedOnDisk: true, lockWasHeld: false))
        #expect(timeline[2] == .removePending(identifiers: [expectedID], markExistedOnDisk: true, lockWasHeld: true))

        let markOnDisk = await CountdownNSEFiles.offMain {
            realFiles.hasMark(accountTag: Self.accountA, key: "k1")
        }
        #expect(markOnDisk == true)

        // If writing the mark fails, both removals still execute.
        let failDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: failDir) }
        let failRealFiles = CountdownNSEFiles(directory: failDir)
        try await CountdownNSEFiles.offMainThrowing {
            try failRealFiles.writeVerification(record)
        }
        let failEvents = Locked<[RecordedEvent]>([])
        let failingFiles = RecordingNSEFiles(base: failRealFiles, events: failEvents, failMarkWrites: true)
        let failLock = CountdownEffectLock(lockDirectory: failDir.appending(path: "locks", directoryHint: .isDirectory))
        let failRemover = RecordingRemover(
            baseFiles: failRealFiles,
            checkAccountTag: Self.accountA,
            checkKey: "k1",
            nseLock: failLock,
            lockKey: lockKey,
            events: failEvents
        )

        await CountdownNSERemoval.remove(
            for: cancelPlan,
            accountTag: Self.accountA,
            nseFiles: failingFiles,
            lock: failLock,
            remover: failRemover,
            wallNowMs: Self.nowMs,
            deadline: ContinuousClock.now + .seconds(5)
        )

        let failCalls = failRemover.calls
        try #require(failCalls.count == 2)
        #expect(failCalls[0].identifiers == [expectedID])
        #expect(failCalls[0].markExistedOnDisk == false)
        #expect(failCalls[0].nseLockHeld == false)
        #expect(failCalls[1].identifiers == [expectedID])
        #expect(failCalls[1].nseLockHeld == true)
    }

    // MARK: (b) Every Mismatch Does Nothing (No Mark, No Removal)

    @Test func everyMismatchDoesNothing() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)
        let lock = CountdownEffectLock(lockDirectory: tempDir.appending(path: "locks", directoryHint: .isDirectory))
        let remover = RecordingRemover()
        let deadline = ContinuousClock.now + .seconds(5)

        let endServerMs: UInt64 = Self.nowMs + 60_000
        let serverMinusWallMs: Int64 = 5_000
        let record = Self.makeRecord(
            accountTag: Self.accountA,
            key: "k1",
            conversation: Self.convA,
            sender: Self.senderA,
            seq: 10,
            endServerMs: endServerMs,
            serverMinusWallMs: serverMinusWallMs
        )
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(record)
        }

        let validCancel = Self.makePlan(countdown: .change(targetKey: "k1", sender: Self.senderA, seq: 11, isCancel: true))

        // Nil countdown, nil conversation, nil/empty accountTag.
        await CountdownNSERemoval.remove(
            for: Self.makePlan(countdown: nil), accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )
        await CountdownNSERemoval.remove(
            for: Self.makePlan(conversation: nil, countdown: .change(targetKey: "k1", sender: Self.senderA, seq: 11, isCancel: true)),
            accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )
        await CountdownNSERemoval.remove(
            for: validCancel, accountTag: nil, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )
        await CountdownNSERemoval.remove(
            for: validCancel, accountTag: "", nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        // Other account tag.
        await CountdownNSERemoval.remove(
            for: validCancel, accountTag: Self.accountB, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        // Other conversation.
        await CountdownNSERemoval.remove(
            for: Self.makePlan(conversation: Self.convB, countdown: .change(targetKey: "k1", sender: Self.senderA, seq: 11, isCancel: true)),
            accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        // Other sender.
        await CountdownNSERemoval.remove(
            for: Self.makePlan(countdown: .change(targetKey: "k1", sender: Self.senderB, seq: 11, isCancel: true)),
            accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        // seq < record.seq and seq == record.seq.
        await CountdownNSERemoval.remove(
            for: Self.makePlan(countdown: .change(targetKey: "k1", sender: Self.senderA, seq: 9, isCancel: true)),
            accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )
        await CountdownNSERemoval.remove(
            for: Self.makePlan(countdown: .change(targetKey: "k1", sender: Self.senderA, seq: 10, isCancel: true)),
            accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        // Cancel of another key.
        await CountdownNSERemoval.remove(
            for: Self.makePlan(countdown: .change(targetKey: "kOther", sender: Self.senderA, seq: 11, isCancel: true)),
            accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        // +5 extension (isCancel: false).
        await CountdownNSERemoval.remove(
            for: Self.makePlan(countdown: .change(targetKey: "k1", sender: Self.senderA, seq: 11, isCancel: false)),
            accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        // Now at exact end (wallNowMs + serverMinusWallMs == endServerMs), past end, and UInt64.max overflow check.
        let exactEndWallMs = endServerMs - UInt64(serverMinusWallMs)
        await CountdownNSERemoval.remove(
            for: validCancel, accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: exactEndWallMs, deadline: deadline
        )
        await CountdownNSERemoval.remove(
            for: validCancel, accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: exactEndWallMs + 1, deadline: deadline
        )
        await CountdownNSERemoval.remove(
            for: validCancel, accountTag: Self.accountA, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: UInt64.max, deadline: deadline
        )

        // No record (empty directory).
        let emptyDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        let emptyFiles = CountdownNSEFiles(directory: emptyDir)
        await CountdownNSERemoval.remove(
            for: validCancel, accountTag: Self.accountA, nseFiles: emptyFiles, lock: lock,
            remover: remover, wallNowMs: Self.nowMs, deadline: deadline
        )

        let marksA = await CountdownNSEFiles.offMain { nseFiles.markedKeys(accountTag: Self.accountA) }
        let marksB = await CountdownNSEFiles.offMain { nseFiles.markedKeys(accountTag: Self.accountB) }
        let marksEmpty = await CountdownNSEFiles.offMain { emptyFiles.markedKeys(accountTag: Self.accountA) }
        #expect(remover.calls.isEmpty)
        #expect(marksA.isEmpty)
        #expect(marksB.isEmpty)
        #expect(marksEmpty.isEmpty)

        // Signed negative serverMinusWallMs: wall clock is ahead of endServerMs, but estimated server
        // time (`wallNowMs + serverMinusWallMs`) is still strictly before endServerMs -> matches.
        let negDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: negDir) }
        let negFiles = CountdownNSEFiles(directory: negDir)
        let negRecord = Self.makeRecord(
            key: "kNeg",
            seq: 10,
            endServerMs: Self.nowMs,
            serverMinusWallMs: -10_000
        )
        try await CountdownNSEFiles.offMainThrowing {
            try negFiles.writeVerification(negRecord)
        }
        let negRemover = RecordingRemover()
        let negCancel = Self.makePlan(countdown: .change(targetKey: "kNeg", sender: Self.senderA, seq: 11, isCancel: true))
        await CountdownNSERemoval.remove(
            for: negCancel, accountTag: Self.accountA, nseFiles: negFiles, lock: lock,
            remover: negRemover, wallNowMs: Self.nowMs + 5_000, deadline: deadline
        )
        let negMark = await CountdownNSEFiles.offMain { negFiles.hasMark(accountTag: Self.accountA, key: "kNeg") }
        let negExpectedID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "kNeg")
        let negCalls = negRemover.calls
        try #require(negCalls.count == 2)
        #expect(negCalls[0].identifiers == [negExpectedID])
        #expect(negCalls[1].identifiers == [negExpectedID])
        #expect(negMark == true)
    }

    // MARK: (c) A Newer Countdown Replaces Its Sender's Own: Their Reminders Go

    /// Owner, 2026-12-15: a sender replaces their own running countdown. A push for the sender's
    /// newer countdown in the chat marks and removes the reminder of each of that sender's
    /// countdowns there with a lower seq that still runs by the record's clock; another sender's,
    /// another chat's, an ended one and a higher seq are left alone. Fails on the 2026-12-15
    /// morning code, which returned at once for a `.countdown` push.
    @Test func newerCountdownRemovesItsSendersReplacedReminders() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let realFiles = CountdownNSEFiles(directory: tempDir)
        let events = Locked<[RecordedEvent]>([])
        let recordingFiles = RecordingNSEFiles(base: realFiles, events: events)
        let lock = CountdownEffectLock(lockDirectory: tempDir.appending(path: "locks", directoryHint: .isDirectory))
        let remover = RecordingRemover()

        let replaced = Self.makeRecord(key: "kOld", conversation: Self.convA, sender: Self.senderA, seq: 8, endServerMs: Self.nowMs + 90_000)
        let otherSender = Self.makeRecord(key: "kB", conversation: Self.convA, sender: Self.senderB, seq: 6, endServerMs: Self.nowMs + 90_000)
        let otherChat = Self.makeRecord(key: "kC", conversation: Self.convB, sender: Self.senderA, seq: 7, endServerMs: Self.nowMs + 90_000)
        let ended = Self.makeRecord(key: "kEnded", conversation: Self.convA, sender: Self.senderA, seq: 5, endServerMs: Self.nowMs - 1)
        let later = Self.makeRecord(key: "kLater", conversation: Self.convA, sender: Self.senderA, seq: 20, endServerMs: Self.nowMs + 90_000)
        try await CountdownNSEFiles.offMainThrowing {
            for r in [replaced, otherSender, otherChat, ended, later] { try realFiles.writeVerification(r) }
        }

        let newerPlan = Self.makePlan(
            conversation: Self.convA,
            countdown: .countdown(key: "kNew", durationS: 600, senderTs: Self.nowMs, sender: Self.senderA, seq: 12)
        )
        await CountdownNSERemoval.remove(
            for: newerPlan,
            accountTag: Self.accountA,
            nseFiles: recordingFiles,
            lock: lock,
            remover: remover,
            wallNowMs: Self.nowMs,
            deadline: ContinuousClock.now + .seconds(5)
        )

        let expectedID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "kOld")
        let marks = await CountdownNSEFiles.offMain { realFiles.markedKeys(accountTag: Self.accountA) }
        let removed = remover.calls.map(\.identifiers)
        #expect(marks == ["kOld"])
        #expect(removed == [[expectedID], [expectedID]])
        #expect(events.withLock { $0 }.first == .writeMark(accountTag: Self.accountA, key: "kOld"))
    }

    /// A newer countdown's own record (the same key) is never removed by its own push.
    @Test func newerCountdownNeverRemovesItsOwnReminder() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let realFiles = CountdownNSEFiles(directory: tempDir)
        let lock = CountdownEffectLock(lockDirectory: tempDir.appending(path: "locks", directoryHint: .isDirectory))
        let remover = RecordingRemover()
        let own = Self.makeRecord(key: "kNew", conversation: Self.convA, sender: Self.senderA, seq: 3, endServerMs: Self.nowMs + 90_000)
        try await CountdownNSEFiles.offMainThrowing { try realFiles.writeVerification(own) }
        let plan = Self.makePlan(
            conversation: Self.convA,
            countdown: .countdown(key: "kNew", durationS: 600, senderTs: Self.nowMs, sender: Self.senderA, seq: 12)
        )
        await CountdownNSERemoval.remove(
            for: plan, accountTag: Self.accountA, nseFiles: realFiles, lock: lock, remover: remover,
            wallNowMs: Self.nowMs, deadline: ContinuousClock.now + .seconds(5)
        )
        #expect(remover.calls.isEmpty)
        let marks = await CountdownNSEFiles.offMain { realFiles.markedKeys(accountTag: Self.accountA) }
        #expect(marks.isEmpty)
    }

    // MARK: (d) Shared Effect Lock Contention: Wait-Then-Locked vs Deadline Fallback

    @Test func effectLockContentionWaitsThenRunsUnderLockOrFallsBackAtDeadline() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)
        let lockDir = tempDir.appending(path: "locks", directoryHint: .isDirectory)
        let holderLock = CountdownEffectLock(lockDirectory: lockDir)
        let nseLock = CountdownEffectLock(lockDirectory: lockDir)

        let record = Self.makeRecord(key: "kLock", seq: 10, endServerMs: Self.nowMs + 60_000)
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(record)
        }
        let lockKey = CountdownEffectLock.lockKey(accountTag: Self.accountA, key: "kLock")
        let expectedID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "kLock")
        let cancelPlan = Self.makePlan(countdown: .change(targetKey: "kLock", sender: Self.senderA, seq: 11, isCancel: true))

        // Part 1: Another holder holds the shared flock; first removal runs immediately, second
        // removal waits; released before the deadline -> second removal runs under the lock.
        let holder1Acquired = AsyncSignal()
        let releaseHolder1 = AsyncSignal()
        let holder1Active = Locked(false)
        let holder1Task = Task {
            try await holderLock.withLock(key: lockKey, deadlineMs: 5_000) {
                holder1Active.withLock { $0 = true }
                defer { holder1Active.withLock { $0 = false } }
                holder1Acquired.signal()
                await releaseHolder1.wait()
            }
        }
        defer {
            releaseHolder1.signal()
            holder1Task.cancel()
        }

        let acquired1 = try await awaitBounded("holder1 acquires shared flock", seconds: 5) {
            await holder1Acquired.wait()
            return true
        }
        #expect(acquired1 == true)

        let firstRemovalSaw = AsyncSignal()
        let remover1 = RecordingRemover(
            baseFiles: nseFiles,
            checkAccountTag: Self.accountA,
            checkKey: "kLock",
            nseLock: nseLock,
            otherHolderActive: holder1Active,
            lockKey: lockKey,
            onCall: { callIndex, _ in
                if callIndex == 1 {
                    firstRemovalSaw.signal()
                }
            }
        )
        let nseTask1 = Task {
            await CountdownNSERemoval.remove(
                for: cancelPlan,
                accountTag: Self.accountA,
                nseFiles: nseFiles,
                lock: nseLock,
                remover: remover1,
                wallNowMs: Self.nowMs,
                deadline: ContinuousClock.now + .seconds(5)
            )
        }
        defer { nseTask1.cancel() }

        let sawFirst = try await awaitBounded("first removal runs while lock held", seconds: 5) {
            await firstRemovalSaw.wait()
            return true
        }
        #expect(sawFirst == true)

        // Wait (bounded) until nseLock enters the lock-acquisition path and verify the second
        // removal has not run while holder1 still owns the file lock.
        let enteredWait = try await awaitBounded("nseLock waits on shared flock", seconds: 3) {
            await nseLock.waitUntilHeld(key: lockKey)
            return nseLock.isLocked(key: lockKey)
        }
        #expect(enteredWait == true)
        #expect(remover1.calls.count == 1)

        // Release holder1 -> second removal acquires the lock and runs under it.
        releaseHolder1.signal()
        _ = try await awaitBounded("holder1 releases lock", seconds: 5) {
            try await holder1Task.value
            return true
        }
        let finished1 = try await awaitBounded("nse removal finishes after lock release", seconds: 5) {
            await nseTask1.value
            return true
        }
        #expect(finished1 == true)

        let calls1 = remover1.calls
        try #require(calls1.count == 2)
        #expect(calls1[0].identifiers == [expectedID])
        #expect(calls1[0].nseLockHeld == false)
        #expect(calls1[0].otherLockHeld == true)
        #expect(calls1[1].identifiers == [expectedID])
        #expect(calls1[1].nseLockHeld == true)
        #expect(calls1[1].otherLockHeld == false)

        // Part 2: Held past a small injected deadline -> second removal falls back without the
        // lock, and the whole call returns well within a bound.
        let holder2Acquired = AsyncSignal()
        let releaseHolder2 = AsyncSignal()
        let holder2Active = Locked(false)
        let holder2Task = Task {
            try await holderLock.withLock(key: lockKey, deadlineMs: 5_000) {
                holder2Active.withLock { $0 = true }
                defer { holder2Active.withLock { $0 = false } }
                holder2Acquired.signal()
                await releaseHolder2.wait()
            }
        }
        defer {
            releaseHolder2.signal()
            holder2Task.cancel()
        }

        let acquired2 = try await awaitBounded("holder2 acquires shared flock", seconds: 5) {
            await holder2Acquired.wait()
            return true
        }
        #expect(acquired2 == true)

        let remover2 = RecordingRemover(
            baseFiles: nseFiles,
            checkAccountTag: Self.accountA,
            checkKey: "kLock",
            nseLock: nseLock,
            otherHolderActive: holder2Active,
            lockKey: lockKey
        )
        let start = ContinuousClock.now
        let shortDeadline = start + .milliseconds(150)
        let finished2 = try await awaitBounded("nse removal returns past short deadline", seconds: 3) {
            await CountdownNSERemoval.remove(
                for: cancelPlan,
                accountTag: Self.accountA,
                nseFiles: nseFiles,
                lock: nseLock,
                remover: remover2,
                wallNowMs: Self.nowMs,
                deadline: shortDeadline
            )
            return true
        }
        let elapsed = start.duration(to: ContinuousClock.now)

        releaseHolder2.signal()
        _ = try await awaitBounded("holder2 releases lock", seconds: 5) {
            try await holder2Task.value
            return true
        }

        #expect(finished2 == true)
        #expect(elapsed < .seconds(2))
        let calls2 = remover2.calls
        try #require(calls2.count == 2)
        #expect(calls2[0].identifiers == [expectedID])
        #expect(calls2[0].nseLockHeld == false)
        #expect(calls2[0].otherLockHeld == true)
        #expect(calls2[1].identifiers == [expectedID])
        #expect(calls2[1].nseLockHeld == false)
        #expect(calls2[1].otherLockHeld == true)
    }

    // MARK: (e) End-to-End With Plain's Runner

    @Test func endToEndRunnerAddThenNSECancelThenPassConsumesWithoutReAdding() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)
        let lockDir = tempDir.appending(path: "locks", directoryHint: .isDirectory)

        let env = FakeCountdownEnvironment(
            accountTag: Self.accountA,
            serverNowMs: Self.nowMs,
            lockDirectory: lockDir,
            nseFiles: nseFiles
        )
        let cancelledFold = CountdownFoldSnapshot(
            key: "kE2E",
            conversationID: Self.convA.uuidString,
            messageID: "m-kE2E",
            thread: "t1",
            title: "Ana",
            senderName: "Ana",
            senderAccountID: Self.senderA.uuidString,
            isGroup: false,
            label: "Dinner",
            seq: 19,
            startServerMs: Self.nowMs - 60_000,
            endServerMs: Self.nowMs + 600_000,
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
            orderState: .synthetic(held: true, state: .running, endServerMs: Self.nowMs + 600_000, answer: .going)
        )
        let otherFold = CountdownFoldSnapshot(
            key: "kKeep",
            conversationID: Self.convB.uuidString,
            messageID: "m-kKeep",
            thread: "t2",
            title: "Ben",
            senderName: "Ben",
            senderAccountID: Self.senderB.uuidString,
            isGroup: false,
            label: "Game",
            seq: 5,
            startServerMs: Self.nowMs - 30_000,
            endServerMs: Self.nowMs + 700_000,
            state: .running,
            held: true,
            void: false,
            member: true,
            deleted: false,
            isMine: false,
            provisional: false,
            senderLeft: false,
            goingNames: [],
            isHidden: false,
            isMuted: false,
            senderBlocked: false,
            historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: Self.nowMs + 700_000, answer: .going)
        )
        env.facts.setFold(cancelledFold)
        env.facts.setFold(otherFold)

        // Pass 1: Plain's runner writes verification records and arms both reminders.
        await env.runner.runPassAndWait()

        let cancelledID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "kE2E")
        let keepID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "kKeep")
        let pendingAfterPass1 = env.notifications.pendingSnapshot().map { $0.id }
        let verifyOnDisk = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kE2E")
        }
        #expect(env.notifications.addAttempts == 2)
        #expect(pendingAfterPass1 == [cancelledID, keepID])
        #expect(env.facts.localState(for: "kE2E").rem == .armed)
        #expect(env.facts.localState(for: "kKeep").rem == .armed)
        #expect(verifyOnDisk != nil)

        // NSE receives a cancel push for `kE2E` and forwards pending removals to the shared center.
        let nseLock = CountdownEffectLock(lockDirectory: lockDir)
        let notifications = env.notifications
        let forwardingRemover = RecordingRemover(onCall: { _, ids in
            notifications.removePending(identifiers: ids)
        })
        let cancelPlan = Self.makePlan(
            conversation: Self.convA,
            countdown: .change(targetKey: "kE2E", sender: Self.senderA, seq: 20, isCancel: true)
        )
        await CountdownNSERemoval.remove(
            for: cancelPlan,
            accountTag: Self.accountA,
            nseFiles: nseFiles,
            lock: nseLock,
            remover: forwardingRemover,
            wallNowMs: env.clock.wallNowMs(),
            deadline: ContinuousClock.now + .seconds(5)
        )

        let markAfterNSE = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountA, key: "kE2E")
        }
        let pendingAfterNSE = env.notifications.pendingSnapshot().map { $0.id }
        let removalsAfterNSE = env.notifications.removalsSubmitted
        #expect(markAfterNSE == true)
        #expect(forwardingRemover.calls.count == 2)
        #expect(pendingAfterNSE == [keepID])

        // Pass 2: Plain runs before draining the cancel (fold still `.running` with `.going`).
        // The runner sees `nseMark`, removes nothing new (nothing pending for `kE2E`, `kKeep`
        // stays untouched), records `kE2E` as `.consumed`, and never re-adds it.
        await env.runner.runPassAndWait()

        let pendingAfterPass2 = env.notifications.pendingSnapshot().map { $0.id }
        let stateAfterPass2 = env.facts.localState(for: "kE2E")
        let keepStateAfterPass2 = env.facts.localState(for: "kKeep")
        #expect(stateAfterPass2.rem == .consumed)
        #expect(stateAfterPass2.nseMark == true)
        #expect(keepStateAfterPass2.rem == .armed)
        #expect(env.notifications.removalsSubmitted == removalsAfterNSE)
        #expect(env.notifications.addAttempts == 2)
        #expect(pendingAfterPass2 == [keepID])

        // Pass 3: still never re-adds `kE2E` and still removes nothing else.
        await env.runner.runPassAndWait()

        let pendingAfterPass3 = env.notifications.pendingSnapshot().map { $0.id }
        #expect(env.facts.localState(for: "kE2E").rem == .consumed)
        #expect(env.notifications.removalsSubmitted == removalsAfterNSE)
        #expect(env.notifications.addAttempts == 2)
        #expect(pendingAfterPass3 == [keepID])
    }

    @Test func backfillWritesMissingVerificationRecordForArmedReminderAndCancelRemovesIt() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let lockDir = tempDir.appending(path: "locks", directoryHint: .isDirectory)
        let nseFiles = CountdownNSEFiles(directory: tempDir)

        let env = FakeCountdownEnvironment(
            accountTag: Self.accountA,
            serverNowMs: Self.nowMs,
            lockDirectory: lockDir,
            nseFiles: nseFiles
        )
        env.clock.jumpWall(byMs: 5_000)

        let endServerMs = Self.nowMs + 600_000
        let fold = CountdownFoldSnapshot(
            key: "kLegacy",
            conversationID: Self.convA.uuidString,
            messageID: "m-kLegacy",
            thread: "t1",
            title: "Ana",
            senderName: "Ana",
            senderAccountID: Self.senderA.uuidString,
            isGroup: false,
            label: "Dinner",
            seq: 12,
            startServerMs: Self.nowMs - 60_000,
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
            orderState: .synthetic(held: true, state: .running, endServerMs: endServerMs, answer: .going)
        )
        env.facts.setFold(fold)

        // Pass 1: arm the reminder normally, then remove its verification record and clear
        // `verificationEndServerMs` to simulate a reminder armed before this version.
        await env.runner.runPassAndWait()

        let armedID = CountdownEffects.reminderID(accountTag: Self.accountA, key: "kLegacy")
        let pendingAfterPass1 = env.notifications.pendingSnapshot().map { $0.id }
        #expect(env.notifications.addAttempts == 1)
        #expect(pendingAfterPass1 == [armedID])
        #expect(env.facts.localState(for: "kLegacy").rem == .armed)

        await CountdownNSEFiles.offMain {
            nseFiles.delete(accountTag: Self.accountA, key: "kLegacy")
        }
        env.facts.mutate {
            $0.localByKey["kLegacy"]?.verificationEndServerMs = nil
        }

        let beforeBackfill = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kLegacy")
        }
        #expect(beforeBackfill == nil)

        // Pass 2, after an update relaunches Plain: the runner backfills the missing verification
        // record without re-adding.
        await env.simulateProcessRelaunch(lockDirectory: lockDir)
        await env.runner.runPassAndWait()

        let backfilled = await CountdownNSEFiles.offMain {
            nseFiles.verification(accountTag: Self.accountA, key: "kLegacy")
        }
        let record = try #require(backfilled)
        let pendingAfterPass2 = env.notifications.pendingSnapshot().map { $0.id }
        #expect(env.notifications.addAttempts == 1)
        #expect(pendingAfterPass2 == [armedID])
        #expect(record.accountTag == Self.accountA)
        #expect(record.key == "kLegacy")
        #expect(record.conversationID == Self.convA.uuidString)
        #expect(record.senderID == Self.senderA.uuidString)
        #expect(record.seq == 12)
        #expect(record.fireServerMs == endServerMs)
        #expect(record.endServerMs == endServerMs)
        #expect(record.serverMinusWallMs == -5_000)
        #expect(env.facts.localState(for: "kLegacy").verificationEndServerMs == endServerMs)

        // A valid cancel push now matches the backfilled record, writes the mark, and removes the
        // pending reminder.
        let nseLock = CountdownEffectLock(lockDirectory: lockDir)
        let notifications = env.notifications
        let forwardingRemover = RecordingRemover(onCall: { _, ids in
            notifications.removePending(identifiers: ids)
        })
        let cancelPlan = Self.makePlan(
            conversation: Self.convA,
            countdown: .change(targetKey: "kLegacy", sender: Self.senderA, seq: 13, isCancel: true)
        )
        await CountdownNSERemoval.remove(
            for: cancelPlan,
            accountTag: Self.accountA,
            nseFiles: nseFiles,
            lock: nseLock,
            remover: forwardingRemover,
            wallNowMs: env.clock.wallNowMs(),
            deadline: ContinuousClock.now + .seconds(5)
        )

        let markAfterCancel = await CountdownNSEFiles.offMain {
            nseFiles.hasMark(accountTag: Self.accountA, key: "kLegacy")
        }
        let pendingAfterCancel = env.notifications.pendingSnapshot()
        #expect(markAfterCancel == true)
        #expect(forwardingRemover.calls.count == 2)
        #expect(pendingAfterCancel.isEmpty)
    }
}

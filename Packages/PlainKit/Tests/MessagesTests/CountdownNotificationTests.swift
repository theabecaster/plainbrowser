import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import Testing
import UserNotifications

/// Countdowns in notifications: reminder IDs with the account in them, the older two-part IDs, the
/// extension's removals, and row actions that answer nothing. Rules numbered 13.x are in
/// docs/research/chat-timer-plan.md.
@Suite struct CountdownNotificationTests {
    static let conversation = ID16(hi: 9, lo: 9)
    static let sender = ID16(hi: 1, lo: 1)
    static let accountTag = "acctTag1"

    static func verificationRecord(
        key: String,
        accountTag: String = accountTag,
        sender: ID16 = sender,
        seq: UInt64 = 10,
        endServerMs: UInt64 = 2_000_000,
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

    static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-notif-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private final class RecordingPendingRemover: CountdownPendingReminderRemoving, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []

        func removePending(identifiers: [String]) {
            lock.lock()
            recorded.append(identifiers)
            lock.unlock()
        }

        var calls: [[String]] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        func reset() {
            lock.lock()
            recorded.removeAll()
            lock.unlock()
        }
    }

    static var now: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }

    static func plan(_ countdown: CountdownPush) -> NotificationPlan {
        var p = NotificationPlan(title: "Ana", body: "x", subtitle: nil, sound: true, passive: false)
        p.conversation = conversation
        p.countdown = countdown
        return p
    }

    @Test func accountScopedReminderIDsAndLegacyParse() {
        let scoped = CountdownNotifications.reminderID(accountTag: "acct1", key: "k1")
        #expect(scoped == "countdown.acct1.k1")
        #expect(CountdownNotifications.parseReminderID(scoped) == ParsedCountdownReminderID(accountTag: "acct1", key: "k1"))

        let legacy = "countdown.legacyKey"
        #expect(CountdownNotifications.parseReminderID(legacy) == ParsedCountdownReminderID(accountTag: nil, key: "legacyKey"))

        #expect(CountdownNotifications.parseReminderID("other.acct1.k1") == nil)
        #expect(CountdownNotifications.parseReminderID("countdown.") == nil)
        #expect(CountdownNotifications.parseReminderID("countdown..k1") == nil)
        #expect(CountdownNotifications.parseReminderID("countdown.acct1.") == nil)
        #expect(CountdownNotifications.redactedKey == "plain.cd.redacted")
    }

    /// The signed-in account's three-part reminder survives the launch.
    @Test func legacyTwoPartIDsRemovedOnLaunchAndSignOut() async throws {
        let nowMs: UInt64 = 10_000_000
        let env = FakeCountdownEnvironment(accountTag: Self.accountTag, serverNowMs: nowMs)
        let activeFold = CountdownFoldSnapshot(
            key: "active1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "Go", seq: 1,
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: nowMs + 600_000, answer: .going)
        )
        env.facts.setFold(activeFold)

        let legacyPendingPayload = CountdownReminderPayload(
            id: "countdown.legacyP", key: "legacyP", accountTag: "", fireServerMs: nowMs + 300_000,
            intervalSeconds: 300, redacted: false, endServerMs: nowMs + 300_000,
            title: "Ana", subtitle: "Now", body: "Old pending", isMine: false,
            conversationID: "c1", thread: "t1", senderAccountID: "s1", seq: 1
        )
        let legacyDeliveredPayload = CountdownReminderPayload(
            id: "countdown.legacyD", key: "legacyD", accountTag: "", fireServerMs: nowMs + 60_000,
            intervalSeconds: 60, redacted: false, endServerMs: nowMs + 60_000,
            title: "Ana", subtitle: "Now", body: "Old delivered", isMine: false,
            conversationID: "c1", thread: "t1", senderAccountID: "s1", seq: 1
        )
        try await env.notifications.add(legacyPendingPayload)
        try await env.notifications.add(legacyDeliveredPayload)
        #expect(env.notifications.fire(id: "countdown.legacyD"))

        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()

        let expectedScopedID = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "active1")
        let pendingIDsAfterLaunch = env.notifications.pendingSnapshot().map { $0.id }
        #expect(pendingIDsAfterLaunch == [expectedScopedID])
        #expect(env.notifications.deliveredSnapshot().isEmpty)

        try await env.notifications.add(legacyPendingPayload)
        await env.runner.handleSignOut(accountTag: Self.accountTag)
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.deliveredSnapshot().isEmpty)
    }

    /// The countdown had already ended or stopped.
    @Test func rowActionAnsweringNothingRemovesDeliveredRow() async throws {
        let nowMs: UInt64 = 10_000_000
        let env = FakeCountdownEnvironment(accountTag: Self.accountTag, serverNowMs: nowMs)
        let stoppedFold = CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "I'm on", seq: 1,
            startServerMs: nowMs - 600_000, endServerMs: nowMs - 5_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: nowMs - 5_000, answer: .going)
        )
        env.facts.setFold(stoppedFold)
        env.facts.setAnswerHandler { _, _, _, _ in .ignoredLate }

        let scopedID = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "k1")
        try await env.notifications.add(CountdownReminderPayload(
            id: scopedID, key: "k1", accountTag: Self.accountTag, fireServerMs: nowMs - 5_000,
            intervalSeconds: 1, redacted: false, endServerMs: nowMs - 5_000,
            title: "Ana", subtitle: "Now", body: "I'm on", isMine: false,
            conversationID: "c1", thread: "t1", senderAccountID: "s1", seq: 1
        ))
        #expect(env.notifications.fire(id: scopedID))
        #expect(env.notifications.deliveredSnapshot().count == 1)

        await env.runner.handleAnswer(.going, for: "k1", fromRow: true)
        await env.runner.waitUntilSettled()

        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.rowRemoved))

        // The stop must not stay set either.
        env.facts.setAnswerHandler { _, _, _, _ in .ignoredNotAnswerable }
        try await env.notifications.add(CountdownReminderPayload(
            id: scopedID, key: "k1", accountTag: Self.accountTag, fireServerMs: nowMs - 5_000,
            intervalSeconds: 1, redacted: false, endServerMs: nowMs - 5_000,
            title: "Ana", subtitle: "Now", body: "I'm on", isMine: false,
            conversationID: "c1", thread: "t1", senderAccountID: "s1", seq: 1
        ))
        #expect(env.notifications.fire(id: scopedID))
        await env.runner.handleCant(key: "k1", fromRow: true)
        await env.runner.waitUntilSettled()

        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == false)
    }

    #if os(iOS)
    @MainActor
    @Test func notificationDelegateRoutesCountdownActionsThroughRunner() async throws {
        let nowMs: UInt64 = 10_000_000
        let env = FakeCountdownEnvironment(accountTag: Self.accountTag, serverNowMs: nowMs)
        env.facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "I'm on", seq: 1,
            startServerMs: nowMs - 600_000, endServerMs: nowMs - 5_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: nowMs - 5_000, answer: .going)
        ))
        env.facts.setAnswerHandler { _, _, _, _ in .ignoredLate }

        let scopedID = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "k1")
        try await env.notifications.add(CountdownReminderPayload(
            id: scopedID, key: "k1", accountTag: Self.accountTag, fireServerMs: nowMs - 5_000,
            intervalSeconds: 1, redacted: false, endServerMs: nowMs - 5_000,
            title: "Ana", subtitle: "Now", body: "I'm on", isMine: false,
            conversationID: "c1", thread: "t1", senderAccountID: "s1", seq: 1
        ))
        #expect(env.notifications.fire(id: scopedID))

        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil,
            registerForRemote: {}, keepAlive: { {} }, open: { _ in },
            effectsRunner: env.runner
        )
        await delegate.respond(to: .init(
            category: CountdownNotifications.category,
            conversation: "c1",
            thread: "t1",
            action: CountdownNotifications.answerIn,
            message: "m1",
            countdownKey: "k1",
            identifier: scopedID
        ))

        #expect(env.facts.recordedAnswers.count == 1)
        #expect(env.facts.recordedAnswers.first?.answer == .going)
        #expect(env.facts.recordedAnswers.first?.key == "k1")
        #expect(env.facts.recordedAnswers.first?.fromRow == true)
        #expect(env.notifications.deliveredSnapshot().isEmpty)
    }

    /// The tap came from the message's own notification, not the reminder's.
    @MainActor
    @Test func incomingMessageNotificationCantDoesNotConsumeUnrangReminder() async throws {
        let nowMs: UInt64 = 10_000_000
        let env = FakeCountdownEnvironment(accountTag: Self.accountTag, serverNowMs: nowMs)
        env.facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "I'm on", seq: 1,
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: nowMs + 600_000, answer: nil)
        ))

        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil,
            registerForRemote: {}, keepAlive: { {} }, open: { _ in },
            effectsRunner: env.runner
        )
        let incomingPushID = "push-msg-uuid-1"
        await delegate.respond(to: .init(
            category: CountdownNotifications.category,
            conversation: "c1",
            thread: "t1",
            action: CountdownNotifications.answerOut,
            message: "m1",
            countdownKey: "k1",
            accountTag: Self.accountTag,
            identifier: incomingPushID
        ))

        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").rem == .none)

        await env.runner.handleAnswer(.going, for: "k1", fromRow: false)
        await env.runner.waitUntilSettled()
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.notifications.pendingSnapshot().count == 1)

        env.facts.setAnswerHandler { _, _, _, _ in .ignoredLate }
        let staleIncomingID = "push-msg-uuid-2"
        await delegate.respond(to: .init(
            category: CountdownNotifications.category,
            conversation: "c1",
            thread: "t1",
            action: CountdownNotifications.answerIn,
            message: "m1",
            countdownKey: "k1",
            accountTag: Self.accountTag,
            identifier: staleIncomingID
        ))
        #expect(env.notifications.removedDeliveredIdentifiers.contains(staleIncomingID))
    }

    @MainActor
    @Test func notificationTapWithForeignAccountTagIsIgnoredBeforeTouchingJournal() async throws {
        let nowMs: UInt64 = 10_000_000
        let env = FakeCountdownEnvironment(accountTag: Self.accountTag, serverNowMs: nowMs)
        env.facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "I'm on", seq: 1,
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: nowMs + 600_000, answer: nil)
        ))

        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil,
            registerForRemote: {}, keepAlive: { {} }, open: { _ in },
            effectsRunner: env.runner
        )
        await delegate.respond(to: .init(
            category: CountdownNotifications.category,
            conversation: "c1",
            thread: "t1",
            action: CountdownNotifications.answerIn,
            message: "m1",
            countdownKey: "k1",
            senderAccountID: "s1",
            accountTag: "otherAccountTag",
            identifier: "push-foreign-1"
        ))
        await delegate.respond(to: .init(
            category: CountdownNotifications.category,
            conversation: "c1",
            thread: "t1",
            action: CountdownNotifications.answerOut,
            message: "m1",
            countdownKey: "k1",
            senderAccountID: "s1",
            accountTag: "otherAccountTag",
            identifier: "push-foreign-2"
        ))

        let passesAfterForeign = await env.runner.passesRunCount
        let ownEntries = try await env.facts.journal.entries(for: Self.accountTag)
        let foreignEntries = try await env.facts.journal.entries(for: "otherAccountTag")
        let nextLc = try await env.facts.journal.peekNextLc(for: Self.accountTag)
        #expect(passesAfterForeign == 0)
        #expect(ownEntries.isEmpty)
        #expect(foreignEntries.isEmpty)
        #expect(nextLc == CountdownChoices.initialLc)
        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.actions(for: "k1").isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.facts.localState(for: "k1").stopLc == nil)
    }

    /// No tag, an empty one, the wildcard, or a two-part reminder ID: no journal entry, no pass and
    /// no stop.
    @MainActor
    @Test func f5_untaggedExternalNotificationActionDoesNothing() async throws {
        let nowMs: UInt64 = 10_000_000
        let env = FakeCountdownEnvironment(accountTag: Self.accountTag, serverNowMs: nowMs)
        env.facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "I'm on", seq: 1,
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: nowMs + 600_000, answer: nil)
        ))

        var keepAliveCalls = 0
        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil,
            registerForRemote: {}, keepAlive: { keepAliveCalls += 1; return {} }, open: { _ in },
            effectsRunner: env.runner
        )
        await delegate.respond(to: .init(
            category: CountdownNotifications.category, conversation: "c1", thread: "t1",
            action: CountdownNotifications.answerIn, message: "m1", countdownKey: "k1",
            senderAccountID: "s1", accountTag: nil, identifier: "push-untagged-1"
        ))
        await delegate.respond(to: .init(
            category: CountdownNotifications.category, conversation: "c1", thread: "t1",
            action: CountdownNotifications.answerOut, message: "m2", countdownKey: "k-unread",
            senderAccountID: "s1", accountTag: nil, identifier: "push-untagged-2"
        ))
        await delegate.respond(to: .init(
            category: CountdownNotifications.category, conversation: "c1", thread: "t1",
            action: CountdownNotifications.answerIn, message: "m1", countdownKey: "k1",
            senderAccountID: "s1", accountTag: "", identifier: "push-empty-tag"
        ))
        await delegate.respond(to: .init(
            category: CountdownNotifications.category, conversation: "c1", thread: "t1",
            action: CountdownNotifications.answerIn, message: "m1", countdownKey: "k1",
            senderAccountID: "s1", accountTag: "*", identifier: "push-wildcard-tag"
        ))
        await delegate.respond(to: .init(
            category: CountdownNotifications.category, conversation: "c1", thread: "t1",
            action: CountdownNotifications.answerLate, message: "m1", countdownKey: "k1",
            senderAccountID: "s1", accountTag: nil, identifier: "countdown.k1"
        ))

        let passes = await env.runner.passesRunCount
        let ownEntries = try await env.facts.journal.entries(for: Self.accountTag)
        let nextLc = try await env.facts.journal.peekNextLc(for: Self.accountTag)
        #expect(keepAliveCalls == 0)
        #expect(passes == 0)
        #expect(ownEntries.isEmpty)
        #expect(nextLc == CountdownChoices.initialLc)
        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.actions(for: "k1").isEmpty)
        #expect(env.facts.actions(for: "k-unread").isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == false)
        #expect(env.facts.localState(for: "k-unread").stopMark == false)
    }

    @MainActor
    @Test func f5_foreignAccountTagNotificationActionDoesNothing() async throws {
        let nowMs: UInt64 = 10_000_000
        let env = FakeCountdownEnvironment(accountTag: Self.accountTag, serverNowMs: nowMs)
        env.facts.setFold(CountdownFoldSnapshot(
            key: "k1", conversationID: "c1", messageID: "m1", thread: "t1", title: "Ana",
            senderName: "Ana", senderAccountID: "s1", isGroup: false, label: "I'm on", seq: 1,
            startServerMs: nowMs - 60_000, endServerMs: nowMs + 600_000, state: .running,
            held: true, void: false, member: true, deleted: false, isMine: false, provisional: false,
            senderLeft: false, goingNames: [],
            isHidden: false, isMuted: false, senderBlocked: false, historyIncomplete: false,
            orderState: .synthetic(held: true, state: .running, endServerMs: nowMs + 600_000, answer: nil)
        ))

        let delegate = MessagesNotifications(
            service: .preview(), secrets: nil, environment: nil, outbox: nil,
            registerForRemote: {}, keepAlive: { {} }, open: { _ in },
            effectsRunner: env.runner
        )
        await delegate.respond(to: .init(
            category: CountdownNotifications.category, conversation: "c1", thread: "t1",
            action: CountdownNotifications.answerIn, message: "m2", countdownKey: "k-unread-b",
            senderAccountID: "s1", accountTag: "acctTagB", identifier: "push-b-unread"
        ))
        await delegate.respond(to: .init(
            category: CountdownNotifications.category, conversation: "c1", thread: "t1",
            action: CountdownNotifications.answerOut, message: "m1", countdownKey: "k1",
            senderAccountID: "s1", accountTag: "acctTagB", identifier: "push-b-cant"
        ))

        let passes = await env.runner.passesRunCount
        let ownEntries = try await env.facts.journal.entries(for: Self.accountTag)
        let foreignEntries = try await env.facts.journal.entries(for: "acctTagB")
        #expect(passes == 0)
        #expect(ownEntries.isEmpty)
        #expect(foreignEntries.isEmpty)
        #expect(env.facts.recordedAnswers.isEmpty)
        #expect(env.facts.actions(for: "k1").isEmpty)
        #expect(env.facts.actions(for: "k-unread-b").isEmpty)
        #expect(env.facts.localState(for: "k1").stopMark == false)
    }
    #endif

    /// The same sender, chat and key, a higher seq, and before the stored end; and a readable
    /// record.
    @Test func cancelRemovesOnlyMatching() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)
        let lock = CountdownEffectLock(lockDirectory: tempDir.appending(path: "locks", directoryHint: .isDirectory))
        let remover = RecordingPendingRemover()

        let baseNowMs: UInt64 = 1_400_000
        let endServerMs: UInt64 = 2_000_000
        let afterEndMs: UInt64 = 2_100_000
        let deadline = ContinuousClock.now + .seconds(5)

        let rec1 = Self.verificationRecord(key: "k1", seq: 10, endServerMs: endServerMs)
        let rec2 = Self.verificationRecord(key: "k2", seq: 10, endServerMs: endServerMs)
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(rec1)
            try nseFiles.writeVerification(rec2)
        }

        let extend = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 11, isCancel: false))
        await CountdownNSERemoval.remove(
            for: extend, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        #expect(remover.calls.isEmpty)

        let otherSender = Self.plan(.change(targetKey: "k1", sender: ID16(hi: 2, lo: 2), seq: 11, isCancel: true))
        await CountdownNSERemoval.remove(
            for: otherSender, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let olderSeq = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 9, isCancel: true))
        await CountdownNSERemoval.remove(
            for: olderSeq, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let otherKey = Self.plan(.change(targetKey: "kOther", sender: Self.sender, seq: 11, isCancel: true))
        await CountdownNSERemoval.remove(
            for: otherKey, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let cancel = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 11, isCancel: true))
        await CountdownNSERemoval.remove(
            for: cancel, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: afterEndMs, deadline: deadline
        )
        let marksBeforeMatch = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: Self.accountTag)
        }
        #expect(remover.calls.isEmpty)
        #expect(marksBeforeMatch.isEmpty)

        // Twice: once without the lock, once under it.
        let id1 = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "k1")
        await CountdownNSERemoval.remove(
            for: cancel, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let marksAfterMatch = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: Self.accountTag)
        }
        #expect(remover.calls == [[id1], [id1]])
        #expect(marksAfterMatch == Set(["k1"]))

        let bareDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: bareDir) }
        let bareFiles = CountdownNSEFiles(directory: bareDir)
        let verifyDir = bareDir.appending(path: "nse/verify", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: verifyDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: verifyDir.appending(path: "\(Self.accountTag).k1.json"))
        remover.reset()
        await CountdownNSERemoval.remove(
            for: cancel, accountTag: Self.accountTag, nseFiles: bareFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let legacyCancel = Self.plan(.change(targetKey: "kLegacyNoRecord", sender: Self.sender, seq: 11, isCancel: true))
        await CountdownNSERemoval.remove(
            for: legacyCancel, accountTag: Self.accountTag, nseFiles: bareFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let bareMarks = await CountdownNSEFiles.offMain {
            bareFiles.markedKeys(accountTag: Self.accountTag)
        }
        #expect(remover.calls.isEmpty)
        #expect(bareMarks.isEmpty)
    }

    /// The same sender and chat, a higher seq, before the stored end.
    @Test func newerOwnCountdownRemovesTheReplacedReminder() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let nseFiles = CountdownNSEFiles(directory: tempDir)
        let lock = CountdownEffectLock(lockDirectory: tempDir.appending(path: "locks", directoryHint: .isDirectory))
        let remover = RecordingPendingRemover()

        let baseNowMs: UInt64 = 1_400_000
        let deadline = ContinuousClock.now + .seconds(5)
        let oldRecord = Self.verificationRecord(key: "old", seq: 10, endServerMs: 2_000_000)
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(oldRecord)
        }

        let earlier = Self.plan(.countdown(key: "newEarlier", durationS: 600, senderTs: 1, sender: Self.sender, seq: 9))
        await CountdownNSERemoval.remove(
            for: earlier, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let someoneElse = Self.plan(.countdown(key: "newOther", durationS: 600, senderTs: 1, sender: ID16(hi: 3, lo: 3), seq: 12))
        await CountdownNSERemoval.remove(
            for: someoneElse, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        #expect(remover.calls.isEmpty)

        let newer = Self.plan(.countdown(key: "new", durationS: 600, senderTs: 1, sender: Self.sender, seq: 12))
        await CountdownNSERemoval.remove(
            for: newer, accountTag: Self.accountTag, nseFiles: nseFiles, lock: lock,
            remover: remover, wallNowMs: baseNowMs, deadline: deadline
        )
        let marks = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: Self.accountTag)
        }
        let id = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "old")
        #expect(remover.calls == [[id], [id]])
        #expect(marks == Set(["old"]))
    }

    /// Never for a +5.
    @Test func presenterRunsRemovalForCancelAndNewerCountdownOnly() {
        #expect(CountdownNSERemoval.mayRemoveReminders(.change(targetKey: "k", sender: Self.sender, seq: 2, isCancel: true)))
        #expect(!CountdownNSERemoval.mayRemoveReminders(.change(targetKey: "k", sender: Self.sender, seq: 2, isCancel: false)))
        #expect(CountdownNSERemoval.mayRemoveReminders(.countdown(key: "n", durationS: 600, senderTs: 1, sender: Self.sender, seq: 3)))
    }

    @Test func categoryButtonsOptions() {
        let category = CountdownNotifications.categories.first { $0.identifier == CountdownNotifications.category }
        let actionIdentifiers = category?.actions.map { $0.identifier }
        let allActionsEmptyOptions = category?.actions.allSatisfy { $0.options.isEmpty }
        #expect(actionIdentifiers == [CountdownNotifications.answerIn, CountdownNotifications.answerLate, CountdownNotifications.answerOut])
        #expect(allActionsEmptyOptions == true)
        #expect(CountdownNotifications.answer(forAction: CountdownNotifications.answerLate) == .late)
        let mine = CountdownNotifications.categories.first { $0.identifier == CountdownNotifications.senderReminderCategory }
        #expect(mine?.actions.first?.options.contains(.foreground) == true)
    }

    /// The key, sender and account tag are always there.
    @Test func decorateOnlyWhileRunning() {
        let running = UNMutableNotificationContent()
        let now = Self.now
        CountdownNotifications.decorate(
            running,
            plan: Self.plan(.countdown(key: "k", durationS: 600, senderTs: now, sender: Self.sender, seq: 3)),
            nowMs: now,
            accountTag: Self.accountTag
        )
        #expect(running.categoryIdentifier == CountdownNotifications.category)
        #expect(running.subtitle == "10 min")
        #expect(running.userInfo[CountdownNotifications.keyKey] as? String == "k")
        #expect(running.userInfo[CountdownNotifications.senderKey] as? String == Self.sender.uuidString)
        #expect(running.userInfo[CountdownNotifications.accountTagKey] as? String == Self.accountTag)
        let ended = UNMutableNotificationContent()
        ended.categoryIdentifier = NotificationChoices.category
        CountdownNotifications.decorate(
            ended,
            plan: Self.plan(.countdown(key: "k", durationS: 600, senderTs: 1, sender: Self.sender, seq: 3)),
            nowMs: now,
            accountTag: Self.accountTag
        )
        #expect(ended.categoryIdentifier == NotificationChoices.category)
        #expect(ended.userInfo[CountdownNotifications.keyKey] as? String == "k")
        #expect(ended.userInfo[CountdownNotifications.senderKey] as? String == Self.sender.uuidString)
        #expect(ended.userInfo[CountdownNotifications.accountTagKey] as? String == Self.accountTag)
    }

    /// Without a tag, an action could not be tied to its account.
    @Test func f5_decorateWithoutAccountTagSetsNoCategory() {
        let now = Self.now
        let runningPlan = Self.plan(.countdown(key: "k", durationS: 600, senderTs: now, sender: Self.sender, seq: 3))

        for badTag in [String?.none, .some(""), .some("*")] {
            for initialCategory in ["", NotificationChoices.category, CountdownNotifications.category] {
                let content = UNMutableNotificationContent()
                content.categoryIdentifier = initialCategory
                CountdownNotifications.decorate(content, plan: runningPlan, nowMs: now, accountTag: badTag)
                #expect(content.subtitle == "10 min")
                #expect(content.categoryIdentifier != CountdownNotifications.category)
                #expect(content.userInfo[CountdownNotifications.accountTagKey] == nil)
                #expect(content.userInfo[CountdownNotifications.keyKey] as? String == "k")
            }
        }

        let valid = UNMutableNotificationContent()
        valid.categoryIdentifier = NotificationChoices.category
        CountdownNotifications.decorate(valid, plan: runningPlan, nowMs: now, accountTag: Self.accountTag)
        #expect(valid.categoryIdentifier == CountdownNotifications.category)
        #expect(valid.userInfo[CountdownNotifications.accountTagKey] as? String == Self.accountTag)
    }

    #if os(iOS)
    /// The three ways `NotificationPresenter.content` decorates: shown, rebuilt with a picture or
    /// `shownSeq`, and rebuilt after an unsend.
    @Test func tagPin_presenterContentNeverSetsCountdownCategoryWithoutValidAccountTag() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(
            path: "plain-cd-tagpin-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let files = MessagesSharedFiles(container: tempDir)

        let now = Self.now
        let countdownPush = CountdownPush.countdown(key: "k-tagpin", durationS: 600, senderTs: now, sender: Self.sender, seq: 10)
        var showPlan = Self.plan(countdownPush)
        showPlan.messageID = ID16(hi: 4, lo: 4)

        let photoBody = BodyEncoder.media([NotificationPictureTests.ref(size: 1000)], text: nil)
        let picture = try #require(NotificationPicture(try Body.parse(photoBody)))
        var showPicturePlan = showPlan
        showPicturePlan.picture = picture

        var showRebuiltPlan = showPlan
        showRebuiltPlan.shownSeq = 7

        var unsendRebuildPlan = showPlan
        unsendRebuildPlan.shownSeq = 9
        unsendRebuildPlan.sound = false
        unsendRebuildPlan.passive = true

        func makeOriginal(category: String = NotificationChoices.category) -> UNMutableNotificationContent {
            let c = UNMutableNotificationContent()
            c.categoryIdentifier = category
            c.threadIdentifier = "thread-1"
            c.userInfo = ["p": ["k": "m", "r": "thread-1", "s": 10, "rs": 8, "n": 1, "w": 0]]
            return c
        }

        let badTags: [String?] = [nil, "", "*"]
        for badTag in badTags {
            let shown = await NotificationPresenter.content(
                for: .show(showPlan),
                original: makeOriginal(),
                files: files,
                accountTag: badTag,
                testCenter: NotificationPresenter.TestCenter()
            )
            let shownTag = shown.userInfo[CountdownNotifications.accountTagKey] as? String
            #expect(shown.categoryIdentifier != CountdownNotifications.category)
            #expect(shownTag == nil)

            let picURL = tempDir.appending(path: "pic-\(UUID().uuidString).jpg")
            try NotificationPictureTests.jpeg(16, 16).write(to: picURL)
            let shownWithPicture = await NotificationPresenter.content(
                for: .show(showPicturePlan),
                original: makeOriginal(),
                files: files,
                picture: { _ in picURL },
                accountTag: badTag,
                testCenter: NotificationPresenter.TestCenter(previewsShow: { true })
            )
            let shownPicTag = shownWithPicture.userInfo[CountdownNotifications.accountTagKey] as? String
            #expect(shownWithPicture.categoryIdentifier != CountdownNotifications.category)
            #expect(shownPicTag == nil)

            let shownRebuilt = await NotificationPresenter.content(
                for: .show(showRebuiltPlan),
                original: makeOriginal(),
                files: files,
                accountTag: badTag,
                testCenter: NotificationPresenter.TestCenter()
            )
            let shownRebuiltTag = shownRebuilt.userInfo[CountdownNotifications.accountTagKey] as? String
            #expect(shownRebuilt.categoryIdentifier != CountdownNotifications.category)
            #expect(shownRebuiltTag == nil)

            let captured = CapturedDeliveredRequests()
            let unsendCenter = NotificationPresenter.TestCenter(
                deliveredRows: { [DeliveredRow(identifier: "row-1", thread: "thread-1", seq: 10)] },
                addRequest: { req in captured.append(req) }
            )
            _ = await NotificationPresenter.content(
                for: .unsend(thread: "thread-1", seq: 10, rebuild: unsendRebuildPlan),
                original: makeOriginal(),
                files: files,
                accountTag: badTag,
                testCenter: unsendCenter
            )
            let rebuiltRequests = captured.snapshot()
            try #require(rebuiltRequests.count == 1)
            let rebuilt = rebuiltRequests[0]
            #expect(rebuilt.identifier == "row-1")
            #expect(rebuilt.categoryIdentifier != CountdownNotifications.category)
            #expect(rebuilt.accountTag == nil)
        }

        let validShown = await NotificationPresenter.content(
            for: .show(showPlan),
            original: makeOriginal(),
            files: files,
            accountTag: Self.accountTag,
            testCenter: NotificationPresenter.TestCenter()
        )
        let validShownTag = validShown.userInfo[CountdownNotifications.accountTagKey] as? String
        #expect(validShown.categoryIdentifier == CountdownNotifications.category)
        #expect(validShownTag == Self.accountTag)

        let validPicURL = tempDir.appending(path: "pic-valid-\(UUID().uuidString).jpg")
        try NotificationPictureTests.jpeg(16, 16).write(to: validPicURL)
        let validShownPic = await NotificationPresenter.content(
            for: .show(showPicturePlan),
            original: makeOriginal(),
            files: files,
            picture: { _ in validPicURL },
            accountTag: Self.accountTag,
            testCenter: NotificationPresenter.TestCenter(previewsShow: { true })
        )
        let validShownPicTag = validShownPic.userInfo[CountdownNotifications.accountTagKey] as? String
        #expect(validShownPic.categoryIdentifier == CountdownNotifications.category)
        #expect(validShownPicTag == Self.accountTag)

        let validCaptured = CapturedDeliveredRequests()
        let validUnsendCenter = NotificationPresenter.TestCenter(
            deliveredRows: { [DeliveredRow(identifier: "row-valid", thread: "thread-1", seq: 10)] },
            addRequest: { req in validCaptured.append(req) }
        )
        _ = await NotificationPresenter.content(
            for: .unsend(thread: "thread-1", seq: 10, rebuild: unsendRebuildPlan),
            original: makeOriginal(),
            files: files,
            accountTag: Self.accountTag,
            testCenter: validUnsendCenter
        )
        let validRebuilt = validCaptured.snapshot()
        try #require(validRebuilt.count == 1)
        #expect(validRebuilt[0].categoryIdentifier == CountdownNotifications.category)
        #expect(validRebuilt[0].accountTag == Self.accountTag)
    }

    private static func makePresenterProcessFixture() async throws -> (
        world: NotificationsTests.World,
        tempDir: URL,
        nseFiles: CountdownNSEFiles,
        remover: RecordingPendingRemover,
        environment: MessagesSharedEnvironment,
        accountTag: String,
        targetClientID: ID16,
        targetKey: String,
        nowMs: UInt64
    ) {
        let nowMs = NotificationsTests.now
        let world = try NotificationsTests.World()
        _ = try CountdownTagKey.ensure(in: world.secrets)
        let accountTag = try #require(CountdownAccountTag.make(account: world.me.id, readingFrom: world.secrets))

        let tempDir = try Self.makeTempDir()
        let nseFiles = CountdownNSEFiles(directory: tempDir)
        let lock = CountdownEffectLock(lockDirectory: tempDir.appending(path: "locks", directoryHint: .isDirectory))
        let remover = RecordingPendingRemover()

        let targetClientID = Identifiers.makeClientID(nowMs: nowMs - 60_000)
        let targetKey = CountdownBody.key(conversation: world.dm, sender: world.ana.id, clientID: targetClientID)
        let record = CountdownVerificationRecord(
            accountTag: accountTag,
            key: targetKey,
            conversationID: world.dm.uuidString,
            senderID: world.ana.id.uuidString,
            seq: 10,
            fireServerMs: nowMs + 600_000,
            endServerMs: nowMs + 600_000,
            serverMinusWallMs: 0
        )
        try await CountdownNSEFiles.offMainThrowing {
            try nseFiles.writeVerification(record)
        }

        let api = try #require(URL(string: "https://example.invalid"))
        let environment = MessagesSharedEnvironment(
            keychain: KeychainConfiguration(
                bundlePrefix: "com.example.plain",
                appGroup: "TEAM.com.example.plain",
                sharedGroup: "TEAM.com.example.plain.shared"
            ),
            files: world.files,
            api: api,
            bundlePrefix: "com.example.plain",
            countdownRemoval: MessagesSharedEnvironment.CountdownRemoval(
                nseFiles: nseFiles,
                lock: lock,
                remover: remover,
                wallNowMs: { nowMs }
            )
        )
        return (world, tempDir, nseFiles, remover, environment, accountTag, targetClientID, targetKey, nowMs)
    }

    private static func makeCancelPushContent(
        world: NotificationsTests.World,
        targetClientID: ID16,
        seq: Int = 42
    ) throws -> UNMutableNotificationContent {
        let cancelBody = #"{"t":"text","text":"Cancelled","countdown_change":{"target":""#
            + targetClientID.uuidString.lowercased()
            + #"","cancel":true}}"#
        let reply = ReplyTarget(clientID: targetClientID, senderAccount: world.ana.id)
        let sealed = try world.seal(cancelBody, from: world.ana, in: world.dm, reply: reply)
        let content = UNMutableNotificationContent()
        content.userInfo = world.push(sealed, k: "m", conversation: world.dm, s: seq, rs: seq - 1)
        content.sound = .default
        content.interruptionLevel = .active
        content.categoryIdentifier = NotificationChoices.category
        content.threadIdentifier = PushRef.ref(pushSecret: world.pushSecret, conversation: world.dm)
        content.badge = 1
        return content
    }

    @Test func presenterProcessCancelPushWritesMarkAndRemovesPendingReminder() async throws {
        let fixture = try await Self.makePresenterProcessFixture()
        let tempDir = fixture.tempDir
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let push = try Self.makeCancelPushContent(world: fixture.world, targetClientID: fixture.targetClientID)
        let extensionSecrets = fixture.world.secrets.view(as: .appExtension)
        let nowMs = fixture.nowMs
        let result = await NotificationPresenter.process(
            push,
            environment: fixture.environment,
            secrets: extensionSecrets,
            fetch: { _ in nil },
            nowMs: { nowMs },
            testCenter: NotificationPresenter.TestCenter()
        )

        let nseFiles = fixture.nseFiles
        let accountTag = fixture.accountTag
        let marks = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: accountTag)
        }
        let expectedID = CountdownNotifications.reminderID(accountTag: accountTag, key: fixture.targetKey)
        let expectedConversation = fixture.world.dm.uuidString
        let shownConversation = result.userInfo[NotificationChoices.conversationKey] as? String
        let removerCalls = fixture.remover.calls

        #expect(result.title == "Ana")
        #expect(result.body == "Cancelled")
        #expect(shownConversation == expectedConversation)
        #expect(marks == Set([fixture.targetKey]))
        #expect(removerCalls == [[expectedID], [expectedID]])
    }

    @Test func presenterProcessCancelPushWhileSignedOutWritesNoMarkAndRemovesNothing() async throws {
        let fixture = try await Self.makePresenterProcessFixture()
        let tempDir = fixture.tempDir
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try MessagesSessionFile(signedIn: false, generation: 4, accountID: nil, deviceID: nil)
            .write(to: fixture.world.files.session)

        let push = try Self.makeCancelPushContent(world: fixture.world, targetClientID: fixture.targetClientID)
        let extensionSecrets = fixture.world.secrets.view(as: .appExtension)
        let nowMs = fixture.nowMs
        let checkProcessor = NotificationProcessor(
            secrets: extensionSecrets,
            files: fixture.world.files,
            fetch: { _ in nil },
            nowMs: { nowMs }
        )
        let isSignedOut = checkProcessor.isSessionSignedOut
        #expect(isSignedOut == true)

        let result = await NotificationPresenter.process(
            push,
            environment: fixture.environment,
            secrets: extensionSecrets,
            fetch: { _ in nil },
            nowMs: { nowMs },
            testCenter: NotificationPresenter.TestCenter()
        )

        let nseFiles = fixture.nseFiles
        let accountTag = fixture.accountTag
        let marks = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: accountTag)
        }
        let removerCalls = fixture.remover.calls

        #expect(result.badge == 0)
        #expect(result.body == NotificationChoices.genericBody)
        #expect(result.title.isEmpty)
        #expect(marks.isEmpty)
        #expect(removerCalls.isEmpty)
    }

    @Test func presenterProcessNonCountdownPushTouchesNothing() async throws {
        let fixture = try await Self.makePresenterProcessFixture()
        let tempDir = fixture.tempDir
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sealed = try fixture.world.seal(
            NotificationsTests.text("See you at 8"),
            from: fixture.world.ana,
            in: fixture.world.dm
        )
        let push = UNMutableNotificationContent()
        push.userInfo = fixture.world.push(sealed, k: "m", conversation: fixture.world.dm, s: 43, rs: 42)
        push.sound = .default
        push.interruptionLevel = .active
        push.categoryIdentifier = NotificationChoices.category
        push.threadIdentifier = PushRef.ref(pushSecret: fixture.world.pushSecret, conversation: fixture.world.dm)

        let extensionSecrets = fixture.world.secrets.view(as: .appExtension)
        let nowMs = fixture.nowMs
        let result = await NotificationPresenter.process(
            push,
            environment: fixture.environment,
            secrets: extensionSecrets,
            fetch: { _ in nil },
            nowMs: { nowMs },
            testCenter: NotificationPresenter.TestCenter()
        )

        let nseFiles = fixture.nseFiles
        let accountTag = fixture.accountTag
        let marks = await CountdownNSEFiles.offMain {
            nseFiles.markedKeys(accountTag: accountTag)
        }
        let removerCalls = fixture.remover.calls

        #expect(result.title == "Ana")
        #expect(result.body == "See you at 8")
        #expect(marks.isEmpty)
        #expect(removerCalls.isEmpty)
    }

    @Test func systemNotificationCenterMatchesOnlyTargetAccountTag() throws {
        func makeNotification(id: String, userInfo: [AnyHashable: Any]) throws -> UNNotification {
            let content = UNMutableNotificationContent()
            content.userInfo = userInfo
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
            let factory = NSSelectorFromString("notificationWithRequest:date:")
            let made = (UNNotification.self as AnyObject).responds(to: factory)
                ? (UNNotification.self as AnyObject).perform(factory, with: request, with: Date())?.takeUnretainedValue()
                : nil
            return try #require(made as? UNNotification)
        }

        let rows = try [
            makeNotification(id: "cd-a-1", userInfo: [CountdownNotifications.accountTagKey: "acctA"]),
            makeNotification(id: "cd-a-2", userInfo: [CountdownNotifications.accountTagKey: "acctA"]),
            makeNotification(id: "non-cd-1", userInfo: [NotificationChoices.conversationKey: "c1"]),
            makeNotification(id: "cd-b-1", userInfo: [CountdownNotifications.accountTagKey: "acctB"]),
        ]
        let matched = SystemNotificationCenter.deliveredIdentifiersMatching(accountTag: "acctA", in: rows)
        #expect(matched == ["cd-a-1", "cd-a-2"])
        let matchedEmpty = SystemNotificationCenter.deliveredIdentifiersMatching(accountTag: "", in: rows)
        let matchedWildcard = SystemNotificationCenter.deliveredIdentifiersMatching(accountTag: "*", in: rows)
        #expect(matchedEmpty.isEmpty)
        #expect(matchedWildcard.isEmpty)
    }

    /// The engine comes fresh from disk, never active and with no server time. The bundle must be
    /// posted before `respond(to:)` returns, as iOS may then suspend Plain.
    @Test func f3_coldBackgroundNotificationAnswerPostsBundleBeforeHandlerReturns() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "plain-cd-f3-cold-notif-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = FakeServer()
        let anaDir = tempDir.appending(path: "ana", directoryHint: .isDirectory)
        let benDir = tempDir.appending(path: "ben", directoryHint: .isDirectory)
        let benJournalDir = tempDir.appending(path: "ben-journal", directoryHint: .isDirectory)
        let anaSecrets = InMemorySecretStore()
        let benSecrets = InMemorySecretStore()

        let ana = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x",
            secrets: anaSecrets, directory: anaDir, sleep: CountdownEngineTests.fastSleep
        )
        let benWarm = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x",
            secrets: benSecrets, directory: benDir, sleep: CountdownEngineTests.fastSleep
        )
        try await ana.signUp(name: "ana", handle: "ana")
        try await benWarm.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        await benWarm.engine.setActive(true)
        try await eventually("Ana and warm Ben streams connect") {
            let a = await ana.probe.connection
            let b = await benWarm.probe.connection
            return a == .connected && b == .connected
        }

        let anaAccountStr = await ana.accountID
        let benAccountStr = await benWarm.accountID
        let benAccountID = try #require(ID16(uuidString: benAccountStr))
        _ = try await ana.engine.openConversation(withAccount: benAccountStr)
        let groupID = try await ana.engine.createGroup(name: "F3 Cold", memberAccountIDs: [benAccountStr])
        try await eventually("warm Ben receives group") {
            let convs = await benWarm.probe.conversations
            return convs.contains { $0.id == groupID }
        }

        let anaNow = await ana.engine.nowMs
        let cdID = Identifiers.makeClientID(nowMs: anaNow).uuidString
        let outgoing = OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")
        await ana.engine.send(OutgoingMessage(text: "Cold launch F3", countdown: outgoing), id: cdID, sentAt: Date(), conversationID: groupID)
        try await eventually("warm Ben receives countdown") {
            let items = await benWarm.engine.messages(conversationID: groupID, limit: 200).items
            return items.first { $0.id == cdID }?.countdown?.phase == .running
        }
        let warmItems = await benWarm.engine.messages(conversationID: groupID, limit: 200).items
        let benCdOpt = warmItems.first { $0.id == cdID }?.countdown
        let benCd = try #require(benCdOpt)
        let benTagOpt = CountdownAccountTag.make(account: benAccountID, readingFrom: benSecrets)
        let benTag = try #require(benTagOpt)
        let baseNowMs = await benWarm.engine.serverNowMs

        try await benWarm.engine.closeForTest()
        await benWarm.engine.closeStore()

        let coldServerTime = ServerTime()
        let coldConfig = MessagesEngineConfiguration(
            server: .dev,
            baseURL: Pair.base,
            directory: benDir,
            clientHeader: "ios/1/1",
            secrets: benSecrets,
            transport: server,
            shared: nil,
            trustNotification: nil,
            devAuthSecret: "x",
            sleep: CountdownEngineTests.fastSleep,
            countdownJournalDirectory: benJournalDir,
            serverTime: coldServerTime
        )
        let coldEngine = MessagesEngine(coldConfig)
        let coldJournal = CountdownIntakeJournal(directory: benJournalDir)
        await coldEngine.attachCountdownIntakeJournal(coldJournal)

        let coldClock = SystemCountdownClock(serverTime: coldServerTime)
        let fakePortClock = FakeClock(serverNowMs: baseNowMs, sampled: true, bootSession: 1)
        let coldRecordStore = FakeRecordStore()
        let coldFacts = EngineCountdownFacts(
            engine: coldEngine,
            intakeJournal: coldJournal,
            clock: coldClock,
            tapReadTimeoutSeconds: 10,
            isForeground: { false }
        )
        let coldRunner = CountdownEffectsRunner(
            notifications: FakeNotificationCenter(clock: fakePortClock),
            activityKit: FakeActivityKit(clock: fakePortClock, recordStore: coldRecordStore),
            recordStore: coldRecordStore,
            clock: coldClock,
            lock: CountdownEffectLock(),
            facts: coldFacts,
            scheduleBoundaryTimer: false
        )
        await coldEngine.attachCountdownEffects(coldRunner)

        defer {
            Task {
                await coldRunner.stop()
                await coldEngine.closeStore()
                await ana.engine.setActive(false)
            }
        }

        let activeBefore = await coldEngine.active
        let outboxBefore = await coldEngine.outboxTask
        let sampledBefore = coldServerTime.sampledNowMs()
        #expect(activeBefore == false)
        #expect(outboxBefore == nil)
        #expect(sampledBefore == nil)

        let delegate = await MainActor.run {
            let coldService = MessagesService(backend: coldEngine)
            return MessagesNotifications(
                service: coldService,
                secrets: benSecrets,
                environment: nil,
                outbox: nil,
                registerForRemote: {},
                keepAlive: { {} },
                open: { _ in },
                effectsRunner: coldRunner
            )
        }

        let postedBeforeIDs = await server.postedBundleClientIDs
        let postedBefore = Set(postedBeforeIDs)
        let response = MessagesNotifications.ReceivedResponse(
            category: CountdownNotifications.category,
            conversation: groupID,
            thread: "",
            action: CountdownNotifications.answerIn,
            message: cdID,
            countdownKey: benCd.key,
            senderAccountID: anaAccountStr,
            accountTag: benTag,
            identifier: "push-cold-in-1"
        )

        await delegate.respond(to: response)

        let postedOnReturnIDs = await server.postedBundleClientIDs
        let postedOnReturn = Set(postedOnReturnIDs)
        let coldStoreOpt = await coldEngine.store
        let coldStore = try #require(coldStoreOpt)
        let actions = try await CountdownActionStore.readActions(
            accountTag: benTag,
            key: benCd.key,
            from: coldStore.base
        )
        try #require(actions.count == 1)
        let action = actions[0]
        #expect(action.value == .going)
        let sentSeq: UInt64
        if case .sent(let seq) = action.sentState { sentSeq = seq } else { sentSeq = 0 }
        #expect(sentSeq > 0)
        let clientID = try #require(ID16(uuidString: action.clientID))
        #expect(postedOnReturn.contains(clientID))
        #expect(!postedBefore.contains(clientID))

        let activeAfter = await coldEngine.active
        let outboxAfter = await coldEngine.outboxTask
        #expect(activeAfter == false)
        #expect(outboxAfter == nil)

        await coldRunner.stop()
        await coldEngine.closeStore()
        await ana.engine.setActive(false)
    }
    #endif

    @Test func fallbackHasNoButtons() {
        #expect(NotificationPlan.generic.countdown == nil)
    }

    @Test func timeLeftWords() {
        #expect(CountdownWords.left(ms: 30_000) == "Less than a minute")
        #expect(CountdownWords.left(ms: 600_000) == "10 min")
        #expect(CountdownWords.left(ms: 3_600_000) == "1 hr")
        #expect(CountdownWords.left(ms: 3_900_000) == "1 hr 5 min")
    }
}

#if os(iOS)
private final class CapturedDeliveredRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [NotificationPresenter.TestDeliveredRequest] = []

    func append(_ request: NotificationPresenter.TestDeliveredRequest) {
        lock.lock(); defer { lock.unlock() }
        items.append(request)
    }

    func snapshot() -> [NotificationPresenter.TestDeliveredRequest] {
        lock.lock(); defer { lock.unlock() }
        return items
    }
}
#endif

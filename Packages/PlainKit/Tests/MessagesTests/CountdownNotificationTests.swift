import Foundation
@testable import Messages
import MessagesCore
import Testing
import UserNotifications

/// Countdowns in notifications (docs/research/chat-timer-plan.md §5.2, §13.3, §14 S13, S14, L1,
/// §14.8 R1, R14; build/l2-design-plan.md §5.6, §6.3 ruling #6): 3-part account-scoped reminder
/// IDs, legacy 2-part parsing & cleanup, extension removals, and row actions that answer nothing.
@Suite struct CountdownNotificationTests {
    static let conversation = ID16(hi: 9, lo: 9)
    static let sender = ID16(hi: 1, lo: 1)
    static let accountTag = "acctTag1"

    static func pendingReminder(
        key: String, accountTag: String? = accountTag, sender: ID16 = sender, seq: UInt64 = 10, end: UInt64 = 2_000_000
    ) -> UNNotificationRequest {
        let c = UNMutableNotificationContent()
        c.userInfo = [
            NotificationChoices.conversationKey: conversation.uuidString, CountdownNotifications.keyKey: key,
            CountdownNotifications.senderKey: sender.uuidString, CountdownNotifications.seqKey: NSNumber(value: seq),
            CountdownNotifications.endKey: NSNumber(value: end),
        ]
        let identifier = accountTag.map { CountdownNotifications.reminderID(accountTag: $0, key: key) }
            ?? (CountdownNotifications.reminderPrefix + key)
        return UNNotificationRequest(
            identifier: identifier, content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false)
        )
    }

    /// Now, and a moment after the reminders above would fire.
    static var now: UInt64 { UInt64(Date().timeIntervalSince1970 * 1000) }
    static var afterFire: UInt64 { now + 700_000 }

    static func plan(_ countdown: CountdownPush) -> NotificationPlan {
        var p = NotificationPlan(title: "Ana", body: "x", subtitle: nil, sound: true, passive: false)
        p.conversation = conversation
        p.countdown = countdown
        return p
    }

    /// §13.3 / ruling #6: 3-part account-scoped reminder IDs and legacy 2-part parsing.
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

    /// Ruling #6: legacy 2-part IDs left from pre-L2 builds are removed on launch and sign-out
    /// while leaving the current account's 3-part armed reminder untouched on launch.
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

        // Seed legacy 2-part pending and delivered notifications (accountTag == "").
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

        // Launch removes both legacy 2-part notifications and arms the 3-part active reminder.
        await env.runner.handleLaunch()
        await env.runner.waitUntilIdle()

        let expectedScopedID = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "active1")
        let pendingIDsAfterLaunch = env.notifications.pendingSnapshot().map { $0.id }
        #expect(pendingIDsAfterLaunch == [expectedScopedID])
        #expect(env.notifications.deliveredSnapshot().isEmpty)

        // Seed another legacy 2-part ID and verify sign-out clears both 3-part and legacy 2-part IDs.
        try await env.notifications.add(legacyPendingPayload)
        await env.runner.handleSignOut(accountTag: Self.accountTag)
        await env.runner.waitUntilIdle()

        #expect(env.notifications.pendingSnapshot().isEmpty)
        #expect(env.notifications.deliveredSnapshot().isEmpty)
    }

    /// §13.3 / §14.8 R14: a notification row action that answers nothing (countdown already ended
    /// or stopped) sets `rowAnsweredNothing` and removes the stale delivered row.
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

        // Answering In on a row whose countdown already ended answers nothing -> delivered row goes.
        await env.runner.handleAnswer(.going, for: "k1", fromRow: true)
        await env.runner.waitUntilSettled()

        #expect(env.notifications.deliveredSnapshot().isEmpty)
        #expect(env.rulesHit.contains(CountdownEffectsRule.rowRemoved))

        // Answering Can't on a row whose countdown is no longer answerable also removes the row
        // without leaving stopMark stuck.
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
    /// Notification action handler routes In/Late/Can't through the injected `effectsRunner` with
    /// `fromRow: true` and removes the stale row when the action answers nothing.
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

    /// L2 r1 #11: Can't tapped on the incoming countdown message's notification (non-reminder
    /// identifier, not `countdown.<tag>.<key>`) must NOT mark an unrang reminder as `.consumed`,
    /// so a later In can still arm; and a rejected tap on that incoming notification removes it
    /// by its real identifier.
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
            identifier: incomingPushID
        ))

        #expect(env.facts.localState(for: "k1").stopMark == true)
        #expect(env.facts.localState(for: "k1").rem == .none)

        // A later In lifts the stop and arms the reminder because it never rang.
        await env.runner.handleAnswer(.going, for: "k1", fromRow: false)
        await env.runner.waitUntilSettled()
        #expect(env.facts.localState(for: "k1").rem == .armed)
        #expect(env.notifications.pendingSnapshot().count == 1)

        // A rejected tap on an incoming message notification removes that row by its real ID.
        env.facts.setAnswerHandler { _, _, _, _ in .ignoredLate }
        let staleIncomingID = "push-msg-uuid-2"
        await delegate.respond(to: .init(
            category: CountdownNotifications.category,
            conversation: "c1",
            thread: "t1",
            action: CountdownNotifications.answerIn,
            message: "m1",
            countdownKey: "k1",
            identifier: staleIncomingID
        ))
        #expect(env.notifications.removedDeliveredIdentifiers.contains(staleIncomingID))
    }

    /// L3b step 4 pin: a notification tap whose `accountTagKey` belongs to another account is
    /// ignored BEFORE touching the journal, local state, or answers — both for In/Late and Can't.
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
        // Foreign-tag In tap (on incoming push notification carrying accountTagKey != signed-in tag).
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
        // Foreign-tag Can't tap (also must NOT set stopMark, touch journal, or record any answer).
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
    #endif

    /// R1: a cancel removes only its own countdown's reminder (3-part or legacy 2-part), from the
    /// same sender in the same chat, with a higher seq, before the stored end.
    @Test func cancelRemovesOnlyMatching() {
        let id1 = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "k1")
        let pending = [Self.pendingReminder(key: "k1"), Self.pendingReminder(key: "k2")]
        let cancel = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 11, isCancel: true))
        #expect(CountdownNotifications.removals(for: cancel, pending: pending, nowMs: Self.now) == [id1])
        // Legacy 2-part pending request is also matched by userInfo key.
        let legacyPending = [Self.pendingReminder(key: "k1", accountTag: nil)]
        #expect(CountdownNotifications.removals(for: cancel, pending: legacyPending, nowMs: Self.now) == ["countdown.k1"])
        // An extension never removes.
        let extend = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 11, isCancel: false))
        #expect(CountdownNotifications.removals(for: extend, pending: pending, nowMs: Self.now).isEmpty)
        // Someone else's "cancel", an older seq, or one that arrives after the end: nothing.
        let other = Self.plan(.change(targetKey: "k1", sender: ID16(hi: 2, lo: 2), seq: 11, isCancel: true))
        #expect(CountdownNotifications.removals(for: other, pending: pending, nowMs: Self.now).isEmpty)
        let older = Self.plan(.change(targetKey: "k1", sender: Self.sender, seq: 9, isCancel: true))
        #expect(CountdownNotifications.removals(for: older, pending: pending, nowMs: Self.now).isEmpty)
        #expect(CountdownNotifications.removals(for: cancel, pending: pending, nowMs: Self.afterFire).isEmpty)
        // A reminder missing what the check needs is never removed.
        let bare = UNNotificationRequest(identifier: id1, content: UNNotificationContent(), trigger: nil)
        #expect(CountdownNotifications.removals(for: cancel, pending: [bare], nowMs: Self.now).isEmpty)
    }

    /// L1: a newer countdown of the same sender in the same chat removes the older's reminder.
    @Test func replacementRemovesOnlyOlder() {
        let oldID = CountdownNotifications.reminderID(accountTag: Self.accountTag, key: "old")
        let pending = [Self.pendingReminder(key: "old", seq: 10)]
        let newer = Self.plan(.countdown(key: "new", durationS: 600, senderTs: 1, sender: Self.sender, seq: 12))
        #expect(CountdownNotifications.removals(for: newer, pending: pending, nowMs: Self.now) == [oldID])
        let earlier = Self.plan(.countdown(key: "new", durationS: 600, senderTs: 1, sender: Self.sender, seq: 9))
        #expect(CountdownNotifications.removals(for: earlier, pending: pending, nowMs: Self.now).isEmpty)
        let someoneElse = Self.plan(.countdown(key: "new", durationS: 600, senderTs: 1, sender: ID16(hi: 3, lo: 3), seq: 12))
        #expect(CountdownNotifications.removals(for: someoneElse, pending: pending, nowMs: Self.now).isEmpty)
    }

    /// S13: In, Late, Can't answer without opening Plain (`options: []`), as Reply does.
    @Test func categoryButtonsOptions() {
        let category = CountdownNotifications.categories.first { $0.identifier == CountdownNotifications.category }
        let actionIdentifiers = category?.actions.map { $0.identifier }
        let allActionsEmptyOptions = category?.actions.allSatisfy { $0.options.isEmpty }
        #expect(actionIdentifiers == [CountdownNotifications.answerIn, CountdownNotifications.answerLate, CountdownNotifications.answerOut])
        #expect(allActionsEmptyOptions == true)
        #expect(CountdownNotifications.answer(forAction: CountdownNotifications.answerLate) == .late)
        // The sender's Nudge opens Plain.
        let mine = CountdownNotifications.categories.first { $0.identifier == CountdownNotifications.senderReminderCategory }
        #expect(mine?.actions.first?.options.contains(.foreground) == true)
    }

    /// The buttons and "10 min" only while it runs by the sender's clock; the key, sender, and account tag always.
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

    /// S14: the generic row carries no countdown buttons.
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

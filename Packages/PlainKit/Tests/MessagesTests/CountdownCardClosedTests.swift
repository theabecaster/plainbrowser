import Foundation
@testable import Messages
import MessagesCore
import PlainShared
import Testing

/// A countdown card while Plain is closed (countdown-card-closed): the notification extension
/// writes the card's record from the push it decrypts, under Plain's own rules, and a running
/// Plain redraws the card from it. Each order of events the device showed or could show.
@Suite(.timeLimit(.minutes(1))) struct CountdownCardClosedTests {
    static let tag = "acctA"
    static let sender = ID16(uuidString: "6f1c2a90-1d2e-4c3b-8a9f-0123456789ab")!
    static let conversation = ID16(uuidString: "0b1c2a90-1d2e-4c3b-8a9f-0123456789ab")!
    static let message = ID16(uuidString: "0c1c2a90-1d2e-7c3b-8a9f-0123456789ab")!
    static let nowMs: UInt64 = 10_000_000

    static func plan(words: String? = "Game at 9", avatar: String? = nil, group: String? = nil, durationS: UInt64 = 600) -> NotificationPlan {
        var p = NotificationPlan(title: "Ana", body: "Game at 9", subtitle: nil, sound: true, passive: true)
        p.conversation = conversation
        p.messageID = message
        p.sender = .init(accountID: sender, handle: "ana", name: "Ana", avatar: avatar)
        if let group { p.group = .init(name: group, avatar: nil, members: []) }
        p.countdown = .countdown(key: "k1", durationS: durationS, senderTs: nowMs - 1_000, sender: sender, seq: 3)
        p.countdownWords = words
        return p
    }

    static let always = CountdownNSERecord.Previews(always: true, whenUnlocked: false)
    static let whenUnlocked = CountdownNSERecord.Previews(always: false, whenUnlocked: true)

    static func apply(
        _ plan: NotificationPlan?, store: any CountdownRecordStoreLike, previews: CountdownNSERecord.Previews = whenUnlocked,
        signedIn: Bool = true, marked: Set<String> = [], avatars: URL? = nil, tag: String? = tag
    ) async -> CountdownNSERecord.Outcome {
        await CountdownNSERecord.apply(
            plan: plan, accountTag: tag, store: store, gate: CountdownWriteGate(), previews: { previews }, sameSession: { signedIn }, stillShows: { signedIn },
            markedKeys: { marked }, avatars: avatars, wallNowMs: nowMs,
            lockWait: .seconds(1)
        )
    }

    // MARK: What the extension writes

    @Test func whenUnlockedWritesWordsNameAndFaceMarkedPrivate() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(group: "Squad"), store: store) == .wrote)
        let r = try? #require(store.record(for: "k1"))
        #expect(r?.words == .full && r?.label == "Game at 9" && r?.senderName == "Ana")
        #expect(r?.accountTag == Self.tag && r?.buttons == true && r?.isMine == false)
        #expect(r?.face?.sensitive == true && r?.face?.initial == "A" && r?.face?.group == "Squad")
        #expect(r?.face?.wash == CountdownCardFace.wash(forAccount: Self.sender.uuidString))
    }

    @Test func alwaysWritesTheFaceNotPrivate() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store, previews: Self.always) == .wrote)
        #expect(store.record(for: "k1")?.face?.sensitive == false)
    }

    @Test func aHiddenMessageOrHideMediaWritesNothing() async {
        let store = FakeRecordStore()
        // The composer leaves `countdownWords` out for a hidden message and for Hide Media.
        #expect(await Self.apply(Self.plan(words: nil), store: store) == .nothing)
        #expect(store.record(for: "k1") == nil)
    }

    @Test func aCountdownPastItsEndWritesNothing() async {
        let store = FakeRecordStore()
        let ended = Self.plan(durationS: 0)
        // Past the end and its margin: a late push.
        let outcome = await CountdownNSERecord.apply(
            plan: ended, accountTag: Self.tag, store: store, gate: CountdownWriteGate(), previews: { Self.whenUnlocked }, sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs + CountdownChoices.nseRecordEndMarginMs + 1,
            lockWait: .seconds(1)
        )
        #expect(outcome == .nothing)
    }

    @Test func aCancelledCountdownWritesNothing() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store, marked: ["k1"]) == .nothing)
    }

    @Test func onlyAPhotoAlreadyInTheAppGroupIsUsed() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-closed-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = String(repeating: "ab", count: 32)
        let store = FakeRecordStore()
        // Not there: the initial.
        #expect(await Self.apply(Self.plan(avatar: name), store: store, avatars: dir) == .wrote)
        #expect(store.record(for: "k1")?.face?.photo == nil)
        // There: its id and file.
        try Data([1]).write(to: dir.appending(path: name))
        let store2 = FakeRecordStore()
        #expect(await Self.apply(Self.plan(avatar: name), store: store2, avatars: dir) == .wrote)
        #expect(store2.record(for: "k1")?.face?.photo?.id == name)
        #expect(store2.record(for: "k1")?.face?.photo?.source == dir.appending(path: name).path)
    }

    // MARK: Plain's record wins, other accounts are left alone

    @Test func neverOverwritesARecordPlainWrote() async throws {
        let store = FakeRecordStore()
        var plains = CountdownRecordContent(
            rev: 7, accountTag: Self.tag, key: "k1", conversationID: "c", messageID: "m", words: .redacted, label: nil,
            senderName: nil, startServerMs: 1, selection: nil, buttons: false, serverMinusWallMs: 0, goingNames: [], isMine: false
        )
        plains.rev = 7
        try await store.write(revCounter: 7, records: ["k1": plains])
        #expect(await Self.apply(Self.plan(), store: store) == .nothing)
        #expect(store.record(for: "k1") == plains)
    }

    @Test func aRecordOfAnotherAccountIsLeft() async throws {
        let store = FakeRecordStore()
        var other = CountdownRecordContent(
            rev: 1, accountTag: "acctB", key: "k1", conversationID: "c", messageID: "m", words: .full, label: "B's",
            senderName: "Bo", startServerMs: 1, selection: nil, buttons: true, serverMinusWallMs: 0, goingNames: [], isMine: false
        )
        other.face = CountdownRecordFace(photo: nil, initial: "B", wash: 0, group: nil, sensitive: false)
        try await store.write(revCounter: 1, records: ["k1": other])
        #expect(await Self.apply(Self.plan(), store: store) == .nothing)
        #expect(store.record(for: "k1") == other)
        // Never redacts only this account's records.
        #expect(await Self.apply(nil, store: store, previews: .never) == .nothing)
        #expect(store.record(for: "k1") == other)
    }

    // MARK: Never

    @Test func neverWritesNothingAndTakesTheWordsOffEveryRecordOfTheAccount() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        #expect(await Self.apply(Self.plan(), store: store, previews: .never) == .redacted)
        let r = store.record(for: "k1")
        #expect(r?.words == .redacted && r?.label == nil && r?.senderName == nil && r?.face == nil && r?.shortLabel == nil)
        // A second push under Never changes nothing more.
        #expect(await Self.apply(Self.plan(), store: store, previews: .never) == .nothing)
    }

    // MARK: Checked again under the lock

    /// When Unlocked when the extension decides, Never by the time it wrote: the setting is read
    /// again right after the write (never with the lock held), and the words go at once.
    @Test func aSettingSwitchedDuringTheWriteTakesTheWordsOff() async {
        let store = FakeRecordStore()
        let reads = Counter()
        let outcome = await CountdownNSERecord.apply(
            plan: Self.plan(), accountTag: Self.tag, store: store, gate: CountdownWriteGate(),
            previews: { reads.next() == 0 ? Self.whenUnlocked : .never }, sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs,
            lockWait: .seconds(1)
        )
        #expect(outcome == .wrote)
        let r = store.record(for: "k1")
        #expect(r?.words == .redacted && r?.label == nil && r?.senderName == nil && r?.face == nil)
    }

    /// Always when it decides, When Unlocked after: the record stays, marked private.
    @Test func aSwitchToWhenUnlockedDuringTheWriteMarksThePhotoPrivate() async {
        let store = FakeRecordStore()
        let reads = Counter()
        _ = await CountdownNSERecord.apply(
            plan: Self.plan(), accountTag: Self.tag, store: store, gate: CountdownWriteGate(),
            previews: { reads.next() == 0 ? Self.always : Self.whenUnlocked }, sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs,
            lockWait: .seconds(1)
        )
        #expect(store.record(for: "k1")?.face?.sensitive == true)
        #expect(store.record(for: "k1")?.label == "Game at 9")
    }

    /// Hidden, Hide Media or blocked after the decision (the fresh trust snapshot says so under
    /// the lock), or the countdown cancelled meanwhile (the extension's mark): nothing lands.
    @Test func aPlanThatNoLongerShowsLandsNothing() async {
        let store = FakeRecordStore()
        let gone = await CountdownNSERecord.apply(
            plan: Self.plan(), accountTag: Self.tag, store: store, gate: CountdownWriteGate(), previews: { Self.whenUnlocked }, sameSession: { true }, stillShows: { false },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs,
            lockWait: .seconds(1)
        )
        #expect(gone == .nothing)
        let marks = Counter()
        let cancelled = await CountdownNSERecord.apply(
            plan: Self.plan(), accountTag: Self.tag, store: store, gate: CountdownWriteGate(), previews: { Self.whenUnlocked }, sameSession: { true }, stillShows: { true },
            markedKeys: { marks.next() == 0 ? ["k1"] : ["k1"] }, avatars: nil, wallNowMs: Self.nowMs,
            lockWait: .seconds(1)
        )
        #expect(cancelled == .nothing)
        #expect(store.record(for: "k1") == nil)
    }

    /// A records file that is there but cannot be decoded is never written over (it would drop
    /// every record in it).
    @Test func anUnreadableRecordsFileIsNeverWrittenOver() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-bad-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "countdowns.json")
        try Data("not json".utf8).write(to: url)
        let store = SystemCountdownRecordStore(url: url)
        #expect(await Self.apply(Self.plan(), store: store) == .nothing)
        #expect(try String(contentsOf: url, encoding: .utf8) == "not json")
    }

    /// Never by the time it wrote: every record of the account loses its words, not only the
    /// one written here (codex 2a-lock F3).
    @Test func aSwitchToNeverDuringTheWriteRedactsTheWholeAccount() async throws {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        var second = Self.plan()
        second.countdown = .countdown(key: "k2", durationS: 600, senderTs: Self.nowMs - 1_000, sender: Self.sender, seq: 4)
        let reads = Counter()
        let outcome = await CountdownNSERecord.apply(
            plan: second, accountTag: Self.tag, store: store, gate: CountdownWriteGate(),
            previews: { reads.next() == 0 ? Self.whenUnlocked : .never }, sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs, lockWait: .seconds(1)
        )
        #expect(outcome == .wrote)
        #expect(store.record(for: "k1")?.words == .redacted && store.record(for: "k1")?.face == nil)
        #expect(store.record(for: "k2")?.words == .redacted && store.record(for: "k2")?.face == nil)
    }

    /// Plain wrote its own record for the key between the write and the second read: the
    /// extension's late re-mark leaves Plain's record alone (codex 2a-lock F5).
    @Test func theLateMarkNeverTouchesARecordPlainWroteSince() async throws {
        let store = FakeRecordStore()
        let reads = Counter()
        let outcome = await CountdownNSERecord.apply(
            plan: Self.plan(), accountTag: Self.tag, store: store, gate: CountdownWriteGate(),
            previews: {
                guard reads.next() > 0 else { return Self.always }
                // Plain's pass lands its own record (marked not private) before the re-read.
                var plains = await store.readAll().records["k1"]!
                plains.label = "Plain's words"
                plains.face?.sensitive = false
                let landed = plains
                _ = try? await store.update { rev, records in
                    rev += 1
                    var r = landed
                    r.rev = rev
                    records["k1"] = r
                }
                return Self.whenUnlocked
            },
            sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs, lockWait: .seconds(1)
        )
        #expect(outcome == .wrote)
        #expect(store.record(for: "k1")?.label == "Plain's words")
        #expect(store.record(for: "k1")?.face?.sensitive == false)
    }

    /// The hand-back's deadline closes the gate: a write not yet inside it never lands, and a
    /// correction after it is not tried (codex 2a-lock F2).
    @Test func aClosedGateWritesNothing() async {
        let store = FakeRecordStore()
        let gate = CountdownWriteGate()
        gate.close()
        let outcome = await CountdownNSERecord.apply(
            plan: Self.plan(), accountTag: Self.tag, store: store, gate: gate,
            previews: { Self.whenUnlocked }, sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs, lockWait: .seconds(1)
        )
        #expect(outcome == .nothing)
        #expect(store.record(for: "k1") == nil)
        // Closed after the write, before the second read: the late correction writes nothing.
        let later = CountdownWriteGate()
        let reads = Counter()
        _ = await CountdownNSERecord.apply(
            plan: Self.plan(), accountTag: Self.tag, store: store, gate: later,
            previews: {
                if reads.next() == 0 { return Self.whenUnlocked }
                later.close()
                return .never
            },
            sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs, lockWait: .seconds(1)
        )
        #expect(store.record(for: "k1")?.words == .full)
    }

    /// The real store: the synchronous write waits for the lock no longer than asked while
    /// another holder has it, and writes nothing then; once the lock is free it writes.
    @Test func theSynchronousWriteIsBoundedByItsWait() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-now-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let lockURL = try #require(store.lockURL)
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let other = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        #expect(other >= 0)
        guard case let .locked(hold) = SharedFileLock.tryLock(fd: other, reason: "test holder") else {
            Issue.record("test holder had no lock"); close(other); return
        }
        let started = ContinuousClock.now
        let blocked: Bool? = store.updateCheckedNow(wait: .milliseconds(200), gate: CountdownWriteGate(), precheck: { true }) { rev, _ in
            rev += 1
            return true
        }
        #expect(blocked == nil)
        #expect(ContinuousClock.now - started < .seconds(2))
        hold.release()
        close(other)
        let wrote: Bool? = store.updateCheckedNow(wait: .milliseconds(200), gate: CountdownWriteGate(), precheck: { true }) { rev, records in
            rev += 1
            records["k9"] = nil
            return true
        }
        #expect(wrote == true)
    }

    // MARK: Deleted after it ends, the next time Plain or the extension runs

    /// The moment the card's own end passes (zero, then 15 minutes of "Now", on the server's
    /// clock through the record's offset), relative to `nowMs`.
    static let overAtMs = nowMs - 1_000 + 600_000 + UInt64(CountdownChoices.settleSeconds) * 1_000

    static func chatPush(_ countdown: CountdownPush? = nil, sender id: ID16 = sender) -> NotificationPlan {
        var p = NotificationPlan(title: "Ana", body: "hi", subtitle: nil, sound: true, passive: true)
        p.conversation = conversation
        p.messageID = message
        p.sender = .init(accountID: id, handle: "ana", name: "Ana", avatar: nil)
        p.countdown = countdown
        return p
    }

    static func push(
        _ plan: NotificationPlan?, store: any CountdownRecordStoreLike, atMs: UInt64,
        previews: CountdownNSERecord.Previews = whenUnlocked, marked: Set<String> = [], tag: String = tag
    ) async -> CountdownNSERecord.Outcome {
        await CountdownNSERecord.apply(
            plan: plan, accountTag: tag, store: store, gate: CountdownWriteGate(), previews: { previews },
            sameSession: { true }, stillShows: { true }, markedKeys: { marked }, avatars: nil,
            wallNowMs: atMs, lockWait: .seconds(1)
        )
    }

    /// The extension's record carries its card's own end and its sender.
    @Test func theRecordKeepsItsEndAndSender() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        #expect(store.record(for: "k1")?.overServerMs == Self.overAtMs)
        #expect(store.record(for: "k1")?.senderID == Self.sender.uuidString.lowercased())
    }

    /// Any push of the account after the end deletes the record; one before it does not, and
    /// takes no lock when there is nothing to do.
    @Test func anyPushAfterTheEndDeletesIt() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        store.clearWriteAttempts()
        #expect(await Self.push(Self.chatPush(), store: store, atMs: Self.overAtMs - 1) == .nothing)
        #expect(store.record(for: "k1") != nil)
        #expect(store.writeAttempts == 0)
        #expect(await Self.push(Self.chatPush(), store: store, atMs: Self.overAtMs) == .cleaned)
        #expect(store.record(for: "k1") == nil)
    }

    /// Plain never opened: two countdowns in a row. The second push deletes the first one's
    /// record (over by then) and writes its own.
    @Test func plainNeverOpenedTheSecondCountdownDeletesTheFirst() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        let later = Self.overAtMs + 60_000
        var second = Self.plan()
        second.countdown = .countdown(key: "k2", durationS: 600, senderTs: later, sender: Self.sender, seq: 9)
        #expect(await Self.push(second, store: store, atMs: later) == .wrote)
        #expect(store.record(for: "k1") == nil)
        #expect(store.record(for: "k2")?.label == "Game at 9")
    }

    /// A newer countdown of the same sender in the chat takes the old one's card over (replaced,
    /// cancelled or past zero; fix-countdown-after-zero): the old key's record becomes the new
    /// one's stand-in at once, so the card keeps words whichever of the server's move and this
    /// push lands first; never a moment with no record. Another sender's stays as it is.
    @Test func aTakeoverLeavesTheNewCountdownsStandInOnTheOldCard() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        let other = ID16(uuidString: "7f1c2a90-1d2e-4c3b-8a9f-0123456789ab")!
        var theirs = Self.plan()
        theirs.sender = .init(accountID: other, handle: "bo", name: "Bo", avatar: nil)
        theirs.countdown = .countdown(key: "k2", durationS: 600, senderTs: Self.nowMs, sender: other, seq: 4)
        #expect(await Self.push(theirs, store: store, atMs: Self.nowMs) == .wrote)
        #expect(store.record(for: "k1")?.key == "k1")
        // Past zero, still in its "Now": taken over all the same.
        let pastZero = Self.nowMs + 700_000
        var next = Self.plan(words: "Round two")
        next.countdown = .countdown(key: "k3", durationS: 300, senderTs: pastZero, sender: Self.sender, seq: 5)
        #expect(await Self.push(next, store: store, atMs: pastZero) == .wrote)
        let standIn = store.record(for: "k1")
        #expect(standIn?.key == "k3" && standIn?.label == "Round two")
        #expect(standIn?.shownEndServerMs == pastZero + 300_000)
        #expect(standIn?.overServerMs == store.record(for: "k3")?.overServerMs)
        #expect(store.record(for: "k2")?.key == "k2")
        // The new one cancelled before any card shows it: its words leave the old card too.
        let cancel = Self.chatPush(.change(targetKey: "k3", sender: Self.sender, seq: 6, isCancel: true))
        #expect(await Self.push(cancel, store: store, atMs: pastZero + 1_000) == .cleaned)
        #expect(store.record(for: "k1") == nil && store.record(for: "k3") == nil)
        #expect(store.record(for: "k2") != nil)
    }

    /// A +5 of the new countdown reaches its stand-ins too, and a late one (after the old end
    /// had passed) still extends instead of deleting (codex 2a-final F2, F3).
    @Test func aPlusFiveReachesStandInsAndALateOneStillExtends() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        var next = Self.plan(words: "Round two")
        next.countdown = .countdown(key: "k3", durationS: 300, senderTs: Self.nowMs + 5_000, sender: Self.sender, seq: 5)
        #expect(await Self.push(next, store: store, atMs: Self.nowMs + 5_000) == .wrote)
        let over = store.record(for: "k3")?.overServerMs ?? 0
        // Delivered late: after the end it moves.
        let plus = Self.chatPush(.change(targetKey: "k3", sender: Self.sender, seq: 6, isCancel: false))
        #expect(await Self.push(plus, store: store, atMs: over + 1) == .cleaned)
        #expect(store.record(for: "k3")?.overServerMs == over + 300_000)
        #expect(store.record(for: "k1")?.key == "k3")
        #expect(store.record(for: "k1")?.overServerMs == over + 300_000)
        // The stand-in's drawn end stays: the server moves its card (codex 2a-final2).
        #expect(store.record(for: "k1")?.shownEndServerMs == Self.nowMs + 5_000 + 300_000)
    }

    /// A fourth +5 (refused by every fold, still a message) and a cancel after zero (refused too)
    /// change nothing: never kept past, nor cut during, the real end (codex 2a-final2).
    @Test func aRefusedPlusFiveOrLateCancelChangesNothing() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        let over = store.record(for: "k1")?.overServerMs ?? 0
        for seq in UInt64(10)...13 {
            _ = await Self.push(Self.chatPush(.change(targetKey: "k1", sender: Self.sender, seq: seq, isCancel: false)), store: store, atMs: Self.nowMs)
        }
        #expect(store.record(for: "k1")?.overServerMs == over + 3 * 300_000)
        let zero = over + 3 * 300_000 - UInt64(CountdownChoices.settleSeconds) * 1_000
        let cancel = Self.chatPush(.change(targetKey: "k1", sender: Self.sender, seq: 20, isCancel: true))
        #expect(await Self.push(cancel, store: store, atMs: zero) == .nothing)
        #expect(store.record(for: "k1") != nil)
    }

    /// Both at once (lead, 2026-12-16): a fresh extension record Plain has not read yet (one chat)
    /// stays, one in a chat deleted meanwhile (another chat) goes at once; once a full read of the
    /// queue passes the fresh one with no message for it, it goes too.
    @Test func plainKeepsOnlyAnUnreadRecordAndDeletesOnAStop() async throws {
        let env = FakeCountdownEnvironment(accountTag: Self.tag, serverNowMs: Self.nowMs)
        func record(_ key: String, chat: String) -> CountdownRecordContent {
            var r = CountdownRecordContent(
                rev: 1, accountTag: Self.tag, key: key, conversationID: chat, messageID: "m-\(key)", words: .full,
                label: "L", senderName: "Ana", startServerMs: Self.nowMs, selection: nil, buttons: true,
                serverMinusWallMs: 0, goingNames: [], isMine: false
            )
            r.overServerMs = Self.overAtMs
            r.fromExtension = true
            return r
        }
        var blockedOne = record("k4", chat: "c4")
        blockedOne.senderID = "7f1c2a90-1d2e-4c3b-8a9f-0123456789ab"
        var hiddenOne = record("k5", chat: "c5")
        hiddenOne.messageID = "m-hidden"
        try await env.recordStore.write(revCounter: 5, records: [
            "k1": record("k1", chat: "c1"), "k2": record("k2", chat: "c2"), "k3": record("k3", chat: "c3"),
            "k4": blockedOne, "k5": hiddenOne,
        ])
        env.facts.mutate {
            $0.deletedConversationIDs.insert("c2")
            $0.leftConversationIDs.insert("c3")
            $0.blockedAccountIDs.insert("7F1C2A90-1D2E-4C3B-8A9F-0123456789AB")
            $0.hiddenMessages.insert("c5/m-hidden")
        }
        await env.runner.runPassAndWait()
        #expect(env.recordStore.record(for: "k1") != nil)
        // Deleted, left, blocked, hidden: each goes at once, with no fold and no countdown row.
        for key in ["k2", "k3", "k4", "k5"] { #expect(env.recordStore.record(for: key) == nil) }
        // A full read reaches past it and brings no message: it goes.
        await env.facts.completeFullQueueDrain()
        await env.runner.runPassAndWait()
        #expect(env.recordStore.record(for: "k1") == nil)
    }

    /// Always when written, When Unlocked just after: the new record and its stand-ins are both
    /// marked private (codex 2a-final F7).
    @Test func aLateMarkReachesTheStandIns() async {
        let store = FakeRecordStore()
        _ = await Self.apply(Self.plan(), store: store, previews: Self.always)
        var next = Self.plan(words: "Round two")
        next.countdown = .countdown(key: "k3", durationS: 300, senderTs: Self.nowMs + 5_000, sender: Self.sender, seq: 5)
        let reads = Counter()
        _ = await CountdownNSERecord.apply(
            plan: next, accountTag: Self.tag, store: store, gate: CountdownWriteGate(),
            previews: { reads.next() == 0 ? Self.always : Self.whenUnlocked }, sameSession: { true }, stillShows: { true },
            markedKeys: { [] }, avatars: nil, wallNowMs: Self.nowMs + 5_000, lockWait: .seconds(1)
        )
        #expect(store.record(for: "k3")?.face?.sensitive == true)
        #expect(store.record(for: "k1")?.key == "k3" && store.record(for: "k1")?.face?.sensitive == true)
    }

    /// A takeover whose new countdown may not be written (hidden: no words): the old record goes.
    @Test func aTakeoverWithNoNewRecordDeletesTheOld() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        var hidden = Self.plan(words: nil)
        hidden.countdown = .countdown(key: "k3", durationS: 600, senderTs: Self.nowMs + 5_000, sender: Self.sender, seq: 5)
        #expect(await Self.push(hidden, store: store, atMs: Self.nowMs + 5_000) == .cleaned)
        #expect(store.record(for: "k1") == nil && store.record(for: "k3") == nil)
    }

    /// A cancel deletes its countdown's record; so does the extension's cancel or replace mark.
    @Test func aCancelOrAMarkDeletesTheRecord() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        let cancel = Self.chatPush(.change(targetKey: "k1", sender: Self.sender, seq: 4, isCancel: true))
        #expect(await Self.push(cancel, store: store, atMs: Self.nowMs) == .cleaned)
        #expect(store.record(for: "k1") == nil)
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        #expect(await Self.push(Self.chatPush(), store: store, atMs: Self.nowMs, marked: ["k1"]) == .cleaned)
        #expect(store.record(for: "k1") == nil)
    }

    /// A +5 moves the end by five minutes, once for a push delivered twice: never early.
    @Test func aPlusFiveMovesTheEndOnce() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        let plus = Self.chatPush(.change(targetKey: "k1", sender: Self.sender, seq: 6, isCancel: false))
        #expect(await Self.push(plus, store: store, atMs: Self.nowMs) == .cleaned)
        #expect(await Self.push(plus, store: store, atMs: Self.nowMs) == .nothing)
        #expect(store.record(for: "k1")?.overServerMs == Self.overAtMs + 300_000)
        #expect(await Self.push(Self.chatPush(), store: store, atMs: Self.overAtMs) == .nothing)
        #expect(store.record(for: "k1") != nil)
    }

    /// Only this account's records: another account's over record waits for its own account.
    @Test func anotherAccountsRecordsAreLeft() async throws {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store, tag: "acctB") == .wrote)
        #expect(await Self.push(Self.chatPush(), store: store, atMs: Self.overAtMs + 1) == .nothing)
        #expect(store.record(for: "k1")?.accountTag == "acctB")
    }

    /// Under Never the push also deletes what is over.
    @Test func neverAlsoDeletesWhatIsOver() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        #expect(await Self.push(Self.chatPush(), store: store, atMs: Self.overAtMs, previews: .never) == .redacted)
        #expect(store.record(for: "k1") == nil)
    }

    /// The record's offset places the end: a phone clock 2 minutes behind the server's deletes
    /// 2 minutes earlier on its own clock.
    @Test func overUsesTheRecordsOffset() {
        var r = CountdownRecordContent(
            rev: 1, accountTag: "a", key: "k", conversationID: "c", messageID: "m", words: .full, label: "L",
            senderName: "S", startServerMs: 0, selection: nil, buttons: true, serverMinusWallMs: 120_000,
            goingNames: [], isMine: false
        )
        r.overServerMs = 1_000_000
        #expect(!r.isOver(wallNowMs: 1_000_000 - 120_001))
        #expect(r.isOver(wallNowMs: 1_000_000 - 120_000))
        // No end of its own (an older record): its card's longest life.
        r.overServerMs = nil
        #expect(!r.isOver(wallNowMs: 8 * 3_600_000 - 120_001))
        #expect(r.isOver(wallNowMs: 8 * 3_600_000))
    }

    /// Plain's own records carry their end (the fold's, +5s counted) and sender.
    @Test func plainsRecordsKeepTheirEnd() {
        let fold = CountdownFoldSnapshot(
            key: "k", conversationID: "c", messageID: "m", thread: nil, title: "T", senderName: "Ana",
            senderAccountID: "6F1C2A90-1D2E-4C3B-8A9F-0123456789AB", isGroup: false, label: "L", seq: 1,
            startServerMs: 0, endServerMs: 900_000, state: .running, held: true, void: false, member: true,
            deleted: false, isMine: false, provisional: false, senderLeft: false, goingNames: [], isHidden: false,
            isMuted: false, senderBlocked: false, historyIncomplete: false
        )
        let r = CountdownEffects.withEnd(
            CountdownRecordContent(
                rev: 1, accountTag: "a", key: "k", conversationID: "c", messageID: "m", words: .full, label: "L",
                senderName: "Ana", startServerMs: 0, selection: nil, buttons: true, serverMinusWallMs: 0,
                goingNames: [], isMine: false
            ), fold
        )
        #expect(r.overServerMs == 900_000 + UInt64(CountdownChoices.settleSeconds) * 1_000)
        #expect(r.senderID == "6f1c2a90-1d2e-4c3b-8a9f-0123456789ab")
    }

    /// The real store: a deleted record's thumbnail goes, one another live record still names
    /// stays.
    @Test func aPictureStillNamedByALiveRecordStays() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-pic-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let id = String(repeating: "a", count: 64)
        let file = try #require(CountdownCardPhotos.url(in: photos, accountTag: Self.tag, photo: id))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file)
        func record(_ key: String, over: UInt64) -> CountdownRecordContent {
            var r = CountdownRecordContent(
                rev: 1, accountTag: Self.tag, key: key, conversationID: "c", messageID: "m", words: .full, label: "L",
                senderName: "Ana", startServerMs: 0, selection: nil, buttons: true, serverMinusWallMs: 0,
                goingNames: [], isMine: false
            )
            r.overServerMs = over
            r.face = CountdownRecordFace(photo: CountdownPhotoRef(id: id), initial: "A", wash: 0, group: nil, sensitive: true)
            return r
        }
        _ = store.updateCheckedNow(wait: .seconds(1), gate: CountdownWriteGate(), precheck: { true }) { rev, records in
            rev += 2
            records["k1"] = record("k1", over: 1_000)
            records["k2"] = record("k2", over: 5_000)
        }
        #expect(await Self.push(Self.chatPush(), store: store, atMs: 1_000) == .cleaned)
        #expect(store.peekRecords()?.keys.sorted() == ["k2"])
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(await Self.push(Self.chatPush(), store: store, atMs: 5_000) == .cleaned)
        #expect(store.peekRecords()?.isEmpty ?? true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Only on the phone

    static func excluded(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true
    }

    /// The records file and a thumbnail with its folder are never in a backup, after every write
    /// (each write makes a new file), and no temp copy stays.
    @Test func theCardFilesAreNeverInABackup() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-bak-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "countdowns.json")
        let store = SystemCountdownRecordStore(url: url)
        #expect(await Self.apply(Self.plan(), store: store) == .wrote)
        #expect(Self.excluded(url))
        var second = Self.plan()
        second.countdown = .countdown(key: "k2", durationS: 600, senderTs: Self.nowMs, sender: Self.sender, seq: 4)
        #expect(await Self.push(second, store: store, atMs: Self.nowMs) == .wrote)
        #expect(Self.excluded(url))
        let photos = try #require(store.photosURL)
        let thumb = try #require(CountdownCardPhotos.url(in: photos, accountTag: Self.tag, photo: String(repeating: "b", count: 64)))
        try CountdownCardThumbnail.publish(Data([1, 2, 3]), to: thumb)
        #expect(Self.excluded(thumb) && Self.excluded(photos))
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!names.contains(where: CountdownCardFiles.isTempName))
    }

    /// A temp copy left by a write cut short goes after an hour; a young one, or any other name,
    /// stays.
    @Test func leftoverTempCopiesGoAfterAnHour() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-tmp-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sub = dir.appending(path: "acctA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let uuid = UUID().uuidString
        let old = sub.appending(path: ".\(String(repeating: "c", count: 64)).jpg.plain-tmp-\(uuid)")
        let young = dir.appending(path: ".countdowns.json.plain-tmp-\(UUID().uuidString)")
        let other = dir.appending(path: ".countdowns.json.tmp-\(uuid)")
        for f in [old, young, other] { try Data([0]).write(to: f) }
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3_700)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3_700)], ofItemAtPath: other.path)
        CountdownCardLeftovers.remove(in: dir, depth: 1, olderThan: 3_600, now: now)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: young.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(!CountdownCardFiles.isTempName("countdowns.json"))
        #expect(!CountdownCardFiles.isTempName(".plain-tmp-\(uuid)"))
        #expect(!CountdownCardFiles.isTempName(".other.json.plain-tmp-\(uuid)"))
        #expect(CountdownCardFiles.isTempName(".countdowns.json.plain-tmp-\(uuid)"))
    }

    @Test func anAccountSwitchBeforeTheWriteLandsNothing() async {
        let store = FakeRecordStore()
        #expect(await Self.apply(Self.plan(), store: store, signedIn: false) == .nothing)
        #expect(await Self.apply(Self.plan(), store: store, tag: nil) == .nothing)
        #expect(await Self.apply(Self.plan(), store: store, tag: "*") == .nothing)
        #expect(store.record(for: "k1") == nil)
    }

    // MARK: Plain redraws the card from it

    static func pushedCard() -> CountdownCardSnapshot {
        CountdownCardSnapshot(
            id: "pushed-1", key: "k1", accountTag: tag, isPushed: true,
            content: CountdownCardContent(endServerMs: nowMs + 600_000, zero: false, stamp: 10_060),
            appliedStamp: 10_060, staleWallMs: nowMs + 600_000
        )
    }

    /// Draw first: the card is up with no record, the extension writes after, and Plain's pass
    /// (woken by the extension's word) redraws it with the words.
    @Test func drawFirstThenTheRecordRedrawsTheCard() async throws {
        let env = FakeCountdownEnvironment(accountTag: Self.tag, serverNowMs: Self.nowMs)
        env.activityKit.seedCard(Self.pushedCard())
        await env.runner.runPassAndWait()
        #expect(env.recordStore.record(for: "k1") == nil)
        #expect(await Self.apply(Self.plan(), store: env.recordStore) == .wrote)
        env.activityKit.clearUpdateCalls()
        await env.runner.runPassAndWait()
        #expect(env.activityKit.updateCalls.contains { $0.cardID == "pushed-1" })
        #expect(env.recordStore.record(for: "k1")?.words == .full)
    }

    /// Extension first: the record is there before the card; Plain's pass keeps it (no fold yet)
    /// and draws the card from it.
    @Test func extensionFirstTheCardDrawsTheRecord() async throws {
        let env = FakeCountdownEnvironment(accountTag: Self.tag, serverNowMs: Self.nowMs)
        #expect(await Self.apply(Self.plan(), store: env.recordStore) == .wrote)
        env.activityKit.seedCard(Self.pushedCard())
        await env.runner.runPassAndWait()
        #expect(env.recordStore.record(for: "k1")?.label == "Game at 9")
        #expect(env.activityKit.liveSnapshot().first?.drawn?.words == .full)
    }

    /// The extension killed before it wrote: the card keeps its ring until Plain has the message;
    /// nothing else breaks.
    @Test func extensionKilledLeavesTheRingUntilPlainHasTheMessage() async throws {
        let env = FakeCountdownEnvironment(accountTag: Self.tag, serverNowMs: Self.nowMs)
        env.activityKit.seedCard(Self.pushedCard())
        await env.runner.runPassAndWait()
        #expect(env.recordStore.record(for: "k1") == nil)
        #expect(!env.activityKit.liveSnapshot().isEmpty)
        #expect(env.activityKit.liveSnapshot().first?.drawn?.words != .full)
    }

    // MARK: The app's write, checked again under the lock (owner's item 2)

    /// A pass reads When Unlocked, the person switches to Never, the write must not land words.
    @Test func plainsWriteChecksTheSettingAgainUnderTheLock() async throws {
        let fold = CountdownEffectsRunnerTests.sampleFold()
        let env = CountdownEffectsRunnerTests.makeEnv(fold: fold)
        let unlocked = CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: false, showPreviewsWhenUnlocked: true)
        let never = CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: false, showPreviewsWhenUnlocked: false)
        // The pass's read says When Unlocked; every later read (the one under the lock) says Never.
        env.notifications.queueSettings([unlocked, never])
        await env.runner.runPassAndWait()
        let r = env.recordStore.record(for: fold.key)
        #expect(r == nil || r?.words == .redacted)
        #expect(r?.face == nil && r?.label == nil)
    }

    // MARK: Reminders under Never (owner's item 4)

    @Test func remindersUnderNeverAreNeutral() {
        let fold = CountdownEffectsCoreTests.fold(isGroup: true)
        var ctx = CountdownEffectsCoreTests.context(showPreviewsAlways: false)
        ctx.showPreviewsWhenUnlocked = false
        #expect(CountdownEffects.reminderRedacted(fold, ctx))
        let p = CountdownEffects.makeReminderPayload(
            fold: fold, accountTag: Self.tag, fireServerMs: Self.nowMs + 1, serverNowMs: Self.nowMs,
            redacted: true, neutral: CountdownEffects.previewsNever(ctx), minIntervalMs: 0
        )
        #expect(p.title == CountdownWords.countdown && p.body == CountdownWords.countdown && p.redacted)
        #expect(!p.body.contains(fold.senderName) && !p.title.contains("Game night"))
        // When Unlocked: words again.
        ctx.showPreviewsWhenUnlocked = true
        #expect(!CountdownEffects.reminderRedacted(fold, ctx))
    }

    /// A reminder scheduled with words is replaced with the neutral one once the setting is Never.
    @Test func aScheduledReminderIsReplacedWhenTheSettingTurnsNever() async throws {
        let fold = CountdownEffectsRunnerTests.sampleFold()
        let env = CountdownEffectsRunnerTests.makeEnv(fold: fold)
        env.facts.setLocalState(CountdownLocalState(), for: fold.key)
        await env.runner.runPassAndWait()
        // Recipients get a reminder only after In or Late: the sample fold answers In.
        guard let before = env.notifications.pendingSnapshot().first else { return }
        #expect(before.body.contains(fold.label))
        env.notifications.setSettings(CountdownNotificationSettings(authorizationAllowed: true, showPreviewsAlways: false, showPreviewsWhenUnlocked: false))
        await env.runner.runPassAndWait()
        let after = try #require(env.notifications.pendingSnapshot().first)
        #expect(after.body == CountdownWords.countdown)
        #expect(after.title == CountdownWords.countdown)
    }

    // MARK: Owed photos (owner's item 3)

    /// A folder that cannot be listed is not taken for empty: its photo stays and is owed.
    @Test func anUnlistableFolderIsNeverPruned() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-list-\(UUID().uuidString)", directoryHint: .isDirectory)
        let folder = dir.appending(path: "acctA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let photo = folder.appending(path: "keep.jpg")
        try Data([1]).write(to: photo)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let clean = CountdownCardPhotos.prune(in: dir, keeping: [CountdownCardPhotoName(accountTag: "acctB", photo: "other")])
        #expect(!clean)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(FileManager.default.fileExists(atPath: photo.path))
    }

    @Test func aPhotoThatCouldNotBeRemovedIsOwedAndRetried() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-cd-owed-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appending(path: "countdowns/photos/acctA").path)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = SystemCountdownRecordStore(url: dir.appending(path: "countdowns.json"))
        let photos = try #require(store.photosURL)
        let folder = photos.appending(path: "acctA", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stale = folder.appending(path: "old.jpg")
        try Data([1]).write(to: stale)
        // The folder refuses removals: the write still lands, the photo is owed.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        try await store.write(revCounter: 1, records: [:])
        #expect(FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: photos.appending(path: SystemCountdownRecordStore.owedName).path))
        // Removals work again: the next pass's repair takes it and clears the debt.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        await store.repairOwedPhotos()
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(!FileManager.default.fileExists(atPath: photos.appending(path: SystemCountdownRecordStore.owedName).path))
    }
}

/// Counts calls (the setting read before the lock, then under it).
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { defer { n += 1 }; return n } }
}

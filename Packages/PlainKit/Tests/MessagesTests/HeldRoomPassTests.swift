import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Synchronization
import Testing

extension MessagesEngine {
    /// A connect's pass, to its end.
    fileprivate func passForTest() async {
        resumeWaitingChats(isConnected: true)
        await scope?.waitingPass?.value
    }

    fileprivate var isPassing: Bool { scope?.waitingPass != nil }

    fileprivate func noteNoneAhead(of conversation: ID16) { scope?.commitsAhead[conversation] = (.max, []) }

    /// The same file under another lease, as after the store was lent out.
    fileprivate func changeStoreForTest() { scope?.store = scope?.store.map { SessionStore(base: $0.base) } }

    fileprivate var hasRoomTries: Bool { scope?.roomTries.isEmpty == false }

    /// As on the next launch: read from the store.
    fileprivate func forgetPins() { scope?.trust = TrustCache() }

    /// What is asked for from now on waits in line behind `gate`.
    fileprivate func holdLine(until gate: Gate) -> Task<Void, Never> {
        let previous = scope?.processGate
        let held = Task {
            await previous?.value
            await gate.wait()
        }
        scope?.processGate = held
        return held
    }

    fileprivate func isLast(_ task: Task<Void, Never>) -> Bool { scope?.processGate == task }
}

private actor Gate {
    private var isOpen = false
    private var waiting = [CheckedContinuation<Void, Never>]()

    func wait() async {
        if !isOpen { await withCheckedContinuation { waiting.append($0) } }
    }

    func open() {
        isOpen = true
        for w in waiting { w.resume() }
        waiting = []
    }
}

/// Going through what waits: at a connect, at an Accept, and with a store that does not answer.
extension HeldRoomTests {
    // MARK: A connect

    /// What it needed was not there yet: the full room is gone through again with the next connect,
    /// before its first row is refused.
    @Test func aConnectGoesThroughAFullRoomAgain() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote))
            try await fillCommits(phone, FixedChoices.messagesHeldCommitsPerConversation - 1, conversation: "'\(group.text)'", actor: "'s'")
            await take(phone, try group.said("first", by: group.first))
            #expect(try await count(phone, "held_envelope", "reason = 2") == 1)
            await phone.server.show(group.lists, of: group.ana)
            await phone.give(try await group.change(.demote))
            await phone.give(try group.said("second", by: group.first))
            await phone.engine.setActive(true)
            let text = group.text
            try? await eventually("both messages", seconds: 10) { await phone.me.said(in: text).count == 2 }
            #expect(await group.said() == ["first", "second"])
            #expect(try await group.state() == .active)
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 4)
        }
    }

    /// The connection came back while the pass of the one before still runs, and the chat that got
    /// no answer then has one now.
    @Test func aConnectDuringAPassIsNotForgotten() async throws {
        try await with { phone in
            var groups = [WaitingGroup]()
            for _ in 0..<2 {
                var group = try await WaitingGroup(phone)
                await take(phone, group.invitation)
                _ = try await group.change(.promote, by: group.first)
                await take(phone, try group.said("hello"))
                await phone.server.show(group.lists, of: group.ana)
                _ = try await phone.engine.refreshDevices(group.ana)
                groups.append(group)
            }
            groups.sort { $0.text < $1.text }
            await phone.server.refuse("\(groups[0].text)/commits", 503)
            await phone.server.holdCommits(true)
            let asked = await phone.server.commitsAsked
            await phone.engine.resumeWaitingChats(isConnected: true)
            try await eventually("the second chat is asked for") { await phone.server.commitsAsked == asked + 1 }
            await phone.server.refuse("\(groups[0].text)/commits", nil)
            for _ in 0..<3 { await phone.engine.resumeWaitingChats(isConnected: true) }
            await phone.server.holdCommits(false)
            try await eventually("no pass runs") { await !phone.engine.isPassing }
            #expect(await groups[0].said() == ["hello"])
            #expect(await groups[1].said() == ["hello"])
            // Three connects are one more pass.
            #expect(await phone.server.commitsAsked == asked + 2)
        }
    }

    /// What the extensions trust is read once a pass, not once a chat.
    @Test func aPassReadsWhatTheExtensionsTrustOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("group-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let phone = try await WaitingPhone.make(shared: MessagesSharedFiles(container: folder))
        for n in 0..<12 {
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try group.said("held \(n)"))
        }
        #expect(try await count(phone, "held_envelope", "1") == 12)
        let store = try #require(await phone.engine.store), reads = ReadCounter()
        try await store.read { db in db.trace { if $0.sql.contains("FROM hidden_mark") { reads.add() } } }
        await phone.engine.passForTest()
        try await store.read { db in db.trace(nil) }
        // One more may be of the rows taken just before, whose write still ran.
        #expect(reads.count <= 2)
        #expect(try await count(phone, "held_envelope", "1") == 12)
        await phone.stop()
    }

    // MARK: An Accept

    /// A header's chat misses a commit whose maker waits for the Accept: no row of it is here.
    @Test func theAcceptOfACommitsMakerLeavesThePlaceOfAHeader() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first), cat.invitation)
            let key = try await NewKey(of: group)
            _ = try await group.change(.promote, by: key.phone)
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount, conversation: "'\(group.text)'", sender: "'\(cat.ana.uuidString)'")
            await take(phone, try group.text("hello", from: cat.ana, cat.second))
            await take(phone, await cat.listRow())
            #expect(try await count(phone, "held_envelope", "reason = 4") == 1)
            #expect(await group.said() == [])
            await phone.engine.acceptCandidate(group.ana, verified: false)
            #expect(await group.said() == ["<unreadable>"])
            #expect(try await count(phone, "held_envelope", "reason = 4") == 0)
        }
    }

    // MARK: A store that does not answer

    enum Failure: CaseIterable, Sendable { case list, rows, write }

    /// An old commit that could not be read or stored was not tried, so its chat does not end.
    @Test(arguments: Failure.allCases, [false, true]) func whatTheStoreRefusesEndsNoWait(_ failure: Failure, _ isPass: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote), try group.said("first", by: group.first))
            #expect(try await group.waiting() == (1, 1))
            phone.clock.advance(40 * days)
            await phone.server.show(group.lists, of: group.ana)
            switch failure {
            // Gone for the readers; the writer still has it, by a view.
            case .list:
                try await phone.execute("ALTER TABLE held_commit RENAME TO held_commit_away")
                try await phone.execute("CREATE TEMP VIEW held_commit AS SELECT * FROM held_commit_away")
                try await phone.execute("CREATE TEMP TRIGGER held_commit_goes INSTEAD OF DELETE ON held_commit BEGIN DELETE FROM held_commit_away WHERE id = old.id; END")
            case .rows: try await phone.execute("ALTER TABLE held_commit RENAME COLUMN change TO change_away")
            case .write: try await phone.me.failWrites(.insert, on: "membership_change")
            }
            if isPass { await phone.engine.passForTest() } else { await phone.engine.resumeHeld(from: nil) }
            switch failure {
            case .list:
                try await phone.execute("DROP VIEW temp.held_commit")
                try await phone.execute("ALTER TABLE held_commit_away RENAME TO held_commit")
            case .rows: try await phone.execute("ALTER TABLE held_commit RENAME COLUMN change_away TO change")
            case .write: try await phone.me.healWrites(.insert, on: "membership_change")
            }
            #expect(try await group.waiting() == (1, 1))
            #expect(try await group.state() == .active)
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["first"])
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 3)
        }
    }

    // MARK: Rows that were stored without their version

    /// Their age was not judged when they came, so it is now, at the time they came.
    @Test(arguments: [50.0, 70]) func aRowWithoutItsVersionIsJudgedAtTheTimeItCame(_ late: Double) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try group.said("first"))
            phone.clock.advance(late * days)
            try await phone.execute("UPDATE held_envelope SET membership_version = NULL, received_at = \(phone.clock.now)")
            phone.clock.advance(300 * days)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            await take(phone, await group.listRow())
            #expect(await group.said() == (late < 61 ? ["first"] : []))
            #expect(try await group.failures() == (late < 61 ? [] : [3]))
            #expect(try await group.waiting().envelopes == 0)
        }
    }

    /// An Accept begins the wait for a group that is not here anew. That is not when the row came.
    @Test(arguments: [false, true]) func anAcceptMakesNoRowOlder(_ hasServerTime: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, try group.said("first", by: group.first))
            try await phone.execute("UPDATE held_envelope SET membership_version = NULL\(hasServerTime ? "" : ", server_at = NULL")")
            _ = try await NewKey(of: cat)
            phone.clock.advance(300 * days)
            let accepted = phone.clock.now
            await phone.engine.acceptCandidate(cat.ana, verified: false)
            #expect(try await count(phone, "held_envelope", "received_at >= \(accepted)") == 1)
            phone.clock.advance(days)
            await take(phone, group.invitation)
            #expect(await group.said() == ["first"])
            #expect(try await group.failures() == [])
        }
    }

    // MARK: The last members of a chat that ended

    enum End: CaseIterable, Sendable { case row, gap, waited }

    /// The commits that verified before the one that ended the chat count, where none of them came
    /// as a row. `isIn`: they put the sender in; else they took the sender out. Behind a commit that
    /// nobody has (`gap`), no members are known for what came after the last good one.
    @Test(arguments: End.allCases, [false, true]) func aChatEndsWithTheMembersOfItsLastGoodCommit(_ end: End, _ isIn: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            if !isIn { await take(phone, try await group.change(.add, cat.ana, by: group.first)) }
            let known = group.commits[group.commits.count - 1].commit
            _ = try await group.change(isIn ? .add : .remove, cat.ana, by: group.first)
            let hello = Data(#"{"t":"text","text":"hello","mentions":[]}"#.utf8)
            await take(phone, try group.envelope(hello, .message, .normal, from: cat.ana, cat.second, after: isIn ? nil : known))
            #expect(try await count(phone, "held_envelope", "reason = 0") == 1)
            // Another hand signed for a phone that is listed, or for one that will be.
            let forged = WaitingDevice(id: end == .waited ? group.second.id : group.first.id)
            var last = try await group.change(.promote, by: forged)
            if end == .gap { last = try await group.change(.demote, by: group.first) }
            await take(phone, last)
            if end == .waited {
                #expect(try await group.state() == .active)
                await take(phone, await group.listRow())
            }
            #expect(try await group.state() == .unverifiable)
            #expect(try await group.waiting() == (end == .gap ? 0 : 1, 0))
            await take(phone, await cat.listRow())
            #expect(await group.said() == (isIn && end != .gap ? ["hello"] : []))
            #expect(try await group.failures() == (isIn || end == .gap ? [] : [4]))
            #expect(try await group.waiting().envelopes == 0)
        }
    }

    /// The commit that took the sender out is not to be had, and the one behind it shows that it is
    /// missing.
    @Test func whatCameAfterTheLastKnownMembersEndsWithTheChat() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first))
            let known = group.commits[group.commits.count - 1].commit
            _ = try await group.change(.remove, cat.ana, by: group.first)
            await phone.server.withhold(4, of: group.id)
            let late = Data(#"{"t":"text","text":"late","mentions":[]}"#.utf8)
            await take(phone, try group.envelope(late, .message, .normal, from: cat.ana, cat.second, after: known))
            #expect(try await group.waiting().envelopes == 1)
            _ = try await group.change(.promote, by: group.first)
            await take(phone, try await group.change(.demote, by: group.first))
            #expect(try await group.state() == .unverifiable)
            await take(phone, await cat.listRow())
            #expect(await group.said() == [])
            #expect(try await group.waiting().envelopes == 0)
        }
    }

    /// It waited behind a commit that verified, and before the one that did not.
    @Test func whatCameBeforeTheCommitThatEndedTheChatOpens() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote), try group.said("before"))
            let last = group.commits[group.commits.count - 1].commit
            let demote = try await group.change(.demote, by: WaitingDevice(id: group.second.id))
            let text = Data(#"{"t":"text","text":"after","mentions":[]}"#.utf8)
            await take(phone, demote, try group.envelope(text, .message, .normal, after: last))
            #expect(try await group.waiting() == (2, 2))
            await take(phone, await group.listRow())
            #expect(try await group.state() == .unverifiable)
            #expect(await group.said() == ["before"])
            #expect(try await group.waiting() == (0, 0))
        }
    }

    /// Behind a commit that is not to be had nobody knows whether the account was still in it. Its
    /// own delete counts all the same.
    @Test func ofTheAccountsOwnOnlyTheDeleteOutlivesTheChat() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let known = group.commits[group.commits.count - 1].commit, tablet = WaitingDevice()
            _ = try await group.change(.promote, by: group.first)
            await phone.server.withhold(3, of: group.id)
            let text = Data(#"{"t":"text","text":"mine","mentions":[]}"#.utf8)
            let place = group.seq
            await take(
                phone, try group.envelope(text, .selfCopy, from: phone.own, tablet, after: known),
                try group.envelope(BodyEncoder.syncDeleteConversation(group.id, throughSeq: place, deleteID: .random()), .selfCopy, from: phone.own, tablet, after: known)
            )
            #expect(try await group.waiting().envelopes == 2)
            _ = try await group.change(.demote, by: group.first)
            await take(phone, try await group.change(.promote, by: group.first))
            #expect(try await group.state() == .unverifiable)
            #expect(try await group.waiting().envelopes == 1)
        }
    }

    /// Its header came before the end, and waits for its sender like a whole message.
    @Test func aHeaderFromBeforeTheEndLeavesItsPlace() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount, conversation: "'\(group.text)'", sender: "'\(group.ana.uuidString)'")
            await take(phone, try group.said("hello"), try await group.change(.promote, by: WaitingDevice(id: group.first.id)))
            #expect(try await group.state() == .unverifiable)
            #expect(try await count(phone, "held_envelope", "reason = 4") == 1)
            await take(phone, await group.listRow())
            #expect(await group.said() == ["<unreadable>"])
        }
    }

    // MARK: A full room

    /// The try of what waits got no answer, so neither the chat nor the next row ends. `isCommit`:
    /// the next row is a commit, and its room is the full one.
    @Test(arguments: [false, true]) func aFullRoomWithoutAnAnswerRefusesNothing(_ isCommit: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote))
            let chat = "'\(group.text)'"
            if isCommit {
                try await fillCommits(phone, FixedChoices.messagesHeldCommitsPerConversation - 1, conversation: chat, actor: "'s'")
            } else {
                try await fill(phone, FixedChoices.messagesHeldEnvelopesPerConversation, conversation: chat, sender: "'s'", reason: "2")
            }
            await phone.server.refuse("/devices", 503)
            await phone.give(isCommit ? try await group.change(.demote) : try group.said("hello", by: group.first))
            for _ in 0..<2 { #expect(await phone.engine.drainQueue() == false) }
            #expect(try await group.state() == .active)
            #expect(await group.said() == [])
            await phone.server.refuse("/devices", nil)
            await phone.server.show(group.lists, of: group.ana)
            #expect(await phone.engine.drainQueue())
            #expect(try await group.state() == .active)
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == (isCommit ? 4 : 3))
            #expect(await group.said() == (isCommit ? [] : ["hello"]))
        }
    }

    /// A server that never answers for one account does not hold the queue for good.
    @Test func aFullRoomHoldsTheQueueForSoLong() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone), other = try await WaitingGroup(phone)
            await take(phone, group.invitation, other.invitation, try await group.change(.promote))
            try await fillCommits(phone, FixedChoices.messagesHeldCommitsPerConversation - 1, conversation: "'\(group.text)'", actor: "'s'")
            await phone.server.refuse("\(group.ana.uuidString)/devices", 503)
            await phone.give(try await group.change(.demote))
            await phone.give(try other.said("hello", by: other.first))
            var reads = 1
            while await !phone.engine.drainQueue(), reads < 50 { reads += 1 }
            #expect(reads < 50)
            #expect(await other.said() == ["hello"])
        }
    }

    /// What fills its sender's room can be opened since: that goes first, and nothing is cut.
    @Test func aFullRoomOfASenderIsGoneThroughFirst() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount - 3, conversation: "'\(group.text)'", sender: "'\(group.ana.uuidString)'")
            await take(phone, try group.said("one"), try group.said("two"), try group.said("three"))
            await phone.server.show(group.lists, of: group.ana)
            _ = try await phone.engine.refreshDevices(group.ana)
            #expect(try await count(phone, "held_envelope", "reason IN (0, 1)") == Int64(FixedChoices.messagesHeldForSenderPerAccount))
            await take(phone, try group.said("four", by: WaitingDevice()))
            #expect(try await count(phone, "held_envelope", "reason = 4") == 0)
            #expect(try await count(phone, "held_envelope", "sender_device != 'd'") == 1)
            #expect(await group.said() == ["one", "two", "three"])
        }
    }

    /// A room that had a place after all begins its tries anew, whatever else got no answer.
    @Test func triesEndWithAPlace() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone), other = try await WaitingGroup(phone)
            await take(phone, group.invitation, other.invitation, try await other.change(.promote))
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount - 1, conversation: "'\(group.text)'", sender: "'\(group.ana.uuidString)'")
            await take(phone, try group.said("one"))
            await phone.server.show(group.lists, of: group.ana)
            _ = try await phone.engine.refreshDevices(group.ana)
            await phone.server.refuse("\(other.ana.uuidString)/devices", 503)
            await take(phone, try group.said("two", by: WaitingDevice()))
            #expect(await group.said() == ["one"])
            #expect(try await count(phone, "held_envelope", "reason = 4") == 0)
            #expect(await phone.engine.hasRoomTries == false)
        }
    }

    /// Neither a sender that cannot be read nor an end that cannot be stored is an answer.
    @Test(arguments: [false, true]) func aStoreThatFailsIsNoAnswer(_ isWrite: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try group.said("hello", by: isWrite ? WaitingDevice(id: group.second.id) : nil))
            await phone.server.show(group.lists, of: group.ana)
            if isWrite {
                try await phone.me.failWrites(.insert, on: "receive_failure")
                _ = try await phone.engine.refreshDevices(group.ana)
            } else {
                _ = try await phone.engine.refreshDevices(group.ana)
                await phone.engine.forgetPins()
                try await phone.execute("ALTER TABLE contact_list RENAME TO contact_list_away")
            }
            #expect(await phone.engine.recheckHeld(.all) == false)
            #expect(try await group.waiting().envelopes == 1)
            if isWrite { try await phone.me.healWrites(.insert, on: "receive_failure") } else {
                try await phone.execute("ALTER TABLE contact_list_away RENAME TO contact_list")
            }
            #expect(await phone.engine.recheckHeld(.all))
            #expect(await group.said() == (isWrite ? [] : ["hello"]))
            #expect(try await group.waiting().envelopes == 0)
        }
    }

    /// The commits that fill an account's share are of groups that will not begin.
    @Test func aFullRoomOfInvitationsIsGoneThroughFirst() async throws {
        try await with { phone in
            let group = try await WaitingGroup(phone, isReadable: false)
            try await fillCommits(phone, FixedChoices.messagesHeldCommitsPerActor, conversation: "'c' || n", actor: "'\(group.ana.uuidString)'")
            await take(phone, group.invitation)
            #expect(try await group.waiting().commits == 1)
        }
    }

    /// More than a share of one account, from before there were shares, is one share of the room.
    @Test func anActorCountsForItsShareAlone() async throws {
        try await with { phone in
            let blocker = try await WaitingGroup(phone, isReadable: false), group = try await WaitingGroup(phone, isReadable: false)
            await take(phone, blocker.invitation)
            try await fillCommits(phone, FixedChoices.messagesHeldCommitsOfAbsentGroups, conversation: "'\(blocker.text)'", actor: "'s'")
            await take(phone, group.invitation)
            #expect(try await group.waiting().commits == 1)
        }
    }

    // MARK: What a row waits for

    /// Behind a commit nobody asked for its sender's list. It is asked for when the commit is there.
    @Test func whatWaitedBehindACommitAsksForItsSendersList() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first), cat.invitation)
            await take(phone, try await group.change(.promote), try group.text("hello", from: cat.ana, cat.second))
            #expect(try await count(phone, "held_envelope", "reason = 2") == 1)
            await phone.server.show(cat.lists, of: cat.ana)
            await phone.server.refuse("\(cat.ana.uuidString)/devices", 503)
            await take(phone, await group.listRow())
            #expect(try await group.waiting() == (1, 0))
            await phone.server.refuse("\(cat.ana.uuidString)/devices", nil)
            await phone.engine.passForTest()
            #expect(await group.said() == ["hello"])
        }
    }

    /// One that needs fewer commits gets no answer. That says nothing of those whose commits are
    /// there and wait for an Accept.
    @Test func noAnswerForOneLeavesTheOthersAccept() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first), cat.invitation)
            let catKey = try await NewKey(of: cat), key = try await NewKey(of: group)
            let text = Data(#"{"t":"text","text":"hello","mentions":[]}"#.utf8)
            _ = try await group.change(.promote, by: group.first)
            let fourth = group.commits[group.commits.count - 1].commit
            _ = try await group.change(.demote, by: key.phone)
            // As after an answer that had none of them.
            await phone.engine.noteNoneAhead(of: group.id)
            await take(
                phone, try group.envelope(text, .message, .normal, from: cat.ana, catKey.phone),
                try group.envelope(text, .message, .normal, from: cat.ana, catKey.phone, after: fourth),
                try group.envelope(text, .message, .normal, from: cat.ana, catKey.phone)
            )
            #expect(try await count(phone, "held_envelope", "reason = 1") == 3)
            await phone.server.answerCommits(1)
            await phone.engine.acceptCandidate(cat.ana, verified: false)
            #expect(try await count(phone, "held_envelope", "reason = 2") == 2)
            await phone.server.answerCommits(nil)
        }
    }

    /// A header without a signature had its sender checked when it came.
    @Test func aCheckedHeaderWaitsForNoSender() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, try group.said("hello", by: group.first))
            let store = try #require(await phone.engine.store)
            try await store.write { db in
                let whole = try #require(try Data.fetchOne(db, sql: "SELECT plaintext FROM held_envelope"))
                let (header, _) = try #require(SignedBlob.decode(whole))
                try db.execute(
                    sql: "UPDATE held_envelope SET reason = 4, membership_version = NULL, plaintext = ?",
                    arguments: [SignedBlob.encode(header, SignedBlob.encode(Data(), Data()))]
                )
            }
            _ = try await NewKey(of: group)
            await take(phone, group.invitation)
            #expect(await group.said() == ["<unreadable>"])
        }
    }

    // MARK: A store that is another one

    /// The pass belongs to the store it began with.
    @Test func aPassEndsWithItsStore() async throws {
        try await with { phone in
            var groups = [WaitingGroup]()
            for _ in 0..<2 {
                var group = try await WaitingGroup(phone)
                await take(phone, group.invitation)
                _ = try await group.change(.promote, by: group.first)
                await take(phone, try group.said("hello"))
                await phone.server.show(group.lists, of: group.ana)
                _ = try await phone.engine.refreshDevices(group.ana)
                groups.append(group)
            }
            groups.sort { $0.text < $1.text }
            await phone.server.holdCommits(true)
            let asked = await phone.server.commitsAsked
            await phone.engine.resumeWaitingChats(isConnected: true)
            try await eventually("the first chat is asked for") { await phone.server.commitsAsked == asked + 1 }
            await phone.engine.changeStoreForTest()
            await phone.server.holdCommits(false)
            try await eventually("no pass runs") { await !phone.engine.isPassing }
            #expect(await phone.server.commitsAsked == asked + 1)
            #expect(try await groups[0].waiting().envelopes == 1)
            #expect(try await groups[1].waiting().envelopes == 1)
        }
    }

    /// It waited in line while the store became another one.
    @Test func aPassInLineEndsWithItsStore() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote))
            await phone.server.show(group.lists, of: group.ana)
            _ = try await phone.engine.refreshDevices(group.ana)
            let gate = Gate()
            let held = await phone.engine.holdLine(until: gate)
            await phone.engine.resumeWaitingChats(isConnected: true)
            try await eventually("the pass is in line") { await !phone.engine.isLast(held) }
            await phone.engine.changeStoreForTest()
            await gate.open()
            try await eventually("no pass runs") { await !phone.engine.isPassing }
            #expect(try await group.waiting().commits == 1)
        }
    }

    // MARK: Cost

    /// One more invitation, with nothing waiting and with the room all but full.
    @Test func anInvitationCostsLittle() async throws {
        try await with { phone in
            var perRow = [Double]()
            for full in [0, FixedChoices.messagesHeldCommitsOfAbsentGroups - 100] {
                if full > 0 {
                    let blocker = try await WaitingGroup(phone, isReadable: false)
                    await take(phone, blocker.invitation)
                    try await fillCommits(phone, full - 41, conversation: "'\(blocker.text)'", actor: "'s' || (n % 5)")
                }
                var groups = [WaitingGroup]()
                for _ in 0..<40 { groups.append(try await WaitingGroup(phone, isReadable: false)) }
                for group in groups { await phone.give(group.invitation) }
                let began = ContinuousClock.now
                #expect(await phone.engine.drainQueue())
                perRow.append((ContinuousClock.now - began) / .milliseconds(40))
            }
            print("MEASURE ms an invitation that waits, with 0 and 900 waiting: \(perRow)")
        }
    }

    /// A message with nothing waiting, and a connect with a chat for each of 5,000 that wait.
    @Test func aConnectAndAMessageCostLittle() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            var perRow = [Double]()
            for _ in 0..<3 {
                let began = ContinuousClock.now
                for n in 0..<200 { await take(phone, try group.said("m\(n)", by: group.first)) }
                perRow.append((ContinuousClock.now - began) / .milliseconds(200))
            }
            let id = "lower(hex(randomblob(4)) || '-' || hex(randomblob(2)) || '-' || hex(randomblob(2)) || '-' || hex(randomblob(2)) || '-' || hex(randomblob(6)))"
            try await fill(phone, 5_000, conversation: id, sender: "'s' || (n % 5)", reason: "3")
            #expect(try await phone.int("SELECT count(DISTINCT conversation_server_id) FROM held_envelope") == 5_000)
            let began = ContinuousClock.now
            await phone.engine.passForTest()
            print("MEASURE ms a message alone, nothing waiting: \(perRow); a connect's pass with 5,000 absent chats: \(ContinuousClock.now - began)")
            #expect(try await count(phone, "held_envelope", "1") == 5_000)
        }
    }

    /// Six months of rows, and both rooms all but full.
    @Test func countingWithBothRoomsFull() async throws {
        try await with { phone in
            await phone.engine.keepLongForTest()
            var group = try await WaitingGroup(phone), friend = try await WaitingGroup(phone)
            await take(phone, group.invitation, friend.invitation)
            try await befriend(phone, friend.ana)
            try await phone.execute("INSERT INTO friend (account_id, handle) VALUES ('f0', 'f0'), ('f1', 'f1'), ('f2', 'f2')")
            let room = FixedChoices.messagesHeldForSenderKeptLong
            for (sender, chat) in [("s", group.text), ("f", friend.text)] {
                try await phone.execute("""
                    WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < \(room - 500))
                    INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at, membership_version)
                    SELECT 1, 1, '\(chat)', '\(sender)' || (n % 3), 'd', CAST('i' || n AS BLOB), n % 2, zeroblob(900), \(phone.clock.now), 1 FROM k
                    """)
            }
            var perRow = [Double]()
            for isFriend in [false, true] {
                for n in 0..<200 { await phone.give(isFriend ? try friend.said("m\(n)") : try group.said("m\(n)")) }
                let began = ContinuousClock.now
                #expect(await phone.engine.drainQueue())
                perRow.append((ContinuousClock.now - began) / .milliseconds(200))
            }
            #expect(try await count(phone, "held_envelope", "sender_device != 'd' AND reason IN (0, 1)") == 400)
            print("MEASURE both rooms at \(room) rows: ms a row of a stranger and of a friend: \(perRow)")
        }
    }
}

private final class ReadCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func add() { value.withLock { $0 += 1 } }
}

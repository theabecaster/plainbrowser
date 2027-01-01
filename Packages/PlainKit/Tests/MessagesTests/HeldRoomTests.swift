import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// As after a server that granted 182 days.
    func keepLongForTest() {
        guard let own = scope?.own else { return }
        scope?.longKeeping = LongKeeping(device: own.device.uuidString, grantedMs: MessagesRules.longQueueTTLMs, promisedMs: MessagesRules.longQueueTTLMs)
    }
}

/// A new phone with a new account key, which waits for an Accept.
struct NewKey: Sendable {
    let phone = WaitingDevice()
    let list: SignedDeviceList

    /// The friend's first key was checked here, so the next one waits.
    init(of group: WaitingGroup) async throws {
        let engine = group.phone.engine
        await group.phone.server.show([group.lists[0]], of: group.ana)
        #expect(await engine.loadPins([group.ana]))
        await engine.matchCode(of: group.ana, key: group.lists[0].list.accountKey)
        let key = AccountKey()
        list = try SignedDeviceList(
            signing: DeviceListBuilder.replacement(
                after: group.lists[0], newAccountKey: key.publicKey, newDevice: (phone.id, phone.key.publicKey), nowMs: group.phone.clock.now
            ), with: key
        )
        await group.phone.server.show([group.lists[0], list], of: group.ana)
        _ = try await engine.refreshDevices(group.ana)
        #expect(await engine.pin(of: group.ana)?.state == .changed)
    }
}

/// What waits in the store for its sender has a limit, and nothing that can still be opened is lost
/// to it or to time (messages-protocol.md §11, messages-storage.md S6.1, S6.5).
@Suite(.serialized, .timeLimit(.minutes(4))) struct HeldRoomTests {
    func with(_ body: (WaitingPhone) async throws -> Void) async throws {
        let phone = try await WaitingPhone.make()
        try await body(phone)
        await phone.stop()
    }

    func take(_ phone: WaitingPhone, _ rows: [String: any Sendable]...) async {
        for row in rows { await phone.give(row) }
        #expect(await phone.engine.drainQueue())
    }

    let days: Double = 86_400

    func count(_ phone: WaitingPhone, _ table: String, _ condition: String) async throws -> Int64 {
        try await phone.int("SELECT count(*) FROM \(table) WHERE \(condition)") ?? -1
    }

    /// `count` envelopes that wait, of `sender` and in `conversation` (SQL, `n` counts them).
    func fill(
        _ phone: WaitingPhone, _ count: Int, conversation: String, sender: String, reason: String = "n % 2", mark: String = "i"
    ) async throws {
        try await phone.execute("""
            WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < \(count))
            INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at)
            SELECT 1, 1, \(conversation), \(sender), 'd', CAST(\(sender) || '\(mark)' || n AS BLOB), \(reason), x'00', \(phone.clock.now) FROM k
            """)
    }

    func fillCommits(_ phone: WaitingPhone, _ count: Int, conversation: String, actor: String) async throws {
        try await phone.execute("""
            WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < \(count))
            INSERT INTO held_commit (queue_number, seq, conversation_server_id, actor_account, change, received_at)
            SELECT 1000000 + n, n, \(conversation), \(actor), CAST('c' || n AS BLOB), \(phone.clock.now) FROM k
            """)
    }

    func befriend(_ phone: WaitingPhone, _ account: ID16) async throws {
        try await phone.execute("INSERT INTO friend (account_id, handle) VALUES ('\(account.uuidString)', 'ana')")
    }

    // MARK: Nothing that can be opened is lost

    /// The chat is made by the phone with the new key: it begins with the Accept.
    @Test(arguments: [1.0, 300]) func aGroupOfANewKeyBeginsWithItsAccept(_ waited: Double) async throws {
        try await with { phone in
            let known = try await WaitingGroup(phone), key = try await NewKey(of: known)
            var group = try await WaitingGroup(phone, by: (known.ana, key.phone))
            await take(phone, group.invitation, try group.said("first", by: group.first), try group.said("second", by: group.first))
            #expect(try await group.state() == nil)
            #expect(try await group.waiting() == (2, 1))
            phone.clock.advance(waited * days)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting() == (2, 1))
            await phone.engine.acceptCandidate(known.ana, verified: false)
            #expect(await group.said() == ["first", "second"])
            #expect(try await group.waiting() == (0, 0))
            #expect(try await group.failures() == [])
        }
    }

    /// Its group is not here, and nobody can say who is in it.
    @Test(arguments: [1.0, 300]) func whatANewKeySaysWaitsForItsGroupToo(_ waited: Double) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let key = try await NewKey(of: group)
            await take(phone, try group.said("first", by: key.phone))
            #expect(try await group.waiting().envelopes == 1)
            phone.clock.advance(waited * days)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            await phone.engine.acceptCandidate(group.ana, verified: false)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            await take(phone, group.invitation)
            #expect(await group.said() == ["first"])
            #expect(try await group.failures() == [])
        }
    }

    /// The chat takes nothing more, but what came before that is judged by the members of its time.
    @Test(arguments: [1.0, 300]) func whatCameBeforeAChatEndedOpensWithTheAccept(_ waited: Double) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let key = try await NewKey(of: group)
            await take(phone, try group.said("first", by: key.phone))
            try await phone.execute("UPDATE conversation SET state = 4 WHERE server_id = '\(group.text)'")
            await phone.engine.forgetChain(group.id)
            await take(phone, try group.said("after", by: key.phone))
            #expect(try await group.waiting().envelopes == 1)
            #expect(try await group.failures() == [4])
            phone.clock.advance(waited * days)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            await phone.engine.acceptCandidate(group.ana, verified: false)
            #expect(await group.said() == ["first"])
            #expect(try await group.state() == .unverifiable)
            #expect(try await group.waiting().envelopes == 0)
        }
    }

    /// The server says it has no such account.
    @Test(arguments: [1.0, 300]) func anAnswerWithoutAListEndsNothing(_ waited: Double) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            await phone.server.hide(group.ana)
            await take(phone, try group.said("first"))
            #expect(try await group.waiting().envelopes == 1)
            phone.clock.advance(waited * days)
            await phone.engine.resumeHeld(from: nil)
            await take(phone, try group.said("second"))
            #expect(try await group.waiting().envelopes == 2)
            #expect(try await group.failures() == [])
            await take(phone, await group.listRow())
            #expect(await group.said() == ["first", "second"])
        }
    }

    /// Two lists on, and the one between cannot be read.
    @Test(arguments: [403, 426]) func aListWithoutTheOneBeforeItEndsNothing(_ status: Int) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let third = WaitingDevice()
            let next = try SignedDeviceList(
                signing: DeviceListBuilder.next(after: group.lists[1], adding: [(third.id, third.key.publicKey)], nowMs: phone.clock.now), with: group.accountKey
            )
            // One waits already, one comes now.
            await take(phone, try group.said("first", by: third))
            #expect(try await group.waiting().envelopes == 1)
            await phone.server.show(group.lists + [next], of: group.ana)
            await phone.server.refuse("/devices/history", status)
            await phone.give(try group.said("second", by: third))
            #expect(await phone.engine.drainQueue() == false)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            #expect(try await group.failures() == [])
            await phone.server.refuse("/devices/history", nil)
            #expect(await phone.engine.drainQueue())
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["first", "second"])
        }
    }

    /// The commit a message needs is there, its maker's list is not. `isRow`: the commit is a row.
    @Test(arguments: [false, true]) func aMessageWaitsForTheListOfItsCommitsMaker(_ isRow: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let commit = try await group.change(.promote)
            if isRow { await phone.give(commit) }
            await phone.give(try group.said("first", by: group.first))
            await phone.server.show(group.lists, of: group.ana)
            await phone.server.refuse("/devices", 503)
            #expect(await phone.engine.drainQueue() == false)
            #expect(try await group.failures() == [])
            await phone.server.refuse("/devices", nil)
            #expect(await phone.engine.drainQueue())
            #expect(await group.said() == ["first"])
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 3)
        }
    }

    /// Fifty chats with a message whose commits have to be asked for, and no answer comes.
    @Test func aStartAsksForNothingBeforeTheFirstNewMessage() async throws {
        try await with { phone in
            var chat = try await WaitingGroup(phone)
            await take(phone, chat.invitation)
            var waiting = [WaitingGroup]()
            for n in 0..<50 {
                var group = try await WaitingGroup(phone)
                await take(phone, group.invitation)
                _ = try await group.change(.promote, by: group.first)
                await take(phone, try group.said("held \(n)"))
                await phone.server.show(group.lists, of: group.ana)
                _ = try await phone.engine.refreshDevices(group.ana)
                waiting.append(group)
            }
            #expect(try await count(phone, "held_envelope", "1") == 50)
            await phone.give(try chat.said("new", by: chat.first))
            await phone.server.holdCommits(true)
            let asked = await phone.server.commitsAsked
            await phone.engine.setActive(true)
            let began = ContinuousClock.now
            let text = chat.text
            let came = (try? await eventually("the new message", seconds: 10) { await phone.me.said(in: text) == ["new"] }) != nil
            print("MEASURE start with 50 waiting chats: the new message after \(ContinuousClock.now - began), requests first \(await phone.server.commitsAsked - asked)")
            #expect(came)
            await phone.server.holdCommits(false)
            try await eventually("what waited opens") { (try? await phone.int("SELECT count(*) FROM held_envelope")) == 0 }
            for n in waiting.indices { #expect(await waiting[n].said() == ["held \(n)"]) }
        }
    }

    /// The maker of the group is not on the server for a while.
    @Test func anInvitationWaitsForItsMakersList() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await phone.server.hide(group.ana)
            await take(phone, group.invitation, try group.said("first", by: group.first))
            #expect(try await group.waiting() == (1, 1))
            await phone.server.show(group.lists, of: group.ana)
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["first"])
            #expect(try await group.failures() == [])
        }
    }

    /// Past its days a commit is given up only when its try was answered.
    @Test func noAnswerEndsNoWait() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote), try group.said("first", by: group.first))
            #expect(try await group.waiting() == (1, 1))
            phone.clock.advance(40 * days)
            await phone.server.refuse("/devices", 503)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting() == (1, 1))
            #expect(try await group.state() == .active)
            await phone.server.refuse("/devices", nil)
            await phone.server.show(group.lists, of: group.ana)
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["first"])
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 3)
        }
    }

    /// An effect on a message that waits for an Accept waits with it.
    @Test func aReactionToAWaitingMessageWaitsAsLong() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let key = try await NewKey(of: group)
            let message = try group.said("first", by: key.phone)
            await take(phone, message)
            let contact = try #require(try await phone.int("SELECT id FROM contact WHERE account_id = ?", [group.ana.uuidString]))
            let chat = try #require(try await phone.int("SELECT id FROM conversation WHERE server_id = ?", [group.text]))
            let client = try #require(ID16(uuidString: message["client_id"] as? String ?? ""))
            let hex = client.bytes.map { String(format: "%02x", $0) }.joined()
            try await phone.execute("""
                INSERT INTO pending_effect (conversation_id, target_author_id, target_client_id, seq, sent_at, effect, parked_at)
                VALUES (\(chat), \(contact), x'\(hex)', 9, \(phone.clock.now), x'00', \(phone.clock.now))
                """)
            phone.clock.advance(300 * days)
            await phone.engine.expireParkedEffects()
            #expect(try await count(phone, "pending_effect", "1") == 1)
            await phone.engine.acceptCandidate(group.ana, verified: false)
            await phone.engine.expireParkedEffects()
            #expect(try await count(phone, "pending_effect", "1") == 0)
        }
    }

    // MARK: The room in chats that are here

    /// Unlisted devices and changed keys count together. With `long` the room is for six months.
    @Test(arguments: [false, true]) func oneAccountHasARoomInChatsThatAreHere(_ long: Bool) async throws {
        try await with { phone in
            if long { await phone.engine.keepLongForTest() }
            var group = try await WaitingGroup(phone), other = try await WaitingGroup(phone)
            await take(phone, group.invitation, other.invitation)
            let room = long ? FixedChoices.messagesHeldForSenderPerAccountKeptLong : FixedChoices.messagesHeldForSenderPerAccount
            try await fill(phone, room - 1, conversation: "'\(group.text)'", sender: "'\(group.ana.uuidString)'")
            await take(phone, try group.said("the last"), try group.said("one more"), try group.named("Trip"))
            #expect(try await count(phone, "held_envelope", "reason IN (0, 1)") == Int64(room))
            #expect(try await count(phone, "held_envelope", "reason = 4") == 1)
            // A name has no place in the chat.
            #expect(try await group.failures() == [0])
            #expect(await group.said() == [])
            // Another account still has its room.
            await take(phone, try other.said("hello"))
            #expect(try await count(phone, "held_envelope", "reason IN (0, 1)") == Int64(room) + 1)
            await take(phone, await group.listRow())
            #expect(await group.said() == ["the last", "<unreadable>"])
            #expect(try await count(phone, "held_envelope", "reason = 4") == 0)
            #expect(try await count(phone, "held_envelope", "sender_device = 'd'") == Int64(room) - 1)
        }
    }

    /// Strangers fill theirs; a friend's room is another one.
    @Test(arguments: [false, true]) func allAccountsTogetherHaveARoom(_ isFriend: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            if isFriend { try await befriend(phone, group.ana) }
            try await fill(phone, FixedChoices.messagesHeldForSender, conversation: "'\(group.text)'", sender: "'s' || (n % 5)")
            await take(phone, try group.said("hello"))
            #expect(try await count(phone, "held_envelope", "sender_account = '\(group.ana.uuidString)' AND reason = \(isFriend ? 0 : 4)") == 1)
            await take(phone, await group.listRow())
            #expect(await group.said() == [isFriend ? "hello" : "<unreadable>"])
        }
    }

    /// What waits for chats that are not here takes no room from it, and the other way round.
    @Test func chatsThatAreNotHereHaveTheirOwnRoom() async throws {
        try await with { phone in
            var here = try await WaitingGroup(phone), absent = try await WaitingGroup(phone)
            await take(phone, here.invitation)
            try await fill(phone, FixedChoices.messagesHeldEnvelopesOfAbsentGroups, conversation: "'c' || (n % 5)", sender: "'s' || (n % 5)", reason: "3")
            await take(phone, try here.said("hello"), try absent.said("no room", by: absent.first))
            #expect(try await here.waiting().envelopes == 1)
            #expect(try await absent.failures() == [4])
            try await phone.execute("DELETE FROM held_envelope WHERE reason = 3")
            try await fill(phone, FixedChoices.messagesHeldForSender, conversation: "'\(here.text)'", sender: "'s' || (n % 5)")
            await take(phone, try absent.said("hello", by: absent.first))
            #expect(try await absent.waiting().envelopes == 1)
        }
    }

    @Test func pastTheHeadersALineIsLeft() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let ana = "'\(group.ana.uuidString)'", chat = "'\(group.text)'"
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount, conversation: chat, sender: ana)
            try await fill(phone, FixedChoices.messagesHeldForSenderMarks - 1, conversation: chat, sender: ana, reason: "4", mark: "m")
            let before = try await count(phone, "held_envelope", "1")
            await take(phone, try group.said("marked"), try group.said("filed"))
            #expect(try await count(phone, "held_envelope", "1") == before + 1)
            #expect(try await group.failures() == [0])
            #expect(try await count(phone, "receive_failure", "message_id IS NULL") == 1)
        }
    }

    /// A header leaves no place for what its sender never signed.
    @Test func aHeaderOfAnotherHandLeavesNoPlace() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount, conversation: "'\(group.text)'", sender: "'\(group.ana.uuidString)'")
            await take(phone, try group.said("forged", by: WaitingDevice(id: group.second.id)), try group.said("true"))
            #expect(try await count(phone, "held_envelope", "reason = 4") == 2)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await count(phone, "held_envelope", "reason = 4") == 2)
            #expect(await group.said() == [])
            await take(phone, await group.listRow())
            #expect(await group.said() == ["<unreadable>"])
            #expect(try await group.failures().sorted() == [0, 2])
        }
    }

    /// Nor for someone who is not in the group, and a reaction never stood in one.
    @Test func aHeaderLeavesAPlaceForAMembersMessageAlone() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            for account in [group.ana, cat.ana] {
                try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount, conversation: "'\(group.text)'", sender: "'\(account.uuidString)'")
            }
            let reaction = #"{"t":"reaction","target":"\#(ID16.random().uuidString)","target_author":"\#(phone.own.uuidString)","emoji":"❤️","remove":false}"#
            await take(
                phone, try group.text("not in it", from: cat.ana, cat.second), try group.envelope(Data(reaction.utf8), .message), try group.said("true")
            )
            #expect(try await count(phone, "held_envelope", "reason = 4") == 2)
            #expect(try await group.failures() == [0])
            await take(phone, await cat.listRow(), await group.listRow())
            #expect(await group.said() == ["<unreadable>"])
            #expect(try await group.failures().sorted() == [0, 0, 4])
            #expect(try await count(phone, "held_envelope", "reason = 4") == 0)
        }
    }

    /// Rows that came from behind a commit may be more than a share; they count as one.
    @Test func anAccountCountsForItsShareAlone() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            try await fill(phone, FixedChoices.messagesHeldForSender, conversation: "'\(group.text)'", sender: "'s'")
            await take(phone, try group.said("hello"))
            #expect(try await group.waiting().envelopes == Int64(FixedChoices.messagesHeldForSender) + 1)
            #expect(try await count(phone, "held_envelope", "reason = 4") == 0)
        }
    }

    /// The same envelope comes again once its sender is known.
    @Test func aPlaceBecomesTheMessageWhenItComesAgain() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount, conversation: "'\(group.text)'", sender: "'\(group.ana.uuidString)'")
            var row = try group.said("hello")
            await take(phone, row)
            await take(phone, await group.listRow(), try group.said("next"))
            #expect(await group.said() == ["<unreadable>", "next"])
            group.skip(to: group.seq + 2)
            row["seq"] = group.seq
            await take(phone, row)
            #expect(await group.said() == ["hello", "next"])
            #expect(try await group.failures() == [])
        }
    }

    /// The Accept opens a full room and leaves the places of the rest, in order.
    @Test func theAcceptOpensAFullRoom() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let key = try await NewKey(of: group), room = FixedChoices.messagesHeldForSenderPerAccount
            for n in 1...(room + 3) { await phone.give(try group.said("m\(n)", by: key.phone)) }
            let began = ContinuousClock.now
            #expect(await phone.engine.drainQueue())
            let took = ContinuousClock.now - began
            #expect(try await count(phone, "held_envelope", "reason = 1") == Int64(room))
            #expect(try await count(phone, "held_envelope", "reason = 4") == 3)
            let accepted = ContinuousClock.now
            await phone.engine.acceptCandidate(group.ana, verified: false)
            print("MEASURE full room: \(room + 3) rows held in \(took), opened in \(ContinuousClock.now - accepted)")
            #expect(try await count(phone, "held_envelope", "1") == 0)
            #expect(try await count(phone, "message", "kind = 0 AND body LIKE 'm%'") == Int64(room))
            #expect(try await count(phone, "message", "kind = 4") == 3)
            #expect(await group.said().suffix(5) == ["m\(room - 1)", "m\(room)", "<unreadable>", "<unreadable>", "<unreadable>"])
            // There is room again.
            await take(phone, try group.said("on", by: key.phone))
            #expect(await group.said().last == "on")
        }
    }

    /// Plain ends between two rows: the next start counts what is there, and the Accept opens it.
    @Test func aRestartCountsWhatWaits() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            let key = try await NewKey(of: group)
            try await fill(phone, FixedChoices.messagesHeldForSenderPerAccount - 1, conversation: "'\(group.text)'", sender: "'\(group.ana.uuidString)'")
            await take(phone, try group.said("the last", by: key.phone))
            await phone.engine.setActive(false)
            try await phone.engine.closeForTest()
            let clock = phone.clock
            let again = await TestDevice.make(
                transport: phone.server, baseURL: Pair.base, secret: "x", secrets: phone.me.secrets, directory: phone.directory, now: { clock.now }
            )
            try await eventually("signed in again") { await again.probe.account.isReady }
            await phone.give(try group.said("one more", by: key.phone))
            #expect(await again.engine.drainQueue())
            let store = try #require(await again.engine.store)
            func held(_ reason: Int) async throws -> Int64? {
                try await store.read { db in try db.int("SELECT count(*) FROM held_envelope WHERE reason = \(reason) AND sender_device != 'd'") }
            }
            #expect(try await held(1) == 1)
            #expect(try await held(4) == 1)
            await again.engine.acceptCandidate(group.ana, verified: false)
            #expect(await again.said(in: group.text) == ["the last", "<unreadable>"])
            await again.engine.setActive(false)
            await again.probe.stop()
        }
    }

    /// Said after its device was removed: nothing makes it open, and it goes at its age.
    @Test func whatARemovedDeviceSaysGoesAtItsAge() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, await group.listRow())
            let without = try SignedDeviceList(
                signing: DeviceListBuilder.next(after: group.lists[1], removing: [group.second.id], nowMs: phone.clock.now), with: group.accountKey
            )
            await phone.server.show(group.lists + [without], of: group.ana)
            await take(phone, phone.listRow(without, of: group.ana), try group.said("late"))
            #expect(try await group.waiting().envelopes == 1)
            phone.clock.advance(50 * days)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            phone.clock.advance(250 * days)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 0)
            #expect(try await group.failures() == [3])
            #expect(await group.said() == [])
        }
    }

    /// The invitation is a few rows behind a list of someone else.
    @Test func nothingEndsInTheMiddleOfTheQueue() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, try group.said("first", by: group.first))
            phone.clock.advance(40 * days)
            await take(phone, await cat.listRow(), group.invitation)
            #expect(await group.said() == ["first"])
            #expect(try await group.failures() == [])
        }
    }

    /// An account that is gone is never accepted, so nothing waits for that.
    @Test func aDeletedAccountsNewKeyHoldsNothing() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            _ = try await NewKey(of: cat)
            await take(phone, try group.said("first", by: group.first))
            try await phone.execute("UPDATE contact SET state = 3 WHERE account_id = '\(cat.ana.uuidString)'")
            phone.clock.advance(40 * days)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.failures() == [4])
        }
    }

    // MARK: The room behind a commit

    /// The list the first commit needs is there, and no row has told of it.
    @Test func aFullRoomIsGoneThroughBeforeACommitIsRefused() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote))
            try await fillCommits(phone, FixedChoices.messagesHeldCommitsPerConversation - 1, conversation: "'\(group.text)'", actor: "'s'")
            await phone.server.show(group.lists, of: group.ana)
            await take(phone, try await group.change(.demote), try group.said("hello", by: group.first))
            #expect(try await group.state() == .active)
            #expect(await group.said() == ["hello"])
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 4)
        }
    }

    @Test func aFullRoomIsGoneThroughBeforeAMessageIsRefused() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote))
            let room = FixedChoices.messagesHeldEnvelopesPerConversation
            for n in 1...room { await phone.give(try group.said("m\(n)", by: group.first)) }
            #expect(await phone.engine.drainQueue())
            #expect(try await count(phone, "held_envelope", "reason = 2") == Int64(room))
            await phone.server.show(group.lists, of: group.ana)
            await take(phone, try group.said("hello", by: group.first))
            #expect(try await count(phone, "message", "kind = 0") == Int64(room) + 1)
            #expect(try await count(phone, "message", "kind = 4") == 0)
            #expect(try await count(phone, "held_envelope", "1") == 0)
        }
    }

    /// Its commits are not known from rows, and the maker of one waits for an Accept.
    @Test func whatNamesACommitOfANewKeyHasTheSameRoom() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first), cat.invitation)
            await take(phone, await cat.listRow())
            let key = try await NewKey(of: group)
            _ = try await group.change(.promote, by: key.phone)
            let room = FixedChoices.messagesHeldEnvelopesPerConversation
            try await fill(phone, room - 1, conversation: "'\(group.text)'", sender: "'s'", reason: "2")
            await take(phone, try group.text("hello", from: cat.ana, cat.second), try group.text("one more", from: cat.ana, cat.second))
            #expect(try await count(phone, "held_envelope", "reason = 2") == Int64(room))
            #expect(await group.said() == ["<unreadable>"])
            await phone.engine.acceptCandidate(group.ana, verified: false)
            #expect(await group.said() == ["hello", "<unreadable>"])
        }
    }

    /// Many name the same commit, whose maker waits for an Accept: it is asked for once a pass.
    @Test func aPassAsksOnceForWhatManyWaitFor() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first), cat.invitation)
            await take(phone, await cat.listRow())
            let key = try await NewKey(of: group)
            _ = try await group.change(.promote, by: key.phone)
            for n in 1...20 { await phone.give(try group.text("m\(n)", from: cat.ana, cat.second)) }
            #expect(await phone.engine.drainQueue())
            #expect(try await count(phone, "held_envelope", "reason = 2") == 20)
            let asked = await phone.server.commitsAsked
            await phone.engine.resumeHeld(from: nil)
            #expect(await phone.server.commitsAsked - asked <= 1)
            await phone.engine.acceptCandidate(group.ana, verified: false)
            #expect(await group.said().count == 20)
        }
    }

    // MARK: What it waits for

    /// Behind a commit first, then for its sender's new key: it counts as what it is.
    @Test func whatWaitsBehindACommitThenWaitsForItsSender() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first))
            let key = try await NewKey(of: cat)
            await take(phone, try await group.change(.promote), try group.text("hello", from: cat.ana, key.phone))
            #expect(try await count(phone, "held_envelope", "reason = 2") == 1)
            await take(phone, await group.listRow())
            #expect(try await group.waiting() == (1, 0))
            #expect(try await count(phone, "held_envelope", "reason = 1") == 1)
            await phone.engine.acceptCandidate(cat.ana, verified: false)
            #expect(await group.said() == ["hello"])
        }
    }

    /// For its sender's list first, then for the Accept of whoever made the commit it names.
    @Test func whatWaitsForItsSenderThenWaitsForACommit() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let cat = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.add, cat.ana, by: group.first), cat.invitation)
            let key = try await NewKey(of: group)
            _ = try await group.change(.promote, by: key.phone)
            await take(phone, try group.text("hello", from: cat.ana, cat.second))
            #expect(try await count(phone, "held_envelope", "reason = 0") == 1)
            await take(phone, await cat.listRow())
            #expect(try await count(phone, "held_envelope", "reason = 2") == 1)
            await phone.engine.acceptCandidate(group.ana, verified: false)
            #expect(await group.said() == ["hello"])
        }
    }

    // MARK: Commit rows of groups that are not here

    /// Strangers fill all they can, and the friend's invitation still waits for its group.
    @Test(arguments: [false, true]) func aFriendsInvitationHasItsOwnRoom(_ isFriend: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone, isReadable: false)
            // The first of its rows waits for the group to be readable, and the others behind it.
            let blocker = try await WaitingGroup(phone, isReadable: false)
            if isFriend { try await befriend(phone, group.ana) }
            await take(phone, blocker.invitation)
            try await fillCommits(phone, FixedChoices.messagesHeldCommitsOfAbsentGroups - 1, conversation: "'\(blocker.text)'", actor: "'s' || (n % 5)")
            await take(phone, group.invitation, try group.said("hello", by: group.first))
            #expect(try await group.waiting() == (1, isFriend ? 1 : 0))
            #expect(try await count(phone, "held_commit", "actor_account LIKE 's%'") == Int64(FixedChoices.messagesHeldCommitsOfAbsentGroups) - 1)
            guard isFriend else { return }
            await phone.server.setReadable(true, group.id)
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["hello"])
        }
    }

    /// Friend or not, one account's rows end at its share.
    @Test(arguments: [false, true]) func oneAccountsInvitationsHaveAShare(_ isFriend: Bool) async throws {
        try await with { phone in
            let group = try await WaitingGroup(phone, isReadable: false), other = try await WaitingGroup(phone, isReadable: false)
            if isFriend {
                try await befriend(phone, group.ana)
                try await phone.execute("INSERT INTO friend (account_id, handle) VALUES ('\(other.ana.uuidString)', 'cat')")
            }
            let share = FixedChoices.messagesHeldCommitsPerActor
            let blocker = try await WaitingGroup(phone, isReadable: false, by: (group.ana, group.first))
            await take(phone, blocker.invitation)
            try await fillCommits(phone, share - 1, conversation: "'\(blocker.text)'", actor: "'\(group.ana.uuidString)'")
            await take(phone, group.invitation, other.invitation)
            #expect(try await group.waiting().commits == 0)
            #expect(try await other.waiting().commits == 1)
            #expect(try await count(phone, "held_commit", "1") == Int64(share) + 1)
        }
    }

    /// The first of them begins the group; it never goes for a later one.
    @Test func aFullGroupThatIsNotHereKeepsItsInvitation() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone, isReadable: false)
            await take(phone, group.invitation, try group.said("hello", by: group.first))
            try await fillCommits(phone, FixedChoices.messagesHeldCommitsPerConversation - 1, conversation: "'\(group.text)'", actor: "'s' || n")
            await take(phone, try await group.change(.promote, by: group.first))
            #expect(try await group.waiting() == (1, Int64(FixedChoices.messagesHeldCommitsPerConversation)))
            try await phone.execute("DELETE FROM held_commit WHERE actor_account LIKE 's%'")
            await phone.server.setReadable(true, group.id)
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["hello"])
        }
    }

    // MARK: Cost

    /// Each row held is counted against what waits already.
    @Test func countingCostsNothingVisible() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let other = try await WaitingGroup(phone)
            await take(phone, group.invitation, other.invitation)
            for (place, chat) in [("another chat", other.text), ("the same chat", group.text)] {
                var perRow = [Double]()
                for waiting in [0, 1_000, 5_000] {
                    try await phone.execute("DELETE FROM held_envelope")
                    if waiting > 0 {
                        try await phone.execute("""
                            WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < \(waiting))
                            INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at, membership_version)
                            SELECT 1, 1, '\(chat)', 's' || (n % 7), 'd', CAST('i' || n AS BLOB), n % 2, zeroblob(900), \(phone.clock.now), 1 FROM k
                            """)
                    }
                    for n in 0..<200 { await phone.give(try group.said("m\(n)")) }
                    let began = ContinuousClock.now
                    #expect(await phone.engine.drainQueue())
                    perRow.append((ContinuousClock.now - began) / .milliseconds(200))
                }
                print("MEASURE held room, \(place): ms a row with 0, 1,000 and 5,000 waiting: \(perRow)")
            }
            let store = try #require(await phone.engine.store)
            let plan = try await store.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT conversation_server_id, reason, sender_account, count(*) FROM held_envelope GROUP BY 1, 2, 3").map { $0["detail"] as String }
            }
            #expect(plan.contains { $0.contains("COVERING INDEX") })
        }
    }
}

extension MessagesEngine {
    func forgetChain(_ conversation: ID16) { chains[conversation] = nil }
}

extension WaitingGroup {
    mutating func text(_ words: String, from account: ID16, _ device: WaitingDevice) throws -> [String: any Sendable] {
        try envelope(Data(#"{"t":"text","text":"\#(words)","mentions":[]}"#.utf8), .message, .normal, from: account, device)
    }
}

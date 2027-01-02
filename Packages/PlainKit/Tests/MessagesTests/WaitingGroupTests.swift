import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import Testing

/// What waits for a list, or for its group, ends as it would have at its own place
/// (messages-protocol.md §10, §11; messages-storage.md S6.6a). `WaitingGroupWalkTests` walks the
/// orders; here is each rule on its own.
@Suite(.serialized, .timeLimit(.minutes(3))) struct WaitingGroupTests {
    private func with(_ body: (WaitingPhone) async throws -> Void) async throws {
        let phone = try await WaitingPhone.make()
        try await body(phone)
        await phone.stop()
    }

    private func take(_ phone: WaitingPhone, _ rows: [String: any Sendable]...) async {
        for row in rows { await phone.give(row) }
        #expect(await phone.engine.drainQueue())
    }

    /// The account's record names the deletion.
    private func hearDeleted(_ group: WaitingGroup, through place: UInt64) async {
        #expect(await group.phone.engine.applySettings(
            ["cleared": [group.text: NSNumber(value: place)], "cleared_by": [group.text: ID16.random().uuidString]], pendingSeen: []
        ))
    }

    // MARK: Deletions

    @Test func aDeletionCountsForAGroupThatIsNotHere() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone, isReadable: false)
            await take(phone, group.invitation, try group.named("Trip", by: group.first), try group.said("before", by: group.first))
            #expect(try await group.state() == nil)
            let deletion = try await group.deletedElsewhere(through: group.seq)
            await take(phone, try #require(deletion))
            await phone.server.setReadable(true, group.id)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.state() == .deleted)
            await take(phone, try group.said("after", by: group.first))
            #expect(try await group.state() == .active)
            #expect(await group.said() == ["after"])
            #expect(try await group.title() == nil)
            #expect(try await group.failures() == [])
        }
    }

    @Test func aGroupBeginsBehindItsDeletion() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await hearDeleted(group, through: 9)
            group.skip(to: 5)
            await take(phone, group.invitation, try group.said("before", by: group.first))
            #expect(try await group.state() == .deleted)
            #expect(await group.said() == [])
            #expect(try await group.failures() == [])
            #expect(try await phone.int("SELECT count(*) FROM history_out") == 0)
            group.skip(to: 10)
            await take(phone, try group.said("after", by: group.first))
            #expect(try await group.state() == .active)
            #expect(await group.said() == ["after"])
        }
    }

    @Test func onlyALaterInvitationBringsADeletedGroupBack() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, await group.listRow())
            #expect(try await group.state() == .active)
            await hearDeleted(group, through: 4)
            #expect(try await group.state() == .deleted)
            await take(phone, try await group.change(.remove), try await group.change(.add))
            #expect(try await group.state() == .deleted)
            await take(phone, try await group.change(.remove), try await group.change(.add))
            #expect(try await group.state() == .active)
        }
    }

    @Test(arguments: [false, true]) func aDeletionTakesTheWordsThatWait(_ isHere: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone, isReadable: isHere)
            await take(phone, group.invitation, try group.said("firstword"))
            #expect(!phone.files(with: "firstword").isEmpty)
            let through = group.seq, later = try group.said("laterword"), deletion = try await group.deletedElsewhere(through: through)
            await take(phone, later, try #require(deletion))
            #expect(await phone.isGone("firstword", within: 5))
            #expect(try await group.waiting() == (1, isHere ? 0 : 1))
            await phone.server.setReadable(true, group.id)
            await take(phone, await group.listRow())
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["laterword"])
        }
    }

    @Test func theAccountsRecordTakesTheWordsThatWait() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone, isReadable: false)
            await take(phone, group.invitation, try group.said("firstword"))
            await hearDeleted(group, through: group.seq)
            #expect(await phone.isGone("firstword", within: 5))
            #expect(try await group.waiting() == (0, 1))
        }
    }

    @Test func aDeletionHereCountsWhatWaits() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try group.said("firstword"))
            #expect(try await group.waiting().envelopes == 1)
            try await phone.engine.deleteConversation(conversationID: group.text)
            #expect(await phone.isGone("firstword", within: 5))
            #expect(try await group.waiting().envelopes == 0)
            await take(phone, await group.listRow())
            #expect(try await group.state() == .deleted)
            #expect(await group.said() == [])
        }
    }

    @Test func aGroupTheAccountIsOutOfComesBackAsLeft() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            try await phone.engine.deleteConversation(conversationID: group.text)
            await take(phone, try group.said("after"), try await group.change(.remove))
            await take(phone, await group.listRow())
            #expect(try await group.state() == .left)
            #expect(await group.said() == ["after"])
        }
    }

    /// The delete's place is before the invitation, whichever comes first.
    @Test(arguments: [false, true]) func aDeletionLeavesAGroupOfALaterInvitation(_ isFirst: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, await group.listRow(), group.invitation, try await group.change(.remove))
            let place = group.seq
            if isFirst { await hearDeleted(group, through: place) }
            await take(phone, try await group.change(.add))
            if !isFirst { await hearDeleted(group, through: place) }
            #expect(try await group.state() == .active)
        }
    }

    @Test(arguments: [false, true]) func aGroupTheAccountIsOutOfGoesWithItsDeletion(_ isHere: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, await group.listRow(), group.invitation, try group.said("first"), try await group.change(.remove))
            #expect(try await group.state() == .left)
            if isHere { try await phone.engine.deleteConversation(conversationID: group.text) } else { await hearDeleted(group, through: group.seq) }
            #expect(try await group.state() == .deleted)
        }
    }

    /// The edit came from a phone that is known, its message from one that is not.
    @Test func aDeletionTakesTheEditOfAMessageThatWaits() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            await take(phone, try group.envelope(BodyEncoder.editText(target: .random(), text: "editword"), .control, .none, from: nil, group.first))
            let parked = "SELECT count(*) FROM pending_effect"
            #expect(try await phone.int(parked, []) == 1)
            let place = group.seq
            await take(phone, try group.said("later", by: group.first))
            await hearDeleted(group, through: place)
            #expect(try await phone.int(parked, []) == 0)
            #expect(await group.said() == ["later"])
        }
    }

    /// Both are later than the deletion, which leaves no message here.
    @Test func anEditPastTheDeletionWaitsOnForItsMessage() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try group.said("old", by: group.first))
            let place = group.seq
            let message = try group.said("before the edit")
            let client = try #require((message["client_id"] as? String).flatMap(ID16.init(uuidString:)))
            // Another phone of the friend, so it is known here.
            let edit = try group.envelope(BodyEncoder.editText(target: client, text: "edited"), .control, .none, from: nil, group.first)
            await take(phone, message, edit)
            await hearDeleted(group, through: place)
            #expect(try await group.state() == .deleted)
            await take(phone, await group.listRow())
            #expect(await group.said() == ["edited"])
        }
    }

    // MARK: A group that is not here

    /// The commit it waits behind goes by age; what came later has its own time.
    @Test func whatCameLaterOutlivesACommitThatWaitedTooLong() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone, isReadable: false)
            await take(phone, group.invitation)
            phone.clock.advance(FixedChoices.messagesHeldCommitMaxAge - 60)
            await take(phone, try group.said("first", by: group.first))
            phone.clock.advance(120)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting() == (1, 0))
            await phone.server.setReadable(true, group.id)
            await take(phone, try await group.change(.promote, group.ana, by: group.first))
            #expect(await group.said() == ["first"])
        }
    }

    @Test func whatIsSaidBeforeItsGroupIsHereWaits() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, try group.named("Trip", by: group.first), try group.said("first", by: group.first))
            #expect(try await group.waiting().envelopes == 2)
            await take(phone, group.invitation)
            #expect(await group.said() == ["first"])
            #expect(try await group.title() == "Trip")
            #expect(try await group.waiting() == (0, 0))
            await take(phone, try group.said("second", by: group.first))
            #expect(await group.said() == ["first", "second"])
        }
    }

    /// Put in by someone the account does not know.
    @Test(arguments: [false, true]) func aRequestBeginsWithWhatWaitedForIt(_ isDeletedBefore: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await phone.server.ask(phone.own, group.id)
            let first = try group.said("firstword", by: group.first)
            await take(phone, first)
            #expect(try await group.waiting().envelopes == 1)
            if isDeletedBefore { await hearDeleted(group, through: group.seq) }
            await take(phone, group.invitation)
            #expect(try await group.waiting() == (0, 0))
            #expect(try await group.state() == (isDeletedBefore ? .deleted : .request))
            #expect(await group.said() == (isDeletedBefore ? [] : ["firstword"]))
            if isDeletedBefore { #expect(await phone.isGone("firstword", within: 5)) }
            #expect(await phone.me.probe.requests.contains { $0.id == group.text } == !isDeletedBefore)
            #expect(await !phone.me.probe.conversations.contains { $0.id == group.text })
            #expect(try await group.failures() == [])
        }
    }

    @Test func aGroupWhoseCommitsCannotBeReadWaits() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone, isReadable: false)
            await take(phone, group.invitation, try group.said("first", by: group.first), try await group.change(.promote, by: group.first))
            #expect(try await group.waiting() == (1, 2))
            await phone.server.setReadable(true, group.id)
            await take(phone, try await group.change(.demote, by: group.first))
            #expect(try await group.waiting() == (0, 0))
            #expect(await group.said() == ["first"])
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 4)
        }
    }

    enum Limit: String, CaseIterable, Sendable { case group, sender, all }

    @Test(arguments: Limit.allCases) func whatWaitsForAGroupHasALimit(_ limit: Limit) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let (count, conversation, sender) = switch limit {
            case .group: (FixedChoices.messagesHeldEnvelopesPerConversation, "'\(group.text)'", "'s' || n")
            case .sender: (FixedChoices.messagesHeldEnvelopesPerSender, "'c' || n", "'\(group.ana.uuidString)'")
            case .all: (FixedChoices.messagesHeldEnvelopesOfAbsentGroups, "'c' || n", "'s' || n")
            }
            try await phone.execute("""
                WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < \(count - 1))
                INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at)
                SELECT 1, 1, \(conversation), \(sender), 'd', CAST('i' || n AS BLOB), 3, x'00', \(phone.clock.now) FROM k
                """)
            await take(phone, try group.said("the last", by: group.first))
            #expect(try await group.failures() == [])
            await take(phone, try group.said("one more", by: group.first))
            #expect(try await group.failures() == [4])
            await take(phone, group.invitation)
            #expect(await group.said() == ["the last"])
        }
    }

    /// `count` rows that wait for groups that are not here.
    private func fill(_ phone: WaitingPhone, _ count: Int, conversation: String, sender: String) async throws {
        try await phone.execute("""
            WITH RECURSIVE k(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM k WHERE n < \(count))
            INSERT INTO held_envelope (queue_number, seq, conversation_server_id, sender_account, sender_device, client_id, reason, plaintext, received_at)
            SELECT 1, 1, \(conversation), \(sender), 'd', CAST(\(sender) || 'i' || n AS BLOB), 3, x'00', \(phone.clock.now) FROM k
            """)
    }

    enum Friendship: String, CaseIterable, Sendable { case server, accepted, blocked }

    private func befriend(_ phone: WaitingPhone, _ account: ID16, _ how: Friendship) async throws {
        let id = account.uuidString
        switch how {
        case .server: try await phone.execute("INSERT INTO friend (account_id, handle) VALUES ('\(id)', 'ana')")
        case .accepted: try await phone.execute("INSERT INTO contact (account_id, state, updated_at) VALUES ('\(id)', 1, 1)")
        case .blocked:
            try await phone.execute("INSERT INTO friend (account_id, handle) VALUES ('\(id)', 'ana')")
            try await phone.execute("INSERT INTO block (account_id, blocked_at) VALUES ('\(id)', 1)")
        }
    }

    /// Accounts nobody here knows fill all they can, the friend's own group too.
    @Test(arguments: Friendship.allCases) func waitingMessagesOfFriendsHaveARoomOfTheirOwn(_ how: Friendship) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            try await befriend(phone, group.ana, how)
            try await fill(phone, FixedChoices.messagesHeldEnvelopesOfAbsentGroups, conversation: "'c' || (n % 5)", sender: "'s' || (n % 5)")
            try await fill(phone, FixedChoices.messagesHeldEnvelopesPerConversation, conversation: "'\(group.text)'", sender: "'t' || n")
            await take(phone, try group.said("hello", by: group.first))
            #expect(try await group.failures() == (how == .blocked ? [4] : []))
            await take(phone, group.invitation)
            #expect(await group.said() == (how == .blocked ? [] : ["hello"]))
        }
    }

    @Test func friendsTakeNoRoomOfOthers() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            try await phone.execute("INSERT INTO friend (account_id, handle) VALUES ('f1', 'f1'), ('f2', 'f2'), ('f3', 'f3'), ('f4', 'f4'), ('f0', 'f0')")
            try await fill(phone, FixedChoices.messagesHeldEnvelopesOfAbsentGroups, conversation: "'c' || (n % 5)", sender: "'f' || (n % 5)")
            await take(phone, try group.said("hello", by: group.first))
            #expect(try await group.failures() == [])
        }
    }

    /// Its header stays, never its words, and the group shows that a message is missing.
    @Test func aFriendsMessageWithNoRoomLeftShowsInItsPlace() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            try await befriend(phone, group.ana, .server)
            try await fill(phone, FixedChoices.messagesHeldEnvelopesPerSender - 1, conversation: "'c' || n", sender: "'\(group.ana.uuidString)'")
            await take(phone, try group.said("the last", by: group.first), try group.said("one more", by: group.first))
            #expect(try await group.failures() == [])
            #expect(try await phone.int("SELECT count(*) FROM held_envelope WHERE reason = 4") == 1)
            let kept = try await phone.int("SELECT max(length(plaintext)) FROM held_envelope WHERE reason = 4")
            #expect(try #require(kept) < 400)
            // A name has no place in the chat.
            await take(phone, try group.named("Trip", by: group.first))
            #expect(try await group.failures() == [4])
            await take(phone, group.invitation)
            #expect(await group.said().first == "the last")
            #expect(try await phone.int("""
                SELECT count(*) FROM receive_failure f JOIN message m ON m.id = f.message_id WHERE f.conversation_server_id = ? AND f.result = 0 AND m.kind = 4
                """, [group.text]) == 1)
            #expect(try await group.waiting().envelopes == 0)
        }
    }

    @Test func aFriendsMessagesPastTheMarksAreFiled() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            try await befriend(phone, group.ana, .server)
            try await fill(phone, FixedChoices.messagesHeldEnvelopesPerSender, conversation: "'c' || n", sender: "'\(group.ana.uuidString)'")
            try await fill(phone, FixedChoices.messagesHeldMarksOfFriends - 1, conversation: "'m' || n", sender: "'\(group.ana.uuidString)'")
            try await phone.execute("UPDATE held_envelope SET reason = 4 WHERE conversation_server_id LIKE 'm%'")
            await take(phone, try group.said("marked", by: group.first), try group.said("filed", by: group.first))
            #expect(try await group.waiting().envelopes == 1)
            #expect(try await group.failures() == [4])
        }
    }

    @Test func whatWaitsTooLongForItsGroupIsFiled() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, try group.said("first", by: group.first))
            phone.clock.advance(FixedChoices.messagesHeldCommitMaxAge - 60)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            phone.clock.advance(120)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 0)
            #expect(try await group.failures() == [4])
        }
    }

    // MARK: Commits that come together

    @Test func commitsThatComeTogetherAreTakenOneByOne() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, await group.listRow(), try group.named("Trip"), try group.said("first"))
            #expect(try await group.title() == "Trip")
            _ = try await group.change(.remove)
            _ = try await group.change(.add)
            await take(phone, try group.said("later"))
            #expect(try await group.state() == .active)
            #expect(try await group.title() == nil)
            #expect(await group.said() == ["first", "later"])
            let rows = "SELECT count(*) FROM member m JOIN contact p ON p.id = m.contact_id JOIN conversation c ON c.id = m.conversation_id WHERE c.server_id = ? AND p.account_id = ?"
            #expect(try await phone.int(rows + " AND m.left_version = 3", [group.text, phone.own.uuidString]) == 1)
            #expect(try await phone.int(rows + " AND m.joined_version = 4 AND m.left_version IS NULL", [group.text, phone.own.uuidString]) == 1)
        }
    }

    @Test func aNameFromBeforeTheRemovalStaysAway() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            let named = try group.named("Trip")
            await take(phone, group.invitation, named, try await group.change(.remove, by: group.first), try await group.change(.add, by: group.first))
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 4)
            await take(phone, await group.listRow())
            #expect(try await group.waiting() == (0, 0))
            #expect(try await group.title() == nil)
            await take(phone, try group.named("Again"))
            #expect(try await group.title() == "Again")
        }
    }

    @Test func missingCommitsThatEndOutsideLeaveTheGroup() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, await group.listRow(), try group.said("first"))
            _ = try await group.change(.remove)
            _ = try await group.change(.add)
            _ = try await group.change(.remove)
            _ = try await group.change(.add, .random())
            await take(phone, try group.said("later"))
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 6)
            #expect(try await group.state() == .left)
            let lines = await phone.me.texts(in: group.text).filter { $0.hasPrefix("<notice:") }
            #expect(!lines.isEmpty)
            #expect(lines.filter { $0.contains("added") }.count == 1)
        }
    }

    // MARK: How it ends

    enum Refusal: String, CaseIterable, Sendable { case earlierVersion, unknownVersion }

    private func refused(_ why: Refusal, _ group: inout WaitingGroup) throws -> [String: any Sendable] {
        let last = group.commits[1].commit
        let named = switch why {
        case .earlierVersion: group.commits[0].commit
        // One the server has nothing for.
        case .unknownVersion:
            try SignedCommit(
                signing: Commit(
                    conversationID: group.id, kind: .group, predVersion: last.commit.newVersion, predHash: last.commitHash, op: .promote,
                    actorAccount: group.ana, actorDevice: group.second.id, issuedAt: group.phone.clock.now, targets: [group.phone.own],
                    members: last.commit.members
                ), with: group.second.key
            )
        }
        return try group.envelope(Data(#"{"t":"text","text":"no","mentions":[]}"#.utf8), .message, .normal, after: named)
    }

    @Test(arguments: Refusal.allCases) func whatWaitedLeavesTheLineItsRowWouldLeave(_ why: Refusal) async throws {
        try await with { phone in
            var before = try await WaitingGroup(phone), after = try await WaitingGroup(phone)
            await take(phone, before.invitation, await before.listRow(), try refused(why, &before))
            let expected = try await before.failures()
            #expect(expected == [why == .earlierVersion ? 4 : 5])
            await take(phone, after.invitation, try refused(why, &after), try after.said("good"))
            #expect(try await after.waiting().envelopes == 2)
            await take(phone, await after.listRow())
            #expect(try await after.failures() == expected)
            #expect(try await after.waiting() == (0, 0))
            #expect(await after.said() == ["good"])
        }
    }

    @Test func whatWaitedWaitsOnWithoutNetwork() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation)
            _ = try await group.change(.promote, by: group.first)
            await take(phone, try group.said("first"))
            await phone.server.show(group.lists, of: group.ana)
            // The list is known, the commits are not.
            _ = try? await phone.engine.refreshDevices(group.ana)
            await phone.server.setOffline(true)
            await phone.engine.resumeHeld(from: nil)
            #expect(try await group.waiting().envelopes == 1)
            #expect(try await group.failures() == [])
            await phone.server.setOffline(false)
            await phone.engine.resumeHeld(from: nil)
            #expect(await group.said() == ["first"])
        }
    }

    /// `line`: its failure line is refused too.
    @Test(arguments: [false, true]) func oneTheStoreRefusesLeavesTheOthers(_ line: Bool) async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try group.said("refused"), try group.said("good"))
            try await phone.execute("CREATE TEMP TRIGGER refuse_message BEFORE INSERT ON main.message WHEN new.body = 'refused' BEGIN SELECT RAISE(ABORT, 'refused'); END")
            if line {
                try await phone.execute("CREATE TEMP TRIGGER refuse_line BEFORE INSERT ON main.receive_failure BEGIN SELECT RAISE(ABORT, 'refused'); END")
            }
            await take(phone, await group.listRow())
            #expect(try await group.waiting() == (0, 0))
            #expect(try await group.failures() == (line ? [] : [0]))
            #expect(await group.said() == (line ? ["good"] : ["<unreadable>", "good"]))
        }
    }

    @Test func aCommitTheStoreRefusesLeavesTheOthers() async throws {
        try await with { phone in
            var group = try await WaitingGroup(phone)
            await take(phone, group.invitation, try await group.change(.promote), try await group.change(.demote), try group.said("good"))
            #expect(try await group.waiting() == (1, 2))
            try await phone.execute(
                "CREATE TEMP TRIGGER refuse_commit BEFORE UPDATE OF membership_version ON main.conversation WHEN new.membership_version = 3 BEGIN SELECT RAISE(ABORT, 'refused'); END"
            )
            await take(phone, await group.listRow())
            #expect(try await group.waiting() == (0, 0))
            #expect(await phone.engine.chain(of: group.id)?.receiveState.version == 4)
            #expect(await group.said() == ["good"])
        }
    }
}

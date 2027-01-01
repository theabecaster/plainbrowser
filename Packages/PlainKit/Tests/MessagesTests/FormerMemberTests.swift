import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

extension MessagesEngine {
    /// The commits stored for a chat cannot be built into a chain again.
    fileprivate func loseChainForTest(_ conversation: ID16) async throws {
        try await store?.write { db in
            try db.execute(sql: "DELETE FROM membership_change WHERE conversation_id = (SELECT id FROM conversation WHERE server_id = ?)", arguments: [conversation.uuidString])
        }
        chains[conversation] = nil
    }

    fileprivate func insertAgainForTest(_ chain: MembershipChain, state: StoredConversationState) async throws {
        guard let s = scope, let store = s.store, let own = s.own else { throw StoreRetired() }
        let account = own.account, sessionKey = s.key, now = nowMs
        try await store.write { db in
            try self.insertConversation(chain, state: state, mutedUntil: nil, generation: nil, in: db, nowMs: now, own: account, sessionKey: sessionKey)
        }
    }
}

/// A group this account was taken out of, or put back in: the chat ends in the same state on a
/// phone that was away as on one that was online, and the rows behind it come through.
@Suite(.serialized, .timeLimit(.minutes(3))) struct FormerMemberTests {
    enum Out: String, Sendable, CaseIterable { case removed, leftOnOtherPhone }

    let server = FakeServer()

    // MARK: People and phones

    private func phone(_ secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL? = nil) async -> TestDevice {
        await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: GroupSeenTests.fastSleep)
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("stream") { await d.probe.connection == .connected }
    }

    private func person(_ name: String, directory: URL? = nil) async throws -> TestDevice {
        let d = await phone(directory: directory)
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    private func secondPhone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await phone(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("the second phone is ready") { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    /// Ana's group with Cy; Dan's DM with Ben. `away` and `home` are two phones of Ben's.
    private struct World {
        let ana, cy, dan, away, home: TestDevice
        let benID, cyID, group, dm: String
        var everyone: [TestDevice] { [ana, cy, dan, away, home] }
    }

    /// `friend`: Ben has accepted Ana, so a group she puts him in is no request.
    private func world(friend: Bool, directory: URL? = nil) async throws -> World {
        let ana = try await person("ana"), cy = try await person("cy"), dan = try await person("dan")
        let away = try await person("ben", directory: directory), home = try await secondPhone(of: away, name: "ben")
        let benID = await away.accountID, cyID = await cy.accountID
        _ = try await ana.engine.openConversation(withAccount: cyID)
        if friend { _ = try await ana.engine.openConversation(withAccount: benID) } else { _ = try await ana.engine.lookUp(handle: "ben") }
        let dm = try await dan.engine.openConversation(withAccount: benID)
        _ = await dan.send("before", in: dm)
        for d in [away, home] {
            try await eventually("before") { await d.said(in: dm) == ["before"] }
            try await trace(d)
        }
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [cyID])
        try await eventually("Cy has the group") { await cy.probe.conversations.contains { $0.id == group } }
        return World(ana: ana, cy: cy, dan: dan, away: away, home: home, benID: benID, cyID: cyID, group: group, dm: dm)
    }

    private func stop(_ w: World, _ more: TestDevice...) async {
        for d in w.everyone + more {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    // MARK: What a phone holds

    /// Every state a chat had in this phone's store is kept, in order.
    private func trace(_ d: TestDevice) async throws {
        let store = try #require(await d.engine.store)
        try await store.write { db in
            try db.execute(sql: "CREATE TABLE trace (n INTEGER PRIMARY KEY, id TEXT, state INTEGER)")
            try db.execute(sql: "CREATE TRIGGER trace_new AFTER INSERT ON conversation BEGIN INSERT INTO trace (id, state) VALUES (new.server_id, new.state); END")
            try db.execute(sql: """
                CREATE TRIGGER trace_move AFTER UPDATE OF state ON conversation WHEN new.state <> old.state
                BEGIN INSERT INTO trace (id, state) VALUES (new.server_id, new.state); END
                """)
        }
    }

    private func states(_ d: TestDevice, _ group: String) async -> [StoredConversationState] {
        guard let store = await d.engine.store else { return [] }
        return (try? await store.read { db in
            try Int64.fetchAll(db, sql: "SELECT state FROM trace WHERE id = ? ORDER BY n", arguments: [group]).compactMap(StoredConversationState.init(rawValue:))
        }) ?? []
    }

    /// `or`: another order that is as right.
    private func reaches(_ d: TestDevice, _ group: String, _ expected: [StoredConversationState], or other: [StoredConversationState]? = nil) async throws {
        do {
            try await eventually("the states", seconds: 15) {
                let now = await states(d, group)
                return now == expected || now == other
            }
        } catch {
            Issue.record("the chat went through \(await states(d, group)), not \(expected)\(other.map { " or \($0)" } ?? "")")
        }
    }

    /// `d` has every commit `other` has. A change is made on the members its phone knows: adding
    /// someone whose removal it has not read yet does nothing.
    private func catchesUp(_ d: TestDevice, with other: TestDevice, _ group: String) async throws {
        let id = try #require(ID16(uuidString: group))
        let version = try #require(await other.engine.chain(of: id)).sendState.version
        try await eventually("the other's commits", seconds: 15) { await d.engine.chain(of: id)?.sendState.version ?? 0 >= version }
    }

    private func isRequest(_ d: TestDevice, _ group: String, from: String) async -> Bool {
        await d.probe.requests.contains { $0.id == group && $0.from.id.lowercased() == from.lowercased() }
    }

    private func isListed(_ d: TestDevice, _ group: String) async -> Bool { await d.probe.conversations.contains { $0.id == group } }

    private func device(_ d: TestDevice) async throws -> ID16 { try #require(await d.engine.own?.device) }

    // MARK: Taken out while away

    /// The server says what the group was when the account was taken out, or that it finds nothing.
    @Test(arguments: Out.allCases.flatMap { [($0, true), ($0, false)] }, [true, false])
    func aGroupJoinedAndLostWhileAwayLetsTheRowsBehindThrough(way: (out: Out, friend: Bool), isFound: Bool) async throws {
        let (out, friend) = way
        await server.setHidesFormer(!isFound)
        let w = try await world(friend: friend)
        let other = try await secondPhone(of: w.away, name: "ben")
        try await w.away.engine.closeForTest()
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        try await reaches(w.home, w.group, [friend ? .active : .request])
        _ = await w.ana.send("one", in: w.group)
        for d in [w.home, other] { try await eventually("one") { await d.said(in: w.group) == ["one"] } }
        switch out {
        case .removed: try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        case .leftOnOtherPhone: try await other.engine.changeGroup(conversationID: w.group, change: .leave)
        }
        try await reaches(w.home, w.group, [friend ? .active : .request, .left])
        _ = await w.dan.send("behind", in: w.dm)

        try await online(w.away)
        try await eventually("the message behind") { await w.away.said(in: w.dm) == ["before", "behind"] }
        try await reaches(w.away, w.group, isFound ? [.request, .left] : [])
        #expect(await w.away.said(in: w.group) == (isFound ? ["one"] : []))
        let away = try await device(w.away)
        try await eventually("everything is acknowledged") { await server.queuedRows(of: away) == 0 }
        await stop(w, other)
    }

    /// Plain ends between the row that adds the account and the one that takes it out. `taps`: the
    /// person taps Accept in between, when the server already counts them out.
    @Test(arguments: [false, true]) func aGroupLostBetweenTwoStartsEndsClosed(taps: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-former-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let w = try await world(friend: false, directory: directory)
        let away = try await device(w.away), group = try #require(ID16(uuidString: w.group))
        try await w.away.engine.closeForTest()
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        _ = await w.ana.send("one", in: w.group)
        try await eventually("one") { await w.home.said(in: w.group) == ["one"] }
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        try await reaches(w.home, w.group, [.request, .left])
        _ = await w.dan.send("behind", in: w.dm)
        try await eventually("behind") { await w.home.said(in: w.dm) == ["before", "behind"] }

        await server.endQueue(of: away, atFirstCommitOf: group)
        #expect(await w.away.engine.drainQueue())
        #expect(await states(w.away, w.group) == [.request])
        await w.away.probe.stop()
        try #require(await w.away.engine.store).close()

        let back = await phone(w.away.secrets, directory: directory)
        try await eventually("Plain starts again") { await back.probe.account.isReady }
        try await eventually("the request shows") { await isRequest(back, w.group, from: await w.ana.accountID) }
        if taps {
            let bundles = await server.requests(forAccount: "ben").filter { $0 == "POST /v1/bundles" }.count
            await #expect(throws: (any Error).self) { try await back.engine.accept(requestID: w.group) }
            #expect(await states(back, w.group) == [.request])
            #expect(await server.requests(forAccount: "ben").filter { $0 == "POST /v1/bundles" }.count == bundles)
        }
        await server.endQueue(of: away, atFirstCommitOf: nil)
        try await online(back)
        try await eventually("the message behind") { await back.said(in: w.dm) == ["before", "behind"] }
        try await reaches(back, w.group, [.request, .left])
        #expect(await back.said(in: w.group) == ["one"])
        try await eventually("no request shows") { await !isRequest(back, w.group, from: await w.ana.accountID) }
        #expect(await back.probe.conversations.first { $0.id == w.group }?.isReadOnly == true)
        #expect(await server.requests(forAccount: "ben").contains { $0.hasPrefix("POST /v1/conversations/\(w.group)/accept") } == taps)
        try await eventually("everything is acknowledged") { await server.queuedRows(of: away) == 0 }
        await stop(w, back)
    }

    /// A photo sent into a group request waits for the accept; taken out, it is not sent and says so.
    @Test func aPhotoHeldInAGroupRequestIsNotSentAfterTheRemoval() async throws {
        let w = try await world(friend: false)
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        try await reaches(w.home, w.group, [.request])
        let media = MediaTests(), picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: w.home, in: w.group)
        let store = try #require(await w.home.engine.store)
        let mark: @Sendable () async -> String? = {
            (try? await store.read { db in try String.fetchOne(db, sql: "SELECT last_error FROM outbox WHERE state = 6") }) ?? nil
        }
        try await eventually("the photo is held") { await mark() == MessagesEngine.uploadHeld }
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        try await reaches(w.home, w.group, [.request, .left])
        await w.home.engine.setActive(false)
        try await eventually("offline") { await w.home.probe.connection != .connected }
        try await online(w.home)
        try await eventually("it says it was not sent") { await media.item(photo, on: w.home, in: w.group)?.delivery == .failed }
        let asked = await server.count("POST /v1/attachments")
        await w.home.engine.setActive(false)
        try await eventually("offline") { await w.home.probe.connection != .connected }
        try await online(w.home)
        await w.home.engine.recheckRequests()
        #expect(await server.count("POST /v1/attachments") == asked)
        #expect(await w.ana.said(in: w.group).isEmpty)
        await stop(w)
    }

    // MARK: Put back in

    /// The person who puts the account back decides, as at a first add: someone it has not accepted
    /// asks again.
    @Test(arguments: [true, false]) func beingPutBackAsksAsAFirstAddDoes(friend: Bool) async throws {
        let w = try await world(friend: friend)
        let first: StoredConversationState = friend ? .active : .request
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        for d in [w.away, w.home] { try await reaches(d, w.group, [first]) }
        try await w.away.engine.closeForTest()
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        try await reaches(w.home, w.group, [first, .left])
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        try await reaches(w.home, w.group, [first, .left, first])
        _ = await w.ana.send("again", in: w.group)
        try await online(w.away)
        try await reaches(w.away, w.group, [first, .left, first])
        let anaID = await w.ana.accountID
        for d in [w.away, w.home] {
            try await eventually("again") { await d.said(in: w.group).contains("again") }
            #expect(await states(d, w.group) == [first, .left, first])
            try await eventually("where it shows") {
                let asks = await isRequest(d, w.group, from: anaID), listed = await isListed(d, w.group)
                return asks == !friend && listed == friend
            }
        }
        if !friend {
            try await w.home.engine.accept(requestID: w.group)
            for d in [w.away, w.home] { try await reaches(d, w.group, [.request, .left, .request, .active]) }
        }
        await stop(w)
    }

    /// Accepted before the removal: that accept holds for the person who had asked, not for another.
    @Test(arguments: [true, false]) func anEarlierAcceptHoldsForThePersonWhoAsked(bySamePerson: Bool) async throws {
        let w = try await world(friend: false)
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .promote([w.cyID]))
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        // Both: a phone that reads the add after the accept opens the chat at once.
        for d in [w.away, w.home] { try await reaches(d, w.group, [.request]) }
        try await w.home.engine.accept(requestID: w.group)
        for d in [w.away, w.home] { try await reaches(d, w.group, [.request, .active]) }
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        for d in [w.away, w.home] { try await reaches(d, w.group, [.request, .active, .left]) }
        let adder = bySamePerson ? w.ana : w.cy
        try await catchesUp(adder, with: w.ana, w.group)
        try await adder.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        for d in [w.away, w.home] {
            try await reaches(d, w.group, [.request, .active, .left, bySamePerson ? .active : .request])
            if !bySamePerson { try await eventually("Cy asks") { await isRequest(d, w.group, from: w.cyID) } }
        }
        await stop(w)
    }

    /// A phone that left the group itself holds it as deleted.
    @Test(arguments: [true, false]) func aGroupThisPhoneLeftComesBack(friend: Bool) async throws {
        let w = try await world(friend: friend)
        let first: StoredConversationState = friend ? .active : .request
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        for d in [w.away, w.home] { try await reaches(d, w.group, [first]) }
        try await w.home.engine.changeGroup(conversationID: w.group, change: .leave)
        try await reaches(w.away, w.group, [first, .left])
        // The leave's own row may close the chat just before the leave is done here.
        try await reaches(w.home, w.group, [first, .deleted], or: [first, .left, .deleted])
        try await catchesUp(w.ana, with: w.away, w.group)
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        try await reaches(w.away, w.group, [first, .left, first])
        try await reaches(w.home, w.group, [first, .deleted, first], or: [first, .left, .deleted, first])
        await stop(w)
    }

    private func adder(_ d: TestDevice, _ group: String) async throws -> String? {
        let store = try #require(await d.engine.store)
        return try await store.read { db in
            try String.fetchOne(db, sql: "SELECT k.account_id FROM conversation c JOIN contact k ON k.id = c.added_by_contact_id WHERE c.server_id = ?", arguments: [group])
        }
    }

    /// The add then goes the way of a new conversation, onto the row of the closed chat. `friend`:
    /// Ana, whom Ben accepted, puts him back; else Cy, whom he did not.
    @Test(arguments: [true, false], [true, false])
    func beingPutBackOpensAChatWhoseCommitsAreLost(friend: Bool, outAgain: Bool) async throws {
        let w = try await world(friend: true)
        let group = try #require(ID16(uuidString: w.group))
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .promote([w.cyID]))
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        for d in [w.away, w.home] { try await reaches(d, w.group, [.active]) }
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        for d in [w.away, w.home] { try await reaches(d, w.group, [.active, .left]) }
        try await w.away.engine.closeForTest()
        try await w.away.engine.loseChainForTest(group)
        #expect(try await w.away.engine.storedChain(of: group) == nil)

        let by = friend ? w.ana : w.cy, byID = await by.accountID
        try await catchesUp(by, with: w.ana, w.group)
        try await by.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        let back: StoredConversationState = friend ? .active : .request
        try await reaches(w.home, w.group, [.active, .left, back])
        if outAgain {
            try await catchesUp(w.ana, with: by, w.group)
            try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
            try await reaches(w.home, w.group, [.active, .left, back, .left])
        }
        try await online(w.away)
        // Out again before the row is read, the server calls every former member's chat a request.
        try await reaches(w.away, w.group, outAgain ? [.active, .left, .request, .left] : [.active, .left, back])
        for d in [w.away, w.home] { #expect(try await adder(d, w.group)?.lowercased() == byID.lowercased()) }
        if !outAgain {
            _ = await w.ana.send("again", in: w.group)
            try await eventually("again") { await w.away.said(in: w.group) == ["again"] }
            #expect(await states(w.away, w.group) == [.active, .left, back])
        }
        await stop(w)
    }

    /// Whatever state it is inserted with, a chain without this account ends closed.
    @Test func aChainWithoutThisAccountStaysClosed() async throws {
        let w = try await world(friend: true)
        let group = try #require(ID16(uuidString: w.group))
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        try await reaches(w.home, w.group, [.active])
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        try await reaches(w.home, w.group, [.active, .left])
        let chain = try #require(try await w.home.engine.storedChain(of: group))
        try await w.home.engine.insertAgainForTest(chain, state: .active)
        #expect(await states(w.home, w.group).last == .left)
        await stop(w)
    }

    /// The rows of the removal and of the add expired: a message names the commits it needs.
    @Test func beingPutBackIsLearnedFromAMessageToo() async throws {
        let w = try await world(friend: true)
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .promote([w.cyID]))
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        for d in [w.away, w.home] { try await reaches(d, w.group, [.active]) }
        let away = try await device(w.away)
        try await w.away.engine.closeForTest()
        try await w.ana.engine.changeGroup(conversationID: w.group, change: .remove([w.benID]))
        try await catchesUp(w.cy, with: w.ana, w.group)
        try await w.cy.engine.changeGroup(conversationID: w.group, change: .add([w.benID]))
        try await reaches(w.home, w.group, [.active, .left, .request])
        await server.expireQueue(of: away)
        _ = await w.ana.send("later", in: w.group)
        try await eventually("later") { await w.home.said(in: w.group) == ["later"] }
        try await online(w.away)
        try await eventually("later, on the phone that was away") { await w.away.said(in: w.group) == ["later"] }
        try await reaches(w.away, w.group, [.active, .left, .request])
        try await eventually("Cy asks") { await isRequest(w.away, w.group, from: w.cyID) }
        await stop(w)
    }
}

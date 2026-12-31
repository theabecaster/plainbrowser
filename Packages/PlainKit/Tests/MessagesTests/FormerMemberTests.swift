import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A group this account was taken out of, or put back in: the chat ends in the same state on a
/// phone that was away as on one that was online, and the rows behind it come through.
@Suite(.serialized, .timeLimit(.minutes(3))) struct FormerMemberTests {
    enum Out: String, Sendable, CaseIterable { case removed, leftOnOtherPhone }

    let server = FakeServer()
    static let fastSleep: @Sendable (TimeInterval) async -> Void = { _ in try? await Task.sleep(for: .milliseconds(5)) }

    // MARK: People and phones

    private func phone(_ secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL? = nil) async -> TestDevice {
        await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: Self.fastSleep)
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

    private func reaches(_ d: TestDevice, _ group: String, _ expected: [StoredConversationState]) async throws {
        do { try await eventually("the states", seconds: 15) { await states(d, group) == expected } } catch {
            Issue.record("the chat went through \(await states(d, group)), not \(expected)")
        }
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
}

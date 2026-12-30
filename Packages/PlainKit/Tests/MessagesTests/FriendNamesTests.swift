import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// An accepted request is friends both ways: each side gets the other's name and photo then,
/// without either having to write first. Before it, the one who asked sees only the handle.
@Suite(.serialized) struct FriendNamesTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    private func signUp(_ handle: String, name: String) async throws -> TestDevice {
        let d = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await d.signUp(name: handle, handle: handle)
        if !name.isEmpty { try await d.engine.setProfile(MessagesProfile(name: name)) }
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
        return d
    }

    private func name(_ d: TestDevice, of account: String) async -> String? {
        let store = await d.engine.store
        return (try? await store?.read { db in
            try String.fetchOne(db, sql: "SELECT display_name FROM contact WHERE account_id = ?", arguments: [account])
        }) ?? nil
    }

    private func title(_ d: TestDevice, _ conversation: String) async -> String? {
        await d.probe.conversations.first { $0.id == conversation }?.title
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// A bare Add, with no message.
    @Test func bothSidesGetTheNameOnAccept() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let anaID = await ana.accountID, benID = await ben.accountID

        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: nil)
        try await ben.acceptRequest(conversation)

        try await eventually("Ana knows Ben's name", seconds: 30) { await name(ana, of: benID) == "Ben Ortiz" }
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(ben, of: anaID) == "Ana Lopez" }
        try await eventually("Ana's list says Ben Ortiz", seconds: 30) { await title(ana, conversation) == "Ben Ortiz" }
        try await eventually("Ben's list says Ana Lopez", seconds: 30) { await title(ben, conversation) == "Ana Lopez" }
        #expect(await ben.probe.friends.first { $0.id == anaID }?.shownName == "Ana Lopez")
        #expect(await ana.probe.friends.first { $0.id == benID }?.shownName == "Ben Ortiz")
        await stop(ana, ben)
    }

    /// Ben has told her nothing yet.
    @Test func theAskerSeesTheHandleUntilTheAnswer() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let benID = await ben.accountID
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: nil)
        try await eventually("Ben has the request", seconds: 30) {
            await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming }
        }
        try await Task.sleep(for: .milliseconds(300))
        let sent = await ana.probe.requests.first { $0.id == conversation && $0.direction == .outgoing }
        #expect(sent?.from.shownName == "ben")
        #expect(await name(ana, of: benID) == nil)
        await stop(ana, ben)
    }

    @Test func aNewNameReachesTheFriend() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let anaID = await ana.accountID, benID = await ben.accountID
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: nil)
        try await ben.acceptRequest(conversation)
        try await eventually("Ben knows Ana's name", seconds: 30) { await name(ben, of: anaID) == "Ana Lopez" }
        try await eventually("Ana knows Ben's name", seconds: 30) { await name(ana, of: benID) == "Ben Ortiz" }

        try await ana.engine.setProfile(MessagesProfile(name: "Ana L."))
        try await ben.engine.setProfile(MessagesProfile(name: "Benjamin"))
        try await eventually("Ben shows the new name", seconds: 30) { await title(ben, conversation) == "Ana L." }
        try await eventually("Ana shows the new name", seconds: 30) { await title(ana, conversation) == "Benjamin" }
        await stop(ana, ben)
    }

    /// A bare Add tells a stranger nothing but the handle.
    @Test func aNameSetWhileWaitingShowsAfterTheAccept() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let anaID = await ana.accountID
        let check = try await ana.engine.check(handle: "ben", k: nil, scanned: false)
        let conversation = try await ana.engine.add(check, n: nil)
        try await eventually("Ben has the request", seconds: 30) {
            await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming }
        }
        try await ana.engine.setProfile(MessagesProfile(name: "Ana Lopez"))
        try await Task.sleep(for: .milliseconds(500))
        #expect(await name(ben, of: anaID) == nil)
        #expect(await ben.probe.requests.first { $0.id == conversation }?.from.shownName == "ana")
        try await ben.engine.accept(requestID: conversation)
        try await eventually("Ben's list says Ana Lopez", seconds: 30) { await title(ben, conversation) == "Ana Lopez" }
        #expect(await name(ben, of: anaID) == "Ana Lopez")
        await stop(ana, ben)
    }
    @Test func aMessageRequestCarriesTheName() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let benID = await ben.accountID
        let friend = try await ana.engine.lookUp(handle: "ben")
        let conversation = try await ana.engine.openConversation(withAccount: friend.id)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben's request names Ana", seconds: 30) {
            await ben.probe.requests.first { $0.id == conversation }?.from.shownName == "Ana Lopez"
        }
        #expect(await name(ana, of: benID) == nil)
        await stop(ana, ben)
    }

    /// Ben and Cy don't know each other; both are Ana's friends.
    @Test func groupMembersGetEachOthersNames() async throws {
        await server.setDMRequestsAtCreate(true)
        let ana = try await signUp("ana", name: "Ana Lopez")
        let ben = try await signUp("ben", name: "Ben Ortiz")
        let cy = try await signUp("cy", name: "Cy Park")
        let benID = await ben.accountID, cyID = await cy.accountID
        for (friend, handle) in [(ben, "ben"), (cy, "cy")] {
            let check = try await ana.engine.check(handle: handle, k: nil, scanned: false)
            let dm = try await ana.engine.add(check, n: nil)
            try await friend.acceptRequest(dm)
        }
        let group = try await ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID, cyID])
        try await eventually("Ben's group", seconds: 30) { await ben.probe.conversations.contains { $0.id == group } }
        try await eventually("Ben knows Cy's name", seconds: 30) { await name(ben, of: cyID) == "Cy Park" }
        try await eventually("Cy knows Ben's name", seconds: 30) { await name(cy, of: benID) == "Ben Ortiz" }
        let members = await ben.engine.members(conversationID: group)
        #expect(members.first { $0.friend.id == cyID }?.friend.shownName == "Cy Park")
        await stop(ana, ben, cy)
    }
}

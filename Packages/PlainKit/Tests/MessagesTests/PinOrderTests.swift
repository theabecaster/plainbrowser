import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The pinned chats' order belongs to the account (owner, 2026-12-18: "Pinned chats should be
/// draggable ... so people can place them in the order they want"): a move on one phone shows on
/// the others, on a new phone and after a relaunch; two phones that move at once both count, and
/// when both moved the same chat the move written last decides (docs/messages-account-data.md §3).
@Suite(.serialized) struct PinOrderTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    // MARK: The move itself

    @Test func aMoveGoesBetweenItsNeighbours() {
        let pins = ["a", "b", "c", "d"]
        #expect(MessagesEngine.movedPins(pins, moving: "d", after: nil, before: "a") == ["d", "a", "b", "c"])
        #expect(MessagesEngine.movedPins(pins, moving: "a", after: "d", before: nil) == ["b", "c", "d", "a"])
        #expect(MessagesEngine.movedPins(pins, moving: "a", after: "b", before: "c") == ["b", "a", "c", "d"])
        #expect(MessagesEngine.movedPins(pins, moving: "c", after: "a", before: "b") == ["a", "c", "b", "d"])
        // Already there: nothing changes.
        #expect(MessagesEngine.movedPins(pins, moving: "b", after: "a", before: "c") == pins)
    }

    /// Rebased on an order this phone did not see: the first neighbour still pinned decides; with
    /// neither, the chat keeps its place; an unpinned chat is never pinned by a move.
    @Test func aMoveRebasedOnAnotherOrder() {
        // `after` gone (unpinned elsewhere): right before `before`.
        #expect(MessagesEngine.movedPins(["a", "c", "d"], moving: "d", after: "b", before: "c") == ["a", "d", "c"])
        // `after` gone and it was dropped last: last.
        #expect(MessagesEngine.movedPins(["c", "d", "a"], moving: "d", after: "b", before: nil) == ["c", "a", "d"])
        // Both neighbours gone: it stays.
        #expect(MessagesEngine.movedPins(["a", "d", "e"], moving: "d", after: "b", before: "c") == ["a", "d", "e"])
        // Unpinned elsewhere: no pin comes back.
        #expect(MessagesEngine.movedPins(["a", "b"], moving: "d", after: "a", before: "b") == ["a", "b"])
    }

    /// The record's merge (`apply`): a pin goes to the end, after any order; a move from another
    /// phone on top of a move already written keeps both; on the same chat the last one decides.
    @Test func theRecordMergesMovesAsOperations() {
        var record: [String: Any] = ["pins": ["a", "b", "c"]]
        MessagesEngine.apply(.pinMove("c", after: nil, before: "a"), to: &record)
        #expect(record["pins"] as? [String] == ["c", "a", "b"])
        MessagesEngine.apply(.pin("d", true), to: &record)
        #expect(record["pins"] as? [String] == ["c", "a", "b", "d"], "a new pin lands at the end")

        // Two phones saw [a, b, c, d]. One moved d first and wrote; the other moved a after c,
        // lost the race, read the record again and applied its move on top.
        var both: [String: Any] = ["pins": ["a", "b", "c", "d"]]
        MessagesEngine.apply(.pinMove("d", after: nil, before: "a"), to: &both)
        MessagesEngine.apply(.pinMove("a", after: "c", before: "d"), to: &both)
        #expect(both["pins"] as? [String] == ["d", "b", "c", "a"], "both moves count")

        // Both moved d: first, then last. The one written last decides.
        var same: [String: Any] = ["pins": ["a", "b", "c", "d"]]
        MessagesEngine.apply(.pinMove("d", after: nil, before: "a"), to: &same)
        MessagesEngine.apply(.pinMove("d", after: "c", before: nil), to: &same)
        #expect(same["pins"] as? [String] == ["a", "b", "c", "d"])

        // An operation kept from an older build's pending list still decodes, and a move does too.
        let ops: [MessagesEngine.SettingsOp] = [.pin("a", true), .pinMove("a", after: nil, before: "b")]
        let decoded = try? JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: JSONEncoder().encode(ops))
        #expect(decoded == ops)
    }

    // MARK: Across the account's phones

    /// Pins in an order, moved on one phone: the other follows; two phones move at once and both
    /// moves count; the same chat moved by both ends where the later write put it; a pin made on
    /// the other phone lands last; a relaunch and a new phone show the account's order.
    @Test func theOrderFollowsTheAccount() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-pin-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let ana1 = await device(secrets, directory: directory)
        try await ana1.signUp(name: "ana", handle: "ana")
        try await online(ana1)
        var friends: [TestDevice] = []
        var chats: [String] = []
        for name in ["ben", "cy", "dee", "eve"] {
            let friend = try await signUp(name)
            friends.append(friend)
            chats.append(try await dm(ana1, with: name))
        }
        let (c1, c2, c3, c4) = (chats[0], chats[1], chats[2], chats[3])
        for chat in [c1, c2, c3] { await ana1.engine.setPinned(true, conversationID: chat) }
        try await eventually("pinned in order") { await pinned(ana1) == [c1, c2, c3] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the order") { await pinned(ana2) == [c1, c2, c3] }

        // A move on one phone: the other follows.
        await ana1.engine.movePin(conversationID: c3, after: nil, before: c1)
        try await eventually("in force here") { await pinned(ana1) == [c3, c1, c2] }
        try await eventually("ana2 follows") { await pinned(ana2) == [c3, c1, c2] }

        // Both phones move at once: ana1's write lands first, ana2's meets a conflict, reads the
        // record again and goes on top. Both moves count: c2 first (ana1), c3 right after c1 (ana2).
        let path = "PUT /v1/account/settings"
        await server.hold(path)
        await ana1.engine.movePin(conversationID: c2, after: nil, before: c3)
        try await eventually("ana1's write waits") { await server.waitingCount(path) == 1 }
        await ana2.engine.movePin(conversationID: c3, after: c1, before: c2)
        try await eventually("both writes wait") { await server.waitingCount(path) == 2 }
        let conflictsBefore = await server.settingsConflicts["ana"] ?? 0
        await server.releaseNext(path)
        try await eventually("ana1's write landed") { await !settingsPending(ana1) }
        await server.release(path)
        try await eventually("both moves on both phones") {
            let one = await pinned(ana1), two = await pinned(ana2)
            let settled = await !settingsPending(ana2)
            return settled && one == [c2, c1, c3] && two == [c2, c1, c3]
        }
        #expect((await server.settingsConflicts["ana"] ?? 0) > conflictsBefore, "one write met a conflict, and recovered")

        // The same chat moved by both: c1 first on ana1 (written first), last on ana2. The later
        // write decides: c1 is last on every phone.
        await server.hold(path)
        await ana1.engine.movePin(conversationID: c1, after: nil, before: c2)
        try await eventually("ana1's write waits") { await server.waitingCount(path) == 1 }
        await ana2.engine.movePin(conversationID: c1, after: c3, before: nil)
        try await eventually("both writes wait") { await server.waitingCount(path) == 2 }
        await server.releaseNext(path)
        try await eventually("ana1's write landed") { await !settingsPending(ana1) }
        await server.release(path)
        try await eventually("the later move holds on both") {
            let one = await pinned(ana1), two = await pinned(ana2)
            let settled = await !settingsPending(ana2)
            return settled && one == [c2, c3, c1] && two == [c2, c3, c1]
        }

        // A pin made on the other phone lands last.
        await ana2.engine.setPinned(true, conversationID: c4)
        try await eventually("the new pin is last on ana1") { await pinned(ana1) == [c2, c3, c1, c4] }

        // A relaunch: the same store, the same order.
        await stop(ana1)
        try #require(await ana1.engine.store).close()
        let relaunched = await device(secrets, directory: directory)
        try await eventually("back after the relaunch") { await relaunched.probe.account.isReady }
        try await online(relaunched)
        try await eventually("the order after the relaunch") { await pinned(relaunched) == [c2, c3, c1, c4] }

        // A new phone of the account (a reinstall): the account's order.
        let ana3 = try await phone(of: relaunched, name: "ana")
        try await eventually("ana3 restored the order") { await pinned(ana3) == [c2, c3, c1, c4] }
        await stop(relaunched, ana2, ana3)
        for friend in friends { await stop(friend) }
    }

    /// A move of a chat that is not pinned, or to where it already is, writes nothing.
    @Test func aMoveThatChangesNothingWritesNothing() async throws {
        let ana = try await signUp("ana")
        let ben = try await signUp("ben")
        let cy = try await signUp("cy")
        let c1 = try await dm(ana, with: "ben"), c2 = try await dm(ana, with: "cy")
        await ana.engine.setPinned(true, conversationID: c1)
        try await eventually("pinned and written") {
            let order = await pinned(ana), pending = await settingsPending(ana)
            return order == [c1] && !pending
        }
        await ana.engine.movePin(conversationID: c2, after: c1, before: nil)
        await ana.engine.movePin(conversationID: c1, after: nil, before: nil)
        #expect(await !settingsPending(ana))
        #expect(await pinned(ana) == [c1])
        await stop(ana, ben, cy)
    }

    // MARK: Helpers

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL? = nil) async -> TestDevice {
        await TestDevice.make(
            transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: directory,
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }
        )
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected") { await d.probe.connection == .connected }
    }

    private func signUp(_ name: String) async throws -> TestDevice {
        let d = await device()
        try await d.signUp(name: name, handle: name)
        try await online(d)
        return d
    }

    /// Another phone of the account (the account key came through iCloud Keychain), online.
    private func phone(of first: TestDevice, name: String) async throws -> TestDevice {
        let secrets = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await first.accountID))
        try secrets.store(try #require(try first.secrets.accountKey(account)), account: account)
        let d = await device(secrets)
        try await d.engine.signInForDevelopment(name: name)
        try await eventually("ready") { await d.probe.account.isReady }
        try await online(d)
        return d
    }

    private func dm(_ a: TestDevice, with handle: String) async throws -> String {
        let friend = try await a.engine.lookUp(handle: handle)
        return try await a.engine.openConversation(withAccount: friend.id)
    }

    /// The phone's pinned chats in their order, as its list has them.
    private func pinned(_ d: TestDevice) async -> [String] {
        await d.probe.conversations.filter(\.isPinned).sorted { ($0.pinOrder ?? .max) < ($1.pinOrder ?? .max) }.map(\.id)
    }

    private func settingsPending(_ d: TestDevice) async -> Bool {
        let store = await d.engine.store
        return ((try? await store?.read { db in try db.engineValue("settings.pending") }) ?? nil) != nil
    }

    private func stop(_ devices: TestDevice...) async {
        for d in devices {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}

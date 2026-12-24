import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// The pinned chats' order belongs to the account (owner, 2026-12-18: "Pinned chats should be
/// draggable ... so people can place them in the order they want"): a reorder on one phone shows
/// on the others, on a new phone and after a relaunch. Two phones that reorder at once: the order
/// written last wins for the chats it showed; a chat pinned on the other phone that it did not
/// show keeps its place (docs/messages-account-data.md §3).
@Suite(.serialized) struct PinOrderTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!

    // MARK: The order itself

    @Test func anOrderTakesThePlacesOfTheChatsItNames() {
        let pins = ["a", "b", "c", "d"]
        #expect(MessagesEngine.orderedPins(pins, by: ["d", "a", "b", "c"]) == ["d", "a", "b", "c"])
        // A chat it does not name keeps its place; the named ones share the rest in its order.
        #expect(MessagesEngine.orderedPins(pins, by: ["c", "a"]) == ["c", "b", "a", "d"])
        // A chat it names that is not pinned (unpinned elsewhere) is never pinned by it.
        #expect(MessagesEngine.orderedPins(["a", "b"], by: ["x", "b", "a"]) == ["b", "a"])
        // A chat pinned elsewhere since (e) keeps its place at the end.
        #expect(MessagesEngine.orderedPins(["a", "b", "c", "e"], by: ["c", "b", "a"]) == ["c", "b", "a", "e"])
        // A name twice counts once.
        #expect(MessagesEngine.orderedPins(pins, by: ["b", "b", "a"]) == ["b", "a", "c", "d"])
    }

    /// The settings sync may apply the pending list more than once (a pass puts it on top of the
    /// record, then again in the store's transaction; a lost response sends it again): the pin
    /// operations give the same record whatever the number of passes (Codex r1 on this lane).
    @Test func thePinOperationsAreIdempotentInSequence() {
        let pending: [MessagesEngine.SettingsOp] = [
            .pinOrder(["c", "a", "b"]), .pin("d", true), .pinOrder(["a", "d", "c", "b"]), .pin("b", false), .pinOrder(["d", "a", "c"]),
        ]
        var once: [String: Any] = ["pins": ["a", "b", "c"]]
        for op in pending { MessagesEngine.apply(op, to: &once) }
        var twice = once
        for op in pending { MessagesEngine.apply(op, to: &twice) }
        var thrice = twice
        for op in pending { MessagesEngine.apply(op, to: &thrice) }
        #expect(once["pins"] as? [String] == ["d", "a", "c"])
        #expect(twice["pins"] as? [String] == ["d", "a", "c"])
        #expect(thrice["pins"] as? [String] == ["d", "a", "c"])
        // A pin of a chat already pinned keeps its place (it used to move it to the end).
        var record: [String: Any] = ["pins": ["c", "a", "b"]]
        MessagesEngine.apply(.pin("c", true), to: &record)
        #expect(record["pins"] as? [String] == ["c", "a", "b"])
    }

    /// Orders as the engine keeps them (each names every chat pinned when it is written) replay
    /// to the last one, however many times the pending list goes on the record.
    @Test func fullOrdersReplayToTheLast() {
        let pending: [MessagesEngine.SettingsOp] = [.pinOrder(["b", "a", "c"]), .pin("d", true), .pinOrder(["c", "d", "b", "a"])]
        var record: [String: Any] = ["pins": ["a", "b", "c"]]
        for _ in 0..<3 {
            for op in pending { MessagesEngine.apply(op, to: &record) }
            #expect(record["pins"] as? [String] == ["c", "d", "b", "a"])
        }
    }

    /// The record's merge: two phones saw [a, b, c, d]; one reordered and wrote, the other lost
    /// the race, read the record again and applied its order on top: the later order wins for the
    /// chats it names; a pin made meanwhile on the first phone keeps its place.
    @Test func theLaterOrderWins() {
        var record: [String: Any] = ["pins": ["a", "b", "c", "d"]]
        MessagesEngine.apply(.pinOrder(["d", "c", "b", "a"]), to: &record)
        MessagesEngine.apply(.pin("e", true), to: &record)
        MessagesEngine.apply(.pinOrder(["b", "a", "c", "d"]), to: &record)
        #expect(record["pins"] as? [String] == ["b", "a", "c", "d", "e"])
        let ops: [MessagesEngine.SettingsOp] = [.pin("a", true), .pinOrder(["a", "b"])]
        let decoded = try? JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: JSONEncoder().encode(ops))
        #expect(decoded == ops)
    }

    // MARK: Across the account's phones

    /// Pins in an order, reordered on one phone: the other follows; two phones reorder at once
    /// and the order written last wins; a pin made on the other phone while a reorder waits keeps
    /// its place at the end; a pin goes last; a relaunch (before any server answer) and a new
    /// phone show the account's order.
    @Test func theOrderFollowsTheAccount() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-pin-order-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let secrets = InMemorySecretStore()
        let ana1 = await device(secrets, directory: directory)
        try await ana1.signUp(name: "ana", handle: "ana")
        try await online(ana1)
        var friends: [TestDevice] = []
        var chats: [String] = []
        for name in ["ben", "cy", "dee", "eve", "fay"] {
            let friend = try await signUp(name)
            friends.append(friend)
            chats.append(try await dm(ana1, with: name))
        }
        let (c1, c2, c3, c4, c5) = (chats[0], chats[1], chats[2], chats[3], chats[4])
        for chat in [c1, c2, c3] { await ana1.engine.setPinned(true, conversationID: chat) }
        try await eventually("pinned in order") { await pinned(ana1) == [c1, c2, c3] }
        let ana2 = try await phone(of: ana1, name: "ana")
        try await eventually("ana2 has the order") { await pinned(ana2) == [c1, c2, c3] }

        // A reorder on one phone: in force there at once, and the other follows.
        await ana1.engine.setPinOrder([c3, c1, c2])
        #expect(await stored(ana1) == [c3, c1, c2], "in the store when the call returns")
        try await eventually("ana2 follows") { await pinned(ana2) == [c3, c1, c2] }

        // Both phones reorder at once: ana1's write lands first, ana2's meets a conflict, reads
        // the record again and goes on top. The later order wins.
        let path = "PUT /v1/account/settings"
        await server.hold(path)
        await ana1.engine.setPinOrder([c2, c3, c1])
        try await eventually("ana1's write waits") { await server.waitingCount(path) == 1 }
        await ana2.engine.setPinOrder([c1, c3, c2])
        try await eventually("both writes wait") { await server.waitingCount(path) == 2 }
        let conflictsBefore = await server.settingsConflicts["ana"] ?? 0
        await server.releaseNext(path)
        try await eventually("ana1's write landed") { await !settingsPending(ana1) }
        await server.release(path)
        try await eventually("the later order on both phones") {
            let one = await pinned(ana1), two = await pinned(ana2)
            let settled = await !settingsPending(ana2)
            return settled && one == [c1, c3, c2] && two == [c1, c3, c2]
        }
        #expect((await server.settingsConflicts["ana"] ?? 0) > conflictsBefore, "one write met a conflict, and recovered")

        // ana2 pins c4 while ana1's reorder (which never showed c4) waits: c4 keeps its place, last.
        await server.hold(path)
        await ana2.engine.setPinned(true, conversationID: c4)
        try await eventually("ana2's pin waits") { await server.waitingCount(path) == 1 }
        await ana1.engine.setPinOrder([c2, c1, c3])
        try await eventually("both writes wait") { await server.waitingCount(path) == 2 }
        await server.releaseNext(path)
        try await eventually("ana2's pin landed") { await !settingsPending(ana2) }
        await server.release(path)
        try await eventually("the reorder and the pin on both phones") {
            let one = await pinned(ana1), two = await pinned(ana2)
            let settled = await !settingsPending(ana1)
            return settled && one == [c2, c1, c3, c4] && two == [c2, c1, c3, c4]
        }

        // A pin goes last.
        await ana2.engine.setPinned(true, conversationID: c5)
        try await eventually("the new pin is last on ana1") { await pinned(ana1) == [c2, c1, c3, c4, c5] }
        // A reorder naming a chat that is not pinned pins nothing; one naming some of the pinned
        // is kept naming all of them, in the order it leaves them, so a later order always names
        // what an earlier one did (a sync pass may replay the pending list).
        await server.hold(path)
        await ana1.engine.setPinned(false, conversationID: c3)
        await ana1.engine.setPinOrder([c3, c5, c2])
        #expect(await pendingOrders(ana1) == [[c5, c1, c4, c2]])
        await server.release(path)
        try await eventually("written") { await !settingsPending(ana1) }
        #expect(await pinned(ana1) == [c5, c1, c4, c2])
        try await eventually("ana2 follows") { await pinned(ana2) == [c5, c1, c4, c2] }

        // A relaunch: the store has the order before the phone is online.
        await stop(ana1)
        try #require(await ana1.engine.store).close()
        let relaunched = await device(secrets, directory: directory)
        try await eventually("back after the relaunch") { await relaunched.probe.account.isReady }
        #expect(await stored(relaunched) == [c5, c1, c4, c2])
        try await online(relaunched)
        try await eventually("the order online") { await pinned(relaunched) == [c5, c1, c4, c2] }

        // A new phone of the account (a reinstall): the account's order.
        let ana3 = try await phone(of: relaunched, name: "ana")
        try await eventually("ana3 restored the order") { await pinned(ana3) == [c5, c1, c4, c2] }
        await stop(relaunched, ana2, ana3)
        for friend in friends { await stop(friend) }
    }

    // MARK: No pin lost (fix-pin-resend-drop)

    /// A phone with every pin used lost the server's answer and sent its changes again: the
    /// pending list went on a record that already had them, and a pin then unpin of a chat in it
    /// briefly held one more than the grid's room, so the oldest pin was cut (Codex on
    /// pinned-reorder). Applied again, the pending list gives the same pins.
    @Test func aResentPinListKeepsEveryPin() {
        let nine = (1...9).map { "p\($0)" }
        let pending: [MessagesEngine.SettingsOp] = [.pin("p1", false), .pin("x", true), .pin("x", false), .pin("y", true)]
        var record: [String: Any] = ["pins": nine]
        for op in pending { MessagesEngine.apply(op, to: &record) }
        let once = record["pins"] as? [String]
        #expect(once == Array(nine.dropFirst()) + ["y"])
        for _ in 0..<2 {
            for op in pending { MessagesEngine.apply(op, to: &record) }
            #expect(record["pins"] as? [String] == once)
        }
    }

    /// Two phones each pin a chat while the other's pin is on its way: the record keeps both, even
    /// past the grid's room (the list shows the rest first among the rows); neither is cut.
    @Test func anotherPhonesPinIsNeverCut() {
        let eight = (1...8).map { "p\($0)" }
        var record: [String: Any] = ["pins": eight + ["theirs"]]
        MessagesEngine.apply(.pin("mine", true), to: &record)
        #expect(record["pins"] as? [String] == eight + ["theirs", "mine"])
    }

    /// The same through the engine's sync: eight pinned, then a pin, its unpin and another pin
    /// wait while the server cannot be reached; the write that takes them loses its answer, and
    /// the next pass writes them again on top of the record that has them. Nine stay pinned.
    @Test func aLostAnswerDropsNoPin() async throws {
        let ana = await device()
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        let eight = (0..<8).map { _ in UUID().uuidString.lowercased() }
        let (x, y) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        for chat in eight { await ana.engine.setPinned(true, conversationID: chat) }
        try await eventually("eight pinned on the account") {
            let settled = await !settingsPending(ana), pins = await recordPins(ana)
            return settled && pins == eight
        }
        // Unreachable: the changes wait, all of them, in the pending list.
        await server.fail("/v1/account/settings", times: 10_000)
        await ana.engine.setPinned(true, conversationID: x)
        await ana.engine.setPinned(false, conversationID: x)
        await ana.engine.setPinned(true, conversationID: y)
        #expect(await pendingPins(ana).count == 3)
        // Reachable again; the write lands, its answer does not.
        // (The lost answer is set first: a retry may start the moment the server answers.)
        await server.loseAnswer("PUT /v1/account/settings", times: 1)
        await server.fail("/v1/account/settings", times: 0)
        await ana.engine.syncSettings()
        try await eventually("the first write's answer lost") { await server.lostAnswers["PUT /v1/account/settings"] == 0 }
        await ana.engine.syncSettings()
        try await eventually("written again") { await !settingsPending(ana) }
        let pins = await recordPins(ana)
        #expect(pins == eight + [y], "nothing cut")
        await stop(ana)
    }

    /// A chat unpinned and pinned again, then another pinned, while the server cannot be
    /// reached; the write's answer is lost and the list goes again on the record that has it.
    /// The order stays the one shown: the chat pinned again does not move behind the newer pin
    /// (Codex on this lane: `[unpin a, pin a, pin b]` gave `[b, a]` on a replay).
    @Test func aLostAnswerKeepsThePinOrder() async throws {
        let ana = await device()
        try await ana.signUp(name: "ana", handle: "ana")
        try await online(ana)
        // Real chats: the order a phone sends is the one its list shows.
        let ben = try await signUp("ben"), cy = try await signUp("cy")
        let a = try await dm(ana, with: "ben"), b = try await dm(ana, with: "cy")
        await ana.engine.setPinned(true, conversationID: a)
        try await eventually("a pinned on the account") {
            let settled = await !settingsPending(ana), pins = await recordPins(ana)
            return settled && pins == [a]
        }
        await server.fail("/v1/account/settings", times: 10_000)
        await ana.engine.setPinned(false, conversationID: a)
        await ana.engine.setPinned(true, conversationID: a)
        await ana.engine.setPinned(true, conversationID: b)
        #expect(await stored(ana) == [a, b])
        await server.loseAnswer("PUT /v1/account/settings", times: 1)
        await server.fail("/v1/account/settings", times: 0)
        await ana.engine.syncSettings()
        try await eventually("the first write's answer lost") { await server.lostAnswers["PUT /v1/account/settings"] == 0 }
        await ana.engine.syncSettings()
        try await eventually("written again") { await !settingsPending(ana) }
        let pins = await recordPins(ana)
        #expect(pins == [a, b], "the order shown, after the replay")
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

    /// The pinned chats in their order, as the phone's store has them.
    private func stored(_ d: TestDevice) async -> [String] {
        let store = await d.engine.store
        return ((try? await store?.read { db in
            try String.fetchAll(db, sql: "SELECT server_id FROM conversation WHERE pin_order IS NOT NULL ORDER BY pin_order")
        }) ?? nil) ?? []
    }

    /// The orders waiting to be written, as kept.
    private func pendingOrders(_ d: TestDevice) async -> [[String]] {
        let store = await d.engine.store
        let data: Data? = (try? await store?.read { db in try db.engineValue("settings.pending") }) ?? nil
        let ops = data.flatMap { try? JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: $0) } ?? []
        return ops.compactMap { if case .pinOrder(let order) = $0 { order } else { nil } }
    }

    /// The pins of the account's record as this phone last stored it.
    private func recordPins(_ d: TestDevice) async -> [String] {
        let store = await d.engine.store
        let data: Data? = (try? await store?.read { db in try db.engineValue("settings.record") }) ?? nil
        return (MessagesEngine.settingsJSON(data)["pins"] as? [String]) ?? []
    }

    /// The pin and unpin operations waiting to be written.
    private func pendingPins(_ d: TestDevice) async -> [MessagesEngine.SettingsOp] {
        let store = await d.engine.store
        let data: Data? = (try? await store?.read { db in try db.engineValue("settings.pending") }) ?? nil
        let ops = data.flatMap { try? JSONDecoder().decode([MessagesEngine.SettingsOp].self, from: $0) } ?? []
        return ops.filter { if case .pin = $0 { true } else { false } }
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

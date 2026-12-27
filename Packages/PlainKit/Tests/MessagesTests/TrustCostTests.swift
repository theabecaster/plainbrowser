import BrowserCore
import Foundation
import PlainSQLite
@testable import Messages
import MessagesCore
import Testing

/// What a decision about a friend's key costs (docs/research/messages-trust-serial.md §8): someone
/// new, a group of 20 new people, a friend's new key, one more list on a pin of 100, and a new key
/// with 200 changes waiting for the server. The median in milliseconds, printed as `COST` lines.
/// Debug builds: the numbers compare runs.
@Suite(.serialized) struct TrustCostTests {
    /// Someone whose lists the server answers with.
    private struct Person {
        let account = ID16.random()
        private(set) var lists: [SignedDeviceList]
        private var key = AccountKey()

        init() throws {
            let list = try DeviceListBuilder.first(account: account, accountKey: key.publicKey, device: (.random(), DeviceKey().publicKey), nowMs: 1)
            lists = [try SignedDeviceList(signing: list, with: key)]
        }

        /// Adds a device, or takes it away again: a long chain of short lists.
        mutating func publish() throws {
            let head = lists[lists.count - 1], devices = head.list.devices
            let next = devices.count > 1
                ? try DeviceListBuilder.next(after: head, removing: [devices.max { $0.addedIn < $1.addedIn }!.deviceID], nowMs: 1)
                : try DeviceListBuilder.next(after: head, adding: [(.random(), DeviceKey().publicKey)], nowMs: 1)
            lists.append(try SignedDeviceList(signing: next, with: key))
        }

        mutating func replaceKey() throws {
            key = AccountKey()
            let next = try DeviceListBuilder.replacement(
                after: lists[lists.count - 1], newAccountKey: key.publicKey, newDevice: (.random(), DeviceKey().publicKey), nowMs: 1
            )
            lists.append(try SignedDeviceList(signing: next, with: key))
        }

        private static func json(_ list: SignedDeviceList) -> String {
            #"{"dl":"\#(Base64URL.encode(list.dl))","sig":"\#(Base64URL.encode(list.sig))"}"#
        }

        func show(on server: FakeServer) async {
            let path = "/v1/accounts/\(account.uuidString)/devices"
            await server.answerRaw(path, Data(#"{"account_id":"\#(account.uuidString)","list":\#(Self.json(lists[lists.count - 1])),"devices":[],"deleted":false}"#.utf8))
            // The first page only: what follows a pin is found in it.
            await server.answerRaw(path + "/history", Data(#"{"lists":[\#(lists.suffix(99).map(Self.json).joined(separator: ","))]}"#.utf8))
        }
    }

    private static func measure(_ name: String, _ rounds: Int, _ work: () async throws -> Duration) async throws {
        var values = [Double]()
        for _ in 0..<rounds {
            let d = try await work()
            values.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        values.sort()
        print("COST trust.\(name) n=\(rounds) ms=\(String(format: "%.2f", values[values.count / 2])) low=\(String(format: "%.2f", values[0]))")
    }

    @Test func whatADecisionCosts() async throws {
        let pair = try await Pair.make()
        let engine = pair.ana.engine, server = pair.server
        let clock = ContinuousClock()

        try await Self.measure("firstContact", 40) {
            let person = try Person()
            await person.show(on: server)
            let d = try await clock.measure { _ = try await engine.refreshDevices(person.account) }
            #expect(await engine.pin(of: person.account)?.state == .tofu)
            return d
        }
        try await Self.measure("group20", 15) {
            let people = try (0..<20).map { _ in try Person() }
            for p in people { await p.show(on: server) }
            let d = await clock.measure { await engine.loadPins(people.map(\.account)) }
            #expect(await engine.pin(of: people[19].account) != nil)
            return d
        }
        func newKey() async throws -> Duration {
            var person = try Person()
            await person.show(on: server)
            _ = try await engine.refreshDevices(person.account)
            try person.replaceKey()
            await person.show(on: server)
            let d = try await clock.measure { _ = try await engine.refreshDevices(person.account) }
            #expect(await engine.pin(of: person.account)?.head.list.version == 2)
            return d
        }
        try await Self.measure("newKey", 40, newKey)
        try await Self.measure("chain100", 15) {
            var person = try Person()
            await person.show(on: server)
            _ = try await engine.refreshDevices(person.account)
            for _ in 0..<98 { try person.publish() }
            await person.show(on: server)
            _ = try await engine.refreshDevices(person.account)
            #expect(await engine.pin(of: person.account)?.head.list.version == 99)
            try person.publish()
            await person.show(on: server)
            let d = try await clock.measure { _ = try await engine.refreshDevices(person.account) }
            #expect(await engine.pin(of: person.account)?.head.list.version == 100)
            return d
        }
        // The server takes no settings, so the changes stay.
        await server.fail("/v1/account/settings", times: 100_000)
        let store = try #require(await engine.store)
        let ops = (0..<200).map { _ in MessagesEngine.SettingsOp.trust(ID16.random().uuidString, key: Base64URL.encode(Crypto.random32()), verified: false) }
        let data = try JSONEncoder().encode(ops)
        try await Self.measure("newKeyPending200", 40) {
            try await store.write { db in try db.setEngineValue("settings.pending", data) }
            return try await newKey()
        }
        await pair.stop()
    }
}

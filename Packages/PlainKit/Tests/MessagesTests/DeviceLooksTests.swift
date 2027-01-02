import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

private extension MessagesEngine {
    /// Nil when nothing is known of it.
    func isDormantForTest(_ account: ID16, _ device: ID16) -> Bool? { scope?.offered[account]?.devices[device]?.dormant }
    func forgetLooksForTest() { scope?.offered = [:] }
    func newestLookForTest(at account: ID16) -> Int? { scope?.devicesTaken[account] }
    func lookForTest(at account: ID16, _ way: DeviceLooksTests.Way) async {
        guard let others = way.others else {
            _ = try? await refreshDevices(account)
            return
        }
        let fetched = await fetchDevicesBatch((0 ..< others).map { _ in .random() } + [account])
        _ = await applyDevicesResponses(Self.answered(fetched))
    }
}

/// What the answers show of a person's devices and prekeys counts in the order they were asked for.
@Suite(.serialized, .timeLimit(.minutes(3))) struct DeviceLooksTests {
    enum Way: CaseIterable, Sendable {
        case alone, batchOfOne, batchOfTwo, fullBatch

        /// The unknown accounts asked for before the one it is about; in a full batch its turn comes late.
        var others: Int? {
            switch self {
            case .alone: nil
            case .batchOfOne: 0
            case .batchOfTwo: 1
            case .fullBatch: FixedChoices.messagesDeviceFetchConcurrency
            }
        }
    }

    private struct Scene {
        let p: Pair
        let account: ID16
        let phone: ID16
        var look: String { "/v1/accounts/\(account.uuidString)/devices" }

        func isDormant() async -> Bool? { await p.ana.engine.isDormantForTest(account, phone) }

        /// Asked for now, with what the server holds now; the answer comes when `end` is called.
        func held(_ ask: @escaping @Sendable () async -> Void) async throws -> Task<Void, Never> {
            await p.server.holdAnswers(look, of: "ana", true)
            let task = Task { await ask() }
            try await eventually("it is answered") { await p.server.answersWaiting(look) == 1 }
            await p.server.stopHoldingAnswers(look)
            return task
        }

        func end(_ task: Task<Void, Never>) async {
            await p.server.releaseAnswers(look)
            await task.value
        }
    }

    private func scene() async throws -> Scene {
        let p = try await Pair.make()
        _ = await p.ana.send("first", in: p.conversation)
        try await eventually("Ben has it") { await p.ben.texts(in: p.conversation).contains("first") }
        let own = try #require(await p.ben.engine.own)
        return Scene(p: p, account: own.account, phone: own.device)
    }

    @Test(arguments: Way.allCases, Way.allCases) func theNewerOneStays(_ older: Way, _ newer: Way) async throws {
        let s = try await scene(), ana = s.p.ana.engine, account = s.account
        await s.p.server.setDormant(s.phone, true)
        let held = try await s.held { await ana.lookForTest(at: account, older) }
        await s.p.server.setDormant(s.phone, false)
        await ana.lookForTest(at: account, newer)
        #expect(await s.isDormant() == false)
        await s.end(held)
        #expect(await s.isDormant() == false)
        await s.p.stop()
    }

    /// A new device list, an Accept or a refused send forgets what was known. The older one then says what
    /// its caller needs, and the next send asks again.
    @Test func anOlderOneIsNotFreshOnceTheNewerIsForgotten() async throws {
        let s = try await scene(), ana = s.p.ana.engine, account = s.account
        let held = try await s.held { await ana.lookForTest(at: account, .alone) }
        await ana.lookForTest(at: account, .alone)
        await ana.forgetLooksForTest()
        let newest = try #require(await ana.newestLookForTest(at: account))
        await s.end(held)
        #expect(await s.isDormant() == false)
        #expect(await ana.newestLookForTest(at: account) == newest)
        let asked = await s.p.server.count(s.look)
        _ = await s.p.ana.send("second", in: s.p.conversation)
        try await eventually("Ben has it") { await s.p.ben.texts(in: s.p.conversation).contains("second") }
        #expect(await s.p.server.count(s.look) == asked + 1)
        await s.p.stop()
    }

    /// The newer one failed: the older one is the best there is.
    @Test func theOnlyOneCounts() async throws {
        let s = try await scene(), ana = s.p.ana.engine, account = s.account
        await s.p.server.setDormant(s.phone, true)
        await ana.lookForTest(at: account, .alone)
        #expect(await s.isDormant() == true)
        await s.p.server.setDormant(s.phone, false)
        let held = try await s.held { await ana.lookForTest(at: account, .alone) }
        await s.p.server.refuse(s.look, times: 1, status: 503, code: "unavailable", forAccount: "ana")
        await #expect(throws: APIError.self) { try await ana.refreshDevices(account) }
        #expect(await s.isDormant() == true)
        await s.end(held)
        #expect(await s.isDormant() == false)
        await s.p.stop()
    }

    /// Its list still goes to the pin, which judges it by its version.
    @Test func theOlderOnesListIsRead() async throws {
        let s = try await scene(), ana = s.p.ana.engine, account = s.account
        let head = try #require(await ana.pin(of: account)).head
        let next = try SignedDeviceList(
            signing: try DeviceListBuilder.next(after: head, adding: [(ID16.random(), DeviceKey().publicKey)], nowMs: s.p.clock.now),
            with: try #require(try s.p.ben.secrets.accountKey(account))
        )
        await s.p.server.publishLists("ben", [next])
        await s.p.server.setDormant(s.phone, true)
        let held = try await s.held { await ana.lookForTest(at: account, .alone) }
        // A server that lost the list again.
        await s.p.server.publishLists("ben", [head])
        await s.p.server.setDormant(s.phone, false)
        _ = try await ana.refreshDevices(account)
        #expect(await ana.pin(of: account)?.head.list.version == head.list.version)
        await s.end(held)
        #expect(await ana.pin(of: account)?.head.list.version == next.list.version)
        #expect(await s.isDormant() == false)
        await s.p.stop()
    }

    /// The server's answer to a send shows devices too, and was asked for when the send was posted.
    @Test(arguments: [true, false]) func aSendsAnswerHasItsPlace(_ isNewer: Bool) async throws {
        let s = try await scene(), ana = s.p.ana.engine, account = s.account, server = s.p.server
        let list = try #require(await ana.pin(of: account)).head
        await server.setDormant(s.phone, isNewer)
        let held = isNewer ? try await s.held { await ana.lookForTest(at: account, .alone) } : nil
        // This answer says that the phone can be reached.
        await server.changeDevices(of: account, to: list)
        await server.holdAnswers("/v1/bundles", of: "ana", true)
        _ = await s.p.ana.send("second", in: s.p.conversation)
        try await eventually("it is answered") { await server.answersWaiting("/v1/bundles") == 1 }
        await server.changeDevices(of: account, to: nil)
        if !isNewer {
            await server.setDormant(s.phone, true)
            await ana.lookForTest(at: account, .alone)
        }
        await server.releaseAnswers("/v1/bundles")
        if let held {
            try await eventually("Ben has it") { await s.p.ben.texts(in: s.p.conversation).contains("second") }
            await s.end(held)
            #expect(await s.isDormant() == false)
        } else {
            try await eventually("it waits for him") {
                let waits = try? await ana.store?.read { db in try db.int("SELECT count(*) FROM outbox WHERE last_error = 'prekey_wait'") }
                return waits == 1
            }
            #expect(await s.isDormant() == true)
        }
        await s.p.stop()
    }

    /// So does the look at someone found by name, before anything of them is kept.
    @Test(arguments: [true, false]) func aCheckHasItsPlace(_ isNewer: Bool) async throws {
        let p = try await Pair.make()
        let carla = await TestDevice.make(transport: p.server, baseURL: Pair.base, secret: "x")
        try await carla.signUp(name: "carla", handle: "carla")
        let own = try #require(await carla.engine.own), s = Scene(p: p, account: own.account, phone: own.device), ana = p.ana.engine
        let account = own.account
        let check: @Sendable () async -> Void = { _ = try? await ana.check(handle: "carla", k: nil, scanned: false) }
        let look: @Sendable () async -> Void = { await ana.lookForTest(at: account, .alone) }
        await p.server.setDormant(s.phone, true)
        let held = try await s.held(isNewer ? look : check)
        await p.server.setDormant(s.phone, false)
        await (isNewer ? check : look)()
        #expect(await s.isDormant() == false)
        await s.end(held)
        #expect(await s.isDormant() == false)
        await carla.probe.stop()
        await p.stop()
    }

    /// An ask from before a sign-out is older than any of the next person's.
    @Test func anEndedSessionsAskIsOlder() async throws {
        let s = try await scene(), ana = s.p.ana.engine, account = s.account
        for _ in 0 ..< 50 { await ana.lookForTest(at: account, .alone) }
        await s.p.server.setDormant(s.phone, true)
        let held = try await s.held { await ana.lookForTest(at: account, .alone) }
        await s.p.server.setDormant(s.phone, false)
        try await ana.signOut()
        try await s.p.ana.signUp(name: "dana", handle: "dana")
        await ana.lookForTest(at: account, .alone)
        #expect(await s.isDormant() == false)
        await s.end(held)
        #expect(await s.isDormant() == false)
        await s.p.stop()
    }
}

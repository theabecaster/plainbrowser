import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// `publishAll` runs one round at a time, and a call made while one runs gets a round of its own
/// after it: what goes out last is never older than the last call. The tests hold a round at its
/// read (a hook) and change the store meanwhile.
@Suite(.serialized) struct PublishOrderTests {
    let server = FakeServer()
    let root = FileManager.default.temporaryDirectory.appending(path: "plain-publish-order-tests-\(UUID().uuidString)")

    /// Lets a test hold a round of `publishAll` at a stage, and count the rounds.
    private actor Gate {
        private var holdAt: PublishStage?
        private var held: CheckedContinuation<Void, Never>?
        private var failNext = false
        private(set) var isHeld = false
        private(set) var rounds = 0

        func hold(at stage: PublishStage) { holdAt = stage }
        func failNextRead() { failNext = true }
        func release() {
            holdAt = nil
            held?.resume()
            held = nil
            isHeld = false
        }

        func pass(_ stage: PublishStage) async -> Bool {
            if stage == .beforeRead { rounds += 1 }
            if holdAt == stage {
                holdAt = nil
                isHeld = true
                await withCheckedContinuation { held = $0 }
            }
            if stage == .beforeRead, failNext {
                failNext = false
                return false
            }
            return true
        }
    }

    private func signUp(_ name: String) async throws -> TestDevice {
        let d = await TestDevice.make(
            transport: server, baseURL: URL(string: "https://fake.invalid")!, secret: "x", directory: root.appending(path: UUID().uuidString),
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }
        )
        try await d.signUp(name: name, handle: name)
        await d.engine.setActive(true)
        try await eventually("connected", seconds: 30) { await d.probe.connection == .connected }
        return d
    }

    /// Ana with a group named S0, quiet, and a gate on her `publishAll`.
    private func world() async throws -> (ana: TestDevice, group: String, gate: Gate) {
        let ana = try await signUp("ana"), ben = try await signUp("ben")
        let group = try await ana.engine.createGroup(name: "S0", memberAccountIDs: [await ben.accountID])
        try await eventually("the group is listed", seconds: 30) { await ana.probe.conversations.first { $0.id == group }?.title == "S0" }
        // Nothing else publishes from here on: Ben is gone and Ana is offline.
        await ben.engine.setActive(false)
        await ben.probe.stop()
        await ana.engine.setActive(false)
        try await Task.sleep(for: .milliseconds(300))
        await ana.engine.publishAll()
        let gate = Gate()
        await ana.engine.setPublishHook { await gate.pass($0) }
        return (ana, group, gate)
    }

    private func rename(_ d: TestDevice, _ group: String, to name: String) async throws {
        let store = try #require(await d.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET title = ? WHERE server_id = ?", arguments: [name, group]) }
    }

    private func title(_ d: TestDevice, _ group: String) async -> String? { await d.probe.conversations.first { $0.id == group }?.title }

    private func end(_ d: TestDevice) async {
        await d.engine.setPublishHook(nil)
        await d.probe.stop()
        try? FileManager.default.removeItem(at: root)
    }

    /// A read S0 and waits to send it; the store becomes S1 and B is called. A's S0 goes out,
    /// and then a round for B reads S1: S1 is what stays.
    @Test func aCallMadeAfterARoundsReadGetsARoundOfItsOwn() async throws {
        let w = try await world()
        await w.gate.hold(at: .afterRead)
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A holds its read", seconds: 30) { await w.gate.isHeld }
        try await rename(w.ana, w.group, to: "S1")
        let b = Task { await w.ana.engine.publishAll() }
        try await Task.sleep(for: .milliseconds(100))
        await w.gate.release()
        await a.value
        await b.value
        // B's call has returned: lists read after it was made are out.
        try await eventually("S1 is shown", seconds: 10) { await title(w.ana, w.group) == "S1" }
        #expect(await w.gate.rounds == 2)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await title(w.ana, w.group) == "S1")
        await end(w.ana)
    }

    /// The review's case: A is called first and stalls before its read; B is called; the store
    /// becomes S1; A's read then sees S1. Nothing older than S1 goes out after it, in whatever
    /// order the two finish.
    @Test func aRoundThatStallsBeforeItsReadSendsNothingOlderThanTheLastCall() async throws {
        let w = try await world()
        await w.gate.hold(at: .beforeRead)
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A waits for its read", seconds: 30) { await w.gate.isHeld }
        let b = Task { await w.ana.engine.publishAll() }
        try await Task.sleep(for: .milliseconds(100))
        try await rename(w.ana, w.group, to: "S1")
        await w.gate.release()
        await a.value
        await b.value
        try await eventually("S1 is shown", seconds: 10) { await title(w.ana, w.group) == "S1" }
        // And it stays: nothing older comes after.
        try await Task.sleep(for: .milliseconds(200))
        #expect(await title(w.ana, w.group) == "S1")
        await end(w.ana)
    }

    /// A round's read fails while a call waits: that call is not swallowed. The next round
    /// reads and sends.
    @Test func aRoundThatCouldNotReadDoesNotSwallowTheCallThatWaits() async throws {
        let w = try await world()
        await w.gate.hold(at: .beforeRead)
        await w.gate.failNextRead()
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A waits for its read", seconds: 30) { await w.gate.isHeld }
        try await rename(w.ana, w.group, to: "S1")
        let b = Task { await w.ana.engine.publishAll() }
        try await Task.sleep(for: .milliseconds(100))
        await w.gate.release()
        await a.value
        await b.value
        try await eventually("S1 is shown", seconds: 10) { await title(w.ana, w.group) == "S1" }
        #expect(await w.gate.rounds == 2)
        // And with nobody waiting, a failed round sends nothing and the next call still works.
        try await rename(w.ana, w.group, to: "S2")
        await w.gate.failNextRead()
        await w.ana.engine.publishAll()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await title(w.ana, w.group) == "S1")
        await w.ana.engine.publishAll()
        try await eventually("S2 is shown", seconds: 10) { await title(w.ana, w.group) == "S2" }
        await end(w.ana)
    }
}

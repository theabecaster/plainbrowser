import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// `publishAll` runs its rounds one at a time, and a call is covered by a round whose read began
/// after it: what goes out last is never older than the last call. The tests hold a round at a
/// stage (a hook) and change the store meanwhile; a call "has entered" when the engine's count
/// of calls says so, never after a sleep.
// A wait that never ends fails the test instead of holding the run.
@Suite(.serialized, .timeLimit(.minutes(3))) struct PublishOrderTests {
    let server = FakeServer()
    let root = FileManager.default.temporaryDirectory.appending(path: "plain-publish-order-tests-\(UUID().uuidString)")
    /// A phone in `root` did not shut down: `end` keeps the folder, a store may be open in it.
    private let keepRoot = Flag()

    /// Holds a round of `publishAll` at a stage, fails reads, counts rounds, and runs a step
    /// of the test's inside a round.
    private actor Gate {
        private var holds: [(stage: PublishStage, round: Int?)] = []
        private var held: CheckedContinuation<Void, Never>?
        private var failing: Set<Int> = []
        private var inside: (@Sendable (Int) async -> Void)?
        private(set) var isHeld = false
        private(set) var rounds = 0
        private(set) var ended = 0

        /// The next round to reach `stage` (or round number `round`) waits there for `release`.
        func hold(at stage: PublishStage, round: Int? = nil) { holds.append((stage, round)) }
        /// Round number `round` can't read.
        func fail(round: Int) { failing.insert(round) }
        /// Runs between each round's read and its lists going out, with the round's number.
        func duringEachRound(_ step: (@Sendable (Int) async -> Void)?) { inside = step }
        func release() {
            held?.resume()
            held = nil
            isHeld = false
        }

        func pass(_ stage: PublishStage) async -> Bool {
            if stage == .beforeRead { rounds += 1 }
            let round = rounds
            if let index = holds.firstIndex(where: { $0.stage == stage && ($0.round == nil || $0.round == round) }) {
                holds.remove(at: index)
                isHeld = true
                await withCheckedContinuation { held = $0 }
            }
            if stage == .beforeRead, failing.contains(round) {
                ended += 1
                return false
            }
            if stage == .afterRead {
                if let inside { await inside(round) }
                ended += 1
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
        // Ben's store is in `root`, which `end` removes: shut now.
        if !(await ben.shutDown()) { keepRoot.set() }
        await ana.engine.setActive(false)
        try await quiet(ana)
        let gate = Gate()
        await ana.engine.setPublishHook { await gate.pass($0) }
        return (ana, group, gate)
    }

    /// No call to `publishAll` is under way or still coming: the count of calls stands still
    /// and every call is covered.
    private func quiet(_ d: TestDevice) async throws {
        var last: UInt64 = .max
        for _ in 0..<300 {
            let requested = await d.engine.publishRequested, covered = await d.engine.publishCovered
            if requested == covered, requested == last { return }
            last = requested
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("publishing never went quiet")
    }

    /// `count` more calls have entered `publishAll` than `before`.
    private func entered(_ d: TestDevice, _ count: UInt64, since before: UInt64) async throws {
        try await eventually("the call has entered", seconds: 30) { await d.engine.publishRequested >= before + count }
    }

    private func rename(_ d: TestDevice, _ group: String, to name: String) async throws {
        let store = try #require(await d.engine.store)
        try await store.write { db in try db.execute(sql: "UPDATE conversation SET title = ? WHERE server_id = ?", arguments: [name, group]) }
    }

    private func title(_ d: TestDevice, _ group: String) async -> String? { await d.probe.conversations.first { $0.id == group }?.title }

    /// The lists show `name`, and still do a moment later (nothing older came after).
    private func shows(_ d: TestDevice, _ group: String, _ name: String) async throws {
        try await eventually("\(name) is shown", seconds: 10) { await title(d, group) == name }
        try await quiet(d)
        #expect(await title(d, group) == name)
    }

    private func end(_ d: TestDevice) async {
        await d.engine.setPublishHook(nil)
        // Its store is in `root`: shut before it goes, and it stays if one did not shut down.
        if await d.shutDown(), !keepRoot.isSet { try? FileManager.default.removeItem(at: root) }
    }

    /// A read S0 and waits to send it; the store becomes S1 and B is called. A's S0 goes out,
    /// and then a round for B reads S1: S1 is what stays.
    @Test func aCallMadeAfterARoundsReadGetsARoundOfItsOwn() async throws {
        let w = try await world()
        let before = await w.ana.engine.publishRequested
        await w.gate.hold(at: .afterRead)
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A holds its read", seconds: 30) { await w.gate.isHeld }
        try await rename(w.ana, w.group, to: "S1")
        let b = Task { await w.ana.engine.publishAll() }
        try await entered(w.ana, 2, since: before)
        await w.gate.release()
        await a.value
        await b.value
        // B's call has returned: lists read after it was made are out.
        try await shows(w.ana, w.group, "S1")
        #expect(await w.gate.rounds == 2)
        await end(w.ana)
    }

    /// The review's case: A is called first and stalls before its read; B is called; the store
    /// becomes S1; A's read then sees S1. Nothing older than S1 goes out after it.
    @Test func aRoundThatStallsBeforeItsReadSendsNothingOlderThanTheLastCall() async throws {
        let w = try await world()
        let before = await w.ana.engine.publishRequested
        await w.gate.hold(at: .beforeRead)
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A waits for its read", seconds: 30) { await w.gate.isHeld }
        let b = Task { await w.ana.engine.publishAll() }
        try await entered(w.ana, 2, since: before)
        try await rename(w.ana, w.group, to: "S1")
        await w.gate.release()
        await a.value
        await b.value
        try await shows(w.ana, w.group, "S1")
        await end(w.ana)
    }

    /// A round's own work calls `publishAll` (as the trust snapshot's does): the call returns
    /// at once instead of waiting for itself, and a further round runs for it.
    @Test func aCallFromInsideARoundReturnsAndGetsAnotherRound() async throws {
        let w = try await world()
        let ana = w.ana, group = w.group
        await w.gate.duringEachRound { round in
            guard round == 1 else { return }
            let store = await ana.engine.store
            try? await store?.write { db in try db.execute(sql: "UPDATE conversation SET title = 'S1' WHERE server_id = ?", arguments: [group]) }
            // Nested: must come back.
            await ana.engine.publishAll()
        }
        await w.ana.engine.publishAll()
        try await shows(w.ana, w.group, "S1")
        #expect(await w.gate.rounds == 2)
        // And the pump is free again.
        try await rename(w.ana, w.group, to: "S2")
        await w.ana.engine.publishAll()
        try await shows(w.ana, w.group, "S2")
        await end(w.ana)
    }

    /// Calls keep coming, one during every round. The first caller returns after the round
    /// that covered it: it does not wait for the ones that came later.
    @Test func aSteadyStreamOfCallsDoesNotKeepTheFirstCallerWaiting() async throws {
        let w = try await world()
        let ana = w.ana
        await w.gate.duringEachRound { round in
            guard round <= 6 else { return }
            let before = await ana.engine.publishRequested
            Task.detached { await ana.engine.publishAll() }
            // The round ends only once that call is in.
            while await ana.engine.publishRequested == before { try? await Task.sleep(for: .milliseconds(2)) }
        }
        // The third round waits before its read until the test lets it go.
        await w.gate.hold(at: .beforeRead, round: 3)
        await w.ana.engine.publishAll()
        // Back while the stream goes on: at most two rounds have ended.
        #expect(await w.gate.ended <= 2)
        try await eventually("the third round is held", seconds: 30) { await w.gate.isHeld }
        await w.gate.release()
        try await quiet(w.ana)
        #expect(await w.gate.rounds == 7)
        await end(w.ana)
    }

    /// A task started during a round carries the round's mark (`Task {}` inherits it). When it
    /// calls `publishAll` after that round and the pump have ended, it still gets a round.
    @Test func aTaskStartedInARoundThatCallsLaterStillGetsARound() async throws {
        let w = try await world()
        let ana = w.ana, group = w.group
        await w.gate.duringEachRound { round in
            guard round == 1 else { return }
            Task {
                // Long after: the pump is gone.
                while await ana.engine.publishPump != nil { try? await Task.sleep(for: .milliseconds(5)) }
                let store = await ana.engine.store
                try? await store?.write { db in try db.execute(sql: "UPDATE conversation SET title = 'S1' WHERE server_id = ?", arguments: [group]) }
                await ana.engine.publishAll()
            }
        }
        await w.ana.engine.publishAll()
        try await shows(w.ana, w.group, "S1")
        #expect(await w.gate.rounds == 2)
        await end(w.ana)
    }

    /// A caller that waits and is cancelled still comes back when its round ends: once, and
    /// the pump goes on.
    @Test func aCancelledCallerComesBackCleanly() async throws {
        let w = try await world()
        let before = await w.ana.engine.publishRequested
        await w.gate.hold(at: .afterRead)
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A holds its read", seconds: 30) { await w.gate.isHeld }
        try await rename(w.ana, w.group, to: "S1")
        let b = Task { await w.ana.engine.publishAll() }
        try await entered(w.ana, 2, since: before)
        b.cancel()
        a.cancel()
        await w.gate.release()
        await a.value
        await b.value
        try await shows(w.ana, w.group, "S1")
        try await rename(w.ana, w.group, to: "S2")
        await w.ana.engine.publishAll()
        try await shows(w.ana, w.group, "S2")
        await end(w.ana)
    }

    /// The account signs out while a round holds what it read: nothing of that account goes
    /// out afterwards, and the caller comes back.
    @Test func signingOutDuringARoundSendsNothingOfTheOldAccount() async throws {
        let w = try await world()
        try await rename(w.ana, w.group, to: "S1")
        await w.gate.hold(at: .afterRead)
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A holds its read", seconds: 30) { await w.gate.isHeld }
        // Sign Out erases only once every task the engine started ended (`EngineTasks`): it
        // waits for the round, which is held. Released once Sign Out cancelled the rest.
        let tasks = w.ana.engine.tasks
        let leaving = Task { await w.ana.engine.signOut() }
        try await eventually("Sign Out waits for the round alone", seconds: 30) { tasks.isClosed && tasks.running == [.pump: 1] }
        await w.gate.release()
        await leaving.value
        try await eventually("signed out", seconds: 30) { await w.ana.probe.conversations.isEmpty }
        await a.value
        try await quiet(w.ana)
        // The S1 it had read never shows: the lists stay the signed-out ones.
        #expect(await w.ana.probe.conversations.isEmpty)
        await end(w.ana)
    }

    /// A round that can't read sends nothing, and ends the wait of the calls it covered; the
    /// next call publishes. Also when the round that fails is the one a waiting call got.
    @Test func aRoundThatCouldNotReadEndsItsCallersWaitAndTheNextCallPublishes() async throws {
        let w = try await world()
        try await rename(w.ana, w.group, to: "S1")
        await w.gate.fail(round: 1)
        await w.ana.engine.publishAll()
        try await quiet(w.ana)
        #expect(await title(w.ana, w.group) == "S0")
        await w.ana.engine.publishAll()
        try await shows(w.ana, w.group, "S1")

        // A holds its read (round 3); B is called and its round (4) fails: B returns.
        let before = await w.ana.engine.publishRequested
        await w.gate.hold(at: .afterRead, round: 3)
        await w.gate.fail(round: 4)
        let a = Task { await w.ana.engine.publishAll() }
        try await eventually("A holds its read", seconds: 30) { await w.gate.isHeld }
        try await rename(w.ana, w.group, to: "S2")
        let b = Task { await w.ana.engine.publishAll() }
        try await entered(w.ana, 2, since: before)
        await w.gate.release()
        await a.value
        await b.value
        try await quiet(w.ana)
        #expect(await title(w.ana, w.group) == "S1")
        // The next call's round reads, and S2 goes out.
        await w.ana.engine.publishAll()
        try await shows(w.ana, w.group, "S2")
        #expect(await w.gate.rounds == 5)
        await end(w.ana)
    }
}

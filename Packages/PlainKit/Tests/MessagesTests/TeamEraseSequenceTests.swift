import Foundation
import MessagesCore
import Testing

/// Review r25: the help log's erase is one sequence per delete.
/// Review r26: a step suspended across a newer delete never undoes that delete's bookkeeping. The chats close once per delete,
/// never again on a retry; an acknowledgement that was not stored, or a settle that could not be
/// confirmed, is finished by a later step; a newer delete supersedes an older one's settle.
@MainActor struct TeamEraseSequenceTests {
    /// A scripted engine and file for the sequence's steps.
    @MainActor final class World {
        var states: [TeamHelpEraseState] = []
        var stored: TeamHelpEraseState = .none
        var removable = true
        var ackStores = true
        var closes = 0
        var owed: [String] = []
        var removals = 0
        var acks: [String] = []
        var settled: [String] = []
        var pauseNextRead = false

        /// The next read: a scripted one if any is left, else the stored record.
        func read() -> TeamHelpEraseState { states.isEmpty ? stored : states.removeFirst() }

        var actions: TeamEraseSequence.Actions {
            TeamEraseSequence.Actions(
                state: { await MainActor.run { self.read() } },
                owe: { token in await MainActor.run { self.owed.append(token) } },
                close: { self.closes += 1 },
                remove: { await MainActor.run { self.removals += 1; return self.removable } },
                acknowledge: { token in
                    await MainActor.run {
                        self.acks.append(token)
                        if self.ackStores, self.stored == .owed(token) { self.stored = .none }
                    }
                },
                settle: { token in await MainActor.run { self.settled.append(token) } }
            )
        }
    }

    /// Runs steps the way the service does, retries included, up to a bound.
    private func run(_ sequence: TeamEraseSequence, _ world: World, steps: Int = 20, between: () -> Void = {}) async -> TeamEraseSequence.Step {
        var last = TeamEraseSequence.Step.later
        for _ in 0..<steps {
            last = await sequence.step(world.actions)
            if last == .done { break }
            between()
        }
        return last
    }

    @Test func aFailedRemovalRetriedNeverClosesAChatOpenedSince() async {
        let world = World()
        world.stored = .owed("t1")
        world.removable = false
        let sequence = TeamEraseSequence()
        #expect(await sequence.step(world.actions) == .later)
        #expect(await sequence.step(world.actions) == .later)
        #expect(world.closes == 1, "a retry closed the chats again")
        world.removable = true
        #expect(await run(sequence, world) == .done)
        #expect(world.closes == 1)
        #expect(world.settled == ["t1"])
    }

    @Test func anAcknowledgementNotStoredIsTriedAgainThenSettles() async {
        let world = World()
        world.stored = .owed("t1")
        world.ackStores = false
        let sequence = TeamEraseSequence()
        #expect(await sequence.step(world.actions) == .next)
        #expect(await sequence.step(world.actions) == .later, "an acknowledgement that was not stored ended the erase")
        #expect(world.settled.isEmpty)
        world.ackStores = true
        #expect(await run(sequence, world) == .done)
        #expect(world.settled == ["t1"])
        #expect(world.closes == 1)
    }

    @Test func aSettleThatCouldNotBeConfirmedRunsOnALaterNone() async {
        let world = World()
        world.stored = .owed("t1")
        let sequence = TeamEraseSequence()
        #expect(await sequence.step(world.actions) == .next)
        world.states = [.unknown, .unknown, .unknown]
        #expect(await sequence.step(world.actions) == .later)
        #expect(await sequence.step(world.actions) == .later)
        #expect(await sequence.step(world.actions) == .later)
        #expect(world.settled.isEmpty)
        #expect(await sequence.step(world.actions) == .done)
        #expect(world.settled == ["t1"], "the acknowledged delete never settled once the store could be read")
    }

    @Test func theDeleteEventClosesTheChatsOnce() async {
        let world = World()
        world.stored = .owed("t1")
        let sequence = TeamEraseSequence()
        sequence.deleted { world.closes += 1 }
        #expect(await run(sequence, world) == .done)
        #expect(world.closes == 1, "the chats closed twice for one delete")
    }

    @Test func aNewerDeleteSupersedesTheOlderSettle() async {
        let world = World()
        world.stored = .owed("t1")
        let sequence = TeamEraseSequence()
        #expect(await sequence.step(world.actions) == .next)
        world.stored = .owed("t2")
        #expect(await run(sequence, world) == .done)
        #expect(world.settled == ["t2"], "chats from before the newer delete were let save")
        #expect(world.owed.contains("t2"))
        #expect(world.closes == 2)
    }

    /// Review r26, against the real sequence and log store: delete T1 is acknowledged; the step
    /// that reads "none" is suspended while delete T2 comes, the person reopens the chat and
    /// writes. The old step must not settle over T2, drop T2's waiting chat, or close it again.
    @Test func aStepSuspendedAcrossANewerDeleteKeepsThatDeletesChat() async throws {
        struct Log: Codable, Equatable { var text: String }
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-erase-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "log.json")
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let world = World()
        world.stored = .owed("t1")
        let store = TeamLogStore(eraseState: { await MainActor.run { world.stored } }, openRetries: [.milliseconds(1)])
        let gate = Gate()
        let actions = TeamEraseSequence.Actions(
            state: {
                let state = await MainActor.run { world.read() }
                if await MainActor.run(body: { world.pauseNextRead }) {
                    await MainActor.run { world.pauseNextRead = false }
                    await gate.pass()
                }
                return state
            },
            owe: { await store.owe(file, token: $0) },
            close: { world.closes += 1 },
            remove: { await store.removeOwed(file) },
            acknowledge: { token in await MainActor.run { if world.stored == .owed(token) { world.stored = .none } } },
            settle: { token in
                await store.settle(file, token: token)
                await MainActor.run { world.settled.append(token) }
            }
        )
        let sequence = TeamEraseSequence()
        #expect(await sequence.step(actions) == .next)
        #expect(world.closes == 1)

        world.pauseNextRead = true
        let suspended = Task { await sequence.step(actions) }
        var spins = 0
        while !(await gate.reached), spins < 200_000 {
            spins += 1
            await Task.yield()
        }
        #expect(await gate.reached)
        // Delete T2 arrives: the chats close, their leases end; the person reopens and writes.
        world.stored = .owed("t2")
        sequence.deleted { world.closes += 1 }
        await store.revoke(file)
        let (old, lease) = await store.open(file)
        #expect(old == nil)
        await store.write(Log(text: "after t2"), to: file, lease: lease, revision: 1)
        await gate.open()
        _ = await suspended.value

        var last = TeamEraseSequence.Step.next
        for _ in 0..<10 where last != .done { last = await sequence.step(actions) }
        #expect(last == .done)
        #expect(world.closes == 2, "the reopened chat was closed again with no new delete")
        #expect(world.settled == ["t2"], "the older delete settled over the newer one")
        let saved = try? JSONDecoder().decode(Log.self, from: Data(contentsOf: file))
        #expect(saved == Log(text: "after t2"), "the newer delete's waiting chat lost its entries")
    }

    /// Review r27, against the real sequence and log store: delete 1 is read and its step is
    /// suspended before its owe reaches the log's owner; delete 2 comes, the person reopens and
    /// writes; then the late owe of delete 1 lands. Delete 2's chat keeps its lease and entries.
    @Test func aLateOweNeverEndsANewerDeletesChat() async throws {
        struct Log: Codable, Equatable { var text: String }
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-erase-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "log.json")
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let t1 = TeamEraseToken.make(serial: 1, id: "a")
        let t2 = TeamEraseToken.make(serial: 2, id: "b")
        let world = World()
        world.stored = .owed(t1)
        let store = TeamLogStore(eraseState: { await MainActor.run { world.stored } }, openRetries: [.milliseconds(1)])
        let gate = Gate()
        let actions = TeamEraseSequence.Actions(
            state: { await MainActor.run { world.read() } },
            owe: { token in
                if await MainActor.run(body: { world.pauseNextRead }) {
                    await MainActor.run { world.pauseNextRead = false }
                    await gate.pass()
                }
                await store.owe(file, token: token)
            },
            close: { world.closes += 1 },
            remove: { await store.removeOwed(file) },
            acknowledge: { token in await MainActor.run { if world.stored == .owed(token) { world.stored = .none } } },
            settle: { token in
                await store.settle(file, token: token)
                await MainActor.run { world.settled.append(token) }
            }
        )
        let sequence = TeamEraseSequence()
        world.pauseNextRead = true
        let suspended = Task { await sequence.step(actions) }
        var spins = 0
        while !(await gate.reached), spins < 200_000 {
            spins += 1
            await Task.yield()
        }
        #expect(await gate.reached)
        world.stored = .owed(t2)
        sequence.deleted { world.closes += 1 }
        await store.revoke(file)
        let (old, lease) = await store.open(file)
        #expect(old == nil)
        await store.write(Log(text: "after delete 2"), to: file, lease: lease, revision: 1)
        await gate.open()
        _ = await suspended.value

        var last = TeamEraseSequence.Step.next
        for _ in 0..<10 where last != .done { last = await sequence.step(actions) }
        #expect(last == .done)
        #expect(world.closes == 1, "the reopened chat was closed with no new delete")
        #expect(world.settled == [t2])
        let saved = try? JSONDecoder().decode(Log.self, from: Data(contentsOf: file))
        #expect(saved == Log(text: "after delete 2"), "a late owe of an older delete ended the newer delete's chat")
        // It keeps saving.
        await store.write(Log(text: "next answer"), to: file, lease: lease, revision: 2)
        #expect((try? JSONDecoder().decode(Log.self, from: Data(contentsOf: file))) == Log(text: "next answer"))
    }

    @Test func anUnreadableStoreWaitsAndNeverReadsAsNone() async {
        let world = World()
        world.states = [.unknown]
        world.stored = .owed("t1")
        let sequence = TeamEraseSequence()
        #expect(await sequence.step(world.actions) == .later)
        #expect(world.removals == 0 && world.closes == 0)
        #expect(await run(sequence, world) == .done)
        #expect(world.settled == ["t1"])
    }
}

/// Holds one suspended call until the test opens it.
private actor Gate {
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var reached = false

    func pass() async {
        reached = true
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        waiter?.resume()
        waiter = nil
    }
}

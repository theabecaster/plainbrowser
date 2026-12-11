import Foundation
import MessagesCore
import Testing

/// Review r25: the help log's erase is one sequence per delete. The chats close once per delete,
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

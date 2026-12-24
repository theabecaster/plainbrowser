import Foundation
import MessagesCore
import Testing

/// The help log's erase, run by its one owner (`TeamLogStore`, review r28). Review r25: one
/// sequence per delete. Review r26: a step suspended across a newer delete never undoes that
/// delete's bookkeeping. The chats from before a delete close once, never again on a retry, and a
/// chat opened since stays open; an acknowledgement that was not stored, or a settle that could
/// not be confirmed, is finished by a later step; a newer delete supersedes an older one's settle.
@MainActor struct TeamLogEraseTests {
    struct Log: Codable, Equatable { var text: String }

    /// A scripted engine and file for the erase.
    @MainActor final class World {
        var states: [TeamHelpEraseState] = []
        var stored: TeamHelpEraseState = .none
        var dropAcks = 0
        /// Reads that fail right after an acknowledgement.
        var unknownAfterAck = 0
        /// What the record becomes right after an acknowledgement (a newer delete), if anything.
        var afterAck: TeamHelpEraseState?
        var closes: [Set<Int>] = []
        var acks: [String] = []
        var reads = 0
        /// The read, counted from 1, that waits at the gate.
        var pauseRead: Int?
        let gate = TeamEraseGate()

        func read() async -> TeamHelpEraseState {
            reads += 1
            let now = states.isEmpty ? stored : states.removeFirst()
            if reads == pauseRead { await gate.pass() }
            return now
        }

        func acknowledge(_ token: String) {
            acks.append(token)
            if dropAcks > 0 {
                dropAcks -= 1
            } else if stored == .owed(token) {
                stored = .none
            }
            if let afterAck {
                stored = afterAck
                self.afterAck = nil
            }
            states += Array(repeating: .unknown, count: unknownAfterAck)
            unknownAfterAck = 0
        }

        var close: @MainActor @Sendable (Set<Int>) -> Void { { leases in self.closes.append(leases) } }
    }

    /// A removal that can be made to fail, counted.
    final class Removal: @unchecked Sendable {
        private let lock = NSLock()
        private var fails = 0
        private var count = 0
        var removals: Int { lock.withLock { count } }
        func fail(_ times: Int) { lock.withLock { fails = times } }
        func remove(_ url: URL) -> Bool {
            let fail = lock.withLock {
                count += 1
                defer { fails = max(0, fails - 1) }
                return fails > 0
            }
            return fail ? false : TeamLogStore.remove(url)
        }
    }

    private func setUp() throws -> (folder: URL, file: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "team-erase-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, folder.appending(path: "log.json"))
    }

    private func store(_ world: World, _ removal: Removal = Removal()) -> TeamLogStore {
        TeamLogStore(
            eraseState: { await world.read() }, acknowledge: { token in await MainActor.run { world.acknowledge(token) } },
            remover: { removal.remove($0) }, openRetries: [.milliseconds(1)], eraseRetries: [.milliseconds(1)]
        )
    }

    private func read(_ file: URL) -> Log? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Log.self, from: $0) }
    }

    private func reach(_ gate: TeamEraseGate) async {
        var spins = 0
        while !(await gate.reached), spins < 200_000 {
            spins += 1
            await Task.yield()
        }
    }

    @Test func aFailedRemovalRetriedNeverClosesAChatOpenedSince() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = World()
        let removal = Removal()
        let store = store(world, removal)
        let (_, before) = await store.open(file)
        world.stored = .owed("1.a")
        let (_, since) = await store.open(file)
        await store.write(Log(text: "since"), to: file, lease: since, revision: 1)
        removal.fail(2)
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(world.closes == [[before]], "a retry closed the chats again, or closed one opened since")
        #expect(removal.removals == 3)
        #expect(world.acks == ["1.a"])
        #expect(read(file) == Log(text: "since"), "the chat opened since lost its entries")
    }

    @Test func anAcknowledgementNotStoredIsTriedAgainThenSettles() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = World()
        world.stored = .owed("1.a")
        world.dropAcks = 1
        let store = store(world)
        let (_, lease) = await store.open(file)
        await store.write(Log(text: "new"), to: file, lease: lease, revision: 1)
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(world.acks == ["1.a", "1.a"], "an acknowledgement that was not stored ended the erase")
        #expect(world.stored == .none)
        #expect(read(file) == Log(text: "new"))
        #expect(world.closes.isEmpty)
    }

    @Test func aSettleThatCouldNotBeConfirmedRunsOnALaterNone() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = World()
        world.stored = .owed("1.a")
        world.unknownAfterAck = 3
        let store = store(world)
        let (_, lease) = await store.open(file)
        await store.write(Log(text: "new"), to: file, lease: lease, revision: 1)
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(world.reads >= 5)
        #expect(read(file) == Log(text: "new"), "the acknowledged delete never settled once the store could be read")
    }

    /// The delete's event ends every lease (the service closed the chats): the erase closes none again.
    @Test func afterTheDeleteEventTheEraseClosesNothing() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = World()
        let store = store(world)
        let (_, old) = await store.open(file)
        await store.write(Log(text: "deleted chat"), to: file, lease: old, revision: 1)
        world.stored = .owed("1.a")
        await store.deleted(file)
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(world.closes.isEmpty, "the chats closed twice for one delete")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await store.write(Log(text: "late"), to: file, lease: old, revision: 2)
        #expect(!FileManager.default.fileExists(atPath: file.path), "a write from before the delete brought the log back")
    }

    @Test func aNewerDeleteSupersedesTheOlderSettle() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = World()
        world.stored = .owed("1.a")
        world.afterAck = .owed("2.b")
        let store = store(world)
        let (_, lease) = await store.open(file)
        await store.write(Log(text: "between"), to: file, lease: lease, revision: 1)
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(world.acks == ["1.a", "2.b"])
        #expect(read(file) == nil, "a chat from before the newer delete was let save")
        // Codex r31: that chat closes; it never stays on screen unable to save.
        #expect(world.closes.contains { $0.contains(lease) }, "the chat waiting on the older delete was not closed")
    }

    /// Review r26: delete 1 is acknowledged; the step that reads "none" waits while delete 2
    /// comes, the person reopens the chat and writes. The old step must not settle over delete 2,
    /// drop delete 2's waiting chat, or close it.
    @Test func aStepSuspendedAcrossANewerDeleteKeepsThatDeletesChat() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let world = World()
        world.stored = .owed("1.a")
        world.pauseRead = 2
        let store = store(world)
        await store.eraseIfOwed(file, close: world.close)
        await reach(world.gate)
        #expect(await world.gate.reached)
        world.stored = .owed("2.b")
        await store.deleted(file)
        await store.eraseIfOwed(file, close: world.close)
        let (old, lease) = await store.open(file)
        #expect(old == nil)
        await store.write(Log(text: "after 2"), to: file, lease: lease, revision: 1)
        await world.gate.open()
        await store.erased()
        #expect(world.closes.isEmpty, "the reopened chat was closed with no new delete")
        #expect(world.acks == ["1.a", "2.b"])
        #expect(read(file) == Log(text: "after 2"), "the newer delete's waiting chat lost its entries")
        await store.write(Log(text: "next answer"), to: file, lease: lease, revision: 2)
        #expect(read(file) == Log(text: "next answer"))
    }

    /// Review r27: delete 1's first read waits while delete 2 comes, the person reopens and
    /// writes. Delete 1 is never acted on: delete 2's chat keeps its lease and entries.
    @Test func aReadFromBeforeANewerDeleteNeverActs() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let world = World()
        world.stored = .owed("1.a")
        world.pauseRead = 1
        let store = store(world)
        await store.eraseIfOwed(file, close: world.close)
        await reach(world.gate)
        world.stored = .owed("2.b")
        await store.deleted(file)
        await store.eraseIfOwed(file, close: world.close)
        let (old, lease) = await store.open(file)
        #expect(old == nil)
        await store.write(Log(text: "after 2"), to: file, lease: lease, revision: 1)
        await world.gate.open()
        await store.erased()
        #expect(world.acks == ["2.b"], "a read from before the newer delete was acted on")
        #expect(world.closes.isEmpty)
        #expect(read(file) == Log(text: "after 2"))
    }

    @Test func anUnreadableStoreWaitsAndNeverReadsAsNone() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let world = World()
        world.states = [.unknown]
        world.stored = .owed("1.a")
        let removal = Removal()
        let store = store(world, removal)
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(removal.removals == 1)
        #expect(world.acks == ["1.a"])
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// Review r28: a sign-out stops the erase under way, and an open waiting across it gets no
    /// lease and makes no folder.
    @Test func aSignOutStopsTheEraseAndAnOpenUnderWay() async throws {
        let (folder, _) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "PlainTeam/log.json")
        let world = World()
        world.stored = .owed("1.a")
        let removal = Removal()
        removal.fail(1_000_000)
        let store = store(world, removal)
        world.pauseRead = 1
        let opening = Task { await store.open(file) }
        await reach(world.gate)
        await store.eraseIfOwed(file, close: world.close)
        #expect(await store.isErasing)
        await store.retire()
        #expect(await !store.isErasing, "the erase went on after the sign-out")
        await world.gate.open()
        let (data, lease) = await opening.value
        #expect(data == nil && lease == 0, "an open across a sign-out got a lease")
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "an open across a sign-out made the folder")
    }

    /// Job 20: a chat made before a sign-out whose open reaches the store only after it (TeamChat
    /// opens in its own task) gets no lease and makes no folder; a chat made after it opens.
    @Test func aChatMadeBeforeASignOutNeverOpensAfterIt() async throws {
        let (folder, _) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "PlainTeam/log.json")
        let store = store(World())
        let before = store.account
        store.leave()
        await store.retire(left: true)
        let (data, lease) = await store.open(file, account: before)
        #expect(data == nil && lease == 0, "a chat made before the sign-out got a lease")
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "a chat made before the sign-out made the folder")
        let (_, since) = await store.open(file, account: store.account)
        #expect(since > 0, "a chat made after the sign-out got no lease")
    }

    /// Codex r30: a delete's event that comes after the chat was opened again ends only the leases
    /// from before the delete: the chat opened since keeps its lease, and its entries are saved
    /// once the erase is done.
    @Test func aLateDeleteEventKeepsAChatOpenedSince() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = World()
        let store = store(world)
        let (_, before) = await store.open(file)
        await store.write(Log(text: "before"), to: file, lease: before, revision: 1)
        world.stored = .owed("1.a")
        let (stored, since) = await store.open(file)
        #expect(stored == nil, "a chat opened after the delete read the deleted log")
        await store.write(Log(text: "since"), to: file, lease: since, revision: 1)
        let ended = await store.deleted(file, through: "1.a")
        #expect(ended == [before], "the late event ended \(ended), not only the chat from before the delete")
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(read(file) == Log(text: "since"), "the chat opened since lost its entries")
    }

    /// Job 23: the service read "owed" before the erase ran, and its event acts after the erase is
    /// done and a chat opened again: that chat's lease (given after the file went) stays.
    @Test func aLateDeleteEventAfterItsEraseEndsNothing() async throws {
        let (folder, file) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let world = World()
        let store = store(world)
        let (_, before) = await store.open(file)
        world.stored = .owed("1.a")
        await store.eraseIfOwed(file, close: world.close)
        await store.erased()
        #expect(world.closes.flatMap { $0 } == [before], "the erase did not close the chat from before the delete")
        let (_, since) = await store.open(file)
        #expect(since > 0)
        let ended = await store.deleted(file, through: "1.a")
        #expect(ended.isEmpty, "a late event ended \(ended), given after its erase")
        await store.write(Log(text: "since"), to: file, lease: since, revision: 1)
        #expect(read(file) == Log(text: "since"), "the chat opened after the erase cannot save")
    }

    /// Codex r29: the engine closes the gate and removes a signed-out account's files before the
    /// service hears of it; an open under way then gets nothing and makes no folder, and nothing
    /// opens until an account is ready again.
    @Test func anOpenUnderWayWhenTheEngineRemovesTheFilesMakesNoFolder() async throws {
        let (folder, _) = try setUp()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "PlainTeam/log.json")
        let world = World()
        let store = store(world)
        world.pauseRead = 1
        let opening = Task { await store.open(file) }
        await reach(world.gate)
        store.gate.leave(close: true)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        await world.gate.open()
        let (data, lease) = await opening.value
        #expect(data == nil && lease == 0, "an open under way when the files went got a lease")
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "an open under way made the folder again")
        let (_, closed) = await store.open(file, account: store.account)
        #expect(closed == 0, "a chat opened while no account is ready")
        store.gate.admit()
        let (_, ready) = await store.open(file, account: store.account)
        #expect(ready > 0, "a chat made once the account is ready got no lease")
    }
}

/// Holds one suspended call until the test opens it.
actor TeamEraseGate {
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

import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Review r21: removing the help log after a delete tells a failure, so the erase stays owed
/// (`MessagesService.eraseTeamHelpIfOwed`). Reviews r22 and r23: the log has one owner
/// (`TeamLogStore`) with leases, so a delete is never undone by a write, an owed or unknown
/// erase keeps the old log unread, and a chat opened during the erase keeps its new entries.
struct TeamHelpLogRemovalTests {
    private struct Log: Codable, Equatable { var text: String }
    /// The class test's entries: "chat<id>-<revision>".
    struct Entry: Codable, Equatable, Sendable { var text: String }

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-helplog-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func clean(_ folder: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    private func read(_ file: URL) -> Log? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Log.self, from: $0) }
    }

    /// A store over a test engine, with short waits.
    private func store(_ engine: FakeEngine) -> TeamLogStore {
        TeamLogStore(
            eraseState: { await engine.state() }, acknowledge: { await engine.acknowledge($0) },
            openRetries: [.milliseconds(1)], eraseRetries: [.milliseconds(1)]
        )
    }

    /// Runs the erase the engine owes to its end.
    private func eraseNow(_ store: TeamLogStore, _ file: URL) async {
        await store.eraseIfOwed(file) { _ in }
        await store.erased()
    }

    /// The removal itself: gone, or never there, is done; a folder it may not write is not.
    @Test func helpLogRemovalTellsAFailure() throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        #expect(TeamLogStore.remove(file), "a log that was never there")
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        #expect(!TeamLogStore.remove(file), "a removal that failed")
        #expect(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        #expect(TeamLogStore.remove(file))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    /// A write a chat made before the delete, arriving after it, never brings the log back; a
    /// chat opened after the erase is done writes again.
    @Test func aWriteFromBeforeADeleteIsDropped() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let engine = FakeEngine()
        let store = store(engine)
        let (_, old) = await store.open(file)
        await store.write(Log(text: "before"), to: file, lease: old)
        #expect(read(file) == Log(text: "before"))
        await engine.owe("t1")
        await eraseNow(store, file)
        #expect(await engine.truth == .none)
        await store.write(Log(text: "late"), to: file, lease: old)
        #expect(!FileManager.default.fileExists(atPath: file.path), "a write from before the delete brought the log back")
        await store.write(Log(text: "late again"), to: file, lease: old)
        #expect(!FileManager.default.fileExists(atPath: file.path), "an old lease came back after the erase")
        let (data, new) = await store.open(file)
        #expect(data == nil)
        await store.write(Log(text: "after"), to: file, lease: new)
        #expect(read(file) == Log(text: "after"))
    }

    /// While the engine owes an erase (here: its removal failed), or cannot say, the old log is
    /// neither read nor written.
    @Test func anOwedOrUnknownEraseKeepsTheOldLogUnread() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let engine = FakeEngine()
        await engine.owe("t1")
        let store = store(engine)
        let (data, lease) = await store.open(file)
        #expect(data == nil, "a chat opened while the erase is owed read the deleted log")
        await store.write(Log(text: "new"), to: file, lease: lease)
        #expect(read(file) == Log(text: "deleted chat"), "a write while the erase is owed")

        // While the engine cannot say, an open waits; one cancelled meanwhile reads nothing and
        // its lease never writes (review r25).
        await engine.setFailing(true)
        let waiting = Task { await store.open(file) }
        var spins = 0
        while await engine.reads < 3, spins < 200_000 {
            spins += 1
            await Task.yield()
        }
        #expect(await engine.reads >= 3, "an open did not wait while the engine could not say")
        waiting.cancel()
        let (unknown, never) = await waiting.value
        #expect(unknown == nil, "a chat opened while the engine cannot say read the log")
        #expect(never == 0)
        await engine.setFailing(false)
        await store.write(Log(text: "new"), to: file, lease: never)
        #expect(read(file) == Log(text: "deleted chat"), "a cancelled open's lease wrote")
    }

    /// Review r23: a chat opened while the erase is owed keeps its new entries once the erase is
    /// done, and never before.
    @Test func aChatOpenedWhileTheEraseIsOwedWritesOnceItIsDone() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        try JSONEncoder().encode(Log(text: "deleted chat")).write(to: file)
        let engine = FakeEngine()
        let store = store(engine)
        await engine.owe("t1")
        let (data, lease) = await store.open(file)
        #expect(data == nil)
        await store.write(Log(text: "too soon"), to: file, lease: lease)
        #expect(read(file) == Log(text: "deleted chat"), "a write landed while the erase was owed")
        await eraseNow(store, file)
        // Review r24: its write while the erase was owed is saved then, with no new write.
        #expect(read(file) == Log(text: "too soon"), "the chat's entries from during the erase were lost")
        await store.write(Log(text: "new chat"), to: file, lease: lease)
        #expect(read(file) == Log(text: "new chat"), "the chat opened during the erase never saves")
    }

    /// Review r26: a save while the engine cannot say waits and lands once it can, so the last
    /// exchange is never lost to a read that failed for a moment.
    @Test func aSaveWhileTheEngineCannotSayLandsOnceItCan() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let engine = FakeEngine()
        let store = store(engine)
        let (_, lease) = await store.open(file)
        await engine.failNext(3)
        await store.write(Log(text: "answer"), to: file, lease: lease, revision: 1)
        #expect(read(file) == Log(text: "answer"), "a save during an unknown read was dropped")
    }

    /// Review r27: a chat that closed while its erase was owed leaves nothing for the settle to
    /// save; a sign-out (retire) ends every lease and held write; and a write after the account's
    /// files went (the folder removed) brings nothing back.
    @Test func nothingClosedRetiredOrSignedOutIsSavedLater() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "PlainTeam/a.json")
        let engine = FakeEngine()
        let store = store(engine)
        await engine.owe("1.t")
        let (_, closed) = await store.open(file)
        await store.write(Log(text: "closed chat"), to: file, lease: closed, revision: 1)
        await store.release(file, lease: closed)
        await eraseNow(store, file)
        #expect(read(file) == nil, "a closed chat's held write was saved")

        await engine.owe("2.t")
        let (_, signedOut) = await store.open(file)
        await store.write(Log(text: "signed out"), to: file, lease: signedOut, revision: 1)
        await store.retire()
        // The same account signs in again: its erase runs.
        await eraseNow(store, file)
        #expect(read(file) == nil, "a held write was saved after a sign-out")

        let (_, live) = await store.open(file)
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        await store.write(Log(text: "after the files went"), to: file, lease: live, revision: 1)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "a write made the folder again")
    }

    /// Review r25: one chat's saves reach the owner out of order; an older one never lands after
    /// a newer one, also when it waited for the engine.
    @Test func anOlderSaveNeverLandsAfterANewerOne() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let engine = FakeEngine()
        let store = store(engine)
        let (_, lease) = await store.open(file)
        await engine.setHolding(true)
        let older = Task { await store.write(Log(text: "question"), to: file, lease: lease, revision: 1) }
        while !(await engine.isHeld) { await Task.yield() }
        await engine.setHolding(false)
        await store.write(Log(text: "question and answer"), to: file, lease: lease, revision: 2)
        await engine.releaseHeld()
        await older.value
        #expect(read(file) == Log(text: "question and answer"), "an older save overwrote a newer one")
        await store.write(Log(text: "stale"), to: file, lease: lease, revision: 1)
        #expect(read(file) == Log(text: "question and answer"))
    }

    /// An open waits while the engine cannot say, however long, and reads the log once it can:
    /// no chat starts on a lease that cannot save (review r25).
    @Test func anOpenWaitsOutAShortUnknown() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        try JSONEncoder().encode(Log(text: "kept")).write(to: file)
        let engine = FakeEngine()
        await engine.failNext(12)
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1), .milliseconds(2)])
        let (data, lease) = await store.open(file)
        #expect(data.flatMap { try? JSONDecoder().decode(Log.self, from: $0) } == Log(text: "kept"))
        await store.write(Log(text: "more"), to: file, lease: lease)
        #expect(read(file) == Log(text: "more"))
    }

    /// Seed 2124687589 of the class test: a chat made before a delete, whose open reaches the log's
    /// owner only after it, gets no lease. It held the deleted chat: what it was asked before the
    /// delete is never saved after it. A chat made after the delete opens and saves.
    @Test func aChatMadeBeforeADeleteNeverOpensAfterIt() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let engine = FakeEngine()
        let store = store(engine)
        let made = store.account
        // The delete, as the engine records it: the gate moves, then the erase is owed.
        store.gate.chatDeleted()
        await engine.owe("1.d1")
        let (data, lease) = await store.open(file, account: made)
        #expect(data == nil)
        #expect(lease == 0, "a chat made before the delete opened after it")
        await store.write(Log(text: "asked before the delete"), to: file, lease: lease, revision: 1)
        await eraseNow(store, file)
        #expect(read(file) == nil, "what was asked before the delete was saved after it")
        let (_, fresh) = await store.open(file)
        #expect(fresh > 0)
        await store.write(Log(text: "new"), to: file, lease: fresh, revision: 1)
        #expect(read(file) == Log(text: "new"))
    }

    /// Review r23: an open whose read of the engine was under way across owe, removal, the
    /// engine's acknowledgement and settle never leaves the chat unable to save.
    @Test func anOpenSuspendedAcrossTheEraseStillSaves() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let engine = FakeEngine()
        await engine.owe("t1")
        await engine.setHolding(true)
        let store = store(engine)
        let opening = Task { await store.open(file) }
        while !(await engine.isHeld) { await Task.yield() }
        await engine.setHolding(false)
        await eraseNow(store, file)
        #expect(await engine.truth == .none)
        await engine.releaseHeld()
        let (data, lease) = await opening.value
        #expect(data == nil)
        await store.write(Log(text: "saved"), to: file, lease: lease)
        #expect(read(file) == Log(text: "saved"), "a read from before the erase blocked saving")
    }

    /// The lead's class test (Codex r22 ruling, r28 single owner), on the real store: an engine
    /// whose every call waits until the test lets it go, in a random order, a read answering with
    /// the state from when it was asked. Random chat opens, writes, closes, deletes (with and
    /// without the engine's event), removals that fail, acknowledgements not stored, reads that
    /// fail, sign-outs and relaunches. Invariants: no chat ever reads what a chat deleted before it
    /// opened wrote; nothing is written for a signed-out account until it opens a chat again; and
    /// a chat opened after the last delete is never closed by an erase and keeps its entries.
    @MainActor @Test func noSuspensionOrderReadsADeletedChat() async throws {
        for run in 0..<400 {
            let seed = UInt64(0x7EA4_2800) &+ UInt64(run)
            if let failure = try await suspended(seed: seed, steps: 60) {
                Issue.record("seed \(seed): \(failure)")
                return
            }
        }
    }

    /// One random run; the first broken invariant, or nil.
    @MainActor private func suspended(seed: UInt64, steps: Int) async throws -> String? {
        let folder = try folder()
        defer { clean(folder) }
        let account = folder.appending(path: "PlainTeam", directoryHint: .isDirectory)
        let file = account.appending(path: "a.json")
        var rng = SplitMix64(seed: seed)
        let engine = SuspendingEngine()
        let removal = Removal()
        let world = ChatWorld()
        /// A relaunch stops the old process at once: a call it had under way (a queued delete event
        /// that was already past its check, an erase step) never reaches the engine or the disk
        /// again. The app has one store per process (`MessagesService.live`), so only a test keeps
        /// the old store's work running; without this it removed the file and told the engine of a
        /// newer delete in the new process's place, and the new store closed a chat opened after
        /// that delete (mac2 under load, seed 2124687697).
        func makeStore(open: Bool = true, alive: ProcessAlive) -> TeamLogStore {
            TeamLogStore(
                gate: TeamLogGate(open: open),
                eraseState: { alive.on ? await engine.state() : TeamHelpEraseState.none },
                acknowledge: { if alive.on { await engine.acknowledge($0) } },
                remover: { alive.on && removal.remove($0) },
                openRetries: [.milliseconds(1)], eraseRetries: [.milliseconds(1)]
            )
        }
        var alive = ProcessAlive()
        var store = makeStore(alive: alive)
        var storeID = 0
        var deletes: UInt64 = 0
        var trace: [String] = []
        func closer(_ id: Int) -> @MainActor @Sendable (Set<Int>) -> Void {
            { leases in world.closeByErase(leases, store: id) }
        }
        func fail(_ what: String) -> String { "\(what) (ops \(trace.joined(separator: ",")))" }
        /// Delete events not yet delivered.
        var events = 0
        /// The service on a delete's event (MessagesService.teamChatDeleted): it reads the erase the
        /// engine owes; the log's owner ends the leases from before that delete, and the service
        /// closes those chats (one made before it and still opening ends by itself); then the erase.
        func deliver() {
            let now = store, id = storeID, close = closer(storeID)
            world.queue { process in
                // The service reads the engine (it may wait), and a stopped process acts no more.
                let state = await engine.state()
                guard await world.process == process else { return }
                switch state {
                case .owed(let token):
                    let ended = await now.deleted(file, through: token)
                    await world.closeByEvent(ended, serial: TeamEraseToken.serial(token), store: id, file: file)
                case .none:
                    break
                case .unknown:
                    await now.deleted(file)
                    await world.closeAll(store: now, storeID: id, file: file)
                }
                await now.eraseIfOwed(file, close: close)
            }
        }

        for _ in 0..<steps {
            let op = rng.next() % 14
            trace.append("\(op)")
            switch op {
            case 0, 1:
                // A chat opens, if none is open on this store.
                guard world.live(store: storeID) == nil else { continue }
                world.open(store, file: file, storeID: storeID)
            case 2:
                if let chat = world.live(store: storeID) { world.write(chat, store: store, file: file) }
            case 3:
                // The person closes the chat.
                if let chat = world.live(store: storeID) { world.release(chat, store: store, file: file) }
            case 4:
                // A delete, here or on another phone: the engine owes the erase under a new token,
                // and every chat so far held the deleted chat. The engine's event reaches the
                // service now, later (chats may open and write before it, Codex r30), or never
                // (the erase then runs from the account's ready).
                deletes += 1
                // The engine moves the gate in the delete's transaction, before the erase it owes
                // can be read: a chat made before now never opens after it (seed 2124687589: one
                // did, waited on this erase like a chat made after it, and its entries came back).
                // The chats so far held the deleted chat, marked with the gate's move, before any
                // open can land on it.
                world.deleteAll()
                store.gate.chatDeleted()
                await engine.owe(TeamEraseToken.make(serial: deletes, id: "d\(deletes)"))
                switch rng.next() % 4 {
                case 0:
                    let now = store, close = closer(storeID)
                    world.queue { _ in await now.eraseIfOwed(file, close: close) }
                case 1, 2:
                    events += 1
                default:
                    deliver()
                }
            case 12, 13:
                // A delete's event that came late.
                if events > 0 {
                    events -= 1
                    deliver()
                }
            case 5, 6, 7:
                await engine.resume(rng.next())
            case 8:
                switch rng.next() % 3 {
                case 0: await engine.failNext(Int(1 + rng.next() % 3))
                case 1: removal.failNext()
                default: await engine.dropNextAck()
                }
            case 9:
                // A sign-out and a sign-in of the same account, in production's order: the engine
                // closes the gate and removes the files; later the service closes the chats, moves
                // the turn and queues the retire; the sign-in opens the gate, before or after the
                // service hears of the sign-out (Codex r29).
                // The service hears of every delete before the sign-out.
                while events > 0 {
                    events -= 1
                    deliver()
                }
                store.gate.leave(close: true)
                try? FileManager.default.removeItem(at: account)
                world.signedOut()
                let now = store, close = closer(storeID)
                let service = {
                    world.closeAll(store: now, storeID: storeID, file: file)
                    now.leave()
                    world.queue { _ in await now.retire(left: true) }
                }
                if rng.next() % 2 == 0 {
                    service()
                    now.gate.admit()
                } else {
                    now.gate.admit()
                    service()
                }
                world.queue { _ in await now.eraseIfOwed(file, close: close) }
                // The person opens Plain Team again at once, while the service's calls may still
                // wait on the engine: the chat opens after them.
                if rng.next() % 2 == 0, world.live(store: storeID) == nil { world.open(now, file: file, storeID: storeID) }
            case 10:
                // A relaunch: the old process stops, and the account's ready starts the erase.
                alive.stop()
                await store.retire()
                world.relaunched()
                events = 0
                // The engine's gate starts closed and opens before the account's first event.
                alive = ProcessAlive()
                store = makeStore(open: false, alive: alive)
                store.gate.admit()
                storeID += 1
                await store.eraseIfOwed(file, close: closer(storeID))
            default:
                await engine.resume(rng.next())
            }
            if let broken = world.failure { return fail(broken) }
            if world.mustStayGone, FileManager.default.fileExists(atPath: account.path) {
                return fail("the signed-out account's log came back")
            }
        }

        // The end: every call goes through, nothing fails, the erase finishes, and every chat's
        // calls end.
        await engine.release()
        removal.reset()
        await store.eraseIfOwed(file, close: closer(storeID))
        await store.erased()
        await world.finish()
        await store.erased()
        if let broken = world.failure { return fail(broken + " at the end") }
        if world.mustStayGone, FileManager.default.fileExists(atPath: account.path) {
            return fail("the signed-out account's log came back, at the end")
        }
        // Every chat still on screen can save (Codex r31): none was left open by a delete.
        for chat in world.chats.values where chat.store == storeID && !chat.closed {
            if !(await store.holds(file, lease: chat.lease)) {
                return fail("chat \(chat.id) is still open but cannot save (lease \(chat.lease))")
            }
        }
        for chat in world.chats.values where chat.fresh && chat.store == storeID && world.closedByErase.contains(chat.id) {
            return fail("chat \(chat.id), opened after the last delete, was closed by an erase")
        }
        if let chat = world.live(store: storeID), chat.fresh, chat.lease > 0, chat.revision > 0 {
            let saved = read(file)?.text
            if saved != "chat\(chat.id)-\(chat.revision)" {
                return fail("chat \(chat.id), opened after the last delete, lost its entries: \(saved ?? "nothing")")
            }
        }
        // A last chat opens: it reads nothing deleted.
        world.open(store, file: file, storeID: storeID)
        await world.finish()
        if let broken = world.failure { return fail(broken + " on the last open") }
        return nil
    }
}

/// The engine's record of an erase owed, as a test drives it.
private actor FakeEngine {
    private var token: String?
    private var failing = false
    private var failures = 0
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    var isHeld: Bool { !held.isEmpty }
    /// Reads so far.
    private(set) var reads = 0
    /// The record as it is, without a read failing.
    var truth: TeamHelpEraseState { token.map { .owed($0) } ?? TeamHelpEraseState.none }

    func state() async -> TeamHelpEraseState {
        reads += 1
        let now: TeamHelpEraseState
        if failing || failures > 0 {
            failures = max(0, failures - 1)
            now = .unknown
        } else if let token {
            now = .owed(token)
        } else {
            now = TeamHelpEraseState.none
        }
        if holding { await withCheckedContinuation { held.append($0) } }
        return now
    }

    func owe(_ token: String) { self.token = token }
    func acknowledge(_ token: String) { if self.token == token { self.token = nil } }
    func settle() { token = nil }
    func setFailing(_ on: Bool) { failing = on }
    /// The next `count` reads fail, then reads work again.
    func failNext(_ count: Int) { failures = count }
    func setHolding(_ on: Bool) { holding = on }
    func releaseHeld() {
        let waiting = held
        held = []
        for continuation in waiting { continuation.resume() }
    }
}

/// A small seeded generator, so a failing run can be replayed from its seed.
private struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The engine for the class test: every call waits until the test lets it go; a read answers
/// with the record as it was when asked (an answer that comes late).
private actor SuspendingEngine {
    private var token: String?
    private var failReads = 0
    private var dropAcks = 0
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var free = false

    func state() async -> TeamHelpEraseState {
        let now: TeamHelpEraseState
        if failReads > 0 {
            failReads -= 1
            now = .unknown
        } else {
            now = token.map { .owed($0) } ?? TeamHelpEraseState.none
        }
        await park()
        return now
    }

    func acknowledge(_ acknowledged: String) async {
        let drop = dropAcks > 0
        if drop { dropAcks -= 1 }
        await park()
        if !drop, token == acknowledged { token = nil }
    }

    private func park() async {
        if free { return }
        await withCheckedContinuation { parked.append($0) }
    }

    /// Lets one waiting call go, picked by `pick`.
    func resume(_ pick: UInt64) {
        guard !parked.isEmpty else { return }
        parked.remove(at: Int(pick % UInt64(parked.count))).resume()
    }

    /// Lets every call go, now and from now on, with nothing failing.
    func release() {
        free = true
        failReads = 0
        dropAcks = 0
        let waiting = parked
        parked = []
        for continuation in waiting { continuation.resume() }
    }

    func owe(_ owed: String) { token = owed }
    func failNext(_ count: Int) { failReads = count }
    func dropNextAck() { dropAcks = 1 }
}

/// Whether the class test's process still runs: a stopped one reaches neither the engine nor the
/// disk. Its store's reads say nothing is owed, so an erase still under way there ends.
private final class ProcessAlive: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true

    var on: Bool { lock.withLock { running } }
    func stop() { lock.withLock { running = false } }
}

/// The file removal for the class test: the next one may fail.
private final class Removal: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false

    func failNext() { lock.withLock { failing = true } }
    func reset() { lock.withLock { failing = false } }

    func remove(_ url: URL) -> Bool {
        let fail = lock.withLock {
            defer { failing = false }
            return failing
        }
        return fail ? false : TeamLogStore.remove(url)
    }
}

/// The help chats of the class test and what each may read.
@MainActor private final class ChatWorld {
    struct Chat {
        let id: Int
        let store: Int
        var lease = 0
        var revision = 0
        var closed = false
        /// Opened after the last delete, sign-out and relaunch.
        var fresh = true
        /// Deletes made before it opened.
        var seen = 0
    }

    private(set) var chats: [Int: Chat] = [:]
    private var nextID = 0
    /// Chats whose entries were deleted.
    private var deleted: Set<Int> = []
    private(set) var closedByErase: Set<Int> = []
    private(set) var failure: String?
    /// Signed out, and no chat opened since: the account's folder must stay gone.
    private(set) var mustStayGone = false
    private var tasks: [Task<Void, Never>] = []
    /// The service's calls on the store, in order (`MessagesService.inTeamLog`). A call may wait
    /// on the engine, so later calls wait too.
    private(set) var queued: Task<Void, Never>?
    /// Moves when the process stops: its queued calls never run.
    private(set) var process = 0

    func queue(_ op: @escaping @Sendable (_ process: Int) async -> Void) {
        let previous = queued
        let mine = process
        let next = Task {
            await previous?.value
            guard self.process == mine else { return }
            await op(mine)
        }
        queued = next
        tasks.append(next)
    }

    func live(store: Int) -> Chat? {
        chats.values.first { $0.store == store && !$0.closed }
    }

    func open(_ store: TeamLogStore, file: URL, storeID: Int) {
        // A chat opened after the sign-out may make the account's folder again. Cleared here, when
        // the open starts, not when its answer reaches this actor: an open that made the folder
        // has not told us yet. An open from before the sign-out never gets a lease
        // (TeamLogEraseTests.aSignOutStopsTheEraseAndAnOpenUnderWay).
        mustStayGone = false
        nextID += 1
        let id = nextID
        chats[id] = Chat(id: id, store: storeID, seen: commits)
        let gone = deleted
        // As TeamChat does: the account's turn and the service's queue are taken when the chat is
        // made; the open runs in its own task after that queue, and may reach the store after a
        // later sign-out (job 20, Codex r29).
        let account = store.account
        let after = queued
        tasks.append(Task {
            await after?.value
            let (data, lease) = await store.open(file, account: account)
            self.opened(id, data: data, lease: lease, gone: gone)
        })
    }

    private func opened(_ id: Int, data: Data?, lease: Int, gone: Set<Int>) {
        guard var chat = chats[id] else { return }
        chat.lease = lease
        // An open refused (the account left, or a delete came after the chat was made): the chat
        // ends by itself, as TeamChat does. A chat made after the last delete, sign-out and
        // relaunch is never refused.
        if lease == 0 {
            if chat.fresh, !chat.closed { failure = "chat \(id), made after the last delete, was refused" }
            chat.closed = true
        }
        chats[id] = chat
        guard let data else { return }
        guard let text = try? JSONDecoder().decode(TeamHelpLogRemovalTests.Entry.self, from: data).text,
              let writer = Int(text.dropFirst(4).split(separator: "-").first ?? "")
        else {
            failure = "chat \(id) read something unknown"
            return
        }
        if gone.contains(writer) { failure = "chat \(id) read deleted chat \(writer)" }
    }

    func write(_ chat: Chat, store: TeamLogStore, file: URL) {
        guard chat.lease > 0 else { return }
        let revision = chat.revision + 1
        chats[chat.id]?.revision = revision
        let entry = TeamHelpLogRemovalTests.Entry(text: "chat\(chat.id)-\(revision)")
        tasks.append(Task { await store.write(entry, to: file, lease: chat.lease, revision: revision) })
    }

    func release(_ chat: Chat, store: TeamLogStore, file: URL) {
        chats[chat.id]?.closed = true
        let lease = chat.lease
        tasks.append(Task { await store.release(file, lease: lease) })
    }

    /// Deletes made so far.
    private var commits = 0

    /// A delete's event closes the chats holding these leases. A chat made after that delete is
    /// never closed by it (Codex r30), also while it is still opening.
    func closeByEvent(_ leases: Set<Int>, serial: UInt64, store: Int, file: URL) {
        for chat in chats.values where chat.store == store && !chat.closed && leases.contains(chat.lease) {
            if UInt64(chat.seen) >= serial {
                failure = "chat \(chat.id), opened after delete \(serial), was closed by its event"
            }
            chats[chat.id]?.closed = true
        }
    }

    /// A delete: every chat so far held the deleted chat.
    func deleteAll() {
        commits += 1
        deleted.formUnion(chats.keys)
        for id in chats.keys { chats[id]?.fresh = false }
    }

    /// The service closes every chat on screen (a delete's event, a sign-out).
    func closeAll(store: TeamLogStore, storeID: Int, file: URL) {
        for chat in chats.values where chat.store == storeID && !chat.closed { release(chat, store: store, file: file) }
    }

    /// An erase step closes the chats holding these leases.
    func closeByErase(_ leases: Set<Int>, store: Int) {
        for chat in chats.values where chat.store == store && !chat.closed && leases.contains(chat.lease) {
            chats[chat.id]?.closed = true
            closedByErase.insert(chat.id)
        }
    }

    func signedOut() {
        mustStayGone = true
        for id in chats.keys { chats[id]?.fresh = false }
    }

    /// The old process is gone with its chats and its queued calls.
    func relaunched() {
        process += 1
        queued = nil
        for id in chats.keys {
            chats[id]?.closed = true
            chats[id]?.fresh = false
        }
    }

    /// Waits for every chat's calls.
    func finish() async {
        while !tasks.isEmpty {
            let waiting = tasks
            tasks = []
            for task in waiting { await task.value }
        }
    }
}

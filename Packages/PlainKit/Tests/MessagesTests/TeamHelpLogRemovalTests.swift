import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Removing the help log after a delete tells a failure, so the erase stays owed. The log has one
/// owner (`TeamLogStore`) with leases: a write never undoes a delete, an owed or unknown erase
/// keeps the old log unread, and a chat opened during the erase keeps its new entries.
struct TeamHelpLogRemovalTests {
    private struct Log: Codable, Equatable { var text: String }
    /// "chat<id>-<revision>".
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

    private func store(_ engine: FakeEngine) -> TeamLogStore {
        TeamLogStore(
            eraseState: { await engine.state() }, acknowledge: { await engine.acknowledge($0) },
            openRetries: [.milliseconds(1)], eraseRetries: [.milliseconds(1)]
        )
    }

    private func eraseNow(_ store: TeamLogStore, _ file: URL) async {
        await store.eraseIfOwed(file) { _ in }
        await store.erased()
    }

    /// Gone, or never there, is done; a folder it may not write is not.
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

    /// A write that arrives after the delete. A chat opened once the erase is done writes again.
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

        // While the engine cannot say, an open waits; one cancelled meanwhile reads nothing and its
        // lease never writes.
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
        // Its write while the erase was owed is saved then, with no new write.
        #expect(read(file) == Log(text: "too soon"), "the chat's entries from during the erase were lost")
        await store.write(Log(text: "new chat"), to: file, lease: lease)
        #expect(read(file) == Log(text: "new chat"), "the chat opened during the erase never saves")
    }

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

    /// A chat that closed while its erase was owed leaves nothing for the settle to save; a
    /// sign-out (retire) ends every lease and held write; a write after the account's files went
    /// brings nothing back.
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
        await eraseNow(store, file)
        #expect(read(file) == nil, "a held write was saved after a sign-out")

        let (_, live) = await store.open(file)
        try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        await store.write(Log(text: "after the files went"), to: file, lease: live, revision: 1)
        #expect(!FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "a write made the folder again")
    }

    /// One chat's saves reach the owner out of order, also when the older one waited for the
    /// engine.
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

    /// However long: no chat starts on a lease that cannot save.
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

    /// Its open reaches the log's owner only after the delete, so it gets no lease: what it held
    /// from before the delete is never saved after it.
    @Test func aChatMadeBeforeADeleteNeverOpensAfterIt() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let engine = FakeEngine()
        let store = store(engine)
        let made = store.account
        // As the engine records it: the gate moves, then the erase is owed.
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

    /// The open's read of the engine is under way across owe, removal, acknowledgement and settle.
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

    /// The real store over an engine whose every call waits until the test lets it go, in a random
    /// order, a read answering with the state from when it was asked. The steps are random: opens,
    /// writes, closes, deletes, failures, sign-outs and relaunches. No chat ever reads what a chat
    /// deleted before it opened wrote. Nothing is written for a signed-out account until it opens a
    /// chat again. A chat opened after the last delete is never closed by an erase and keeps its
    /// entries.
    @MainActor @Test func noSuspensionOrderReadsADeletedChat() async throws {
        for run in 0..<400 {
            let seed = UInt64(0x7EA4_2800) &+ UInt64(run)
            if let failure = try await suspended(seed: seed, steps: 60) {
                Issue.record("seed \(seed): \(failure)")
                return
            }
        }
    }

    /// The first broken invariant, or nil.
    @MainActor private func suspended(seed: UInt64, steps: Int) async throws -> String? {
        let folder = try folder()
        defer { clean(folder) }
        let account = folder.appending(path: "PlainTeam", directoryHint: .isDirectory)
        let file = account.appending(path: "a.json")
        var rng = SplitMix64(seed: seed)
        let engine = SuspendingEngine()
        let removal = Removal()
        let world = ChatWorld()
        /// A relaunch stops the old process at once: a call it had under way never reaches the
        /// engine or the disk again. The app has one store per process (`MessagesService.live`), so
        /// only a test keeps the old store's work running, and it could remove the file in the new
        /// process's place.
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
        var events = 0
        /// The service on a delete's event (MessagesService.teamChatDeleted): it reads the erase
        /// the engine owes; the log's owner ends the leases from before that delete, and the
        /// service closes those chats; then the erase.
        func deliver() {
            let now = store, id = storeID, close = closer(storeID)
            world.queue { process in
                // The read may wait, and a stopped process acts no more.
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
                guard world.live(store: storeID) == nil else { continue }
                world.open(store, file: file, storeID: storeID)
            case 2:
                if let chat = world.live(store: storeID) { world.write(chat, store: store, file: file) }
            case 3:
                if let chat = world.live(store: storeID) { world.release(chat, store: store, file: file) }
            case 4:
                // A delete, here or on another phone: the engine owes the erase under a new token.
                // Its event reaches the service now, later (chats may open and write before it), or
                // never (the erase then runs from the account's ready).
                deletes += 1
                // The engine moves the gate in the delete's transaction, before the erase it owes
                // can be read, so a chat made before now never opens after it. The chats so far are
                // marked with the gate's move, before any open can land on it.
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
                // the turn and queues the retire. The sign-in opens the gate before or after the
                // service hears of the sign-out. The service hears of every delete before the
                // sign-out.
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
                // The person opens Plain Team again at once: the chat opens after the service's
                // calls, which may still wait on the engine.
                if rng.next() % 2 == 0, world.live(store: storeID) == nil { world.open(now, file: file, storeID: storeID) }
            case 10:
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
        world.open(store, file: file, storeID: storeID)
        await world.finish()
        if let broken = world.failure { return fail(broken + " on the last open") }
        return nil
    }
}

private actor FakeEngine {
    private var token: String?
    private var failing = false
    private var failures = 0
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []

    var isHeld: Bool { !held.isEmpty }
    private(set) var reads = 0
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
    func failNext(_ count: Int) { failures = count }
    func setHolding(_ on: Bool) { holding = on }
    func releaseHeld() {
        let waiting = held
        held = []
        for continuation in waiting { continuation.resume() }
    }
}

/// Seeded, so a failing run can be replayed.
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

/// Every call waits until the test lets it go; a read answers with the record as it was when asked.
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

    func resume(_ pick: UInt64) {
        guard !parked.isEmpty else { return }
        parked.remove(at: Int(pick % UInt64(parked.count))).resume()
    }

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

@MainActor private final class ChatWorld {
    struct Chat {
        let id: Int
        let store: Int
        var lease = 0
        var revision = 0
        var closed = false
        var fresh = true
        var seen = 0
    }

    private(set) var chats: [Int: Chat] = [:]
    private var nextID = 0
    private var deleted: Set<Int> = []
    private(set) var closedByErase: Set<Int> = []
    private(set) var failure: String?
    private(set) var mustStayGone = false
    private var tasks: [Task<Void, Never>] = []
    /// The service's calls on the store, in order (`MessagesService.inTeamLog`). A call may wait on
    /// the engine, so later calls wait too.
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
        // A chat opened after the sign-out may make the account's folder again. Cleared when the
        // open starts, not when its answer reaches this actor: the open may have made the folder
        // already. An open from before the sign-out never gets a lease.
        mustStayGone = false
        nextID += 1
        let id = nextID
        chats[id] = Chat(id: id, store: storeID, seen: commits)
        let gone = deleted
        // As TeamChat does: the account's turn and the service's queue are taken when the chat is
        // made; the open runs in its own task after that queue, and may reach the store after a
        // later sign-out.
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

    private var commits = 0

    /// A delete's event closes the chats holding these leases, never one made after that delete,
    /// also while it is still opening.
    func closeByEvent(_ leases: Set<Int>, serial: UInt64, store: Int, file: URL) {
        for chat in chats.values where chat.store == store && !chat.closed && leases.contains(chat.lease) {
            if UInt64(chat.seen) >= serial {
                failure = "chat \(chat.id), opened after delete \(serial), was closed by its event"
            }
            chats[chat.id]?.closed = true
        }
    }

    /// Every chat so far held the deleted chat.
    func deleteAll() {
        commits += 1
        deleted.formUnion(chats.keys)
        for id in chats.keys { chats[id]?.fresh = false }
    }

    /// A delete's event or a sign-out.
    func closeAll(store: TeamLogStore, storeID: Int, file: URL) {
        for chat in chats.values where chat.store == storeID && !chat.closed { release(chat, store: store, file: file) }
    }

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

    func relaunched() {
        process += 1
        queued = nil
        for id in chats.keys {
            chats[id]?.closed = true
            chats[id]?.fresh = false
        }
    }

    func finish() async {
        while !tasks.isEmpty {
            let waiting = tasks
            tasks = []
            for task in waiting { await task.value }
        }
    }
}

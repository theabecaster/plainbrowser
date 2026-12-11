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
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
        let (_, old) = await store.open(file)
        await store.write(Log(text: "before"), to: file, lease: old)
        #expect(read(file) == Log(text: "before"))
        await engine.owe("t1")
        await store.owe(file, token: "t1")
        #expect(await store.removeOwed(file))
        await store.write(Log(text: "late"), to: file, lease: old)
        #expect(!FileManager.default.fileExists(atPath: file.path), "a write from before the delete brought the log back")
        await engine.settle()
        await store.settle(file, token: "t1")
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
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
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
        let engine = FakeEngine()
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
        await engine.owe("t1")
        await store.owe(file, token: "t1")
        let (data, lease) = await store.open(file)
        #expect(data == nil)
        #expect(await store.removeOwed(file))
        await store.write(Log(text: "too soon"), to: file, lease: lease)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await engine.settle()
        await store.settle(file, token: "t1")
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
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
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
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
        await engine.owe("1.t")
        let (_, closed) = await store.open(file)
        await store.write(Log(text: "closed chat"), to: file, lease: closed, revision: 1)
        await store.release(file, lease: closed)
        await engine.acknowledge("1.t")
        await store.settle(file, token: "1.t")
        #expect(read(file) == nil, "a closed chat's held write was saved")

        await engine.owe("2.t")
        let (_, signedOut) = await store.open(file)
        await store.write(Log(text: "signed out"), to: file, lease: signedOut, revision: 1)
        await store.retire()
        await engine.acknowledge("2.t")
        await store.settle(file, token: "2.t")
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
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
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

    /// Review r23: an open whose read of the engine was under way across owe, removal, the
    /// engine's acknowledgement and settle never leaves the chat unable to save.
    @Test func anOpenSuspendedAcrossTheEraseStillSaves() async throws {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        let engine = FakeEngine()
        await engine.owe("t1")
        await engine.setHolding(true)
        let store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
        let opening = Task { await store.open(file) }
        while !(await engine.isHeld) { await Task.yield() }
        await store.owe(file, token: "t1")
        #expect(await store.removeOwed(file))
        await engine.settle()
        await store.settle(file, token: "t1")
        await engine.setHolding(false)
        await engine.releaseHeld()
        let (data, lease) = await opening.value
        #expect(data == nil)
        await store.write(Log(text: "saved"), to: file, lease: lease)
        #expect(read(file) == Log(text: "saved"), "a read from before the erase blocked saving")
    }

    /// The lead's class test (Codex r22 ruling): random interleavings of chat opens, writes made
    /// now or later, closes, deletes with the service's erase (owe, close, remove that may fail,
    /// acknowledge, settle, sometimes spread over several steps), relaunches and engine reads that
    /// fail. Each write names its chat; chats opened before a delete hold deleted entries.
    /// Invariant at every open: nothing of a deleted chat is ever read, and nothing at all while
    /// an erase is owed or the engine cannot say.
    @Test func noInterleavingReadsADeletedLog() async throws {
        for run in 0..<300 {
            let seed = UInt64(0x7EA4_0001) &+ UInt64(run)
            if let failure = try await interleaving(seed: seed, steps: 40) {
                Issue.record("seed \(seed): \(failure)")
                return
            }
        }
    }

    private enum Phase: Equatable { case idle, start, clear(String), remove(String), ack(String), settle(String) }

    /// One random run; the first broken invariant, or nil.
    private func interleaving(seed: UInt64, steps: Int) async throws -> String? {
        let folder = try folder()
        defer { clean(folder) }
        let file = folder.appending(path: "a.json")
        var rng = SplitMix64(seed: seed)
        let engine = FakeEngine()
        var store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
        var nextChat = 0
        var live: (id: Int, lease: Int)?
        var opened: Set<Int> = []
        var deleted: Set<Int> = []
        var delayed: [(id: Int, lease: Int)] = []
        var phase = Phase.idle
        var again = false
        var closedToken: String?
        var deletes: UInt64 = 0
        var trace: [String] = []

        func check(_ data: Data?) async -> String? {
            let state = await engine.truth
            if state != .none, data != nil { return "read \(String(decoding: data!, as: UTF8.self)) while \(state)" }
            if let log = data.flatMap({ try? JSONDecoder().decode(Log.self, from: $0) }),
               let id = Int(log.text.dropFirst(4)), deleted.contains(id) {
                return "read deleted chat \(id)"
            }
            return nil
        }

        // The service's erase, one step at a time (`MessagesService.eraseOwedTeamHelp`).
        func step(fail: Bool) async throws {
            switch phase {
            case .idle:
                if again { again = false; phase = .start }
            case .start:
                if case .owed(let token) = await engine.state() {
                    await store.owe(file, token: token)
                    // The chats close once per delete (`TeamEraseSequence`, review r25).
                    phase = closedToken == token ? .remove(token) : .clear(token)
                    closedToken = token
                } else {
                    phase = .idle
                }
            case .clear(let token):
                if let chat = live { await store.release(file, lease: chat.lease) }
                live = nil
                phase = .remove(token)
            case .remove(let token):
                if fail { try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path) }
                let removed = await store.removeOwed(file)
                if fail { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
                phase = removed ? .ack(token) : .idle
            case .ack(let token):
                // An acknowledgement may not be stored (review r25): the erase stays owed.
                if !fail { await engine.acknowledge(token) }
                phase = .settle(token)
            case .settle(let token):
                if await engine.state() == .none {
                    await store.settle(file, token: token)
                } else {
                    again = true
                }
                phase = .idle
            }
        }

        for _ in 0..<steps {
            let op = rng.next() % 10
            trace.append("\(op)")
            switch op {
            case 0, 1:
                guard live == nil else { continue }
                let (data, lease) = await store.open(file)
                if let broken = await check(data) { return broken + " (ops \(trace.joined(separator: ",")))" }
                nextChat += 1
                live = (nextChat, lease)
                opened.insert(nextChat)
            case 2:
                if let chat = live { await store.write(Log(text: "chat\(chat.id)"), to: file, lease: chat.lease) }
            case 3:
                if let chat = live { delayed.append(chat) }
            case 4:
                guard !delayed.isEmpty else { continue }
                let write = delayed.remove(at: Int(rng.next() % UInt64(delayed.count)))
                await store.write(Log(text: "chat\(write.id)"), to: file, lease: write.lease)
            case 5:
                if let chat = live { await store.release(file, lease: chat.lease) }
                live = nil
            case 6:
                // A delete, here or on another phone: the engine owes the erase under a new token
                // and emits its event; the service revokes every lease and closes the chats (r24).
                // Tokens count up, as the engine's do (`TeamEraseToken`, r27).
                deletes += 1
                await engine.owe(TeamEraseToken.make(serial: deletes, id: UUID().uuidString))
                deleted.formUnion(opened)
                if rng.next() % 4 != 0 {
                    await store.revoke(file)
                    if let chat = live { await store.release(file, lease: chat.lease) }
                    live = nil
                }
                again = true
            case 7:
                try await step(fail: rng.next() % 3 == 0)
            case 8:
                // A relaunch: a new owner, nothing of the old process; the account's ready tries the erase.
                store = TeamLogStore(eraseState: { await engine.state() }, openRetries: [.milliseconds(1)])
                live = nil
                delayed = []
                phase = .idle
                closedToken = nil
                again = true
            default:
                // The store cannot be read for the next few reads (an open waits them out).
                await engine.failNext(Int(rng.next() % 4))
            }
        }
        // The end: the engine reads again, the service finishes, and a new chat opens.
        await engine.failNext(0)
        again = true
        for _ in 0..<20 { try await step(fail: false) }
        let (data, _) = await store.open(file)
        if let broken = await check(data) { return broken + " at the end (ops \(trace.joined(separator: ",")))" }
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

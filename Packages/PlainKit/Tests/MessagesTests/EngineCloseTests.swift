import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Every task the Messages engine starts has one owner (`EngineTasks`), and `close` ends them in
/// a fixed order: closed (nothing new starts), every task cancelled, then a wait until none is
/// left. Review rounds 1 to 10 of fix-accept-proof-waits each found one more task that a barrier
/// listing tasks by name missed; these tests hold one task of every kind at once and check that
/// close returns only after the last of them ended, and that Sign Out lets the store go only
/// then.
@Suite(.serialized, .timeLimit(.minutes(3))) struct EngineCloseTests {
    let server = FakeServer()
    static let base = URL(string: "https://fake.invalid")!
    private let media = MediaTests()

    /// Holds `publishAll`'s rounds before their read until opened, whatever a cancel says: a
    /// piece of work that does not end when it is cancelled.
    private actor PumpGate {
        private var open = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var entered = 0

        func pass() async {
            entered += 1
            if open { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func release() {
            open = true
            for c in waiting { c.resume() }
            waiting = []
        }
    }

    /// Ana with one task of every kind under way: the stream and the outbox (loops); a photo
    /// whose upload failed and waits for its retry (a wake); a settings sync held by the server
    /// (one-shot work); a photo's upload held by the server (a transfer); a publish round held
    /// before its read (the pump).
    private func everyKindUnderWay(in directory: URL? = nil) async throws -> (ana: TestDevice, ben: TestDevice, gate: PumpGate, picks: MediaTests.Picks) {
        // Sign Out's wait for the held round is not cut at its 2 s bound here: the test that
        // cuts it is `signOutLetsAStuckTaskGoAtItsBound`.
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: directory, signOutTaskWait: 600)
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        try await eventually("connected") { await ana.probe.connection == .connected }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let conversation = try await ana.engine.openConversation(withAccount: friend.id)
        let picks = MediaTests.Picks()
        let tasks = ana.engine.tasks
        // A wake: a message's bundle is refused, and the outbox waits for its next try on the
        // retry ladder (seconds, then longer).
        await server.holdBundles(of: "ana", true)
        _ = await ana.send("hello", in: conversation)
        try await eventually("the outbox waits for a retry") { tasks.running[.wake, default: 0] > 0 }
        // A transfer: a photo's upload waits on the server.
        await server.hold("/v1/attachments", of: "ana")
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: ana, in: conversation)
        try await eventually("an upload waits on the server") { await server.waitingCount("/v1/attachments") > 0 }
        // One-shot work: an activation's settings sync waits on the server.
        await server.hold("/v1/account/settings", of: "ana")
        await ana.engine.setActive(true)
        try await eventually("a settings sync waits on the server") { await server.waitingCount("/v1/account/settings") > 0 }
        // A caller's request (`OwnedMessagesEngine`, as the app makes it): its server holds it.
        await server.hold("/v1/invites", of: "ana")
        let owned = OwnedMessagesEngine(engine: ana.engine)
        Task { _ = try? await owned.invites() }
        try await eventually("a request waits on the server") { await server.waitingCount("/v1/invites") > 0 }
        // The pump: a round waits before its read, and does not end when it is cancelled.
        let gate = PumpGate()
        await ana.engine.setPublishHook { stage in
            if stage == .beforeRead { await gate.pass() }
            return true
        }
        Task { await ana.engine.publishAll() }
        try await eventually("a publish round is held") { await gate.entered > 0 }
        do {
            try await eventually("one task of every kind") { Set(tasks.running.keys) == Set(EngineTasks.Kind.allCases) }
        } catch {
            Issue.record("running: \(tasks.running)")
            throw error
        }
        return (ana, ben, gate, picks)
    }

    @Test func closeReturnsOnlyAfterEveryKindOfWorkEnded() async throws {
        let (ana, ben, gate, picks) = try await everyKindUnderWay()
        _ = picks
        let tasks = ana.engine.tasks
        let closed = Flag()
        Task {
            await ana.engine.close()
            closed.set()
        }
        // Closed and cancelled: the loops, the wake, the work and the transfer ended (the server's
        // holds let their requests go as cancelled); the held round does not end by a cancel.
        try await eventually("everything but the held round ended") { tasks.isClosed && tasks.running == [.pump: 1] }
        #expect(await server.waitingCount("/v1/attachments") == 0)
        #expect(await server.waitingCount("/v1/account/settings") == 0)
        #expect(await server.waitingCount("/v1/invites") == 0)
        #expect(!closed.isSet, "close returned while a publish round was still under way")
        await gate.release()
        try await eventually("close returned") { closed.isSet }
        #expect(tasks.running.isEmpty)
        #expect(await ana.engine.streamTask == nil)
        #expect(await ana.engine.outboxTask == nil)
        #expect(await ana.engine.uploadTasks.isEmpty)
        #expect(await ana.engine.publishPump == nil)
        // Closed, nothing starts: a publish, a kick of the transfers, an activation.
        await ana.engine.publishAll()
        await ana.engine.kickTransfers()
        await ana.engine.setActive(true)
        #expect(tasks.running.isEmpty)
        #expect(await ana.engine.streamTask == nil)
        await server.release("/v1/attachments")
        await server.release("/v1/account/settings")
        await server.release("/v1/invites")
        #expect(await ana.shutDown())
        #expect(await ben.shutDown())
    }

    /// Sign Out erases only once every task the engine started has ended: while a publish round
    /// is held, the store and its file are still there; once it ends, Sign Out closes the store,
    /// removes its file and returns, and the next session's work starts again (its leaving task).
    @Test func signOutLetsTheStoreGoOnlyAfterEveryTaskEnded() async throws {
        let folder = StoreFolder("plain-engine-close")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try await folder.run { try await signOutWaits(folder) }
    }

    private func signOutWaits(_ folder: StoreFolder) async throws {
        let (ana, ben, gate, picks) = try await everyKindUnderWay(in: folder.url)
        _ = folder.add(ana)
        // The session's store, in its own folder (`MessagesEngine.storeFolder`).
        let file = try #require(await ana.engine.storeFolder).appending(path: "messages.sqlite")
        _ = picks
        let tasks = ana.engine.tasks
        #expect(FileManager.default.fileExists(atPath: file.path))
        let signedOut = Flag()
        Task {
            await ana.engine.signOut()
            signedOut.set()
        }
        // The screen is signed out at the tap, before anything waits.
        try await eventually("signed out on screen") { await ana.probe.account == .signedOut }
        // The flush before the erase waits for at most `messagesSignOutFlushWait`; then the close.
        try await eventually("everything but the held round ended", seconds: 30) { tasks.isClosed && tasks.running == [.pump: 1] }
        #expect(!signedOut.isSet, "Sign Out returned while a publish round was still under way")
        #expect(await ana.engine.store != nil)
        #expect(FileManager.default.fileExists(atPath: file.path), "the store's file went while a task could still use it")
        await gate.release()
        try await eventually("Sign Out returned") { signedOut.isSet }
        #expect(await ana.engine.store == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(!tasks.isClosed)
        await ana.engine.leavingTask?.value
        await server.release("/v1/attachments")
        await server.release("/v1/account/settings")
        await server.release("/v1/invites")
        #expect(await ana.shutDown())
        #expect(await ben.shutDown())
    }

    /// The owner itself, one task of every kind that does not end when it is cancelled: close
    /// returns only after the last of them ended, whichever order they end in, even when its own
    /// caller is cancelled meanwhile.
    @Test func closeWaitsForEveryKindThatIgnoresItsCancel() async throws {
        let d = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let engine = d.engine, tasks = engine.tasks
        let log = Log()
        var gates: [EngineTasks.Kind: PumpGate] = [:]
        for kind in EngineTasks.Kind.allCases {
            let gate = PumpGate()
            gates[kind] = gate
            let started = await engine.spawn(kind) { _ in
                await gate.pass()
                await log.add("ended \(kind.rawValue)")
            }
            #expect(started != nil)
        }
        try await eventually("every kind under way") { Set(tasks.running.keys) == Set(EngineTasks.Kind.allCases) }
        let closing = Task {
            await engine.close()
            await log.add("closed")
        }
        try await eventually("closed to new tasks") { tasks.isClosed }
        // A cancel of whoever waits in close does not end the wait.
        closing.cancel()
        // Refused once closed: it never starts.
        #expect(await engine.spawn(.work) { _ in await log.add("started after close") } == nil)
        for kind in EngineTasks.Kind.allCases.reversed() {
            #expect(!(await log.all.contains("closed")), "close returned while a task of kind \(kind.rawValue) still ran")
            await gates[kind]?.release()
            try await eventually("\(kind.rawValue) ended") { tasks.running[kind] == nil }
        }
        try await eventually("close returned") { await log.all.contains("closed") }
        #expect(await log.all.last == "closed")
        #expect(!(await log.all.contains("started after close")))
        #expect(tasks.running.isEmpty)
        #expect(await d.shutDown())
    }

    /// Sign Out with a task that ignores its cancel (owner, 2026-12-11): the screen is signed out
    /// at the tap; the erase comes at the 2 s bound (`messagesSignOutTaskWait`) with the task
    /// still running; the task then finds no store, writes nothing of the old account and can
    /// start nothing.
    @Test func signOutLetsAStuckTaskGoAtItsBound() async throws {
        let folder = StoreFolder("plain-engine-close")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try await folder.run { try await stuckTaskAtSignOut(folder) }
    }

    private func stuckTaskAtSignOut(_ folder: StoreFolder) async throws {
        let ana = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: folder.url))
        try await ana.signUp(name: "ana", handle: "ana")
        let file = try #require(await ana.engine.storeFolder).appending(path: "messages.sqlite")
        await ana.engine.setActive(true)
        try await eventually("connected") { await ana.probe.connection == .connected }
        let engine = ana.engine
        let gate = PumpGate(), log = Log()
        let stuck = await engine.spawn(.work) { engine in
            await gate.pass()
            let store = engine.store
            await log.add(store == nil ? "no store" : "a store")
            let wrote = await store?.attempt("test.stuckTask") { db -> Void in
                try db.execute(sql: "UPDATE account SET read_receipts = 0 WHERE id = 1")
            } != nil
            await log.add(wrote ? "wrote" : "wrote nothing")
            await log.add(engine.spawn { _ in } == nil ? "started nothing" : "started a task")
        }
        #expect(stuck != nil)
        let start = ContinuousClock.now
        let signedOut = Flag()
        Task {
            await engine.signOut()
            signedOut.set()
        }
        try await eventually("signed out on screen") { await ana.probe.account == .signedOut }
        #expect(await ana.probe.conversations.isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.path), "erased before the wait for the stuck task")
        #expect(!signedOut.isSet)
        try await eventually("Sign Out returned at its bound", seconds: 30) { signedOut.isSet }
        #expect(start.duration(to: .now) >= .seconds(FixedChoices.messagesSignOutTaskWait))
        #expect(await engine.store == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        await gate.release()
        await stuck?.value
        #expect(await log.all == ["no store", "wrote nothing", "started nothing"])
    }

    /// At the tap of Sign Out the extensions see it too: the shared session file says signed out
    /// and the snapshot they list from is gone, while the flush behind the screen still runs.
    @Test func theExtensionsSeeTheSignOutAtTheTap() async throws {
        let shared = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: shared.root) }
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", shared: shared)
        try await ana.signUp(name: "ana", handle: "ana")
        await ana.engine.setActive(true)
        try await eventually("the snapshot is written") { FileManager.default.fileExists(atPath: shared.trustSnapshot.path) }
        #expect(MessagesSessionFile.read(shared.session)?.signedIn == true)
        // The flush behind the screen waits on the server (for at most `messagesSignOutFlushWait`).
        await server.hold("/v1/account/settings", of: "ana")
        try await ana.engine.setReadReceipts(false)
        let signedOut = Flag()
        let engine = ana.engine
        Task {
            await engine.signOut()
            signedOut.set()
        }
        try await eventually("signed out on screen") { await ana.probe.account == .signedOut }
        #expect(MessagesSessionFile.read(shared.session)?.signedIn == false)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        #expect(!signedOut.isSet, "the flush did not wait: the check above proves nothing")
        await server.release("/v1/account/settings")
        try await eventually("Sign Out ended") { signedOut.isSet }
        #expect(MessagesSessionFile.read(shared.session)?.signedIn == false)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        #expect(await ana.shutDown())
    }

    private actor Log {
        private(set) var all: [String] = []
        func add(_ line: String) { all.append(line) }
    }
}

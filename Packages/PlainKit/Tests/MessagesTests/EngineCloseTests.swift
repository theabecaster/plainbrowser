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
    private func everyKindUnderWay() async throws -> (ana: TestDevice, ben: TestDevice, gate: PumpGate, picks: MediaTests.Picks) {
        let ana = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        let ben = await TestDevice.make(transport: server, baseURL: Self.base, secret: "x")
        try await ana.signUp(name: "ana", handle: "ana")
        try await ben.signUp(name: "ben", handle: "ben")
        await ana.engine.setActive(true)
        try await eventually("connected") { await ana.probe.connection == .connected }
        let friend = try await ana.engine.lookUp(handle: "ben")
        let conversation = try await ana.engine.openConversation(withAccount: friend.id)
        let picks = MediaTests.Picks()
        let tasks = ana.engine.tasks
        // A wake: the first photo's upload fails, and its retry waits on the ladder (seconds).
        await server.fail("PUT /bucket/", times: 1000)
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: ana, in: conversation)
        try await eventually("a transfer's retry waits") { tasks.running[.wake, default: 0] > 0 }
        // A transfer: the second photo's upload waits on the server.
        await server.hold("/v1/attachments", of: "ana")
        _ = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: ana, in: conversation)
        try await eventually("an upload waits on the server") { await server.waitingCount("/v1/attachments") > 0 }
        // One-shot work: an activation's settings sync waits on the server.
        await server.hold("/v1/account/settings", of: "ana")
        await ana.engine.setActive(true)
        try await eventually("a settings sync waits on the server") { await server.waitingCount("/v1/account/settings") > 0 }
        // The pump: a round waits before its read, and does not end when it is cancelled.
        let gate = PumpGate()
        await ana.engine.setPublishHook { stage in
            if stage == .beforeRead { await gate.pass() }
            return true
        }
        Task { await ana.engine.publishAll() }
        try await eventually("a publish round is held") { await gate.entered > 0 }
        try await eventually("one task of every kind") { Set(tasks.running.keys) == Set(EngineTasks.Kind.allCases) }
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
        #expect(await ana.shutDown())
        #expect(await ben.shutDown())
    }

    /// Sign Out erases only once every task the engine started has ended: while a publish round
    /// is held, the store is still there; once it ends, Sign Out erases and returns, and the next
    /// session's work starts again (its leaving task).
    @Test func signOutLetsTheStoreGoOnlyAfterEveryTaskEnded() async throws {
        let (ana, ben, gate, picks) = try await everyKindUnderWay()
        _ = picks
        let tasks = ana.engine.tasks
        let signedOut = Flag()
        Task {
            await ana.engine.signOut()
            signedOut.set()
        }
        // The flush before the erase waits for at most `messagesSignOutFlushWait`; then the close.
        try await eventually("everything but the held round ended", seconds: 30) { tasks.isClosed && tasks.running == [.pump: 1] }
        #expect(!signedOut.isSet, "Sign Out returned while a publish round was still under way")
        #expect(await ana.engine.store != nil)
        await gate.release()
        try await eventually("Sign Out returned") { signedOut.isSet }
        #expect(await ana.engine.store == nil)
        #expect(!tasks.isClosed)
        await ana.engine.leavingTask?.value
        await server.release("/v1/attachments")
        await server.release("/v1/account/settings")
        #expect(await ana.shutDown())
        #expect(await ben.shutDown())
    }
}

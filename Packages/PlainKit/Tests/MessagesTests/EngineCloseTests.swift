import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import Testing

/// Every task the Messages engine starts has one owner (`EngineTasks`), and `close` ends them in
/// a fixed order: closed (nothing new starts), every task cancelled, then a wait until none is
/// left. Review rounds 1 to 10 of fix-accept-proof-waits each found one more task that a barrier
/// listing tasks by name missed; these tests hold one task of every kind at once and check that
/// close returns only after the last of them ended.
///
/// Sign Out leaves its session's engine (docs/decisions.md, "Messages engine: one owner for every
/// task; Sign Out: one engine per session"): a fresh engine takes its place at the tap, and the
/// old one lets its store go only once its last task ended. A task it let go reaches nothing of
/// the next session, the disk holds at most one left session's folder, and nothing of a
/// signed-out account outlives a launch.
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
        let owned = ana.owner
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

    /// Sign Out leaves the engine at once, and the old engine lets its store go only once every
    /// task it started has ended: while a publish round is held, the old store and its file are
    /// still there (a fresh engine with no store holds the screen); once the round ends, the old
    /// store is closed and its folder removed, and the server hears the sign-out.
    @Test func signOutLetsTheStoreGoOnlyAfterEveryTaskEnded() async throws {
        let folder = StoreFolder("plain-engine-close")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try await folder.run { try await signOutWaits(folder) }
    }

    private func signOutWaits(_ folder: StoreFolder) async throws {
        let (ana, ben, gate, picks) = try await everyKindUnderWay(in: folder.url)
        _ = folder.add(ana)
        // The session's store, in its own folder (`MessagesEngine.storeFolder`).
        let old = ana.engine
        let file = try #require(await old.storeFolder).appending(path: "messages.sqlite")
        _ = picks
        let tasks = old.tasks
        #expect(FileManager.default.fileExists(atPath: file.path))
        let signedOut = Flag()
        Task {
            await ana.signOut()
            signedOut.set()
        }
        // The tap: signed out on screen, a fresh engine in place, Sign Out returned; nothing waits.
        try await eventually("signed out on screen") { await ana.probe.account == .signedOut }
        try await eventually("Sign Out returned at once", seconds: 10) { signedOut.isSet }
        #expect(ana.engine !== old)
        #expect(await ana.engine.store == nil)
        #expect(!ana.engine.tasks.isClosed)
        // Behind the screen: the flush, then the old engine's close.
        try await eventually("everything but the held round ended", seconds: 30) { tasks.isClosed && tasks.running == [.pump: 1] }
        #expect(await old.store != nil)
        #expect(FileManager.default.fileExists(atPath: file.path), "the store's file went while a task could still use it")
        #expect(ana.owner.leavingCount == 1)
        await gate.release()
        try await eventually("the old store let go") { !FileManager.default.fileExists(atPath: file.path) }
        await ana.owner.leavingsDone()
        #expect(ana.owner.leavingCount == 0)
        #expect(await server.exact("POST /v1/auth/sign-out") == 1)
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

    /// The folders under `<root>/Stores`.
    private func stores(_ root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: MessagesEngine.storesFolder(root).path)) ?? []).sorted()
    }

    /// Bytes on disk under `url`.
    private func size(_ url: URL) -> Int {
        let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total = 0
        while let file = files?.nextObject() as? URL {
            total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    /// A task of `engine` that ignores its cancel until `gate` opens, then tries everything that
    /// would reach the next session: a write to the store it had, `session.json`, the Keychain,
    /// the App Group's session file, the screen, and a new task. What it managed goes in `log`.
    private func stuckTask(on engine: MessagesEngine, gate: PumpGate, log: Log) async -> Task<Void, Never>? {
        await engine.spawn(.work) { engine in
            await gate.pass()
            let store = engine.store
            await log.add(store == nil ? "no store" : "a store")
            let wrote = await store?.attempt("test.stuckTask") { db -> Void in
                try db.execute(sql: "UPDATE account SET read_receipts = 0 WHERE id = 1")
            } != nil
            await log.add(wrote ? "wrote" : "wrote nothing")
            engine.session?.handle = "stale"
            engine.saveSession()
            try? engine.config.secrets.write(.session, Data(repeating: 7, count: 32))
            engine.writeSessionFile(signedIn: true)
            // Past its own hold too: the screen hears the current engine only.
            engine.hidingAccount = false
            engine.emit(.unsentCount(99))
            await log.add(engine.spawn { _ in } == nil ? "started nothing" : "started a task")
        }
    }

    /// Sign Out with a task that ignores its cancel (owner, 2026-12-11): the screen is signed out
    /// and a fresh engine is in place at the tap, and the next sign-in starts at once, in a new
    /// store folder, while the task still runs. Let go at the 2 s bound
    /// (`messagesSignOutTaskWait`), the task can reach only its own engine and its own folder:
    /// it writes into the old store, and nothing of the next session (its `session.json`, its
    /// Keychain, the App Group's file, the screen) sees it. The old folder goes when it ends.
    @Test func aStuckTaskCannotReachTheNextSession() async throws {
        let folder = StoreFolder("plain-engine-close")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try await folder.run { try await stuckTaskStaysInItsSession(folder) }
    }

    private func stuckTaskStaysInItsSession(_ folder: StoreFolder) async throws {
        let shared = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: shared.root) }
        let secrets = InMemorySecretStore()
        let ana = folder.add(
            await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: folder.url, shared: shared)
        )
        try await ana.signUp(name: "ana", handle: "ana")
        await ana.engine.setActive(true)
        try await eventually("connected") { await ana.probe.connection == .connected }
        let old = ana.engine
        let oldFolder = try #require(await old.storeFolder)
        let gate = PumpGate(), log = Log()
        let stuck = await stuckTask(on: old, gate: gate, log: log)
        #expect(stuck != nil)
        try await eventually("the task is held") { await gate.entered > 0 }

        await ana.signOut()
        try await eventually("signed out on screen") { await ana.probe.account == .signedOut }
        #expect(await ana.probe.conversations.isEmpty)
        // A new sign-in, right away: it never waits for the old session's task.
        try await ana.signUp(name: "cy", handle: "cy")
        #expect(await log.all.isEmpty, "the sign-in waited for the old task")
        let cy = try #require(await ana.engine.own?.account)
        let newFolder = try #require(await ana.engine.storeFolder)
        #expect(newFolder != oldFolder)
        #expect(stores(folder.url) == [oldFolder.lastPathComponent, newFolder.lastPathComponent].sorted())
        let token = try secrets.read(.session)
        #expect(token != nil)
        let newStore = try #require(await ana.engine.store)
        let receipts = { try await newStore.read { db in try db.int("SELECT read_receipts FROM account WHERE id = 1") } }
        let receiptsBefore = try await receipts()
        // The old engine let the task go at its bound.
        try await eventually("the old engine let the task go", seconds: 30) { old.tasks.isClosed && old.tasks.retiredCount == 1 }

        await gate.release()
        await stuck?.value
        // It found its own store (a write there may fail: the task was cancelled at the tap),
        // and could start nothing.
        let lines = await log.all
        #expect(lines.first == "a store" && lines.last == "started nothing", "\(lines)")
        // Nothing of it reached the next session.
        #expect(try await receipts() == receiptsBefore)
        #expect(try secrets.read(.session) == token)
        let session = try JSONDecoder().decode(StoredSession.self, from: Data(contentsOf: folder.url.appending(path: "session.json")))
        #expect(session.accountID == cy.uuidString)
        #expect(session.handle == "cy")
        #expect(MessagesSessionFile.read(shared.session)?.accountID == cy)
        #expect(await ana.probe.unsent != 99)
        #expect(await ana.probe.account.account?.handle == "cy")
        // Its folder went with it; the next session's stays.
        try await eventually("the old folder went") { self.stores(folder.url) == [newFolder.lastPathComponent] }
    }

    /// (a) Nothing of a signed-out account outlives a launch, even with a task of its session
    /// still running: Plain started again on the same folder finds no store folder, no session,
    /// no profile photo and no device item; only the pending sign-out, which the start sends.
    @Test func nothingOfASignedOutAccountOutlivesALaunch() async throws {
        let folder = StoreFolder("plain-engine-close")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try await folder.run {
            let secrets = InMemorySecretStore()
            let ana = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: folder.url))
            try await ana.signUp(name: "ana", handle: "ana")
            try await ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: ProfilePhotoTests.photo(red: 0.5)))
            let photo = folder.url.appending(path: "profile-photo.jpg")
            try await eventually("the photo is kept") { FileManager.default.fileExists(atPath: photo.path) }
            let gate = PumpGate(), log = Log()
            let stuck = await stuckTask(on: ana.engine, gate: gate, log: log)
            try await eventually("the task is held") { await gate.entered > 0 }
            await ana.signOut()
            #expect(stores(folder.url).count == 1, "the left session's folder stays while its task runs")

            // Plain starts again on the same folder (a new process: nothing in it was left).
            let again = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", secrets: secrets, directory: folder.url))
            try await eventually("the start") { await again.probe.account == .signedOut }
            #expect(stores(folder.url).isEmpty)
            #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "session.json").path))
            #expect(!FileManager.default.fileExists(atPath: photo.path))
            #expect(!FileManager.default.fileExists(atPath: folder.url.appending(path: "messages.sqlite").path))
            #expect(try secrets.read(.session) == nil)
            #expect(try secrets.read(.deviceKey) == nil)
            #expect(try secrets.prekeyIDs().isEmpty)
            await again.engine.setActive(true)
            try await eventually("the start sent the sign-out") { await again.engine.pendingSignOutIDs().isEmpty }
            await gate.release()
            await stuck?.value
            #expect(stores(folder.url).isEmpty)
            await again.engine.setActive(false)
        }
    }

    /// (c) The disk holds at most one left session's folder (`messagesDetachedStoresMax`): a
    /// second Sign Out while the first one's task still runs removes the first folder at once.
    @Test func twoSignOutsKeepAtMostOneLeftFolder() async throws {
        let folder = StoreFolder("plain-engine-close")
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try await folder.run {
            #expect(FixedChoices.messagesDetachedStoresMax == 1)
            let ana = folder.add(await TestDevice.make(transport: server, baseURL: Self.base, secret: "x", directory: folder.url))
            try await ana.signUp(name: "ana", handle: "ana")
            let first = try #require(await ana.engine.storeFolder)
            let gate1 = PumpGate(), gate2 = PumpGate(), log1 = Log(), log2 = Log()
            let stuck1 = await stuckTask(on: ana.engine, gate: gate1, log: log1)
            try await eventually("the first task is held") { await gate1.entered > 0 }
            await ana.signOut()

            try await ana.engine.signInForDevelopment(name: "ana")
            try await eventually("ready again") { await ana.probe.account.isReady }
            let second = try #require(await ana.engine.storeFolder)
            #expect(stores(folder.url) == [first.lastPathComponent, second.lastPathComponent].sorted())
            let stuck2 = await stuckTask(on: ana.engine, gate: gate2, log: log2)
            try await eventually("the second task is held") { await gate2.entered > 0 }
            let secondSize = size(second)
            #expect(secondSize > 0)
            await ana.signOut()

            // The first left folder went at the second Sign Out; the second stays for its task.
            #expect(stores(folder.url) == [second.lastPathComponent])
            #expect(ana.owner.phone.detachedCount == 1)
            #expect(size(MessagesEngine.storesFolder(folder.url)) <= secondSize + 256 * 1024)
            await gate1.release()
            await gate2.release()
            await stuck1?.value
            await stuck2?.value
            // Every left folder goes once its last task ended.
            try await eventually("every left folder went") { self.stores(folder.url).isEmpty }
        }
    }

    /// At the tap of Sign Out the extensions see it too: the shared session file says signed out
    /// and the snapshot they list from is gone, while the old engine's flush behind the screen
    /// still waits on the server.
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
        await ana.signOut()
        try await eventually("signed out on screen") { await ana.probe.account == .signedOut }
        #expect(MessagesSessionFile.read(shared.session)?.signedIn == false)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        try await eventually("the flush waits on the server") { await server.waitingCount("/v1/account/settings") > 0 }
        await server.release("/v1/account/settings")
        await ana.owner.leavingsDone()
        #expect(MessagesSessionFile.read(shared.session)?.signedIn == false)
        #expect(!FileManager.default.fileExists(atPath: shared.trustSnapshot.path))
        #expect(await ana.shutDown())
    }

    private actor Log {
        private(set) var all: [String] = []
        func add(_ line: String) { all.append(line) }
    }
}

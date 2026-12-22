import Foundation
@testable import Messages
@testable import MessagesCore
import Testing

/// The Share extension lists, from the app's real trust snapshot, every friend and group the
/// account has, most recently active first (TestFlight 2612070846: "No conversations yet" for an
/// account with friends and chats).
@Suite(.serialized) struct ShareSnapshotTests {
    static let base = URL(string: "https://fake.invalid")!

    static func folder() -> MessagesSharedFiles {
        MessagesSharedFiles(container: FileManager.default.temporaryDirectory.appending(path: "plain-share-snapshot-\(UUID().uuidString)"))
    }

    /// What the Share sheet would list for `device`, by title; nil when it would say signed out.
    static func titles(_ shared: MessagesSharedFiles, _ device: TestDevice) -> [String]? {
        let environment = MessagesSharedEnvironment(
            keychain: KeychainConfiguration(bundlePrefix: "com.example.plain", appGroup: "T.app", sharedGroup: "T.shared"),
            files: shared, api: URL(string: "https://example.com")!, bundlePrefix: "com.example.plain"
        )
        guard case .ready(let targets) = ShareSession(environment: environment, secrets: device.secrets.view(as: .appExtension)).state()
        else { return nil }
        return targets.map(\.title)
    }

    /// A friend with no message yet is there, by name.
    @Test func aFriendWithNoMessageYetIsATarget() async throws {
        let shared = Self.folder()
        defer { try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent()) }
        let pair = try await Pair.make(shared: shared)
        try await eventually("Ben is a target") { Self.titles(shared, pair.ana) == ["ben"] }
        await pair.stop()
    }

    /// A block changes no trust row: the snapshot followed only the trust generation, so a blocked
    /// person stayed in the Share sheet (and the notification extension's trust) until some other
    /// change. Now the block itself rewrites it.
    @Test func aBlockReachesTheExtensionsAtOnce() async throws {
        let shared = Self.folder()
        defer { try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent()) }
        let pair = try await Pair.make(shared: shared)
        try await eventually("Ben is a target") { Self.titles(shared, pair.ana) == ["ben"] }
        try await pair.ana.engine.setBlocked(true, accountID: await pair.ben.accountID)
        try await eventually("Ben is gone from the sheet") { Self.titles(shared, pair.ana) == [] }
        await pair.stop()
    }

    /// Most recently active first: a new message moves its chat up. The order is not a trust
    /// change, so the snapshot used to keep the order of its last trust change.
    @Test func aNewMessageMovesItsChatFirst() async throws {
        let shared = Self.folder()
        defer { try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent()) }
        let pair = try await Pair.make(shared: shared)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        let benID = await pair.ben.accountID
        let group = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        try await eventually("the group leads") { Self.titles(shared, pair.ana) == ["Trip", "ben"] }
        _ = await pair.ben.send("back to us", in: pair.conversation)
        try await eventually("Ana has it") { await pair.ana.texts(in: pair.conversation).last == "back to us" }
        try await eventually("the chat with the new message leads") { Self.titles(shared, pair.ana) == ["ben", "Trip"] }
        _ = group
        await pair.stop()
    }

    /// A file an earlier run left (here: one with nobody in it, which the sheet showed as "No
    /// conversations yet") is written again when Plain comes back to the front, even though no
    /// trust data changed since.
    @Test func aReturnToPlainReplacesAnOlderFile() async throws {
        let shared = Self.folder()
        defer { try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent()) }
        let pair = try await Pair.make(shared: shared)
        try await eventually("Ben is a target") { Self.titles(shared, pair.ana) == ["ben"] }
        // Plain goes away, and what it was doing ends first: the older file must be the one on
        // disk when Plain comes back (with only the stream stopped, the outbox and a receive
        // under way could still write the snapshot over it under load).
        try await pair.ana.engine.closeForTest()
        // The older file: the same account, device and key, from before Ben.
        let session = try #require(MessagesSessionFile.read(shared.session))
        var old = try #require(shared.snapshot(secrets: pair.ana.secrets, session: session))
        old.contacts = []
        old.conversations = []
        let key = try #require(try pair.ana.secrets.read(.snapshotKey))
        try DurableFile.publish(try #require(old.file(key: key)), at: shared.trustSnapshot)
        #expect(Self.titles(shared, pair.ana) == [])

        await pair.ana.engine.setActive(true)
        try await eventually("Ben is back") { Self.titles(shared, pair.ana) == ["ben"] }
        await pair.stop()
    }

    /// Codex code rounds 9 and 10: a snapshot that cannot be written does not leave the older
    /// file for the notification extension (which would show the caption of a photo sent to a
    /// Hide Media chat): the file goes on any failed write, the extension fails closed, and the
    /// next write puts the snapshot back with the hiding in it.
    @Test func aSnapshotThatCannotBeWrittenTakesTheOldOneAway() async throws {
        let shared = Self.folder()
        defer { try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent()) }
        let pair = try await Pair.make(shared: shared)
        try await eventually("Ben is a target") { Self.titles(shared, pair.ana) == ["ben"] }
        let path = shared.trustSnapshot
        // The next write cannot land: a folder with something in it stands where the file goes.
        // The engine may write (or, failing, remove) the snapshot between the removal, the folder
        // and the blocker (in a full run one landed there: "a file with the same name already
        // exists"), so all three are tried again until the blocker stands.
        @Sendable func block() throws {
            for attempt in 1...50 {
                do {
                    try? FileManager.default.removeItem(at: path)
                    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
                    try Data("x".utf8).write(to: path.appending(path: "blocker"))
                    return
                } catch where attempt < 50 {
                    continue
                }
            }
        }
        @Sendable func isFolder() -> Bool {
            var folder: ObjCBool = false
            return FileManager.default.fileExists(atPath: path.path, isDirectory: &folder) && folder.boolValue
        }
        // Any change that writes it, hiding or not: here a new group (the order changes).
        try block()
        _ = try await pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await pair.ben.accountID])
        try await eventually("what stood there is gone, for a new group") { !isFolder() }
        try block()
        #expect(await pair.ana.engine.setHidesMedia(true, conversationID: pair.conversation))
        try await eventually("what stood there is gone, for Hide Media") { !isFolder() }
        // The next write: the snapshot again, with Hide Media in it.
        _ = await pair.ana.send("back", in: pair.conversation)
        let chat = try #require(ID16(uuidString: pair.conversation))
        try await eventually("the snapshot says Hide Media") {
            guard let session = MessagesSessionFile.read(shared.session),
                  let snapshot = shared.snapshot(secrets: pair.ana.secrets, session: session)
            else { return false }
            return snapshot.conversation(chat)?.hidesMedia == true
        }
        await pair.stop()
    }

    /// iOS ends a background refresh by cancelling it: the snapshot it was writing says nothing
    /// is wrong with the store, so the extensions keep their file. What changed just before is in
    /// it all the same: an old file would still show a person blocked since.
    @Test func aCancelledRefreshKeepsTheFileAndItsLastChange() async throws {
        let shared = Self.folder()
        defer { try? FileManager.default.removeItem(at: shared.root.deletingLastPathComponent()) }
        let pair = try await Pair.make(shared: shared)
        try await eventually("Ben is a target") { Self.titles(shared, pair.ana) == ["ben"] }
        let engine = pair.ana.engine
        try await engine.closeForTest()
        func cancelledWrite() async {
            let work = Task {
                while !Task.isCancelled { await Task.yield() }
                await engine.writeTrustSnapshotIfNeeded(force: true)
            }
            work.cancel()
            await work.value
        }
        await cancelledWrite()
        #expect(Self.titles(shared, pair.ana) == ["ben"])

        let store = try #require(await engine.store), ben = await pair.ben.accountID
        try await store.write { db in try db.execute(sql: "INSERT INTO block (account_id, blocked_at) VALUES (?, 1)", arguments: [ben]) }
        await cancelledWrite()
        #expect(Self.titles(shared, pair.ana) == [])

        // A read that really failed still takes the file away, cancelled or not.
        try await pair.ana.failReads(of: "block")
        await cancelledWrite()
        #expect(Self.titles(shared, pair.ana) == nil)
        try await pair.ana.healReads(of: "block")
        await pair.stop()
    }
}

/// Every phone of the account lists the friend: a second phone that got the history, and the
/// first phone after a relaunch.
@Suite(.serialized) struct ShareSnapshotPhonesTests {
    let server = FakeServer()

    private func device(_ secrets: InMemorySecretStore = InMemorySecretStore(), shared: MessagesSharedFiles? = nil, directory: URL? = nil) async -> TestDevice {
        await TestDevice.make(
            transport: server, baseURL: ShareSnapshotTests.base, secret: "x", secrets: secrets, directory: directory,
            sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) }, shared: shared
        )
    }

    @Test func everyPhoneOfTheAccountListsTheFriend() async throws {
        let sa1 = ShareSnapshotTests.folder(), sa2 = ShareSnapshotTests.folder()
        let dir = FileManager.default.temporaryDirectory.appending(path: "plain-share-phones-db-\(UUID().uuidString)")
        defer {
            for url in [sa1.root.deletingLastPathComponent(), sa2.root.deletingLastPathComponent(), dir] { try? FileManager.default.removeItem(at: url) }
        }
        let ana1 = await device(shared: sa1, directory: dir)
        try await ana1.signUp(name: "ana", handle: "ana")
        await ana1.engine.setActive(true)
        let ben = await device()
        try await ben.signUp(name: "ben", handle: "ben")
        await ben.engine.setActive(true)
        try await eventually("online") {
            let a = await ana1.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        let friend = try await ana1.engine.lookUp(handle: "ben")
        let chat = try await ana1.engine.openConversation(withAccount: friend.id)
        _ = await ana1.send("hi", in: chat)
        try await eventually("Ben has it") { await ben.texts(in: chat) == ["hi"] }
        _ = await ben.send("hey", in: chat)
        try await eventually("Ana has it") { await ana1.texts(in: chat).count == 2 }
        try await eventually("ana1 lists Ben") { ShareSnapshotTests.titles(sa1, ana1) == ["ben"] }
        try await eventually("the history log") { await server.historyCount("ana") >= 2 }

        // A second phone (the account key came through iCloud Keychain).
        let secrets2 = InMemorySecretStore()
        let account = try #require(ID16(uuidString: await ana1.accountID))
        try secrets2.store(try #require(try ana1.secrets.accountKey(account)), account: account)
        let ana2 = await device(secrets2, shared: sa2)
        try await ana2.engine.signInForDevelopment(name: "ana")
        try await eventually("ready") { await ana2.probe.account.isReady }
        await ana2.engine.setActive(true)
        try await eventually("ana2 lists Ben", seconds: 20) { ShareSnapshotTests.titles(sa2, ana2) == ["ben"] }

        // The first phone relaunched: a new engine on the same folder and Keychain.
        await ana1.engine.setActive(false)
        await ana1.probe.stop()
        try FileManager.default.removeItem(at: sa1.trustSnapshot)
        let relaunched = await device(ana1.secrets, shared: sa1, directory: dir)
        await relaunched.engine.setActive(true)
        try await eventually("the relaunch lists Ben", seconds: 20) { ShareSnapshotTests.titles(sa1, relaunched) == ["ben"] }
        for d in [ana2, relaunched, ben] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }
}

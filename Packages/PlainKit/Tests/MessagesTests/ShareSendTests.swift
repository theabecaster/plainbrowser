import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// The Share extension sends by itself (owner, 2026-12-07: "the share extension should send the
/// message not have me open the browser to send it"). Its send code (`ShareSession.send`, the one
/// the sheet calls) runs here against the scripted server beside the app's real engine: two
/// processes in life, two objects here, sharing only what they share on a phone: the App Group
/// folder, the Keychain's shared items and the server.
@Suite(.serialized) struct ShareSendTests {
    struct World {
        let pair: Pair
        let files: MessagesSharedFiles
        let share: ShareSession
        let ben: ShareTarget

        func stop() async {
            await pair.stop()
            try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent())
        }

        /// The app's import (`MessagesService.importHandoff`): every record whose lock is free.
        @discardableResult
        func importRecords() async -> Int {
            guard let session = MessagesSessionFile.read(files.session),
                  let accountID = session.accountID, let deviceID = session.deviceID
            else { return 0 }
            let engine = pair.ana.engine
            return await HandoffStore(files: files).importAll(
                generation: session.generation, accountID: accountID, deviceID: deviceID,
                nowMs: UInt64(Date().timeIntervalSince1970 * 1000)
            ) { record in
                await MessagesService.enqueue(record, into: engine, builder: nil)
            }
        }

        var waiting: Int { HandoffStore(files: files).waitingCount }

        /// Ana's own messages in the DM: text and delivery.
        func mine() async -> [String] {
            await pair.ana.engine.messages(conversationID: pair.conversation, limit: 200).items.filter { $0.sender.isMe && !$0.isKeyChangeRow }.map {
                "\($0.text ?? "?"):\($0.delivery.map { "\($0)" } ?? "-")"
            }
        }

        func outbox() async -> Int {
            let store = await pair.ana.engine.store
            return Int((try? await store?.read { db in try db.int("SELECT count(*) FROM outbox WHERE kind = 0") } ?? 0) ?? 0)
        }
    }

    static func environment(_ files: MessagesSharedFiles, api: URL = Pair.base) -> MessagesSharedEnvironment {
        MessagesSharedEnvironment(
            keychain: KeychainConfiguration(bundlePrefix: "com.example.plain", appGroup: "T.app", sharedGroup: "T.shared"),
            files: files, api: api, bundlePrefix: "com.example.plain"
        )
    }

    /// The sheet's `Plain-Client` in these tests, so its requests can be counted alone.
    static let sheet = "share/1/1"

    static func world(activate: Bool = true, requests: Bool = false) async throws -> World {
        let files = ShareSnapshotTests.folder()
        let pair = try await Pair.make(activate: activate, shared: files, requests: requests)
        if !activate {
            // Plain closed means closed: no stream, no outbox, no snapshot written under the test.
            try await pair.ana.engine.closeForTest()
            try await pair.ben.engine.closeForTest()
        }
        // The extension's view of the Keychain: it refuses the app-only items (the account key).
        // The phone's one clock: the engines run on the test's (waits pass on it), so the sheet does too.
        let clock = pair.clock
        let share = ShareSession(
            environment: environment(files), secrets: pair.ana.secrets.view(as: .appExtension), transport: pair.server, clientHeader: sheet,
            now: { clock.now }
        )
        let ben = try #require(try await targets(share, count: 1).first { $0.title == "ben" })
        return World(pair: pair, files: files, share: share, ben: ben)
    }

    /// What the sheet lists, once it lists at least `count`.
    static func targets(_ share: ShareSession, count: Int, seconds: Double = 10) async throws -> [ShareTarget] {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if case .ready(let all) = share.state(), all.count >= count { return all }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TimedOut(what: "\(count) share targets")
    }

    static let link = HandoffRecord.Content(url: URL(string: "https://example.com/a"), title: "A", text: "look")

    // MARK: The send

    /// A link with a note goes from the sheet to Ben, with Plain's engine running beside it. The
    /// app's history shows it once, as sent, whichever came first: its own copy from the queue or
    /// the record.
    @Test func aShareGoesFromTheSheetAndShowsOnceInPlain() async throws {
        let w = try await Self.world()
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result == ShareResult(sent: [w.ben], failed: []))
        try await eventually("Ben has it") { await w.pair.ben.texts(in: w.pair.conversation) == ["card:https://example.com/a:look"] }
        await w.importRecords()
        try await eventually("Plain shows it once, sent") {
            let mine = await w.mine()
            return mine.count == 1 && (mine[0] == "look:sent" || mine[0] == "look:delivered") && w.waiting == 0
        }
        #expect(await w.outbox() == 0)
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    /// Plain is not running. The record carries the server's answer, so the import shows the
    /// message as sent, at its place, without posting anything; the copy from the queue, which
    /// comes when Plain connects, adds nothing.
    @Test func withPlainClosedTheRecordAloneShowsItAsSent() async throws {
        let w = try await Self.world(activate: false)
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.sent == [w.ben])
        #expect(await w.importRecords() == 1)
        // Settled by the import itself: no wait, no request.
        #expect(await w.mine() == ["look:sent"])
        #expect(await w.outbox() == 0)
        #expect(await w.pair.server.duplicateBundles == 0, "the record's bundle is never posted again")
        // A second import of nothing, then the queue's copy: still one.
        #expect(await w.importRecords() == 0)
        await w.pair.ana.engine.setActive(true)
        await w.pair.ben.engine.setActive(true)
        try await eventually("Ben has it") { await w.pair.ben.texts(in: w.pair.conversation) == ["card:https://example.com/a:look"] }
        try await eventually("still one, past sending") {
            let mine = await w.mine()
            return mine == ["look:sent"] || mine == ["look:delivered"]
        }
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    /// The copy from the queue came first (Plain was running and never imported): the record is
    /// consumed, not a second message.
    @Test func theQueuesCopyFirstThenTheRecordIsOneMessage() async throws {
        let w = try await Self.world()
        _ = await w.share.send(Self.link, to: [w.ben])
        try await eventually("Plain has its own copy") { await w.mine().count == 1 }
        #expect(w.waiting == 1)
        #expect(await w.importRecords() == 1)
        #expect(await w.mine().count == 1)
        #expect(await w.outbox() == 0)
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    /// A text with no link, and a link that is not https (sent as text, as Plain's composer does).
    @Test func textAndPlainLinksGoAsText() async throws {
        let w = try await Self.world()
        #expect(await w.share.send(.init(url: nil, text: "just words"), to: [w.ben]).failed.isEmpty)
        #expect(await w.share.send(.init(url: URL(string: "http://example.com/x"), text: "old site"), to: [w.ben]).failed.isEmpty)
        try await eventually("Ben has both") {
            await w.pair.ben.texts(in: w.pair.conversation) == ["just words", "old site\nhttp://example.com/x"]
        }
        await w.stop()
    }

    /// The words the extension seals are the words Plain stores for the same record.
    @Test func theSealedBodyIsTheOnePlainStores() async throws {
        let w = try await Self.world()
        await w.pair.server.holdBundles(of: "ana", true)
        let contents: [HandoffRecord.Content] = [
            Self.link, .init(url: nil, text: "  just words\u{0007} "), .init(url: URL(string: "http://example.com/x"), text: "old"),
            .init(url: URL(string: "https://example.com/b"), title: "B", text: nil),
        ]
        let session = try #require(MessagesSessionFile.read(w.files.session))
        for content in contents {
            let id = Identifiers.makeClientID(nowMs: w.pair.clock.now)
            #expect(await w.pair.ana.engine.enqueueHandoff(
                clientID: id.uuidString, message: content.message, conversationID: w.pair.conversation, createdAt: Date(),
                generation: session.generation, accountID: session.accountID?.uuidString, deviceID: session.deviceID?.uuidString
            ))
            let store = await w.pair.ana.engine.store
            let stored = try await store?.read { db in
                try Row.fetchOne(db, sql: "SELECT content FROM outbox WHERE client_id = ?", arguments: [id.bytes]).map { $0["content"] as Data }
            }
            let body = try JSONDecoder().decode(OutboxContent.self, from: try #require(stored ?? nil)).body
            #expect(ShareSender.body(content) == body)
        }
        await w.stop()
    }

    // MARK: A post's card (docs/research/post-previews.md)

    static let post = URL(string: "https://www.instagram.com/reel/C0ffee/")!
    static let postCard = MessageCard(
        url: post, title: "NASA on Instagram", caption: "Launch day", authorName: "NASA", handle: "nasa", isVideo: true, imageAspect: 0.5625
    )

    static func shownCard(_ device: TestDevice, _ conversation: String) async -> MessageCard? {
        for item in await device.engine.messages(conversationID: conversation, limit: 50).items.reversed() {
            if case .card(let card, _) = item.content { return card }
        }
        return nil
    }

    /// The card pictures a device knows, by the server's id (its own copy from the queue may
    /// have taken the row over by then: the id is the same).
    static func cardPictures(_ device: TestDevice) async -> [String] {
        let store = await device.engine.store
        return ((try? await store?.read { db in
            try String.fetchAll(db, sql: "SELECT server_id FROM attachment WHERE kind = 2")
        }) ?? nil) ?? []
    }

    /// The record keeps the built card, so the sheet and Plain read the same one.
    @Test func theRecordKeepsItsCard() throws {
        let content = HandoffRecord.Content(url: Self.post, title: "Reel", text: "look", card: Self.postCard)
        let account = ID16.random(), device = ID16.random()
        let record = HandoffRecord(
            clientID: Identifiers.makeClientID(nowMs: 1_700_000_000_000), generation: 3, accountID: account, deviceID: device,
            conversationID: ID16.random(), content: content,
            createdAt: 1_700_000_000_000
        )
        let back = try #require(HandoffRecord.parse(record.json))
        #expect(back.accountID == account && back.deviceID == device)
        #expect(back.content.card == Self.postCard)
        // With no picture beside the record, the card keeps no room for one.
        #expect(back.content.message.card?.imageAspect == nil && back.content.message.cardImage == nil)
        #expect(back.content.message.card?.authorName == "NASA" && back.content.message.card?.caption == "Launch day")
    }

    /// The sheet sends a post as its whole card: it uploads the picture once, seals the card
    /// with it, and Plain's import shows that same card with that same picture, uploading and
    /// posting nothing.
    @Test func aPostGoesFromTheSheetAsItsCardWithItsPicture() async throws {
        let w = try await Self.world(activate: false)
        let jpeg = try CardBuilderPlatformTests.picture(width: 360, height: 640)
        let content = HandoffRecord.Content(url: Self.post, title: "Reel", text: "look", picture: jpeg, card: Self.postCard)
        let result = await w.share.send(content, to: [w.ben])
        #expect(result.sent == [w.ben], "\(result.failed.map(\.reason))")
        #expect(await w.pair.server.reservedKinds == ["card_image"])
        let folder = try #require(try FileManager.default.contentsOfDirectory(at: w.files.handoff, includingPropertiesForKeys: nil).first { !$0.lastPathComponent.hasPrefix(".") })
        let ref = try JSONDecoder().decode(HandoffRecord.Picture.self, from: Data(contentsOf: folder.appending(path: HandoffStore.pictureRefName)))
        #expect(ref.width == 360 && ref.height == 640)

        #expect(await w.importRecords() == 1)
        #expect(await w.mine() == ["look:sent"])
        #expect(await w.outbox() == 0)
        // The sheet's upload is the only one, and Plain's bubble holds it.
        #expect(await w.pair.server.reservedKinds == ["card_image"])
        let kept = await Self.cardPictures(w.pair.ana)
        #expect(kept == [ref.id], "\(kept) \(ref.id)")
        let mine = try #require(await Self.shownCard(w.pair.ana, w.pair.conversation))
        #expect(mine.authorName == "NASA" && mine.caption == "Launch day" && mine.isVideo && mine.imageAspect == 0.5625)
        #expect(await w.pair.server.duplicateBundles == 0)

        await w.pair.ana.engine.setActive(true)
        await w.pair.ben.engine.setActive(true)
        try await eventually("Ben has the card") { await w.pair.ben.texts(in: w.pair.conversation) == ["card:\(Self.post.absoluteString):look"] }
        let theirs = try #require(await Self.shownCard(w.pair.ben, w.pair.conversation))
        #expect(theirs.authorName == "NASA" && theirs.handle == "nasa" && theirs.caption == "Launch day" && theirs.isVideo && theirs.imageAspect != nil)
        // Ben's picture is the one the sheet uploaded.
        try await eventually("Ben knows the picture") { await Self.cardPictures(w.pair.ben) == [ref.id] }
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    /// Plain was running and its own copy came from the queue before the record: the record
    /// still brings the picture to Plain's bubble, and nothing is uploaded or posted again.
    @Test func theQueuesCopyFirstStillGetsThePicture() async throws {
        let w = try await Self.world()
        let jpeg = try CardBuilderPlatformTests.picture(width: 360, height: 640)
        let content = HandoffRecord.Content(url: Self.post, title: "Reel", text: "look", picture: jpeg, card: Self.postCard)
        #expect(await w.share.send(content, to: [w.ben]).sent == [w.ben])
        try await eventually("Plain has its own copy") { await w.mine().count == 1 }
        #expect(await w.importRecords() == 1)
        #expect(await w.mine().count == 1)
        let kept = await Self.cardPictures(w.pair.ana)
        #expect(kept.count == 1)
        #expect(await Self.shownCard(w.pair.ana, w.pair.conversation)?.imageAspect != nil)
        #expect(await w.pair.server.reservedKinds == ["card_image"])
        #expect(await w.outbox() == 0)
        await w.stop()
    }

    /// The picture did not go up: the card goes with its words, and Plain's bubble shows the
    /// same, with no room for a picture and no upload of its own.
    @Test func aPictureThatDidNotGoUpLeavesTheCardWithoutOne() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.fail("/v1/attachments", times: 1)
        let content = HandoffRecord.Content(
            url: Self.post, title: "Reel", text: "look", picture: try CardBuilderPlatformTests.picture(width: 360, height: 640), card: Self.postCard
        )
        #expect(await w.share.send(content, to: [w.ben]).sent == [w.ben])
        #expect(await w.importRecords() == 1)
        let mine = try #require(await Self.shownCard(w.pair.ana, w.pair.conversation))
        #expect(mine.authorName == "NASA" && mine.imageAspect == nil)
        #expect(await Self.cardPictures(w.pair.ana).isEmpty)
        #expect(await w.outbox() == 0)
        #expect(await w.pair.server.duplicateBundles == 0)
        await w.stop()
    }

    /// A lost answer, then Plain sends the record: the bundle the sheet sealed (card, picture
    /// and all) is the one that goes, once, and Plain builds no other card for it.
    @Test func aSealedPostIsNeverSealedAgainWithAnotherCard() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.loseAnswer("/v1/bundles", times: 1)
        let jpeg = try CardBuilderPlatformTests.picture(width: 360, height: 640)
        // No card was built for this one: it was sealed as its address and title.
        let content = HandoffRecord.Content(url: Self.post, title: "Reel", text: "look", picture: jpeg)
        let result = await w.share.send(content, to: [w.ben])
        #expect(result.sent.isEmpty)
        w.share.sendLater()
        #expect(await w.importRecords() == 1)
        // Plain did not add the sharing app's picture to a card that was sealed without it.
        let mine = try #require(await Self.shownCard(w.pair.ana, w.pair.conversation))
        #expect(mine.title == "Reel" && mine.imageAspect == nil)
        #expect(await w.pair.server.reservedKinds.isEmpty)
        await w.pair.ana.engine.setActive(true)
        await w.pair.ben.engine.setActive(true)
        try await eventually("Ben has it once") { await w.pair.ben.texts(in: w.pair.conversation) == ["card:\(Self.post.absoluteString):look"] }
        #expect(await Self.shownCard(w.pair.ben, w.pair.conversation)?.imageAspect == nil)
        #expect(await w.pair.server.reservedKinds.isEmpty)
        await w.stop()
    }

    /// A sealed record whose bundle does not check out is sealed here as the same card: with the
    /// sheet's picture ref when it uploaded one, with no picture when it did not. Plain uploads
    /// nothing either way.
    @Test func aSealedCardStaysTheSameWhenPlainMustSealIt() async throws {
        let w = try await Self.world()
        await w.pair.server.holdBundles(of: "ana", true)
        let jpeg = try CardBuilderPlatformTests.picture(width: 360, height: 640)
        let content = HandoffRecord.Content(url: Self.post, title: "Reel", text: "look", picture: jpeg, card: Self.postCard)
        let ref = HandoffRecord.Picture(
            id: ID16.random().uuidString, key: Crypto.random32(), sha256: Crypto.sha256(jpeg).raw, sealedSize: 4096,
            expiresAt: w.pair.clock.now + 86_400_000, width: 360, height: 640, thumb: nil
        )
        let session = try #require(MessagesSessionFile.read(w.files.session))
        for picture in [ref, nil] as [HandoffRecord.Picture?] {
            let id = Identifiers.makeClientID(nowMs: w.pair.clock.now)
            #expect(await w.pair.ana.engine.enqueueHandoff(
                clientID: id.uuidString, message: content.message, conversationID: w.pair.conversation, createdAt: Date(),
                generation: session.generation, accountID: session.accountID?.uuidString, deviceID: session.deviceID?.uuidString,
                sealed: Data("not a bundle".utf8), sent: nil, picture: picture
            ))
            let store = await w.pair.ana.engine.store
            let stored = try await store?.read { db in
                try Row.fetchOne(db, sql: "SELECT content FROM outbox WHERE client_id = ?", arguments: [id.bytes]).map { $0["content"] as Data }
            }
            let body = try JSONDecoder().decode(OutboxContent.self, from: try #require(stored ?? nil)).body
            #expect(ShareSender.body(content, picture: picture) == body)
            #expect(String(decoding: body, as: UTF8.self).contains(ref.id) == (picture != nil))
        }
        #expect(await w.pair.server.reservedKinds.isEmpty)
        #expect(await Self.cardPictures(w.pair.ana) == [ref.id])
        await w.stop()
    }

    /// Nothing was sealed (the sheet was offline): Plain builds the card at import, with the
    /// sharing app's picture, and sends it once.
    @Test func anUnsealedPostGetsItsCardInPlain() async throws {
        let w = try await Self.world()
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let record = HandoffRecord(
            clientID: Identifiers.makeClientID(nowMs: w.pair.clock.now), generation: session.generation,
            accountID: session.accountID, deviceID: session.deviceID,
            conversationID: w.ben.id,
            content: .init(url: Self.post, title: "Reel", text: "look", picture: try CardBuilderPlatformTests.picture(width: 360, height: 640)),
            createdAt: w.pair.clock.now
        )
        try HandoffStore(files: w.files).publish(record)
        #expect(await w.importRecords() == 1)
        try await eventually("Ben has the card with a picture") {
            await Self.shownCard(w.pair.ben, w.pair.conversation)?.imageAspect != nil
        }
        #expect(await w.pair.server.reservedKinds == ["card_image"])
        #expect(await Self.shownCard(w.pair.ana, w.pair.conversation)?.imageAspect != nil)
        await w.stop()
    }

    /// A group is one send to its members; two picks are two sends, never a new group.
    @Test func aGroupAndAFriendAreTwoSends() async throws {
        let w = try await Self.world()
        let group = try await w.pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await w.pair.ben.accountID])
        let targets = try await Self.targets(w.share, count: 2)
        try await eventually("Ben is in the group") {
            let chats = await w.pair.ben.probe.conversations, asks = await w.pair.ben.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        let result = await w.share.send(.init(url: nil, text: "to both"), to: targets)
        #expect(result.sent.count == 2 && result.failed.isEmpty)
        try await eventually("Ben has it in each") {
            let dm = await w.pair.ben.said(in: w.pair.conversation), trip = await w.pair.ben.said(in: group)
            return dm == ["to both"] && trip == ["to both"]
        }
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    // MARK: Two senders, one device

    /// The sheet sends three shares while Plain's own outbox sends five messages and imports
    /// whatever records it finds, again and again. Everything arrives once; nothing is sealed
    /// twice under one id; a record under its writer's lock is never imported.
    @Test func theSheetAndPlainSendAtOnce() async throws {
        let w = try await Self.world()
        let importer = Task {
            while !Task.isCancelled {
                await w.importRecords()
                try? await Task.sleep(for: .milliseconds(3))
            }
        }
        @Sendable func plain() async {
            for n in 1...5 { _ = await w.pair.ana.send("plain \(n)", in: w.pair.conversation) }
        }
        @Sendable func sheet() async -> [ShareResult] {
            var results: [ShareResult] = []
            for n in 1...3 { results.append(await w.share.send(.init(url: nil, text: "sheet \(n)"), to: [w.ben])) }
            return results
        }
        async let fromPlain: Void = plain()
        async let fromSheet = sheet()
        _ = await fromPlain
        let shared = await fromSheet
        #expect(shared.allSatisfy { $0.failed.isEmpty })
        let expected = Set((1...5).map { "plain \($0)" } + (1...3).map { "sheet \($0)" })
        try await eventually("Ben has all eight, once each") {
            let got = await w.pair.ben.texts(in: w.pair.conversation)
            return got.count == 8 && Set(got) == expected
        }
        try await eventually("Plain shows all eight, once each, none on its way") {
            let mine = await w.mine()
            return mine.count == 8 && Set(mine.map { String($0.split(separator: ":")[0]) }) == expected && mine.allSatisfy { !$0.hasSuffix(":sending") }
                && w.waiting == 0
        }
        importer.cancel()
        _ = await importer.value
        #expect(await w.outbox() == 0)
        #expect(await w.pair.server.reusedIDs == 0)
        // Each side keeps its order among its own.
        let got = await w.pair.ben.texts(in: w.pair.conversation)
        #expect(got.filter { $0.hasPrefix("sheet") } == (1...3).map { "sheet \($0)" })
        #expect(got.filter { $0.hasPrefix("plain") } == (1...5).map { "plain \($0)" })
        await w.stop()
    }

    /// While the sheet holds a record, Plain's import leaves it alone; once let go, it is imported.
    @Test func aRecordUnderTheSheetsLockIsNotImported() async throws {
        let w = try await Self.world()
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let open = try HandoffStore(files: w.files).open(HandoffRecord(
            clientID: Identifiers.makeClientID(nowMs: UInt64(Date().timeIntervalSince1970 * 1000)), generation: session.generation,
            accountID: session.accountID, deviceID: session.deviceID,
            conversationID: w.ben.id, content: .init(url: nil, text: "held"), createdAt: UInt64(Date().timeIntervalSince1970 * 1000)
        ))
        #expect(await w.importRecords() == 0)
        #expect(w.waiting == 1)
        open.release()
        #expect(await w.importRecords() == 1)
        try await eventually("Ben has it") { await w.pair.ben.texts(in: w.pair.conversation) == ["held"] }
        await w.stop()
    }

    /// Bug audit D11: Cancel deletes a kept record. When it can be neither renamed nor removed,
    /// a mark inside it says it was cancelled: once the sheet's process lets the lock go,
    /// Plain's import deletes it and never sends it.
    @Test func aCancelledRecordThatCannotBeRemovedIsNeverSent() async throws {
        let w = try await Self.world()
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let now = UInt64(Date().timeIntervalSince1970 * 1000)
        var open: OpenHandoff? = try HandoffStore(files: w.files).open(HandoffRecord(
            clientID: Identifiers.makeClientID(nowMs: now), generation: session.generation,
            accountID: session.accountID, deviceID: session.deviceID,
            conversationID: w.ben.id, content: .init(url: nil, text: "cancelled"), createdAt: now
        ))
        open?.moveAside = { _, _ in false }
        open?.remove = { _ in false }
        #expect(open?.discard() == true)
        // The extension ends: the kernel frees its lock.
        open = nil
        #expect(await w.importRecords() == 0)
        #expect(w.waiting == 0)
        #expect(await w.outbox() == 0)
        await w.stop()
    }

    /// Bug audit D6: a send that fails before its record is written (the session file cannot be
    /// read) keeps nothing, so nothing can go with Send Later, and Send Later says so (0).
    @Test func aFailureBeforeTheRecordKeepsNothingForSendLater() async throws {
        let w = try await Self.world()
        let file = w.files.session.path
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file)
        let result = await w.share.send(.init(url: nil, text: "lost?"), to: [w.ben])
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file)
        #expect(result.failed.map(\.reason) == [.needsPlain])
        #expect(result.kept.isEmpty)
        #expect(w.share.sendLater() == 0)
        #expect(w.waiting == 0)
        // A record kept by a failed try is one Send Later hands on.
        await w.pair.ana.engine.setActive(false)
        await w.pair.server.fail("/devices", times: 1, by: Self.sheet)
        let offline = await w.share.send(.init(url: nil, text: "later"), to: [w.ben])
        #expect(offline.failed.map(\.reason) == [.offline])
        #expect(offline.kept == [w.ben.id])
        #expect(w.share.sendLater() == 1)
        await w.stop()
    }

    // MARK: Failures

    /// The server took the bundle and the answer was lost. Try Again posts the same bytes: one
    /// message, and the server never sees the id with other bytes.
    @Test func aLostAnswerThenTryAgainSendsOnce() async throws {
        let w = try await Self.world()
        await w.pair.server.loseAnswer("/v1/bundles", times: 1)
        let first = await w.share.send(Self.link, to: [w.ben])
        #expect(first.failed == [.init(target: w.ben, reason: .offline)])
        #expect(ShareTargets.outcome(first) == "No connection. Not sent to ben.")
        // Still the sheet's: Plain cannot take it while Try Again is on offer.
        #expect(await w.importRecords() == 0)
        let second = await w.share.send(Self.link, to: [w.ben])
        #expect(second == ShareResult(sent: [w.ben], failed: []))
        await w.importRecords()
        try await eventually("once, at both ends") {
            let ben = await w.pair.ben.texts(in: w.pair.conversation), mine = await w.mine()
            return ben == ["card:https://example.com/a:look"] && mine.count == 1
        }
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    /// The same lost answer, then "Send Later from Plain": Plain's outbox holds the stored bytes.
    /// It posts them again (the server answers with the first place) or its own copy from the
    /// queue settles the row first; either way no second message and no second seal.
    @Test func aLostAnswerThenSendLaterSendsOnce() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.loseAnswer("/v1/bundles", times: 1)
        let first = await w.share.send(Self.link, to: [w.ben])
        #expect(first.failed.map(\.reason) == [.offline])
        w.share.sendLater()
        #expect(await w.importRecords() == 1)
        await w.pair.ana.engine.setActive(true)
        await w.pair.ben.engine.setActive(true)
        try await eventually("once, at both ends") {
            let ben = await w.pair.ben.texts(in: w.pair.conversation), mine = await w.mine()
            return ben == ["card:https://example.com/a:look"] && mine.count == 1 && !mine[0].hasSuffix(":sending")
        }
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    /// No network at all: nothing left the phone. Send Later hands the record to Plain, which
    /// sends it when it can; Cancel instead deletes it, and nothing is ever sent. The sheet's own
    /// requests fail: a failure any client could take was sometimes taken by Ben's app under
    /// load, and the sheet's send then went through.
    @Test func offlineThenSendLaterOrCancel() async throws {
        let w = try await Self.world()
        // Plain is in the background: only the sheet talks to the server.
        await w.pair.ana.engine.setActive(false)
        let posted = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        await w.pair.server.fail("/devices", times: 1, by: Self.sheet)
        let first = await w.share.send(.init(url: nil, text: "later"), to: [w.ben])
        #expect(first.failed.map(\.reason) == [.offline])
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == posted)
        w.share.sendLater()
        #expect(await w.importRecords() == 1)
        await w.pair.ana.engine.setActive(true)
        try await eventually("Plain sent it", seconds: 30) { await w.pair.ben.texts(in: w.pair.conversation) == ["later"] }

        await w.pair.ana.engine.setActive(false)
        await w.pair.server.fail("/devices", times: 1, by: Self.sheet)
        let second = await w.share.send(.init(url: nil, text: "never"), to: [w.ben])
        #expect(second.failed.map(\.reason) == [.offline])
        w.share.discardKept()
        #expect(w.waiting == 0)
        #expect(await w.importRecords() == 0)
        await w.pair.ana.engine.setActive(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await w.pair.ben.texts(in: w.pair.conversation) == ["later"])
        await w.stop()
    }

    /// A request Ben has not accepted takes one message. The share after it is refused by the
    /// server with nothing accepted: the sheet says so, and Send Later gives it to Plain, which
    /// holds it and sends it at the accept.
    @Test func aPendingRequestWaitsInPlain() async throws {
        let w = try await Self.world(requests: true)
        _ = await w.pair.ana.send("hi", in: w.pair.conversation)
        try await eventually("Ben's request") { await w.pair.ben.texts(in: w.pair.conversation) == ["hi"] }
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.waitingForAccept])
        #expect(ShareTargets.outcome(result) == "ben hasn't accepted your request yet.")
        // Nothing was accepted, so no bundle is kept: Plain seals it when it may go.
        let folder = try #require(try FileManager.default.contentsOfDirectory(atPath: w.files.handoff.path).first { !$0.hasPrefix(".") })
        #expect(!FileManager.default.fileExists(atPath: w.files.handoff.appending(path: folder).appending(path: "bundle.bin").path))
        w.share.sendLater()
        #expect(await w.importRecords() == 1)
        try await eventually("held for the accept") {
            await w.pair.ana.item("look", in: w.pair.conversation)?.delivery == .waitingForAccept
        }
        try await w.pair.ben.acceptRequest(w.pair.conversation)
        try await eventually("it goes at the accept") { await w.pair.ben.texts(in: w.pair.conversation) == ["hi", "card:https://example.com/a:look"] }
        #expect(await w.pair.server.reusedIDs == 0)
        await w.stop()
    }

    /// Ben set Messages up again on a new phone: the server shows a key the snapshot does not
    /// pin. The extension seals nothing to it; Plain, which can ask the person, gets the record.
    @Test func aChangedKeySendsNothingFromTheSheet() async throws {
        let w = try await Self.world()
        // Plain is closed, so the snapshot keeps the old pin.
        await w.pair.ana.engine.setActive(false)
        let before = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        _ = try await w.pair.replaceKey(of: "ben")
        let posted = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.keyChanged])
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == posted)
        #expect(posted >= before)
        #expect(w.waiting == 1)
        w.share.discardKept()
        #expect(w.waiting == 0)
        await w.stop()
    }

    /// A snapshot that marks the friend's key as changed (Plain waits for the person's Accept):
    /// nothing is asked of the server at all.
    @Test func aKeyThePersonMustAcceptSendsNothing() async throws {
        // Plain is closed throughout: nothing writes the snapshot again under the test.
        let w = try await Self.world(activate: false)
        let session = try #require(MessagesSessionFile.read(w.files.session))
        var snapshot = try #require(w.files.snapshot(secrets: w.pair.ana.secrets, session: session))
        let ben = try #require(snapshot.contacts.firstIndex { $0.handle == "ben" })
        snapshot.contacts[ben].keyState = .changed
        let key = try #require(try w.pair.ana.secrets.read(.snapshotKey))
        try DurableFile.publish(try #require(snapshot.file(key: key)), at: w.files.trustSnapshot)
        let lists = await w.pair.server.count("/devices", by: Self.sheet), posts = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        // The pick was made before the change showed.
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.keyChanged])
        #expect(await w.pair.server.count("/devices", by: Self.sheet) == lists)
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == posts)
        w.share.discardKept()
        await w.stop()
    }

    /// The server shows an older list than the one this device accepted (a rollback, or a server
    /// that would have the message sealed to a key since replaced): refused, nothing posted.
    @Test func aServerThatRollsAListBackSendsNothing() async throws {
        let w = try await Self.world()
        await w.pair.server.rememberList(of: "ben")
        // Ben moves to a new phone and key; Plain takes it (a friend nobody verified) and pins it.
        let ben = try #require(ID16(uuidString: await w.pair.ben.accountID))
        _ = try await w.pair.replaceKey(of: "ben")
        let session = try #require(MessagesSessionFile.read(w.files.session))
        try await eventually("the snapshot pins Ben's new list") {
            guard let contact = w.files.snapshot(secrets: w.pair.ana.secrets, session: session)?.contact(ben) else { return false }
            return contact.list.list.version == 2 && contact.keyState != .changed
        }
        await w.pair.ana.engine.setActive(false)
        await w.pair.server.restoreList(of: "ben", shown: true)
        let posted = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        let target = try #require(try await Self.targets(w.share, count: 1).first { $0.id == w.ben.id })
        let result = await w.share.send(Self.link, to: [target])
        #expect(result.failed.map(\.reason) == [.needsPlain])
        #expect(ShareTargets.outcome(result) == "Couldn't send to ben from here.")
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == posted)
        w.share.discardKept()
        await w.stop()
    }

    /// The server shows a list two versions past the pinned one and then no history between
    /// them. The pin cannot reach the list the server showed, so nothing is sealed on the old
    /// devices either (Codex security round, 2026-12-07).
    @Test func aListWhoseHistoryIsWithheldSendsNothing() async throws {
        let w = try await Self.world()
        await w.pair.ana.engine.setActive(false)
        _ = try await w.pair.replaceKey(of: "ben")
        _ = try await w.pair.replaceKey(of: "ben")
        await w.pair.server.withholdListHistory("ben")
        let posted = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.needsPlain])
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == posted)
        #expect(w.waiting == 1)
        w.share.discardKept()
        #expect(try FileManager.default.contentsOfDirectory(atPath: w.files.handoff.path).isEmpty)
        await w.stop()
    }

    /// The snapshot's pin is the head list alone. A device the snapshot says left stays left: a
    /// pin made from it refuses a list that brings the id back, as the app's full pin does.
    @Test func aDeviceThatLeftIsStillRemovedInTheSnapshotsPin() async throws {
        let w = try await Self.world()
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let snapshot = try #require(w.files.snapshot(secrets: w.pair.ana.secrets, session: session))
        let ben = try #require(snapshot.contacts.first { $0.handle == "ben" })
        let gone = ID16.random()
        let pin = try ContactTrust(snapshotHead: ben.list, state: ben.keyState, removed: [gone])
        #expect(pin.removed[gone] != nil)
        // The older init kept only ids a list in its chain names: with one list, none.
        #expect(try ContactTrust(storedChain: [ben.list], state: ben.keyState, removed: [gone]).removed[gone] == nil)
        // A snapshot that names a live device as removed is not one of ours.
        let live = try #require(ben.list.list.devices.first?.deviceID)
        #expect(throws: (any Error).self) { try ContactTrust(snapshotHead: ben.list, state: ben.keyState, removed: [live]) }
        await w.stop()
    }

    /// Someone Ana blocked is in a group: the sheet seals nothing to them and leaves the group's
    /// send to Plain.
    @Test func aGroupWithSomeoneBlockedIsPlainsToSend() async throws {
        let w = try await Self.world()
        let benID = await w.pair.ben.accountID
        _ = try await w.pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [benID])
        let group = try #require(try await Self.targets(w.share, count: 2).first { $0.isGroup })
        try await w.pair.ana.engine.setBlocked(true, accountID: benID)
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let ben = try #require(ID16(uuidString: benID))
        try await eventually("the snapshot has the block") {
            w.files.snapshot(secrets: w.pair.ana.secrets, session: session)?.contact(ben)?.blocked == true
        }
        let posted = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        let result = await w.share.send(.init(url: nil, text: "to the group"), to: [group])
        #expect(result.failed.map(\.reason) == [.needsPlain])
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == posted)
        w.share.discardKept()
        await w.stop()
    }

    /// A snapshot that cannot be read says nothing about the chat: the pick is not "gone", and
    /// its record is kept for Plain.
    @Test func anUnreadableSnapshotKeepsTheRecord() async throws {
        // Plain is closed throughout: nothing writes the snapshot again under the test.
        let w = try await Self.world(activate: false)
        try Data("not a snapshot".utf8).write(to: w.files.trustSnapshot)
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.needsPlain])
        #expect(w.waiting == 1)
        w.share.sendLater()
        #expect(await w.importRecords() == 1)
        await w.stop()
    }

    /// The extension's Keychain view cannot read the account key, and the send never asks for it.
    @Test func theExtensionNeverReadsTheAccountKey() async throws {
        let w = try await Self.world()
        let account = try #require(ID16(uuidString: await w.pair.ana.accountID))
        #expect(throws: (any Error).self) { try w.pair.ana.secrets.view(as: .appExtension).read(.accountKey(account)) }
        // The send works through that same view.
        #expect(await w.share.send(.init(url: nil, text: "no account key"), to: [w.ben]).failed.isEmpty)
        await w.stop()
    }

    /// A sign-out while the sheet is open: nothing is sealed, no record is left.
    @Test func aSignOutSendsNothing() async throws {
        let w = try await Self.world()
        try await w.pair.ana.engine.signOut()
        let posted = await w.pair.server.count("POST /v1/bundles", by: Self.sheet)
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.isSignedOut)
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == posted)
        #expect(w.waiting == 0)
        await w.stop()
    }

    // MARK: The session's end and a ban (the sheet and Plain agree)

    /// Another phone ended this session while Plain ran: Plain's file says "Sign in again", the
    /// sheet offers nothing, and a send already picked asks the server nothing.
    @Test func aSessionEndedElsewhereStopsTheSheet() async throws {
        let w = try await Self.world()
        let generation = try #require(MessagesSessionFile.read(w.files.session)).generation
        await w.pair.server.endSessions(of: w.pair.server.devicesOf("ana"), except: nil, reason: "device_removed")
        try await eventually("Plain's file says so") { MessagesSessionFile.read(w.files.session)?.ended == .signInAgain }
        #expect(MessagesSessionFile.read(w.files.session)?.generation == generation, "what the sheet saved waits")
        #expect(w.share.state() == .ended(.signInAgain))
        let asked = await w.pair.server.count("", by: Self.sheet)
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.isSignedOut)
        #expect(await w.pair.server.count("", by: Self.sheet) == asked, "nothing goes out under the old session")
        #expect(w.waiting == 0)
        await w.stop()
    }

    /// A ban Plain hears of: the sheet says so; once it is lifted, the sheet lists again under the
    /// same generation.
    @Test func aBanPlainHearsOfStopsTheSheetUntilLifted() async throws {
        let w = try await Self.world()
        let generation = try #require(MessagesSessionFile.read(w.files.session)).generation
        await w.pair.server.ban("ana", rule: 3)
        await w.pair.server.endStreams(with: "revoked")
        try await eventually("Plain's file says banned") { MessagesSessionFile.read(w.files.session)?.ended == .banned }
        #expect(w.share.state() == .ended(.banned))
        #expect(await w.share.send(Self.link, to: [w.ben]).failed.map(\.reason) == [.banned])
        await w.pair.server.unban("ana")
        await w.pair.ana.engine.setActive(false)
        await w.pair.ana.engine.setActive(true)
        try await eventually("lifted") { MessagesSessionFile.read(w.files.session)?.ended == nil }
        #expect(MessagesSessionFile.read(w.files.session)?.generation == generation)
        _ = try await Self.targets(w.share, count: 1)
        await w.stop()
    }

    /// Plain closed, the account banned: the sheet hears it first. It sends nothing, keeps
    /// nothing, says so from then on, and Plain, at its next activation, asks and agrees.
    @Test func aBanTheSheetHearsFirstReachesPlain() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.ban("ana", rule: 3)
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.banned])
        #expect(result.isSignedOut)
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == 0)
        #expect(w.waiting == 0)
        #expect(MessagesSessionEndMark.read(w.files.sessionEndMark)?.ended == .banned)
        #expect(w.share.state() == .ended(.banned))
        // A second try asks the server nothing.
        let asked = await w.pair.server.count("", by: Self.sheet)
        #expect(await w.share.send(Self.link, to: [w.ben]).isSignedOut)
        #expect(await w.pair.server.count("", by: Self.sheet) == asked)

        await w.pair.ana.engine.setActive(true)
        try await eventually("Plain agrees") { await w.pair.ana.probe.account == .banned }
        try await eventually("its file says so, the mark is gone") {
            MessagesSessionFile.read(w.files.session)?.ended == .banned && MessagesSessionEndMark.read(w.files.sessionEndMark) == nil
        }
        #expect(w.share.state() == .ended(.banned))
        await w.stop()
    }

    /// Plain closed, the session ended on the server: the sheet's send meets `session_invalid`,
    /// says "Sign in again", and Plain takes the same answer at its next activation.
    @Test func aSessionEndTheSheetHearsFirstReachesPlain() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.expireSessions(of: "ana")
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.signedOut])
        #expect(w.waiting == 0)
        #expect(MessagesSessionEndMark.read(w.files.sessionEndMark)?.ended == .signInAgain)
        #expect(w.share.state() == .ended(.signInAgain))

        await w.pair.ana.engine.setActive(true)
        try await eventually("Plain agrees") { await w.pair.ana.probe.account == .signInAgain }
        try await eventually("its file says so, the mark is gone") {
            MessagesSessionFile.read(w.files.session)?.ended == .signInAgain && MessagesSessionEndMark.read(w.files.sessionEndMark) == nil
        }
        #expect(w.share.state() == .ended(.signInAgain))
        await w.stop()
    }

    /// A ban met at the card picture's upload, the first request: nothing more is asked, the
    /// mark is written, and no bundle goes.
    @Test func aBanMetAtThePicturesUploadStopsTheSend() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.ban("ana", rule: 3)
        let jpeg = try CardBuilderPlatformTests.picture(width: 360, height: 640)
        let content = HandoffRecord.Content(url: Self.post, title: "Reel", text: "look", picture: jpeg, card: Self.postCard)
        let result = await w.share.send(content, to: [w.ben])
        #expect(result.failed.map(\.reason) == [.banned])
        #expect(await w.pair.server.count("/devices", by: Self.sheet) == 0, "nothing after the reserve")
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == 0)
        #expect(MessagesSessionEndMark.read(w.files.sessionEndMark)?.ended == .banned)
        #expect(w.waiting == 0)
        await w.stop()
    }

    /// Another sheet heard the session's end: this one asks the server nothing under it.
    @Test func aMarkAnotherSheetWroteStopsThisOne() async throws {
        let w = try await Self.world(activate: false)
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let token = try #require(try w.pair.ana.secrets.read(.session))
        MessagesSessionEndMark(generation: session.generation, token: token, ended: .signInAgain).publish(in: w.files)
        #expect(w.share.state() == .ended(.signInAgain))
        let result = await w.share.send(Self.link, to: [w.ben])
        #expect(result.isSignedOut)
        #expect(await w.pair.server.count("", by: Self.sheet) == 0)
        await w.stop()
    }

    /// Plain heard the ban but could not write its session file (a full disk): the sheet's mark
    /// stays, so the sheet keeps refusing, until a later pass writes the file.
    @Test func aMarkStaysUntilTheSessionFileSaysIt() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.ban("ana", rule: 3)
        #expect(await w.share.send(Self.link, to: [w.ben]).failed.map(\.reason) == [.banned])
        await w.pair.ana.engine.setSessionFileWriteFails(true)
        await w.pair.ana.engine.setActive(true)
        try await eventually("Plain agrees") { await w.pair.ana.probe.account == .banned }
        try await Task.sleep(for: .milliseconds(300))
        #expect(MessagesSessionFile.read(w.files.session)?.ended == nil, "the write failed")
        #expect(MessagesSessionEndMark.read(w.files.sessionEndMark)?.ended == .banned, "so the mark stays")
        #expect(w.share.state() == .ended(.banned))
        await w.pair.ana.engine.setSessionFileWriteFails(false)
        await w.pair.ana.engine.setActive(false)
        await w.pair.ana.engine.setActive(true)
        try await eventually("written, the mark gone") {
            MessagesSessionFile.read(w.files.session)?.ended == .banned && MessagesSessionEndMark.read(w.files.sessionEndMark) == nil
        }
        await w.stop()
    }

    /// A send under way when another sheet hears the session's end: its next request is not made.
    @Test func aSendUnderWayNoticesAnotherSheetsMark() async throws {
        let w = try await Self.world(activate: false)
        let session = try #require(MessagesSessionFile.read(w.files.session))
        let token = try #require(try w.pair.ana.secrets.read(.session))
        await w.pair.server.hold("/devices")
        let sending = Task { await w.share.send(Self.link, to: [w.ben]) }
        try await eventually("the first list is asked") { await w.pair.server.waitingCount("/devices") == 1 }
        MessagesSessionEndMark(generation: session.generation, token: token, ended: .banned).publish(in: w.files)
        await w.pair.server.release("/devices")
        let result = await sending.value
        #expect(result.failed.map(\.reason) == [.banned])
        #expect(await w.pair.server.count("/devices", by: Self.sheet) == 1, "the second list is not asked")
        #expect(await w.pair.server.count("POST /v1/bundles", by: Self.sheet) == 0)
        #expect(w.waiting == 0)
        await w.stop()
    }

    /// The app removes only the mark it read: one written since stays. A mark's lock held by a
    /// process that died is free at once (the kernel releases a `flock`); one held by a live
    /// process is waited on briefly, never for good.
    @Test func theMarksLockNeverBlocksAndOnlyTheReadMarkGoes() async throws {
        let files = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
        let older = MessagesSessionEndMark(generation: 3, token: Data(repeating: 1, count: 32), ended: .signInAgain)
        let newer = MessagesSessionEndMark(generation: 3, token: Data(repeating: 2, count: 32), ended: .banned)
        older.publish(in: files)
        newer.publish(in: files)
        #expect(!MessagesSessionEndMark.remove(in: files, ifStill: older))
        #expect(MessagesSessionEndMark.read(files.sessionEndMark) == newer)
        #expect(MessagesSessionEndMark.remove(in: files, ifStill: newer))
        #expect(MessagesSessionEndMark.read(files.sessionEndMark) == nil)

        #if os(macOS)
        // Another process takes the lock and keeps it.
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        holder.arguments = ["-k", files.sessionEndMark.path + ".lock", "/bin/sleep", "30"]
        try holder.run()
        defer { if holder.isRunning { holder.terminate() } }
        try await eventually("held by the other process", seconds: 5) { MessagesSessionEndMark.withLock(files, wait: .zero, {}) == nil }
        // Alive: the wait ends, and nothing is written, removed or blocked.
        let start = ContinuousClock.now
        #expect(!older.publish(in: files))
        #expect(!MessagesSessionEndMark.remove(in: files, ifStill: newer))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(MessagesSessionEndMark.read(files.sessionEndMark) == nil, "nothing written without the lock")
        // Killed: the lock is free at once.
        kill(holder.processIdentifier, SIGKILL)
        holder.waitUntilExit()
        #expect(newer.publish(in: files))
        #expect(MessagesSessionEndMark.remove(in: files, ifStill: newer))
        #endif
    }

    /// The mark could not be written (another process held its lock): the sheet that heard the
    /// end still stops, for this and every later pick.
    @Test func aSheetThatHeardTheEndStopsWithoutTheMark() async throws {
        let w = try await Self.world(activate: false)
        await w.pair.server.ban("ana", rule: 3)
        // The mark's place is taken by a folder: no mark can be written there.
        try FileManager.default.createDirectory(at: w.files.sessionEndMark.appending(path: "x"), withIntermediateDirectories: true)
        let first = await w.share.send(Self.link, to: [w.ben])
        #expect(first.failed.map(\.reason) == [.banned])
        #expect(MessagesSessionEndMark.read(w.files.sessionEndMark) == nil)
        #expect(w.share.state() == .ended(.banned))
        let asked = await w.pair.server.count("", by: Self.sheet)
        #expect(await w.share.send(Self.link, to: [w.ben]).isSignedOut)
        #expect(await w.pair.server.count("", by: Self.sheet) == asked)
        await w.stop()
    }

    /// A mark for another token (an earlier sign-in) says nothing: the sheet lists, and Plain
    /// removes it without asking the server.
    @Test func aMarkOfAnotherSessionIsIgnoredAndRemoved() async throws {
        let w = try await Self.world(activate: false)
        let session = try #require(MessagesSessionFile.read(w.files.session))
        try MessagesSessionEndMark(generation: session.generation, token: Data(repeating: 7, count: 32), ended: .banned).write(to: w.files.sessionEndMark)
        _ = try await Self.targets(w.share, count: 1)
        await w.pair.ana.engine.setActive(true)
        try await eventually("removed") { MessagesSessionEndMark.read(w.files.sessionEndMark) == nil }
        #expect(await w.pair.server.count("GET /v1/account/status") == 0)
        #expect(MessagesSessionFile.read(w.files.session)?.ended == nil)
        await w.stop()
    }

    /// The file a build before `ended` wrote reads as a working session; a value this build
    /// does not know reads as ended.
    @Test func theSessionFileReadsOldAndUnknownEnds() throws {
        let files = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: files.root, withIntermediateDirectories: true)
        try Data(#"{"generation":4,"signed_in":true,"v":1}"#.utf8).write(to: files.session)
        #expect(MessagesSessionFile.read(files.session) == MessagesSessionFile(signedIn: true, generation: 4, accountID: nil, deviceID: nil))
        try Data(#"{"ended":"later","generation":4,"signed_in":true,"v":1}"#.utf8).write(to: files.session)
        #expect(MessagesSessionFile.read(files.session)?.ended == .signInAgain)
    }

    /// Design §13 [r25]: a Share extension record written under session generation N is refused
    /// once another account has signed in at a later generation — both by the service's importer
    /// (returns 0) and by the engine's `enqueueHandoff` directly — leaving nothing in B's outbox.
    @MainActor @Test func aRecordFromAnEarlierSessionIsNotImportedIntoTheNext() async throws {
        let files = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
        let server = FakeServer()
        let clock = TestClock()

        let carla = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
        let benOther = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
        let device = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now }, shared: files)
        try await carla.signUp(name: "carla", handle: "carla")
        try await benOther.signUp(name: "ben", handle: "ben")
        try await device.signUp(name: "ana", handle: "ana")
        await carla.engine.setActive(true)
        await benOther.engine.setActive(true)
        await device.engine.setActive(true)

        let anaID = await device.accountID
        let benID = await benOther.accountID
        let benAccount = try #require(ID16(uuidString: benID))
        let group = try await carla.engine.createGroup(name: "Shared", memberAccountIDs: [anaID, benID])
        _ = await carla.send("hi", in: group)
        try await eventually("Ana sees the group") {
            let chats = await device.probe.conversations, asks = await device.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await device.probe.requests.contains(where: { $0.id == group }) {
            try await device.engine.accept(requestID: group)
        }
        try await eventually("Ben's other phone sees the group") {
            let chats = await benOther.probe.conversations, asks = await benOther.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await benOther.probe.requests.contains(where: { $0.id == group }) {
            try await benOther.engine.accept(requestID: group)
        }

        // Record written under Ana's session generation N targeting the shared group.
        let anaSession = try #require(MessagesSessionFile.read(files.session))
        let record = HandoffRecord(
            clientID: Identifiers.makeClientID(nowMs: clock.now),
            generation: anaSession.generation,
            accountID: anaSession.accountID,
            deviceID: anaSession.deviceID,
            conversationID: try #require(ID16(uuidString: group)),
            content: .init(url: URL(string: "https://example.com/from-ana"), title: "Ana", text: "from ana"),
            createdAt: clock.now
        )
        try HandoffStore(files: files).publish(record)

        // Switch the device from Ana to Ben (advancing the session file generation).
        try await within("ana sign out") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }

        let benKey = try #require(try benOther.secrets.accountKey(benAccount))
        try device.secrets.store(benKey, account: benAccount)
        try await within("ben sign in") { try await device.engine.signInForDevelopment(name: "ben") }
        try await eventually("ben ready") { await device.probe.account.isReady }
        await device.engine.setActive(true)
        _ = await carla.send("for ben", in: group)
        try await eventually("Ben has the shared group") { await device.texts(in: group).contains("for ben") }
        try await device.engine.closeForTest()

        let benSession = try #require(MessagesSessionFile.read(files.session))
        #expect(benSession.signedIn && benSession.generation > anaSession.generation)

        // Direct engine call with the earlier generation must refuse (even though Ben knows `group`).
        let direct = await device.engine.enqueueHandoff(
            clientID: record.clientID.uuidString,
            message: record.content.message,
            conversationID: group,
            createdAt: Date(),
            generation: record.generation,
            accountID: record.accountID?.uuidString,
            deviceID: record.deviceID?.uuidString
        )
        #expect(!direct)

        // Full service import must also import 0 records.
        let service = MessagesService(backend: device.engine)
        try await eventually("service ready") { await MainActor.run { service.account.isReady } }
        let imported = await service.importHandoff(environment: Self.environment(files), outbox: device.engine, cards: nil)
        #expect(imported == 0)

        let benStore = try #require(await device.engine.store)
        let outboxCount = try await benStore.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? 0
        }
        #expect(outboxCount == 0)
        #expect(await device.texts(in: group).contains { $0.contains("from ana") } == false)

        for d in [carla, benOther, device] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// C7 (design §2, §13 [r25]): when `Messages/session` is deleted and recreated so account B
    /// receives the same generation number as account A's pending handoff targeting a shared group,
    /// B rejects A's record (and any old-format record lacking provenance) on both `enqueueHandoff`
    /// overloads and in `MessagesService.importHandoff`.
    @MainActor @Test(.timeLimit(.minutes(2)))
    func aRecordFromAccountAWithRecreatedMatchingGenerationIsNotImportedByB() async throws {
        let files = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
        let server = FakeServer()
        let clock = TestClock()

        let carla = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
        let benOther = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
        let device = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now }, shared: files)
        try await carla.signUp(name: "carla", handle: "carla")
        try await benOther.signUp(name: "ben", handle: "ben")
        try await device.signUp(name: "ana", handle: "ana")
        await carla.engine.setActive(true)
        await benOther.engine.setActive(true)
        await device.engine.setActive(true)

        let anaID = await device.accountID
        let benID = await benOther.accountID
        let benAccount = try #require(ID16(uuidString: benID))
        let group = try await carla.engine.createGroup(name: "Shared", memberAccountIDs: [anaID, benID])
        let groupID = try #require(ID16(uuidString: group))
        _ = await carla.send("hi", in: group)
        try await eventually("Ana sees the group") {
            let chats = await device.probe.conversations, asks = await device.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await device.probe.requests.contains(where: { $0.id == group }) {
            try await device.engine.accept(requestID: group)
        }
        try await eventually("Ben's other phone sees the group") {
            let chats = await benOther.probe.conversations, asks = await benOther.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await benOther.probe.requests.contains(where: { $0.id == group }) {
            try await benOther.engine.accept(requestID: group)
        }

        // Write A's handoff record at A's generation (1) with A's account and device provenance,
        // plus an old-format record (no `account_id`/`device_id`) at that same generation.
        let anaSession = try #require(MessagesSessionFile.read(files.session))
        let anaAccountID = try #require(anaSession.accountID)
        let anaDeviceID = try #require(anaSession.deviceID)
        #expect(anaSession.generation == 1)

        let handoffStore = HandoffStore(files: files)
        let record = HandoffRecord(
            clientID: Identifiers.makeClientID(nowMs: clock.now),
            generation: anaSession.generation,
            accountID: anaAccountID,
            deviceID: anaDeviceID,
            conversationID: groupID,
            content: .init(url: URL(string: "https://example.com/same-gen-ana"), title: "Ana", text: "same gen from ana"),
            createdAt: clock.now
        )
        try handoffStore.publish(record)

        let legacyID = Identifiers.makeClientID(nowMs: clock.now)
        let legacyJSON = Data(
            #"{"client_id":"\#(legacyID.uuidString)","conversation_id":"\#(groupID.uuidString)","created_at":\#(clock.now),"generation":\#(anaSession.generation),"text":"legacy unknown provenance","v":1}"#.utf8
        )
        let parsedLegacy = try #require(HandoffRecord.parse(legacyJSON))
        #expect(parsedLegacy.accountID == nil && parsedLegacy.deviceID == nil)
        let legacyDir = handoffStore.directory.appending(path: legacyID.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try legacyJSON.write(to: legacyDir.appending(path: HandoffStore.recordName))
        try Data().write(to: legacyDir.appending(path: HandoffStore.lockName))

        // Sign out A, then delete the shared session file so B recreates it starting again at generation 1.
        try await within("ana sign out") { try await device.engine.signOut() }
        try await within("ana leaving") { _ = await device.engine.leavingTask?.value }
        try await eventually("signed out") { await device.probe.account == .signedOut }
        try? FileManager.default.removeItem(at: files.session)
        #expect(MessagesSessionFile.read(files.session) == nil)

        let benKey = try #require(try benOther.secrets.accountKey(benAccount))
        try device.secrets.store(benKey, account: benAccount)
        try await within("ben sign in after shared session file removed") {
            try await device.engine.signInForDevelopment(name: "ben")
        }
        try await eventually("ben ready") { await device.probe.account.isReady }
        await device.engine.setActive(true)
        _ = await carla.send("for ben", in: group)
        try await eventually("Ben has the shared group") { await device.texts(in: group).contains("for ben") }
        try await device.engine.closeForTest()

        let benSession = try #require(MessagesSessionFile.read(files.session))
        #expect(benSession.signedIn)
        #expect(benSession.generation == anaSession.generation, "recreated session file must match A's generation")
        #expect(benSession.accountID == benAccount)
        #expect(benSession.accountID != anaAccountID)
        #expect(benSession.deviceID != anaDeviceID)

        // Both `enqueueHandoff` overloads reject A's provenance even when generation matches B's.
        let directNoPicture = try await within("enqueueHandoff without picture rejects A") {
            await device.engine.enqueueHandoff(
                clientID: record.clientID.uuidString,
                message: record.content.message,
                conversationID: group,
                createdAt: Date(),
                generation: benSession.generation,
                accountID: anaAccountID.uuidString,
                deviceID: anaDeviceID.uuidString,
                sealed: nil,
                sent: nil
            )
        }
        let directWithPicture = try await within("enqueueHandoff with picture rejects A") {
            await device.engine.enqueueHandoff(
                clientID: record.clientID.uuidString,
                message: record.content.message,
                conversationID: group,
                createdAt: Date(),
                generation: benSession.generation,
                accountID: anaAccountID.uuidString,
                deviceID: anaDeviceID.uuidString,
                sealed: nil,
                sent: nil,
                picture: nil
            )
        }
        // Missing provenance (old-format) and mismatched device on B's own account are also rejected.
        let missingNoPicture = try await within("enqueueHandoff without picture rejects missing provenance") {
            await device.engine.enqueueHandoff(
                clientID: legacyID.uuidString,
                message: parsedLegacy.content.message,
                conversationID: group,
                createdAt: Date(),
                generation: benSession.generation,
                accountID: nil,
                deviceID: nil,
                sealed: nil,
                sent: nil
            )
        }
        let missingWithPicture = try await within("enqueueHandoff with picture rejects missing provenance") {
            await device.engine.enqueueHandoff(
                clientID: legacyID.uuidString,
                message: parsedLegacy.content.message,
                conversationID: group,
                createdAt: Date(),
                generation: benSession.generation,
                accountID: nil,
                deviceID: nil,
                sealed: nil,
                sent: nil,
                picture: nil
            )
        }
        let wrongDevice = try await within("enqueueHandoff rejects wrong device for B") {
            await device.engine.enqueueHandoff(
                clientID: record.clientID.uuidString,
                message: record.content.message,
                conversationID: group,
                createdAt: Date(),
                generation: benSession.generation,
                accountID: benAccount.uuidString,
                deviceID: anaDeviceID.uuidString,
                sealed: nil,
                sent: nil,
                picture: nil
            )
        }
        #expect(!directNoPicture)
        #expect(!directWithPicture)
        #expect(!missingNoPicture)
        #expect(!missingWithPicture)
        #expect(!wrongDevice)

        // Full service import rejects and deletes A's mismatched-provenance record while keeping
        // the legacy record unimported on disk until normal expiry (C7, A6).
        let service = MessagesService(backend: device.engine)
        try await eventually("service ready") { await MainActor.run { service.account.isReady } }
        let imported = try await within("service import rejects matching-generation foreign handoff") {
            await service.importHandoff(environment: Self.environment(files), outbox: device.engine, cards: nil, nowMs: clock.now)
        }
        #expect(imported == 0)
        #expect(handoffStore.waitingCount == 1)
        #expect(FileManager.default.fileExists(atPath: legacyDir.path))

        let benStore = try #require(await device.engine.store)
        let outboxCount = try await benStore.read { db in
            try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? 0
        }
        #expect(outboxCount == 0)
        let benTexts = await device.texts(in: group)
        #expect(!benTexts.contains { $0.contains("same gen from ana") })
        #expect(!benTexts.contains { $0.contains("legacy unknown provenance") })

        // Once the legacy record reaches expiry, the next import pass removes it without sending.
        clock.advance(31 * 86_400)
        let expiredImport = try await within("expired legacy record removed at expiry") {
            await service.importHandoff(environment: Self.environment(files), outbox: device.engine, cards: nil, nowMs: clock.now)
        }
        #expect(expiredImport == 0)
        #expect(handoffStore.waitingCount == 0)

        for d in [carla, benOther, device] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    private final class ReadFailureSwitch: Sendable {
        private let state = Mutex(true)

        var fails: Bool {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    private actor ImportGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var isHeld = false

        func hold() async {
            if released { return }
            isHeld = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
            isHeld = false
        }
    }

    /// Legacy (no-provenance) pre-update records are NEVER imported and NEVER deleted at import —
    /// for the same account, a different account, or while signed out — and are removed only when
    /// normal 30-day record expiry elapses. Known-provenance mismatches are still deleted immediately.
    @MainActor @Test(.timeLimit(.minutes(2)))
    func legacyHandoffRecordIsNotImportedOrDeletedUntilExpiry() async throws {
        // 1. Same account (Ana upgrades), signed out, then other account (Ben in shared group),
        // then expiry on the ready import path.
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-legacy-ready-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let files = ShareSnapshotTests.folder()
            defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
            let server = FakeServer()
            let clock = TestClock()
            let phoneSecrets = InMemorySecretStore()
            let phoneCloud = InMemorySecretStore()

            let carla = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
            let benOther = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
            // Keep `shared: nil` during setup so no engine boots on `files` before the upgraded build.
            let preUpdate = await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", secrets: phoneSecrets, directory: directory,
                now: { clock.now }, shared: nil, cloud: phoneCloud
            )
            try await carla.signUp(name: "carla", handle: "carla")
            try await benOther.signUp(name: "ben", handle: "ben")
            try await preUpdate.signUp(name: "ana", handle: "ana")
            await carla.engine.setActive(true)
            await benOther.engine.setActive(true)
            await preUpdate.engine.setActive(true)

            let anaAccount = try #require(ID16(uuidString: await preUpdate.accountID))
            let benAccount = try #require(ID16(uuidString: await benOther.accountID))
            let group = try await carla.engine.createGroup(name: "Shared", memberAccountIDs: [anaAccount.uuidString, benAccount.uuidString])
            let groupID = try #require(ID16(uuidString: group))
            _ = await carla.send("welcome", in: group)
            try await eventually("Ana sees shared group") {
                let chats = await preUpdate.probe.conversations, asks = await preUpdate.probe.requests
                return chats.contains { $0.id == group } || asks.contains { $0.id == group }
            }
            if await preUpdate.probe.requests.contains(where: { $0.id == group }) {
                try await preUpdate.engine.accept(requestID: group)
            }
            try await eventually("Ben other phone sees shared group") {
                let chats = await benOther.probe.conversations, asks = await benOther.probe.requests
                return chats.contains { $0.id == group } || asks.contains { $0.id == group }
            }
            if await benOther.probe.requests.contains(where: { $0.id == group }) {
                try await benOther.engine.accept(requestID: group)
            }
            let anaOwn = await preUpdate.engine.own
            let anaDevice = try #require(anaOwn?.device)
            try await preUpdate.engine.closeForTest()
            await preUpdate.engine.closeStore()
            await preUpdate.probe.stop()

            // Construct genuinely pre-update App Group storage directly without any prior engine
            // boot on `files`: A's persisted shared session file, A's no-provenance legacy record,
            // and NO historical `legacy-handoff-owner` marker (R4-C2/A2).
            let preUpdateGeneration: UInt64 = 1
            try MessagesSessionFile(
                signedIn: true, generation: preUpdateGeneration, accountID: anaAccount, deviceID: anaDevice
            ).write(to: files.session)
            let legacyOwnerMarker = files.root.appending(path: "legacy-handoff-owner")
            try? FileManager.default.removeItem(at: legacyOwnerMarker)
            #expect(!FileManager.default.fileExists(atPath: legacyOwnerMarker.path))

            // Pre-update legacy record (no `account_id`, no `device_id`) waiting in `Handoff/`.
            let handoffStore = HandoffStore(files: files)
            let legacyID = Identifiers.makeClientID(nowMs: clock.now)
            let legacyJSON = Data(
                #"{"client_id":"\#(legacyID.uuidString)","conversation_id":"\#(groupID.uuidString)","created_at":\#(clock.now),"generation":\#(preUpdateGeneration),"text":"ana legacy","v":1}"#.utf8
            )
            let legacyDir = handoffStore.directory.appending(path: legacyID.uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            try legacyJSON.write(to: legacyDir.appending(path: HandoffStore.recordName))
            try Data().write(to: legacyDir.appending(path: HandoffStore.lockName))
            #expect(handoffStore.waitingCount == 1)

            // Same account (Ana) launches the updated build: legacy record is neither imported nor deleted.
            let upgraded = await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", secrets: phoneSecrets, directory: directory,
                now: { clock.now }, shared: files, cloud: phoneCloud
            )
            let service = MessagesService(backend: upgraded.engine)
            try await eventually("Ana service ready") { await MainActor.run { service.account.isReady } }
            let anaSession = try #require(MessagesSessionFile.read(files.session))
            #expect(anaSession.generation == preUpdateGeneration)
            let sameAccountImport = try await within("same account does not import or delete legacy record") {
                await service.importHandoff(environment: Self.environment(files), outbox: upgraded.engine, cards: nil, nowMs: clock.now)
            }
            #expect(sameAccountImport == 0)
            #expect(handoffStore.waitingCount == 1)
            #expect(FileManager.default.fileExists(atPath: legacyDir.path))
            let anaStore = try #require(await upgraded.engine.store)
            let anaOutbox = try await anaStore.read { db in try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? -1 }
            #expect(anaOutbox == 0)
            #expect(!(await upgraded.texts(in: group).contains("ana legacy")))

            // Add a known-provenance record from Ana, sign out Ana, and verify signed-out keeps both unexpired records.
            try handoffStore.publish(HandoffRecord(
                clientID: Identifiers.makeClientID(nowMs: clock.now),
                generation: anaSession.generation, accountID: anaAccount, deviceID: anaDevice,
                conversationID: groupID, content: .init(url: nil, text: "ana known"), createdAt: clock.now
            ))
            #expect(handoffStore.waitingCount == 2)

            try await within("sign out Ana") { try await upgraded.engine.signOut() }
            try await within("Ana leaving finishes") { _ = await upgraded.engine.leavingTask?.value }
            try await eventually("signed out") { await MainActor.run { service.account == .signedOut } }
            let signedOutImport = try await within("signed out keeps unexpired legacy record") {
                await service.importHandoff(environment: Self.environment(files), outbox: upgraded.engine, cards: nil, nowMs: clock.now)
            }
            #expect(signedOutImport == 0)
            #expect(handoffStore.waitingCount == 2)
            #expect(FileManager.default.fileExists(atPath: legacyDir.path))

            // Other account (Ben) signs in on the shared group: known-provenance Ana record is
            // deleted immediately; legacy record is neither imported nor deleted until expiry.
            let benKey = try #require(try benOther.secrets.accountKey(benAccount))
            try phoneCloud.store(benKey, account: benAccount)
            try await within("sign in Ben") { try await upgraded.engine.signInForDevelopment(name: "ben") }
            try await eventually("Ben ready") { await MainActor.run { service.account.isReady } }
            await upgraded.engine.setActive(true)
            _ = await carla.send("hi ben", in: group)
            try await eventually("Ben has shared group") { await upgraded.texts(in: group).contains("hi ben") }

            let otherAccountImport = try await within("other account does not import or delete legacy record") {
                await service.importHandoff(environment: Self.environment(files), outbox: upgraded.engine, cards: nil, nowMs: clock.now)
            }
            #expect(otherAccountImport == 0)
            #expect(handoffStore.waitingCount == 1)
            #expect(FileManager.default.fileExists(atPath: legacyDir.path))
            let benStore = try #require(await upgraded.engine.store)
            let benOutbox = try await benStore.read { db in try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? -1 }
            #expect(benOutbox == 0)
            #expect(!(await upgraded.texts(in: group).contains("ana legacy")))
            #expect(!(await upgraded.texts(in: group).contains("ana known")))

            // Removed only at expiry on the ready path.
            clock.advance(31 * 86_400)
            let expiredImport = try await within("expired legacy record removed after 30 days") {
                await service.importHandoff(environment: Self.environment(files), outbox: upgraded.engine, cards: nil, nowMs: clock.now)
            }
            #expect(expiredImport == 0)
            #expect(handoffStore.waitingCount == 0)
            #expect(!FileManager.default.fileExists(atPath: legacyDir.path))

            for d in [carla, benOther, upgraded] {
                await d.engine.setActive(false)
                await d.probe.stop()
            }
        }

        // 2. Signed-out before and past expiry: never imported, removed only at expiry.
        do {
            let directory = FileManager.default.temporaryDirectory.appending(path: "plain-legacy-signed-out-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let files = ShareSnapshotTests.folder()
            defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
            let server = FakeServer()
            let clock = TestClock()

            let handoffStore = HandoffStore(files: files)
            let legacyID = Identifiers.makeClientID(nowMs: clock.now)
            let legacyJSON = Data(
                #"{"client_id":"\#(legacyID.uuidString)","conversation_id":"\#(ID16.random().uuidString)","created_at":\#(clock.now),"generation":1,"text":"signed out legacy","v":1}"#.utf8
            )
            let legacyDir = handoffStore.directory.appending(path: legacyID.uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
            try legacyJSON.write(to: legacyDir.appending(path: HandoffStore.recordName))
            try Data().write(to: legacyDir.appending(path: HandoffStore.lockName))
            #expect(handoffStore.waitingCount == 1)

            let phone = await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", directory: directory,
                now: { clock.now }, shared: files, cloud: InMemorySecretStore()
            )
            let service = MessagesService(backend: phone.engine)
            try await eventually("service signed out") { await MainActor.run { service.account == .signedOut } }
            let whileSignedOut = try await within("import while signed out keeps non-expired legacy record") {
                await service.importHandoff(environment: Self.environment(files), outbox: phone.engine, cards: nil, nowMs: clock.now)
            }
            #expect(whileSignedOut == 0)
            #expect(handoffStore.waitingCount == 1)
            #expect(FileManager.default.fileExists(atPath: legacyDir.path))

            clock.advance(31 * 86_400)
            let expiredWhileSignedOut = try await within("expired legacy record removed while signed out") {
                await service.importHandoff(environment: Self.environment(files), outbox: phone.engine, cards: nil, nowMs: clock.now)
            }
            #expect(expiredWhileSignedOut == 0)
            #expect(handoffStore.waitingCount == 0)
            #expect(!FileManager.default.fileExists(atPath: legacyDir.path))

            await phone.probe.stop()
        }
    }

    /// R3-C2 / R3-A1: after switching accounts A -> B on a shared group and cold-restarting as B
    /// on the same folder, Keychain, and shared App Group container, pre-update legacy (no-provenance)
    /// handoff records — whether carrying A's generation or B's current generation — are NEVER
    /// claimed/migrated to B or imported on restart, and are removed only at 30-day expiry.
    @MainActor @Test(.timeLimit(.minutes(2)))
    func legacyHandoffRecordNeverImportedByAccountBAfterSwitchAndRestart() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-r3-c2-switch-restart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
        let server = FakeServer()
        let clock = TestClock()
        let phoneSecrets = InMemorySecretStore()
        let phoneCloud = InMemorySecretStore()

        let carla = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
        let benOther = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", now: { clock.now })
        // Keep `shared: nil` through A's launch and direct switch A -> B so no prior engine boot
        // ever publishes a historical `legacy-handoff-owner` marker into `files` before B restarts.
        let phone = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: phoneSecrets, directory: directory,
            now: { clock.now }, shared: nil, cloud: phoneCloud
        )
        try await carla.signUp(name: "carla", handle: "carla")
        try await benOther.signUp(name: "ben", handle: "ben")
        try await phone.signUp(name: "ana", handle: "ana")
        await carla.engine.setActive(true)
        await benOther.engine.setActive(true)
        await phone.engine.setActive(true)

        let anaAccount = try #require(ID16(uuidString: await phone.accountID))
        let benAccount = try #require(ID16(uuidString: await benOther.accountID))
        let group = try await carla.engine.createGroup(name: "Shared", memberAccountIDs: [anaAccount.uuidString, benAccount.uuidString])
        let groupID = try #require(ID16(uuidString: group))
        _ = await carla.send("welcome", in: group)
        try await eventually("Ana sees shared group") {
            let chats = await phone.probe.conversations, asks = await phone.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await phone.probe.requests.contains(where: { $0.id == group }) {
            try await phone.engine.accept(requestID: group)
        }
        try await eventually("Ben other phone sees shared group") {
            let chats = await benOther.probe.conversations, asks = await benOther.probe.requests
            return chats.contains { $0.id == group } || asks.contains { $0.id == group }
        }
        if await benOther.probe.requests.contains(where: { $0.id == group }) {
            try await benOther.engine.accept(requestID: group)
        }

        // Direct account switch A -> B on the same device.
        let benKey = try #require(try benOther.secrets.accountKey(benAccount))
        try phoneCloud.store(benKey, account: benAccount)
        await #expect(throws: MessagesError.differentAccount) {
            try await phone.engine.signInForDevelopment(name: "ben")
        }
        try await within("confirm switch A -> B") {
            try await phone.engine.confirmAccountSwitch()
        }
        try await eventually("Ben ready after switch") { await phone.probe.account.isReady }
        await phone.engine.setActive(true)
        _ = await carla.send("hi ben", in: group)
        try await eventually("Ben has shared group after switch") { await phone.texts(in: group).contains("hi ben") }
        let benOwn = await phone.engine.own
        let benDevice = try #require(benOwn?.device)
        try await phone.engine.closeForTest()
        await phone.engine.closeStore()
        await phone.probe.stop()

        // Construct genuinely pre-update App Group storage directly before B cold-restarts:
        // B's persisted shared session at generation 2, A's no-provenance record at generation 1,
        // a no-provenance record matching B's generation 2, and NO historical `legacy-handoff-owner`
        // marker (R4-C2/A2: restoring the removed owner-marker migration would claim ownership for B
        // and import the matching-generation record on restart).
        let anaGeneration: UInt64 = 1
        let benGeneration: UInt64 = 2
        try MessagesSessionFile(
            signedIn: true, generation: benGeneration, accountID: benAccount, deviceID: benDevice
        ).write(to: files.session)
        let legacyOwnerMarker = files.root.appending(path: "legacy-handoff-owner")
        try? FileManager.default.removeItem(at: legacyOwnerMarker)
        #expect(!FileManager.default.fileExists(atPath: legacyOwnerMarker.path))

        let handoffStore = HandoffStore(files: files)
        let legacyAnaGenID = Identifiers.makeClientID(nowMs: clock.now)
        let legacyAnaGenDir = handoffStore.directory.appending(path: legacyAnaGenID.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacyAnaGenDir, withIntermediateDirectories: true)
        try Data(
            #"{"client_id":"\#(legacyAnaGenID.uuidString)","conversation_id":"\#(groupID.uuidString)","created_at":\#(clock.now),"generation":\#(anaGeneration),"text":"ana legacy gen","v":1}"#.utf8
        ).write(to: legacyAnaGenDir.appending(path: HandoffStore.recordName))
        try Data().write(to: legacyAnaGenDir.appending(path: HandoffStore.lockName))

        let legacyBenGenID = Identifiers.makeClientID(nowMs: clock.now + 1)
        let legacyBenGenDir = handoffStore.directory.appending(path: legacyBenGenID.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacyBenGenDir, withIntermediateDirectories: true)
        try Data(
            #"{"client_id":"\#(legacyBenGenID.uuidString)","conversation_id":"\#(groupID.uuidString)","created_at":\#(clock.now),"generation":\#(benGeneration),"text":"matching gen legacy","v":1}"#.utf8
        ).write(to: legacyBenGenDir.appending(path: HandoffStore.recordName))
        try Data().write(to: legacyBenGenDir.appending(path: HandoffStore.lockName))
        #expect(handoffStore.waitingCount == 2)

        // Cold restart as B on the same folder, Keychain, and pre-update App Group container.
        let restarted = await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: phoneSecrets, directory: directory,
            now: { clock.now }, shared: files, cloud: phoneCloud
        )
        let service = MessagesService(backend: restarted.engine)
        try await eventually("restarted Ben service ready") { await MainActor.run { service.account.isReady } }
        let restartedSession = try #require(MessagesSessionFile.read(files.session))
        #expect(restartedSession.generation == benGeneration)
        await restarted.engine.setActive(true)

        let importedOnRestart = try await within("cold-restarted Ben must not import or delete legacy records") {
            await service.importHandoff(environment: Self.environment(files), outbox: restarted.engine, cards: nil, nowMs: clock.now)
        }
        #expect(importedOnRestart == 0)
        #expect(handoffStore.waitingCount == 2)
        #expect(FileManager.default.fileExists(atPath: legacyAnaGenDir.path))
        #expect(FileManager.default.fileExists(atPath: legacyBenGenDir.path))
        let benStore = try #require(await restarted.engine.store)
        let benOutbox = try await benStore.read { db in try db.int("SELECT count(*) FROM outbox WHERE kind = 0") ?? -1 }
        #expect(benOutbox == 0)
        #expect(!(await restarted.texts(in: group).contains("ana legacy gen")))
        #expect(!(await restarted.texts(in: group).contains("matching gen legacy")))
        #expect(!(await carla.texts(in: group).contains("ana legacy gen")))
        #expect(!(await carla.texts(in: group).contains("matching gen legacy")))

        // Removed only once the normal 30-day expiry elapses.
        clock.advance(31 * 86_400)
        let expiredImport = try await within("expired legacy records removed after 30 days on restarted B") {
            await service.importHandoff(environment: Self.environment(files), outbox: restarted.engine, cards: nil, nowMs: clock.now)
        }
        #expect(expiredImport == 0)
        #expect(handoffStore.waitingCount == 0)
        #expect(!FileManager.default.fileExists(atPath: legacyAnaGenDir.path))
        #expect(!FileManager.default.fileExists(atPath: legacyBenGenDir.path))

        for d in [carla, benOther, restarted] {
            await d.engine.setActive(false)
            await d.probe.stop()
        }
    }

    /// C3 / A2: a duplicate handoff import for an already-committed message must NEVER register
    /// early cancellable ownership in `pendingAdmissions`. While the duplicate import is held before
    /// durable identity resolution, Undo Send and Delete Locally each act on the real committed row,
    /// and resuming the duplicate import neither resurrects the row nor enqueues a send.
    @Test(.timeLimit(.minutes(2)))
    func heldDuplicateHandoffImportDoesNotInterceptUndoSendOrDelete() async throws {
        let w = try await Self.world(activate: false)
        let files = w.files
        let engine = w.pair.ana.engine
        let conversation = w.pair.conversation
        let clock = w.pair.clock
        let session = try #require(MessagesSessionFile.read(files.session))
        let accountID = try #require(session.accountID)
        let deviceID = try #require(session.deviceID)
        let dmID = try #require(ID16(uuidString: conversation))
        let store = try #require(await engine.store)
        let handoffStore = HandoffStore(files: files)

        // 1. Held duplicate handoff import + Undo Send.
        do {
            let nowMs = clock.now
            let undoID = Identifiers.makeClientID(nowMs: nowMs)
            let undoRecord = HandoffRecord(
                clientID: undoID, generation: session.generation, accountID: accountID, deviceID: deviceID,
                conversationID: dmID, content: .init(url: nil, text: "dup-undo"), createdAt: nowMs
            )
            try handoffStore.publish(undoRecord)
            // First commit succeeds, leaving the handoff folder on disk (simulating a crash before delete).
            let committed = try await within("first commit of undo handoff") {
                await MessagesService.enqueue(undoRecord, into: engine, builder: nil)
            }
            #expect(committed == true)
            #expect(w.waiting == 1)
            let initialCounts = try await store.read { db -> (Int64, Int64) in
                let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [undoID.bytes]) ?? -1
                let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [undoID.bytes]) ?? -1
                return (m, o)
            }
            #expect(initialCounts.0 == 1 && initialCounts.1 == 1)

            let gate = ImportGate()
            await engine.setSendReadHookForTest { stage in
                if stage == .store { await gate.hold() }
            }
            let dupImportTask = Task {
                await handoffStore.importAll(
                    generation: session.generation, accountID: accountID, deviceID: deviceID, nowMs: nowMs
                ) { record in
                    await MessagesService.enqueue(record, into: engine, builder: nil)
                }
            }
            do {
                try await eventually("duplicate undo import held before DB check") { await gate.isHeld }
                #expect(await engine.pendingAdmissionCount == 0, "handoff import must not register pending admission")

                let undone = try await within("undo acts on real row during held duplicate import") {
                    try await engine.unsendOutcome(messageID: undoID.uuidString, conversationID: conversation)
                }
                #expect(undone == true)
                let afterUndo = try await store.read { db -> (Int64, Int64) in
                    let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [undoID.bytes]) ?? -1
                    let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [undoID.bytes]) ?? -1
                    return (m, o)
                }
                #expect(afterUndo.0 == 0 && afterUndo.1 == 0, "Undo must remove the durable message and outbox before duplicate import resumes")
            } catch {
                await gate.release()
                await engine.setSendReadHookForTest(nil)
                dupImportTask.cancel()
                await w.stop()
                throw error
            }
            await gate.release()
            await engine.setSendReadHookForTest(nil)
            let dupImported = try await within("duplicate undo import finishes idempotently") { await dupImportTask.value }
            #expect(dupImported == 1)
            #expect(w.waiting == 0)
            let afterResume = try await store.read { db -> (Int64, Int64) in
                let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [undoID.bytes]) ?? -1
                let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [undoID.bytes]) ?? -1
                return (m, o)
            }
            #expect(afterResume.0 == 0 && afterResume.1 == 0, "resumed duplicate import must not resurrect an undone message")
        }

        // 2. Held duplicate handoff import + Delete Locally.
        do {
            let nowMs = clock.now + 1
            let deleteID = Identifiers.makeClientID(nowMs: nowMs)
            let deleteRecord = HandoffRecord(
                clientID: deleteID, generation: session.generation, accountID: accountID, deviceID: deviceID,
                conversationID: dmID, content: .init(url: nil, text: "dup-delete"), createdAt: nowMs
            )
            try handoffStore.publish(deleteRecord)
            let committed = try await within("first commit of delete handoff") {
                await MessagesService.enqueue(deleteRecord, into: engine, builder: nil)
            }
            #expect(committed == true)
            #expect(w.waiting == 1)
            let initialCounts = try await store.read { db -> (Int64, Int64) in
                let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [deleteID.bytes]) ?? -1
                let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [deleteID.bytes]) ?? -1
                return (m, o)
            }
            #expect(initialCounts.0 == 1 && initialCounts.1 == 1)

            let gate = ImportGate()
            await engine.setSendReadHookForTest { stage in
                if stage == .store { await gate.hold() }
            }
            let dupImportTask = Task {
                await handoffStore.importAll(
                    generation: session.generation, accountID: accountID, deviceID: deviceID, nowMs: nowMs
                ) { record in
                    await MessagesService.enqueue(record, into: engine, builder: nil)
                }
            }
            do {
                try await eventually("duplicate delete import held before DB check") { await gate.isHeld }
                #expect(await engine.pendingAdmissionCount == 0, "handoff import must not register pending admission")

                let deleted = try await within("delete acts on real row during held duplicate import") {
                    await engine.deleteLocallyOutcome(messageID: deleteID.uuidString, conversationID: conversation)
                }
                #expect(deleted == true)
                let afterDelete = try await store.read { db -> (Int64, Int64) in
                    let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [deleteID.bytes]) ?? -1
                    let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [deleteID.bytes]) ?? -1
                    return (m, o)
                }
                #expect(afterDelete.0 == 0 && afterDelete.1 == 0, "Delete must remove the durable message and outbox before duplicate import resumes")
            } catch {
                await gate.release()
                await engine.setSendReadHookForTest(nil)
                dupImportTask.cancel()
                await w.stop()
                throw error
            }
            await gate.release()
            await engine.setSendReadHookForTest(nil)
            let dupImported = try await within("duplicate delete import finishes idempotently") { await dupImportTask.value }
            #expect(dupImported == 1)
            #expect(w.waiting == 0)
            let afterResume = try await store.read { db -> (Int64, Int64) in
                let m = try db.int("SELECT count(*) FROM message WHERE client_id = ?", [deleteID.bytes]) ?? -1
                let o = try db.int("SELECT count(*) FROM outbox WHERE client_id = ?", [deleteID.bytes]) ?? -1
                return (m, o)
            }
            #expect(afterResume.0 == 0 && afterResume.1 == 0, "resumed duplicate import must not resurrect a locally deleted message")
        }

        await w.stop()
    }

    /// C5: transient I/O read failures of `record.json` must preserve the handoff folder on BOTH
    /// the ready import path and the signed-out expiry-pruning path; once readable again, valid
    /// records import, malformed records are removed, and expired records are pruned.
    @MainActor @Test(.timeLimit(.minutes(2)))
    func handoffReadFailurePreservesFolderOnReadyAndSignedOutPathsUntilReadable() async throws {
        struct InjectedReadError: Error {}

        let w = try await Self.world(activate: false)
        let files = w.files
        let engine = w.pair.ana.engine
        let conversation = w.pair.conversation
        let clock = w.pair.clock
        let service = MessagesService(backend: engine)
        try await eventually("service ready") { await MainActor.run { service.account.isReady } }
        let session = try #require(MessagesSessionFile.read(files.session))
        let accountID = try #require(session.accountID)
        let deviceID = try #require(session.deviceID)
        let dmID = try #require(ID16(uuidString: conversation))

        let failReads = ReadFailureSwitch()
        let injectableStore = HandoffStore(files: files) { url in
            if failReads.fails { throw InjectedReadError() }
            return try Data(contentsOf: url)
        }
        let fm = FileManager.default

        // 1. Ready path: valid known-provenance, unexpired legacy, and malformed JSON folders.
        let validID = Identifiers.makeClientID(nowMs: clock.now)
        try injectableStore.publish(HandoffRecord(
            clientID: validID, generation: session.generation, accountID: accountID, deviceID: deviceID,
            conversationID: dmID, content: .init(url: nil, text: "survives-read-err"), createdAt: clock.now
        ))
        let validDir = injectableStore.directory.appending(path: validID.uuidString, directoryHint: .isDirectory)

        let legacyID = Identifiers.makeClientID(nowMs: clock.now)
        let legacyJSON = Data(
            #"{"client_id":"\#(legacyID.uuidString)","conversation_id":"\#(dmID.uuidString)","created_at":\#(clock.now),"generation":\#(session.generation),"text":"legacy-survives-read-err","v":1}"#.utf8
        )
        let legacyDir = injectableStore.directory.appending(path: legacyID.uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try legacyJSON.write(to: legacyDir.appending(path: HandoffStore.recordName))
        try Data().write(to: legacyDir.appending(path: HandoffStore.lockName))

        let badReadyDir = injectableStore.directory.appending(path: Identifiers.makeClientID(nowMs: clock.now).uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: badReadyDir, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(to: badReadyDir.appending(path: HandoffStore.recordName))
        try Data().write(to: badReadyDir.appending(path: HandoffStore.lockName))

        let readyWhileFailing = try await within("ready import preserves folders on read failure") {
            await service.importHandoff(
                environment: Self.environment(files), outbox: engine, cards: nil,
                nowMs: clock.now, store: injectableStore
            )
        }
        #expect(readyWhileFailing == 0)
        #expect(fm.fileExists(atPath: validDir.path))
        #expect(fm.fileExists(atPath: legacyDir.path))
        #expect(fm.fileExists(atPath: badReadyDir.path))

        // Recover reads on the ready path: valid imports, malformed is deleted, unexpired legacy stays.
        failReads.fails = false
        let readyAfterRecover = try await within("ready import imports valid and removes malformed once readable") {
            await service.importHandoff(
                environment: Self.environment(files), outbox: engine, cards: nil,
                nowMs: clock.now, store: injectableStore
            )
        }
        #expect(readyAfterRecover == 1)
        #expect(!fm.fileExists(atPath: validDir.path))
        #expect(!fm.fileExists(atPath: badReadyDir.path))
        #expect(fm.fileExists(atPath: legacyDir.path))
        #expect(await w.pair.ana.texts(in: conversation).contains("survives-read-err"))

        // 2. Signed-out path: advance clock past expiry of `legacyDir`, add one fresh record and one
        // malformed record; injected read failure must keep ALL folders until readable again.
        try await within("sign out Ana for signed-out C5 check") { try await engine.signOut() }
        try await within("Ana leaving finishes") { _ = await engine.leavingTask?.value }
        try await eventually("service signed out") { await MainActor.run { service.account == .signedOut } }

        clock.advance(31 * 86_400)
        let freshID = Identifiers.makeClientID(nowMs: clock.now)
        try injectableStore.publish(HandoffRecord(
            clientID: freshID, generation: session.generation, accountID: accountID, deviceID: deviceID,
            conversationID: dmID, content: .init(url: nil, text: "fresh-signed-out"), createdAt: clock.now
        ))
        let freshDir = injectableStore.directory.appending(path: freshID.uuidString, directoryHint: .isDirectory)

        let badSignedOutDir = injectableStore.directory.appending(path: Identifiers.makeClientID(nowMs: clock.now).uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: badSignedOutDir, withIntermediateDirectories: true)
        try Data("{bad".utf8).write(to: badSignedOutDir.appending(path: HandoffStore.recordName))
        try Data().write(to: badSignedOutDir.appending(path: HandoffStore.lockName))

        failReads.fails = true
        let signedOutWhileFailing = try await within("signed-out pruning preserves folders on read failure") {
            await service.importHandoff(
                environment: Self.environment(files), outbox: engine, cards: nil,
                nowMs: clock.now, store: injectableStore
            )
        }
        #expect(signedOutWhileFailing == 0)
        #expect(fm.fileExists(atPath: legacyDir.path))
        #expect(fm.fileExists(atPath: freshDir.path))
        #expect(fm.fileExists(atPath: badSignedOutDir.path))

        // Recover reads while signed out: expired and malformed are pruned, unexpired stays intact.
        failReads.fails = false
        let signedOutAfterRecover = try await within("signed-out pruning removes expired and malformed once readable") {
            await service.importHandoff(
                environment: Self.environment(files), outbox: engine, cards: nil,
                nowMs: clock.now, store: injectableStore
            )
        }
        #expect(signedOutAfterRecover == 0)
        #expect(!fm.fileExists(atPath: legacyDir.path))
        #expect(!fm.fileExists(atPath: badSignedOutDir.path))
        #expect(fm.fileExists(atPath: freshDir.path))

        await w.stop()
    }

    /// Transport wrapper for Q6 that records every `POST /v1/bundles` request body while
    /// forwarding all requests to `FakeServer`.
    actor RecordingBundleTransport: MessagesTransport {
        private let server: FakeServer
        private(set) var bundleBodies: [Data] = []

        init(server: FakeServer) {
            self.server = server
        }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            if request.httpMethod == "POST", request.url?.path == "/v1/bundles", let body = request.httpBody {
                bundleBodies.append(body)
            }
            return try await server.data(for: request)
        }

        func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
            try await server.stream(for: request)
        }
    }

    /// Round 6 Q6: a kept-handoff retry whose stored `bundle.bin` or `picture-ref.json` is
    /// unreadable must return `.needsPlain` with the original files untouched (never resealing,
    /// replacing, or posting different bytes); once readable again, retry sends the identical
    /// bundle bytes / reuses the existing picture reference.
    @Test(.timeLimit(.minutes(2)))
    func keptHandoffRetryWithUnreadableBundleOrPictureRefReturnsNeedsPlainAndPreservesBytes() async throws {
        defer { FileRead.FaultSeam.clearAll() }

        // Part 1: unreadable `bundle.bin` on a kept record whose earlier POST outcome is unknown.
        let w = try await Self.world(activate: false)
        let recorder = RecordingBundleTransport(server: w.pair.server)
        let clock = w.pair.clock
        let share = ShareSession(
            environment: Self.environment(w.files),
            secrets: w.pair.ana.secrets.view(as: .appExtension),
            transport: recorder,
            clientHeader: Self.sheet,
            now: { clock.now }
        )
        let benList = try await Self.targets(share, count: 1)
        let ben = try #require(benList.first { $0.title == "ben" })

        await w.pair.server.fail("/v1/bundles", times: 1)
        let first = await share.send(Self.link, to: [ben])
        #expect(first.sent.isEmpty)
        #expect(first.failed.map(\.reason) == [.offline])

        let storeDir = HandoffStore(files: w.files).directory
        let entries = try FileManager.default.contentsOfDirectory(at: storeDir, includingPropertiesForKeys: nil)
        let recordDir = try #require(entries.first)
        let bundleURL = recordDir.appending(path: HandoffStore.bundleName)
        let originalBundle = try Data(contentsOf: bundleURL)
        let bodiesAfterFirst = await recorder.bundleBodies
        #expect(bodiesAfterFirst == [originalBundle])

        // Fault `bundle.bin`: retry must return `.needsPlain`, keep bytes unchanged, and send no POST.
        FileRead.FaultSeam.fail(bundleURL)
        let retryWhileBundleUnreadable = await share.send(Self.link, to: [ben])
        #expect(retryWhileBundleUnreadable.sent.isEmpty)
        #expect(retryWhileBundleUnreadable.failed.map(\.reason) == [.needsPlain])
        #expect(try Data(contentsOf: bundleURL) == originalBundle)
        let bodiesWhileBundleUnreadable = await recorder.bundleBodies
        #expect(bodiesWhileBundleUnreadable.count == 1)

        // Recover `bundle.bin`: retry posts the exact identical bundle bytes.
        FileRead.FaultSeam.clear(bundleURL)
        let retryAfterBundleRecovery = await share.send(Self.link, to: [ben])
        #expect(retryAfterBundleRecovery == ShareResult(sent: [ben], failed: []))
        let bodiesAfterBundleRecovery = await recorder.bundleBodies
        #expect(bodiesAfterBundleRecovery.count == 2)
        #expect(bodiesAfterBundleRecovery[1] == originalBundle)
        await w.stop()

        // Part 2: unreadable `picture-ref.json` when resealing a kept post card.
        let w2 = try await Self.world(activate: false)
        let recorder2 = RecordingBundleTransport(server: w2.pair.server)
        let clock2 = w2.pair.clock
        let share2 = ShareSession(
            environment: Self.environment(w2.files),
            secrets: w2.pair.ana.secrets.view(as: .appExtension),
            transport: recorder2,
            clientHeader: Self.sheet,
            now: { clock2.now }
        )
        let benList2 = try await Self.targets(share2, count: 1)
        let ben2 = try #require(benList2.first { $0.title == "ben" })

        let jpeg = try CardBuilderPlatformTests.picture(width: 360, height: 640)
        let postContent = HandoffRecord.Content(url: Self.post, title: "Reel", text: "look", picture: jpeg, card: Self.postCard)
        // Refuse the first bundle post with 400 so `bundle.bin` is removed while `picture-ref.json`
        // and the kept record remain for retry.
        await w2.pair.server.refuse("/v1/bundles", times: 1, status: 400, code: "malformed")
        let firstPic = await share2.send(postContent, to: [ben2])
        #expect(firstPic.sent.isEmpty)
        #expect(firstPic.failed.map(\.reason) == [.needsPlain])

        let storeDir2 = HandoffStore(files: w2.files).directory
        let entries2 = try FileManager.default.contentsOfDirectory(at: storeDir2, includingPropertiesForKeys: nil)
        let recordDir2 = try #require(entries2.first)
        let pictureRefURL = recordDir2.appending(path: HandoffStore.pictureRefName)
        let bundleURL2 = recordDir2.appending(path: HandoffStore.bundleName)
        let originalPictureRef = try Data(contentsOf: pictureRefURL)
        #expect(!FileManager.default.fileExists(atPath: bundleURL2.path))
        let reservedAfterFirst = await w2.pair.server.reservedKinds
        #expect(reservedAfterFirst == ["card_image"])

        // Fault `picture-ref.json`: retry returns `.needsPlain`, keeps bytes unchanged, uploads no
        // replacement picture, and sends no new bundle POST.
        FileRead.FaultSeam.fail(pictureRefURL)
        let retryWhilePicUnreadable = await share2.send(postContent, to: [ben2])
        #expect(retryWhilePicUnreadable.sent.isEmpty)
        #expect(retryWhilePicUnreadable.failed.map(\.reason) == [.needsPlain])
        #expect(try Data(contentsOf: pictureRefURL) == originalPictureRef)
        let reservedWhileFaulted = await w2.pair.server.reservedKinds
        let bodiesWhilePicFaulted = await recorder2.bundleBodies
        #expect(reservedWhileFaulted == ["card_image"])
        #expect(bodiesWhilePicFaulted.count == 1)

        // Recover `picture-ref.json`: retry reuses the preserved picture reference and succeeds.
        FileRead.FaultSeam.clear(pictureRefURL)
        let retryAfterPicRecovery = await share2.send(postContent, to: [ben2])
        #expect(retryAfterPicRecovery == ShareResult(sent: [ben2], failed: []))
        let reservedAfterRecovery = await w2.pair.server.reservedKinds
        #expect(reservedAfterRecovery == ["card_image"])
        #expect(try Data(contentsOf: pictureRefURL) == originalPictureRef)
        await w2.stop()
    }
}

/// The same send against a real server: the Go server run locally, or the dev server
/// (`PLAIN_MESSAGES_TEST_URL`, `PLAIN_DEV_AUTH_SECRET`). Skipped without them.
@Suite(.serialized) struct LiveShareSendTests {
    static let url = ProcessInfo.processInfo.environment["PLAIN_MESSAGES_TEST_URL"].flatMap(URL.init(string:))
    static let secret = ProcessInfo.processInfo.environment["PLAIN_DEV_AUTH_SECRET"]

    @Test(.enabled(if: url != nil && secret != nil))
    func theSheetSendsThroughTheRealServer() async throws {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let files = ShareSnapshotTests.folder()
        defer { try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent()) }
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret, shared: files)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        defer {
            Task {
                try? await ana.engine.signOut()
                try? await ben.engine.signOut()
            }
        }
        try await ana.signUp(name: "sh_ana_\(run)", handle: "shana\(run)")
        try await ben.signUp(name: "sh_ben_\(run)", handle: "shben\(run)")
        await ana.engine.setActive(true)
        await ben.engine.setActive(true)
        try await eventually("both streams", seconds: 20) {
            let a = await ana.probe.connection, b = await ben.probe.connection
            return a == .connected && b == .connected
        }
        // Friends first: Ana asks, Ben accepts.
        let found = try await ana.engine.lookUp(handle: "shben\(run)")
        let conversation = try await ana.engine.openConversation(withAccount: found.id)
        _ = await ana.send("hi", in: conversation)
        try await eventually("Ben's request", seconds: 20) { await ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming } }
        try await ben.engine.accept(requestID: conversation)
        try await eventually("accepted on Ana's side", seconds: 20) {
            await ana.probe.conversations.first { $0.id == conversation }?.isWaitingForAccept == false
        }

        // Plain goes to the background; the share sheet opens in another app.
        await ana.engine.setActive(false)
        let share = ShareSession(
            environment: ShareSendTests.environment(files, api: url), secrets: ana.secrets.view(as: .appExtension), transport: URLSessionTransport()
        )
        let target = try #require(try await ShareSendTests.targets(share, count: 1).first { $0.id.uuidString == conversation })
        let content = HandoffRecord.Content(url: URL(string: "https://example.com/share-\(run)"), title: "Shared", text: "from the sheet")
        let result = await share.send(content, to: [target])
        #expect(result.failed.isEmpty, "\(result.failed.map(\.reason))")
        try await eventually("Ben gets it, with Plain closed on Ana's phone", seconds: 20) {
            await ben.texts(in: conversation).last == "card:https://example.com/share-\(run):from the sheet"
        }

        // Plain opens: the record, then its own copy from the queue. One message, sent.
        let session = try #require(MessagesSessionFile.read(files.session))
        let accountID = try #require(session.accountID)
        let deviceID = try #require(session.deviceID)
        let imported = await HandoffStore(files: files).importAll(
            generation: session.generation, accountID: accountID, deviceID: deviceID,
            nowMs: UInt64(Date().timeIntervalSince1970 * 1000)
        ) { record in
            await ana.engine.enqueueHandoff(
                clientID: record.clientID.uuidString, message: record.content.message, conversationID: record.conversationID.uuidString,
                createdAt: Date(), generation: record.generation,
                accountID: record.accountID?.uuidString, deviceID: record.deviceID?.uuidString,
                sealed: record.bundle, sent: record.sent
            )
        }
        #expect(imported == 1)
        await ana.engine.setActive(true)
        try await eventually("Plain shows it once, past sending", seconds: 20) {
            let mine = await ana.engine.messages(conversationID: conversation, limit: 50).items.filter { $0.text == "from the sheet" }
            return mine.count == 1 && [.sent, .delivered, .read].contains(mine[0].delivery)
        }
        try await Task.sleep(for: .seconds(2))
        #expect(await ana.engine.messages(conversationID: conversation, limit: 50).items.filter { $0.text == "from the sheet" }.count == 1)
        #expect(await ben.texts(in: conversation).filter { $0.hasSuffix("from the sheet") }.count == 1)
    }
}

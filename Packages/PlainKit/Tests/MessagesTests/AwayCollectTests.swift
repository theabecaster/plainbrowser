import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Synchronization
import Testing

/// A background wake takes what waits in the queue (protocol §7 rule 1), while nobody looks.
@Suite(.serialized) struct AwayCollectTests {
    private static let page = "GET /v1/queue", ack = "POST /v1/queue/ack"

    private struct Phones {
        let server: FakeServer, ana: TestDevice, ben: TestDevice, chat: String
        /// Ben's requests and bytes.
        let link: CountingTransport
        let device: ID16
        let secrets: InMemorySecretStore, folder: URL

        func stop() async {
            for d in [ana, ben] {
                await d.engine.setActive(false)
                await d.probe.stop()
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Ben has Ana's "hi" and closed Plain.
    private func away(limit: TimeInterval = 30, settle: TimeInterval = 2) async throws -> Phones {
        let server = FakeServer(), link = CountingTransport(server)
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-away-\(UUID().uuidString)")
        let secrets = InMemorySecretStore()
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x", directory: folder.appending(path: "ana"))
        let ben = await TestDevice.make(
            transport: link, baseURL: Pair.base, secret: "x", secrets: secrets, directory: folder.appending(path: "ben"),
            configure: {
                $0.awayCollectLimit = limit
                $0.awayCollectSettle = settle
            }
        )
        for (d, name) in [(ana, "ana"), (ben, "ben")] {
            try await d.signUp(name: name, handle: name)
            try await online(d)
        }
        let chat = try await ana.engine.openConversation(withAccount: await ben.accountID)
        _ = await ana.send("hi", in: chat)
        try await eventually("Ben's receipt is in") { await ana.item("hi", in: chat)?.delivery == .delivered }
        try await eventually("nothing waits") { await server.queuedEnvelopes("ben") == 0 }
        let device = try #require(await ben.engine.own?.device)
        try await ben.engine.closeForTest()
        try await eventually("Ben is offline") { await ben.probe.connection == .offline }
        return Phones(server: server, ana: ana, ben: ben, chat: chat, link: link, device: device, secrets: secrets, folder: folder)
    }

    private func online(_ d: TestDevice) async throws {
        await d.engine.setActive(true)
        try await eventually("connected") { await d.probe.connection == .connected }
    }

    private func send(_ texts: [String], _ t: Phones) async throws {
        let before = await t.server.queuedRows(of: t.device)
        for text in texts { _ = await t.ana.send(text, in: t.chat) }
        try await eventually("they wait for Ben") { await t.server.queuedRows(of: t.device) == before + texts.count }
    }

    private func pages(_ t: Phones) async -> Int {
        await t.server.requests(forAccount: "ben").filter { $0.hasPrefix(Self.page) }.count
    }

    private func marks(_ d: TestDevice) async -> (committed: Int64, acked: Int64) {
        let store = await d.engine.store
        return ((try? await store?.read { db in
            try Row.fetchOne(db, sql: "SELECT queue_committed, queue_acked FROM account WHERE id = 1")
                .map { (committed: $0["queue_committed"] as Int64, acked: $0["queue_acked"] as Int64) }
        }) ?? nil) ?? (0, 0)
    }

    private func wake(_ d: TestDevice, seconds: Double = 20) async throws {
        try await within("the wake ends", seconds: seconds) { await d.engine.backgroundRefresh() }
    }

    private func nothingIsFetched(_ t: Phones) async throws {
        // Nothing happens: what would be on its way by now.
        try await Task.sleep(for: .milliseconds(300))
        #expect(await t.server.downloads.isEmpty)
    }

    // MARK: What it takes

    /// Stored, counted, acknowledged and told as delivered; never read, though its chat was the one
    /// on screen, and never shown as connected.
    @Test func aWakeTakesWhatWaits() async throws {
        let t = try await away()
        await t.ben.engine.setVisible(true, conversationID: t.chat)
        try await send(["one", "two", "three"], t)
        try await wake(t.ben)
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "two", "three"])
        #expect(await t.server.queuedRows(of: t.device) == 0)
        let marks = await marks(t.ben)
        #expect(marks.acked == marks.committed)
        try await eventually("Ana sees them delivered") { await t.ana.item("three", in: t.chat)?.delivery == .delivered }
        #expect(await t.ben.probe.conversations.first { $0.id == t.chat }?.unreadCount == 4)
        #expect(await t.ben.probe.connection == .offline)
        #expect(await t.server.requests(forAccount: "ben").filter { $0.hasSuffix("/read") }.isEmpty)

        let receipts = await t.server.acceptedBundles
        try await online(t.ben)
        try await eventually("read on screen") { await t.ana.item("three", in: t.chat)?.delivery == .read }
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "two", "three"])
        #expect(await t.server.acceptedBundles == receipts + 1, "one receipt for the reads, none sent twice")
        await t.stop()
    }

    /// Killed by iOS while away: the wake starts from the disk.
    @Test func aWakeThatStartsPlainTakesWhatWaits() async throws {
        let t = try await away()
        try await send(["one", "two"], t)
        await t.ben.probe.stop()
        let back = await TestDevice.make(
            transport: t.link, baseURL: Pair.base, secret: "x", secrets: t.secrets, directory: t.folder.appending(path: "ben")
        )
        try await wake(back)
        #expect(await back.texts(in: t.chat) == ["hi", "one", "two"])
        #expect(await t.server.queuedRows(of: t.device) == 0)
        try await eventually("Ana sees them delivered") { await t.ana.item("two", in: t.chat)?.delivery == .delivered }
        await back.probe.stop()
        await t.stop()
    }

    // MARK: Its time

    /// What one wake has no time for, the next goes on with.
    @Test func aWakeOutOfTimeKeepsWhatItHas() async throws {
        let t = try await away(settle: 0.5), ben = t.ben.engine, limit = Gate()
        // Pages of 25.
        await ben.useSmallerQueuePages()
        let texts = (1...30).map { "text \($0)" }
        try await send(texts, t)
        await ben.setAwayLimitForTest { await limit.wait() }
        await t.server.dropCancelledRequests()
        await t.server.hold(Self.page, of: "ben")
        let asked = await pages(t)
        let waking = Task { await ben.backgroundRefresh() }
        try await eventually("the first page is asked") { await t.server.waitingCount(Self.page) == 1 }
        await t.server.releaseOne(Self.page)
        try await eventually("the second page is asked") { await pages(t) == asked + 2 }
        try await eventually("the first page is acknowledged") { await t.server.queuedRows(of: t.device) == 5 }
        limit.open()
        try await within("the wake ends at its limit") { await waking.value }
        await ben.setAwayLimitForTest(nil)
        #expect(await t.ben.texts(in: t.chat) == ["hi"] + texts.prefix(25))
        #expect(await t.server.queuedRows(of: t.device) == 5)
        await t.server.release(Self.page)
        // Until then another wake reads nothing.
        try await eventually("the first wake's read is over") { await !ben.isCollectingAway }
        #expect(await t.server.queuedRows(of: t.device) == 5)

        try await wake(t.ben)
        #expect(await t.ben.texts(in: t.chat) == ["hi"] + texts)
        #expect(await t.server.queuedRows(of: t.device) == 0)
        await t.stop()
    }

    /// The limit is the clock's: nobody ends this wake, and its page never comes.
    @Test func aWakeEndsByItself() async throws {
        let t = try await away(limit: 0.5, settle: 0.1)
        try await send(["one"], t)
        await t.server.dropCancelledRequests()
        await t.server.hold(Self.page, of: "ben")
        let began = ContinuousClock.now
        let waking = Task { await t.ben.engine.backgroundRefresh() }
        try await eventually("its page is asked") { await t.server.waitingCount(Self.page) == 1 }
        try await within("the wake ends") { await waking.value }
        #expect(ContinuousClock.now - began >= .seconds(0.5))
        #expect(await t.server.queuedRows(of: t.device) == 1)
        await t.server.release(Self.page)
        await t.stop()
    }

    /// iOS ends the wake: it returns at once, and nothing is acknowledged that is not stored.
    @Test func aWakeThatIOSEndsLosesNothing() async throws {
        let t = try await away(settle: 0.5)
        try await send(["one", "two"], t)
        let before = await marks(t.ben)
        await t.server.dropCancelledRequests()
        await t.server.hold(Self.page, of: "ben")
        let waking = Task { await t.ben.engine.backgroundRefresh() }
        try await eventually("its page is on the way") { await t.server.waitingCount(Self.page) == 1 }
        waking.cancel()
        try await within("the wake ends", seconds: 4) { await waking.value }
        #expect(await marks(t.ben) == before)
        #expect(await t.server.queuedRows(of: t.device) == 2)
        await t.server.release(Self.page)
        try await eventually("its read is over") { await !t.ben.engine.isCollectingAway }
        #expect(await marks(t.ben) == before)
        #expect(await t.server.queuedRows(of: t.device) == 2)
        try await wake(t.ben)
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "two"])
        await t.stop()
    }

    /// A row's own work hangs when iOS ends the wake: the wake does not wait for it, and the row
    /// comes again or is stored whole.
    @Test func aRowThatHangsDoesNotHoldTheWake() async throws {
        let t = try await away(settle: 0.5), ben = t.ben.engine
        try await send(["one"], t)
        let gate = Gate(), limit = Gate(), hangs = Flag()
        await ben.setQueueRowHook {
            hangs.set()
            await gate.wait()
        }
        await ben.setAwayLimitForTest { await limit.wait() }
        let waking = Task { await ben.backgroundRefresh() }
        try await eventually("the row hangs") { hangs.isSet }
        limit.open()
        try await within("the wake ends", seconds: 6) { await waking.value }
        #expect(await ben.isCollectingAway, "the row hangs on")
        #expect(await t.server.queuedRows(of: t.device) == 1)
        #expect(await t.ben.texts(in: t.chat) == ["hi"])
        await ben.setAwayLimitForTest(nil)
        await ben.setQueueRowHook(nil)
        gate.open()
        // Until then another wake reads nothing.
        try await eventually("the first wake's work is over") { await !ben.isCollectingAway }
        try await wake(t.ben)
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one"])
        try await eventually("acknowledged") { await t.server.queuedRows(of: t.device) == 0 }
        await t.stop()
    }

    /// The person opens Plain during a wake: each message comes once, and the pictures come.
    @Test func plainOpenedDuringAWake() async throws {
        let t = try await away()
        let picks = MediaTests.Picks()
        try await send(["one"], t)
        _ = await MediaTests().send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: t.ana, in: t.chat)
        try await eventually("both wait") { await t.server.queuedRows(of: t.device) == 2 }
        await t.server.hold(Self.page, of: "ben")
        let waking = Task { await t.ben.engine.backgroundRefresh() }
        try await eventually("its page is on the way") { await t.server.waitingCount(Self.page) >= 1 }
        await t.ben.engine.setActive(true)
        await t.server.release(Self.page)
        try await within("the wake ends") { await waking.value }
        try await eventually("connected") { await t.ben.probe.connection == .connected }
        try await eventually("the picture is here") { await isPictureHere(t) }
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "media:1:look"])
        await t.stop()
    }

    /// The read in front waits for the wake's page: each row is sent, acknowledged and told once.
    @Test func plainOpenedDuringAWakeWaitsForItsPage() async throws {
        let t = try await away(), ben = t.ben.engine
        let texts = ["one", "two", "three"]
        try await send(texts, t)
        let place = await ben.committedQueue()
        let rows = await t.server.queueRowsSent["ben"] ?? 0, acks = await t.server.ackPlaces["ben"]?.count ?? 0, bundles = await t.server.acceptedBundles
        await t.server.hold(Self.page, of: "ben")
        let waking = Task { await ben.backgroundRefresh() }
        try await eventually("its page is on the way") { await t.server.waitingCount(Self.page) == 1 }
        let opening = Task { await ben.setActive(true) }
        try await eventually("the read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        #expect(await t.server.waitingCount(Self.page) == 1)
        await t.server.release(Self.page)
        try await within("the wake ends") { await waking.value }
        await opening.value
        try await eventually("connected") { await t.ben.probe.connection == .connected }
        try await eventually("Ana sees them delivered") { await t.ana.item("three", in: t.chat)?.delivery == .delivered }
        #expect(await t.ben.texts(in: t.chat) == ["hi"] + texts)
        #expect(await t.server.queueRowsSent["ben"] == rows + texts.count)
        #expect(await Array((t.server.ackPlaces["ben"] ?? []).dropFirst(acks)) == [place + 3])
        #expect(await t.server.acceptedBundles == bundles + 1, "one receipt")
        await t.stop()
    }

    /// Plain was opened and left while a page was on its way, and the read from then still waits for it.
    /// The wake waits for both only so long.
    @Test(arguments: [false, true]) func aWakeEndsInTimeBehindAReadThatWaits(isEndedByIOS: Bool) async throws {
        let t = try await away(limit: isEndedByIOS ? 30 : 2, settle: 0.5), ben = t.ben.engine
        try await send(["one", "two"], t)
        let before = await marks(t.ben)
        await t.server.hold(Self.page, of: "ben")
        let behind = Task { await ben.drainQueue() }
        try await eventually("a page is on the way") { await t.server.waitingCount(Self.page) == 1 }
        await ben.setActiveForTest()
        let front = Task { await ben.drainQueue() }
        try await eventually("the read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        await ben.setActive(false)
        let waking = Task { await ben.backgroundRefresh() }
        try await eventually("the wake collects") { await ben.isCollectingAway }
        if isEndedByIOS { waking.cancel() }
        try await within("the wake ends", seconds: 6) { await waking.value }
        #expect(await marks(t.ben) == before)
        #expect(await ben.queueReadsForPageBehind.count == 1, "the read still waits")
        #expect(await t.server.waitingCount(Self.page) == 1, "nothing is asked beside it")
        await t.server.release(Self.page)
        #expect(await behind.value)
        #expect(await front.value)
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "two"])
        try await eventually("acknowledged") { await t.server.queuedRows(of: t.device) == 0 }
        await t.stop()
    }

    /// Plain is in front, its read waits for the wake's page, and the wake's time is over.
    private func openedPastTheLimit() async throws -> (phones: Phones, rows: Int) {
        let t = try await away(), ben = t.ben.engine, limit = Gate()
        try await send(["one", "two"], t)
        await ben.setAwayLimitForTest { await limit.wait() }
        let rows = await t.server.queueRowsSent["ben"] ?? 0
        await t.server.dropCancelledRequests()
        await t.server.hold(Self.page, of: "ben")
        let waking = Task { await ben.backgroundRefresh() }
        try await eventually("its page is on the way") { await t.server.waitingCount(Self.page) == 1 }
        let opening = Task { await ben.setActive(true) }
        try await eventually("the read in front waits for it") { await ben.queueReadsForPageBehind.count == 1 }
        limit.open()
        try await within("the wake ends") { await waking.value }
        await ben.setAwayLimitForTest(nil)
        await opening.value
        #expect(await !ben.hasGivenUpPageForTest())
        #expect(await ben.isCollectingAway)
        #expect(await ben.queueReadsForPageBehind.count == 1)
        #expect(await t.server.waitingCount(Self.page) == 1)
        return (t, rows)
    }

    /// The page is asked for once, and its rows come.
    @Test func theLimitLeavesThePageToPlainInFront() async throws {
        let (t, rows) = try await openedPastTheLimit()
        await t.server.release(Self.page)
        try await eventually("connected") { await t.ben.probe.connection == .connected }
        try await eventually("the read is over") { await !t.ben.engine.isCollectingAway }
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "two"])
        #expect(await t.server.queueRowsSent["ben"] == rows + 2)
        try await eventually("acknowledged") { await t.server.queuedRows(of: t.device) == 0 }
        await t.stop()
    }

    @Test func leavingAgainPastTheLimitEndsTheRead() async throws {
        let (t, rows) = try await openedPastTheLimit(), ben = t.ben.engine, before = await marks(t.ben)
        await ben.setActive(false)
        try await eventually("the read of Plain in front ends") { await ben.queueReadsForPageBehind.isEmpty }
        await t.server.release(Self.page)
        try await eventually("the wake's too") { await !ben.isCollectingAway }
        #expect(await t.server.queueRowsSent["ben"] == rows, "its request was given up")
        #expect(await marks(t.ben) == before)
        try await wake(t.ben)
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "two"])
        #expect(await t.server.queuedRows(of: t.device) == 0)
        await t.stop()
    }

    /// Before the limit or after it: the session is replaced, or its loops are stopped.
    @Test(arguments: [false, true], [false, true]) func theReadEndsWithItsSession(isPastTheLimit: Bool, isReplaced: Bool) async throws {
        let t: Phones, limit = Gate()
        if isPastTheLimit { t = try await openedPastTheLimit().phones } else {
            t = try await away(settle: 0.5)
            try await send(["one"], t)
            await t.ben.engine.setAwayLimitForTest { await limit.wait() }
            await t.server.dropCancelledRequests()
            await t.server.hold(Self.page, of: "ben")
            let ben = t.ben.engine
            Task { await ben.backgroundRefresh() }
            try await eventually("its page is on the way") { await t.server.waitingCount(Self.page) == 1 }
        }
        let read = try #require(await t.ben.engine.awayRead)
        await t.ben.engine.endSessionForTest(isReplaced: isReplaced)
        #expect(read.isCancelled)
        limit.open()
        await t.server.release(Self.page)
        try await within("the read is over") { await read.value }
        #expect(await !t.ben.engine.isCollectingAway)
        await t.stop()
    }

    @Test func theLimitEndsTheReadWhilePlainIsAway() async throws {
        let t = try await away(settle: 0.5), ben = t.ben.engine, limit = Gate()
        try await send(["one", "two"], t)
        await ben.setAwayLimitForTest { await limit.wait() }
        let before = await marks(t.ben), rows = await t.server.queueRowsSent["ben"] ?? 0
        await t.server.dropCancelledRequests()
        await t.server.hold(Self.page, of: "ben")
        let waking = Task { await ben.backgroundRefresh() }
        try await eventually("its page is on the way") { await t.server.waitingCount(Self.page) == 1 }
        limit.open()
        try await within("the wake ends") { await waking.value }
        await ben.setAwayLimitForTest(nil)
        #expect(await ben.hasGivenUpPageForTest())
        await t.server.release(Self.page)
        try await eventually("the read is over") { await !ben.isCollectingAway }
        #expect(await t.server.queueRowsSent["ben"] ?? 0 == rows, "its request was given up")
        #expect(await marks(t.ben) == before)
        try await wake(t.ben)
        #expect(await t.ben.texts(in: t.chat) == ["hi", "one", "two"])
        await t.stop()
    }

    // MARK: What it leaves

    private func isPictureHere(_ t: Phones) async -> Bool {
        let store = await t.ben.engine.store
        return ((try? await store?.read { db in
            try db.int("SELECT count(*) FROM attachment WHERE direction = 0 AND kind = 0 AND state = 2")
        }) ?? 0) == 1
    }

    /// Photos, a card's picture and a friend's new face wait until Plain is opened.
    @Test func picturesWaitForPlain() async throws {
        let t = try await away()
        let picks = MediaTests.Picks()
        _ = await MediaTests().send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: t.ana, in: t.chat)
        try await eventually("it waits for Ben") { await t.server.queuedRows(of: t.device) == 1 }
        let anaID = await t.ana.accountID
        try await t.ana.engine.setProfile(MessagesProfile(name: "Ana", photoJPEG: ProfilePhotoTests.photo(red: 0.9)))
        try await eventually("her face waits for Ben") { await t.server.queuedRows(of: t.device) == 2 }
        try await wake(t.ben)
        #expect(await t.ben.texts(in: t.chat) == ["hi", "media:1:look"])
        #expect(await t.server.queuedRows(of: t.device) == 0)
        try await nothingIsFetched(t)
        try await online(t.ben)
        try await eventually("the picture is here") { await isPictureHere(t) }
        try await eventually("Ana's face is here") { await t.ben.probe.photos[anaID] != nil }
        await t.stop()
    }

    /// A card shows whole when Plain, still in memory, is opened after the wake.
    @Test func aCardsPictureComesWithPlain() async throws {
        let t = try await away()
        let picks = MediaTests.Picks()
        let jpeg = try Data(contentsOf: picks.photo(600, 400))
        let card = MessageCard(url: URL(string: "https://example.com/a")!, title: "A page", imageAspect: 1.5)
        let id = Identifiers.makeClientID(nowMs: await t.ana.engine.nowMs).uuidString
        await t.ana.engine.send(OutgoingMessage(text: "this one", card: card, cardImage: jpeg), id: id, sentAt: Date(), conversationID: t.chat)
        try await eventually("it waits for Ben") { await t.server.queuedRows(of: t.device) == 1 }
        // Another picture was tried for at a connect a moment ago.
        await t.ben.engine.triedForCardPictures()
        try await wake(t.ben)
        try await nothingIsFetched(t)
        try await online(t.ben)
        try await eventually("the card's picture is here") {
            guard case .card(let shown, _)? = await t.ben.engine.messages(conversationID: t.chat, limit: 50).items.last?.content else { return false }
            return shown.imageFile != nil
        }
        await t.stop()
    }

    /// A group made, named and written in while away is there as after any read.
    @Test func groupChangesAreTaken() async throws {
        let t = try await away()
        let group = try await t.ana.engine.createGroup(name: "Trip", memberAccountIDs: [await t.ben.accountID])
        _ = await t.ana.send("packed?", in: group)
        #expect(try await t.ana.engine.renameGroup(conversationID: group, name: "Trip to Lugo"))
        try await eventually("all of it is on the server") {
            let unsent = await t.ana.probe.unsent, waits = await t.server.queuedRows(of: t.device)
            return unsent == 0 && waits >= 3
        }
        try await wake(t.ben)
        #expect(await t.server.queuedRows(of: t.device) == 0)
        #expect(await t.ben.texts(in: group).contains("packed?"))
        let named = await t.ben.probe.conversations.first { $0.id == group }?.title ?? ""
        let asked = await t.ben.probe.requests.contains { $0.id == group }
        #expect(named == "Trip to Lugo" || asked)
        await t.stop()
    }

    // MARK: Who it is not for

    enum Ended: CaseIterable { case signedOut, banned, removed, locked }

    /// Nothing is asked for, and what waits stays on the server.
    @Test(arguments: Ended.allCases) func noWakeReadsForAPhoneThatMayNot(_ ended: Ended) async throws {
        let t = try await away()
        try await send(["one"], t)
        let phone: TestDevice
        if ended != .locked { phone = t.ben } else {
            // Started by iOS before the first unlock: the Keychain answers nothing.
            await t.ben.probe.stop()
            t.secrets.refusesRead = { _ in true }
            phone = await TestDevice.make(
                transport: t.link, baseURL: Pair.base, secret: "x", secrets: t.secrets, directory: t.folder.appending(path: "ben")
            )
        }
        switch ended {
        case .signedOut: try await t.ben.engine.signOut()
        case .banned:
            await t.server.ban("ben", rule: 1)
            _ = await t.ben.engine.drainQueue()
            try await eventually("the ban is known") { if case .banned = await t.ben.probe.account { true } else { false } }
        case .removed:
            await t.server.refuse(Self.page, times: 1, status: 401, code: "session_invalid")
            _ = await t.ben.engine.drainQueue()
            await t.ben.engine.endForTest()
        case .locked: break
        }
        let asked = await pages(t)
        try await wake(phone)
        #expect(await pages(t) == asked)
        if ended == .locked {
            #expect(await t.server.queuedRows(of: t.device) == 1)
            t.secrets.refusesRead = nil
            try await online(phone)
            try await eventually("the text is here") { await phone.texts(in: t.chat) == ["hi", "one"] }
            await phone.engine.setActive(false)
            await phone.probe.stop()
        }
        await t.stop()
    }

    // MARK: Its cost

    /// One question when nothing waits.
    @Test func whatAnEmptyWakeCosts() async throws {
        let t = try await away()
        // The first wake of the day may have prekeys to make.
        try await wake(t.ben)
        t.link.reset()
        try await wake(t.ben)
        let cost = t.link.cost
        print("away-collect: empty queue: \(cost.summary)")
        #expect(cost.requests.filter { $0.hasPrefix(Self.page) }.count == 1)
        #expect(cost.requests.filter { $0.hasPrefix(Self.ack) }.isEmpty)
        #expect(cost.requests.filter { !$0.hasPrefix(Self.page) && !$0.hasPrefix("GET /v1/devices/me/prekeys") }.isEmpty, "\(cost.requests)")
        await t.stop()
    }

    @Test func what200TextsCost() async throws {
        let t = try await away()
        try await wake(t.ben)
        try await send((1...200).map { "This is text number \($0), as long as most are." }, t)
        t.link.reset()
        let start = ContinuousClock.now
        try await wake(t.ben, seconds: 40)
        let cost = t.link.cost
        print("away-collect: 200 texts: \(cost.summary), \(ContinuousClock.now - start)")
        #expect(await t.ben.texts(in: t.chat).count == 200)
        #expect(cost.requests.filter { $0.hasPrefix(Self.page) }.count <= 2)
        #expect(cost.requests.count <= 12, "\(cost.requests)")
        await t.stop()
    }
}

/// Counts what one phone asks and how much goes each way, bodies only.
final class CountingTransport: MessagesTransport {
    struct Cost: Sendable {
        var requests: [String] = []
        var up = 0, down = 0
        var summary: String { "\(requests.count) requests, \(up) bytes up, \(down) bytes down: \(Dictionary(grouping: requests) { String($0.prefix { $0 != "?" }) }.mapValues(\.count))" }
    }

    private let inner: any MessagesTransport
    private let sum = Mutex(Cost())
    init(_ inner: any MessagesTransport) { self.inner = inner }

    var cost: Cost { sum.withLock { $0 } }
    func reset() { sum.withLock { $0 = Cost() } }

    private func asked(_ request: URLRequest) {
        let path = (request.url?.path ?? "") + (request.url?.query.map { "?" + $0 } ?? "")
        sum.withLock {
            $0.requests.append("\(request.httpMethod ?? "GET") \(path)")
            $0.up += request.httpBody?.count ?? 0
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        asked(request)
        let answer = try await inner.data(for: request)
        sum.withLock { $0.down += answer.0.count }
        return answer
    }

    func data(for request: URLRequest, limit: Int) async throws -> (Data, HTTPURLResponse) {
        asked(request)
        let answer = try await inner.data(for: request, limit: limit)
        sum.withLock { $0.down += answer.0.count }
        return answer
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, any Error>) {
        asked(request)
        return try await inner.stream(for: request)
    }

    func upload(
        _ request: URLRequest, fromFile file: URL, silence: TimeInterval?, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        asked(request)
        return try await inner.upload(request, fromFile: file, silence: silence, progress: progress)
    }

    func download(
        _ request: URLRequest, limit: Int, to destination: URL, resuming: Bool, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> HTTPURLResponse {
        asked(request)
        return try await inner.download(request, limit: limit, to: destination, resuming: resuming, progress: progress)
    }
}

private final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, waiting: [CheckedContinuation<Void, Never>])>((false, []))
    func wait() async {
        await withCheckedContinuation { c in
            let isOpen = state.withLock { s in
                if !s.isOpen { s.waiting.append(c) }
                return s.isOpen
            }
            if isOpen { c.resume() }
        }
    }
    func open() {
        let waiting = state.withLock { s in
            defer { s = (true, []) }
            return s.waiting
        }
        for c in waiting { c.resume() }
    }
}

private extension MessagesEngine {
    var isCollectingAway: Bool { scope?.collectsAway == true }
    var awayRead: Task<Void, Never>? { scope?.collecting }
    func endSessionForTest(isReplaced: Bool) { if isReplaced { scope?.retire() } else { stopLoops() } }
    func triedForCardPictures() { scope?.cardImageConnectTryAt = nowMs }
    func useSmallerQueuePages() { scope?.queuePage.wasCutOff(asked: FixedChoices.messagesQueuePage) }
    func setQueueRowHook(_ hook: (@Sendable () async -> Void)?) { queueRowBeforeHandle = hook }
    func endForTest() { session?.invalid = true }
}

import Foundation
@testable import Messages
@testable import MessagesCore
import Synchronization
import Testing
#if os(iOS)
import UserNotifications
#endif

/// The notification extension's `delivered` receipt (protocol §14) against the scripted server:
/// Ben writes, Ana's phone shows the notification and Plain stays closed on it.
@Suite(.serialized, .timeLimit(.minutes(3))) struct DeliveredReceiptTests {
    /// The extension's `Plain-Client`, so its requests can be counted alone.
    static let client = "nse/1/1"

    struct World {
        let pair: Pair
        let files: MessagesSharedFiles
        let session: MessagesSessionFile
        let benID: ID16
        let chat: ID16

        func sender(secrets: (any SecretStore)? = nil) -> ShareSender {
            let clock = pair.clock
            return ShareSender(
                files: files, secrets: secrets ?? pair.ana.secrets.view(as: .appExtension),
                api: MessagesAPI(baseURL: Pair.base, clientHeader: DeliveredReceiptTests.client, transport: pair.server), now: { clock.now }
            )
        }

        func shown(_ id: String, in conversation: ID16? = nil, by sender: ID16? = nil) throws -> ShownMessage {
            ShownMessage(id: try #require(ID16(uuidString: id)), sender: sender ?? benID, conversation: conversation ?? chat, session: session)
        }

        /// The app writes the snapshot again with `change` made to it.
        func change(sameGeneration: Bool = false, _ change: (inout TrustSnapshot) throws -> Void) throws {
            var snapshot = try #require(files.snapshot(secrets: pair.ana.secrets, session: session))
            try change(&snapshot)
            if !sameGeneration { snapshot.generation += 1 }
            let key = try #require(try pair.ana.secrets.read(.snapshotKey))
            try DurableFile.publish(try #require(snapshot.file(key: key)), at: files.trustSnapshot)
        }

        func posts() async -> Int { await pair.server.count("POST /v1/bundles", by: DeliveredReceiptTests.client) }
        func asks() async -> Int { await pair.server.count("/v1/", by: DeliveredReceiptTests.client) }
        func mark(_ text: String, in conversation: String? = nil) async -> MessageItem.Delivery? {
            await pair.ben.item(text, in: conversation ?? pair.conversation)?.delivery
        }

        func stop() async {
            await pair.stop()
            try? FileManager.default.removeItem(at: files.root.deletingLastPathComponent())
        }
    }

    static func world() async throws -> World {
        let files = ShareSnapshotTests.folder()
        let pair = try await Pair.make(shared: files)
        let session = try #require(MessagesSessionFile.read(files.session))
        let ben = try #require(ID16(uuidString: await pair.ben.accountID)), chat = try #require(ID16(uuidString: pair.conversation))
        try await eventually("Ana's snapshot has the chat") {
            files.snapshot(secrets: pair.ana.secrets, session: session)?.conversation(chat)?.state == .accepted
        }
        try await eventually("Ben has the chat") { await pair.ben.probe.conversations.contains { $0.id == pair.conversation } }
        try await pair.ana.engine.closeForTest()
        return World(pair: pair, files: files, session: session, benID: ben, chat: chat)
    }

    /// Ben's message, taken by the server while Plain is closed on Ana's phone.
    static func sent(_ text: String, _ w: World, in conversation: String? = nil) async throws -> String {
        let id = await w.pair.ben.send(text, in: conversation ?? w.pair.conversation)
        try await eventually("\(text) is sent") { await w.mark(text, in: conversation) == .sent }
        return id
    }

    // MARK: What goes

    @Test func theSenderSeesItArrivedWhilePlainIsClosed() async throws {
        let w = try await Self.world()
        let id = try await Self.sent("hi", w)
        let shown = try w.shown(id)
        #expect(await w.sender().sendDelivered([shown.id], for: shown))
        try await eventually("Ben sees that it arrived") { await w.mark("hi") == .delivered }
        #expect(await w.posts() == 1)
        #expect(await w.asks() == 2, "the sender's devices, then the receipt")
        #expect(await w.pair.ana.texts(in: w.pair.conversation).isEmpty, "Plain on Ana's phone took nothing in")
        await w.stop()
    }

    /// One push can come twice while another receipt is on its way.
    @Test func aMessageNamedTwiceIsToldOnce() async throws {
        let w = try await Self.world()
        let one = try w.shown(try await Self.sent("one", w)), two = try w.shown(try await Self.sent("two", w))
        #expect(await w.sender().sendDelivered([one.id, one.id, two.id], for: one))
        try await eventually("Ben sees that both arrived") {
            let (first, second) = (await w.mark("one"), await w.mark("two"))
            return first == .delivered && second == .delivered
        }
        await w.stop()
    }

    @Test func theAppsOwnReceiptsAfterItChangeNothing() async throws {
        let w = try await Self.world()
        let id = try await Self.sent("hi", w)
        let shown = try w.shown(id)
        #expect(await w.sender().sendDelivered([shown.id], for: shown))
        try await eventually("Ben sees that it arrived") { await w.mark("hi") == .delivered }
        await w.pair.ana.engine.setActive(true)
        // The check is there already, so it does not say that Ana's app has the message.
        try await eventually("Ana's app takes it in") { await w.pair.ana.texts(in: w.pair.conversation).contains("hi") }
        try await receiptIsIn(for: "hi", from: w.pair.ben, to: w.pair.ana, in: w.pair.conversation)
        #expect(await w.mark("hi") == .delivered)
        await w.pair.ana.engine.markRead(conversationID: w.pair.conversation)
        try await eventually("Ben sees it read") { await w.mark("hi") == .read }
        // Another of Ana's phones, late: read stays read.
        #expect(await w.sender().sendDelivered([shown.id], for: shown))
        try await eventually("Ben's phone has taken it") { await w.pair.server.queuedEnvelopes("ben") == 0 }
        #expect(await w.mark("hi") == .read)
        await w.stop()
    }

    /// As the app does: only to who wrote it, so nobody else learns anything.
    @Test func inAGroupItGoesToTheSenderAlone() async throws {
        let w = try await Self.world()
        let clock = w.pair.clock
        let cy = await TestDevice.make(transport: w.pair.server, baseURL: Pair.base, secret: "x", sleep: w.pair.sleep, now: { clock.now })
        try await cy.signUp(name: "cy", handle: "cy")
        await cy.engine.setActive(true)
        await w.pair.ana.engine.setActive(true)
        let cyID = await cy.accountID
        _ = try await w.pair.ana.engine.openConversation(withAccount: cyID)
        let group = try await w.pair.ana.engine.createGroup(name: "Trip", memberAccountIDs: [w.benID.uuidString, cyID])
        let groupID = try #require(ID16(uuidString: group))
        for d in [w.pair.ben, cy] { try await eventually("the group reaches everyone") { await d.probe.conversations.contains { $0.id == group } } }
        try await eventually("Ana's snapshot has the group") {
            w.files.snapshot(secrets: w.pair.ana.secrets, session: w.session)?.conversation(groupID) != nil
        }
        try await w.pair.ana.engine.closeForTest()
        await cy.engine.setActive(false)
        try await cy.engine.closeForTest()
        await w.pair.server.modelBlocks(true)

        let id = try await Self.sent("hi all", w, in: group)
        let before = await w.pair.server.deliveredClients(to: "cy").count
        let shown = try w.shown(id, in: groupID)
        #expect(await w.sender().sendDelivered([shown.id], for: shown))
        try await eventually("Ben sees that it arrived") { await w.mark("hi all", in: group) == .delivered }
        #expect(await w.pair.server.deliveredClients(to: "cy").count == before)
        await cy.probe.stop()
        await w.stop()
    }

    // MARK: What does not go

    /// Nothing is asked of the server either.
    @Test func nothingGoesForARequestABlockOrAChangedKey() async throws {
        let w = try await Self.world()
        let shown = try w.shown(try await Self.sent("hi", w))
        func refused(_ what: Testing.Comment, _ change: (inout TrustSnapshot) throws -> Void) async throws {
            let kept = try Data(contentsOf: w.files.trustSnapshot)
            try w.change(change)
            #expect(await w.sender().sendDelivered([shown.id], for: shown) == false, what)
            try DurableFile.publish(kept, at: w.files.trustSnapshot)
        }
        try await refused("a request") { $0.conversations[0].state = .request }
        try await refused("the chat is gone") { $0.conversations.removeAll() }
        let ben = w.benID
        func contact(_ s: TrustSnapshot) throws -> Int { try #require(s.contacts.firstIndex { $0.accountID == ben }) }
        try await refused("blocked") { $0.contacts[try contact($0)].blocked = true }
        try await refused("a changed key") { $0.contacts[try contact($0)].keyState = .changed }
        try await refused("not a contact") { $0.contacts.remove(at: try contact($0)) }
        try await refused("no longer a member") { s in s.conversations[0].members.removeAll { $0.account == ben } }
        #expect(await w.asks() == 0)
        #expect(await w.mark("hi") == .sent)
        await w.stop()
    }

    @Test func nothingGoesWithoutAnAccountOrItsKeys() async throws {
        let w = try await Self.world()
        let shown = try w.shown(try await Self.sent("hi", w))
        // Before the first unlock since a restart nothing in the Keychain can be read.
        #expect(await w.sender(secrets: InMemorySecretStore(process: .appExtension)).sendDelivered([shown.id], for: shown) == false)
        let snapshot = try Data(contentsOf: w.files.trustSnapshot)
        try Data("not a snapshot".utf8).write(to: w.files.trustSnapshot)
        #expect(await w.sender().sendDelivered([shown.id], for: shown) == false)
        try FileManager.default.removeItem(at: w.files.trustSnapshot)
        #expect(await w.sender().sendDelivered([shown.id], for: shown) == false)
        try DurableFile.publish(snapshot, at: w.files.trustSnapshot)
        // Another account's session, or this one signed in again.
        var next = w.session
        next.generation += 1
        try next.write(to: w.files.session)
        #expect(await w.sender().sendDelivered([shown.id], for: shown) == false)
        try w.session.write(to: w.files.session)
        // Sign Out, and Delete Account, which ends the same way.
        try await w.pair.ana.engine.signOut()
        #expect(await w.sender().sendDelivered([shown.id], for: shown) == false)
        #expect(await w.asks() == 0)
        #expect(await w.mark("hi") == .sent)
        await w.stop()
    }

    @Test(arguments: [true, false]) func aSignOutOrABlockWhileItIsMadeStopsIt(isSignOut: Bool) async throws {
        let w = try await Self.world()
        let shown = try w.shown(try await Self.sent("hi", w))
        let path = "/v1/accounts/\(w.benID.uuidString)/devices"
        await w.pair.server.hold(path)
        let sender = w.sender()
        let sending = Task { await sender.sendDelivered([shown.id], for: shown) }
        try await eventually("it asks for Ben's phones") { await w.pair.server.waitingCount(path) >= 1 }
        if isSignOut {
            try MessagesSessionFile(signedIn: false, generation: w.session.generation + 1, accountID: nil, deviceID: nil).write(to: w.files.session)
        } else {
            let ben = w.benID
            // As the app writes it: a block is no change of trust.
            try w.change(sameGeneration: true) { s in s.contacts[try #require(s.contacts.firstIndex { $0.accountID == ben })].blocked = true }
        }
        await w.pair.server.release(path)
        #expect(await sending.value == false)
        #expect(await w.posts() == 0)
        #expect(await w.mark("hi") == .sent)
        await w.stop()
    }

    @Test func aDeviceListThatFailsItsChecksGetsNothing() async throws {
        let w = try await Self.world()
        let shown = try w.shown(try await Self.sent("hi", w))
        // A new account key, which the snapshot does not pin.
        _ = try await w.pair.replaceKey(of: "ben")
        #expect(await w.sender().sendDelivered([shown.id], for: shown) == false)
        #expect(await w.posts() == 0)
        await w.stop()
    }

    /// One try: a refusal or a lost answer is not followed by another.
    @Test func aRefusalIsTheEndOfIt() async throws {
        let w = try await Self.world()
        let shown = try w.shown(try await Self.sent("hi", w))
        for (status, code) in [(429, "rate_limited"), (409, "membership_stale"), (409, "prekey_stale"), (409, "devices_changed"), (401, "session_invalid")] {
            let before = await w.posts()
            await w.pair.server.refuse("POST /v1/bundles", times: 1, status: status, code: code, forAccount: "ana")
            #expect(await w.sender().sendDelivered([shown.id], for: shown) == false)
            #expect(await w.posts() == before + 1, "\(code)")
        }
        #expect(!FileManager.default.fileExists(atPath: w.files.sessionEndMark.path), "the extension leaves no word of a refusal")
        #expect(await w.mark("hi") == .sent)
        await w.stop()
    }

    // MARK: Which notifications

    @Test func onlyAMessageTellsItsSender() async throws {
        let w = try NotificationsTests.World()
        let session = try #require(MessagesSessionFile.read(w.files.session))
        func shown(_ userInfo: [AnyHashable: Any]) async -> ShownMessage? { ShownMessage(await w.decide(userInfo), session: session) }
        let id = Identifiers.makeClientID(nowMs: NotificationsTests.now)
        let text = try w.seal(NotificationsTests.text("hi"), from: w.ana, in: w.group, clientID: id)
        #expect(await shown(w.push(text, k: "m", conversation: w.group)) == ShownMessage(id: id, sender: w.ana.id, conversation: w.group, session: session))
        #expect(ShownMessage(await w.decide(w.push(text, k: "m", conversation: w.group)), session: nil) == nil)

        let reaction = #"{"t":"reaction","target":""# + ID16.random().uuidString + #"","target_author":""# + w.me.id.uuidString + #"","emoji":"❤️","remove":false}"#
        #expect(await shown(w.push(try w.seal(reaction, from: w.ana, in: w.dm, notify: .quiet), k: "m", conversation: w.dm)) == nil)
        #expect(await shown(w.push(nil, k: "c", conversation: w.dm, s: 40, rs: 40)) == nil)
        let unsend = #"{"t":"unsend","target":""# + ID16.random().uuidString + #"","target_seq":42,"previous":{"seq":41,"sender":""#
            + w.ana.id.uuidString + #"","text":"before"}}"#
        #expect(await shown(w.push(try w.seal(unsend, from: w.ana, in: w.dm, notify: .retract, class: .control), k: "x", conversation: w.dm, rs: 40)) == nil)
        // It could not be checked, so "New message" shows and nobody is told.
        let forged = try w.seal(NotificationsTests.text("hi"), from: w.ana, in: w.dm, key: DeviceKey())
        #expect(await shown(w.push(forged, k: "m", conversation: w.dm)) == nil)
        #expect(await shown(try NotificationsTests.requestPush(w, from: ID16.random(), handle: "cy", in: ID16.random())) == nil)
    }

    #if os(iOS)
    @Test func theNotificationNamesTheMessageItsReceiptIsFor() async throws {
        let w = try NotificationsTests.World()
        func made(_ sealed: SealedEnvelope) async -> (UNNotificationContent, ShownMessage?) {
            let push = UNMutableNotificationContent()
            push.userInfo = w.push(sealed, k: "m", conversation: w.dm)
            push.categoryIdentifier = NotificationChoices.category
            let shown = ShownMessageSlot()
            let content = await NotificationPresenter.process(
                push, environment: ShareSendTests.environment(w.files), secrets: w.secrets.view(as: .appExtension), fetch: { _ in nil },
                nowMs: { NotificationsTests.now }, shown: shown, testCenter: NotificationPresenter.TestCenter()
            )
            return (content, shown.message)
        }
        let id = Identifiers.makeClientID(nowMs: NotificationsTests.now)
        let (content, message) = await made(try w.seal(NotificationsTests.text("hi"), from: w.ana, in: w.dm, clientID: id))
        #expect(content.body == "hi")
        #expect(message?.id == id && message?.sender == w.ana.id && message?.conversation == w.dm)
        let (unchecked, nobody) = await made(try w.seal(NotificationsTests.text("hi"), from: w.ana, in: w.dm, key: DeviceKey()))
        #expect(unchecked.body == NotificationChoices.genericBody && nobody == nil)
    }
    #endif

    // MARK: One at a time, within its time and the server's limit

    /// Stands in for iOS's background time.
    final class Background: SharedLockAssertionPort, @unchecked Sendable {
        final class Granted: SharedLockAssertion { let ended = Flag(); func end() { ended.set() } }
        let hub = AssertionHub()
        let refuses: Bool
        /// Its time is over before the work under it is known.
        let expiresAtOnce: Bool
        private let state = Mutex<(granted: [Granted], expire: (@Sendable () -> Void)?, refusals: Int)>(([], nil, 0))
        var refusals: Int { state.withLock { $0.refusals } }
        init(refuses: Bool = false, expiresAtOnce: Bool = false) {
            self.refuses = refuses
            self.expiresAtOnce = expiresAtOnce
        }
        var granted: [Granted] { state.withLock { $0.granted } }
        var expiry: (@Sendable () -> Void)? { state.withLock { $0.expire } }
        func expire() { expiry?() }
        func port(for fd: Int32) -> any SharedLockAssertionPort { self }
        func start(name: String, onExpire: @escaping @Sendable () -> Void, completion: @escaping @Sendable ((any SharedLockAssertion)?) -> Void) {
            guard !refuses else {
                state.withLock { $0.refusals += 1 }
                return completion(nil)
            }
            let granted = Granted()
            state.withLock { $0.granted.append(granted); $0.expire = onExpire }
            if expiresAtOnce { onExpire() }
            completion(granted)
        }
    }

    /// Each post as it starts; `hangs` holds it until it is cancelled.
    final class Posts: Sendable {
        let all = Mutex<[[ID16]]>([])
        let hangs: Bool
        let gate = Flag()
        init(hangs: Bool = false) { self.hangs = hangs }
        func post(_ ids: [ID16]) async {
            all.withLock { $0.append(ids) }
            if hangs { try? await eventually("it is let go or cancelled") { gate.isSet } }
        }
        var ids: [[ID16]] { all.withLock { $0 } }
    }

    static func message(by sender: ID16, in conversation: ID16) -> ShownMessage {
        ShownMessage(
            id: .random(), sender: sender, conversation: conversation,
            session: MessagesSessionFile(signedIn: true, generation: 1, accountID: nil, deviceID: nil)
        )
    }

    /// Twenty notifications at once, from one person: the first receipt is on its way while the
    /// others come, and one more names them all.
    @Test func aBurstFromOnePersonIsTwoReceipts() async throws {
        let posts = Posts(hangs: true), background = Background()
        let receipts = DeliveredReceipts(port: background) { ids, _ in await posts.post(ids) }
        let sender = ID16.random(), chat = ID16.random()
        let burst = (0..<20).map { _ in Self.message(by: sender, in: chat) }
        await receipts.send(burst[0])
        try await eventually("the first is on its way") { posts.ids.count == 1 }
        for m in burst.dropFirst() { await receipts.send(m) }
        #expect(posts.ids.count == 1)
        posts.gate.set()
        try await eventually("all are told, and the background time is given back") {
            posts.ids.flatMap { $0 }.count == 20 && background.granted.count == 1 && background.granted[0].ended.isSet
        }
        #expect(posts.ids == [[burst[0].id], burst.dropFirst().map(\.id)])
    }

    /// Past the limit the rest is left to the app, and the next minute starts afresh.
    @Test func aMinuteHasALimit() async throws {
        let posts = Posts(), background = Background()
        let clock = Mutex(ContinuousClock.now)
        let receipts = DeliveredReceipts(port: background, now: { clock.withLock { $0 } }) { ids, _ in await posts.post(ids) }
        let chat = ID16.random()
        for _ in 0..<30 { await receipts.send(Self.message(by: .random(), in: chat)) }
        try await eventually("it is done") { !background.granted.isEmpty && background.granted.allSatisfy(\.ended.isSet) }
        #expect(posts.ids.count == NotificationChoices.receiptsPerMinute)
        // Five phones of one account together stay below the server's 120.
        #expect(NotificationChoices.receiptsPerMinute * MessagesRules.maxDevicesPerAccount <= 100)
        clock.withLock { $0 += .seconds(61) }
        await receipts.send(Self.message(by: .random(), in: chat))
        try await eventually("the next minute's goes") { posts.ids.count == NotificationChoices.receiptsPerMinute + 1 }
    }

    @Test func aSlowLinkIsGivenUp() async throws {
        let posts = Posts(hangs: true), background = Background()
        let receipts = DeliveredReceipts(limit: .milliseconds(50), port: background) { ids, _ in await posts.post(ids) }
        await receipts.send(Self.message(by: .random(), in: .random()))
        try await eventually("the background time is given back") { background.granted.first?.ended.isSet == true }
        #expect(posts.ids.count == 1)
    }

    /// iOS ends the extension's time: what is under way is cancelled and the rest dropped.
    @Test func theEndOfTheBackgroundTimeDropsTheRest() async throws {
        let posts = Posts(hangs: true), background = Background()
        let receipts = DeliveredReceipts(limit: .seconds(60), port: background) { ids, _ in await posts.post(ids) }
        await receipts.send(Self.message(by: .random(), in: .random()))
        try await eventually("the first is on its way") { posts.ids.count == 1 }
        await receipts.send(Self.message(by: .random(), in: .random()))
        background.expire()
        try await eventually("it ends") { background.granted[0].ended.isSet }
        #expect(posts.ids.count == 1)
        // The next notification's goes again.
        posts.gate.set()
        await receipts.send(Self.message(by: .random(), in: .random()))
        try await eventually("the next one goes") { posts.ids.count == 2 }
    }

    @Test func timeThatIsOverBeforeTheWorkStartsSendsNothing() async throws {
        let posts = Posts(), background = Background(expiresAtOnce: true)
        let receipts = DeliveredReceipts(port: background) { ids, _ in await posts.post(ids) }
        await receipts.send(Self.message(by: .random(), in: .random()))
        try await eventually("the next one asks again") {
            await receipts.send(Self.message(by: .random(), in: .random()))
            return background.granted.count >= 2
        }
        #expect(posts.ids.isEmpty)
    }

    /// Late word of the time before is not about the receipt under way now.
    @Test func theEndOfAnEarlierTimeCancelsNothingLater() async throws {
        let background = Background(), second = ID16.random()
        let cancelled = Flag(), started = Flag(), letGo = Flag()
        let receipts = DeliveredReceipts(limit: .seconds(60), port: background) { _, shown in
            guard shown.sender == second else { return }
            started.set()
            try? await eventually("it is let go") { letGo.isSet }
            if Task.isCancelled { cancelled.set() }
        }
        await receipts.send(Self.message(by: .random(), in: .random()))
        try await eventually("the first is done") { background.granted.first?.ended.isSet == true }
        let late = try #require(background.expiry)
        await receipts.send(Self.message(by: second, in: .random()))
        try await eventually("the next is on its way") { started.isSet }
        late()
        letGo.set()
        try await eventually("the next is done") { background.granted.count == 2 && background.granted[1].ended.isSet }
        #expect(!cancelled.isSet)
    }

    /// iOS can suspend the process before cancelled work unwinds: a push that wakes it again asks
    /// for time of its own, and the old work takes nothing of it along.
    @Test func aMessageAfterTheEndIsNotLostToTheWorkBefore() async throws {
        let background = Background(), first = Self.message(by: .random(), in: .random()), second = Self.message(by: .random(), in: .random())
        let letGo = Flag(), firstIsIn = Flag(), secondIsIn = Flag(), secondLetGo = Flag()
        let receipts = DeliveredReceipts(limit: .seconds(60), port: background) { ids, _ in
            let isFirst = ids == [first.id]
            (isFirst ? firstIsIn : secondIsIn).set()
            // Takes no notice of its cancellation, as work that was suspended.
            let gate = isFirst ? letGo : secondLetGo
            await Task { try? await eventually("it is let go") { gate.isSet } }.value
        }
        await receipts.send(first)
        try await eventually("the first is on its way") { firstIsIn.isSet }
        background.expire()
        await receipts.send(second)
        try await eventually("the second has its own time") { background.granted.count == 2 && secondIsIn.isSet }
        letGo.set()
        try await eventually("the first ends") { background.granted[0].ended.isSet }
        #expect(!background.granted[1].ended.isSet)
        secondLetGo.set()
        try await eventually("the second ends") { background.granted[1].ended.isSet }
    }

    // MARK: The notification first

    @Test func theReceiptStartsOnlyOnceIOSHasTheNotification() async throws {
        let order = Mutex<[String]>([]), told = Flag()
        let message = Self.message(by: .random(), in: .random())
        let handOver = NotificationHandOver(fallback: "New message") { content in order.withLock { $0.append(content) } }
        handOver.start(
            make: { _, shown in
                shown.set(message)
                return "Ana: hi"
            },
            tell: { shown in
                order.withLock { $0.append(shown == message ? "receipt" : "another") }
                told.set()
            }
        )
        try await eventually("the sender is told") { told.isSet }
        #expect(order.withLock { $0 } == ["Ana: hi", "receipt"])
        handOver.expire()
        #expect(order.withLock { $0 } == ["Ana: hi", "receipt"], "one notification")
    }

    /// iOS ends the time while the notification is being made: the generic row, and no receipt.
    @Test func anEndedTimeShowsTheFallbackAndTellsNobody() async throws {
        let shownRows = Mutex<[String]>([]), told = Flag(), making = Flag(), made = Flag()
        let handOver = NotificationHandOver(fallback: "New message") { content in shownRows.withLock { $0.append(content) } }
        let message = Self.message(by: .random(), in: .random())
        handOver.start(
            make: { gate, shown in
                making.set()
                try? await eventually("iOS ends the time") { gate.isClosed }
                shown.set(message)
                made.set()
                return "Ana: hi"
            },
            tell: { _ in told.set() }
        )
        try await eventually("it is being made") { making.isSet }
        handOver.expire()
        try await eventually("it is made, too late") { made.isSet }
        await handOver.ended()
        #expect(shownRows.withLock { $0 } == ["New message"])
        #expect(!told.isSet)
    }

    @Test func withoutBackgroundTimeNothingStarts() async throws {
        let posts = Posts(), background = Background(refuses: true)
        let receipts = DeliveredReceipts(port: background) { ids, _ in await posts.post(ids) }
        await receipts.send(Self.message(by: .random(), in: .random()))
        try await eventually("the next one asks again") {
            await receipts.send(Self.message(by: .random(), in: .random()))
            return background.refusals >= 2
        }
        #expect(posts.ids.isEmpty)
    }
}

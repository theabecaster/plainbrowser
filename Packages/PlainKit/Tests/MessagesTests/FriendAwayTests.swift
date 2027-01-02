import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A chat of two with someone none of whose devices can take a message now: the message waits whole
/// and goes by itself when they are back (docs/messages-protocol.md §7 rule 3).
@Suite(.serialized, .timeLimit(.minutes(5))) struct FriendAwayTests {
    /// Ana writes, Ben is away. The clock moves only by hand.
    private struct Away: Sendable {
        let server: FakeServer
        let ana: TestDevice
        let ben: TestDevice
        let conversation: String
        let account: ID16
        let phone: ID16
        let time: HandTime

        static func device(_ server: FakeServer, _ time: HandTime, secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL? = nil) async -> TestDevice {
            await TestDevice.make(
                transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: { await time.wait($0) },
                now: { time.clock.now }
            )
        }

        static func make(directory: URL? = nil) async throws -> Away {
            let server = FakeServer(), time = HandTime()
            await server.useClock(time.clock)
            let ana = await device(server, time, directory: directory), ben = await device(server, time)
            for (d, name) in [(ana, "ana"), (ben, "ben")] {
                try await d.signUp(name: name, handle: name)
                await d.engine.setActive(true)
                try await eventually("\(name)'s stream") { await d.probe.connection == .connected }
            }
            let account = try #require(ID16(uuidString: await ben.accountID))
            let conversation = try await ana.engine.openConversation(withAccount: account.uuidString)
            _ = await ana.send("hi", in: conversation)
            try await eventually("Ben has hi") { await ben.texts(in: conversation) == ["hi"] }
            _ = await ben.send("hey", in: conversation)
            try await eventually("Ana has hey") { await ana.texts(in: conversation) == ["hi", "hey"] }
            // Ana's word that it came goes first too: sent days later, it asks for his devices again.
            try await receiptIsIn(for: "hey", from: ben, to: ana, in: conversation)
            let phone = try #require(await ben.engine.own).device
            let away = Away(server: server, ana: ana, ben: ben, conversation: conversation, account: account, phone: phone, time: time)
            try await eventually("nothing on its way") { await away.rows().isEmpty }
            await ben.engine.setActive(false)
            await server.setDormant(phone, true)
            await ana.engine.forgetDevicesForTest()
            time.hold()
            return away
        }

        var now: Int64 { Int64(time.clock.now) }
        var devices: String { "GET /v1/accounts/\(account.uuidString)/devices" }
        /// How often Ana's phone asked for Ben's devices.
        func looks() async -> Int { await server.requests(forAccount: "ana").filter { $0 == devices }.count }
        func posted(_ id: String) async -> Bool { await server.postedBundleClientIDs.contains { $0.uuidString == id } }

        struct Row: Sendable {
            let id: String, state: Int64, error: String?, next: Int64, attempts: Int64
            var waits: Bool { error == MessagesEngine.OutboxItem.prekeyWait }
        }

        func rows() async -> [Row] {
            let store = await ana.engine.store
            return (try? await store?.read { db in
                try PlainSQLite.Row.fetchAll(db, sql: "SELECT client_id, state, last_error, next_attempt_at, attempts FROM outbox WHERE kind = 0 ORDER BY id").map {
                    Row(
                        id: ID16($0["client_id"] as Data)?.uuidString ?? "", state: $0["state"], error: $0["last_error"], next: $0["next_attempt_at"],
                        attempts: $0["attempts"]
                    )
                }
            }) ?? []
        }

        func delivery(_ text: String) async -> MessageItem.Delivery? { await ana.item(text, in: conversation)?.delivery }

        /// Ana's text, waiting for Ben.
        @discardableResult
        func waiting(_ text: String) async throws -> String {
            let id = await ana.send(text, in: conversation)
            try await eventually("\(text) waits") {
                let all = await rows()
                return all.first?.waits == true && all.contains { $0.id == id }
            }
            return id
        }

        /// The next look by itself, once its wait runs.
        func passToNextLook() async throws {
            let next = try #require(await rows().first).next
            try await eventually("the wait for the next look runs") { time.waits(until: next) }
            time.pass(to: next)
        }

        func back() async {
            await server.setDormant(phone, false)
            await ben.engine.setActive(true)
        }

        /// Time passes while he is away; the look it brings has ended.
        func pass(days: Double) async throws {
            time.pass(days * 86_400)
            try await eventually("looked") { await rows().first.map { $0.next > now } == true }
        }

        /// Before a check that nothing happened: there is no event to wait for.
        func quiet() async throws { try await Task.sleep(for: .milliseconds(200)) }

        /// He is back, and Ana opens the chat.
        func backAndOpened() async throws {
            await back()
            try await eventually("Ben's phone has keys for today") { await server.hasCurrentPrekey("ben", phone) }
            time.pass(FixedChoices.messagesAwayLookGap + 1)
            await ana.engine.setVisible(true, conversationID: conversation)
        }

        /// Ben's texts from Ana since he went away.
        func came() async -> [String] { Array(await ben.texts(in: conversation).dropFirst(2)) }

        /// The last message on Ben's phone.
        func last() async -> MessageItem? { await ben.engine.messages(conversationID: conversation, limit: 50).items.last }

        func stop(_ others: TestDevice...) async {
            time.release()
            for d in [ana, ben] + others {
                await d.engine.setActive(false)
                await d.probe.stop()
            }
        }
    }

    // MARK: Waiting

    @Test func theTextWaitsWholeAndSaysSo() async throws {
        let a = try await Away.make()
        let ids = [try await a.waiting("one"), await a.ana.send("two", in: a.conversation), await a.ana.send("three", in: a.conversation)]
        for id in ids { #expect(await !a.posted(id), "nothing goes to this account's own devices alone") }
        try await eventually("each says it waits") {
            for text in ["one", "two", "three"] { guard await a.delivery(text) == .waitingToSend else { return false } }
            return true
        }
        #expect(await a.ana.probe.conversations.first { $0.id == a.conversation }?.previewDelivery == .waitingToSend)
        #expect(await a.ana.engine.sendsGoing() == false)
        await a.back()
        try await a.passToNextLook()
        try await eventually("Ben has all, in order", seconds: 30) { await a.came() == ["one", "two", "three"] }
        try await eventually("sent") { await a.delivery("three") ?? .sending >= .sent }
        #expect(await a.server.postedBundleClientIDs.filter { ids.contains($0.uuidString) }.count == 3)
        await a.stop()
    }

    enum Sign: String, CaseIterable, Sendable { case connect, open, envelope, devices, relaunch }

    /// Each finds that Ben is back long before the next look by itself.
    @Test(arguments: Sign.allCases) func itGoesAtASign(_ sign: Sign) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-friend-away-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = try await Away.make(directory: sign == .relaunch ? directory : nil)
        try await a.waiting("one")
        for _ in 0..<8 {
            let before = try #require(await a.rows().first).attempts
            try await a.passToNextLook()
            try await eventually("looked") { await a.rows().first.map { $0.attempts > before } == true }
        }
        a.time.pass(FixedChoices.messagesAwayLookGap + 1)
        #expect(try #require(await a.rows().first).next > a.now + 60_000)
        await a.server.setDormant(a.phone, false)
        var ana = a.ana
        switch sign {
        case .connect:
            await a.ana.engine.setActive(false)
            await a.ana.engine.setActive(true)
        case .open: await a.ana.engine.setVisible(true, conversationID: a.conversation)
        case .envelope:
            await a.ben.engine.setActive(true)
            _ = await a.ben.send("back", in: a.conversation)
        case .devices: _ = try await a.ana.engine.refreshDevices(a.account)
        case .relaunch:
            try await a.ana.engine.closeForTest()
            await a.ana.probe.stop()
            ana = await Away.device(a.server, a.time, secrets: a.ana.secrets, directory: directory)
            try await eventually("Ana is back") { [ana] in await ana.probe.account.isReady }
            await ana.engine.setActive(true)
        }
        await a.ben.engine.setActive(true)
        try await eventually("Ben has it", seconds: 30) { await a.ben.texts(in: a.conversation).contains("one") }
        await a.stop(ana)
    }

    /// A phone that is opened again and again, and a chat opened again and again.
    @Test func manySignsMakeFewLooks() async throws {
        let a = try await Away.make()
        try await a.waiting("one")
        for _ in 0..<7 {
            let before = try #require(await a.rows().first).attempts
            try await a.passToNextLook()
            try await eventually("looked") { await a.rows().first.map { $0.attempts > before } == true }
        }
        let looked = await a.looks()
        for _ in 0..<10 {
            await a.ana.engine.setVisible(true, conversationID: a.conversation)
            await a.ana.engine.setVisible(false, conversationID: a.conversation)
        }
        try await a.quiet()
        #expect(await a.looks() <= looked + 1)
        await a.stop()
    }

    /// Five weeks with Plain open all the time, the worst there is.
    @Test func aLongWaitCostsNextToNothing() async throws {
        let a = try await Away.make()
        try await a.waiting("one")
        let start = a.now, looked = await a.looks(), posted = await a.server.postedBundleClientIDs.count
        while a.now - start < 35 * 86_400_000 {
            let before = try #require(await a.rows().first).attempts
            try await a.passToNextLook()
            try await eventually("looked") { await a.rows().first.map { $0.attempts > before } == true }
        }
        let count = await a.looks() - looked
        print("MEASURE a wait of 35 days: \(count) small requests")
        #expect(count <= 35 * 4 + 12)
        #expect(await a.server.postedBundleClientIDs.count == posted)
        #expect(await a.delivery("one") == .waitingToSend)
        await a.stop()
    }

    // MARK: What goes on meanwhile

    /// Ben's devices are asked for and the answer never comes: Cy's text goes.
    @Test func anotherChatNeverWaits() async throws {
        let a = try await Away.make()
        a.time.release()
        let cy = await Away.device(a.server, a.time)
        try await cy.signUp(name: "cy", handle: "cy")
        await cy.engine.setActive(true)
        let other = try await a.ana.engine.openConversation(withAccount: await cy.accountID)
        _ = await a.ana.send("hi cy", in: other)
        try await eventually("Cy has it") { await cy.texts(in: other) == ["hi cy"] }
        a.time.hold()
        try await a.waiting("one")
        await a.server.hold(a.devices, of: "ana")
        try await a.passToNextLook()
        try await eventually("a look is under way") { await a.server.waitingCount(a.devices) == 1 }
        _ = await a.ana.send("now", in: other)
        try await eventually("Cy has the next") { await cy.texts(in: other) == ["hi cy", "now"] }
        #expect(await a.server.waitingCount(a.devices) == 1)
        // An answer from a notification does not wait for Ben either, nor for a reaction to his text.
        try await a.ana.engine.react(emoji: "👍", messageID: try #require(await a.rows().first).id, conversationID: a.conversation)
        #expect(await a.ana.engine.sendDueNow(within: 5))
        await a.server.release(a.devices)
        await a.stop(cy)
    }

    /// A reaction to a message Ben had before he went away is not held by the text.
    @Test func aReactionGoesPastTheText() async throws {
        let a = try await Away.make()
        try await a.waiting("one")
        _ = await a.ana.send("two", in: a.conversation)
        let target = try #require(await a.ana.item("hey", in: a.conversation)).id
        let posted = await a.server.postedBundleClientIDs.count
        try await a.ana.engine.react(emoji: "👍", messageID: target, conversationID: a.conversation)
        try await eventually("the reaction went") { await a.server.postedBundleClientIDs.count == posted + 1 }
        #expect(await a.rows().count == 2)
        await a.stop()
    }

    @Test func editAndUndoSendWorkWhileItWaits() async throws {
        let a = try await Away.make()
        let one = try await a.waiting("one")
        _ = await a.ana.send("two", in: a.conversation)
        try await a.ana.engine.edit(messageID: one, conversationID: a.conversation, text: "one, better")
        let three = await a.ana.send("three", in: a.conversation)
        try await a.ana.engine.unsend(messageID: three, conversationID: a.conversation)
        #expect(await a.ana.texts(in: a.conversation).suffix(2) == ["one, better", "two"])
        // Days later, a text that never left can still be taken back.
        try await a.pass(days: 3)
        let two = try #require(await a.ana.item("two", in: a.conversation))
        #expect(two.canUnsend && two.canEdit)
        try await a.ana.engine.edit(messageID: one, conversationID: a.conversation, text: "one, best")
        try await a.ana.engine.unsend(messageID: two.id, conversationID: a.conversation)
        try await a.backAndOpened()
        try await eventually("Ben has the text as it is now", seconds: 30) { await a.came() == ["one, best"] }
        try await eventually("nothing is left") { await a.rows().isEmpty }
        #expect(await a.came() == ["one, best"])
        #expect(await a.ben.item("one, best", in: a.conversation)?.editCount == 0)
        await a.stop()
    }

    /// The first is taken back, or deleted: the one behind it waits in its place.
    @Test(arguments: [true, false]) func theNextTakesItsPlace(deletes: Bool) async throws {
        let a = try await Away.make()
        let one = try await a.waiting("one")
        let two = await a.ana.send("two", in: a.conversation)
        if deletes {
            #expect(await a.ana.engine.deleteLocallyOutcome(messageID: one, conversationID: a.conversation))
        } else {
            try await a.ana.engine.unsend(messageID: one, conversationID: a.conversation)
        }
        try await eventually("two waits") { await a.rows().first.map { $0.id == two && $0.waits } == true }
        #expect(await !a.posted(two))
        await a.stop()
    }

    @Test(arguments: [true, false]) func deletingOrBlockingEndsTheLooks(deletes: Bool) async throws {
        let a = try await Away.make()
        try await a.waiting("one")
        if deletes {
            try await a.ana.engine.deleteConversation(conversationID: a.conversation)
            try await eventually("gone") { await a.rows().isEmpty }
        } else {
            try await a.ana.engine.setBlocked(true, accountID: a.account.uuidString)
        }
        let looked = await a.looks()
        await a.back()
        for _ in 0..<4 {
            a.time.pass(86_400)
            try await a.quiet()
        }
        #expect(await a.looks() == looked)
        #expect(await !a.ben.texts(in: a.conversation).contains("one"))
        if !deletes {
            // Unblocked, it goes.
            try await a.ana.engine.setBlocked(false, accountID: a.account.uuidString)
            try await eventually("Ben has it", seconds: 30) { await a.came() == ["one"] }
        }
        await a.stop()
    }

    /// Plain in the background asks for nothing; opened again, it looks.
    @Test func nothingIsAskedForInTheBackground() async throws {
        let a = try await Away.make()
        try await a.waiting("one")
        await a.ana.engine.setActive(false)
        let looked = await a.looks()
        for _ in 0..<4 {
            a.time.pass(86_400)
            try await a.quiet()
        }
        #expect(await a.looks() == looked)
        await a.back()
        await a.ana.engine.setActive(true)
        try await eventually("Ben has it", seconds: 30) { await a.came() == ["one"] }
        await a.stop()
    }

    /// Photos of a deleted account's chat do not go up at all.
    @Test func nothingGoesUpForADeletedAccount() async throws {
        let a = try await Away.make()
        let media = MediaTests(), picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: a.ana, in: a.conversation)
        try await eventually("the photo waits") { await a.rows().first?.waits == true }
        await a.server.inject(["kind": "account_deleted", "at": a.time.clock.now, "account_id": a.account.uuidString], to: "ana")
        try await eventually("not sent", seconds: 30) { await media.item(photo, on: a.ana, in: a.conversation)?.delivery == .failed }
        #expect(await a.server.count("POST /v1/attachments") == 0)
        await a.stop()
    }

    /// Blocked while his devices are asked for: the answer lets nothing go.
    @Test func aBlockDuringALookHoldsIt() async throws {
        let a = try await Away.make()
        let id = try await a.waiting("one")
        await a.back()
        await a.server.hold(a.devices, of: "ana")
        try await a.passToNextLook()
        try await eventually("a look is under way") { await a.server.waitingCount(a.devices) == 1 }
        try await a.ana.engine.setBlocked(true, accountID: a.account.uuidString)
        await a.server.release(a.devices)
        try await a.quiet()
        #expect(await a.rows().first.map { $0.id == id && $0.waits } == true)
        #expect(await !a.posted(id))
        await a.stop()
    }

    /// A countdown that waited for months, its words edited and with a reaction: still one
    /// countdown, and no answer in another chat waits for the reaction.
    @Test func anEditedCountdownGoesAsOneAfterMonths() async throws {
        let a = try await Away.make()
        let sent = Identifiers.makeClientID(nowMs: a.time.clock.now).uuidString
        await a.ana.engine.send(
            OutgoingMessage(text: "lunch", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")), id: sent,
            sentAt: Date(timeIntervalSince1970: Double(a.now) / 1000), conversationID: a.conversation
        )
        try await eventually("it waits") { await a.rows().first?.waits == true }
        try await a.ana.engine.edit(messageID: sent, conversationID: a.conversation, text: "late lunch")
        try await a.ana.engine.react(emoji: "🎉", messageID: sent, conversationID: a.conversation)
        let store = try #require(await a.ana.engine.store)
        #expect(try await store.read { try $0.int("SELECT count(*) FROM outbox WHERE countdown_action_lc IS NOT NULL") } == 0)
        try await a.pass(days: 29)
        try await a.backAndOpened()
        try await eventually("Ben has the countdown", seconds: 30) { await a.last()?.countdown != nil }
        try await eventually("and the reaction") { await a.last()?.reactions.map(\.emoji) == ["🎉"] }
        #expect(await a.last()?.text?.contains("late lunch") == true)
        #expect(await a.last()?.editCount == 0)
        try await eventually("nothing is left") {
            (try? await store.read { try $0.int("SELECT count(*) FROM outbox WHERE state IN (1, 2, 6)") }) == 0
        }
        await a.stop()
    }

    // MARK: Photos

    @Test func aPhotoGoesUpOnlyWhenItCanGo() async throws {
        let a = try await Away.make()
        let media = MediaTests(), picks = MediaTests.Picks()
        let photo = await media.send([OutgoingAttachment(kind: .photo, file: picks.photo())], text: "look", from: a.ana, in: a.conversation)
        try await eventually("the photo waits") { await a.rows().first?.waits == true }
        #expect(await a.server.count("POST /v1/attachments") == 0)
        #expect(await media.item(photo, on: a.ana, in: a.conversation)?.delivery == .waitingToSend)
        _ = await a.ana.send("after", in: a.conversation)
        try await a.ana.engine.react(emoji: "👍", messageID: photo, conversationID: a.conversation)
        try await a.pass(days: 40)
        #expect(await a.server.count("POST /v1/attachments") == 0)
        try await a.backAndOpened()
        try await eventually("both, in order", seconds: 30) { await a.came() == ["media:1:look", "after"] }
        try await eventually("the reaction went after its photo") {
            await a.ben.engine.messages(conversationID: a.conversation, limit: 50).items.suffix(2).first?.reactions.map(\.emoji) == ["👍"]
        }
        await a.stop()
    }

    // MARK: Uploads in parts

    private static let part = "PUT /v1/attachments/"

    /// Ana's file lost a part's answer, and then Ben went away: it waits for him, with its upload open.
    private func waitsInParts(_ picks: MediaTests.Picks) async throws -> (away: Away, id: String) {
        let a = try await Away.make()
        await a.back()
        await a.server.setTakesParts(true)
        await a.server.fail("PUT /bucket/", times: 1)
        await a.server.loseAnswer(Self.part, times: 1)
        await a.server.hold(Self.part)
        a.time.release()
        let id = await MediaTests().send([OutgoingAttachment(kind: .file, file: picks.file("a.bin", bytes: 20_000), name: "a.bin")], from: a.ana, in: a.conversation)
        try await eventually("a part is on its way") { await a.server.waitingCount(Self.part) == 1 }
        a.time.hold()
        await a.ben.engine.setActive(false)
        await a.server.setDormant(a.phone, true)
        await a.ana.engine.forgetDevicesForTest()
        await a.server.release(Self.part)
        let store = try #require(await a.ana.engine.store)
        try await eventually("the next try is set") {
            (try? await store.read { try $0.int("SELECT count(*) FROM attachment WHERE state = 10 AND attempts = 2") }) == 1
        }
        a.time.pass(FixedChoices.messagesTransferRetries[1] * 1.5)
        try await eventually("it waits") { await a.rows().first?.waits == true }
        return (a, id)
    }

    /// Also one that was cut asks first whether he can take it, and then goes on where it was.
    @Test(.timeLimit(.minutes(2))) func anUploadInPartsAsksBeforeItGoesOn() async throws {
        let (a, _) = try await waitsInParts(MediaTests.Picks())
        try await a.pass(days: 0.01)
        #expect(await a.server.partLog.count == 1)
        #expect(await a.server.count("GET /v1/attachments/") == 0)
        try await a.backAndOpened()
        try await eventually("Ben has it", seconds: 30) { await a.came().count == 1 }
        #expect(await a.server.resumableReserves == 1)
        #expect(await a.server.partLog.reduce(0) { $0 + $1.range.count } == AttachmentCipher.sealedLength(plaintextLength: 20_000))
        await a.stop()
    }

    /// The places are for uploads that go on: another chat's take its own, and it goes up again later.
    @Test(.timeLimit(.minutes(2))) func anUploadThatWaitsForAFriendHoldsNoOther() async throws {
        let picks = MediaTests.Picks(), media = MediaTests()
        let (a, _) = try await waitsInParts(picks)
        let cora = await Away.device(a.server, a.time)
        try await cora.signUp(name: "cora", handle: "cora")
        await cora.engine.setActive(true)
        let other = try await a.ana.engine.openConversation(withAccount: cora.accountID)
        let store = try #require(await a.ana.engine.store)
        try await store.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER all_in_parts AFTER INSERT ON main.attachment WHEN NEW.direction = 1
                BEGIN UPDATE attachment SET whole_cut = 1 WHERE id = NEW.id; END
                """)
        }
        await a.server.hold(Self.part)
        for name in ["b.bin", "c.bin"] {
            _ = await media.send([OutgoingAttachment(kind: .file, file: picks.file(name, bytes: 20_000), name: name)], from: a.ana, in: other)
        }
        // The place can come while the one without it still stores that: it then looks again after the first rest.
        let looksAgain = a.now + Int64(FixedChoices.messagesTransferRetries[0] * 1000)
        try await eventually("both have a place") {
            if a.time.waits(until: looksAgain) { a.time.pass(to: looksAgain) }
            return await a.server.resumableReserves == 3
        }
        await a.server.release(Self.part)
        try await eventually("Cora has both", seconds: 30) { await cora.texts(in: other).count == 2 }
        #expect(await a.rows().first?.waits == true)
        try await eventually("its upload was given up") { await a.server.count("DELETE /v1/attachments/") == 1 }
        try await a.backAndOpened()
        try await eventually("Ben has his", seconds: 30) { await a.came().count == 1 }
        await a.stop(cora)
    }

    /// A text behind it waits for him as behind any photo, and goes with it at his return.
    @Test(.timeLimit(.minutes(2))) func aTextBehindAnUploadInPartsWaitsNoLonger() async throws {
        let (a, id) = try await waitsInParts(MediaTests.Picks())
        _ = await a.ana.send("after", in: a.conversation)
        // No step of the upload's ladder stands between his return and the two.
        try await a.backAndOpened()
        let back = a.now
        try await eventually("both, in order", seconds: 30) { await a.came().count == 2 }
        #expect(await a.came().last == "after")
        #expect(a.now == back)
        #expect(await MediaTests().item(id, on: a.ben, in: a.conversation) != nil)
        await a.stop()
    }

    // MARK: The friend's side changes

    /// Signed in on a new phone; the old one stays away.
    @Test func aNewPhoneTakesIt() async throws {
        let a = try await Away.make()
        try await a.waiting("one")
        let secrets = InMemorySecretStore()
        try secrets.store(try #require(try a.ben.secrets.accountKey(a.account)), account: a.account)
        a.time.release()
        let new = await Away.device(a.server, a.time, secrets: secrets)
        try await new.engine.signInForDevelopment(name: "ben")
        try await eventually("the new phone is ready") { await new.probe.account.isReady }
        await new.engine.setActive(true)
        try await eventually("it has the text", seconds: 30) { await new.texts(in: a.conversation).contains("one") }
        await a.stop(new)
    }

    /// A new key while it waits: a verified friend's waits for the Accept, and anyone else's is taken by
    /// itself (protocol §6), so the text goes.
    @Test(arguments: [true, false]) func aChangedKeyIsAskedAboutAsAlways(verified: Bool) async throws {
        let a = try await Away.make()
        if verified {
            let key = try #require(await a.ana.engine.pin(of: a.account)).head.list.accountKey
            await a.ana.engine.reconcileTrust(a.account, key: Base64URL.encode(key.raw), verified: true, auto: false)
            try #require(await a.ana.engine.pin(of: a.account)?.state == .verified)
        }
        try await a.waiting("one")
        a.time.release()
        let new = try await Pair.replaceKey(of: "ben", on: a.server, sleep: { [time = a.time] in await time.wait($0) }, now: { [time = a.time] in time.clock.now })
        if verified {
            try await eventually("held for the Accept", seconds: 30) { await a.rows().first?.state == StoredOutboxState.waiting.rawValue }
            #expect(await !new.texts(in: a.conversation).contains("one"))
            await a.ana.engine.acceptCandidate(a.account, verified: false)
        }
        try await eventually("it goes", seconds: 30) { await new.texts(in: a.conversation).contains("one") }
        await a.stop(new)
    }

    /// No one is left to take it: it says so, and is not shown as sent.
    @Test func aDeletedAccountEndsTheWait() async throws {
        let a = try await Away.make()
        let id = try await a.waiting("one")
        await a.server.inject(["kind": "account_deleted", "at": a.time.clock.now, "account_id": a.account.uuidString], to: "ana")
        try await eventually("Ana knows") { await a.ana.engine.pin(of: a.account)?.deleted == true }
        try await eventually("not sent", seconds: 30) { await a.delivery("one") == .failed }
        #expect(await !a.posted(id))
        _ = await a.ana.send("two", in: a.conversation)
        try await eventually("nor the next") { await a.delivery("two") == .failed }
        await a.stop()
    }

    // MARK: Long waits

    /// The server takes a client id of at most 30 days (docs/messages-api.md §5): a text that waited
    /// longer goes under a new one, with its words as they are now, and what answers it follows.
    @Test func aTextThatWaitedForMonthsGoesUnderANewID() async throws {
        let a = try await Away.make()
        let one = try await a.waiting("one")
        let two = await a.ana.send("two", in: a.conversation, replyTo: one)
        try await a.ana.engine.edit(messageID: one, conversationID: a.conversation, text: "one, better")
        try await a.ana.engine.react(emoji: "👍", messageID: two, conversationID: a.conversation)
        let written = try #require(await a.ana.item("two", in: a.conversation)).sentAt
        try await a.pass(days: 75)
        try await a.backAndOpened()
        try await eventually("Ben has both", seconds: 30) { await a.came() == ["one, better", "two"] }
        let posted = await a.server.postedBundleClientIDs
        #expect(!posted.contains { [one, two].contains($0.uuidString) })
        let got = await a.ben.engine.messages(conversationID: a.conversation, limit: 50).items.suffix(2)
        #expect(got.last?.reply?.messageID == got.first?.id)
        #expect(got.first?.editCount == 0)
        try await eventually("the reaction found it") {
            await a.ben.engine.messages(conversationID: a.conversation, limit: 50).items.last?.reactions.map(\.emoji) == ["👍"]
        }
        try await eventually("sent here too") { await a.delivery("two") ?? .sending >= .sent }
        #expect(await a.ana.texts(in: a.conversation).suffix(2) == ["one, better", "two"])
        #expect(await a.ana.item("two", in: a.conversation)?.reply?.messageID == a.ana.item("one, better", in: a.conversation)?.id)
        // The time it was written keeps its place here; Ben sees when it went.
        #expect(await a.ana.item("two", in: a.conversation)?.sentAt == written)
        #expect(abs((got.last?.sentAt ?? .distantPast).timeIntervalSince(Date(timeIntervalSince1970: Double(a.now) / 1000))) < 3600)
        #expect(await a.ana.engine.messages(conversationID: a.conversation, limit: 50).items.count == 4)
        // The old id is never used again: a handoff record of it brings nothing back.
        await a.ana.engine.send(OutgoingMessage(text: "one"), id: one, sentAt: Date(), conversationID: a.conversation)
        #expect(await a.ana.texts(in: a.conversation).filter { $0 == "one" }.isEmpty)
        await a.stop()
    }

    /// The link is bad just when Ben is back: the text does not end as "Not sent" for its age.
    @Test func aLostTryAfterALongWaitGoesAgain() async throws {
        let a = try await Away.make()
        try await a.waiting("one")
        try await a.pass(days: 20)
        await a.server.fail("/v1/bundles", times: 3, of: "ana")
        try await a.backAndOpened()
        try await eventually("Ben has it", seconds: 30) {
            a.time.pass(1)
            return await a.came() == ["one"]
        }
        await a.stop()
    }
}

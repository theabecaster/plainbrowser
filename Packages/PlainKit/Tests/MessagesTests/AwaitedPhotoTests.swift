import BrowserCore
import Foundation
@testable import Messages
@testable import MessagesCore
import PlainSQLite
import Testing

/// A photo whose message is here before its object (protocol §9, storage S12.1).
@Suite(.serialized) struct AwaitedPhotoTests {
    typealias Way = AwaitedScene.Way

    @Test(.timeLimit(.minutes(2)), arguments: Way.allCases) func itWaitsForTheEditThatNamesItsObject(way: Way) async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = ID16.random()
        await s.isUp(first)
        await s.isUp(object)
        let said = try await s.awaited(first, caption: "The lake", way)
        #expect(MediaTests.media(await s.item(said)).first?.file == nil)
        // Neither a tap nor a pass over what is due brings it, and no pass ends it.
        await s.ben.engine.loadAttachment(messageID: said.client.uuidString, index: 0, conversationID: s.chat.uuidString)
        await s.ben.engine.startDueTransfers()
        try await s.settles()
        #expect(await s.shown(said) == .awaited)
        #expect(await s.asked(first) == 0)

        let edit = try await s.say(s.edit(said.client, object), way)
        try await s.arrives(said)
        #expect(await s.asked(first) == 0)
        #expect(await s.asked(object) == 1)
        #expect(await s.item(said)?.text == "The lake")
        #expect(await s.item(edit) == nil)
        await s.stop()
    }

    /// A photo without `later` goes as ever: at once, by its first id, and no edit touches it.
    @Test(.timeLimit(.minutes(2))) func aPhotoWithoutTheMarkGoesAsEver() async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = ID16.random()
        await s.isUp(first)
        await s.isUp(object)
        let said = try await s.say(s.photo(first, later: false), .message, .queue)
        try await s.arrives(said)
        let before = try await s.row(said)
        try await s.say(s.edit(said.client, object, n: 5), .queue)
        try await s.settles()
        #expect(try await s.row(said) == before)
        #expect(await s.asked(object) == 0)

        // One that is gone stays gone.
        let gone = ID16.random(), lost = try await s.say(s.photo(gone, later: false), .message, .queue)
        try await eventually("it failed") { await s.shown(lost) == .unavailable }
        try await s.say(s.edit(lost.client, object, n: 5), .queue)
        try await s.settles()
        #expect(await s.shown(lost) == .unavailable)
        #expect(await s.asked(object) == 0)
        await s.stop()
    }

    enum Wrong: CaseIterable { case account, device, hash, index, sameNumber, lowerNumber }

    @Test(.timeLimit(.minutes(2)), arguments: Wrong.allCases, [Way.queue, .log]) func anEditThatIsNotItsSendersChangesNothing(wrong: Wrong, way: Way) async throws {
        let s = try await AwaitedScene.make(), object = ID16.random(), other = ID16.random()
        await s.isUp(other)
        let said = try await s.awaited(ID16.random())
        // One that counts, so a number that is not higher has one to be compared with. Its object is not there yet.
        await s.server.hold("GET /v1/attachments/\(object.uuidString)")
        try await s.say(s.edit(said.client, object, n: 4), .queue)
        try await eventually("it loads") { await s.server.waitingCount("GET /v1/attachments/\(object.uuidString)") == 1 }
        let before = try await s.row(said), ana = s.anas!
        let sender: OwnIdentity = switch wrong {
        case .account: OwnIdentity(account: .random(), device: ana.device, handle: "eve")
        case .device: OwnIdentity(account: ana.account, device: .random(), handle: "ana")
        default: ana
        }
        let edit = s.edit(
            said.client, other, n: wrong == .sameNumber ? 4 : wrong == .lowerNumber ? 3 : 9, index: wrong == .index ? 1 : 0,
            hash: wrong == .hash ? Crypto.random32() : nil
        )
        let result = try await s.take(try await s.say(edit, from: sender), way)
        #expect(result.awaited.isEmpty && !result.changed)
        #expect(try await s.row(said) == before)
        await s.server.release("GET /v1/attachments/\(object.uuidString)")
        try await s.settles()
        #expect(await s.asked(other) == 0)
        await s.stop()
    }

    /// The older of two edits may come last, from a page of the log too.
    @Test(.timeLimit(.minutes(2)), arguments: Way.allCases) func theNewerEditStays(way: Way) async throws {
        let s = try await AwaitedScene.make(), older = ID16.random(), newer = ID16.random()
        await s.isUp(newer)
        let said = try await s.awaited(.random())
        try await s.say(s.edit(said.client, newer, n: 2), way)
        try await s.say(s.edit(said.client, older, n: 1), way)
        try await s.arrives(said)
        #expect(await s.asked(older) == 0)
        await s.stop()
    }

    /// The edit first: nothing to put it on, so it waits for its message, and for its own alone.
    @Test(.timeLimit(.minutes(2)), arguments: Way.allCases) func anEditBeforeItsMessageWaitsForIt(way: Way) async throws {
        let s = try await AwaitedScene.make(), older = ID16.random(), object = ID16.random()
        await s.isUp(object)
        let message = try await s.say(s.photo(.random()), .message)
        let strange = OwnIdentity(account: s.anas.account, device: .random(), handle: "ana")
        try await s.take(try await s.say(s.edit(message.client, older, n: 9), from: strange), way)
        try await s.say(s.edit(message.client, object, n: 2), way)
        try await s.say(s.edit(message.client, older, n: 1), way)
        #expect(try await s.count("SELECT count(*) FROM pending_effect") == 3)
        try await s.take(message, way)
        try await s.arrives(message)
        #expect(await s.asked(older) == 0)
        #expect(try await s.count("SELECT count(*) FROM pending_effect") == 0)
        await s.stop()
    }

    /// Its message did not open here and comes later from another phone's copy.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true]) func anEditBehindAPlaceholderWaitsForTheMessage(startsAgain: Bool) async throws {
        let s = try await AwaitedScene.make(), object = ID16.random()
        await s.isUp(object)
        let message = try await s.say(s.photo(.random()), .message), store = try #require(await s.ben.engine.store), ana = s.anas!, chat = s.chat!
        try await store.write { db in
            try db.execute(
                sql: """
                    INSERT INTO message (conversation_id, author_id, client_id, seq, sort_key, membership_version, sent_at, server_at, kind, state, counted)
                    SELECT c.id, k.id, ?, ?, ?, 0, ?, ?, 4, 3, 1 FROM conversation c, contact k WHERE c.server_id = ? AND k.account_id = ?
                    """,
                arguments: [
                    message.client.bytes, Int64(message.fields.seq), Int64(message.fields.seq), Int64(message.fields.at), Int64(message.fields.at),
                    chat.uuidString, ana.account.uuidString,
                ]
            )
        }
        try await s.say(s.edit(message.client, object), .queue)
        if startsAgain { await s.ben.engine.resumeParked() }
        #expect(try await s.count("SELECT count(*) FROM pending_effect") == 1)
        #expect(try await s.count("SELECT count(*) FROM attachment") == 0)
        try await s.take(message, .log)
        try await s.arrives(message)
        #expect(try await s.count("SELECT count(*) FROM pending_effect") == 0)
        await s.stop()
    }

    /// Its message did not open, was asked for again, and comes inside its sender's answer. The edit came
    /// before that or comes after, as Ana's phone sends it.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true]) func aPhotoThatWasAskedForAgainWaitsToo(editFirst: Bool) async throws {
        let ask = try await AskScene.make(), s = try await AwaitedScene.over(ask), object = ID16.random()
        await s.isUp(object)
        let chat = s.chat!, ana = s.anas!, ben = try #require(await s.ben.engine.own), key = try #require(await s.ana.engine.deviceKey)
        let now = s.clock.now, client = Identifiers.makeClientID(nowMs: now), photo = s.photo(.random(), caption: "The lake")
        try await ask.fail(in: ask.chat, client: client, at: now)
        let kept = "SELECT count(*) FROM sent_record", before = [try await s.count(kept), try await s.count(kept, on: s.ana)]
        #expect(before[0] > 0 && before[1] > 0)

        func sendEdit() async throws {
            let content = OutboxContent(
                body: s.edit(client, object), envelopeClass: EnvelopeClass.control.rawValue, audience: .account, toAccount: ben.account.uuidString
            )
            let store = try #require(await s.ana.engine.store), at = s.clock.now
            try await store.write { db in
                let row = try #require(try db.conversationRowID(chat))
                try MessagesEngine.enqueue(
                    content, kind: .control, clientID: Identifiers.makeClientID(nowMs: at), conversationRow: row, messageID: nil, nowMs: at, in: db
                )
            }
            await s.ana.engine.wakeOutbox()
        }
        if editFirst {
            try await sendEdit()
            try await eventually("the edit waits") { (try? await s.count("SELECT count(*) FROM pending_effect")) == 1 }
        }
        let state = try #require(await s.ana.engine.chain(of: chat)).sendState
        try await ask.answer { target in
            let header = EnvelopeHeader(
                envelopeClass: .message, notify: .normal, conversationID: chat, membershipVersion: state.version, membershipHash: state.hash,
                senderAccount: ana.account, senderDevice: ana.device, recipientAccount: ben.account, recipientDevice: ben.device,
                prekeyID: target.prekey.prekey.prekeyID, clientID: client, senderTs: now, reply: nil, bodyLen: UInt32(photo.count),
                bodyHash: Crypto.sha256(photo)
            )
            return BodyEncoder.resend(photo, header: header, sig: try Envelope.sign(header: header.encoded(), with: key))
        }
        @Sendable func shown() async -> MessageItem? {
            await s.ben.engine.messages(conversationID: chat.uuidString, limit: 50).items.first { $0.id == client.uuidString }
        }
        if !editFirst {
            try await eventually("it waits") { MediaTests.media(await shown()).first?.state == .awaited }
            try await sendEdit()
        }
        try await eventually("the photo is here") { MediaTests.media(await shown()).first?.state == .ready }
        #expect(await shown()?.text == "The lake")
        #expect(await s.asked(object) == 1)
        #expect(try await s.count("SELECT count(*) FROM pending_effect") == 0)
        // What each phone keeps to answer with stays: nothing here touches a message's row.
        #expect(try await s.count("SELECT count(*) FROM sent_record r JOIN message m ON m.client_id = r.client_id") > 0)
        #expect(try await s.count(kept) >= before[0])
        #expect(try await s.count(kept, on: s.ana) >= before[1])
        await s.stop()
    }

    @Test(.timeLimit(.minutes(2))) func wordsAndPhotoThatAreHereStay() async throws {
        let s = try await AwaitedScene.make(), object = ID16.random(), later = ID16.random()
        await s.isUp(object)
        await s.isUp(later)
        let said = try await s.awaited(.random(), caption: "The lake")
        let words = try await s.say(BodyEncoder.json(["t": "edit", "mode": "text", "target": said.client.uuidString, "text": "The lake at six"]), .queue)
        func stored(_ said: AwaitedScene.Said) async throws -> [String] {
            try await s.read("SELECT body, edit_count, edited_at, last_effect_seq, sort_key FROM message WHERE client_id = ?", [said.client.bytes]) { r in
                "\(r["body"] as String) \(r["edit_count"] as Int64) \(r["edited_at"] as Int64) \(r["last_effect_seq"] as Int64) \(r["sort_key"] as Int64)"
            }
        }
        let before = try await stored(said)
        try await s.say(s.edit(said.client, object), .queue)
        try await s.arrives(said)
        #expect(try await stored(said) == before)
        #expect(await s.item(said)?.text == "The lake at six")
        #expect(words.fields.seq > said.fields.seq)
        // Here now: no later edit takes it away or loads it again.
        let row = try await s.row(said)
        try await s.say(s.edit(said.client, later, n: 2), .queue)
        try await s.settles()
        #expect(try await s.row(said) == row)
        #expect(await s.shown(said) == .ready)
        #expect(await s.asked(later) == 0)
        await s.stop()
    }

    /// The time in the first message is that of an upload, and ends nothing.
    @Test(.timeLimit(.minutes(2))) func itsFirstTimeEndsNothing() async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = ID16.random()
        let said = try await s.awaited(first, expiresIn: 600)
        s.clock.advance(50 * 86_400)
        await s.isUp(object)
        await s.ben.engine.sweepIncoming()
        try await s.openAgain()
        #expect(await s.shown(said) == .awaited)
        try await s.say(s.edit(said.client, object), .queue)
        try await s.arrives(said)
        await s.stop()
    }

    /// An object that went before it was here is gone as any, and its sender can still name another.
    @Test(.timeLimit(.minutes(2)), arguments: ["by its time", "by the server"]) func anotherObjectBringsBackOneThatWent(how: String) async throws {
        let s = try await AwaitedScene.make(), gone = ID16.random(), object = ID16.random()
        await s.isUp(object)
        let said = try await s.awaited(.random())
        if how == "by the server" {
            await s.isUp(gone)
            await s.server.setObjectEnd(gone, 0)
        }
        try await s.say(s.edit(said.client, gone, n: 1, expiresIn: how == "by its time" ? 60 : 86_400), .queue)
        try await eventually("it went") { await s.shown(said) == .unavailable }
        try await s.say(s.edit(said.client, object, n: 2), .queue)
        try await s.arrives(said)
        await s.stop()
    }

    /// A row that loads is busy: what the edit names waits for that load's end, and never longer.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true]) func anEditDuringALoadLoadsOnce(sameObject: Bool) async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = sameObject ? first : ID16.random()
        await s.isUp(first)
        await s.isUp(object)
        let said = try await s.awaited(.random())
        await s.server.hold("GET /bucket/")
        try await s.say(s.edit(said.client, first, n: 1), .queue)
        try await eventually("it loads") { await s.server.waitingCount("GET /bucket/") == 1 }
        try await s.say(s.edit(said.client, object, n: 2), .queue)
        await s.server.release("GET /bucket/")
        try await s.arrives(said)
        try await s.settles()
        #expect(try await s.count("SELECT object_n FROM attachment") == 2)
        if !sameObject { #expect(await s.fetched(object) == 1) }
        await s.stop()
    }

    /// What is here of an object is not fetched again when its sender names it once more.
    @Test(.timeLimit(.minutes(2)), arguments: [false, true]) func theSameObjectGoesOnFromWhatIsHere(whileItLoads: Bool) async throws {
        let s = try await AwaitedScene.make(), object = ID16.random()
        s.clock.freeze()
        await s.isUp(object)
        await s.server.cutDownloads(after: [5_000])
        let said = try await s.awaited(.random())
        try await s.say(s.edit(said.client, object, n: 1), .queue)
        try await eventually("it was cut") { (try? await s.count("SELECT attempts FROM attachment")) == 1 }
        #expect(await s.shown(said) == .loading)
        if whileItLoads {
            await s.server.hold("GET /bucket/")
            s.clock.advance(3_600)
            await s.ben.engine.startDueTransfers()
            try await eventually("it goes on") { await s.server.waitingCount("GET /bucket/") == 1 }
        }
        try await s.say(s.edit(said.client, object, n: 2), .queue)
        await s.server.release("GET /bucket/")
        try await s.arrives(said)
        let ranges = await s.server.ranges
        #expect(ranges.first == "" && ranges.count > 1 && ranges.dropFirst().allSatisfy { $0 == "bytes=5000-" }, "\(ranges)")
        await s.stop()
    }

    // MARK: Its edit was lost

    /// At once, and then at the gaps, the last of them again and again until the server holds nothing more.
    @Test func questionsKeepTheirGaps() throws {
        let db = try InMemoryDatabase(label: "gaps") { _ in }, hour: Int64 = 3_600_000, end = Int64(FixedChoices.messagesAwaitedAskFor * 1000)
        try db.bootstrapRead { db in
            func isDue(askedAt: Int64, asks: Int64, now: Int64) throws -> Bool {
                try Int64.fetchOne(
                    db, sql: "SELECT \(MessagesEngine.isQuestionDueSQL) FROM (SELECT ?1 AS asks, ?3 AS asked_at) a", arguments: [asks, now, askedAt]
                ) == 1
            }
            var askedAt: Int64 = 0, asks: Int64 = 0, all: [Int64] = []
            for now in stride(from: 1, to: end, by: 600_000) where try isDue(askedAt: askedAt, asks: asks, now: now) {
                (askedAt, asks) = (now, asks + 1)
                all.append(now / hour)
            }
            #expect(all.prefix(9) == [0, 1, 2, 4, 8, 16, 32, 56, 80])
            #expect(all.count == 42)
            // A clock that was ahead does not silence it.
            #expect(try isDue(askedAt: 50 * hour, asks: 3, now: hour))
        }
    }

    @Test(.timeLimit(.minutes(2))) func anOpenedChatAsksForIt() async throws {
        let s = try await AwaitedScene.make(), first = ID16.random()
        await s.isOnItsWay(first)
        let said = try await s.awaited(first)
        s.clock.freeze()
        #expect(await s.asked(first) == 0)
        try await s.openAgain()
        try await s.openAgain()
        #expect(await s.asked(first) == 1)
        s.clock.advance(3_500)
        try await s.openAgain()
        #expect(await s.asked(first) == 1)
        s.clock.advance(200)
        try await s.openAgain()
        #expect(await s.asked(first) == 2)
        #expect(await s.shown(said) == .awaited)
        // Plain comes back to the chat that shows.
        s.clock.advance(3_700)
        await s.ben.engine.setActive(false)
        try await s.online(s.ben)
        await s.ben.engine.questionsEndForTest()
        try await eventually("asked at the return") { await s.asked(first) == 3 }

        // Every answer but "here it is" says nothing.
        await s.server.forgetUpload(first)
        s.clock.advance(86_400)
        try await s.openAgain()
        #expect(await s.asked(first) == 4)
        await s.isUp(first)
        await s.server.setObjectEnd(first, 0)
        s.clock.advance(86_400)
        try await s.openAgain()
        #expect(await s.asked(first) == 5)
        #expect(await s.shown(said) == .awaited)

        // Eight days on it is still asked for, and it is there.
        s.clock.advance(5.5 * 86_400)
        await s.isUp(first)
        try await s.openAgain()
        try await s.arrives(said)
        await s.stop()
    }

    @Test(.timeLimit(.minutes(2))) func afterTheServersTimeItIsNotAskedFor() async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = ID16.random()
        await s.isOnItsWay(first)
        let said = try await s.awaited(first)
        s.clock.advance(FixedChoices.messagesAwaitedAskFor - 3_600)
        try await s.openAgain()
        #expect(await s.asked(first) == 1)
        s.clock.advance(2 * 86_400)
        try await s.openAgain()
        #expect(await s.asked(first) == 1)
        #expect(await s.shown(said) == .awaited)
        // Its edit still works.
        await s.isUp(object)
        try await s.say(s.edit(said.client, object), .queue)
        try await s.arrives(said)
        await s.stop()
    }

    /// No signal at the opening: the next one asks, as if this had not been.
    @Test(.timeLimit(.minutes(2))) func aQuestionThatDidNotGoDoesNotCount() async throws {
        let s = try await AwaitedScene.make(), first = ID16.random()
        await s.isUp(first)
        let said = try await s.awaited(first)
        s.clock.freeze()
        await s.server.timeOut("GET /v1/attachments/", times: 1)
        try await s.openAgain()
        #expect(try await s.count("SELECT asks + asked_at FROM attachment") == 0)
        #expect(await s.shown(said) == .awaited)
        try await s.openAgain()
        try await s.arrives(said)
        await s.stop()
    }

    /// The server says it is there and the bucket does not: it waits again, as before the question.
    @Test(.timeLimit(.minutes(2)), arguments: [404, 410]) func aBucketWithoutItSaysNothing(status: Int) async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = ID16.random()
        await s.isUp(first)
        await s.isUp(object)
        let said = try await s.awaited(first)
        await s.server.refuse("GET /bucket/", times: 1, status: status, code: "gone")
        try await s.openAgain()
        try await eventually("it was asked for") { await s.fetched(first) == 1 }
        try await s.settles()
        #expect(await s.shown(said) == .awaited)
        try await s.say(s.edit(said.client, object), .queue)
        try await s.arrives(said)
        await s.stop()
    }

    /// Other bytes under the first id are no photo of Ana's: not shown, not asked for again, and her edit
    /// still brings hers.
    @Test(.timeLimit(.minutes(2))) func wrongBytesAreNotAskedForAgain() async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = ID16.random()
        var other = s.sealed
        other[100] ^= 1
        await s.isUp(first, other)
        await s.isUp(object)
        let said = try await s.awaited(first)
        try await s.openAgain()
        try await eventually("it was refused") { (try? await s.count("SELECT state FROM attachment")) == StoredAttachmentState.failed.rawValue }
        #expect(await s.shown(said) == .awaited)
        let asked = await s.asked(first)
        s.clock.advance(3 * 86_400)
        try await s.openAgain()
        #expect(await s.asked(first) == asked)
        try await s.say(s.edit(said.client, object), .queue)
        try await s.arrives(said)
        await s.stop()
    }

    /// A chat full of them asks for an album's worth at an opening, the newest first, and each has its turn.
    @Test(.timeLimit(.minutes(2))) func aChatFullOfThemAsksForAFew() async throws {
        let s = try await AwaitedScene.make(), most = FixedChoices.messagesAwaitedAskAtOnce
        s.clock.freeze()
        var ids: [ID16] = []
        for _ in 0 ..< most + 3 {
            ids.append(.random())
            try await s.say(s.photo(ids.last!), .message, .queue)
        }
        try await s.openAgain()
        #expect(await s.server.count("GET /v1/attachments/") == most)
        #expect(await s.asked(ids[0]) == 0)
        // All are due a day later, and those not asked for yet come before the newest.
        s.clock.advance(86_400)
        try await s.openAgain()
        #expect(await s.server.count("GET /v1/attachments/") == 2 * most)
        for id in ids.prefix(3) { #expect(await s.asked(id) == 1) }
        await s.stop()
    }

    @Test(.timeLimit(.minutes(2))) func signedOutItAsksNoMore() async throws {
        let s = try await AwaitedScene.make(), ids = [ID16.random(), .random(), .random()]
        for id in ids {
            await s.isOnItsWay(id)
            try await s.say(s.photo(id), .message, .queue)
        }
        await s.server.hold("GET /v1/attachments/")
        await s.open()
        try await eventually("the first is asked for") { await s.server.waitingCount("GET /v1/attachments/") == 1 }
        let asking = await s.ben.engine.questionsForTest
        try await s.ben.engine.signOut()
        await s.server.release("GET /v1/attachments/")
        await asking?.value
        #expect(await s.server.count("GET /v1/attachments/") == 1)
        await s.stop()
    }

    // MARK: What else knows of it

    @Test(.timeLimit(.minutes(2))) func galleryAndNotificationWaitToo() async throws {
        let s = try await AwaitedScene.make(), first = ID16.random(), object = ID16.random()
        await s.isUp(object)
        let message = try await s.say(s.photo(first), .message)
        #expect(NotificationPicture(message.opened.body) == nil)
        #expect(NotificationPicture(try Body.parse(s.photo(first, later: false))) != nil)
        let result = try await s.take(message)
        #expect(result.loads.isEmpty && result.landed && result.deliveredTo == s.anas.account)
        func gallery() async -> [GalleryItem] {
            await s.ben.engine.galleryPage(.media, conversationID: s.chat.uuidString, after: nil, includeHidden: true).items
        }
        #expect(await gallery().isEmpty)

        let unread = try await s.count("SELECT unread_count FROM conversation")
        let edit = try await s.take(try await s.say(s.edit(message.client, object)))
        #expect(edit.changed && !edit.landed && edit.deliveredTo == nil && !edit.wake)
        #expect(try await s.count("SELECT unread_count FROM conversation") == unread)
        try await s.arrives(message)
        #expect(await gallery().count == 1)
        await s.stop()
    }

    enum Before: CaseIterable { case applied, parked, none }

    /// The edit's record leaves the history log with its message, whenever each of them came.
    @Test(.timeLimit(.minutes(2)), arguments: Before.allCases, [false, true]) func itsRecordGoesWithItsMessage(edit when: Before, unsent: Bool) async throws {
        let s = try await AwaitedScene.make(), object = ID16.random()
        await s.isUp(object)
        // The server keeps what it is asked to forget, so the store still says it.
        await s.server.hold("POST /v1/history")
        let message = try await s.say(s.photo(.random()), .message), edit = try await s.say(s.edit(message.client, object))
        if when == .parked { try await s.take(edit) }
        try await s.take(message)
        if when == .applied { try await s.take(edit) }
        if unsent {
            try await s.say(BodyEncoder.unsend(target: message.client, targetSeq: message.fields.seq), .queue)
            #expect(await s.item(message)?.content == .unsent)
        } else {
            #expect(await s.ben.engine.deleteForMe(messageID: message.client.uuidString, conversationID: s.chat.uuidString, account: await s.ben.accountID))
        }
        let record = try await edit.record(on: s.ben)
        if when == .none {
            try await s.take(edit)
            try await s.settles()
            #expect(await s.asked(object) == 0)
        }
        #expect(try await s.count("SELECT count(*) FROM history_forget WHERE record_id = ?", [record]) == 1)
        #expect(try await s.count("SELECT count(*) FROM history_out WHERE record_id = ?", [record]) == 0)
        #expect(try await s.count("SELECT count(*) FROM pending_effect") == 0)
        #expect(try await s.count("SELECT count(*) FROM attachment") == 0)
        await s.server.release("POST /v1/history")
        await s.stop()
    }

    enum Gone: CaseIterable { case deleted, unsent, unsentPlace }

    /// The message went before it came here, by another phone's word from the log: its edit, which was here
    /// first, leaves the log too.
    @Test(.timeLimit(.minutes(2)), arguments: Gone.allCases) func itsRecordGoesWithAMessageThatNeverCame(how: Gone) async throws {
        let s = try await AwaitedScene.make(), object = ID16.random(), chat = s.chat!, ana = s.anas.account
        await s.server.hold("POST /v1/history")
        let message = try await s.say(s.photo(.random()), .message), edit = try await s.say(s.edit(message.client, object), .queue)
        let place = HistoryRecord.Unsent(conversation: chat, seq: message.fields.seq, at: s.clock.now, author: ana, client: message.client)
        switch how {
        case .deleted: _ = try await s.ben.engine.applyDeleted(place, id: Crypto.random32())
        case .unsent: try await s.say(BodyEncoder.unsend(target: message.client, targetSeq: message.fields.seq), .log)
        case .unsentPlace: _ = try await s.ben.engine.applyUnsentPlace(place, id: Crypto.random32(), keys: try #require(await s.ben.engine.accountDataKeys()))
        }
        let record = try await edit.record(on: s.ben)
        #expect(try await s.count("SELECT count(*) FROM history_forget WHERE record_id = ?", [record]) == 1)
        #expect(try await s.count("SELECT count(*) FROM history_out WHERE record_id = ?", [record]) == 0)
        await s.server.release("POST /v1/history")
        await s.stop()
    }

    /// Plain ended while it loaded: the load goes on, of what the edit named.
    @Test(.timeLimit(.minutes(2))) func aNamedObjectLoadsAfterARestart() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "awaited-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let s = try await AwaitedScene.make(folder: folder), object = ID16.random()
        await s.isUp(object)
        let said = try await s.awaited(.random()), other = try await s.awaited(.random())
        // Ends after the write, before anything loads.
        try await s.take(try await s.say(s.edit(said.client, object)), finish: false)
        await s.ben.engine.setActive(false)
        await s.ben.probe.stop()
        let back = await s.device(secrets: s.ben.secrets, folder: folder)
        await back.engine.boot()
        try await s.online(back)
        try await eventually("the photo is here") {
            let items = await back.engine.messages(conversationID: s.chat.uuidString, limit: 50).items
            return MediaTests.media(items.first { $0.id == said.client.uuidString }).first?.state == .ready
                && MediaTests.media(items.first { $0.id == other.client.uuidString }).first?.state == .awaited
        }
        await back.engine.setActive(false)
        await back.probe.stop()
        await s.stop()
    }
}

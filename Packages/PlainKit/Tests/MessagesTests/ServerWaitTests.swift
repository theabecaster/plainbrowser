import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A 503 that names a wait holds every request of its kind until then (docs/messages-storage.md S6.15).
@Suite(.serialized) struct ServerWaitTests {
    private static let bundles = "POST /v1/bundles", ack = "POST /v1/queue/ack"

    @Test func nothingGoesBeforeTheTimeAndThenAllGoesByItself() async throws {
        let line = try await Line.make()
        await line.refuse(Self.bundles, wait: 40)
        let start = line.now, posted = await line.posts
        let first = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        #expect(await line.rows().first?.next == start + 40_500)
        let second = await line.ana.send("two", in: line.ben)
        let other = await line.ana.send("other", in: line.cal)
        try await line.ana.engine.react(emoji: "👍", messageID: line.hi, conversationID: line.ben)
        try await eventually("all wait") { await line.rows().count == 4 }
        // A connect, Plain in front again and a path that came back change nothing.
        let connects = await line.server.streamConnects
        await line.server.dropStreams()
        try await line.passing("connected again") { await line.server.streamConnects > connects }
        await line.ana.engine.requeueUnanswered()
        await line.ana.engine.serverMayBeBack()
        await line.ana.engine.wakeOutbox()
        try await line.pass(to: start + 40_499)
        try await nothingMoreGoes()
        #expect(await line.posts == posted + 1)
        try await line.pass(to: start + 40_500)
        try await eventually("all went") { await line.rows().isEmpty }
        #expect(await line.posts == posted + 5)
        // The refused try, then each once, in its order.
        let tries = await line.server.postedBundleClientIDs.map(\.uuidString).filter { [first, second, other].contains($0) }
        #expect(tries == [first, first, second, other])
        try await eventually("Ben has each once") { await line.friend.texts(in: line.ben) == ["hi", "one", "two"] }
        await line.stop()
    }

    /// A text of another chat is due already when the answer comes.
    @Test func whatIsDueDuringTheRefusedTryWaitsToo() async throws {
        let line = try await Line.make()
        await line.server.hold(Self.bundles, of: "ana")
        let start = line.now, posted = await line.posts
        _ = await line.ana.send("one", in: line.ben)
        try await eventually("under way") { await line.server.waitingCount(Self.bundles) == 1 }
        _ = await line.ana.send("other", in: line.cal)
        try await eventually("both are here") { await line.rows().count == 2 }
        await line.refuse(Self.bundles, wait: 40)
        await line.server.release(Self.bundles)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        try await line.pass(to: start + 40_499)
        try await nothingMoreGoes()
        #expect(await line.posts == posted + 1)
        try await line.pass(to: start + 40_500)
        try await eventually("both went") { await line.rows().isEmpty }
        await line.stop()
    }

    @Test func withoutATimeAnotherChatGoesOn() async throws {
        let line = try await Line.make()
        await line.refuse(Self.bundles, wait: nil)
        _ = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        #expect(await line.rows().first?.next == line.now + 500)
        _ = await line.ana.send("other", in: line.cal)
        try await eventually("the other went") { await line.rows().count == 1 }
        #expect(await line.rows().first?.attempts == 1)
        await line.stop()
    }

    @Test func aRelaunchKeepsTheWait() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-server-wait-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let line = try await Line.make(directory: directory)
        await line.refuse(Self.bundles, wait: 40)
        let start = line.now
        _ = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        let posted = await line.posts
        let again = try await line.relaunched(directory)
        await again.ana.engine.setActive(true)
        try await eventually("connected") { await again.ana.probe.connection == .connected }
        _ = await again.ana.send("other", in: again.cal)
        try await eventually("both wait") { await again.rows().count == 2 }
        try await again.pass(to: start + 40_499)
        try await nothingMoreGoes()
        #expect(await again.posts == posted)
        try await again.pass(to: start + 40_500)
        try await eventually("both went") { await again.rows().isEmpty }
        await again.stop()
    }

    /// Ten minutes and more than the ladder's tries: the server named a time each time, so nothing is
    /// "Not Delivered". Short waits do not use up the ladder's tries sooner than without them.
    @Test(arguments: [1.0, 50]) func aNamedWaitNeverEndsATextAndNeverHurriesIt(wait: Double) async throws {
        let line = try await Line.make()
        await line.server.refuse(Self.bundles, times: 1_000, status: 503, code: "unavailable", retryAfter: wait, forAccount: "ana")
        let start = line.now
        _ = await line.ana.send("one", in: line.ben)
        var tries: Int64 = 0
        while line.now < start + 700_000 {
            tries += 1
            try await eventually("try \(tries)") { [tries] in await line.rows().first?.attempts == tries }
            let next = try #require(await line.rows().first).next
            let ladder = MessagesEngine.outboxDelay(attempts: Int(tries))
            #expect(next - line.now == Int64(max(ladder, wait + 0.5) * 1000))
            try await line.pass(to: next)
        }
        #expect(tries > 6)
        #expect(await line.rows().first?.state != 3)
        #expect(await line.ana.item("one", in: line.ben)?.delivery == .waitingToSend)
        await line.server.refuse(Self.bundles, times: 0, status: 503, code: "unavailable")
        try await eventually("try \(tries + 1)") { await line.rows().first.map { $0.next > line.now } ?? true }
        if let next = await line.rows().first?.next { try await line.pass(to: next) }
        try await eventually("sent") { await line.rows().isEmpty }
        await line.stop()
    }

    /// What stands before the server may name an hour. One send asks again after the limit, whatever
    /// waits; the others go once it got through.
    @Test func anHourNamedIsAskedAgainAfterTheLimitByOneSend() async throws {
        let line = try await Line.make()
        await line.server.refuse(Self.bundles, times: 1_000, status: 503, code: "unavailable", retryAfter: 3_600, forAccount: "ana")
        let posted = await line.posts
        let first = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        let second = await line.ana.send("two", in: line.ben)
        let other = await line.ana.send("other", in: line.cal), last = await line.ana.send("last", in: line.cal)
        try await eventually("all wait") { await line.rows().count == 4 }
        // 60 s and half of the 10 s.
        let round: Int64 = 65_000
        var end = line.now + round
        for tries in 1...3 {
            try await eventually("held again") { [end] in await line.held() == end }
            try await line.pass(to: end - 1)
            try await nothingMoreGoes()
            #expect(await line.posts == posted + tries)
            if tries == 3 { await line.server.refuse(Self.bundles, times: 0, status: 503, code: "unavailable") }
            try await line.pass(to: end)
            end += round
        }
        try await eventually("all went") { await line.rows().isEmpty }
        #expect(await line.posts == posted + 3 + 4)
        let tries = await line.server.postedBundleClientIDs.map(\.uuidString).filter { [first, second, other, last].contains($0) }
        #expect(tries == [first, first, first, first, second, other, last])
        await line.stop()
    }

    /// "Sending" for ten minutes, then "Waiting to send", in the open chat and in the list, by itself.
    @Test(arguments: [false, true]) func aTextHeldForLongSaysThatItWaits(relaunched: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-server-wait-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var line = try await Line.make(directory: directory)
        await line.server.refuse(Self.bundles, times: 1_000, status: 503, code: "unavailable", retryAfter: 3_600, forAccount: "ana")
        let start = line.now, limit = Int64(FixedChoices.messagesOutboxGiveUpAfter * 1000)
        _ = await line.ana.send("one", in: line.ben)
        var tries: Int64 = 0
        func refusedAgain(_ line: Line) async throws {
            tries += 1
            try await eventually("try \(tries)") { [tries] in await line.rows().first?.attempts == tries }
        }
        try await refusedAgain(line)
        while line.now - start + 65_000 < limit {
            #expect(await line.ana.item("one", in: line.ben)?.delivery == .sending)
            try await line.pass(to: try #require(await line.rows().first).next)
            try await refusedAgain(line)
        }
        let young = await line.ana.send("other", in: line.cal)
        #expect(await line.ana.item("one", in: line.ben)?.delivery == .sending)
        try await eventually("the list") { [line] in await line.list(line.ben) == .sending }
        let told = await line.ana.probe.changes
        try await line.pass(to: try #require(await line.rows().first).next)
        try await refusedAgain(line)
        #expect(line.now - start >= limit)
        try await eventually("the list says it") { [line] in await line.list(line.ben) == .waitingToSend }
        try await eventually("the open chat is told") { [line] in await line.ana.probe.changes > told }
        #expect(await line.ana.item("one", in: line.ben)?.delivery == .waitingToSend)
        #expect(await line.ana.item("other", in: line.cal)?.delivery == .sending)
        if relaunched {
            line = try await line.relaunched(directory)
            #expect(await line.ana.item("one", in: line.ben)?.delivery == .waitingToSend, "before it connects")
            await line.ana.engine.setActive(true)
            try await eventually("connected") { [line] in await line.ana.probe.connection == .connected }
            try await eventually("the list says it again") { [line] in await line.list(line.ben) == .waitingToSend }
        }
        // While it asks again it does not go back to "Sending".
        await line.server.hold(Self.bundles, of: "ana")
        try await line.pass(to: try #require(await line.rows().first).next)
        try await eventually("it asks") { [line] in await line.server.waitingCount(Self.bundles) == 1 }
        #expect(await line.ana.item("one", in: line.ben)?.delivery == .waitingToSend)
        await line.server.refuse(Self.bundles, times: 0, status: 503, code: "unavailable")
        await line.server.release(Self.bundles)
        try await eventually("all went") { [line] in await line.rows().isEmpty }
        #expect(await line.server.postedBundleClientIDs.contains { $0.uuidString == young })
        try await eventually("sent") { [line] in
            let chat = await line.ana.item("one", in: line.ben)?.delivery, list = await line.list(line.ben)
            return [.sent, .delivered, .read].contains(chat) && [.sent, .delivered, .read].contains(list)
        }
        await line.stop()
    }

    /// Countdown answers wait with everything else, and go in the order they were given.
    @Test func countdownAnswersWaitAndGoInOrder() async throws {
        let line = try await Line.make()
        var made: [(chat: String, id: String)] = []
        for (person, chat) in [(line.friend, line.ben), (line.other, line.cal)] {
            let id = Identifiers.makeClientID(nowMs: UInt64(line.now)).uuidString
            await person.engine.send(
                OutgoingMessage(text: "I'm on", countdown: OutgoingCountdown(durationS: 600, words: "10 min", emptyText: "On in 10 min")),
                id: id, sentAt: Date(timeIntervalSince1970: Double(line.now) / 1000), conversationID: chat
            )
            made.append((chat, id))
        }
        let asked = made
        for (chat, id) in asked { try await eventually("Ana has it") { await line.countdown(id, on: line.ana, in: chat)?.phase == .running } }
        try await eventually("nothing is left to send") { await line.rows().isEmpty }
        await line.refuse(Self.bundles, wait: 40)
        let start = line.now, posted = await line.posts
        for (n, (chat, id)) in asked.enumerated() {
            try await line.ana.engine.answerCountdown(n == 0 ? .going : .late, messageID: id, conversationID: chat)
        }
        try await eventually("refused") { await line.rows().contains { $0.attempts == 1 } }
        let order = await line.answers()
        #expect(order.count == 2)
        await line.ana.engine.requeueUnanswered()
        await line.ana.engine.wakeOutbox()
        try await line.pass(to: start + 40_499)
        try await nothingMoreGoes()
        #expect(await line.posts == posted + 1)
        try await line.pass(to: start + 40_500)
        try await eventually("both went") { await line.rows().isEmpty }
        let went = await line.server.postedBundleClientIDs.map(\.uuidString).filter { order.contains($0) }
        #expect(went == [order[0], order[0], order[1]])
        for (person, n, answer) in [(line.friend, 0, CountdownAnswer.going), (line.other, 1, .late)] {
            try await eventually("they see the answer") {
                await line.countdown(asked[n].id, on: person, in: asked[n].chat)?.answers.contains { !$0.person.isMe && $0.answer == answer } == true
            }
        }
        await line.stop()
    }

    /// Asking for a message that did not open is a send like the others, and goes behind them.
    @Test func askingForAMessageAgainWaitsToo() async throws {
        let line = try await Line.make()
        await line.server.damageNextMessage(to: "ana", ["ct": Base64URL.encode(Data(repeating: 7, count: 272))])
        _ = await line.friend.send("lost", in: line.ben)
        try await eventually("it did not open") { (try? await line.ana.int("SELECT count(*) FROM receive_failure")) == 1 }
        try await eventually("nothing is left to send") { await line.rows().isEmpty }
        await line.refuse(Self.bundles, wait: 40)
        let start = line.now, posted = await line.posts
        await line.ana.engine.askNow()
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        let asking = try await line.ana.rows("SELECT client_id FROM outbox WHERE kind = 6") { ID16(blob: $0["client_id"] as Data)?.uuidString }
        let ask = try #require(asking.first ?? nil)
        #expect(await line.rows().first?.next == start + 40_500)
        let text = await line.ana.send("other", in: line.cal)
        await line.ana.engine.wakeOutbox()
        try await line.pass(to: start + 40_499)
        try await nothingMoreGoes()
        #expect(await line.posts == posted + 1)
        try await line.pass(to: start + 40_500)
        try await eventually("both went") { await line.rows().isEmpty }
        #expect(await line.server.postedBundleClientIDs.map(\.uuidString).filter { [ask, text].contains($0) } == [ask, text, ask])
        try await eventually("Ana reads it") { await line.ana.texts(in: line.ben).contains("lost") }
        await line.stop()
    }

    @Test func retryOnAnotherTextWaitsToo() async throws {
        let line = try await Line.make()
        await line.server.refuse(Self.bundles, times: 1, status: 413, code: "too_large", forAccount: "ana")
        let failed = await line.ana.send("failed", in: line.cal)
        try await eventually("Not Delivered") { await line.rows().first?.state == 3 }
        await line.refuse(Self.bundles, wait: 40)
        let start = line.now
        _ = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().last?.attempts == 1 }
        let posted = await line.posts
        await line.ana.engine.retry(messageID: failed, conversationID: line.cal)
        try await line.pass(to: start + 40_499)
        try await nothingMoreGoes()
        #expect(await line.posts == posted)
        try await line.pass(to: start + 40_500)
        try await eventually("both went") { await line.rows().isEmpty }
        await line.stop()
    }

    /// Sealing asks for the members' devices, and that answer names the wait.
    @Test func aWaitNamedWhileSealingHoldsTheSends() async throws {
        let line = try await Line.make()
        await line.ana.engine.forgetOfferedDevices()
        await line.refuse("/devices", wait: 40)
        let start = line.now, posted = await line.posts
        _ = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        #expect(await line.rows().first?.next == start + 40_500)
        _ = await line.ana.send("other", in: line.cal)
        try await line.pass(to: start + 40_499)
        try await nothingMoreGoes()
        #expect(await line.posts == posted)
        try await line.pass(to: start + 40_500)
        try await eventually("both went") { await line.rows().isEmpty }
        await line.stop()
    }

    /// A message that did not open at Ben's is answered behind everything else, and no sooner than the
    /// server asks, whether the bundle or what sealing it asks for was refused.
    @Test(arguments: [bundles, "/devices"]) func anAnswerWaitsTooAndGoesByItself(refused: String) async throws {
        let line = try await Line.make()
        await line.server.damageNextMessage(to: "ben", ["ct": Base64URL.encode(Data(repeating: 7, count: 272))])
        _ = await line.ana.send("lost", in: line.ben)
        try await eventually("sent, and not opened") {
            let rows = await line.rows(), texts = await line.friend.texts(in: line.ben)
            return rows.isEmpty && texts == ["hi", "<unreadable>"]
        }
        await line.ana.engine.forgetOfferedDevices()
        await line.refuse(refused, wait: 40)
        let posted = await line.posts, asks = line.now + Int64(FixedChoices.messagesAskAgainDelay * 1000)
        try await eventually("Ben's phone is about to ask") { line.time.waits(until: asks) }
        line.time.pass(to: asks)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        let end = line.now + 40_500, tried = refused == Self.bundles ? 1 : 0
        #expect(await line.rows().first?.next == end)
        #expect(await line.held() == end)
        _ = await line.ana.send("other", in: line.cal)
        try await line.pass(to: end - 1)
        try await nothingMoreGoes()
        #expect(await line.posts == posted + tried)
        #expect(await line.friend.texts(in: line.ben) == ["hi", "<unreadable>"])
        try await line.pass(to: end)
        try await eventually("both went") { await line.rows().isEmpty }
        #expect(await line.posts == posted + tried + 2)
        try await eventually("Ben has it") { await line.friend.texts(in: line.ben) == ["hi", "lost"] }
        await line.stop()
    }

    /// Two accounts' devices are asked for together, and the first answer names no time.
    @Test func theLongestTimeNamedWhileSealingCounts() async throws {
        let line = try await Line.make()
        let members = [await line.friend.accountID, await line.other.accountID]
        let group = try await line.ana.engine.createGroup(name: "Trip", memberAccountIDs: members)
        try await eventually("nothing is left to send") { await line.rows().isEmpty }
        await line.ana.engine.forgetOfferedDevices()
        let start = line.now
        // The members stand in the order of their ids.
        let order = members.sorted()
        await line.server.refuse("/v1/accounts/\(order[0])/devices", times: 1, status: 503, code: "unavailable", forAccount: "ana")
        await line.server.refuse("/v1/accounts/\(order[1])/devices", times: 1, status: 503, code: "unavailable", retryAfter: 40, forAccount: "ana")
        _ = await line.ana.send("all", in: group)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        #expect(await line.rows().first?.next == start + 40_500)
        await line.stop()
    }

    /// A background send out of time is cancelled while its answer comes; the store takes no write of it.
    @Test func aTimeNamedToACancelledTaskIsKept() async throws {
        let line = try await Line.make()
        let engine = line.ana.engine, start = UInt64(line.now)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            await engine.nameWaitForTest(40)
        }
        task.cancel()
        await task.value
        let store = try #require(await engine.store)
        #expect(try await store.read { db in try db.serverWait(.bundles, now: start) } == start + 40_500)
        await line.stop()
    }

    /// The phone's clock goes ahead during the wait: what the server named is not over.
    @Test func theClockAheadEndsNoWait() async throws {
        let line = try await Line.make()
        let engine = line.ana.engine
        await engine.nameWaitForTest(40)
        let store = try #require(await engine.store)
        try await store.write { db in try db.setEngineValue(ServerWait.bundles.rawValue, nil) }
        #expect(await engine.wantsNoSendForTest())
        await line.stop()
    }

    /// History and iOS's background time wait for a text that could go, not for one that may not.
    @Test func nothingWaitsForATextThatMayNotGo() async throws {
        let line = try await Line.make()
        await line.refuse(Self.bundles, wait: 40)
        _ = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        _ = await line.ana.send("other", in: line.cal)
        try await eventually("both wait") { await line.rows().count == 2 }
        let store = try #require(await line.ana.engine.store)
        #expect(await !line.ana.engine.isTextDue(in: store))
        #expect(await !line.ana.engine.sendsGoing())
        await line.stop()
    }

    /// The server asked only the sends to wait: an upload in parts goes on without a text to let go
    /// first, each part once, and its message then waits with the others.
    @Test func anUploadInPartsGoesOnMeanwhile() async throws {
        let line = try await Line.make()
        let media = MediaTests(), picks = MediaTests.Picks()
        await line.server.setTakesParts(true)
        let store = try #require(await line.ana.engine.store)
        try await store.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER in_parts AFTER INSERT ON main.attachment WHEN NEW.direction = 1
                BEGIN UPDATE attachment SET whole_cut = 1 WHERE id = NEW.id; END
                """)
        }
        await line.refuse(Self.bundles, wait: 40)
        let start = line.now, posted = await line.posts
        _ = await line.ana.send("one", in: line.ben)
        try await eventually("refused") { await line.rows().first?.attempts == 1 }
        _ = await line.ana.send("other", in: line.cal)
        let file = picks.file("a.bin", bytes: 100_000)
        let id = await media.send([OutgoingAttachment(kind: .file, file: file, name: "a.bin")], from: line.ana, in: line.cal)
        let size = AttachmentCipher.sealedLength(plaintextLength: 100_000)
        try await eventually("all parts are there") { await line.server.partLog.reduce(0) { $0 + $1.range.count } == size }
        try await eventually("its message waits") { await line.rows().filter { $0.state == 1 || $0.state == 2 }.count == 3 }
        #expect(line.now == start)
        #expect(await line.posts == posted + 1)
        let puts = await line.server.requests(forAccount: "ana").filter { $0.hasPrefix("PUT /v1/attachments/") }.count
        #expect(await line.server.partLog.count == puts)
        try await line.pass(to: start + 40_500)
        try await eventually("all went") { await line.rows().isEmpty }
        try await eventually("Cal has the file") { MediaTests.file(await media.item(id, on: line.other, in: line.cal)) != nil }
        await line.stop()
    }

    // MARK: Acknowledgements

    @Test(arguments: [503, 429]) func anAcknowledgementWaitsAndGoesByItself(status: Int) async throws {
        let line = try await Line.make()
        await line.server.refuse(Self.ack, times: 1, status: status, code: status == 429 ? "rate_limited" : "unavailable", retryAfter: 40, forAccount: "ana")
        let start = line.now, asked = await line.acks
        _ = await line.friend.send("first", in: line.ben)
        try await eventually("refused") { await line.acks == asked + 1 }
        _ = await line.friend.send("second", in: line.ben)
        try await eventually("here") { await line.ana.texts(in: line.ben).last == "second" }
        try await eventually("its wait runs") { line.time.waits(until: start + 40_500) }
        line.time.pass(to: start + 40_499)
        await line.ana.engine.tellServer()
        try await nothingMoreGoes()
        #expect(await line.acks == asked + 1)
        line.time.pass(to: start + 40_500)
        try await eventually("acknowledged") { await line.server.queuedEnvelopes("ana") == 0 }
        #expect(await line.acks == asked + 2)
        await line.stop()
    }

    @Test func anAcknowledgementsWaitOutlivesARelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "plain-server-wait-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let line = try await Line.make(directory: directory)
        await line.refuse(Self.ack, wait: 40)
        let start = line.now, asked = await line.acks
        _ = await line.friend.send("first", in: line.ben)
        try await eventually("its wait runs") { line.time.waits(until: start + 40_500) }
        let again = try await line.relaunched(directory)
        await again.ana.engine.setActive(true)
        try await eventually("connected") { await again.ana.probe.connection == .connected }
        try await eventually("its wait runs again") { await again.ana.engine.ackWaitsUntil == UInt64(start + 40_500) }
        #expect(await again.acks == asked + 1)
        try await eventually("the engine's wait") { again.time.waits(until: start + 40_500) }
        again.time.pass(to: start + 40_500)
        try await eventually("acknowledged") { await again.server.queuedEnvelopes("ana") == 0 }
        await again.stop()
    }

    // MARK: The time itself

    @Test(arguments: [0, 0.25, 0.999]) func theEndIsSpreadAndNeverEarly(random: Double) {
        let end = AskedWait(40, isLimited: true).end(now: 1_000, random: random)
        #expect(end >= 41_000)
        #expect(end <= 41_000 + UInt64(FixedChoices.messagesOutboxReturnSpread * 1000))
        #expect(end == 41_000 + UInt64((random * 1000).rounded(.up)))
        #expect(AskedWait(3_600, isLimited: true).end(now: 1_000, random: random) == 61_000 + UInt64((random * 10_000).rounded(.up)))
    }

    @Test func aWaitIsKeptUntilItsEndOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "plain-server-wait-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = try DatabasePool(path: folder.appending(path: "waits.sqlite").path, label: "server-wait") { _ in }
        try await queue.write { db in
            try db.execute(sql: "CREATE TABLE engine_value (key TEXT PRIMARY KEY, value BLOB)")
            // The longest wait keeps its spread too.
            let day = FixedChoices.messagesRetryAfterRange.upperBound
            let longest = AskedWait(day, isLimited: true).end(now: 1_000, random: 1)
            try db.setServerWait(.bundles, until: 5_000, now: 1_000)
            try db.setServerWait(.bundles, until: 4_000, now: 1_000)
            #expect(try db.serverWait(.bundles, now: 1_000) == 5_000)
            #expect(try db.serverWait(.acks, now: 1_000) == nil)
            #expect(try db.serverWait(.bundles, now: 5_000) == nil)
            try db.setServerWait(.bundles, until: longest, now: 1_000)
            #expect(try db.serverWait(.bundles, now: 1_000) == longest)
            #expect(longest == 1_000 + 70_000)
            #expect(try db.serverWait(.bundles, now: 999) == nil, "the clock went back")
            // An acknowledgement's 429 may name a day.
            let longestAck = AskedWait(day, isLimited: false).end(now: 1_000, random: 1)
            try db.setServerWait(.acks, until: longestAck, now: 1_000)
            #expect(longestAck == 1_000 + 86_401_000)
            #expect(try db.serverWait(.acks, now: 1_000) == longestAck)
            #expect(try db.serverWait(.acks, now: 999) == nil)
        }
    }

    @Test func whatNamesAWait() {
        func http(_ status: Int, _ wait: TimeInterval?) -> APIError { .http(status: status, code: "x", body: Data(), retryAfter: wait) }
        #expect(http(503, 7).askedWait?.time == 7)
        #expect(http(500, 7).askedWait?.time == 7)
        #expect(http(429, 7).askedWait?.time == 7)
        #expect(http(503, 3_600).askedWait?.time == 60)
        #expect(http(429, 3_600).askedWait == AskedWait(3_600, isLimited: false))
        #expect(http(429, 3_600).askedWait?.time == 3_600)
        #expect(http(429, 3_600).askedWait?.spread == 1)
        #expect(http(503, nil).askedWait == nil)
        #expect(http(503, 0).askedWait == nil)
        #expect(http(409, 7).askedWait == nil)
        #expect(APIError.transport.askedWait == nil)
        let answer = HTTPURLResponse(url: Pair.base, statusCode: 503, httpVersion: nil, headerFields: ["Retry-After": "12"])!
        #expect(MessagesAPI.error(status: 503, data: Data("<html>".utf8), response: answer).askedWait?.time == 12)
    }
}

private extension MessagesEngine {
    var ackWaitsUntil: UInt64? { scope?.serverWaits[.acks] }
    func forgetOfferedDevices() { scope?.offered = [:] }
    func nameWaitForTest(_ asked: TimeInterval) async {
        guard let s = scope, let store = s.store else { return }
        _ = await serverAsksToWait(.bundles, AskedWait(asked, isLimited: true), s, in: store)
    }
    func wantsNoSendForTest() async -> Bool { await serverWantsNone(of: .bundles) }
}

/// Before a check that no request went: room for one that would. A slow Mac makes the check pass, never
/// fail.
private func nothingMoreGoes() async throws { try await Task.sleep(for: .milliseconds(200)) }

/// Ana in front, with a chat with Ben and one with Cal, on a clock the test moves.
private struct Line: Sendable {
    let server: FakeServer
    let ana: TestDevice
    let friend: TestDevice
    let other: TestDevice
    /// The chats.
    let ben: String
    let cal: String
    let hi: String
    let time: HandTime

    private static func device(_ server: FakeServer, _ time: HandTime, secrets: InMemorySecretStore = InMemorySecretStore(), directory: URL?) async -> TestDevice {
        await TestDevice.make(
            transport: server, baseURL: Pair.base, secret: "x", secrets: secrets, directory: directory, sleep: { await time.wait($0) },
            now: { time.clock.now }, configure: { $0.random = { 0.5 } }
        )
    }

    static func make(directory: URL? = nil) async throws -> Line {
        let server = FakeServer(), time = HandTime()
        let ana = await device(server, time, directory: directory)
        let ben = await device(server, time, directory: nil), cal = await device(server, time, directory: nil)
        for (person, name) in [(ana, "ana"), (ben, "ben"), (cal, "cal")] {
            try await person.signUp(name: name, handle: name)
            await person.engine.setActive(true)
        }
        try await eventually("Ana's stream") { await ana.probe.connection == .connected }
        let withBen = try await ana.engine.openConversation(withAccount: await ben.accountID)
        let withCal = try await ana.engine.openConversation(withAccount: await cal.accountID)
        let hi = await ana.send("hi", in: withBen)
        _ = await ana.send("hi", in: withCal)
        try await eventually("they have it") {
            let first = await ben.texts(in: withBen), second = await cal.texts(in: withCal)
            return first == ["hi"] && second == ["hi"]
        }
        let line = Line(server: server, ana: ana, friend: ben, other: cal, ben: withBen, cal: withCal, hi: hi, time: time)
        try await eventually("nothing is left to send") {
            let rows = await line.rows(), queued = await server.queuedEnvelopes("ana")
            return rows.isEmpty && queued == 0
        }
        time.hold()
        return line
    }

    func relaunched(_ directory: URL) async throws -> Line {
        try await ana.engine.closeForTest()
        await ana.probe.stop()
        let back = await Self.device(server, time, secrets: ana.secrets, directory: directory)
        try await eventually("Ana is back") { await back.probe.account.isReady }
        return Line(server: server, ana: back, friend: friend, other: other, ben: ben, cal: cal, hi: hi, time: time)
    }

    var now: Int64 { Int64(time.clock.now) }
    var posts: Int { get async { await server.requests(forAccount: "ana").filter { $0 == "POST /v1/bundles" }.count } }
    var acks: Int { get async { await server.requests(forAccount: "ana").filter { $0 == "POST /v1/queue/ack" }.count } }

    func refuse(_ path: String, wait: Double?) async {
        await server.refuse(path, times: 1, status: 503, code: "unavailable", retryAfter: wait, forAccount: "ana")
    }

    func rows() async -> [(attempts: Int64, next: Int64, state: Int64)] {
        let store = await ana.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT attempts, next_attempt_at, state FROM outbox WHERE state != 5 ORDER BY id").map {
                (attempts: $0["attempts"] as Int64, next: $0["next_attempt_at"] as Int64, state: $0["state"] as Int64)
            }
        }) ?? []
    }

    func list(_ chat: String) async -> MessageItem.Delivery? { await ana.probe.conversations.first { $0.id == chat }?.previewDelivery }

    func countdown(_ id: String, on person: TestDevice, in chat: String) async -> MessageCountdown? {
        await person.engine.messages(conversationID: chat, limit: 50).items.first { $0.id == id }?.countdown
    }

    /// Ana's countdown answers on their way, in the outbox's order.
    func answers() async -> [String] {
        let store = await ana.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT client_id FROM outbox WHERE countdown_action_lc IS NOT NULL ORDER BY id").compactMap {
                ID16(blob: $0["client_id"] as Data)?.uuidString
            }
        }) ?? []
    }

    /// When the server's wait for sends ends; 0 when none runs.
    func held() async -> Int64 {
        let store = await ana.engine.store, now = UInt64(now)
        return Int64(((try? await store?.read { db in try db.serverWait(.bundles, now: now) }) ?? nil) ?? 0)
    }

    /// Each wait of the outbox has to run before the clock passes it: moved before, it would end too
    /// late. The server's comes first, then the send's own.
    func pass(to end: Int64) async throws {
        let held = await held()
        if held > now {
            try await eventually("the server's wait runs") { time.waits(until: held) }
            time.pass(to: min(end, held))
        }
        let next = await rows().filter { $0.state == 1 || $0.state == 2 }.map(\.next).max() ?? 0
        if end > now, next > now { try await eventually("the send's wait runs") { time.waits(until: next) } }
        time.pass(to: end)
    }

    func passing(_ what: String, _ condition: @escaping @Sendable () async -> Bool) async throws {
        try await eventually(what) {
            time.pass(0.1)
            return await condition()
        }
    }

    func stop() async {
        time.release()
        for person in [ana, friend, other] {
            await person.engine.setActive(false)
            await person.probe.stop()
        }
    }
}

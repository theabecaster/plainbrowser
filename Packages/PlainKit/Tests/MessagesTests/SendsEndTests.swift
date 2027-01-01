import BrowserCore
import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// What iOS's background time is held for after Plain is left (`sendsEnd`): everything the person
/// sent that is due or on its way, and nothing else.
@Suite(.serialized) struct SendsEndTests {
    enum Act: String, CaseIterable, Sendable { case texts, reaction, edit, unsend }

    /// What the person made and is still in the outbox: state, tries and next try.
    private static func waiting(_ device: TestDevice) async -> [(state: Int64, attempts: Int64, next: Int64)] {
        let store = await device.engine.store
        return (try? await store?.read { db in
            try Row.fetchAll(db, sql: "SELECT state, attempts, next_attempt_at FROM outbox WHERE kind IN (0, 1, 2, 3) ORDER BY id").map {
                (state: $0["state"] as Int64, attempts: $0["attempts"] as Int64, next: $0["next_attempt_at"] as Int64)
            }
        }) ?? []
    }

    private static func introduced(beforeSleep: (@Sendable (TimeInterval) async -> Void)? = nil) async throws -> (pair: Pair, hi: String) {
        let pair = try await Pair.make(beforeSleep: beforeSleep)
        let hi = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben has hi") { await pair.ana.item("hi", in: pair.conversation)?.delivery == .delivered }
        try await eventually("nothing of Ana's waits") {
            let store = await pair.ana.engine.store
            return (try? await store?.read { db in try db.int("SELECT count(*) FROM outbox") }) == 0
        }
        return (pair, hi)
    }

    @Test(arguments: Act.allCases) func theTimeIsHeldUntilTheServerHasIt(act: Act) async throws {
        let (pair, hi) = try await Self.introduced()
        let before = await pair.server.postedBundleClientIDs.count
        await pair.server.hold("POST /v1/bundles", of: "ana")
        switch act {
        case .texts:
            _ = await pair.ana.send("one", in: pair.conversation)
            _ = await pair.ana.send("two", in: pair.conversation)
        case .reaction: try await pair.ana.engine.react(emoji: "👍", messageID: hi, conversationID: pair.conversation)
        case .edit: try await pair.ana.engine.edit(messageID: hi, conversationID: pair.conversation, text: "hello")
        case .unsend: try await pair.ana.engine.unsend(messageID: hi, conversationID: pair.conversation)
        }
        try await eventually("on its way") { await pair.server.waitingCount("POST /v1/bundles") == 1 }
        await pair.ana.engine.setActive(false)
        let ended = Flag()
        let wait = Task {
            await pair.ana.engine.sendsEnd()
            ended.set()
        }
        // Nothing happens while the server has not answered: long enough for two looks.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(!ended.isSet)
        #expect(await pair.server.waitingCount("POST /v1/bundles") == 1)
        await pair.server.release("POST /v1/bundles")
        try await within("the time is given back") { await wait.value }
        #expect(await Self.waiting(pair.ana).isEmpty)
        // Each went once.
        let posted = await pair.server.postedBundleClientIDs.dropFirst(before)
        #expect(Set(posted).count == posted.count)
        if act == .texts {
            try await eventually("Ben has both") { await pair.ben.texts(in: pair.conversation) == ["hi", "one", "two"] }
        }
        await pair.stop()
    }

    /// Left between the tap and the outbox: the store is busy, so the edit is not in it yet.
    @Test func anEditStillBeingStoredHoldsTheTime() async throws {
        let (pair, hi) = try await Self.introduced()
        let store = try #require(await pair.ana.engine.store)
        let busy = Flag(), free = DispatchSemaphore(value: 0)
        let writing = Task {
            try await store.write { _ in
                busy.set()
                free.wait()
            }
        }
        try await eventually("the store is busy") { busy.isSet }
        let edit = Task { try await pair.ana.engine.edit(messageID: hi, conversationID: pair.conversation, text: "hello") }
        try await eventually("the edit began") { await pair.ana.engine.actsBeingStoredCount == 1 }
        #expect(await pair.ana.engine.sendsGoing())
        free.signal()
        try await writing.value
        try await edit.value
        await pair.ana.engine.sendsEnd()
        #expect(await Self.waiting(pair.ana).isEmpty)
        #expect(await pair.ana.engine.actsBeingStoredCount == 0)
        await pair.stop()
    }

    @Test func aTryThatFailsIsFollowedByTheNextOne() async throws {
        let (pair, _) = try await Self.introduced()
        await pair.ana.engine.setActive(false)
        await pair.server.fail("/v1/bundles", times: 3, of: "ana")
        _ = await pair.ana.send("on the way out", in: pair.conversation)
        await pair.ana.engine.sendsEnd()
        #expect(await Self.waiting(pair.ana).isEmpty)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi", "on the way out"] }
        await pair.stop()
    }

    /// No upload runs between two tries.
    @Test func aPhotoBetweenTwoTriesHoldsTheTime() async throws {
        let over = Flag()
        let gap = ClockHold(bound: .seconds(60))
        gap.set { !over.isSet }
        let first = FixedChoices.messagesTransferRetries[0]
        let (pair, _) = try await Self.introduced(beforeSleep: { if $0 > first - 0.5, $0 <= first { await gap.wait() } })
        await pair.server.fail("/v1/attachments", times: 1, of: "ana")
        let picks = MediaTests.Picks()
        _ = await MediaTests().send([OutgoingAttachment(kind: .photo, file: picks.photo())], from: pair.ana, in: pair.conversation)
        try await eventually("between two tries") {
            let store = await pair.ana.engine.store
            let failed = (try? await store?.read { db in try db.int("SELECT count(*) FROM attachment WHERE attempts = 1 AND state = 10") }) == 1
            guard failed else { return false }
            return await pair.ana.engine.uploadCount == 0
        }
        #expect(await pair.ana.engine.sendsGoing())
        over.set()
        await pair.ana.engine.sendsEnd()
        #expect(await Self.waiting(pair.ana).isEmpty)
        await pair.stop()
    }

    /// The ladder's long waits outlast what iOS gives.
    @Test func aLaterTryGivesTheTimeBack() async throws {
        let over = Flag()
        let long = ClockHold(bound: .seconds(60))
        long.set { !over.isSet }
        let (pair, _) = try await Self.introduced(beforeSleep: { if $0 > 10 { await long.wait() } })
        await pair.ana.engine.setActive(false)
        await pair.server.fail("/v1/bundles", times: 1_000, of: "ana")
        _ = await pair.ana.send("no signal", in: pair.conversation)
        try await within("the time is given back") { await pair.ana.engine.sendsEnd() }
        let left = await Self.waiting(pair.ana)
        #expect(left.count == 1)
        #expect(left.allSatisfy { ($0.state == 1 || $0.state == 2) && $0.attempts > 1 })
        over.set()
        await pair.server.fail("/v1/bundles", times: 0, of: "ana")
        await pair.ana.engine.setActive(true)
        try await eventually("Ben has it") { await pair.ben.texts(in: pair.conversation) == ["hi", "no signal"] }
        await pair.stop()
    }

    @Test func aMessageHeldForAnAcceptGivesTheTimeBack() async throws {
        let pair = try await Pair.make(requests: true)
        _ = await pair.ana.send("hi", in: pair.conversation)
        try await eventually("Ben's request") { await pair.ben.texts(in: pair.conversation) == ["hi"] }
        _ = await pair.ana.send("are you there?", in: pair.conversation)
        try await eventually("held") { await Self.waiting(pair.ana).map(\.state) == [0] }
        await pair.ana.engine.setActive(false)
        let asked = await pair.server.count("POST /v1/bundles")
        try await within("the time is given back", seconds: 10) { await pair.ana.engine.sendsEnd() }
        #expect(await pair.server.count("POST /v1/bundles") == asked)
        await pair.stop()
    }

    @Test func whenIOSEndsTheTimeTheMessageStays() async throws {
        let (pair, _) = try await Self.introduced()
        await pair.server.hold("POST /v1/bundles", of: "ana")
        _ = await pair.ana.send("cut off", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount("POST /v1/bundles") == 1 }
        await pair.ana.engine.setActive(false)
        let wait = Task { await pair.ana.engine.sendsEnd() }
        wait.cancel()
        try await within("the wait stops", seconds: 10) { await wait.value }
        #expect(await Self.waiting(pair.ana).map(\.state) == [StoredOutboxState.sealed.rawValue])
        await pair.ana.engine.setActive(true)
        await pair.server.release("POST /v1/bundles")
        try await eventually("Ben has it once") { await pair.ben.texts(in: pair.conversation) == ["hi", "cut off"] }
        await pair.stop()
    }

    @Test func theWaitHasAnEndOfItsOwn() async throws {
        let (pair, _) = try await Self.introduced()
        await pair.server.hold("POST /v1/bundles", of: "ana")
        _ = await pair.ana.send("never answered", in: pair.conversation)
        try await eventually("on its way") { await pair.server.waitingCount("POST /v1/bundles") == 1 }
        await pair.ana.engine.setActive(false)
        try await within("the wait ends", seconds: 15) { await pair.ana.engine.sendsEnd(within: 1) }
        #expect(await Self.waiting(pair.ana).count == 1)
        await pair.server.release("POST /v1/bundles")
        await pair.stop()
    }

    @Test func aSignedOutPhoneDoesNothing() async throws {
        let server = FakeServer()
        let phone = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        await phone.engine.setActive(true)
        await phone.engine.setActive(false)
        let asked = await server.requests.count
        try await within("the time is given back", seconds: 10) { await phone.engine.sendsEnd() }
        #expect(await server.requests.count == asked)
        await phone.probe.stop()
    }
}

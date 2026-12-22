import Foundation
@testable import Messages
import MessagesCore
import PlainSQLite
import Testing

/// A thread's order against the real server (`server/scripts/with-local-server.sh` with
/// `PLAIN_MESSAGES_TEST_ORDER=1`; skipped without it): the requests the scripted server only
/// imitates. Each case ends with both phones' rows (words, the server's `seq`, whether the row
/// still waits for one) in its failure message. On request only: its 14 sign-ups would use up
/// the server's sign-up allowance the other live suites need in the same run.
@Suite(.serialized)
struct LiveThreadOrderTests {
    static let url = LiveRoundTripTests.url
    static let secret = LiveRoundTripTests.secret
    static let enabled = url != nil && secret != nil && ProcessInfo.processInfo.environment["PLAIN_MESSAGES_TEST_ORDER"] == "1"

    struct People {
        let ana: TestDevice, ben: TestDevice, run: String
        func stop() async {
            for d in [ana, ben] {
                await d.engine.setActive(false)
                await d.probe.stop()
                try? await d.engine.signOut()
            }
        }
    }

    /// The local server limits sign-ups from one address (this suite makes 14 accounts): a
    /// refusal is waited out for the time the server names, once.
    private func people(_ tag: String) async throws -> People {
        do { return try await makePeople(tag) } catch let MessagesError.rateLimited(retryAfter) {
            // The server's own wait, not a guess about timing.
            try await Task.sleep(for: .seconds(retryAfter + 1))
            return try await makePeople(tag)
        }
    }

    private func makePeople(_ tag: String) async throws -> People {
        let url = try #require(Self.url), secret = try #require(Self.secret)
        let run = tag + String(UInt64(Date().timeIntervalSince1970 * 1000) % 100_000_000, radix: 36)
        let ana = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        let ben = await TestDevice.make(transport: URLSessionTransport(), baseURL: url, secret: secret)
        try await ana.signUp(name: "to_ana_\(run)", handle: "toana\(run)")
        try await ben.signUp(name: "to_ben_\(run)", handle: "toben\(run)")
        for d in [ana, ben] {
            await d.engine.setActive(true)
            try await eventually("online", seconds: 20) { await d.probe.connection == .connected }
        }
        return People(ana: ana, ben: ben, run: run)
    }

    /// One phone's rows of a conversation in its order: words, seq ("-" for none), "held" for a
    /// row still waiting for the server's place, and the message state.
    static func rows(_ d: TestDevice, _ conversation: String) async -> [String] {
        guard let store = await d.engine.store else { return [] }
        let pending = Int64(1) << 62
        return (try? await store.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.body, m.seq, m.sort_key, m.state, m.kind FROM message m JOIN conversation c ON c.id = m.conversation_id
                WHERE upper(c.server_id) = upper(?) ORDER BY m.sort_key
                """, arguments: [conversation]).map { r in
                let seq = (r["seq"] as Int64?).map(String.init) ?? "-"
                let held = (r["sort_key"] as Int64) >= pending ? " held" : ""
                return "\((r["body"] as String?) ?? "k\(r["kind"] as Int64)")#\(seq)\(held)/s\(r["state"] as Int64)"
            }
        }) ?? []
    }

    static func outbox(_ d: TestDevice) async -> [String] {
        guard let store = await d.engine.store else { return [] }
        return (try? await store.read { db in
            try Row.fetchAll(db, sql: "SELECT kind, state, attempts, last_error FROM outbox").map {
                "\($0["kind"] as Int64)/\($0["state"] as Int64)/\($0["attempts"] as Int64)/\(($0["last_error"] as String?) ?? "-")"
            }
        }) ?? []
    }

    static func dump(_ p: People, _ conversation: String) async -> String {
        "ana \(await rows(p.ana, conversation)) outbox \(await outbox(p.ana)); ben \(await rows(p.ben, conversation)) outbox \(await outbox(p.ben))"
    }

    /// Ana's message waits for the accept here (the server refused it as `request_pending`).
    private func held(_ d: TestDevice, count: Int) async throws {
        try await eventually("held for the accept", seconds: 30) {
            let store = await d.engine.store
            let n: Int64? = (try? await store?.read { db -> Int64? in
                try db.int("SELECT count(*) FROM outbox WHERE kind = 0 AND state = 0 AND last_error = 'request_pending'")
            }) ?? nil
            return n == Int64(count)
        }
    }

    /// Settles, then checks both phones show one order, the server's.
    private func sameOrder(_ p: People, _ conversation: String, count: Int) async throws -> [String] {
        do {
            try await eventually("both phones have every message", seconds: 60) {
                let a = await p.ana.said(in: conversation), b = await p.ben.said(in: conversation)
                return a.count == count && b.count == count
            }
            // Each phone can have the other's message before its own answer: every row placed.
            try await eventually("every message placed on both phones", seconds: 30) {
                let a = await Self.rows(p.ana, conversation), b = await Self.rows(p.ben, conversation)
                return !(a + b).contains { $0.contains(" held") }
            }
        } catch {
            Issue.record("\(error): \(await Self.dump(p, conversation))")
            throw error
        }
        let a = await p.ana.said(in: conversation), b = await p.ben.said(in: conversation)
        let dump = await Self.dump(p, conversation), rows = await Self.rows(p.ana, conversation)
        #expect(a == b, "requester \(a), accepter \(b); \(dump)")
        #expect(rows.allSatisfy { !$0.contains(" held") }, "\(dump)")
        return b
    }

    /// A request's message, then the other side accepts and replies at once.
    @Test(.enabled(if: enabled)) func aRequestsMessageThenTheReplyThatAccepts() async throws {
        let p = try await people("a")
        let conversation = try await p.ana.engine.openConversation(withAccount: try await p.ana.engine.lookUp(handle: "toben\(p.run)").id)
        _ = await p.ana.send("first", in: conversation)
        // The DM is a request for Ben from its creation: "first" lands before he accepts and
        // replies, or his reply rightly comes first (ReplyAcceptsTests, 2026-12-17).
        try await eventually("the request arrives", seconds: 30) { await p.ben.said(in: conversation) == ["first"] }
        try await p.ben.acceptRequest(conversation)
        _ = await p.ben.send("reply", in: conversation)
        let order = try await sameOrder(p, conversation, count: 2)
        #expect(order == ["first", "reply"])
        await p.stop()
    }

    /// More words while the request waits: held here, sent at the accept.
    @Test(.enabled(if: enabled)) func wordsHeldForTheAcceptThenTheReply() async throws {
        let p = try await people("b")
        let conversation = try await p.ana.engine.openConversation(withAccount: try await p.ana.engine.lookUp(handle: "toben\(p.run)").id)
        _ = await p.ana.send("first", in: conversation)
        try await eventually("the request arrives", seconds: 30) { await p.ben.said(in: conversation) == ["first"] }
        _ = await p.ana.send("second", in: conversation)
        try await held(p.ana, count: 1)
        try await p.ben.acceptRequest(conversation)
        _ = await p.ben.send("reply", in: conversation)
        _ = try await sameOrder(p, conversation, count: 3)
        await p.stop()
    }

    /// Added the Add Friends way: the request's message is the add's own; the first words wait
    /// for the accept; the other side accepts and replies at once.
    @Test(.enabled(if: enabled)) func wordsAfterAnAddThenTheReply() async throws {
        let p = try await people("c")
        let conversation = try await p.ana.engine.add(try await p.ana.engine.check(handle: "toben\(p.run)", k: nil, scanned: false), n: nil).lowercased()
        try await eventually("the request arrives", seconds: 30) { await p.ben.probe.requests.contains { $0.id == conversation } }
        _ = await p.ana.send("first", in: conversation)
        try await held(p.ana, count: 1)
        try await p.ben.acceptRequest(conversation)
        _ = await p.ben.send("reply", in: conversation)
        _ = try await sameOrder(p, conversation, count: 2)
        await p.stop()
    }

    /// The same while Ana's phone is away: it learns of the accept and the reply together.
    @Test(.enabled(if: enabled)) func wordsAfterAnAddWhileTheWriterIsAway() async throws {
        let p = try await people("d")
        let conversation = try await p.ana.engine.add(try await p.ana.engine.check(handle: "toben\(p.run)", k: nil, scanned: false), n: nil).lowercased()
        try await eventually("the request arrives", seconds: 30) { await p.ben.probe.requests.contains { $0.id == conversation } }
        _ = await p.ana.send("first", in: conversation)
        try await held(p.ana, count: 1)
        await p.ana.engine.setActive(false)
        try await p.ben.acceptRequest(conversation)
        _ = await p.ben.send("reply", in: conversation)
        try await eventually("ben's reply is sent", seconds: 30) { await Self.outbox(p.ben).allSatisfy { !$0.hasPrefix("0/") } }
        await p.ana.engine.setActive(true)
        _ = try await sameOrder(p, conversation, count: 2)
        await p.stop()
    }

    /// Ben answers in the request itself (a reply accepts), while Ana's next words wait.
    @Test(.enabled(if: enabled)) func heldWordsThenAReplyThatAccepts() async throws {
        let p = try await people("f")
        let conversation = try await p.ana.engine.openConversation(withAccount: try await p.ana.engine.lookUp(handle: "toben\(p.run)").id)
        _ = await p.ana.send("first", in: conversation)
        try await eventually("the request arrives", seconds: 30) {
            let asked = await p.ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming }
            let said = await p.ben.said(in: conversation)
            return asked && said == ["first"]
        }
        _ = await p.ana.send("second", in: conversation)
        try await held(p.ana, count: 1)
        _ = await p.ben.send("reply", in: conversation)
        _ = try await sameOrder(p, conversation, count: 3)
        await p.stop()
    }

    /// The same with Ana's phone away when Ben answers.
    @Test(.enabled(if: enabled)) func heldWordsThenAReplyThatAcceptsWhileTheWriterIsAway() async throws {
        let p = try await people("g")
        let conversation = try await p.ana.engine.openConversation(withAccount: try await p.ana.engine.lookUp(handle: "toben\(p.run)").id)
        _ = await p.ana.send("first", in: conversation)
        try await eventually("the request arrives", seconds: 30) {
            let asked = await p.ben.probe.requests.contains { $0.id == conversation && $0.direction == .incoming }
            let said = await p.ben.said(in: conversation)
            return asked && said == ["first"]
        }
        _ = await p.ana.send("second", in: conversation)
        try await held(p.ana, count: 1)
        await p.ana.engine.setActive(false)
        _ = await p.ben.send("reply", in: conversation)
        try await eventually("ben's reply is sent", seconds: 30) { await Self.outbox(p.ben).allSatisfy { !$0.hasPrefix("0/") } }
        await p.ana.engine.setActive(true)
        _ = try await sameOrder(p, conversation, count: 3)
        await p.stop()
    }

    /// A request's message and held words while Ana's phone is away for the accept and reply.
    @Test(.enabled(if: enabled)) func heldWordsWhileTheWriterIsAway() async throws {
        let p = try await people("e")
        let conversation = try await p.ana.engine.openConversation(withAccount: try await p.ana.engine.lookUp(handle: "toben\(p.run)").id)
        _ = await p.ana.send("first", in: conversation)
        try await eventually("the request arrives", seconds: 30) { await p.ben.said(in: conversation) == ["first"] }
        _ = await p.ana.send("second", in: conversation)
        try await held(p.ana, count: 1)
        await p.ana.engine.setActive(false)
        try await p.ben.acceptRequest(conversation)
        _ = await p.ben.send("reply", in: conversation)
        try await eventually("ben's reply is sent", seconds: 30) { await Self.outbox(p.ben).allSatisfy { !$0.hasPrefix("0/") } }
        await p.ana.engine.setActive(true)
        _ = try await sameOrder(p, conversation, count: 3)
        await p.stop()
    }
}

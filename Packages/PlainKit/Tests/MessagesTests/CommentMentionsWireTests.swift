import BrowserCore
import Foundation
@testable import Messages
import Testing

/// The comments wire's mentions (docs/research/comment-mentions-design.md §1.1, §1.4, §2.2 step
/// 5): a post's `mentions`, the answers' mentions and thread flag, Remove My Name and `mine`.
@Suite(.serialized) struct CommentMentionsWireTests {
    /// Answers the client's read session with one canned answer.
    final class Reads: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var answer: (Int, Data) = (500, Data())
        static let lock = NSLock()

        static func set(_ status: Int, _ data: Data) { lock.withLock { answer = (status, data) } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let (status, data) = Self.lock.withLock { Self.answer }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/2", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    static let id = UUID(uuidString: "0193b000-0000-7000-8000-000000000001")!
    static let robin = "0193a1b2-0000-4000-8000-000000000002"
    static let sam = "0193a1b2-0000-4000-8000-000000000003"

    static func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    static func comment(body: String = "hi @robin and @sam", mentions: [[String: Any]]?) -> [String: Any] {
        var c: [String: Any] = [
            "id": id.uuidString.lowercased(), "author": ["account_id": "0193a1b2-0000-4000-8000-000000000001", "handle": "ana"],
            "body": body, "created_at": 1_796_385_600_000, "like_count": 0, "reply_count": 0, "state": "visible",
        ]
        if let mentions { c["mentions"] = mentions }
        return c
    }

    @Test func aPostSendsItsMentionsAndNoneSendsNoMember() async throws {
        let session = SiteCommentsClientTests.Session()
        nonisolated(unsafe) let stored = Self.comment(mentions: [])
        session.answer = { _ in (201, Self.json(stored)) }
        let client = CommentsClient(session: session, readProtocols: [Reads.self])
        _ = try await client.post(
            id: Self.id, host: "nytimes.com", parent: nil, replyTo: nil, body: "hi @robin and @sam",
            mentions: [
                CommentMentionOut(accountID: Self.robin.uppercased(), start: 3, length: 6, name: "Robin García"),
                CommentMentionOut(accountID: Self.sam, start: 14, length: 4, name: nil),
            ]
        )
        _ = try await client.post(id: Self.id, host: "nytimes.com", parent: nil, replyTo: nil, body: "hi")
        let sent = session.requests
        let firstBody = try #require(sent[0].httpBody)
        let first = try #require(try JSONSerialization.jsonObject(with: firstBody) as? [String: Any])
        let mentions = try #require(first["mentions"] as? [[String: Any]])
        #expect(mentions.count == 2)
        #expect(mentions[0]["account_id"] as? String == Self.robin && mentions[0]["s"] as? Int == 3 && mentions[0]["l"] as? Int == 6)
        #expect(mentions[0]["name"] as? String == "Robin García")
        // No name: no member (readers then see `@handle`).
        #expect(mentions[1]["name"] == nil && mentions[1]["account_id"] as? String == Self.sam)
        let secondBody = try #require(sent[1].httpBody)
        let second = try #require(try JSONSerialization.jsonObject(with: secondBody) as? [String: Any])
        #expect(second["mentions"] == nil)
    }

    @Test func answersCarryMentionsAndTheThreadFlag() async throws {
        let good: [[String: Any]] = [
            ["account_id": Self.sam, "handle": "Sam", "s": 14, "l": 4],
            ["account_id": Self.robin.uppercased(), "handle": "robin", "s": 3, "l": 6, "name": "Robin García"],
            // Broken ones are left out alone: a wrong type, out of bounds, overlapping, a repeat.
            ["account_id": 7, "s": 0, "l": 2],
            ["account_id": "0193a1b2-0000-4000-8000-000000000009", "s": 15, "l": 99],
            ["account_id": "0193a1b2-0000-4000-8000-00000000000a", "s": 4, "l": 2],
            ["account_id": Self.sam, "s": 0, "l": 2],
        ]
        Reads.set(200, Self.json(["mode": "open", "comments": [Self.comment(mentions: good)], "mentions": true]))
        let client = CommentsClient(session: SiteCommentsClientTests.Session(), readProtocols: [Reads.self])
        let read = try await client.read(host: "nytimes.com", cursor: nil)
        #expect(read.mentionsOn)
        let mentions = try #require(read.comments.first?.mentions)
        #expect(mentions.map(\.accountID) == [Self.robin, Self.sam])
        #expect(mentions[0].name == "Robin García" && mentions[0].handle == "robin" && mentions[0].range == NSRange(location: 3, length: 6))
        #expect(mentions[1].name == nil && mentions[1].handle == "sam")

        // Flag off (or an older server): no flag, no member.
        Reads.set(200, Self.json(["mode": "open", "comments": [Self.comment(mentions: nil)]]))
        let off = try await client.read(host: "nytimes.com", cursor: nil)
        #expect(!off.mentionsOn && off.comments.first?.mentions == nil)

        Reads.set(200, Self.json(["comment": Self.comment(mentions: good), "mentions": true]))
        let one = try #require(try await client.oneAnswer(host: "nytimes.com", id: Self.id))
        #expect(one.mentionsOn && one.comment.mentions?.count == 2)
        Reads.set(200, Self.json(["comment": Self.comment(mentions: nil)]))
        let oneOff = try #require(try await client.oneAnswer(host: "nytimes.com", id: Self.id))
        #expect(!oneOff.mentionsOn && oneOff.comment.mentions == nil)
    }

    @Test func test54_aCommentWithMentionsReadsAsItsWords() async throws {
        // The words are stored as typed: `@robin` reads as `@robin` to anyone who ignores the
        // member (an older build), and every other member reads as before.
        Reads.set(200, Self.json(["mode": "open", "comments": [Self.comment(mentions: [["account_id": Self.robin, "s": 3, "l": 6]])]]))
        let client = CommentsClient(session: SiteCommentsClientTests.Session(), readProtocols: [Reads.self])
        let read = try await client.read(host: "nytimes.com", cursor: nil)
        let comment = try #require(read.comments.first)
        #expect(comment.body == "hi @robin and @sam" && comment.handle == "ana" && !comment.isDeleted)
        #expect(comment.mentions?.first?.accountID == Self.robin && comment.mentions?.first?.handle == nil)
    }

    @Test func removeMentionAndMineGoSignedIn() async throws {
        let session = SiteCommentsClientTests.Session()
        session.answer = { request in
            if request.url?.path.hasSuffix("/mine") == true { return (200, Self.json(["present": false])) }
            return (204, Data())
        }
        let client = CommentsClient(session: session, readProtocols: [Reads.self])
        try await client.removeMention(Self.id)
        #expect(try await client.mine(Self.id) == false)
        let sent = session.requests
        #expect(sent.map(\.httpMethod) == ["DELETE", "GET"])
        #expect(sent[0].url?.path == "/v1/comments/\(Self.id.uuidString.lowercased())/mention")
        #expect(sent[1].url?.path == "/v1/comments/\(Self.id.uuidString.lowercased())/mine")
        session.answer = { _ in (200, Self.json(["present": true])) }
        #expect(try await client.mine(Self.id))
        session.answer = { _ in throw MessagesError.offline }
        await #expect(throws: CommentsError.offline) { try await client.removeMention(Self.id) }
    }
}

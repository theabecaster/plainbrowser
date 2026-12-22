import BrowserCore
import Foundation
@testable import Messages
import Testing

/// Site Comments' client (docs/research/site-comments.md, sections 5, 11 and 14, "Privacy"),
/// against the wire fixtures the server's tests read too (docs/messages-fixtures/comment-*.json).
@Suite(.serialized) struct SiteCommentsClientTests {
    // MARK: Support

    private static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/messages-fixtures")

    private static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: fixtures.appendingPathComponent(name))
    }

    /// Answers the client's read session, and keeps what it was sent.
    final class Stub: URLProtocol, @unchecked Sendable {
        struct Seen: Sendable {
            let path: String
            let query: String?
            let headers: [String: String]
            let body: [String: any Sendable]
        }

        nonisolated(unsafe) static var answer: @Sendable (String, [String: any Sendable]) -> (Int, Data) = { _, _ in (500, Data()) }
        nonisolated(unsafe) static var seen: [Seen] = []
        static let lock = NSLock()

        static func reset(_ answer: @escaping @Sendable (String, [String: any Sendable]) -> (Int, Data)) {
            lock.withLock {
                self.answer = answer
                seen = []
            }
        }

        static var requests: [Seen] { lock.withLock { seen } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(buffer, count: count)
                }
                stream.close()
            }
            let body = ((try? JSONSerialization.jsonObject(with: data)) as? [String: any Sendable]) ?? [:]
            let path = request.url?.path ?? ""
            let (status, answer) = Self.lock.withLock {
                Self.seen.append(Seen(path: path, query: request.url?.query, headers: request.allHTTPHeaderFields ?? [:], body: body))
                return Self.answer(path, body)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/2", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// Messages' session, standing in: it counts what goes through the signed-in path.
    final class Session: SiteCommentsSession, @unchecked Sendable {
        let apiBaseURL = URL(string: "https://api.example.test")!
        let clientHeader = "ios/1/1"
        private let lock = NSLock()
        private var sent: [URLRequest] = []
        var answer: @Sendable (URLRequest) throws -> (Int, Data) = { _ in (204, Data()) }

        var requests: [URLRequest] { lock.withLock { sent } }

        func authorizedData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            lock.withLock { sent.append(request) }
            let (status, data) = try answer(request)
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private static func comment(_ n: Int, author: String, likes: Int = 0, at ms: Int64 = 1_796_385_600_000) -> [String: Any] {
        [
            "id": id(n).uuidString.lowercased(), "author": ["account_id": author, "handle": "h\(n)"], "body": "comment \(n)",
            "created_at": ms - Int64(n) * 60_000, "like_count": likes, "reply_count": 0, "state": "visible",
        ]
    }

    private static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "0193b000-0000-7000-8000-%012x", n))! }
    private static func account(_ n: Int) -> String { String(format: "0193a1b2-0000-4000-8000-%012x", n) }

    /// An index of `authors` older comments, one author each, newest first.
    private static func index(host: String, authors: [Int]) -> String {
        var data = Data()
        for (offset, author) in authors.enumerated() {
            let tag = CommentFriends.tag(host: host, accountID: account(author))!
            data.append(contentsOf: [UInt8(tag >> 24), UInt8(tag >> 16 & 0xff), UInt8(tag >> 8 & 0xff), UInt8(tag & 0xff)])
            withUnsafeBytes(of: id(1_000 + offset).uuid) { data.append(contentsOf: $0) }
        }
        return data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func feed(
        session: Session = Session(), viewer: SiteCommentsViewer = SiteCommentsViewer()
    ) -> (SiteCommentsFeed, CommentLikes) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plain-comments-\(UUID().uuidString)")
        let likes = CommentLikes(directory: directory)
        let client = CommentsClient(session: session, readProtocols: [Stub.self])
        return (SiteCommentsFeed(client: client, likes: likes, viewer: { viewer }), likes)
    }

    // MARK: The wire

    @Test func aReadDecodesTheServersAnswer() async throws {
        let data = try Self.fixture("comment-read-response.json")
        Stub.reset { _, _ in (200, data) }
        let client = CommentsClient(session: Session(), readProtocols: [Stub.self])
        let answer = try await client.read(host: "nytimes.com", cursor: nil)
        #expect(answer.mode == .open)
        #expect(answer.comments.count == 2)
        #expect(answer.comments[0].handle == "ana")
        #expect(answer.comments[0].created == Date(timeIntervalSince1970: 1_796_385_600))
        #expect(answer.comments[0].likeCount == 3)
        #expect(answer.comments[1].isDeleted)
        #expect(answer.comments[1].authorID == nil)
        #expect(answer.next == "AAZhzZn9yQABk7AAAABwAIAAAAAAAAAg")
        #expect(answer.index.count == 4)
    }

    @Test func oneDecodesACommentWithItsParentAndGoneIsNil() async throws {
        let data = try Self.fixture("comment-one-response.json")
        Stub.reset { _, _ in (200, data) }
        let client = CommentsClient(session: Session(), readProtocols: [Stub.self])
        let answer = try await client.one(host: "nytimes.com", id: Self.id(1))
        let found = try #require(answer)
        #expect(found.comment.parentID == found.parent?.id)
        Stub.reset { _, _ in (404, Self.json(["error": "not_found", "message": "gone"])) }
        #expect(try await client.one(host: "nytimes.com", id: Self.id(1)) == nil)
    }

    private struct IndexFixture: Decodable {
        struct Tag: Decodable {
            let host: String
            let account_id: String
            let tag_hex: String
        }
        struct Record: Decodable {
            let tag_hex: String
            let id: String
        }
        let tags: [Tag]
        let index: String
        let records: [Record]
    }

    @Test func tagsAndTheIndexMatchTheSharedVectors() throws {
        let fixture = try JSONDecoder().decode(IndexFixture.self, from: Self.fixture("comment-index.json"))
        #expect(!fixture.tags.isEmpty)
        for tag in fixture.tags {
            let value = try #require(CommentFriends.tag(host: tag.host, accountID: tag.account_id))
            #expect(String(format: "%08x", value) == tag.tag_hex)
        }
        let entries = CommentsWire.index(fixture.index)
        #expect(entries.map { String(format: "%08x", $0.tag) } == fixture.records.map(\.tag_hex))
        #expect(entries.map { $0.id.uuidString.lowercased() } == fixture.records.map(\.id))
        #expect(CommentsWire.index("") == [])
        #expect(CommentsWire.index("AAAA") == [])
    }

    @Test(arguments: [
        ("comments_off", 403, CommentsError.off(.off)), ("read_only", 403, .readOnly), ("blocked_text", 422, .blockedText),
        ("links_not_allowed", 422, .linksNotAllowed), ("too_many_links", 422, .tooManyLinks), ("blocked_link", 422, .blockedLink),
        ("duplicate", 422, .duplicate), ("account_banned", 403, .banned), ("not_found", 404, .notFound),
        ("session_invalid", 401, .notSignedIn), ("internal", 500, .server),
    ])
    func refusalsNameTheirCause(code: String, status: Int, expected: CommentsError) {
        #expect(CommentsWire.error(status: status, body: Self.json(["error": code, "message": "x"])) == expected)
    }

    @Test func aLimitCarriesTheServersWait() throws {
        let limited = try Self.fixture("error-rate-limited.json")
        #expect(CommentsWire.error(status: 429, body: limited) == .limited(seconds: 12))
        #expect(CommentsWire.error(status: 429, body: Self.json(["error": "host_busy", "retry_after_s": 40])) == .limited(seconds: 40))
    }

    // MARK: Privacy (section 14)

    @Test func readsCarryNoAccountAndTheHostOnlyInTheBody() async throws {
        Stub.reset { path, _ in
            switch path {
            case "/v1/comments/read": (200, Self.json(["mode": "open", "comments": [], "index": ""]))
            case "/v1/comments/replies": (200, Self.json(["replies": []]))
            case "/v1/comments/get": (200, Self.json(["comments": []]))
            default: (404, Self.json(["error": "not_found"]))
            }
        }
        let session = Session()
        let client = CommentsClient(session: session, readProtocols: [Stub.self])
        _ = try await client.read(host: "sentinel-host.example.com", cursor: "abc")
        _ = try await client.replies(host: "sentinel-host.example.com", parent: Self.id(1), cursor: nil)
        _ = try await client.get(host: "sentinel-host.example.com", ids: (0..<8).map(Self.id))
        _ = try await client.one(host: "sentinel-host.example.com", id: Self.id(1))
        let requests = Stub.requests
        #expect(requests.count == 4)
        for request in requests {
            let names = Set(request.headers.keys.map { $0.lowercased() })
            #expect(!names.contains("authorization"))
            #expect(!names.contains("cookie"))
            #expect(request.headers["Plain-Client"] == "ios/1/1")
            #expect(!request.path.contains("sentinel"))
            #expect(request.query == nil)
            #expect(request.body["host"] as? String == "sentinel-host.example.com")
        }
        #expect(requests[0].body["cursor"] as? String == "abc")
        // Nothing went through Messages' signed-in session.
        #expect(session.requests.isEmpty)
    }

    @Test func writesGoThroughTheSignedInSession() async throws {
        Stub.reset { _, _ in (500, Data()) }
        let session = Session()
        nonisolated(unsafe) let post = Self.comment(1, author: Self.account(1))
        session.answer = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/like") { return (200, Self.json(["like_count": 4, "liked": request.httpMethod == "PUT"])) }
            if path.hasSuffix("/report") { return (202, Self.json(["report_id": "x", "status": "received"])) }
            if request.httpMethod == "POST" { return (201, Self.json(post)) }
            return (204, Data())
        }
        let client = CommentsClient(session: session, readProtocols: [Stub.self])
        let stored = try await client.post(id: Self.id(1), host: "nytimes.com", parent: Self.id(9), replyTo: Self.account(2), body: "hello")
        #expect(stored.id == Self.id(1))
        let liked = try await client.setLiked(true, comment: Self.id(1))
        #expect(liked.isLiked && liked.count == 4)
        let unliked = try await client.setLiked(false, comment: Self.id(1))
        #expect(!unliked.isLiked)
        try await client.report(Self.id(1), reportID: Self.id(2), category: 4, note: "spam")
        try await client.delete(Self.id(1))
        let sent = session.requests
        #expect(sent.map(\.httpMethod) == ["POST", "PUT", "DELETE", "POST", "DELETE"])
        #expect(sent[0].value(forHTTPHeaderField: "Idempotency-Key") == Self.id(1).uuidString.lowercased())
        let sentBody = try #require(sent[0].httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: sentBody) as? [String: Any])
        #expect(body["host"] as? String == "nytimes.com")
        #expect(body["parent_id"] as? String == Self.id(9).uuidString.lowercased())
        #expect(body["reply_to"] as? String == Self.account(2))
        #expect(body["body"] as? String == "hello")
        #expect(sent[4].url?.path == "/v1/comments/\(Self.id(1).uuidString.lowercased())")
        // No write used the read session.
        #expect(Stub.requests.isEmpty)
    }

    @Test func aSignedOutOrOfflineWriteSaysSo() async {
        let session = Session()
        session.answer = { _ in throw MessagesError.notSignedIn }
        let client = CommentsClient(session: session, readProtocols: [Stub.self])
        await #expect(throws: CommentsError.notSignedIn) { try await client.delete(Self.id(1)) }
        session.answer = { _ in throw MessagesError.offline }
        await #expect(throws: CommentsError.offline) { try await client.delete(Self.id(1)) }
        session.answer = { _ in (429, Self.json(["error": "rate_limited", "retry_after_s": 240])) }
        await #expect(throws: CommentsError.limited(seconds: 240)) {
            _ = try await client.post(id: Self.id(1), host: "nytimes.com", parent: nil, replyTo: nil, body: "x")
        }
    }

    @Test func aCommentIdIsAUUIDv7() {
        let id = CommentsClient.makeID(now: Date(timeIntervalSince1970: 1_796_385_600))
        let text = id.uuidString.lowercased()
        #expect(text[text.index(text.startIndex, offsetBy: 14)] == "7")
        #expect(text.hasPrefix("01a2"))
    }

    // MARK: Friends first (section 5)

    @Test func theLookupAsksForEightCommentsOfEightAuthorsMatchOrNot() throws {
        let host = "nytimes.com"
        let entries = CommentsWire.index(Self.index(host: host, authors: Array(1...12) + [1, 2, 3]))
        var random = SystemRandomNumberGenerator()
        let friend = try #require(CommentFriends.tag(host: host, accountID: Self.account(5)))
        for tags in [Set<UInt32>(), [friend], Set(entries.map(\.tag))] {
            let ids = try #require(CommentFriends.lookup(index: entries, friendTags: tags, using: &random))
            #expect(ids.count == 8)
            let picked = Set(entries.filter { ids.contains($0.id) }.map(\.tag))
            #expect(picked.count == 8)
            if tags.count == 1 { #expect(picked.contains(friend)) }
        }
        // A friend's newest comment is the one asked for.
        let first = try #require(CommentFriends.tag(host: host, accountID: Self.account(1)))
        let ids = try #require(CommentFriends.lookup(index: entries, friendTags: [first], using: &random))
        #expect(ids.contains(Self.id(1_000)))
        #expect(!ids.contains(Self.id(1_012)))
    }

    @Test func belowEightAuthorsThereIsNoLookup() {
        let entries = CommentsWire.index(Self.index(host: "nytimes.com", authors: [1, 2, 3, 4, 5, 6, 7, 7, 7, 1]))
        var random = SystemRandomNumberGenerator()
        #expect(CommentFriends.lookup(index: entries, friendTags: Set(entries.map(\.tag)), using: &random) == nil)
    }

    @Test func theFirstPageAlwaysLooksUpAndOnlyFriendsJoin() async throws {
        let host = "nytimes.com"
        let index = Self.index(host: host, authors: Array(1...10))
        let friend = Self.account(4)
        Stub.reset { path, body in
            switch path {
            case "/v1/comments/read":
                return (200, Self.json([
                    "mode": "open", "comments": [Self.comment(1, author: Self.account(20)), Self.comment(2, author: Self.account(21))],
                    "index": body["cursor"] == nil ? index : "", "next": "n1",
                ]))
            case "/v1/comments/get":
                // The server answers every live comment asked for: a friend's and strangers'.
                let ids = body["ids"] as? [String] ?? []
                return (200, Self.json(["comments": ids.map { id in
                    let n = Int(id.suffix(12), radix: 16)!
                    var comment = Self.comment(n, author: Self.account(n - 999), at: 1_796_000_000_000)
                    comment["id"] = id
                    return comment
                }]))
            default:
                return (404, Self.json(["error": "not_found"]))
            }
        }
        for viewer in [SiteCommentsViewer(), SiteCommentsViewer(accountID: Self.account(99), friends: [friend])] {
            Stub.reset(Stub.answer)
            let (feed, _) = feed(viewer: viewer)
            let page = try await feed.page(host: host, cursor: nil)
            let gets = Stub.requests.filter { $0.path == "/v1/comments/get" }
            #expect(gets.count == 1)
            #expect((gets[0].body["ids"] as? [String])?.count == 8)
            #expect(Set(gets[0].body["ids"] as? [String] ?? []).count == 8)
            #expect(page.next == "n1")
            if viewer.friends.isEmpty {
                #expect(page.items.count == 2)
            } else {
                // The friend's older comment joined the first batch; no filler did.
                #expect(page.items.count == 3)
                #expect(page.items.contains { $0.comment.authorID == friend })
            }
            // A later page never looks up.
            _ = try await feed.page(host: host, cursor: "n1")
            #expect(Stub.requests.filter { $0.path == "/v1/comments/get" }.count == 1)
        }
    }

    @Test func aThreadWithFewAuthorsGetsNoLookup() async throws {
        let index = Self.index(host: "nytimes.com", authors: [1, 2, 3])
        Stub.reset { _, _ in (200, Self.json(["mode": "open", "comments": [], "index": index])) }
        let (feed, _) = feed(viewer: SiteCommentsViewer(accountID: Self.account(99), friends: [Self.account(1)]))
        _ = try await feed.page(host: "nytimes.com", cursor: nil)
        #expect(Stub.requests.map(\.path) == ["/v1/comments/read"])
    }

    @Test func friendsRiseBlockedGoAndOwnAndLikedAreMarked() async throws {
        let me = Self.account(99)
        Stub.reset { _, _ in
            (200, Self.json([
                "mode": "read_only", "index": "",
                "comments": [
                    Self.comment(1, author: Self.account(1)), Self.comment(2, author: Self.account(2)),
                    Self.comment(3, author: me), Self.comment(600, author: Self.account(4)),
                ],
            ]))
        }
        let (feed, likes) = feed(viewer: SiteCommentsViewer(accountID: me, friends: [Self.account(4)], blocked: [Self.account(2)]))
        await likes.set(true, comment: Self.id(1), account: me)
        let page = try await feed.page(host: "nytimes.com", cursor: nil)
        #expect(page.isReadOnly)
        // The friend's comment of 10 hours ago is first; the blocked account's is gone.
        #expect(page.items.map(\.comment.id) == [Self.id(600), Self.id(1), Self.id(3)])
        #expect(page.items[1].isLiked && !page.items[1].isOwn)
        #expect(page.items[2].isOwn && !page.items[2].isLiked)
    }

    @Test(arguments: [("opted_out", CommentsMode.optedOut), ("off", .off), ("global_off", .globalOff)])
    func anOffThreadAnswersItsModeAlone(mode: String, expected: CommentsMode) async {
        Stub.reset { _, _ in (200, Self.json(["mode": mode])) }
        let (feed, _) = feed()
        await #expect(throws: CommentsError.off(expected)) { _ = try await feed.page(host: "nytimes.com", cursor: nil) }
        #expect(Stub.requests.count == 1)
    }

    // MARK: The hearts this phone filled

    @Test func likesAreKeptForOneAccountAndErased() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plain-comments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let likes = CommentLikes(directory: directory)
        await likes.set(true, comment: Self.id(1), account: "a")
        await likes.set(true, comment: Self.id(2), account: "a")
        await likes.set(false, comment: Self.id(2), account: "a")
        // The app names the folder late: what was liked in memory is written then.
        let late = CommentLikes(directory: nil)
        await late.set(true, comment: Self.id(9), account: "z")
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("plain-comments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: other) }
        await late.use(directory: other)
        #expect(await CommentLikes(directory: other).liked(for: "z") == [Self.id(9)])
        // A new instance reads the file.
        #expect(await CommentLikes(directory: directory).liked(for: "a") == [Self.id(1)])
        // Another account, or none: erased, on disk too.
        #expect(await CommentLikes(directory: directory).liked(for: "b").isEmpty)
        #expect(await CommentLikes(directory: directory).liked(for: "a").isEmpty)
        await likes.set(true, comment: Self.id(3), account: "a")
        #expect(await likes.liked(for: nil).isEmpty)
        await likes.set(true, comment: Self.id(3), account: "a")
        await likes.erase()
        #expect(await CommentLikes(directory: directory).liked(for: "a").isEmpty)
    }

    // MARK: Hearts follow the account (FE-136)

    /// `GET /v1/comments/liked` goes signed in, names no host, and pages with `cursor`.
    @Test func theLikedListGoesSignedInAndPages() async throws {
        Stub.reset { _, _ in (500, Data()) }
        let session = Session()
        session.answer = { request in
            let more = request.url?.query == nil
            let page: [String: Any] = more
                ? ["liked": [Self.id(2).uuidString.lowercased(), "not-an-id"], "next": "abc"]
                : ["liked": [Self.id(1).uuidString.lowercased()]]
            return (200, Self.json(page))
        }
        let client = CommentsClient(session: session, readProtocols: [Stub.self])
        let first = try await client.liked(cursor: nil)
        #expect(first.ids == [Self.id(2)] && first.next == "abc")
        let second = try await client.liked(cursor: "abc")
        #expect(second.ids == [Self.id(1)] && second.next == nil)
        let sent = session.requests
        #expect(sent.map(\.httpMethod) == ["GET", "GET"])
        #expect(sent.allSatisfy { $0.url?.path == "/v1/comments/liked" && $0.httpBody == nil })
        #expect(sent[1].url?.query == "cursor=abc")
        #expect(Stub.requests.isEmpty)
    }

    /// A new phone or a reinstall fills the account's hearts from the server; the old phone-only
    /// list is replaced, newest like kept last.
    @Test func aRefreshReplacesThePhonesHeartsWithTheAccounts() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("plain-comments-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let likes = CommentLikes(directory: directory)
        await likes.set(true, comment: Self.id(9), account: "a")
        #expect(await likes.isStale(for: "a", interval: 3600))
        let pages: [String?: ([UUID], String?)] = [nil: ([Self.id(3), Self.id(2)], "p2"), "p2": ([Self.id(1)], nil)]
        #expect(await likes.refresh(account: "a") { cursor in pages[cursor] ?? ([], nil) })
        #expect(await likes.liked(for: "a") == [Self.id(1), Self.id(2), Self.id(3)])
        #expect(await CommentLikes(directory: directory).liked(for: "a") == [Self.id(1), Self.id(2), Self.id(3)])
        #expect(await !likes.isStale(for: "a", interval: 3600))
        #expect(await likes.isStale(for: "b", interval: 3600))
    }

    /// A tap answered while the pages came is kept as answered; a failed refresh changes nothing;
    /// a sign-out while the pages came keeps nothing.
    @Test func aRefreshNeverLosesATapAnsweredMeanwhile() async {
        let likes = CommentLikes(directory: nil)
        await likes.set(true, comment: Self.id(5), account: "a")
        // The pages predate both taps: they hold 5 and 6, not 7.
        #expect(await likes.refresh(account: "a") { _ in
            await likes.set(true, comment: Self.id(7), account: "a")
            await likes.set(false, comment: Self.id(6), account: "a")
            return ([Self.id(6), Self.id(5)], nil)
        })
        #expect(await likes.liked(for: "a") == [Self.id(5), Self.id(7)])
        struct Offline: Error {}
        #expect(await !likes.refresh(account: "a") { _ in throw Offline() })
        #expect(await likes.liked(for: "a") == [Self.id(5), Self.id(7)])
        #expect(await !likes.refresh(account: "a") { _ in
            await likes.erase()
            return ([Self.id(1)], nil)
        })
        #expect(await likes.liked(for: "a").isEmpty)
    }

    // MARK: Site claims

    /// The pinned comment comes first and once, the first page says what the owner can do, and
    /// every read says this build shows the hidden list.
    @Test func thePinnedCommentLeadsItsPageOnce() async throws {
        let pinned = Self.comment(3, author: Self.account(3))
        let page = Self.json([
            "mode": "open", "comments": [Self.comment(1, author: Self.account(1)), pinned], "index": "",
            "site_tools": true, "claimed": true, "hidden_count": 2, "pinned": pinned,
        ])
        Stub.reset { _, _ in (200, page) }
        let (feed, _) = feed()
        let answer = try await feed.page(host: "nytimes.com", cursor: nil)
        #expect(answer.items.map(\.comment.id) == [Self.id(3), Self.id(1)])
        #expect(answer.items.map(\.isPinned) == [true, false])
        #expect(answer.hasSiteTools && answer.isClaimed && answer.hiddenCount == 2)
        #expect(Stub.requests.first?.body["site_tools"] as? Bool == true)
    }

    /// The answer of the server released with 1.0, recorded from its own code for a read that
    /// sends `site_tools`: the thread as before, and no word of claims.
    @Test func aServerWithoutClaimsReadsAsBefore() async throws {
        let recorded = #"{"comments":[{"id":"01a240ed-6b18-7c84-8d80-45d29c36c6fb","author":"#
            + #"{"account_id":"2e993c80-b6fa-4d5b-a4e9-a494d0f65a10","handle":"ana"},"body":"First comment","#
            + #""created_at":1796385631000,"like_count":0,"reply_count":1,"state":"visible","mentions":[]}],"#
            + #""index":"","mentions":true,"mode":"open"}"#
        Stub.reset { _, _ in (200, Data(recorded.utf8)) }
        let (feed, _) = feed()
        let page = try await feed.page(host: "nytimes.com", cursor: nil)
        #expect(page.items.map(\.comment.body) == ["First comment"] && page.items[0].comment.replyCount == 1)
        #expect(page.mentionsOn && !page.isReadOnly && page.next == nil)
        #expect(!page.hasSiteTools && !page.isClaimed && page.hiddenCount == 0 && !page.items[0].isPinned)
    }

    /// The hidden list: a hidden comment by itself, hidden replies under the comment they answer.
    @Test func hiddenRepliesComeUnderTheirComment() async throws {
        var root = Self.comment(1, author: Self.account(1)), first = Self.comment(2, author: Self.account(2)), second = first
        let parent = Self.comment(5, author: Self.account(5))
        root["hidden"] = true
        first["hidden"] = true
        second["hidden"] = true
        second["id"] = Self.id(4).uuidString.lowercased()
        let page = Self.json(["entries": [["comment": root], ["comment": first, "parent": parent], ["comment": second, "parent": parent]], "next": "n"])
        Stub.reset { _, _ in (200, page) }
        let session = Session()
        let (feed, _) = feed(session: session)
        let answer = try await feed.hidden(host: "nytimes.com", cursor: nil)
        #expect(answer.roots.map(\.comment.id) == [Self.id(1), Self.id(5)])
        #expect(answer.roots.map(\.comment.isHidden) == [true, false])
        #expect(answer.replies[Self.id(5)]?.map(\.comment.id) == [Self.id(2), Self.id(4)])
        #expect(answer.next == "n")
        // A read, so with no account.
        #expect(session.requests.isEmpty && Stub.requests.map(\.path) == ["/v1/comments/hidden"])
    }

    @Test func anOwnersActAnswersTheCount() async throws {
        let session = Session()
        session.answer = { _ in (200, Data(#"{"hidden_count":4}"#.utf8)) }
        let (feed, _) = feed(session: session)
        #expect(try await feed.setOwnerAct(.hide, true, comment: Self.id(1)) == 4)
        #expect(try await feed.setOwnerAct(.pin, false, comment: Self.id(1)) == 4)
        let id = Self.id(1).uuidString.lowercased()
        #expect(session.requests.map { "\($0.httpMethod ?? "") \($0.url!.path)" }
            == ["PUT /v1/comments/\(id)/hide", "DELETE /v1/comments/\(id)/pin"])
    }
}

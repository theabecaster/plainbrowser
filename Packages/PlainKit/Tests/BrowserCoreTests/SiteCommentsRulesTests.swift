@testable import BrowserCore
import Foundation
import Testing

/// Site Comments' pure rules (docs/research/site-comments.md, sections 4, 5, 7 and 9), against the
/// fixtures the server's Go tests read too (docs/messages-fixtures/comment-*.json).
@Suite struct SiteCommentsRulesTests {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private static func fixture<T: Decodable>(_ name: String) throws -> T {
        let data = try Data(contentsOf: repo.appendingPathComponent("docs/messages-fixtures/\(name)"))
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct HostVector: Decodable {
        let url: String
        let key: String?
    }

    @Test func hostKeysMatchTheSharedVectors() throws {
        let vectors: [HostVector] = try Self.fixture("comment-hosts.json")
        #expect(vectors.count >= 17)
        for vector in vectors {
            #expect(CommentHost.key(for: URL(string: vector.url)) == vector.key, "\(vector.url)")
            // A key is a fixed point: the server refuses anything the steps would change.
            if let key = vector.key { #expect(CommentHost.isKey(key), "\(key)") }
        }
    }

    private struct IDNAVector: Decodable {
        let host: String
        let ascii: String?
        let key: String?
    }

    /// The pinned host mapping (docs/messages-api.md §16a): the same vectors the server's
    /// `TestHostIDNAFixture` reads, so a host typed in Unicode lands in one thread on both sides.
    @Test func unicodeHostsMapAsTheServerDoes() throws {
        let vectors: [IDNAVector] = try Self.fixture("comment-host-idna.json")
        #expect(vectors.count >= 60)
        for vector in vectors {
            let name = vector.host.unicodeScalars.map { $0.isASCII ? String($0) : "\\u{\(String($0.value, radix: 16))}" }.joined()
            #expect(CommentHost.ascii(forHost: vector.host) == vector.ascii, "\(name)")
            #expect(CommentHost.key(forHost: vector.host) == vector.key, "\(name)")
            // Through a link's URL too, wherever Foundation makes one of the text.
            if let url = URL(string: "https://\(vector.host)/") { #expect(CommentHost.key(for: url) == vector.key, "url \(name)") }
            if let key = vector.key { #expect(CommentHost.isKey(key), "\(key)") }
        }
    }

    /// The legacy rule's round trip: encoding a label's Unicode form gives the label back
    /// (RFC 3492's own sample among them).
    @Test(arguments: ["bcher-kva", "fa-hia", "nxasmm1c", "kz9a", "a-wbb", "58d", "80ak6aa92e", "ls8h", "ihqwcrb4cv8a8dqg056pqjye"])
    func punycodeRoundTrips(label: String) throws {
        let unicode = try #require(Punycode.decode(label[...]))
        #expect(Punycode.encode(unicode) == label)
    }

    /// Old-style `xn--` labels have a key, as on the server, but no browser mapping; invalid
    /// Punycode has neither, in any label of a name. Keys are always the ASCII form.
    @Test(arguments: [
        ("xn--kz9a.com", "xn--kz9a.com"),
        ("xn--oce.com", "xn--oce.com"),
        ("xn--a-8pc64b.com", "xn--a-8pc64b.com"),
        ("news.xn--kz9a.com", "news.xn--kz9a.com"),
        ("xn--kz9a.xn--abc-.com", nil),
        ("xn--bcher-kva-.de", nil),
        ("xn---.com", nil),
        ("xn--1-.com", nil),
    ] as [(String, String?)])
    func oldStyleLabels(host: String, key: String?) {
        #expect(CommentHost.key(forHost: host) == key, "\(host)")
        #expect(CommentHost.ascii(forHost: host) == nil, "\(host): no browser loads it")
        #expect(CommentHost.key(for: URL(string: "https://\(host)/")) == key, "url \(host)")
    }

    @Test func aPrivateTabHasNoKey() {
        #expect(CommentHost.key(for: URL(string: "https://nytimes.com/"), isPrivate: true) == nil)
        #expect(CommentHost.key(for: nil) == nil)
    }

    @Test func aHostOver253BytesHasNoKey() {
        let label = String(repeating: "a", count: 60)
        let long = Array(repeating: label, count: 4).joined(separator: ".") + ".example.com"
        #expect(long.utf8.count > 253)
        #expect(CommentHost.key(forHost: long) == nil)
        #expect(CommentHost.key(forHost: label + ".example.com") == label + ".example.com")
    }

    /// A `%` anywhere in a host: no key, never decoded (audit, 2026-12-08), as the server's
    /// `TestPercentHostRefused`.
    @Test(arguments: [
        "exa%2emple.com", "exa%2Emple.com", "%65xample.com", "example.com%00.evil.com", "example.com%00", "%",
        "exa%mple.com", "example.com%", "b%C3%BCcher.de", "[fe80::1%25en0]", "fe80::1%en0", "exa\u{FF05}mple.com",
    ])
    func aHostWithAPercentHasNoKey(_ host: String) {
        #expect(CommentHost.key(forHost: host) == nil)
        #expect(!CommentHost.isKey(host))
        if host.contains("%") { #expect(CommentHost.ascii(forHost: host) == nil) }
        for scheme in ["https", "http"] {
            if let url = URL(string: "\(scheme)://\(host)/x") { #expect(CommentHost.key(for: url) == nil, "\(url)") }
        }
    }

    /// The Swift list is generated from the file the server reads: they never drift apart.
    @Test func theTopLevelDomainListIsTheServers() throws {
        let file = Self.repo.appendingPathComponent("server/internal/handles/tlds-alpha-by-domain.txt")
        let names = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            .filter { !$0.hasPrefix("#") }.map { $0.lowercased() }
        #expect(names.count > 1_000)
        for name in names {
            #expect(CommentHost.key(forHost: "example.\(name)") != nil || CommentHost.privateNames.contains(name), "\(name)")
        }
        #expect(CommentHost.topLevelDomainCount == names.count)
    }

    private struct LinkVector: Decodable {
        struct Link: Decodable {
            let start: Int
            let length: Int
            let url: String
        }
        let text: String
        let links: [Link]
    }

    @Test func linksMatchTheSharedVectors() throws {
        let vectors: [LinkVector] = try Self.fixture("comment-links.json")
        #expect(vectors.count >= 15)
        for vector in vectors {
            let found = CommentLinks.links(in: vector.text)
            #expect(found.count == vector.links.count, "\(vector.text)")
            for (link, expected) in zip(found, vector.links) {
                let start = vector.text.utf16.distance(from: vector.text.utf16.startIndex, to: link.range.lowerBound)
                let length = vector.text.utf16.distance(from: link.range.lowerBound, to: link.range.upperBound)
                #expect(start == expected.start, "\(vector.text)")
                #expect(length == expected.length, "\(vector.text)")
                #expect(link.address == expected.url, "\(vector.text)")
            }
        }
    }

    @Test func aLinkShowsItsHostAndTheStartOfItsPath() throws {
        let link = try #require(CommentLinks.links(in: "https://www.nytimes.com/2026/12/04/technology/browsers.html?x=1").first)
        #expect(CommentLinks.shown(link) == "nytimes.com/2026/12/04/technology/b…")
        let bare = try #require(CommentLinks.links(in: "www.example.com/").first)
        #expect(CommentLinks.shown(bare) == "example.com")
        let idn = try #require(CommentLinks.links(in: "https://bücher.de/katalog").first)
        #expect(CommentLinks.shown(idn) == "xn--bcher-kva.de/katalog")
    }

    // MARK: Ranking (section 5)

    private struct Item {
        let id: UUID
        let created: Date
        var likes = 0
        var isFriend = false
    }

    private func ordered(_ items: [Item]) -> [UUID] {
        CommentRank.ordered(items, id: \.id, created: \.created, likes: \.likes, isFriend: \.isFriend).map(\.id)
    }

    @Test func aFriendsCommentOf20HoursAgoRanksAboveAStrangersOfNow() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let friend = Item(id: UUID(), created: now.addingTimeInterval(-20 * 3600), isFriend: true)
        let stranger = Item(id: UUID(), created: now)
        #expect(ordered([stranger, friend]) == [friend.id, stranger.id])
        let older = Item(id: UUID(), created: now.addingTimeInterval(-25 * 3600), isFriend: true)
        #expect(ordered([older, stranger]) == [stranger.id, older.id])
    }

    @Test func likesShiftSixHoursPerDoublingCappedAtTwoDays() {
        let created = Date(timeIntervalSinceReferenceDate: 0)
        #expect(CommentRank.rank(created: created, likes: 0, isFriend: false) == 0)
        #expect(CommentRank.rank(created: created, likes: 1, isFriend: false) == 6 * 3600)
        #expect(CommentRank.rank(created: created, likes: 3, isFriend: false) == 12 * 3600)
        #expect(CommentRank.rank(created: created, likes: 255, isFriend: false) == 48 * 3600)
        #expect(CommentRank.rank(created: created, likes: 1_000_000, isFriend: false) == 48 * 3600)
        #expect(CommentRank.rank(created: created, likes: 1_000_000, isFriend: true) == 72 * 3600)
    }

    @Test func tiesGoById() {
        let created = Date(timeIntervalSinceReferenceDate: 0)
        let a = Item(id: UUID(uuidString: "00000000-0000-7000-8000-000000000001")!, created: created)
        let b = Item(id: UUID(uuidString: "00000000-0000-7000-8000-000000000002")!, created: created)
        #expect(ordered([b, a]) == [a.id, b.id])
    }

    // MARK: The card's address (section 9)

    @Test func aCommentsAddressCarriesHostAndIdInTheFragment() throws {
        let id = try #require(UUID(uuidString: "0190A1B2-C3D4-7E5F-8A9B-0C1D2E3F4A5B"))
        let url = try #require(SiteCommentLink.url(host: "cooking.nytimes.com", comment: id))
        #expect(url.absoluteString == "https://plainbrowser.com/c#cooking.nytimes.com/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b")
        let target = try #require(SiteCommentLink.target(of: url))
        #expect(target.host == "cooking.nytimes.com")
        #expect(target.comment == id)
        #expect(SiteCommentLink.url(host: "www.nytimes.com", comment: id) == nil)
    }

    @Test(arguments: [
        "https://plainbrowser.com/c",
        "https://plainbrowser.com/c#nytimes.com",
        "https://plainbrowser.com/c#nytimes.com/not-an-id",
        "https://plainbrowser.com/c#www.nytimes.com/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b",
        "https://plainbrowser.com/c#192.168.1.1/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b",
        "https://plainbrowser.com/c#nytimes.com/0190A1B2-C3D4-7E5F-8A9B-0C1D2E3F4A5B",
        "https://plainbrowser.com/c#nytimes.com/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b/x",
        "https://plainbrowser.com/c?x=1#nytimes.com/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b",
        "https://plainbrowser.com/d#nytimes.com/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b",
        "https://example.com/c#nytimes.com/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b",
        "http://plainbrowser.com/c#nytimes.com/0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b",
    ])
    func anythingElseIsAnOrdinaryLink(_ address: String) throws {
        #expect(SiteCommentLink.target(of: try #require(URL(string: address))) == nil)
    }

    // MARK: The page sheet's row (section 8)

    @Test func theRowShowsOnALoadedPageOrReaderWithAKey() {
        var state = ChromeState()
        state.hasPage = true
        state.condition = .loaded
        #expect(ControlRules(state).siteComments(hostKey: "nytimes.com"))
        #expect(!ControlRules(state).siteComments(hostKey: nil))
        state.condition = .loading
        #expect(!ControlRules(state).siteComments(hostKey: "nytimes.com"))
        state.isReaderOpen = true
        #expect(ControlRules(state).siteComments(hostKey: "nytimes.com"))
        state.isReaderOpen = false
        state.condition = .failed
        #expect(!ControlRules(state).siteComments(hostKey: "nytimes.com"))
        state.condition = .loaded
        state.isPrivate = true
        #expect(!ControlRules(state).siteComments(hostKey: "nytimes.com"))
        state.isPrivate = false
        state.hasPage = false
        #expect(!ControlRules(state).siteComments(hostKey: "nytimes.com"))
    }

    // MARK: The pill's glyph (owner, 2026-12-07, build 2612070846)

    static func commentablePage() -> ChromeState {
        var state = ChromeState()
        state.hasTab = true
        state.hasPage = true
        state.condition = .loaded
        state.offersMessages = true
        state.hasCommentThread = true
        return state
    }

    @Test func thePillShowsSiteCommentsOnEveryPageWithAThread() {
        #expect(ControlRules(Self.commentablePage()).pillComments)
        var loading = Self.commentablePage()
        loading.condition = .loading
        #expect(ControlRules(loading).pillComments, "a navigation keeps it: never gone and back")
        var reader = Self.commentablePage()
        reader.isReaderOpen = true
        #expect(ControlRules(reader).pillComments, "the article's site has its thread")
        var top = Self.commentablePage()
        top.usesTopBar = true
        #expect(ControlRules(top).pillComments)
    }

    @Test func thePillHasNoSiteCommentsWhereThereIsNoThread() {
        var start = Self.commentablePage()
        start.hasPage = false
        #expect(!ControlRules(start).pillComments, "the start screen: no page to comment on")
        var noKey = Self.commentablePage()
        noKey.hasCommentThread = false
        #expect(!ControlRules(noKey).pillComments, "a file, about:, a local host: no thread")
        var priv = Self.commentablePage()
        priv.isPrivate = true
        #expect(!ControlRules(priv).pillComments, "private tabs have no Site Comments")
        var failed = Self.commentablePage()
        failed.condition = .failed
        #expect(!ControlRules(failed).pillComments)
        var crashed = Self.commentablePage()
        crashed.condition = .crashed
        #expect(!ControlRules(crashed).pillComments)
        var editing = Self.commentablePage()
        editing.isEditing = true
        #expect(!ControlRules(editing).pillComments, "the field takes the pill")
        var picking = Self.commentablePage()
        picking.isHidingItems = true
        #expect(!ControlRules(picking).pillComments, "the bar stands aside for Hide Items")
        var unwired = Self.commentablePage()
        unwired.offersMessages = false
        #expect(!ControlRules(unwired).pillComments, "Site Comments rides on Messages")
    }
}

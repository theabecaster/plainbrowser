import BrowserCore
@testable import Chat
import Foundation
import Testing

@Suite struct ChatRoomDecodingTests {
    private func room(_ json: String, site: String = "example.com") throws -> ChatSiteRoom {
        try ChatWire.siteRoom(from: Data(json.utf8), requestedSite: site)
    }

    @Test func fullRoomReadsEveryField() throws {
        let hashB = String(repeating: "b", count: 64)
        let json = ChatJSON.room(
            siteThread: ChatJSON.summary(id: "siteThrd01", kind: "site", title: nil),
            threads: [ChatJSON.summary(id: "pageThrd01"), ChatJSON.summary(id: "pageThrd02", title: "Other")],
            hashes: [#"{"h":"\#(ChatJSON.hashA)","id":"pageThrd01"}"#, #"{"h":"\#(hashB)","id":"pageThrd03"}"#]
        )
        let room = try room(json)
        #expect(room.site == "example.com")
        #expect(room.state == .open)
        #expect(room.siteThread == ChatThreadSummary(
            id: "siteThrd01", kind: .site, site: "example.com", title: nil, displayURL: "example.com/a",
            lastMessageAt: Date(timeIntervalSince1970: 1_700_000_000), messageCount: 3, posterCount: 2
        ))
        #expect(room.threads.map(\.id) == ["pageThrd01", "pageThrd02"])
        #expect(room.pageHashes == [ChatJSON.hashA: "pageThrd01", hashB: "pageThrd03"])
        #expect(room.threadID(forURLHash: hashB.uppercased()) == "pageThrd03")
        #expect(room.hasThreads)
    }

    @Test func emptySiteIsOpenWithNothing() throws {
        let room = try room(ChatJSON.emptyRoom)
        #expect(room == ChatSiteRoom(site: "example.com", state: .open))
        #expect(!room.hasThreads)
        // siteThread is optional: missing equals null.
        #expect(try self.room(#"{"site":"example.com","state":"open","threads":[],"pageHashes":[]}"#) == room)
    }

    @Test func unknownFieldsAreIgnored() throws {
        let json = #"{"site":"example.com","state":"open","future":{"x":[1,2]},"siteThread":null,"threads":[\#(ChatJSON.summary().dropLast()),"extra":true}],"pageHashes":[],"v":2}"#
        #expect(try room(json).threads.count == 1)
    }

    @Test func blockedRoomIsEmpty() throws {
        #expect(try room(#"{"site":"example.com","state":"blocked","siteThread":null,"threads":[],"pageHashes":[]}"#)
            == ChatSiteRoom(site: "example.com", state: .blocked))
    }

    /// An unknown state is a newer server's vocabulary, not corruption: the safe fallback.
    @Test func unknownRoomStateReadsAsBlocked() throws {
        let json = #"{"site":"example.com","state":"paused","siteThread":null,"threads":[\#(ChatJSON.summary())],"pageHashes":[]}"#
        #expect(try room(json) == ChatSiteRoom(site: "example.com", state: .blocked))
    }

    /// Review round 2: corrupt known data is refused whole, never quietly trimmed into an empty or
    /// another site's room.
    @Test(arguments: [
        // Required fields and lists missing.
        #"{"state":"open","siteThread":null,"threads":[],"pageHashes":[]}"#,
        #"{"site":"example.com","siteThread":null,"threads":[],"pageHashes":[]}"#,
        #"{"site":"example.com","state":"open","siteThread":null,"pageHashes":[]}"#,
        #"{"site":"example.com","state":"open","siteThread":null,"threads":[]}"#,
        // Another site, or a thread of another site or kind.
        ChatJSON.room(site: "other.com"),
        ChatJSON.room(threads: [ChatJSON.summary(site: "other.com")]),
        ChatJSON.room(siteThread: ChatJSON.summary(id: "siteThrd01", kind: "site", site: "other.com")),
        ChatJSON.room(threads: [ChatJSON.summary(kind: "site")]),
        ChatJSON.room(siteThread: ChatJSON.summary(kind: "page")),
        ChatJSON.room(threads: [ChatJSON.summary(kind: "dm")]),
        // Corrupt members.
        ChatJSON.room(threads: [ChatJSON.summary(id: "../../x/y1")]),
        ChatJSON.room(threads: [ChatJSON.summary(id: "short")]),
        ChatJSON.room(threads: [#"{"id":"noCount001","kind":"page","site":"example.com","lastMessageAt":1}"#]),
        ChatJSON.room(threads: [ChatJSON.summary(messageCount: -1)]),
        ChatJSON.room(threads: [ChatJSON.summary(lastMessageAt: -1)]),
        ChatJSON.room(threads: [ChatJSON.summary(lastMessageAt: Int.max)]),
        ChatJSON.room(threads: ["42"]),
        ChatJSON.room(threads: ["null"]),
        ChatJSON.room(threads: [ChatJSON.summary(id: "sameThrd01"), ChatJSON.summary(id: "sameThrd01")]),
        // Corrupt or conflicting hashes.
        ChatJSON.room(hashes: [#"{"h":"\#(ChatJSON.hashA.uppercased())","id":"firstThrd1"}"#]),
        ChatJSON.room(hashes: [#"{"h":"\#(String(repeating: "g", count: 64))","id":"notHexThr1"}"#]),
        ChatJSON.room(hashes: [#"{"h":"abc","id":"shortHash1"}"#]),
        ChatJSON.room(hashes: [#"{"h":"\#(ChatJSON.hashA)","id":"bad/id/123"}"#]),
        ChatJSON.room(hashes: [#"{"h":"\#(ChatJSON.hashA)"}"#]),
        ChatJSON.room(hashes: [#"{"h":"\#(ChatJSON.hashA)","id":"firstThrd1"}"#, #"{"h":"\#(ChatJSON.hashA)","id":"secndThrd1"}"#]),
        // A blocked room with content.
        #"{"site":"example.com","state":"blocked","siteThread":null,"threads":[\#(ChatJSON.summary())],"pageHashes":[]}"#,
        // Not a room.
        "", "null", "[]", "<html>", #"{"site":"example.com","state":7,"threads":[],"pageHashes":[]}"#,
        #"{"site":"example.com","state":"open","threads":{},"pageHashes":[]}"#,
    ])
    func corruptRoomsAreRefused(json: String) {
        #expect(throws: ChatError.badResponse) { try room(json) }
    }

    @Test func aRepeatedHashForTheSameThreadIsFine() throws {
        let entry = #"{"h":"\#(ChatJSON.hashA)","id":"firstThrd1"}"#
        #expect(try room(ChatJSON.room(hashes: [entry, entry])).pageHashes == [ChatJSON.hashA: "firstThrd1"])
    }

    @Test func roomsPastTheContractsCapsAreRefused() throws {
        let threads = (0..<51).map { ChatJSON.summary(id: String(format: "thread%04d", $0)) }
        #expect(throws: ChatError.badResponse) { try room(ChatJSON.room(threads: threads)) }
        #expect(try room(ChatJSON.room(threads: Array(threads.dropLast()))).threads.count == 50)

        let hashes = (0..<2_001).map { #"{"h":"\#(String(format: "%064x", $0))","id":"thread0001"}"# }
        #expect(throws: ChatError.badResponse) { try room(ChatJSON.room(hashes: hashes)) }
        #expect(try room(ChatJSON.room(hashes: Array(hashes.dropLast()))).pageHashes.count == 2_000)
    }

    @Test func oddButValidValuesSurvive() throws {
        let title = #"Café \"quoted\" 😀 <b>&amp;</b>"#
        let json = ChatJSON.room(threads: [
            #"{"id":"oddThrd001","kind":"page","site":"example.com","title":"\#(title)","displayUrl":null,"lastMessageAt":0,"messageCount":0,"posterCount":9007199254740991}"#,
        ])
        let thread = try #require(try room(json).threads.first)
        #expect(thread.title == "Café \"quoted\" 😀 <b>&amp;</b>")
        #expect(thread.lastMessageAt == Date(timeIntervalSince1970: 0))
        #expect(thread.posterCount == 9_007_199_254_740_991)
    }
}

@Suite struct ChatThreadDecodingTests {
    private func page(_ json: String, id: String = "abcDEF0123", before: Int? = nil, limit: Int = 50) throws -> ChatThreadPage {
        try ChatWire.threadPage(from: Data(json.utf8), id: id, before: before, limit: limit)
    }

    @Test func fullPageReadsEveryField() throws {
        let json = ChatJSON.page(
            messages: [ChatJSON.message(seq: 4), ChatJSON.message(seq: 5, body: "re", replyTo: 4, hidden: true)], firstSeq: 4
        )
        let page = try page(json)
        #expect(page.thread.id == "abcDEF0123")
        #expect(page.thread.state == .live)
        #expect(page.thread.createdAt == Date(timeIntervalSince1970: 1_690_000_000))
        #expect(page.hasMore)
        #expect(page.messages == [
            ChatMessage(seq: 4, author: ChatAuthor(id: "u1", handle: "maya"), body: "hello", createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            ChatMessage(
                seq: 5, author: ChatAuthor(id: "u1", handle: "maya"), body: "re", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                replyTo: 4, isHidden: true
            ),
        ])
    }

    /// Unknown states are a newer server's: the safe fallback, `.locked`.
    @Test(arguments: [("live", ChatThread.State.live), ("locked", .locked), ("removed", .removed), ("archived", .locked), ("", .locked)])
    func threadStates(raw: String, state: ChatThread.State) throws {
        #expect(try page(ChatJSON.page(thread: ChatJSON.thread(state: raw))).thread.state == state)
    }

    @Test func anotherThreadIsRefused() {
        #expect(throws: ChatError.badResponse) { try page(ChatJSON.page(), id: "otherThrd1") }
    }

    @Test func deletedMessagesKeepNeitherBodyNorAuthor() throws {
        let messages = [
            #"{"seq":1,"author":null,"body":"from a gone account","createdAt":1,"deleted":false,"hidden":false}"#,
            #"{"seq":2,"author":{"id":"u1","handle":"maya"},"body":"leaked text","createdAt":1,"deleted":true,"hidden":false}"#,
            #"{"seq":3,"body":null,"createdAt":1,"deleted":true,"hidden":false}"#,
        ]
        let page = try page(ChatJSON.page(messages: messages))
        #expect(page.messages.map(\.author) == [nil, nil, nil])
        #expect(page.messages.map(\.body) == ["from a gone account", nil, nil])
        #expect(page.messages.map(\.isDeleted) == [false, true, true])
    }

    /// The contract: a page is one run of adjacent seqs (tombstones keep their row).
    @Test(arguments: [[1, 4, 9], [3, 1, 2], [1, 2, 2], [1, 3, 2], [2, 1], [1, 3]])
    func pagesThatAreNotOneRunAreRefused(seqs: [Int]) {
        let json = ChatJSON.page(messages: seqs.map { ChatJSON.message(seq: $0) })
        #expect(throws: ChatError.badResponse) { try page(json) }
    }

    @Test func hasMoreMustMatchTheRun() throws {
        let fromOne = [1, 2, 3].map { ChatJSON.message(seq: $0) }
        let fromFive = [5, 6].map { ChatJSON.message(seq: $0) }
        #expect(try !page(ChatJSON.page(messages: fromOne)).hasMore)
        #expect(try page(ChatJSON.page(messages: fromFive, firstSeq: 5)).hasMore)
        #expect(throws: ChatError.badResponse) { try page(ChatJSON.page(messages: fromOne, hasMore: true)) }
        #expect(throws: ChatError.badResponse) { try page(ChatJSON.page(messages: fromFive, hasMore: false)) }
        #expect(throws: ChatError.badResponse) { try page(ChatJSON.page(messages: [], hasMore: true)) }
    }

    /// Review round 2: no wire value reaches a trapping operation. Each of these once could, or
    /// would with a careless range: they must all be refused, never crash.
    @Test(arguments: [
        #"{"seq":0,"body":"x","createdAt":1,"replyTo":1,"deleted":false,"hidden":false}"#,
        #"{"seq":-1,"body":"x","createdAt":1,"replyTo":5,"deleted":false,"hidden":false}"#,
        #"{"seq":-9223372036854775808,"body":"x","createdAt":1,"replyTo":1,"deleted":false,"hidden":false}"#,
        #"{"seq":9223372036854775807,"body":"x","createdAt":1,"replyTo":1,"deleted":false,"hidden":false}"#,
        #"{"seq":9007199254740992,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":1,"replyTo":2,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":1,"replyTo":3,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":1,"replyTo":0,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":1,"replyTo":-9223372036854775808,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":-1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":9223372036854775807,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":-9223372036854775808,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":1e30,"deleted":false,"hidden":false}"#,
        #"{"seq":"2","body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":1,"hidden":false}"#,
        #"{"seq":2.5,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":null,"createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":" \n  ","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"author":{"id":"u1"},"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        "true", "{}",
    ])
    func corruptMessagesRefuseThePageWithoutTrapping(bad: String) {
        let json = ChatJSON.page(messages: [ChatJSON.message(seq: 1), bad])
        #expect(throws: ChatError.badResponse) { try page(json) }
    }

    @Test(arguments: [0, -1, Int.min, Int.max])
    func absurdBeforeAndThreadNumbersNeverTrap(value: Int) throws {
        let thread = #"{"id":"abcDEF0123","kind":"page","site":"example.com","title":null,"displayUrl":null,"lastMessageAt":1,"messageCount":\#(value),"posterCount":1,"state":"live","listed":true,"createdAt":1}"#
        let json = ChatJSON.page(messages: [], thread: thread, hasMore: false)
        if value >= 0 {
            #expect(try page(json).thread.summary.messageCount == value)
        } else {
            #expect(throws: ChatError.badResponse) { try page(json) }
        }
        _ = try? page(ChatJSON.page(), before: value)
        _ = try? page(ChatJSON.page(), limit: value)
        let here = #"{"thread":\#(ChatJSON.thread()),"messages":[],"hasMore":false,"here":\#(value)}"#
        if value >= 0 { #expect(try page(here).here == value) } else { #expect(throws: ChatError.badResponse) { try page(here) } }
    }

    @Test func pageIsCheckedAgainstWhatWasAsked() throws {
        let three = ChatJSON.page(messages: [5, 6, 7].map { ChatJSON.message(seq: $0) }, firstSeq: 5)
        #expect(throws: ChatError.badResponse) { try page(three, limit: 2) }
        #expect(throws: ChatError.badResponse) { try page(three, before: 7) }
        #expect(try page(three, before: 8, limit: 3).messages.count == 3)
        let fiftyOne = ChatJSON.page(messages: (1...51).map { ChatJSON.message(seq: $0) })
        #expect(throws: ChatError.badResponse) { try page(fiftyOne, limit: 500) }
    }

    @Test func bodiesFollowTheContractsRule() throws {
        let longest = String(repeating: "😀", count: 500)
        #expect(try page(ChatJSON.page(messages: [ChatJSON.message(seq: 1, body: longest)])).messages.first?.body == longest)
        // Surrounding white space doesn't count; the body is kept as sent.
        let padded = "  " + String(repeating: "a", count: 500) + "\\n"
        #expect(try page(ChatJSON.page(messages: [ChatJSON.message(seq: 1, body: padded)])).messages.count == 1)
        let tooLong = String(repeating: "a", count: 501)
        #expect(throws: ChatError.badResponse) { try page(ChatJSON.page(messages: [ChatJSON.message(seq: 1, body: tooLong)])) }
    }

    @Test(arguments: [
        "", "{}", "[]",
        #"{"messages":[],"hasMore":false,"here":0}"#,
        #"{"thread":\#(ChatJSON.thread()),"hasMore":false,"here":0}"#,
        #"{"thread":\#(ChatJSON.thread()),"messages":[],"here":0}"#,
        #"{"thread":\#(ChatJSON.thread()),"messages":[],"hasMore":false}"#,
        #"{"thread":\#(ChatJSON.thread(kind: "dm")),"messages":[],"hasMore":false,"here":0}"#,
        #"{"thread":\#(ChatJSON.thread(id: "nope")),"messages":[],"hasMore":false,"here":0}"#,
        #"{"thread":{"id":"abcDEF0123"},"messages":[],"hasMore":false,"here":0}"#,
    ])
    func unreadablePagesAreBadResponses(json: String) {
        #expect(throws: ChatError.badResponse) { try page(json) }
    }
}

@Suite struct ChatFrameDecodingTests {
    private func frame(_ json: String) -> ChatWire.Frame {
        ChatWire.frame(from: json)
    }

    @Test func everyFrameType() {
        #expect(frame(ChatJSON.messageFrame(seq: 7, body: "hi")) == .event(.message(ChatMessage(
            seq: 7, author: ChatAuthor(id: "u1", handle: "maya"), body: "hi", createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))))
        #expect(frame(#"{"type":"deleted","seq":3}"#) == .event(.deleted(seq: 3)))
        #expect(frame(#"{"type":"hidden","seq":3,"hidden":true}"#) == .event(.hidden(seq: 3, isHidden: true)))
        #expect(frame(#"{"type":"here","count":4}"#) == .event(.here(count: 4)))
        #expect(frame(#"{"type":"state","state":"locked"}"#) == .event(.state(.locked)))
        #expect(frame(#"{"type":"state","state":"removed"}"#) == .event(.state(.removed)))
        #expect(frame(#"{"type":"state","state":"live"}"#) == .event(.state(.live)))
        #expect(frame(#"{"type":"resync"}"#) == .event(.resync))
        // A newer state is the safe fallback.
        #expect(frame(#"{"type":"state","state":"frozen"}"#) == .event(.state(.locked)))
    }

    @Test func extraFieldsAreIgnored() {
        #expect(frame(#"{"type":"deleted","seq":3,"by":"mod","v":2}"#) == .event(.deleted(seq: 3)))
    }

    @Test(arguments: [#"{"type":"typing","who":"maya"}"#, #"{"type":"MESSAGE","message":{}}"#, #"{"type":"presence"}"#])
    func unknownTypesAreSkipped(json: String) {
        #expect(frame(json) == .unknown)
    }

    @Test(arguments: [
        #"{"seq":3}"#, #"{"type":7}"#,
        #"{"type":"message"}"#, #"{"type":"message","message":{"seq":1}}"#, #"{"type":"message","message":null}"#,
        #"{"type":"message","message":\#(ChatJSON.message(seq: 1, body: String(repeating: "a", count: 501)))}"#,
        #"{"type":"message","message":{"seq":0,"body":"x","createdAt":1,"replyTo":1,"deleted":false,"hidden":false}}"#,
        #"{"type":"message","message":{"seq":-1,"body":"x","createdAt":1,"replyTo":1,"deleted":false,"hidden":false}}"#,
        #"{"type":"message","message":{"seq":-9223372036854775808,"body":"x","createdAt":1,"replyTo":2,"deleted":false,"hidden":false}}"#,
        #"{"type":"message","message":{"seq":9223372036854775807,"body":"x","createdAt":1,"replyTo":2,"deleted":false,"hidden":false}}"#,
        #"{"type":"message","message":{"seq":5,"body":"x","createdAt":9223372036854775807,"deleted":false,"hidden":false}}"#,
        #"{"type":"deleted"}"#, #"{"type":"deleted","seq":0}"#, #"{"type":"deleted","seq":-1}"#,
        #"{"type":"deleted","seq":-9223372036854775808}"#, #"{"type":"deleted","seq":9223372036854775807}"#,
        #"{"type":"deleted","seq":"3"}"#, #"{"type":"hidden","seq":3}"#, #"{"type":"hidden","seq":0,"hidden":true}"#,
        #"{"type":"here"}"#, #"{"type":"here","count":-1}"#, #"{"type":"here","count":-9223372036854775808}"#,
        #"{"type":"state"}"#, #"{"type":"state","state":1}"#,
        "", "null", "[]", "not json", #"{"type":"message","#, "\u{0}",
    ])
    func malformedFramesAreReportedWithoutTrapping(json: String) {
        #expect(frame(json) == .malformed)
    }

    @Test func deletedMessageFrameKeepsNoAuthor() {
        let json = #"{"type":"message","message":{"seq":4,"author":{"id":"u1","handle":"maya"},"body":"x","createdAt":1,"deleted":true,"hidden":false}}"#
        guard case .event(.message(let message)) = frame(json) else {
            Issue.record("not a message")
            return
        }
        #expect(message.author == nil)
        #expect(message.body == nil)
    }

    @Test func errorBodies() {
        #expect(ChatWire.errorCode(from: Data(#"{"error":{"code":"rate_limited","message":"slow down"}}"#.utf8)) == "rate_limited")
        #expect(ChatWire.errorCode(from: Data(#"{"error":"rate_limited"}"#.utf8)) == nil)
        #expect(ChatWire.errorCode(from: Data()) == nil)
    }

    @Test(arguments: [
        ("abcDEF0123", true), ("0000000000", true), ("abcDEF012", false), ("abcDEF01234", false),
        ("abc-EF0123", false), ("abcDEF012é", false), ("../../x/y1", false), ("", false),
    ])
    func threadIDs(id: String, valid: Bool) {
        #expect(ChatWire.isThreadID(id) == valid)
    }
}

/// Review round 2: the contract's site grammar, `^[a-z0-9-]{1,63}(\.[a-z0-9-]{1,63}){1,10}$`,
/// at most 253 characters.
@Suite struct ChatSiteGrammarTests {
    @Test(arguments: [
        "example.com", "nytimes.com", "alice.github.io", "alice.substack.com", "xn--caf-dma.fr", "a.b", "1-2.3",
        String(repeating: "a", count: 63) + ".com",
        Array(repeating: "a", count: 11).joined(separator: "."),
        Array(repeating: String(repeating: "a", count: 63), count: 3).joined(separator: ".") + "." + String(repeating: "b", count: 61), // 253
    ])
    func sitesTheContractAllows(site: String) {
        #expect(ChatWire.isSite(site), "\(site)")
    }

    @Test(arguments: [
        "", "com", "localhost", ".example.com", "example.com.", "example..com", "Example.com", "EXAMPLE.COM",
        "github.com/owner/repo", "youtube.com/@channel", "example.com:8080", "https://example.com", "exa mple.com",
        "example.com?x", "example.com#a", "café.fr", "example_site.com", "example.com\n", "例え.jp", "a.b%2Fc",
        String(repeating: "a", count: 64) + ".com",
        Array(repeating: "a", count: 12).joined(separator: "."),
        Array(repeating: String(repeating: "a", count: 63), count: 3).joined(separator: ".") + "." + String(repeating: "b", count: 62), // 254
    ])
    func sitesTheContractRefuses(site: String) {
        #expect(!ChatWire.isSite(site), "\(site)")
    }
}

/// Review round 2: the body rule the write path shares (BrowserCore `ChatText`).
@Suite struct ChatTextTests {
    @Test func trimsUnicodeWhiteSpaceOnly() {
        #expect(ChatText.trimmed("  hi there \n") == "hi there")
        #expect(ChatText.trimmed("\u{2003}\u{00A0}\u{3000}hi\u{2028}\u{0085}") == "hi")
        // Not White_Space: zero-width space and the BOM stay.
        #expect(ChatText.trimmed("\u{200B}hi\u{FEFF}") == "\u{200B}hi\u{FEFF}")
        #expect(ChatText.trimmed(" \t\n ") == "")
        #expect(ChatText.trimmed("") == "")
    }

    @Test func countsScalarsNotCharacters() {
        // One character, four scalars (a family emoji), and one character, two scalars (é as e +
        // combining accent).
        #expect(ChatText.length("👨‍👩‍👧") == 5)
        #expect(ChatText.length("e\u{301}") == 2)
        #expect(ChatText.length(" 😀 ") == 1)
    }

    @Test func boundaries() {
        #expect(!ChatText.isAllowedBody(""))
        #expect(!ChatText.isAllowedBody("   "))
        #expect(ChatText.isAllowedBody("a"))
        #expect(ChatText.isAllowedBody(String(repeating: "a", count: 500)))
        #expect(!ChatText.isAllowedBody(String(repeating: "a", count: 501)))
        #expect(ChatText.isAllowedBody(" " + String(repeating: "a", count: 500) + " "))
        // 499 e + combining accent pairs: 998 scalars though only 499 characters.
        #expect(!ChatText.isAllowedBody(String(repeating: "e\u{301}", count: 250) + "a"))
        #expect(ChatText.isAllowedBody(String(repeating: "e\u{301}", count: 250)))
    }
}

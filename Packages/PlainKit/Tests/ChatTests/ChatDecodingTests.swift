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
        let json = #"""
        {"site":"example.com","state":"open",
         "siteThread":\#(ChatJSON.summary(id: "siteThrd01", kind: "site", title: nil)),
         "threads":[\#(ChatJSON.summary(id: "pageThrd01")),\#(ChatJSON.summary(id: "pageThrd02", title: "Other"))],
         "pageHashes":[{"h":"\#(ChatJSON.hashA)","id":"pageThrd01"},{"h":"\#(hashB)","id":"pageThrd03"}]}
        """#
        let room = try room(json)
        #expect(room.site == "example.com")
        #expect(room.state == .open)
        #expect(room.siteThread == ChatThreadSummary(
            id: "siteThrd01", kind: .site, site: "example.com", title: nil, displayURL: "example.com/a",
            lastMessageAt: Date(timeIntervalSince1970: 1_700_000_000), messageCount: 3, posterCount: 2
        ))
        #expect(room.threads.map(\.id) == ["pageThrd01", "pageThrd02"])
        #expect(room.threads[1].title == "Other")
        #expect(room.pageHashes == [ChatJSON.hashA: "pageThrd01", hashB: "pageThrd03"])
        #expect(room.threadID(forURLHash: hashB.uppercased()) == "pageThrd03")
        #expect(room.threadID(forURLHash: String(repeating: "c", count: 64)) == nil)
        #expect(room.hasThreads)
    }

    @Test func emptySiteIsOpenWithNothing() throws {
        let room = try room(ChatJSON.emptyRoom)
        #expect(room == ChatSiteRoom(site: "example.com", state: .open))
        #expect(!room.hasThreads)
    }

    @Test func missingOptionalsAndListsReadAsEmpty() throws {
        // Only the state: no site (the requested one is kept), no thread, no lists.
        let room = try room(#"{"state":"open"}"#, site: "alice.github.io")
        #expect(room == ChatSiteRoom(site: "alice.github.io", state: .open))
    }

    @Test func unknownFieldsAreIgnored() throws {
        let json = #"{"site":"example.com","state":"open","future":{"x":[1,2]},"threads":[\#(ChatJSON.summary().dropLast()),"extra":true}],"pageHashes":[]}"#
        #expect(try room(json).threads.count == 1)
    }

    @Test func blockedRoomIsAlwaysEmpty() throws {
        // Even when a server sends threads with it.
        let json = #"{"site":"example.com","state":"blocked","siteThread":\#(ChatJSON.summary(kind: "site")),"threads":[\#(ChatJSON.summary())],"pageHashes":[{"h":"\#(ChatJSON.hashA)","id":"abcDEF0123"}]}"#
        #expect(try room(json) == ChatSiteRoom(site: "example.com", state: .blocked))
    }

    @Test func unknownRoomStateReadsAsBlocked() throws {
        let json = #"{"site":"example.com","state":"paused","threads":[\#(ChatJSON.summary())]}"#
        #expect(try room(json) == ChatSiteRoom(site: "example.com", state: .blocked))
    }

    @Test func badThreadsAreDroppedAndTheRestKept() throws {
        let threads = [
            ChatJSON.summary(id: "goodThrd01"),
            ChatJSON.summary(id: "dmThread01", kind: "dm"),                   // unknown kind
            ChatJSON.summary(id: "../../x/y1"),                               // not an id
            ChatJSON.summary(id: "short"),                                    // not an id
            #"{"id":"noCount001","kind":"page","site":"example.com","lastMessageAt":1}"#, // missing counts
            #"{"id":"badType001","kind":"page","site":"example.com","lastMessageAt":"soon","messageCount":1,"posterCount":1}"#,
            "42", "null", #""text""#,
            ChatJSON.summary(id: "goodThrd02"),
        ]
        let json = #"{"site":"example.com","state":"open","siteThread":\#(ChatJSON.summary(kind: "dm")),"threads":[\#(threads.joined(separator: ","))]}"#
        let room = try room(json)
        #expect(room.threads.map(\.id) == ["goodThrd01", "goodThrd02"])
        #expect(room.siteThread == nil)
    }

    @Test func pageHashesAreCheckedAndLowercased() throws {
        let entries = [
            #"{"h":"\#(ChatJSON.hashA.uppercased())","id":"firstThrd1"}"#,
            #"{"h":"\#(ChatJSON.hashA)","id":"secndThrd1"}"#,                  // repeat: first wins
            #"{"h":"\#(String(repeating: "g", count: 64))","id":"notHexThr1"}"#, // not hex
            #"{"h":"abc","id":"shortHash1"}"#,
            #"{"h":"\#(String(repeating: "d", count: 64))","id":"bad/id/123"}"#,
            #"{"h":"\#(String(repeating: "e", count: 64))"}"#,
            "[]",
        ]
        let json = #"{"state":"open","pageHashes":[\#(entries.joined(separator: ","))]}"#
        #expect(try room(json).pageHashes == [ChatJSON.hashA: "firstThrd1"])
    }

    @Test(arguments: [
        "", "null", "[]", "<html>", #"{"site":"example.com"}"#, #"{"state":7}"#,
        #"{"state":"open","threads":{}}"#, #"{"state":"open","pageHashes":"x"}"#,
    ])
    func unreadableRoomsAreBadResponses(json: String) {
        #expect(throws: ChatError.badResponse) { try room(json) }
    }

    @Test func oddButValidValuesSurvive() throws {
        let title = #"Café \"quoted\" 😀 <b>&amp;</b>"#
        let json = #"{"state":"open","threads":[{"id":"oddThrd001","kind":"page","site":"example.com","title":"\#(title)","displayUrl":null,"lastMessageAt":0,"messageCount":-4,"posterCount":9007199254740991}]}"#
        let thread = try #require(try room(json).threads.first)
        #expect(thread.title == "Café \"quoted\" 😀 <b>&amp;</b>")
        #expect(thread.displayURL == nil)
        #expect(thread.lastMessageAt == Date(timeIntervalSince1970: 0))
        #expect(thread.messageCount == 0)
        #expect(thread.posterCount == 9_007_199_254_740_991)
    }
}

@Suite struct ChatThreadDecodingTests {
    private func page(_ json: String) throws -> ChatThreadPage {
        try ChatWire.threadPage(from: Data(json.utf8))
    }

    @Test func fullPageReadsEveryField() throws {
        let json = ChatJSON.page(
            messages: [ChatJSON.message(seq: 4), ChatJSON.message(seq: 5, body: "re", replyTo: 4, hidden: true)], hasMore: true
        )
        let page = try page(json)
        #expect(page.thread.id == "abcDEF0123")
        #expect(page.thread.state == .live)
        #expect(page.thread.isListed)
        #expect(page.thread.createdAt == Date(timeIntervalSince1970: 1_690_000_000))
        #expect(page.thread.summary.displayURL == nil)
        #expect(page.hasMore)
        #expect(page.here == 0)
        #expect(page.messages == [
            ChatMessage(seq: 4, author: ChatAuthor(id: "u1", handle: "maya"), body: "hello", createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            ChatMessage(
                seq: 5, author: ChatAuthor(id: "u1", handle: "maya"), body: "re", createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                replyTo: 4, isHidden: true
            ),
        ])
    }

    @Test(arguments: [("live", ChatThread.State.live), ("locked", .locked), ("removed", .removed), ("archived", .locked), ("", .locked)])
    func threadStates(raw: String, state: ChatThread.State) throws {
        #expect(try page(ChatJSON.page(thread: ChatJSON.thread(state: raw))).thread.state == state)
    }

    @Test func messagesAreSortedAndEachSeqKeptOnce() throws {
        let json = ChatJSON.page(messages: [3, 1, 2, 3, 1].map { ChatJSON.message(seq: $0, body: "m\($0)") })
        #expect(try page(json).messages.map(\.seq) == [1, 2, 3])
    }

    @Test func deletedMessagesHaveNoBodyAndGoneAccountsNoAuthor() throws {
        let messages = [
            #"{"seq":1,"author":null,"body":"from a gone account","createdAt":1,"deleted":false,"hidden":false}"#,
            #"{"seq":2,"author":{"id":"u1","handle":"maya"},"body":"leaked text","createdAt":1,"deleted":true,"hidden":false}"#,
            #"{"seq":3,"author":{"id":"u1"},"body":"author unreadable","createdAt":1,"deleted":false,"hidden":false}"#,
            #"{"seq":4,"body":null,"createdAt":1,"deleted":true,"hidden":false}"#,
        ]
        let page = try page(ChatJSON.page(messages: messages))
        #expect(page.messages.map(\.author) == [nil, ChatAuthor(id: "u1", handle: "maya"), nil, nil])
        #expect(page.messages.map(\.body) == ["from a gone account", nil, "author unreadable", nil])
        #expect(page.messages.map(\.isDeleted) == [false, true, false, true])
    }

    @Test func badMessagesAreDroppedAndTheRestKept() throws {
        let messages = [
            ChatJSON.message(seq: 1),
            #"{"seq":0,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,   // seq starts at 1
            #"{"seq":-3,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
            #"{"seq":"2","body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
            #"{"seq":2,"body":"x","createdAt":1,"hidden":false}"#,                   // no deleted
            #"{"seq":2.5,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
            "true", "{}",
            ChatJSON.message(seq: 9),
        ]
        #expect(try page(ChatJSON.page(messages: messages)).messages.map(\.seq) == [1, 9])
    }

    @Test func nonsenseRepliesAreTopLevel() throws {
        let messages = [ChatJSON.message(seq: 2, replyTo: 2), ChatJSON.message(seq: 3, replyTo: 0), ChatJSON.message(seq: 4, replyTo: 2)]
        #expect(try page(ChatJSON.page(messages: messages)).messages.map(\.replyTo) == [nil, nil, 2])
    }

    @Test func hereIsZeroWhenMissingOrNegative() throws {
        let missing = #"{"thread":\#(ChatJSON.thread()),"messages":[],"hasMore":false}"#
        #expect(try page(missing).here == 0)
        let negative = #"{"thread":\#(ChatJSON.thread()),"messages":[],"hasMore":false,"here":-2}"#
        #expect(try page(negative).here == 0)
        let three = #"{"thread":\#(ChatJSON.thread()),"messages":[],"hasMore":false,"here":3}"#
        #expect(try page(three).here == 3)
    }

    @Test(arguments: [
        "", "{}", "[]",
        #"{"messages":[],"hasMore":false}"#,                                                  // no thread
        #"{"thread":\#(ChatJSON.thread()),"hasMore":false}"#,                                 // no messages
        #"{"thread":\#(ChatJSON.thread()),"messages":[]}"#,                                   // no hasMore
        #"{"thread":\#(ChatJSON.thread(kind: "dm")),"messages":[],"hasMore":false}"#,         // unknown kind
        #"{"thread":\#(ChatJSON.thread(id: "nope")),"messages":[],"hasMore":false}"#,         // not an id
        #"{"thread":{"id":"abcDEF0123"},"messages":[],"hasMore":false}"#,
    ])
    func unreadablePagesAreBadResponses(json: String) {
        #expect(throws: ChatError.badResponse) { try page(json) }
    }
}

@Suite struct ChatFrameDecodingTests {
    private func event(_ json: String) -> ChatLiveEvent? {
        ChatWire.liveEvent(from: json)
    }

    @Test func everyFrameType() {
        #expect(event(ChatJSON.messageFrame(seq: 7, body: "hi")) == .message(ChatMessage(
            seq: 7, author: ChatAuthor(id: "u1", handle: "maya"), body: "hi", createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )))
        #expect(event(#"{"type":"deleted","seq":3}"#) == .deleted(seq: 3))
        #expect(event(#"{"type":"hidden","seq":3,"hidden":true}"#) == .hidden(seq: 3, isHidden: true))
        #expect(event(#"{"type":"hidden","seq":3,"hidden":false}"#) == .hidden(seq: 3, isHidden: false))
        #expect(event(#"{"type":"here","count":4}"#) == .here(count: 4))
        #expect(event(#"{"type":"state","state":"locked"}"#) == .state(.locked))
        #expect(event(#"{"type":"state","state":"removed"}"#) == .state(.removed))
        #expect(event(#"{"type":"state","state":"live"}"#) == .state(.live))
        #expect(event(#"{"type":"resync"}"#) == .resync)
    }

    @Test func unknownThreadStateInAFrameIsLocked() {
        #expect(event(#"{"type":"state","state":"frozen"}"#) == .state(.locked))
    }

    @Test func extraFieldsAreIgnored() {
        #expect(event(#"{"type":"deleted","seq":3,"by":"mod","v":2}"#) == .deleted(seq: 3))
        // A field of another type's shape, mistyped, doesn't spoil the frame.
        #expect(event(#"{"type":"here","count":2,"seq":"x","message":5}"#) == .here(count: 2))
    }

    @Test(arguments: [
        #"{"type":"typing","who":"maya"}"#,            // unknown type
        #"{"type":"MESSAGE","message":{}}"#,
        #"{"seq":3}"#,                                 // no type
        #"{"type":7}"#,
        #"{"type":"message"}"#,                        // no message
        #"{"type":"message","message":{"seq":1}}"#,    // unreadable message
        #"{"type":"message","message":null}"#,
        #"{"type":"deleted"}"#,
        #"{"type":"deleted","seq":0}"#,
        #"{"type":"deleted","seq":"3"}"#,
        #"{"type":"hidden","seq":3}"#,
        #"{"type":"here"}"#,
        #"{"type":"state"}"#,
        #"{"type":"state","state":1}"#,
        "", "null", "[]", "not json", #"{"type":"message","#, "\u{0}",
    ])
    func framesToSkip(json: String) {
        #expect(event(json) == nil)
    }

    @Test func negativeHereCountsAreZero() {
        #expect(event(#"{"type":"here","count":-1}"#) == .here(count: 0))
    }

    @Test func errorBodies() {
        #expect(ChatWire.errorCode(from: Data(#"{"error":{"code":"rate_limited","message":"slow down"}}"#.utf8)) == "rate_limited")
        #expect(ChatWire.errorCode(from: Data(#"{"error":"rate_limited"}"#.utf8)) == nil)
        #expect(ChatWire.errorCode(from: Data("<html>502</html>".utf8)) == nil)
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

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
        let room = try room(#"{"state":"open"}"#, site: "alice.github.io")
        #expect(room == ChatSiteRoom(site: "alice.github.io", state: .open))
    }

    @Test func unknownFieldsAreIgnored() throws {
        let json = #"{"site":"example.com","state":"open","future":{"x":[1,2]},"threads":[\#(ChatJSON.summary().dropLast()),"extra":true}],"pageHashes":[]}"#
        #expect(try room(json).threads.count == 1)
    }

    @Test func blockedRoomIsAlwaysEmpty() throws {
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
            ChatJSON.summary(id: "dmThread01", kind: "dm"),
            ChatJSON.summary(id: "../../x/y1"),
            ChatJSON.summary(id: "short"),
            #"{"id":"noCount001","kind":"page","site":"example.com","lastMessageAt":1}"#,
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
            #"{"h":"\#(ChatJSON.hashA)","id":"secndThrd1"}"#,
            #"{"h":"\#(String(repeating: "g", count: 64))","id":"notHexThr1"}"#,
            #"{"h":"abc","id":"shortHash1"}"#,
            #"{"h":"\#(String(repeating: "d", count: 64))","id":"bad/id/123"}"#,
            #"{"h":"\#(String(repeating: "e", count: 64))"}"#,
            "[]",
        ]
        let json = #"{"state":"open","pageHashes":[\#(entries.joined(separator: ","))]}"#
        #expect(try room(json).pageHashes == [ChatJSON.hashA: "firstThrd1"])
    }

    /// Review finding 9: the contract's caps hold, so a room's memory is bounded.
    @Test func roomsPastTheContractsCapsAreRefused() throws {
        let threads = (0..<51).map { ChatJSON.summary(id: String(format: "thread%04d", $0)) }
        #expect(throws: ChatError.badResponse) {
            try room(#"{"state":"open","threads":[\#(threads.joined(separator: ","))]}"#)
        }
        #expect(try room(#"{"state":"open","threads":[\#(threads.dropLast().joined(separator: ","))]}"#).threads.count == 50)

        let hashes = (0..<2_001).map { #"{"h":"\#(String(format: "%064x", $0))","id":"thread0001"}"# }
        #expect(throws: ChatError.badResponse) {
            try room(#"{"state":"open","pageHashes":[\#(hashes.joined(separator: ","))]}"#)
        }
        #expect(try room(#"{"state":"open","pageHashes":[\#(hashes.dropLast().joined(separator: ","))]}"#).pageHashes.count == 2_000)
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
    private func page(_ json: String, before: Int? = nil, limit: Int = 50) throws -> ChatThreadPage {
        try ChatWire.threadPage(from: Data(json.utf8), before: before, limit: limit)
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

    /// Review finding 10: a deleted message keeps neither its text nor who wrote it, whatever
    /// the server sent.
    @Test func deletedMessagesKeepNeitherBodyNorAuthor() throws {
        let messages = [
            #"{"seq":1,"author":null,"body":"from a gone account","createdAt":1,"deleted":false,"hidden":false}"#,
            #"{"seq":2,"author":{"id":"u1","handle":"maya"},"body":"leaked text","createdAt":1,"deleted":true,"hidden":false}"#,
            #"{"seq":3,"author":{"id":"u1"},"body":"author unreadable","createdAt":1,"deleted":false,"hidden":false}"#,
            #"{"seq":4,"body":null,"createdAt":1,"deleted":true,"hidden":false}"#,
        ]
        let page = try page(ChatJSON.page(messages: messages))
        #expect(page.messages.map(\.author) == [nil, nil, nil, nil])
        #expect(page.messages.map(\.body) == ["from a gone account", nil, "author unreadable", nil])
        #expect(page.messages.map(\.isDeleted) == [false, true, false, true])
    }

    /// Review finding 6: a page with a hole, a repeat or an order the contract doesn't allow is
    /// refused, never repaired.
    @Test(arguments: [
        [3, 1, 2], [1, 2, 2], [1, 3, 2], [2, 1],
    ])
    func outOfOrderOrRepeatedSeqsAreRefused(seqs: [Int]) {
        let json = ChatJSON.page(messages: seqs.map { ChatJSON.message(seq: $0) })
        #expect(throws: ChatError.badResponse) { try page(json) }
    }

    @Test(arguments: [
        #"{"seq":0,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":-3,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":9007199254740992,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":"2","body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"x","createdAt":1,"hidden":false}"#,
        #"{"seq":2.5,"body":"x","createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":null,"createdAt":1,"deleted":false,"hidden":false}"#,
        #"{"seq":2,"body":"","createdAt":1,"deleted":false,"hidden":false}"#,
        "true", "{}",
    ])
    func oneUnreadableMessageRefusesThePage(bad: String) {
        let json = ChatJSON.page(messages: [ChatJSON.message(seq: 1), bad, ChatJSON.message(seq: 9)])
        #expect(throws: ChatError.badResponse) { try page(json) }
    }

    @Test func gapsBetweenMessagesAreFine() throws {
        // Seqs only rise; a page need not be contiguous (the server may page across removals).
        #expect(try page(ChatJSON.page(messages: [1, 4, 9].map { ChatJSON.message(seq: $0) })).messages.map(\.seq) == [1, 4, 9])
    }

    @Test func pageIsCheckedAgainstWhatWasAsked() throws {
        let three = ChatJSON.page(messages: [5, 6, 7].map { ChatJSON.message(seq: $0) })
        #expect(throws: ChatError.badResponse) { try page(three, limit: 2) }
        #expect(throws: ChatError.badResponse) { try page(three, before: 7) }
        #expect(try page(three, before: 8, limit: 3).messages.count == 3)
        let fiftyOne = ChatJSON.page(messages: (1...51).map { ChatJSON.message(seq: $0) })
        #expect(throws: ChatError.badResponse) { try page(fiftyOne, limit: 500) }
    }

    /// Review finding 9: the contract's 500-scalar body.
    @Test func bodiesPastFiveHundredScalarsAreRefused() throws {
        let longest = String(repeating: "😀", count: 500)
        #expect(try page(ChatJSON.page(messages: [ChatJSON.message(seq: 1, body: longest)])).messages.first?.body == longest)
        let tooLong = String(repeating: "a", count: 501)
        #expect(throws: ChatError.badResponse) { try page(ChatJSON.page(messages: [ChatJSON.message(seq: 1, body: tooLong)])) }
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
        #"{"messages":[],"hasMore":false}"#,
        #"{"thread":\#(ChatJSON.thread()),"hasMore":false}"#,
        #"{"thread":\#(ChatJSON.thread()),"messages":[]}"#,
        #"{"thread":\#(ChatJSON.thread(kind: "dm")),"messages":[],"hasMore":false}"#,
        #"{"thread":\#(ChatJSON.thread(id: "nope")),"messages":[],"hasMore":false}"#,
        #"{"thread":{"id":"abcDEF0123"},"messages":[],"hasMore":false}"#,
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
        #expect(frame(#"{"type":"hidden","seq":3,"hidden":false}"#) == .event(.hidden(seq: 3, isHidden: false)))
        #expect(frame(#"{"type":"here","count":4}"#) == .event(.here(count: 4)))
        #expect(frame(#"{"type":"state","state":"locked"}"#) == .event(.state(.locked)))
        #expect(frame(#"{"type":"state","state":"removed"}"#) == .event(.state(.removed)))
        #expect(frame(#"{"type":"state","state":"live"}"#) == .event(.state(.live)))
        #expect(frame(#"{"type":"resync"}"#) == .event(.resync))
    }

    @Test func unknownThreadStateInAFrameIsLocked() {
        #expect(frame(#"{"type":"state","state":"frozen"}"#) == .event(.state(.locked)))
    }

    @Test func extraFieldsAreIgnored() {
        #expect(frame(#"{"type":"deleted","seq":3,"by":"mod","v":2}"#) == .event(.deleted(seq: 3)))
        #expect(frame(#"{"type":"here","count":2,"seq":"x","message":5}"#) == .event(.here(count: 2)))
    }

    @Test(arguments: [#"{"type":"typing","who":"maya"}"#, #"{"type":"MESSAGE","message":{}}"#, #"{"type":"presence"}"#])
    func unknownTypesAreSkipped(json: String) {
        #expect(frame(json) == .unknown)
    }

    /// Review finding 6: a known frame that can't be read may hide a message or a moderation
    /// change, so it is not skipped like an unknown one.
    @Test(arguments: [
        #"{"seq":3}"#, #"{"type":7}"#,
        #"{"type":"message"}"#, #"{"type":"message","message":{"seq":1}}"#, #"{"type":"message","message":null}"#,
        #"{"type":"message","message":\#(ChatJSON.message(seq: 1, body: String(repeating: "a", count: 501)))}"#,
        #"{"type":"message","message":{"seq":9007199254740992,"body":"x","createdAt":1,"deleted":false,"hidden":false}}"#,
        #"{"type":"deleted"}"#, #"{"type":"deleted","seq":0}"#, #"{"type":"deleted","seq":"3"}"#,
        #"{"type":"hidden","seq":3}"#, #"{"type":"here"}"#, #"{"type":"state"}"#, #"{"type":"state","state":1}"#,
        "", "null", "[]", "not json", #"{"type":"message","#, "\u{0}",
    ])
    func malformedFramesAreReported(json: String) {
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

    @Test func negativeHereCountsAreZero() {
        #expect(frame(#"{"type":"here","count":-1}"#) == .event(.here(count: 0)))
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

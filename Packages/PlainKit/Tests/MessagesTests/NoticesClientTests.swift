import BrowserCore
import Foundation
@testable import Messages
import Testing

/// Another entry than the one asked about, on the wire.
private let otherEntry = #"{"id":"r2","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":false}"#
/// The entry asked about, with no appeal.
private let sameEntry = #"{"id":"r1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":false}"#
/// Acknowledgment answers naming an entry not asked for, and one entry twice.
private let strayAcknowledgments: [String] = [
    #"{"notices":["# + otherEntry + "]}",
    #"{"notices":["# + sameEntry + "," + sameEntry + "]}",
]
/// Answers about entry r1 that the contract never gives: by status, the body.
private let mismatchedAnswers: [(Int, String)] = [
    (200, "{\"notice\":" + otherEntry + "}"),
    (409, "{\"error\":\"changed\",\"message\":\"x\",\"notice\":" + otherEntry + "}"),
    (409, "{\"error\":\"moved\",\"message\":\"x\",\"notice\":" + otherEntry + "}"),
    (409, "{\"error\":\"appeal_exists\",\"message\":\"x\",\"notice\":" + otherEntry + "}"),
    (409, "{\"error\":\"appeal_closed\",\"message\":\"x\",\"notice\":" + otherEntry + "}"),
    (409, "{\"error\":\"appeal_exists\",\"message\":\"x\",\"notice\":" + sameEntry + "}"),
]

/// The Notices routes of docs/messages-api.md §12b through `NoticesClient`, against the fixture
/// server (`NoticesFixtureServer`), which keeps the contract's rules: revisions, the window that
/// starts at the acknowledgment, one appeal per decision, the 409s and a server without Notices.
@Suite struct NoticesClientTests {
    private static let now = Date(timeIntervalSince1970: 1_796_342_400)

    private static func removed(id: String = "r1", rev: Int = 1, at: Date = now) -> ModerationNotice {
        ModerationNotice(id: id, rev: rev, kind: .comment, phase: .removed, rule: 6, at: at, host: "example.com", text: "Buy now")
    }

    private static func server() -> (NoticesFixtureServer, NoticesClient) {
        let server = NoticesFixtureServer(now: { now })
        return (server, NoticesClient(transport: server, now: { now }))
    }

    // MARK: The wire

    @Test func decodesTheContractsNoticeWithEveryMember() throws {
        let json = """
        {"id":"0193A000-0000-7000-8000-000000000001","rev":3,"kind":"comment","phase":"removed","rule":6,"auto":false,
         "basis":null,"at":1796342400000,"changed_at":1796346000000,"host":"example.com","text":"the comment",
         "state":"active","restored":null,"current":true,"outcome":null,
         "appeal":{"state":"upheld","at":1796342500000,"answered_at":1796342600000,"answer":"context","note":"A note."},
         "can_appeal":false,"appeal_until":1804118400000,"seen":true,"toast":false,"claimed":false,"future_member":1}
        """
        let wire = try JSONDecoder().decode(NoticesWire.Notice.self, from: Data(json.utf8))
        let notice = NoticesWire.value(wire)
        #expect(notice.id == "0193a000-0000-7000-8000-000000000001")
        #expect(notice.rev == 3 && notice.kind == .comment && notice.phase == .removed && notice.rule == 6)
        #expect(notice.changedAt == Date(timeIntervalSince1970: 1_796_346_000))
        #expect(notice.appeal == .init(
            state: .upheld, at: Date(timeIntervalSince1970: 1_796_342_500), answeredAt: Date(timeIntervalSince1970: 1_796_342_600),
            answer: .context, note: "A note."
        ))
        #expect(notice.appealUntil == Date(timeIntervalSince1970: 1_804_118_400))
        #expect(notice.current && notice.seen && !notice.toast && !notice.canAppeal)
        #expect(notice.isUnderstood)
        #expect(notice.appealPhase == "removed")
    }

    /// Every nullable member of a notice and its nested appeal must be present on the wire: missing
    /// throws, while JSON `null` decodes as `nil` (review 130-2).
    @Test func everyNullableMemberMustBePresent() throws {
        let fullAppeal: [String: Any] = [
            "state": "upheld", "at": 1_796_342_500_000.0,
            "answered_at": 1_796_342_600_000.0, "answer": "context", "note": "A note.",
        ]
        let fullNotice: [String: Any] = [
            "id": "0193A000-0000-7000-8000-000000000001", "rev": 3, "kind": "comment", "phase": "removed",
            "rule": 6, "auto": false, "basis": "comments", "at": 1_796_342_400_000.0,
            "changed_at": 1_796_346_000_000.0, "host": "example.com", "text": "the comment",
            "state": "active", "restored": true, "current": true, "outcome": "acted", "appeal": fullAppeal,
            "can_appeal": false, "appeal_until": 1_804_118_400_000.0, "seen": true, "toast": false,
            "claimed": false,
        ]
        let noticeNullables = ["phase", "rule", "basis", "host", "text", "restored", "outcome", "appeal", "appeal_until"]
        for key in noticeNullables {
            var missing = fullNotice
            missing.removeValue(forKey: key)
            let data = try JSONSerialization.data(withJSONObject: missing)
            #expect(throws: DecodingError.self, "missing \(key)") {
                try JSONDecoder().decode(NoticesWire.Notice.self, from: data)
            }
        }
        let appealNullables = ["answered_at", "answer", "note"]
        for key in appealNullables {
            var appeal = fullAppeal
            appeal.removeValue(forKey: key)
            var object = fullNotice
            object["appeal"] = appeal
            let data = try JSONSerialization.data(withJSONObject: object)
            #expect(throws: DecodingError.self, "missing appeal.\(key)") {
                try JSONDecoder().decode(NoticesWire.Notice.self, from: data)
            }
        }
        var allNullNotice = fullNotice
        for key in noticeNullables { allNullNotice[key] = NSNull() }
        let decodedNotice = try JSONDecoder().decode(NoticesWire.Notice.self, from: JSONSerialization.data(withJSONObject: allNullNotice))
        #expect(decodedNotice.phase == nil && decodedNotice.rule == nil && decodedNotice.basis == nil)
        #expect(decodedNotice.host == nil && decodedNotice.text == nil && decodedNotice.restored == nil)
        #expect(decodedNotice.outcome == nil && decodedNotice.appeal == nil && decodedNotice.appeal_until == nil)

        var allNullAppeal = fullAppeal
        for key in appealNullables { allNullAppeal[key] = NSNull() }
        var withNullAppeal = fullNotice
        withNullAppeal["appeal"] = allNullAppeal
        let decodedAppeal = try JSONDecoder().decode(NoticesWire.Notice.self, from: JSONSerialization.data(withJSONObject: withNullAppeal))
        #expect(decodedAppeal.appeal != nil)
        #expect(decodedAppeal.appeal?.answered_at == nil && decodedAppeal.appeal?.answer == nil && decodedAppeal.appeal?.note == nil)
    }

    /// Encoding writes every nullable member as JSON `null` rather than omitting it (review 130-2).
    @Test func encodingWritesEveryMemberAsNull() throws {
        let notice = ModerationNotice(id: "n1", rev: 1, kind: .ban, at: Self.now)
        let data = try JSONEncoder().encode(NoticesWire.wire(notice))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["phase", "rule", "basis", "host", "text", "restored", "outcome", "appeal", "appeal_until"] {
            #expect(object[key] is NSNull, "expected \(key) to be encoded as null")
        }
        #expect(object["current"] as? Bool == true)
        let withAppeal = ModerationNotice(
            id: "n2", rev: 1, kind: .ban, at: Self.now, appeal: .init(state: .waiting, at: Self.now)
        )
        let appealData = try JSONEncoder().encode(NoticesWire.wire(withAppeal))
        let appealObject = try #require(try JSONSerialization.jsonObject(with: appealData) as? [String: Any])
        let appeal = try #require(appealObject["appeal"] as? [String: Any])
        for key in ["answered_at", "answer", "note"] {
            #expect(appeal[key] is NSNull, "expected appeal.\(key) to be encoded as null")
        }
    }

    @Test func unknownValuesAreKeptAndMarkTheEntryNotUnderstood() throws {
        for (member, value) in [("kind", "strike"), ("phase", "muted"), ("state", "frozen")] {
            var object: [String: Any] = [
                "id": "x", "rev": 1, "kind": "comment", "phase": "removed", "rule": NSNull(),
                "auto": false, "basis": NSNull(), "at": 0, "changed_at": 0, "host": NSNull(),
                "text": NSNull(), "state": "active", "restored": NSNull(), "current": true, "outcome": NSNull(),
                "appeal": NSNull(), "can_appeal": false, "appeal_until": NSNull(),
                "seen": false, "toast": false, "claimed": false,
            ]
            object[member] = value
            let wire = try JSONDecoder().decode(NoticesWire.Notice.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(!NoticesWire.value(wire).isUnderstood, "\(member)=\(value)")
        }
        let answer = ModerationNotice(
            id: "x", rev: 1, kind: .comment, phase: .removed, at: Self.now, appeal: .init(state: .upheld, at: Self.now, answer: .unknown("new"))
        )
        #expect(!answer.isUnderstood)
        let report = ModerationNotice(id: "x", rev: 1, kind: .report, at: Self.now, state: .closed, outcome: .unknown("partly"))
        #expect(!report.isUnderstood)
        // A wire value goes back out as it came.
        #expect(NoticesWire.wire(report).outcome == "partly")
    }

    // MARK: The list

    @Test func aServerWithoutNoticesIsUnavailable() async {
        let (server, client) = Self.server()
        await server.setRoutesOff(true)
        await #expect(throws: NoticesError.unavailable) { try await client.list() }
        await #expect(throws: NoticesError.unavailable) { try await client.seen([.init(id: "a", rev: 1)]) }
        await #expect(throws: NoticesError.notFound) { try await client.one("a") }
        await #expect(throws: NoticesError.notFound) { try await client.appeal("a", text: "0123456789", phase: "removed", rev: 1) }
    }

    @Test func theListComesInTheContractsOrderAndNeverHoldsSilentOrRetractedEntries() async throws {
        let (server, client) = Self.server()
        await server.add(Self.removed(id: "old", at: Self.now.addingTimeInterval(-900)), seen: true)
        await server.add(Self.removed(id: "new", at: Self.now.addingTimeInterval(-100)), seen: true)
        await server.add(Self.removed(id: "unseen", at: Self.now.addingTimeInterval(-800)))
        var waiting = Self.removed(id: "waiting", at: Self.now.addingTimeInterval(-1000))
        waiting.appeal = .init(state: .waiting, at: Self.now)
        await server.add(waiting, seen: true)
        await server.add(ModerationNotice(id: "ban", rev: 1, kind: .ban, rule: 3, at: Self.now.addingTimeInterval(-2000)), seen: true)
        await server.add(Self.removed(id: "spam"), silent: true)
        await server.add(Self.removed(id: "slip"))
        await server.retract("slip")
        let page = try await client.list()
        #expect(page.notices.map(\.id) == ["ban", "waiting", "unseen", "new", "old"])
        #expect(page.unseen == 1)
        #expect(page.next == nil)
        await #expect(throws: NoticesError.notFound) { try await client.one("spam") }
    }

    @Test func aLongListPagesWithoutRepeats() async throws {
        let (server, client) = Self.server()
        for index in 0..<60 {
            await server.add(Self.removed(id: "n\(index)", at: Self.now.addingTimeInterval(-Double(index))), seen: true)
        }
        let first = try await client.list()
        #expect(first.notices.count == 50)
        let cursor = try #require(first.next)
        let second = try await client.list(before: cursor)
        #expect(second.notices.count == 10 && second.next == nil)
        #expect(Set(first.notices.map(\.id)).isDisjoint(with: second.notices.map(\.id)))
    }

    // MARK: Acknowledging

    @Test func theCurrentRevisionMarksSeenAndStartsTheWindow() async throws {
        let (server, client) = Self.server()
        await server.add(Self.removed(), toast: true)
        let before = try await client.list().notices[0]
        #expect(!before.seen && before.toast && !before.canAppeal && before.appealUntil == nil)
        let after = try await client.seen([before.key])
        #expect(after.count == 1)
        #expect(after[0].seen && !after[0].toast && after[0].canAppeal)
        #expect(after[0].appealUntil == Self.now.addingTimeInterval(90 * 86_400))
    }

    @Test func anOlderRevisionChangesNothingAndAnswersTheNewerOne() async throws {
        let (server, client) = Self.server()
        await server.add(Self.removed(rev: 2))
        let answer = try await client.seen([.init(id: "r1", rev: 1)])
        #expect(answer[0].rev == 2 && !answer[0].seen && !answer[0].canAppeal)
    }

    @Test func aFutureRevisionRefusesTheWholeCall() async {
        let (server, client) = Self.server()
        await server.add(Self.removed())
        await #expect(throws: NoticesError.server) { try await client.seen([.init(id: "r1", rev: 5)]) }
        let entry = await server.entry("r1")
        #expect(entry?.seen == false)
    }

    @Test func aRetractedEntryIsLeftOutOfTheAnswer() async throws {
        let (server, client) = Self.server()
        await server.add(Self.removed())
        await server.retract("r1")
        #expect(try await client.seen([.init(id: "r1", rev: 1)]).isEmpty)
    }

    // MARK: Appeals

    @Test func anAppealWaitsAndASecondIsRefusedWithTheEntry() async throws {
        let (server, client) = Self.server()
        await server.add(Self.removed(), seen: true)
        let sent = try await client.appeal("r1", text: "It was my own shop.", phase: "removed", rev: 1)
        #expect(sent.appeal?.state == .waiting && !sent.canAppeal)
        do {
            _ = try await client.appeal("r1", text: "It was my own shop.", phase: "removed", rev: 1)
            Issue.record("a second appeal went through")
        } catch {
            guard case .appealExists(let entry) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(entry.appeal?.state == .waiting)
        }
    }

    @Test func anAppealBeforeTheEntryWasShownIsClosed() async throws {
        let (server, client) = Self.server()
        await server.add(Self.removed())
        do {
            _ = try await client.appeal("r1", text: "It was my own shop.", phase: "removed", rev: 1)
            Issue.record("an appeal before the window went through")
        } catch {
            guard case .appealClosed(let entry) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(entry.id == "r1")
        }
    }

    @Test func aDraftWrittenAgainstAHoldMeetsTheRemovalAsChanged() async throws {
        let (server, client) = Self.server()
        await server.add(ModerationNotice(id: "h1", rev: 1, kind: .comment, phase: .hidden, auto: true, at: Self.now, text: "x"), seen: true)
        await server.removeOnNextAppeal(rule: 6)
        do {
            _ = try await client.appeal("h1", text: "This was a fair point.", phase: "hidden", rev: 1)
            Issue.record("an appeal on a moved decision went through")
        } catch {
            guard case .changed(let entry) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(entry.phase == .removed && entry.rev == 2 && entry.rule == 6)
            // A new decision: not shown yet, so not appealable until acknowledged.
            #expect(!entry.auto && !entry.canAppeal && entry.appealUntil == nil)
        }
    }

    /// `409 moved` carries the non-current entry and checks identity and well-formedness like
    /// `changed` (review 142-2).
    @Test func aMovedConflictDecodesWithItsEntry() async throws {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let body: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!)
            }
        }
        let movedEntry = #"{"id":"r1","rev":1,"kind":"ban","phase":null,"rule":2,"auto":false,"basis":"account","at":1796342400000,"changed_at":1796342400000,"host":null,"text":null,"state":"active","restored":null,"current":false,"outcome":null,"appeal":null,"can_appeal":true,"appeal_until":1804118400000,"seen":true,"toast":false,"claimed":false}"#
        let client = NoticesClient(
            transport: Answer(body: #"{"error":"moved","message":"moved","notice":"# + movedEntry + "}"),
            now: { Self.now }
        )
        do {
            _ = try await client.appeal("r1", text: "I never broke this rule.", phase: "ban", rev: 1)
            Issue.record("a moved appeal went through")
        } catch {
            guard case .moved(let entry) = error else {
                Issue.record("wrong error \(error)")
                return
            }
            #expect(entry.id == "r1" && entry.rev == 1 && entry.kind == .ban && entry.state == .active && !entry.current)
        }
        // Missing notice or ill-formed revision falls back to `.server`.
        let noNotice = NoticesClient(transport: Answer(body: #"{"error":"moved","message":"moved"}"#), now: { Self.now })
        await #expect(throws: NoticesError.server) {
            try await noNotice.appeal("r1", text: "I never broke this rule.", phase: "ban", rev: 1)
        }
        let badRev = NoticesClient(
            transport: Answer(body: #"{"error":"moved","message":"moved","notice":"# + movedEntry.replacingOccurrences(of: #""rev":1"#, with: #""rev":0"#) + "}"),
            now: { Self.now }
        )
        await #expect(throws: NoticesError.server) {
            try await badRev.appeal("r1", text: "I never broke this rule.", phase: "ban", rev: 1)
        }
    }

    @Test func theRateLimitSaysWhenItLifts() async throws {
        let (server, client) = Self.server()
        await server.add(Self.removed(), seen: true)
        await server.fail("appeal", with: .limited(seconds: 7200))
        await #expect(throws: NoticesError.limited(until: Self.now.addingTimeInterval(7200))) {
            try await client.appeal("r1", text: "It was my own shop.", phase: "removed", rev: 1)
        }
        // A refused appeal counted nothing: the next one goes.
        let sent = try await client.appeal("r1", text: "It was my own shop.", phase: "removed", rev: 1)
        #expect(sent.appeal?.state == .waiting)
    }

    /// A 429 whose wait is missing, broken, huge or not a number: never a wait the app cannot
    /// count; at most a day, at least a second.
    @Test(arguments: [("1e300", 86_400.0), ("inf", 60.0), ("nan", 60.0), ("-5", 1.0), ("soon", 60.0), ("120", 120.0)])
    func aLimitsWaitIsBounded(header: String, wait: Double) async {
        struct Limited: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let header: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let body = Data(#"{"error":"rate_limited","message":"x"}"#.utf8)
                return (body, HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": header])!)
            }
        }
        let client = NoticesClient(transport: Limited(header: header), now: { Self.now })
        await #expect(throws: NoticesError.limited(until: Self.now.addingTimeInterval(wait))) {
            try await client.appeal("r1", text: "It was my own shop.", phase: "removed", rev: 1)
        }
    }

    /// A page that names one entry twice (never the server's contract) is not used: the list
    /// keeps what it has, with Try Again.
    @Test func aPageNamingAnEntryTwiceIsRefused() async {
        struct Twice: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let one = #"{"id":"A1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":false}"#
                let other = #"{"id":"a1","rev":2,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":false}"#
                let body = Data(("{\"notices\":[" + one + "," + other + "],\"unseen\":0,\"next\":null}").utf8)
                return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        await #expect(throws: NoticesError.server) { try await NoticesClient(transport: Twice()).list() }
    }

    /// An acknowledgment's answer that names an entry not asked for, or one twice (never the
    /// server's contract), is not used: no asked entry is taken for gone on it (review 104-2).
    @Test(arguments: strayAcknowledgments)
    func anAcknowledgmentAnsweringOtherEntriesIsNotUsed(body: String) async throws {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let body: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let client = NoticesClient(transport: Answer(body: body), now: { Self.now })
        await #expect(throws: NoticesError.server) { try await client.seen([.init(id: "r1", rev: 1)]) }
        // The contract's own answer is used.
        let fine = NoticesClient(transport: Answer(body: "{\"notices\":[" + sameEntry + "]}"), now: { Self.now })
        #expect(try await fine.seen([.init(id: "r1", rev: 1)]).map(\.id) == ["r1"])
    }

    /// An entry without `seen`, `toast` or `claimed` (always sent) is not used: a missing
    /// `claimed` never lets a second phone show the toast (review 110-3).
    @Test(arguments: ["current", "seen", "toast", "claimed", "can_appeal", "auto", "changed_at"])
    func anEntryWithoutAMemberItAlwaysHasIsNotUsed(member: String) async {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let body: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let entry = sameEntry.replacingOccurrences(of: #","\#(member)":"#, with: #","dropped":"#)
        let client = NoticesClient(transport: Answer(body: #"{"notices":["# + entry + #"],"unseen":0,"next":null}"#), now: { Self.now })
        await #expect(throws: NoticesError.server) { try await client.list() }
    }

    /// An entry with a revision below 1, an empty id or one past 64 characters is not used: no
    /// acknowledgment could name it, and one sent would have the server refuse its whole batch
    /// (review 120-2).
    @Test func anEntryWithoutAUsableIdentityIsNotUsed() async {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let body: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let long = String(repeating: "a", count: FixedChoices.noticesIDMaxLength + 1)
        for (from, to) in [(#""rev":1"#, #""rev":0"#), (#""id":"r1""#, #""id":"""#), (#""id":"r1""#, #""id":"\#(long)""#)] {
            let entry = sameEntry.replacingOccurrences(of: from, with: to)
            let client = NoticesClient(transport: Answer(body: #"{"notices":["# + entry + #"],"unseen":0,"next":null}"#), now: { Self.now })
            await #expect(throws: NoticesError.server, "\(to)") { try await client.list() }
        }
    }

    /// More entries than a page holds is not used; a comment longer than the server takes, or a
    /// note longer than a moderator can write, shows only that much (review 121-1).
    @Test func aPageIsBoundedAndItsWordsClipped() async throws {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let body: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let many = (0...FixedChoices.noticesSeenBatch).map { sameEntry.replacingOccurrences(of: #""id":"r1""#, with: #""id":"r\#($0)""#) }
        let crowded = NoticesClient(transport: Answer(body: #"{"notices":["# + many.joined(separator: ",") + #"],"unseen":0,"next":null}"#), now: { Self.now })
        await #expect(throws: NoticesError.server) { try await crowded.list() }
        let long = String(repeating: "é", count: FixedChoices.noticesTextScalars + 10)
        let note = String(repeating: "n", count: FixedChoices.noticesNoteScalars + 10)
        let entry = sameEntry
            .replacingOccurrences(of: #""text":null"#, with: #""text":""# + long + #"""#)
            .replacingOccurrences(of: #""appeal":null"#, with: #""appeal":{"state":"upheld","at":0,"answered_at":null,"answer":null,"note":""# + note + #""}"#)
        let client = NoticesClient(transport: Answer(body: #"{"notices":["# + entry + #"],"unseen":0,"next":null}"#), now: { Self.now })
        let notice = try #require(try await client.list().notices.first)
        #expect(notice.text?.unicodeScalars.count == FixedChoices.noticesTextScalars)
        #expect(notice.appeal?.note?.unicodeScalars.count == FixedChoices.noticesNoteScalars)
    }

    /// The account's Notices answers are read with a bound: a body past it is refused as it
    /// arrives, never held whole (review 121-1).
    @Test func anAccountAnswerPastItsBoundIsRefused() async throws {
        let server = FakeServer()
        let ana = await TestDevice.make(transport: server, baseURL: Pair.base, secret: "x")
        try await ana.signUp(name: "Ana", handle: "ana")
        let request = URLRequest(url: Pair.base.appending(path: "/v1/account/notices"))
        await server.answerRaw("/v1/account/notices", Data(repeating: 0x20, count: FixedChoices.noticesAnswerBytes))
        #expect(try await ana.engine.accountData(for: request).1.statusCode == 200)
        await server.answerRaw("/v1/account/notices", Data(repeating: 0x20, count: FixedChoices.noticesAnswerBytes + 1))
        await #expect(throws: URLError.self) { try await ana.engine.accountData(for: request) }
    }

    /// A page without the unseen total is not used: it decides whether the toast reads on
    /// (review 114-3).
    @Test func aPageWithoutTheUnseenTotalIsNotUsed() async {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(#"{"notices":[],"next":"c1"}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        await #expect(throws: NoticesError.server) { try await NoticesClient(transport: Answer(), now: { Self.now }).list() }
    }

    /// A page without its `next` member is not complete (§12b sends `null` on the last page):
    /// not used, so it never takes the entries it leaves out for gone (review 104-3).
    @Test func aPageWithoutItsNextIsNotUsed() async throws {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let body: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        await #expect(throws: NoticesError.server) {
            try await NoticesClient(transport: Answer(body: #"{"notices":[],"unseen":0}"#)).list()
        }
        let last = try await NoticesClient(transport: Answer(body: #"{"notices":[],"unseen":0,"next":null}"#)).list()
        #expect(last.next == nil && last.notices.isEmpty)
        let more = try await NoticesClient(transport: Answer(body: #"{"notices":[],"unseen":0,"next":"c1"}"#)).list()
        #expect(more.next == "c1")
    }

    /// An answer about one entry that names another, a conflict that names another, and an
    /// `appeal_exists` without its appeal (never the server's contract) are not used: `.server`,
    /// which keeps the words and says "Couldn't send. Try again." (review 103).
    @Test(arguments: mismatchedAnswers)
    func anAnswerAboutAnotherEntryIsNotUsed(status: Int, body: String) async {
        struct Answer: NoticesTransport {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            let status: Int
            let body: String
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }
        let client = NoticesClient(transport: Answer(status: status, body: body), now: { Self.now })
        await #expect(throws: NoticesError.server) {
            try await client.appeal("r1", text: "It was my own shop.", phase: "removed", rev: 1)
        }
        if status == 200 {
            await #expect(throws: NoticesError.server) { try await client.one("r1") }
        }
    }

    /// `claimed` says which phone's acknowledgment counted the entry. The server always sends
    /// it; an entry without it is not read (review 110-3: no default lets a second phone toast).
    @Test func claimedIsReadAndRequired() throws {
        func decode(_ extra: String) throws -> ModerationNotice {
            let json = #"{"id":"A1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"active","restored":null,"current":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false"# + extra + "}"
            return NoticesWire.value(try JSONDecoder().decode(NoticesWire.Notice.self, from: Data(json.utf8)))
        }
        #expect(throws: DecodingError.self) { try decode("") }
        #expect(try decode(#","claimed":true"#).claimed)
        #expect(try !decode(#","claimed":false"#).claimed)
    }

    /// `current` says whether the decision is still its target's. The server always sends it; an
    /// entry without it is not read.
    @Test func currentIsReadAndRequired() throws {
        func decode(_ extra: String) throws -> ModerationNotice {
            let json = #"{"id":"A1","rev":1,"kind":"comment","phase":"removed","rule":6,"auto":false,"basis":null,"at":0,"changed_at":0,"host":null,"text":null,"state":"reversed","restored":true,"outcome":null,"appeal":null,"can_appeal":false,"appeal_until":null,"seen":true,"toast":false,"claimed":false"# + extra + "}"
            return NoticesWire.value(try JSONDecoder().decode(NoticesWire.Notice.self, from: Data(json.utf8)))
        }
        #expect(throws: DecodingError.self) { try decode("") }
        #expect(try decode(#","current":true"#).current)
        #expect(try !decode(#","current":false"#).current)
    }

    /// The live transport keeps a transport error as it is: a timeout on a working connection is
    /// a failure to try again, never "You're offline."; no connection is offline.
    @Test func theLiveTransportTellsATimeoutFromNoConnection() async throws {
        let pair = try await Pair.make(activate: false)
        let request = URLRequest(url: Pair.base.appendingPathComponent("/v1/account/notices"))
        await pair.server.timeOut("/v1/account/notices", times: 1)
        await #expect(throws: URLError(.timedOut)) { try await pair.ana.engine.accountData(for: request) }
        await pair.server.fail("/v1/account/notices", times: 1)
        await #expect(throws: URLError(.notConnectedToInternet)) { try await pair.ana.engine.accountData(for: request) }
    }

    @Test func noConnectionIsOfflineAndAServerFailureIsServer() async {
        let (server, client) = Self.server()
        await server.add(Self.removed(), seen: true)
        await server.fail("appeal", with: .offline)
        await server.fail("appeal", with: .server)
        await #expect(throws: NoticesError.offline) { try await client.appeal("r1", text: "0123456789", phase: "removed", rev: 1) }
        await #expect(throws: NoticesError.server) { try await client.appeal("r1", text: "0123456789", phase: "removed", rev: 1) }
    }

    @Test func textOutsideTheServersBoundsIsRefused() async {
        let (server, client) = Self.server()
        await server.add(Self.removed(), seen: true)
        await #expect(throws: NoticesError.server) { try await client.appeal("r1", text: " short\n ", phase: "removed", rev: 1) }
    }

    @Test func aBannedSessionsTransportCarriesAnySessionsToken() async throws {
        // The live transport is Messages' `accountData`, which a banned or unbound session may use;
        // the client adds the client header and no cookies.
        final class Capture: NoticesTransport, @unchecked Sendable {
            let apiBaseURL = URL(string: "https://api.example")!
            let clientHeader = "ios/1/1"
            var seen: URLRequest?
            func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                seen = request
                let body = Data(#"{"notices":[],"unseen":0,"next":null}"#.utf8)
                return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let capture = Capture()
        let page = try await NoticesClient(transport: capture).list(before: "abc")
        #expect(page.notices.isEmpty)
        #expect(capture.seen?.url?.absoluteString == "https://api.example/v1/account/notices?before=abc")
        #expect(capture.seen?.value(forHTTPHeaderField: "Plain-Client") == "ios/1/1")
        #expect(capture.seen?.httpShouldHandleCookies == false)
    }
}

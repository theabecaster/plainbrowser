import Foundation

/// Made-up Notices for a fixtures run (`-PlainNotices <scenario>`) and for captures. Times are
/// relative to the moment the server is made, so a run's dates stay stable.
public enum NoticesFixtures {
    public static let argument = "-PlainNotices"

    /// The scenario a launch asked for, if any.
    public static var requested: String? {
        // Debug builds only: Release never reads it (App Store audit A13).
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: argument), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
        #else
        nil
        #endif
    }

    /// Ids the UI tests name.
    public enum ID {
        public static let removed = "0193a000-0000-7000-8000-000000000001"
        public static let hidden = "0193a000-0000-7000-8000-000000000002"
        public static let waiting = "0193a000-0000-7000-8000-000000000003"
        public static let answered = "0193a000-0000-7000-8000-000000000004"
        public static let reversed = "0193a000-0000-7000-8000-000000000005"
        public static let ban = "0193a000-0000-7000-8000-000000000006"
        public static let report = "0193a000-0000-7000-8000-000000000007"
        public static let reportNone = "0193a000-0000-7000-8000-000000000008"
        public static let removed2 = "0193a000-0000-7000-8000-000000000009"
    }

    static let removedText = "Honestly the best deal I've found on these headphones, link in my profile if anyone wants the code."
    static let hiddenText = "This is the third time this site has run the same story with a new headline."

    /// The scenarios. Unknown names give the full list (`notices`).
    public static func server(_ scenario: String, now: Date = Date()) async -> NoticesFixtureServer {
        let server = NoticesFixtureServer(now: { Date() })
        func day(_ n: Double) -> Date { now.addingTimeInterval(-n * 86_400) }
        let removed = ModerationNotice(
            id: ID.removed, rev: 1, kind: .comment, phase: .removed, rule: 6, at: day(0.2), host: "example.com", text: removedText
        )
        let removed2 = ModerationNotice(
            id: ID.removed2, rev: 1, kind: .comment, phase: .removed, rule: 6, at: day(0.3), host: "example.org", text: removedText
        )
        let hidden = ModerationNotice(
            id: ID.hidden, rev: 1, kind: .comment, phase: .hidden, auto: true, at: day(1), host: "news.example", text: hiddenText
        )
        let waiting = ModerationNotice(
            id: ID.waiting, rev: 1, kind: .comment, phase: .removed, rule: 10, at: day(7), host: "blog.example",
            text: "Pasting the whole second half of the article here since the page keeps crashing for me.",
            appeal: .init(state: .waiting, at: day(6))
        )
        let answered = ModerationNotice(
            id: ID.answered, rev: 2, kind: .comment, phase: .removed, rule: 3, at: day(19), changedAt: day(12),
            host: "shop.example", text: "Everyone should know where this seller lives.",
            appeal: .init(state: .upheld, at: day(18), answeredAt: day(12), answer: .kept, note: "The reply named a person and their street.")
        )
        let reversed = ModerationNotice(
            id: ID.reversed, rev: 2, kind: .comment, phase: .removed, rule: 6, at: day(28), changedAt: day(27),
            host: "forum.example", text: "Our club meets Thursdays, all welcome.", state: .reversed, restored: true,
            appeal: .init(state: .reversed, at: day(28.5), answeredAt: day(27), answer: nil, note: "Our mistake: club listings are welcome.")
        )
        let ban = ModerationNotice(id: ID.ban, rev: 1, kind: .ban, rule: 3, basis: .messages, at: day(0.1))
        let report = ModerationNotice(id: ID.report, rev: 1, kind: .report, at: day(3), host: "news.example", state: .closed, outcome: .acted)
        let reportNone = ModerationNotice(id: ID.reportNone, rev: 1, kind: .report, at: day(9), state: .closed, outcome: .noAction)

        switch scenario {
        case "off":
            await server.setRoutesOff(true)
        case "empty":
            break
        case "removed":
            // One removal, unseen, with its toast.
            await server.add(removed, toast: true)
        case "hidden":
            await server.add(hidden)
        case "banned":
            await server.add(ban, toast: true)
            await server.add(answered, seen: true)
        case "banned-waiting":
            var waitingBan = ban
            waitingBan.appeal = .init(state: .waiting, at: day(0.05))
            await server.add(waitingBan, seen: true)
        case "banned-answered":
            var answeredBan = ban
            answeredBan.rev = 2
            answeredBan.appeal = .init(state: .upheld, at: day(0.05), answeredAt: day(0.01), answer: .rule, note: nil)
            await server.add(answeredBan, toast: true)
        case "reopened":
            var open = ban
            open.rev = 2
            open.state = .reversed
            await server.add(open, toast: true)
        case "answered":
            var fresh = answered
            fresh.changedAt = day(0.01)
            await server.add(fresh, toast: true)
        case "restored":
            var fresh = reversed
            fresh.changedAt = day(0.01)
            await server.add(fresh, toast: true)
        case "report":
            await server.add(report)
            await server.add(reportNone, seen: true)
        case "limited":
            await server.add(removed, seen: true)
            await server.fail("appeal", with: .limited(seconds: 3 * 3600))
        case "fails":
            await server.add(removed, seen: true)
            await server.fail("appeal", with: .server)
        case "offline":
            await server.add(removed, seen: true)
            await server.fail("appeal", with: .offline)
        case "removed-slow":
            // The toast's frame strip: the answer comes after the capture has begun.
            await server.add(removed, toast: true)
            await server.setDelay(.seconds(2))
        case "removed-held":
            // The toast's same-open retry: every list read waits until the test releases it (`releaseHeldReads`).
            // A second unseen removal proves at most one toast shows per open (review 132-5).
            await server.add(removed, toast: true)
            await server.add(removed2, toast: true)
            await server.hold("list", at: [.arrived])
        case "slow":
            await server.add(removed, seen: true)
            await server.setDelay(.seconds(3))
        case "banned-slow":
            // The banned Passport's frame strip: the ban's entry arrives after the capture began.
            await server.add(ban, toast: true)
            await server.add(answered, seen: true)
            await server.setDelay(.seconds(2))
        case "answer-later":
            await server.add(removed, seen: true)
            // At the next open: a read while Notices is still in front (the appeal's own reads)
            // would bring the answer there, drawn and seen, and the open would owe no toast.
            await server.answerNextAppeal(note: "The link went to a shop selling the same headphones.", afterLeaving: true)
        case "reverse-later":
            await server.add(removed, seen: true)
            // At the next open: reversed with a note, restoring the comment.
            await server.answerNextAppeal(reverse: true, note: "Our mistake: the link was the site's own store.", afterLeaving: true)
        case "changed":
            await server.add(hidden, seen: true)
            await server.removeOnNextAppeal(rule: 6)
        case "many":
            for index in 0..<60 {
                let n = ModerationNotice(
                    id: String(format: "0193a000-0000-7000-8000-%012d", 100 + index), rev: 1, kind: .comment, phase: .removed,
                    rule: 6, at: day(Double(index) + 2), host: "site\(index).example", text: "Comment number \(index + 1)."
                )
                await server.add(n, seen: true)
            }
            await server.add(waiting, seen: true)
        default:
            // Every kind of entry, for the list's captures.
            await server.add(removed, toast: true)
            await server.add(hidden)
            await server.add(waiting, seen: true)
            await server.add(answered, seen: true)
            await server.add(reversed, seen: true)
            await server.add(report)
        }
        return server
    }
}

/// A scenario's server behind the transport the app takes, made on first use.
public actor NoticesFixtureTransport: NoticesTransport {
    public nonisolated let apiBaseURL = URL(string: "https://api.fixtures.plainbrowser.invalid")!
    public nonisolated let clientHeader = "ios/0/1"
    private let made: Task<NoticesFixtureServer, Never>

    public init(scenario: String) {
        made = Task { await NoticesFixtures.server(scenario) }
    }

    public var server: NoticesFixtureServer { get async { await made.value } }

    public func accountData(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await made.value.accountData(for: request)
    }
}

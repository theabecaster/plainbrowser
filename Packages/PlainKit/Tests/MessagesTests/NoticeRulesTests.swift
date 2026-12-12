import BrowserCore
import Foundation
@testable import Messages
import Testing

/// What the app decides for Notices on its own (design §3, §4, §7): which change gets a toast,
/// how the appeal's text is counted, and where every entry stands.
@Suite struct NoticeRulesTests {
    private static let now = Date(timeIntervalSince1970: 1_796_342_400)

    private static func entry(
        _ kind: ModerationNotice.Kind, _ phase: ModerationNotice.Phase? = nil, state: ModerationNotice.State = .active,
        appeal: ModerationNotice.Appeal.State? = nil, restored: Bool? = nil, current: Bool = true, seen: Bool = false,
        toast: Bool = true, changed: TimeInterval = 0, canAppeal: Bool = false, outcome: ModerationNotice.Outcome? = nil
    ) -> ModerationNotice {
        ModerationNotice(
            id: UUID().uuidString, rev: 1, kind: kind, phase: phase, rule: phase == .hidden ? nil : 6, at: now,
            changedAt: now.addingTimeInterval(changed), state: state, restored: restored, current: current,
            outcome: outcome, appeal: appeal.map { .init(state: $0, at: now) }, canAppeal: canAppeal, seen: seen,
            toast: toast
        )
    }

    // MARK: The toast (design §3)

    @Test func eachChangeTheMatrixAnnouncesHasItsToast() {
        #expect(NoticeRules.toastKind(Self.entry(.ban)) == .closed)
        #expect(NoticeRules.toastKind(Self.entry(.ban, state: .reversed)) == .reopened)
        #expect(NoticeRules.toastKind(Self.entry(.ban, appeal: .upheld)) == .answered)
        #expect(NoticeRules.toastKind(Self.entry(.comment, .removed)) == .removed)
        #expect(NoticeRules.toastKind(Self.entry(.comment, .removed, appeal: .upheld)) == .answered)
        #expect(NoticeRules.toastKind(Self.entry(.comment, .removed, state: .reversed, restored: true)) == .restored)
        #expect(NoticeRules.toastKind(Self.entry(.comment, .removed, state: .reversed, restored: false)) == .reversed)
    }

    @Test func aHoldAReportAndWhatThisBuildDoesNotKnowNeverToast() {
        #expect(NoticeRules.toastKind(Self.entry(.comment, .hidden)) == nil)
        #expect(NoticeRules.toastKind(Self.entry(.report, state: .closed, outcome: .acted)) == nil)
        #expect(NoticeRules.toastKind(Self.entry(.comment, .removed, state: .closed)) == nil)
        #expect(NoticeRules.toastKind(Self.entry(.unknown("strike"))) == nil)
        #expect(NoticeRules.toastKind(Self.entry(.comment, .unknown("muted"))) == nil)
        // Even when a server says one deserves it.
        #expect(NoticeRules.toastCandidate([Self.entry(.comment, .hidden), Self.entry(.report, state: .closed, outcome: .noAction)]) == nil)
    }

    @Test func theGravestUnseenChangeIsTheOneToast() {
        let answered = Self.entry(.comment, .removed, appeal: .upheld, changed: 30)
        let removedOld = Self.entry(.comment, .removed, changed: 10)
        let removedNew = Self.entry(.comment, .removed, changed: 20)
        let ban = Self.entry(.ban, changed: 0)
        #expect(NoticeRules.toastCandidate([answered, removedOld, removedNew, ban]) == ban)
        #expect(NoticeRules.toastCandidate([answered, removedOld, removedNew]) == removedNew)
        #expect(NoticeRules.toastCandidate([answered]) == answered)
    }

    @Test func aSeenEntryOrOneWithoutTheServersToastHasNone() {
        #expect(NoticeRules.toastCandidate([Self.entry(.comment, .removed, seen: true)]) == nil)
        #expect(NoticeRules.toastCandidate([Self.entry(.comment, .removed, toast: false)]) == nil)
        #expect(NoticeRules.toastCandidate([Self.entry(.comment, .removed, current: false)]) == nil)
        #expect(NoticeRules.toastCandidate([]) == nil)
    }

    // MARK: The appeal's text (api §12b)

    @Test func theTextIsCleanedAsTheServerCleansIt() {
        #expect(NoticeRules.appealText("  It was\nmy own\r\nshop.  ") == "It was my own  shop.")
        // Bidi controls, a zero-width space and a control character go.
        #expect(NoticeRules.appealText("a\u{202E}b\u{200B}c\u{0007}d") == "abcd")
        #expect(NoticeRules.appealText("\n\n") == "")
    }

    @Test func tenToOneThousandCharactersFit() {
        #expect(NoticeRules.appealFit("123456789") == .tooShort)
        #expect(NoticeRules.appealFit("  123456789\n") == .tooShort)
        #expect(NoticeRules.appealFit("1234567890") == .fits)
        #expect(NoticeRules.appealFit(String(repeating: "a", count: 1000)) == .fits)
        #expect(NoticeRules.appealFit(String(repeating: "a", count: 1001)) == .tooLong)
        // Counted in Unicode scalars: 1,000 four-byte characters are 4,000 bytes, the byte bound.
        #expect(NoticeRules.appealFit(String(repeating: "😀", count: 1000)) == .fits)
        // Characters the server drops don't count towards the minimum.
        #expect(NoticeRules.appealFit("12345\u{202E}\u{202E}\u{202E}\u{202E}\u{202E}") == .tooShort)
    }

    @Test func theCounterShowsOnlyNearTheLimit() {
        #expect(NoticeRules.appealCounter(String(repeating: "a", count: 899)) == nil)
        #expect(NoticeRules.appealCounter(String(repeating: "a", count: 900)) == 100)
        #expect(NoticeRules.appealCounter(String(repeating: "a", count: 1000)) == 0)
        #expect(NoticeRules.appealCounter(String(repeating: "a", count: 1003)) == -3)
        #expect(NoticeRules.appealCounter(String(repeating: "a", count: 1100)) == -100)
        // Past limit + 100, counting stops so huge pastes stay bounded (review 133-7).
        #expect(NoticeRules.appealCounter(String(repeating: "a", count: 10_000)) == -100)
        // Trimmed whitespace and dropped scalars still match exact cleaned count up to limit + 100.
        #expect(NoticeRules.appealCounter("  " + String(repeating: "a", count: 900) + "\u{202E}  ") == 100)
        #expect(NoticeRules.appealCounter(String(repeating: "a", count: 899) + "   ") == nil)
        #expect(NoticeRules.appealFit(String(repeating: "a", count: 10_000)) == .tooLong)
        // Byte limit still triggers .tooLong even with <= 1,000 scalars if > 4,000 UTF-8 bytes cannot happen,
        // and fits at exactly 1,000 four-byte scalars (4,000 bytes).
        #expect(NoticeRules.appealFit(" " + String(repeating: "😀", count: 1000) + " ") == .fits)
    }

    @Test func appealAnswerConsistencyMatchesDecisionState() {
        #expect(NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .active, appeal: .waiting)))
        #expect(NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .active, appeal: .upheld)))
        #expect(NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .reversed, appeal: .reversed)))
        #expect(NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .closed, appeal: .withdrawn)))

        // Impossible combinations are rejected (review 133-3).
        #expect(!NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .active, appeal: .withdrawn)))
        #expect(!NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .active, appeal: .reversed)))
        #expect(!NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .reversed, appeal: .waiting)))
        #expect(!NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .closed, appeal: .waiting)))
        #expect(!NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .active, appeal: nil)))
        #expect(!NoticeRules.appealAnswerIsConsistent(Self.entry(.comment, .removed, state: .active, appeal: .unknown("mystery"))))
    }

    // MARK: Where an entry stands (design §8: nobody stranded)

    @Test func everyActiveEntryOffersAnAppealAWaitOrTheSupportLine() {
        let until = Self.now.addingTimeInterval(86_400)
        var open = Self.entry(.comment, .removed, canAppeal: true)
        open.appealUntil = until
        #expect(NoticeRules.standing(open) == .canAppeal(until: until))
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, appeal: .waiting)) == .waiting(since: Self.now))
        let upheld = Self.entry(.comment, .removed, appeal: .upheld)
        #expect(NoticeRules.standing(upheld) == .answered(upheld.appeal!))
        // Window closed, or not shown yet: the support line.
        #expect(NoticeRules.standing(Self.entry(.comment, .removed)) == .support)
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, state: .closed)) == .support)
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, appeal: .withdrawn)) == .support)
        #expect(NoticeRules.standing(Self.entry(.unknown("strike"))) == .support)
    }

    @Test func reversalsAndReportsStandOnTheirOwn() {
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, state: .reversed, restored: true)) == .reversed(restored: true))
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, state: .reversed, restored: false)) == .reversed(restored: false))
        #expect(NoticeRules.standing(Self.entry(.ban, state: .reversed)) == .reversed(restored: true))
        #expect(NoticeRules.standing(Self.entry(.report, state: .closed, outcome: .acted)) == .reviewed)
    }

    @Test func aClosedEntryKeepsItsUpheldAnswer() {
        let appeal = ModerationNotice.Appeal(
            state: .upheld, at: Self.now, answeredAt: Self.now.addingTimeInterval(60), answer: .rule, note: "Still spam."
        )
        var closedUpheld = Self.entry(.comment, .removed, state: .closed)
        closedUpheld.appeal = appeal
        #expect(NoticeRules.standing(closedUpheld) == .answered(appeal))
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, state: .closed)) == .support)
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, state: .closed, appeal: .withdrawn)) == .support)
        #expect(NoticeRules.standing(Self.entry(.comment, .removed, state: .unknown("archived"), appeal: .upheld)) == .support)
    }

    @Test func aReversalSaysItsLineOnlyWhileCurrent() {
        #expect(NoticeRules.showsReversalLine(Self.entry(.ban, state: .reversed, current: true)))
        #expect(!NoticeRules.showsReversalLine(Self.entry(.ban, state: .reversed, current: false)))
        #expect(!NoticeRules.showsReversalLine(Self.entry(.ban, state: .active, current: true)))
        #expect(NoticeRules.showsReversalLine(Self.entry(.comment, .removed, state: .reversed, restored: true, current: true)))
        #expect(!NoticeRules.showsReversalLine(Self.entry(.comment, .removed, state: .reversed, restored: true, current: false)))
        #expect(!NoticeRules.showsReversalLine(Self.entry(.comment, .removed, state: .reversed, restored: false, current: true)))
        #expect(!NoticeRules.showsReversalLine(Self.entry(.comment, .removed, state: .active, current: true)))
    }

    @Test func aRuleLineShowsForActiveDecisionsAndClosedUpheldAppeals() {
        let upheld = ModerationNotice.Appeal(
            state: .upheld, at: Self.now, answeredAt: Self.now.addingTimeInterval(60), answer: .rule
        )
        #expect(NoticeRules.showsRuleLine(Self.entry(.comment, .removed, state: .active)))
        #expect(NoticeRules.showsRuleLine(Self.entry(.ban, state: .active)))
        #expect(!NoticeRules.showsRuleLine(Self.entry(.comment, .hidden, state: .active)))
        #expect(!NoticeRules.showsRuleLine(Self.entry(.comment, .removed, state: .reversed, restored: true)))
        #expect(!NoticeRules.showsRuleLine(Self.entry(.ban, state: .reversed)))
        #expect(!NoticeRules.showsRuleLine(Self.entry(.comment, .removed, state: .closed)))
        #expect(!NoticeRules.showsRuleLine(Self.entry(.comment, .removed, state: .closed, appeal: .withdrawn)))
        #expect(!NoticeRules.showsRuleLine(Self.entry(.report, state: .closed, outcome: .acted)))

        var closedUpheld = Self.entry(.comment, .removed, state: .closed)
        closedUpheld.appeal = upheld
        #expect(NoticeRules.showsRuleLine(closedUpheld))

        var closedUpheldUnknownRule = closedUpheld
        closedUpheldUnknownRule.rule = 12
        #expect(!NoticeRules.showsRuleLine(closedUpheldUnknownRule))
    }

    @Test func aNonCurrentActiveEntryOffersNoAppeal() {
        let until = Self.now.addingTimeInterval(86_400)
        var currentBan = Self.entry(.ban, state: .active, current: true, canAppeal: true)
        currentBan.appealUntil = until
        #expect(NoticeRules.standing(currentBan) == .canAppeal(until: until))
        #expect(NoticeRules.showsBanStopsLine(currentBan))
        #expect(NoticeRules.showsRuleLine(currentBan))

        var replacedBan = currentBan
        replacedBan.current = false
        #expect(NoticeRules.standing(replacedBan) == .support)
        #expect(!NoticeRules.showsBanStopsLine(replacedBan))
        #expect(!NoticeRules.showsRuleLine(replacedBan))
        #expect(NoticeRules.standing(Self.entry(.ban, state: .active, appeal: .waiting, current: false)) == .support)
        #expect(NoticeRules.standing(Self.entry(.ban, state: .active, appeal: .upheld, current: false)) == .support)

        var replacedComment = Self.entry(.comment, .removed, state: .active, current: false, canAppeal: true)
        replacedComment.appealUntil = until
        #expect(NoticeRules.standing(replacedComment) == .support)
        #expect(!NoticeRules.showsRuleLine(replacedComment))
        #expect(NoticeRules.standing(Self.entry(.comment, .hidden, state: .active, current: false, canAppeal: true)) == .support)
        #expect(!NoticeRules.showsBanStopsLine(Self.entry(.ban, state: .reversed, current: true)))
        #expect(!NoticeRules.showsBanStopsLine(Self.entry(.comment, .removed, state: .active, current: true)))
    }

    @Test func aClosedCommentShowsItsDeletedLineWhateverItsAppealStanding() {
        #expect(NoticeRules.showsDeletedLine(Self.entry(.comment, .removed, state: .closed)))
        #expect(NoticeRules.showsDeletedLine(Self.entry(.comment, .removed, state: .closed, appeal: .withdrawn)))
        #expect(NoticeRules.showsDeletedLine(Self.entry(.comment, .removed, state: .closed, appeal: .upheld)))
        #expect(!NoticeRules.showsDeletedLine(Self.entry(.comment, .removed, state: .active, appeal: .upheld)))
        #expect(!NoticeRules.showsDeletedLine(Self.entry(.comment, .removed, state: .reversed, restored: false)))
        #expect(!NoticeRules.showsDeletedLine(Self.entry(.ban, state: .closed, appeal: .upheld)))
        #expect(!NoticeRules.showsDeletedLine(Self.entry(.report, state: .closed, outcome: .acted)))
        #expect(!NoticeRules.showsDeletedLine(Self.entry(.comment, .unknown("muted"), state: .closed)))
    }

    @Test func anAppealNamesItsDecisionsPhase() {
        #expect(Self.entry(.ban).appealPhase == "ban")
        #expect(Self.entry(.comment, .hidden).appealPhase == "hidden")
        #expect(Self.entry(.comment, .removed).appealPhase == "removed")
        #expect(Self.entry(.report, state: .closed, outcome: .acted).appealPhase == nil)
    }
}

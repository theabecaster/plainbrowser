import Foundation
@testable import MessagesCore
import Testing

/// The fold every phone runs (docs/research/chat-timer-plan.md §13, §14).
@Suite struct CountdownTimelineTests {
    private let sender = ID16(hi: 1, lo: 1)
    private let ana = ID16(hi: 2, lo: 2)
    private let leo = ID16(hi: 3, lo: 3)
    /// Ten minutes from server time 1,000,000 ms, at seq 10.
    private var origin: CountdownTimeline.Origin { .init(seq: 10, at: 1_000_000, durationS: 600, sender: sender) }
    private var end: UInt64 { 1_000_000 + 600_000 }

    private func e(_ seq: UInt64, _ at: UInt64, _ who: ID16, _ kind: CountdownTimeline.Kind) -> CountdownTimeline.Event {
        .init(seq: seq, at: at, account: who, kind: kind)
    }

    /// T1: nothing from a phone's clock.
    @Test func endComesFromServerTime() {
        let s = CountdownTimeline.fold(origin, events: [])
        #expect(s.end == end)
        #expect(s.phase(now: end - 1) == .running)
        #expect(s.phase(now: end) == .ended)
        #expect(s.remaining(now: end - 30_000) == 30_000)
    }

    /// T4: a day boundary or a zone means nothing to the fold.
    @Test func noCalendarMath() {
        let midnight = CountdownTimeline.Origin(seq: 1, at: 1_796_860_740_000, durationS: 120, sender: sender)
        #expect(CountdownTimeline.fold(midnight, events: []).end == 1_796_860_860_000)
    }

    /// T5, T7.
    @Test func storedAfterEndIsEnded() {
        let s = CountdownTimeline.fold(origin, events: [])
        #expect(!s.isRunning(now: end + 5_000))
        #expect(s.remaining(now: end + 5_000) == 0)
    }

    /// T9: a +5 sent before zero and read after it.
    @Test func lateExtensionReopens() {
        let s = CountdownTimeline.fold(origin, events: [e(11, end - 1_000, sender, .extend)])
        #expect(s.end == end + 300_000)
        #expect(s.phase(now: end + 10_000) == .running)
    }

    /// T10.
    @Test func extensionAfterEndRefused() {
        let s = CountdownTimeline.fold(origin, events: [e(11, end, sender, .extend)])
        #expect(s.end == end)
        #expect(s.extensions == 0)
    }

    /// T11.
    @Test func lateCancelStillCancels() {
        let s = CountdownTimeline.fold(origin, events: [e(12, end - 1, sender, .cancel)])
        #expect(s.phase(now: end + 60_000) == .cancelled)
    }

    /// T12, T13.
    @Test func orderIsSeqNotArrival() {
        let events = [e(14, 1_200_000, sender, .cancel), e(12, 1_100_000, sender, .extend), e(13, 1_150_000, ana, .reaction(.going))]
        let a = CountdownTimeline.fold(origin, events: events)
        let b = CountdownTimeline.fold(origin, events: events.reversed())
        #expect(a == b)
        #expect(a.extensions == 1 && a.terminal == .cancelled && a.answers[ana] == .going)
    }

    /// T14: events at or below the countdown's `seq` never count.
    @Test func duplicateEventCountsOnce() {
        let s = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, sender, .extend), e(11, 1_100_000, sender, .extend), e(9, 1_100_000, sender, .extend),
            e(10, 1_100_000, sender, .extend),
        ])
        #expect(s.extensions == 1)
    }

    /// T17: even after the end or a cancel.
    @Test func unsendFromAnyState() {
        #expect(CountdownTimeline.fold(origin, events: [e(20, end + 999_999, sender, .unsend)]).terminal == .unsent)
        let cancelled = CountdownTimeline.fold(origin, events: [e(11, 1_100_000, sender, .cancel), e(12, 1_200_000, sender, .unsend)])
        #expect(cancelled.terminal == .unsent)
        #expect(CountdownTimeline.fold(origin, events: [e(11, 1_100_000, ana, .unsend)]).terminal == nil)
    }

    /// T23: removing a change's bubble is not an event.
    @Test func changeBubbleRemovalKeepsEffect() {
        let s = CountdownTimeline.fold(origin, events: [e(11, 1_100_000, sender, .extend)])
        #expect(s.end == end + 300_000)
    }

    /// L1: only one by the same sender, while this one runs.
    @Test func newerReplacesOlder() {
        #expect(CountdownTimeline.fold(origin, events: [e(15, 1_300_000, sender, .replacedBy)]).terminal == .replaced)
        #expect(CountdownTimeline.fold(origin, events: [e(15, end + 1, sender, .replacedBy)]).terminal == nil)
        #expect(CountdownTimeline.fold(origin, events: [e(15, 1_300_000, ana, .replacedBy)]).terminal == nil)
    }

    /// G4.
    @Test func onlySenderChangesNeverAnswers() {
        let s = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, ana, .extend), e(12, 1_100_000, ana, .cancel), e(13, 1_100_000, sender, .reaction(.going)),
        ])
        #expect(s.extensions == 0 && s.terminal == nil && s.answers.isEmpty)
    }

    /// L4.
    @Test func atMostThreeExtensions() {
        let s = CountdownTimeline.fold(origin, events: (11...15).map { e(UInt64($0), 1_100_000, sender, .extend) })
        #expect(s.extensions == 3)
        #expect(s.end == end + 900_000)
    }

    /// L6, §13.2: a plain reaction clears; after the end, frozen.
    @Test func latestAnswerWins() {
        let s = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, ana, .reaction(.out)), e(12, 1_200_000, ana, .reaction(.late)), e(13, 1_300_000, ana, .reaction(.going)),
            e(14, 1_100_000, leo, .reaction(.going)), e(15, 1_200_000, leo, .reaction(nil)),
        ])
        #expect(s.answers == [ana: .going])
    }

    /// §13.2: they freeze at the end and at a terminal state.
    @Test func answersFreezeAtEnd() {
        let s = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, ana, .reaction(.going)), e(12, end + 1, ana, .reaction(nil)), e(13, end + 2, leo, .reaction(.going)),
        ])
        #expect(s.answers == [ana: .going])
        let c = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, ana, .reaction(.going)), e(12, 1_200_000, sender, .cancel), e(13, 1_300_000, ana, .reaction(.out)),
        ])
        #expect(c.answers == [ana: .going])
    }

    /// §13.2: an answer sent after the original end but before a later-sequenced extension is
    /// refused.
    @Test func answerCheckedAgainstEndAtItsPlace() {
        let s = CountdownTimeline.fold(origin, events: [e(11, end + 1_000, ana, .reaction(.going)), e(12, end - 1_000, sender, .extend)])
        #expect(s.answers.isEmpty)
        #expect(s.extensions == 1)
    }

    /// L10: an old build's 👍.
    @Test func plainThumbIsNotAnAnswer() {
        let s = CountdownTimeline.fold(origin, events: [e(11, 1_100_000, ana, .reaction(.going)), e(12, 1_200_000, ana, .reaction(nil))])
        #expect(s.answers[ana] == nil)
    }

    /// Five starts in an hour by one sender, each after the one before ended, are all kept.
    @Test func noHourlyCap() {
        var five: [CountdownTimeline.Entry] = []
        for i in UInt64(1)...5 {
            let at: UInt64 = i * 60_000
            let cancel = e(i * 2 + 1, at + 1_000, sender, .cancel)
            five.append(entry(i * 2, at: at, durationS: 60, sender: sender, events: [cancel]))
        }
        #expect(CountdownTimeline.voided(five).isEmpty)
    }

    /// S10: with the settle.
    @Test func maxLifetimeInsideEightHours() {
        let longest = MessagesRules.countdownMaxSeconds + UInt64(MessagesRules.countdownMaxExtensions) * MessagesRules.countdownExtendSeconds + 15 * 60
        #expect(longest < 8 * 3600)
    }

    private func entry(
        _ seq: UInt64,
        at: UInt64,
        durationS: UInt64 = 600,
        sender: ID16,
        events: [CountdownTimeline.Event] = [],
        unsentWithoutSeq: Bool = false
    ) -> CountdownTimeline.Entry {
        CountdownTimeline.Entry(
            seq: seq, at: at, durationS: durationS, sender: sender, events: events, unsentWithoutSeq: unsentWithoutSeq
        )
    }

    /// And that void countdown does not block a later one after the first finishes.
    @Test func secondCountdownOtherSenderWhileRunningIsVoid() {
        let p = entry(10, at: 1_000_000, durationS: 600, sender: sender) // ends at 1_600_000
        let c = entry(11, at: 1_200_000, durationS: 600, sender: ana)    // starts while P runs -> void
        let d = entry(12, at: 1_600_000, durationS: 600, sender: leo)    // after P ends; C was void -> valid
        #expect(CountdownTimeline.voided([p, c, d]) == [11])
        #expect(CountdownTimeline.voided([d, c, p]) == [11])
    }

    @Test func sameSenderSecondWhileRunningReplacesTheFirst() {
        let first = entry(10, at: 1_000_000, durationS: 600, sender: sender)
        let second = entry(11, at: 1_200_000, durationS: 600, sender: sender)
        let kept = [first, second]
        #expect(CountdownTimeline.voided(kept).isEmpty)
        let replacers = CountdownTimeline.replacers(kept)
        #expect(replacers[10] == e(11, 1_200_000, sender, .replacedBy))
        let foldedFirst = CountdownTimeline.fold(origin, events: replacers[10].map { [$0] } ?? [])
        #expect(foldedFirst.terminal == .replaced)
        #expect(foldedFirst.phase(now: 1_200_000) == .replaced)
        #expect(replacers[11] == nil)
    }

    /// A's runs, B's start meanwhile is void, A replaces their own, and B's start during A's
    /// replacement is void too; once A's replacement is cancelled B's is kept.
    @Test func groupOthersBlockedOwnReplaces() {
        let a1 = entry(10, at: 1_000_000, durationS: 600, sender: sender)
        let b1 = entry(11, at: 1_100_000, durationS: 600, sender: ana)
        let a2 = entry(12, at: 1_200_000, durationS: 600, sender: sender, events: [e(14, 1_300_000, sender, .cancel)])
        let b2 = entry(13, at: 1_250_000, durationS: 600, sender: ana)
        let b3 = entry(15, at: 1_350_000, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([a1, b1, a2, b2, b3]) == [11, 13])
    }

    /// After the sender's replacement is cancelled, the first (replaced, its own end still ahead)
    /// does not void another sender's start.
    @Test func replacedCountdownDoesNotBlock() {
        let a1 = entry(10, at: 1_000_000, durationS: 3600, sender: sender)
        let a2 = entry(11, at: 1_100_000, durationS: 600, sender: sender, events: [e(12, 1_150_000, sender, .cancel)])
        let b1 = entry(13, at: 1_200_000, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([a1, a2, b1]).isEmpty)
    }

    /// A cancel after the second's `seq` does not unblock it retroactively.
    @Test func countdownAfterCancelBeforeItsSeqIsValid() {
        let cancelledBefore = entry(10, at: 1_000_000, durationS: 600, sender: sender, events: [
            e(12, 1_100_000, sender, .cancel),
        ])
        let afterCancel = entry(13, at: 1_200_000, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([cancelledBefore, afterCancel]).isEmpty)

        let cancelledAfter = entry(10, at: 1_000_000, durationS: 600, sender: sender, events: [
            e(14, 1_100_000, sender, .cancel),
        ])
        #expect(CountdownTimeline.voided([cancelledAfter, afterCancel]) == [13])
    }

    /// 1 ms before `end` is still void.
    @Test func countdownAfterFirstEndedByTimeIsValid() {
        let p = entry(10, at: 1_000_000, durationS: 600, sender: sender) // ends at 1_600_000
        let atEnd = entry(11, at: 1_600_000, durationS: 600, sender: ana)
        let beforeEnd = entry(11, at: 1_599_999, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([p, atEnd]).isEmpty)
        #expect(CountdownTimeline.voided([p, beforeEnd]) == [11])
    }

    @Test func extensionBeforeSecondSeqBlocksItAndAfterDoesNot() {
        let extendedBefore = entry(10, at: 1_000_000, durationS: 600, sender: sender, events: [
            e(11, 1_500_000, sender, .extend),
        ])
        let second = entry(12, at: 1_700_000, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([extendedBefore, second]) == [12])

        let extendedAfter = entry(10, at: 1_000_000, durationS: 600, sender: sender, events: [
            e(13, 1_500_000, sender, .extend),
        ])
        #expect(CountdownTimeline.voided([extendedAfter, second]).isEmpty)
    }

    @Test func voidCountdownsNeverBlock() {
        let entries = [
            entry(1, at: 100_000, durationS: 600, sender: sender, events: [e(5, 200_000, sender, .cancel)]),
            entry(2, at: 110_000, durationS: 600, sender: ana),
            entry(3, at: 120_000, durationS: 600, sender: ana),
            entry(6, at: 210_000, durationS: 600, sender: leo),
        ]
        #expect(CountdownTimeline.voided(entries) == [2, 3])
    }

    /// An unsent row an older build stored has no `unsent_seq`: it counts as unsent before the
    /// second.
    @Test func unsendBeforeVsAfterSecondSeqAndLegacyUnsent() {
        let unsentBefore = entry(10, at: 1_000_000, durationS: 600, sender: sender, events: [
            e(12, UInt64.max, sender, .unsend),
        ])
        let second = entry(13, at: 1_200_000, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([unsentBefore, second]).isEmpty)

        let unsentAfter = entry(10, at: 1_000_000, durationS: 600, sender: sender, events: [
            e(14, UInt64.max, sender, .unsend),
        ])
        #expect(CountdownTimeline.voided([unsentAfter, second]) == [13])

        let legacyUnsent = entry(10, at: 1_000_000, durationS: 600, sender: sender, unsentWithoutSeq: true)
        #expect(CountdownTimeline.voided([legacyUnsent, second]).isEmpty)

    }
}

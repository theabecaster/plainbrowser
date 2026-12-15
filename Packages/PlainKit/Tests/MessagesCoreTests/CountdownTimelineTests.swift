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

    /// T1: the end is the server's `at` plus the duration; nothing from a phone's clock.
    @Test func endComesFromServerTime() {
        let s = CountdownTimeline.fold(origin, events: [])
        #expect(s.end == end)
        #expect(s.phase(now: end - 1) == .running)
        #expect(s.phase(now: end) == .ended)
        #expect(s.remaining(now: end - 30_000) == 30_000)
    }

    /// T4: only instants; a day boundary or a zone means nothing to the fold.
    @Test func noCalendarMath() {
        let midnight = CountdownTimeline.Origin(seq: 1, at: 1_796_860_740_000, durationS: 120, sender: sender)
        #expect(CountdownTimeline.fold(midnight, events: []).end == 1_796_860_860_000)
    }

    /// T5, T7: stored after the end: ended, nothing runs.
    @Test func storedAfterEndIsEnded() {
        let s = CountdownTimeline.fold(origin, events: [])
        #expect(!s.isRunning(now: end + 5_000))
        #expect(s.remaining(now: end + 5_000) == 0)
    }

    /// T9: a +5 sent before zero and read after it reopens the countdown.
    @Test func lateExtensionReopens() {
        let s = CountdownTimeline.fold(origin, events: [e(11, end - 1_000, sender, .extend)])
        #expect(s.end == end + 300_000)
        #expect(s.phase(now: end + 10_000) == .running)
    }

    /// T10: a +5 sent at or after zero is refused.
    @Test func extensionAfterEndRefused() {
        let s = CountdownTimeline.fold(origin, events: [e(11, end, sender, .extend)])
        #expect(s.end == end)
        #expect(s.extensions == 0)
    }

    /// T11: a cancel sent before zero cancels, wherever it lands.
    @Test func lateCancelStillCancels() {
        let s = CountdownTimeline.fold(origin, events: [e(12, end - 1, sender, .cancel)])
        #expect(s.phase(now: end + 60_000) == .cancelled)
    }

    /// T12, T13: arrival order does not matter; `seq` does.
    @Test func orderIsSeqNotArrival() {
        let events = [e(14, 1_200_000, sender, .cancel), e(12, 1_100_000, sender, .extend), e(13, 1_150_000, ana, .reaction(.going))]
        let a = CountdownTimeline.fold(origin, events: events)
        let b = CountdownTimeline.fold(origin, events: events.reversed())
        #expect(a == b)
        #expect(a.extensions == 1 && a.terminal == .cancelled && a.answers[ana] == .going)
    }

    /// T14: one `seq` counts once; events at or below the countdown's `seq` never count.
    @Test func duplicateEventCountsOnce() {
        let s = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, sender, .extend), e(11, 1_100_000, sender, .extend), e(9, 1_100_000, sender, .extend),
            e(10, 1_100_000, sender, .extend),
        ])
        #expect(s.extensions == 1)
    }

    /// T17: unsend ends it from any state, even after the end or a cancel.
    @Test func unsendFromAnyState() {
        #expect(CountdownTimeline.fold(origin, events: [e(20, end + 999_999, sender, .unsend)]).terminal == .unsent)
        let cancelled = CountdownTimeline.fold(origin, events: [e(11, 1_100_000, sender, .cancel), e(12, 1_200_000, sender, .unsend)])
        #expect(cancelled.terminal == .unsent)
        // Only the sender's unsend counts.
        #expect(CountdownTimeline.fold(origin, events: [e(11, 1_100_000, ana, .unsend)]).terminal == nil)
    }

    /// T23: removing a change's bubble is not an event: the extension stands.
    @Test func changeBubbleRemovalKeepsEffect() {
        let s = CountdownTimeline.fold(origin, events: [e(11, 1_100_000, sender, .extend)])
        #expect(s.end == end + 300_000)
    }

    /// L1: a newer countdown by the same sender while this one runs replaces it (owner,
    /// 2026-12-15); after its end, or from anyone else, it does nothing.
    @Test func newerReplacesOlder() {
        #expect(CountdownTimeline.fold(origin, events: [e(15, 1_300_000, sender, .replacedBy)]).terminal == .replaced)
        #expect(CountdownTimeline.fold(origin, events: [e(15, end + 1, sender, .replacedBy)]).terminal == nil)
        #expect(CountdownTimeline.fold(origin, events: [e(15, 1_300_000, ana, .replacedBy)]).terminal == nil)
    }

    /// G4: changes only from the sender; answers never from the sender.
    @Test func onlySenderChangesNeverAnswers() {
        let s = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, ana, .extend), e(12, 1_100_000, ana, .cancel), e(13, 1_100_000, sender, .reaction(.going)),
        ])
        #expect(s.extensions == 0 && s.terminal == nil && s.answers.isEmpty)
    }

    /// L4: three extensions at most.
    @Test func atMostThreeExtensions() {
        let s = CountdownTimeline.fold(origin, events: (11...15).map { e(UInt64($0), 1_100_000, sender, .extend) })
        #expect(s.extensions == 3)
        #expect(s.end == end + 900_000)
    }

    /// L6, §13.2: the latest answer by `seq` wins; a plain reaction clears; after the end, frozen.
    @Test func latestAnswerWins() {
        let s = CountdownTimeline.fold(origin, events: [
            e(11, 1_100_000, ana, .reaction(.out)), e(12, 1_200_000, ana, .reaction(.late)), e(13, 1_300_000, ana, .reaction(.going)),
            e(14, 1_100_000, leo, .reaction(.going)), e(15, 1_200_000, leo, .reaction(nil)),
        ])
        #expect(s.answers == [ana: .going])
    }

    /// §13.2: answers freeze at the end and at a terminal state; later reactions change nothing.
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
    /// refused: it is checked against the end held at its own place.
    @Test func answerCheckedAgainstEndAtItsPlace() {
        let s = CountdownTimeline.fold(origin, events: [e(11, end + 1_000, ana, .reaction(.going)), e(12, end - 1_000, sender, .extend)])
        #expect(s.answers.isEmpty)
        #expect(s.extensions == 1)
    }

    /// L10: an old build's 👍 is a plain reaction.
    @Test func plainThumbIsNotAnAnswer() {
        let s = CountdownTimeline.fold(origin, events: [e(11, 1_100_000, ana, .reaction(.going)), e(12, 1_200_000, ana, .reaction(nil))])
        #expect(s.answers[ana] == nil)
    }

    /// No hourly cap (owner, 2026-12-15): five starts in an hour by one sender in one chat, each
    /// after the one before ended, are all kept.
    @Test func noHourlyCap() {
        let five = (1...5).map { i in
            entry(UInt64(i * 2), at: UInt64(i) * 60_000, durationS: 60, sender: sender, events: [e(UInt64(i * 2 + 1), UInt64(i) * 60_000 + 1_000, sender, .cancel)])
        }
        #expect(CountdownTimeline.voided(five).isEmpty)
    }

    /// S10: the longest countdown ends inside a Live Activity's 8 hours with the settle.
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

    /// Owner, 2026-12-14: a second countdown from another sender while one runs is void, and
    /// that void countdown does not block a later one after the first finishes.
    @Test func secondCountdownOtherSenderWhileRunningIsVoid() {
        let p = entry(10, at: 1_000_000, durationS: 600, sender: sender) // ends at 1_600_000
        let c = entry(11, at: 1_200_000, durationS: 600, sender: ana)    // starts while P runs -> void
        let d = entry(12, at: 1_600_000, durationS: 600, sender: leo)    // after P ends; C was void -> valid
        #expect(CountdownTimeline.voided([p, c, d]) == [11])
        // Arrival/input order does not matter; `seq` does.
        #expect(CountdownTimeline.voided([d, c, p]) == [11])
    }

    /// Owner, 2026-12-15: the same sender's second countdown while their first runs is kept and
    /// replaces the first ("you should be able to replace your own countdowns but not others").
    /// Fails on the 2026-12-14 code, which voided the second.
    @Test func sameSenderSecondWhileRunningReplacesTheFirst() {
        let first = entry(10, at: 1_000_000, durationS: 600, sender: sender)
        let second = entry(11, at: 1_200_000, durationS: 600, sender: sender)
        let kept = [first, second]
        #expect(CountdownTimeline.voided(kept).isEmpty)
        let replacing = CountdownTimeline.replacements(of: first, before: UInt64.max, in: kept)
        #expect(replacing == [e(11, 1_200_000, sender, .replacedBy)])
        let foldedFirst = CountdownTimeline.fold(origin, events: replacing)
        #expect(foldedFirst.terminal == .replaced)
        #expect(foldedFirst.phase(now: 1_200_000) == .replaced)
        // The second replaces nothing of its own.
        #expect(CountdownTimeline.replacements(of: second, before: UInt64.max, in: kept).isEmpty)
    }

    /// The group case: A's runs, B's start meanwhile is void, A replaces their own, and B's
    /// start during A's replacement is void too; once A's replacement is cancelled B's is kept.
    @Test func groupOthersBlockedOwnReplaces() {
        let a1 = entry(10, at: 1_000_000, durationS: 600, sender: sender)
        let b1 = entry(11, at: 1_100_000, durationS: 600, sender: ana)
        let a2 = entry(12, at: 1_200_000, durationS: 600, sender: sender, events: [e(14, 1_300_000, sender, .cancel)])
        let b2 = entry(13, at: 1_250_000, durationS: 600, sender: ana)
        let b3 = entry(15, at: 1_350_000, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([a1, b1, a2, b2, b3]) == [11, 13])
    }

    /// A replaced countdown no longer blocks: after the sender's replacement is cancelled, the
    /// first (replaced, its own end still ahead) does not void another sender's start.
    @Test func replacedCountdownDoesNotBlock() {
        let a1 = entry(10, at: 1_000_000, durationS: 3600, sender: sender)
        let a2 = entry(11, at: 1_100_000, durationS: 600, sender: sender, events: [e(12, 1_150_000, sender, .cancel)])
        let b1 = entry(13, at: 1_200_000, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([a1, a2, b1]).isEmpty)
    }

    /// Owner, 2026-12-14: a countdown after the first was cancelled (cancel `seq < second.seq`)
    /// is valid; a cancel at `seq > second.seq` does not retroactively unblock it.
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

    /// Owner, 2026-12-14: a countdown at or after the earlier countdown's `end` is valid; 1 ms
    /// before `end` is still void.
    @Test func countdownAfterFirstEndedByTimeIsValid() {
        let p = entry(10, at: 1_000_000, durationS: 600, sender: sender) // ends at 1_600_000
        let atEnd = entry(11, at: 1_600_000, durationS: 600, sender: ana)
        let beforeEnd = entry(11, at: 1_599_999, durationS: 600, sender: ana)
        #expect(CountdownTimeline.voided([p, atEnd]).isEmpty)
        #expect(CountdownTimeline.voided([p, beforeEnd]) == [11])
    }

    /// Owner, 2026-12-14: a +5 extension with `seq < second.seq` extends P's end for the running
    /// check; an extension with `seq > second.seq` does not.
    @Test func extensionBeforeSecondSeqBlocksItAndAfterDoesNot() {
        // Base end is 1_600_000; +5 min extends end to 1_900_000.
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

    /// Countdowns voided because another sender's was running never replace or block anything.
    @Test func voidCountdownsNeverBlock() {
        let entries = [
            entry(1, at: 100_000, durationS: 600, sender: sender, events: [e(5, 200_000, sender, .cancel)]),
            // Attempts by Ana while the sender's runs: void.
            entry(2, at: 110_000, durationS: 600, sender: ana),
            entry(3, at: 120_000, durationS: 600, sender: ana),
            // After the cancel: Leo's is kept, the void ones never blocked it.
            entry(6, at: 210_000, durationS: 600, sender: leo),
        ]
        #expect(CountdownTimeline.voided(entries) == [2, 3])
    }

    /// Owner, 2026-12-14: an unsend with `seq < second.seq` ends P and allows the second; an
    /// unsend with `seq > second.seq` keeps the second void; a legacy unsent row with no stored
    /// `unsent_seq` counts as unsent before the second (not blocking).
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

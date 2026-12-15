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

    /// L1 (legacy): `fold` still understands stored `.replacedBy` events even though the engine
    /// stopped producing them on 2026-12-14 (one running countdown per chat).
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

    /// L3: four an hour per sender per chat, a rolling window by `at`, over the non-void ones.
    @Test func hourlyCapRolling() {
        let h = MessagesRules.hourMs
        let five = (1...5).map { (seq: UInt64($0), at: UInt64($0) * 60_000) }
        #expect(CountdownTimeline.overCap(five) == [5])
        // The first leaves the window an hour after it: the next one fits.
        let later: [(seq: UInt64, at: UInt64)] = Array(five.prefix(4)) + [(seq: UInt64(6), at: UInt64(60_000) + h)]
        #expect(CountdownTimeline.overCap(later).isEmpty)
        // A void one does not count toward the next.
        let six: [(seq: UInt64, at: UInt64)] = five + [(seq: UInt64(6), at: UInt64(6 * 60_000))]
        #expect(CountdownTimeline.overCap(six) == [5, 6])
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

    /// Owner, 2026-12-14: the same sender's second countdown while their first runs is void, and
    /// the first keeps running (not replaced).
    @Test func sameSenderSecondWhileRunningIsVoidAndFirstKeepsRunning() {
        let first = entry(10, at: 1_000_000, durationS: 600, sender: sender)
        let second = entry(11, at: 1_200_000, durationS: 600, sender: sender)
        #expect(CountdownTimeline.voided([first, second]) == [11])
        let foldedFirst = CountdownTimeline.fold(origin, events: [])
        #expect(foldedFirst.phase(now: 1_200_000) == .running)
        #expect(foldedFirst.terminal == nil)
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

    /// Owner, 2026-12-14 + §14 L3: countdowns voided because another was running do not count
    /// toward the sender's 4-per-hour cap, and the 5th non-void one in an hour is still void.
    @Test func voidCountdownsDoNotCountTowardHourlyCap() {
        let entries = [
            // #1 valid, cancelled at seq 5.
            entry(1, at: 100_000, durationS: 600, sender: sender, events: [e(5, 200_000, sender, .cancel)]),
            // Three attempts while #1 runs -> all void; must not burn the hourly cap.
            entry(2, at: 110_000, durationS: 600, sender: sender),
            entry(3, at: 120_000, durationS: 600, sender: sender),
            entry(4, at: 130_000, durationS: 600, sender: sender),
            // #2, #3, #4 valid after each prior one cancels.
            entry(6, at: 210_000, durationS: 600, sender: sender, events: [e(7, 215_000, sender, .cancel)]),
            entry(8, at: 220_000, durationS: 600, sender: sender, events: [e(9, 225_000, sender, .cancel)]),
            entry(10, at: 230_000, durationS: 600, sender: sender, events: [e(11, 235_000, sender, .cancel)]),
            // #5 within the hour -> void by hourly cap even though #4 was cancelled.
            entry(12, at: 240_000, durationS: 600, sender: sender),
        ]
        #expect(CountdownTimeline.voided(entries) == [2, 3, 4, 12])
    }

    /// The server stamps `at` before it takes the conversation's lock, so an earlier `seq` can
    /// carry a later `at`; the server counts every start logged since the cutoff. A start with
    /// an earlier seq and a later `at` therefore counts toward the fifth's hour (Codex review,
    /// countdown-activity-v2 r1). Fails on the old code, which skipped it as `at > C.at`.
    @Test func earlierSeqWithLaterAtCountsTowardHourlyCap() {
        let entries = [
            entry(1, at: 100_000, durationS: 600, sender: sender, events: [e(2, 101_000, sender, .cancel)]),
            entry(3, at: 110_000, durationS: 600, sender: sender, events: [e(4, 111_000, sender, .cancel)]),
            entry(5, at: 120_000, durationS: 600, sender: sender, events: [e(6, 121_000, sender, .cancel)]),
            // Fourth by seq, its `at` a hair after the fifth's.
            entry(7, at: 130_002, durationS: 600, sender: sender, events: [e(8, 130_003, sender, .cancel)]),
            entry(9, at: 130_001, durationS: 600, sender: sender),
        ]
        #expect(CountdownTimeline.voided(entries) == [9])
    }

    /// Owner, 2026-12-14: an unsend with `seq < second.seq` ends P and allows the second; an
    /// unsend with `seq > second.seq` keeps the second void; a legacy unsent row with no stored
    /// `unsent_seq` counts as unsent before the second (not blocking) while still counting toward
    /// the sender's hourly cap.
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

        // Four legacy unsent countdowns still fill the sender's hourly cap, so the 5th is void.
        let fiveLegacy = [
            entry(1, at: 100_000, durationS: 600, sender: sender, unsentWithoutSeq: true),
            entry(2, at: 110_000, durationS: 600, sender: sender, unsentWithoutSeq: true),
            entry(3, at: 120_000, durationS: 600, sender: sender, unsentWithoutSeq: true),
            entry(4, at: 130_000, durationS: 600, sender: sender, unsentWithoutSeq: true),
            entry(5, at: 140_000, durationS: 600, sender: sender),
        ]
        #expect(CountdownTimeline.voided(fiveLegacy) == [5])
    }
}

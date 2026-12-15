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

    /// L1: a newer countdown by the same sender replaces this one while it runs, not after.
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
}

import Foundation
@testable import Messages
import PlainShared
import Testing

/// A countdown card's answer waits visibly (countdown-answer-pending, owner 2026-12-19): the card
/// shows the tapped answer waiting before any work starts, taps meanwhile do nothing, and the card
/// then settles (taken) or shows the failed mark and goes back (refused).
@MainActor
@Suite struct CountdownCardAnswerFlowTests {
    /// A card that records every state drawn on it.
    @MainActor
    final class FakeCard: CountdownCardAnswerSurface {
        var state: CountdownActivityAttributes.ContentState? = .init(e: 2_000, z: 0, w: 1_000, d: 3)
        var drawn: [CountdownActivityAttributes.ContentState] = []

        func mark(
            key: String, accountTag: String?,
            _ change: @escaping @Sendable (CountdownActivityAttributes.ContentState) -> CountdownActivityAttributes.ContentState?
        ) async -> CountdownActivityAttributes.ContentState? {
            guard key == "k", accountTag == "tag", let state, let next = change(state), next != state else { return nil }
            self.state = next
            drawn.append(next)
            return next
        }
    }

    /// A clock the test moves.
    final class Clock: @unchecked Sendable {
        var seconds: Double = 500
    }

    private func flow(_ card: FakeCard, clock: Clock = Clock(), pauses: PauseLog<[Double]> = PauseLog([])) -> CountdownCardAnswerFlow {
        CountdownCardAnswerFlow(
            surface: card, now: { Date(timeIntervalSince1970: clock.seconds) },
            pause: { pauses.value.append($0); clock.seconds += $0 }
        )
    }

    @Test func theTappedAnswerWaitsBeforeTheWorkStarts() async {
        let card = FakeCard()
        let flow = flow(card)
        var seenAtWork: CountdownActivityAttributes.ContentState?
        let outcome = await flow.answer(key: "k", answer: "late", accountTag: "tag") {
            seenAtWork = card.state
            return .taken
        }
        #expect(outcome == .taken)
        #expect(seenAtWork?.p == "late", "the card shows the answer waiting before any work")
        #expect(seenAtWork?.t == 500)
        // Its own stamp and the rest of its state are kept: never ahead of the server's.
        #expect(seenAtWork?.w == 1_000 && seenAtWork?.e == 2_000 && seenAtWork?.d == 3)
        #expect(card.state?.p == nil && card.state?.t == nil && card.state?.f == nil, "settled after it was taken")
    }

    @Test func aTapWhileOneWaitsDoesNothing() async {
        let card = FakeCard()
        let flow = flow(card)
        var works = 0
        var second: CountdownCardAnswerFlow.Outcome??
        _ = await flow.answer(key: "k", answer: "in", accountTag: "tag") {
            works += 1
            #expect(flow.isWaiting("k"))
            // The same answer again, and another one, while the first waits.
            second = await flow.answer(key: "k", answer: "in", accountTag: "tag") { works += 1; return .taken }
            let third = await flow.answer(key: "k", answer: "out", accountTag: "tag") { works += 1; return .taken }
            #expect(third == nil)
            #expect(card.state?.p == "in", "the waiting answer stays as it was")
            return .taken
        }
        #expect(second == .some(nil))
        #expect(works == 1, "taps during the wait never reach the work")
        #expect(!flow.isWaiting("k"))
        #expect(card.drawn.map(\.d).contains(4), "an ignored tap draws the card again (a toggle drew itself on)")
    }

    @Test func aTapMadeDuringAWaitIsIgnoredHoweverLateAndATapAfterAnswers() async {
        let card = FakeCard()
        let flow = flow(card)
        _ = await flow.answer(key: "k", answer: "in", accountTag: "tag") { .taken }
        // Made on the card while it waited, handed to Plain after the wait ended.
        await flow.ignore(key: "k", accountTag: "tag")
        #expect(card.state?.p == nil && card.state?.d == 4, "drawn again, nothing answered")
        let next = await flow.answer(key: "k", answer: "out", accountTag: "tag") { .taken }
        #expect(next == .taken, "a tap on the settled card is a new answer")
    }

    @Test func aRefusedAnswerShowsTheFailedMarkThenGoesBack() async {
        let card = FakeCard()
        let pauses = PauseLog<[Double]>([])
        let flow = flow(card, pauses: pauses)
        let outcome = await flow.answer(key: "k", answer: "late", accountTag: "tag") { .refused }
        #expect(outcome == .refused)
        #expect(card.drawn.map(\.p) == ["late", nil, nil])
        #expect(card.drawn.map(\.f) == [nil, "late", nil], "waiting, then the failed mark, then the card as it was")
        #expect(card.drawn.map(\.w) == [1_000, 1_000, 1_000], "always at the card's own stamp")
        #expect(pauses.value == [CountdownCardStyle.failedSeconds])
        #expect(card.state == CountdownActivityAttributes.ContentState(e: 2_000, z: 0, w: 1_000, d: 3))
    }

    @Test func aCardThePassAlreadyDrewIsNotDrawnAgain() async {
        let card = FakeCard()
        let flow = flow(card)
        _ = await flow.answer(key: "k", answer: "in", accountTag: "tag") {
            // The runner's update, built from the record, carries no marks.
            card.state = .init(e: 2_000, z: 0, w: 1_000, d: 4)
            return .taken
        }
        #expect(card.drawn.count == 1, "only the waiting draw; the pass's own draw settled it")
    }

    @Test func noCardMeansNoDrawButTheWorkStillRuns() async {
        let card = FakeCard()
        card.state = nil
        let flow = flow(card)
        var ran = false
        let outcome = await flow.answer(key: "k", answer: "in", accountTag: "tag") { ran = true; return .taken }
        #expect(ran && outcome == .taken && card.drawn.isEmpty)
    }

    @Test func aNewerTapsWaitIsNotClearedByAnOlderFailure() async {
        let card = FakeCard()
        let pauses = PauseLog<[Double]>([])
        let flow = CountdownCardAnswerFlow(surface: card, now: { Date(timeIntervalSince1970: 500) }, pause: { _ in
            // During the failed mark's moment, a new tap starts waiting.
            card.state = CountdownCardPending.pending(card.state!, answer: "in", since: 501)
            pauses.value.append(0)
        })
        _ = await flow.answer(key: "k", answer: "late", accountTag: "tag") { .refused }
        #expect(card.state?.p == "in", "the newer wait stays")
    }

    @Test func anOlderRefusalNeverClearsANewerOnesMark() async {
        let card = FakeCard()
        let flow = CountdownCardAnswerFlow(surface: card, now: { Date(timeIntervalSince1970: 500) }, pause: { _ in
            // Meanwhile the same answer was refused again, later.
            card.state = CountdownCardPending.failed(card.state!, answer: "late", at: 503)
        })
        _ = await flow.answer(key: "k", answer: "late", accountTag: "tag") { .refused }
        #expect(card.state?.f == "late" && card.state?.t == 503, "the newer refusal's mark stays")
    }

    @Test(arguments: [
        // answer, chosen, pending, failed, look
        ("in", nil, nil, nil, CountdownCardChipLook.open),
        ("in", "in", nil, nil, .chosen),
        ("late", "in", nil, nil, .quiet),
        ("late", "in", "late", nil, .pending),
        ("in", "in", "late", nil, .calm),
        ("out", nil, "late", nil, .calm),
        ("late", "in", nil, "late", .failed),
        ("in", "in", nil, "late", .chosen),
        ("out", nil, nil, "late", .open),
    ] as [(String, String?, String?, String?, CountdownCardChipLook)])
    func eachAnswersLook(_ c: (String, String?, String?, String?, CountdownCardChipLook)) {
        #expect(CountdownCardPending.look(of: c.0, chosen: c.1, pending: c.2, failed: c.3) == c.4)
    }

    @Test func theMarksRoundTripAndBadOnesAreDropped() throws {
        var state = CountdownActivityAttributes.ContentState(e: 10, z: 0, w: 5)
        state = CountdownCardPending.pending(state, answer: "out", since: 7.5)
        let back = try JSONDecoder().decode(CountdownActivityAttributes.ContentState.self, from: JSONEncoder().encode(state))
        #expect(back.p == "out" && back.t == 7.5 && back.f == nil)
        let odd = Data(#"{"e":10,"p":"maybe","f":3,"t":"x"}"#.utf8)
        let dropped = try JSONDecoder().decode(CountdownActivityAttributes.ContentState.self, from: odd)
        #expect(dropped.p == nil && dropped.f == nil && dropped.t == nil && dropped.e == 10)
        // What the server sends never carries them.
        let plain = try JSONDecoder().decode(CountdownActivityAttributes.ContentState.self, from: Data(#"{"e":10,"z":0,"w":5}"#.utf8))
        #expect(plain.p == nil && plain.t == nil && plain.f == nil)
        let encoded = try #require(String(data: JSONEncoder().encode(CountdownCardPending.settled(state)), encoding: .utf8))
        #expect(!encoded.contains("\"p\"") && !encoded.contains("\"t\"") && !encoded.contains("\"f\""))
    }

    @Test func theBarFillsFromTheTap() {
        let range = CountdownCardPending.barInterval(since: 100)
        #expect(range.lowerBound.timeIntervalSince1970 == 100)
        #expect(range.upperBound.timeIntervalSince1970 == 100 + CountdownCardStyle.pendingSeconds)
    }
}

final class PauseLog<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

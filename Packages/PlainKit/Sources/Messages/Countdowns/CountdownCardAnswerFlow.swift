import Foundation
import PerfSignposts
import PlainShared

// A countdown card's answer from the tap to the card showing it (countdown-answer-pending, owner
// 2026-12-19). The card is drawn only from its content state and record, and the work an answer
// needs (Messages started, the effects pass, the card's own update) takes a second or more, so
// Plain first redraws the card with the answer waiting, takes it, then settles the card or shows
// the failed mark. docs/decisions.md, "A countdown answer waits visibly".

/// The card as the flow sees it: Plain's card updates (`CountdownActivityKitCore.mark`) in the app,
/// a fake in tests.
@MainActor
public protocol CountdownCardAnswerSurface: AnyObject {
    /// Draws `change` of the live card for `key` under `accountTag`, ordered with every other update
    /// of it, at its own stamp; `change` returns nil to leave it as it is. The drawn state, or nil.
    @discardableResult
    func mark(
        key: String, accountTag: String?,
        _ change: @escaping @Sendable (CountdownActivityAttributes.ContentState) -> CountdownActivityAttributes.ContentState?
    ) async -> CountdownActivityAttributes.ContentState?
}

@MainActor
public final class CountdownCardAnswerFlow {
    /// Whether the work took the answer.
    public enum Outcome: Sendable, Equatable {
        case taken
        case refused
    }

    private let surface: any CountdownCardAnswerSurface
    private let now: () -> Date
    private let pause: (Double) async -> Void
    private var waiting: Set<String> = []

    public init(
        surface: any CountdownCardAnswerSurface,
        now: @escaping () -> Date = Date.init,
        pause: @escaping (Double) async -> Void = { seconds in try? await Task.sleep(for: .seconds(seconds)) }
    ) {
        self.surface = surface
        self.now = now
        self.pause = pause
    }

    /// Whether an answer on `key` is waiting now.
    public func isWaiting(_ key: String) -> Bool { waiting.contains(key) }

    /// Runs one tap: nil when an answer on the same card was still waiting (the tap does nothing,
    /// so taps cannot pile up), else what `take` returned. A tap on a card drawn while an answer
    /// waited reaches Plain as `ignore`, however late, so it never becomes an answer. The card shows `answer` waiting before `take` starts;
    /// after it, the card as its record draws it (taken) or the failed mark for
    /// `CountdownCardStyle.failedSeconds`, then the card as it was (refused).
    @discardableResult
    public func answer(
        key: String, answer: String, accountTag: String?, take: () async -> Outcome
    ) async -> Outcome? {
        let id = Signposts.signposter.makeSignpostID()
        let tapped = now()
        guard !waiting.contains(key) else {
            await ignore(key: key, accountTag: accountTag)
            return nil
        }
        waiting.insert(key)
        let interval = Signposts.signposter.beginInterval(Signposts.messagesCountdownAnswerPending, id: id)
        let since = tapped.timeIntervalSince1970
        await surface.mark(key: key, accountTag: accountTag) { CountdownCardPending.pending($0, answer: answer, since: since) }
        let outcome = await take()
        let refusedAt = now().timeIntervalSince1970
        switch outcome {
        case .taken:
            // The pass may already have drawn the record (which clears the wait).
            await surface.mark(key: key, accountTag: accountTag) { state in
                state.p != nil || state.t != nil || state.f != nil ? CountdownCardPending.settled(state) : nil
            }
            Signposts.signposter.endInterval(Signposts.messagesCountdownAnswerPending, interval, "taken")
        case .refused:
            await surface.mark(key: key, accountTag: accountTag) { CountdownCardPending.failed($0, answer: answer, at: refusedAt) }
            Signposts.signposter.endInterval(Signposts.messagesCountdownAnswerPending, interval, "refused")
        }
        // The wait ends with the settled card: a tap on it now is a new answer.
        waiting.remove(key)
        if outcome == .refused {
            await pause(CountdownCardStyle.failedSeconds)
            // Only the mark this tap left goes; a newer tap's wait or mark stays.
            let mine = CountdownCardPending.validAnswer(answer)
            await surface.mark(key: key, accountTag: accountTag) { state in
                state.f == mine && state.t == refusedAt && state.p == nil ? CountdownCardPending.settled(state) : nil
            }
        }
        return outcome
    }

    /// A tap made while an answer waited: nothing is answered. Its toggle drew itself on, so the
    /// card is drawn again as Plain has it.
    public func ignore(key: String, accountTag: String?) async {
        Signposts.signposter.emitEvent(Signposts.messagesCountdownAnswerPending, "ignored")
        await surface.mark(key: key, accountTag: accountTag) { state in
            var next = state
            next.d = (state.d ?? 0) &+ 1
            return next
        }
    }
}

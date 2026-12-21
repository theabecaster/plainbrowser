import Foundation

// An answer tapped on a countdown card, from the tap to the card showing it (countdown-answer-pending,
// owner 2026-12-19: "I press the button and it doesn't feel like I did anything ... a regular user
// will keep tapping the same button"). The card is drawn from its content state, so the waiting
// answer travels there (`ContentState.p`, `t`, `f`), set by Plain the moment the tap reaches it.
// docs/decisions.md, "A countdown answer waits visibly".

/// How one answer on the card looks.
public enum CountdownCardChipLook: Equatable, Sendable {
    /// Nothing chosen yet: every answer a plain button.
    case open
    /// This person's answer.
    case chosen
    /// Another answer is chosen: an outline.
    case quiet
    /// Tapped, and Plain is taking it: the held press and a bar that fills by itself.
    case pending
    /// Another answer is waiting: this one steps back.
    case calm
    /// Plain could not take it: the Coral mark, for a moment.
    case failed
}

public enum CountdownCardPending {
    /// The answers a card can carry ("in", "late", "out"); anything else is dropped.
    public static let answers: Set<String> = ["in", "late", "out"]

    public static func validAnswer(_ raw: String?) -> String? {
        guard let raw, answers.contains(raw) else { return nil }
        return raw
    }

    /// The look of `answer` on a card whose record says `chosen`, while `pending` waits or after
    /// `failed` was refused. A waiting answer wins over everything; a failed one shows only on
    /// itself, the others as the record has them.
    public static func look(of answer: String, chosen: String?, pending: String?, failed: String?) -> CountdownCardChipLook {
        if let pending { return answer == pending ? .pending : .calm }
        if let failed, answer == failed { return .failed }
        guard let chosen else { return .open }
        return answer == chosen ? .chosen : .quiet
    }

    /// The card's state with `answer` waiting since `since` (Unix seconds): any earlier failed
    /// mark goes.
    public static func pending(
        _ state: CountdownActivityAttributes.ContentState, answer: String, since: Double
    ) -> CountdownActivityAttributes.ContentState {
        var next = state
        next.p = validAnswer(answer)
        next.t = since
        next.f = nil
        return next
    }

    /// The card's state with `answer` refused at `at` (Unix seconds, so only this refusal's own
    /// clearing takes it away): the wait ends and the failed mark shows.
    public static func failed(
        _ state: CountdownActivityAttributes.ContentState, answer: String, at: Double? = nil
    ) -> CountdownActivityAttributes.ContentState {
        var next = settled(state)
        next.f = validAnswer(answer)
        next.t = at
        return next
    }

    /// The card's state with no wait and no mark: as its record draws it.
    public static func settled(_ state: CountdownActivityAttributes.ContentState) -> CountdownActivityAttributes.ContentState {
        var next = state
        next.p = nil
        next.t = nil
        next.f = nil
        return next
    }

    /// The span the waiting bar fills over, from the tap.
    public static func barInterval(since: Double?, now: Date = Date()) -> ClosedRange<Date> {
        let start = since.map { Date(timeIntervalSince1970: $0) } ?? now
        return start...start.addingTimeInterval(CountdownCardStyle.pendingSeconds)
    }
}

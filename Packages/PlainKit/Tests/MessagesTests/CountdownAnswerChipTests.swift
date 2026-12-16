import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A countdown's answer shows once (fix-seen-face-twice rule 3, fix-answers-followup): the
/// reaction an answer travels as (👍 In, ⏳ Late, 👎 Can't; older builds show it as a chip) is not
/// a chip too; a reaction sent after the countdown settled is a reaction; the user's own answer on
/// its way counts from the tap.
@Suite struct CountdownAnswerChipTests {
    let me = "00000000-0000-0000-0000-0000000000aa"
    let ana = "00000000-0000-0000-0000-000000000001"
    let leo = "00000000-0000-0000-0000-000000000002"
    let answerClient = ID16(hi: 1, lo: 1)
    let laterClient = ID16(hi: 2, lo: 2)

    func person(_ id: String) -> MessageItem.Sender { .init(accountID: id, handle: nil, name: id, isMe: id == me) }

    func countdown(_ answers: [(String, CountdownAnswer)], phase: MessageCountdown.Phase = .running, mine: Bool = true, myAnswer: CountdownAnswer? = nil) -> MessageCountdown {
        MessageCountdown(
            key: "k", phase: phase, end: Date(), durationS: 600, extensions: 0,
            answers: answers.map { .init(person: person($0.0), answer: $0.1) }, myAnswer: myAnswer, isMine: mine
        )
    }

    /// The fold's confirmed answers are the countdown's own, unless `folded` says otherwise.
    func isAnswer(_ account: String, _ emoji: String, _ client: ID16?, _ c: MessageCountdown, counted: Set<ID16>? = nil,
                  folded: [String: CountdownAnswer]? = nil) -> Bool {
        let confirmed = folded ?? Dictionary(c.answers.map { ($0.person.accountID, $0.answer) }, uniquingKeysWith: { a, _ in a })
        return MessagesEngine.isAnswerReaction(
            account: account, emoji: emoji, client: client, of: c, counted: counted ?? [answerClient],
            folded: Dictionary(confirmed.compactMap { k, v in ID16(uuidString: k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a }), me: me
        )
    }

    /// A change In to Late still on its way (shown Late, stored 👍 counted as In): the old 👍
    /// stays hidden, matched against the confirmed answer.
    @Test func aPendingChangeKeepsTheOldReactionHidden() {
        let shown = countdown([(me, .late)], mine: false, myAnswer: .late)
        #expect(isAnswer(me, "👍", answerClient, shown, folded: [me: .going]))
    }

    /// The reaction the fold counted as Ana's In is her answer: no chip, running or settled.
    @Test func theAnswersOwnReactionIsNoChip() {
        for phase in [MessageCountdown.Phase.running, .ended, .cancelled, .replaced] {
            #expect(isAnswer(ana, "👍", answerClient, countdown([(ana, .going)], phase: phase)), "\(phase)")
        }
    }

    /// Finding 1: after it ended, Ana reacts ❤️ then 👍 from the menu: a new reaction, not
    /// counted by the fold, so it shows, though her old answer was In.
    @Test func aReactionAfterTheEndIsAReaction() {
        for phase in [MessageCountdown.Phase.ended, .cancelled, .replaced] {
            #expect(!isAnswer(ana, "👍", laterClient, countdown([(ana, .going)], phase: phase)), "\(phase)")
        }
    }

    /// Other reactions stay, and the same emoji from someone whose answer is another.
    @Test func otherReactionsStay() {
        #expect(!isAnswer(ana, "😂", answerClient, countdown([(ana, .going)])))
        #expect(!isAnswer(leo, "👍", answerClient, countdown([(leo, .out)])), "Leo's answer is Can't")
        #expect(!isAnswer(ana, "👍", nil, countdown([(ana, .going)])), "no client: never taken for an answer")
        #expect(!isAnswer(ana, "👍", answerClient, countdown([])), "nobody answered")
    }

    /// Finding 3: the user's own answer on its way (not counted yet) counts from the tap while it
    /// runs; once settled the fold decides.
    @Test func theUsersPendingAnswer() {
        let pending = countdown([], mine: false, myAnswer: .going)
        #expect(isAnswer(me, "👍", laterClient, pending, counted: []))
        #expect(!isAnswer(me, "⏳", laterClient, pending, counted: []), "another emoji is a reaction")
        #expect(!isAnswer(me, "👍", laterClient, countdown([], phase: .ended, mine: false, myAnswer: .going), counted: []))
    }
}

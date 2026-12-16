import Foundation
@testable import Messages
import MessagesCore
import Testing

/// A countdown's answer shows once (fix-seen-face-twice, rule 3): the reaction an answer travels
/// with (👍 for In, ⏳ for Late, 👎 for Can't; older builds show it as a chip) leaves the chips of
/// the person who answered; other reactions stay.
@Suite struct CountdownAnswerChipTests {
    let me = "00000000-0000-0000-0000-0000000000AA"
    let ana = "00000000-0000-0000-0000-000000000001"
    let leo = "00000000-0000-0000-0000-000000000002"
    let sam = "00000000-0000-0000-0000-000000000003"

    func person(_ id: String, isMe: Bool = false) -> MessageItem.Sender { .init(accountID: id, handle: nil, name: id, isMe: isMe) }

    func countdown(_ answers: [(String, CountdownAnswer)], mine: Bool = true, myAnswer: CountdownAnswer? = nil) -> MessageCountdown {
        MessageCountdown(
            key: "k", phase: .running, end: Date(), durationS: 600, extensions: 0,
            answers: answers.map { .init(person: person($0.0, isMe: $0.0 == me), answer: $0.1) }, myAnswer: myAnswer, isMine: mine
        )
    }

    @Test func theAnswersOwnReactionGoes() {
        let reactions: [MessageItem.Reaction] = [
            .init(emoji: "👍", count: 2, includesMe: false, senders: [ana, sam]),
            .init(emoji: "😂", count: 1, includesMe: false, senders: [ana]),
            .init(emoji: "⏳", count: 1, includesMe: false, senders: [leo]),
        ]
        // Ana answered In (her 👍 is the answer), Leo Late (his ⏳); Sam's 👍 is only a reaction.
        let shown = MessagesEngine.withoutAnswers(reactions, of: countdown([(ana, .going), (leo, .late)]), me: me)
        #expect(shown.map(\.emoji) == ["👍", "😂"])
        #expect(shown[0].senders == [sam] && shown[0].count == 1)
        #expect(shown[1].senders == [ana], "her other reaction stays")
    }

    @Test func theSameEmojiFromAnotherAnswerStays() {
        // Leo answered Can't; his 👍 is a reaction, not his answer.
        let reactions: [MessageItem.Reaction] = [.init(emoji: "👍", count: 1, includesMe: false, senders: [leo])]
        let shown = MessagesEngine.withoutAnswers(reactions, of: countdown([(leo, .out)]), me: me)
        #expect(shown == reactions)
    }

    @Test func theUsersOwnAnswerOnAReceivedCountdown() {
        let reactions: [MessageItem.Reaction] = [.init(emoji: "⏳", count: 1, includesMe: true, senders: [me.lowercased()])]
        let shown = MessagesEngine.withoutAnswers(reactions, of: countdown([], mine: false, myAnswer: .late), me: me)
        // No chip (count 0), but the menus still know the user's emoji.
        #expect(shown.map(\.count) == [0])
        #expect(shown.first?.includesMe == true)
    }

    /// Changed from In to Late: the new reaction (⏳) is the answer; a 👍 from the user would be a
    /// reaction again, but one person has one reaction, so it is gone.
    @Test func aChangedAnswerFollows() {
        let reactions: [MessageItem.Reaction] = [.init(emoji: "⏳", count: 2, includesMe: false, senders: [ana, leo])]
        let shown = MessagesEngine.withoutAnswers(reactions, of: countdown([(ana, .late), (leo, .going)]), me: me)
        #expect(shown.first?.senders == [leo], "Leo's ⏳ is not his answer (In)")
        #expect(shown.first?.count == 1)
    }

    @Test func nobodyAnsweredKeepsEveryChip() {
        let reactions: [MessageItem.Reaction] = [.init(emoji: "👍", count: 1, includesMe: false, senders: [ana])]
        #expect(MessagesEngine.withoutAnswers(reactions, of: countdown([]), me: me) == reactions)
    }
}

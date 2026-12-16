#if os(iOS)
import os
import PerfSignposts
import UIKit

/// Who reacted with what (reaction-who): a tap on a message's reactions opens the reactions' card
/// (`ChatReactionsCard`) out of the pill. The people are read when it opens and again whenever the
/// message's reactions change while it shows; never for the rows, so scrolling costs nothing more.
/// It closes when its message goes, is unsent, hidden or covered, or has no reaction left.
extension ConversationViewController {
    /// `pill`: the reactions' pill; `focus`: the message's bubble or photo; both in `view`'s
    /// coordinates.
    func showReactions(for message: ChatMessage, pill: CGRect, focus: CGRect) {
        reactionsCard?.dismiss(animated: false)
        let me = model.me
        let countdown = message.countdown != nil
        let card = ChatReactionsCard(ChatReactors(message.reactions, me: me, countdown: countdown))
        card.onRemove = { [weak self] emoji in
            guard let self, let current = self.model.messages(in: self.conversationID).first(where: { $0.id == message.id }) else { return }
            self.removeReaction(emoji, from: current)
        }
        card.onDismiss = { [weak self, weak card] in
            guard let self, self.reactionsCard === card else { return }
            self.reactionsCard = nil
        }
        reactionsCard = card
        card.show(from: pill, message: focus, in: view, own: message.isOwn)
        let id = message.id
        let conversation = conversationID
        MessagesObservation.track(card) { [weak self, weak card] in
            guard let self, let card, card.superview != nil else { return }
            guard let current = self.model.messages(in: conversation).first(where: { $0.id == id }),
                  current.kind == .message, !current.isHidden, !current.isCovered,
                  current.reactions.contains(where: { $0.count > 0 })
            else { return card.dismiss(animated: true) }
            // Only a change of the reactions reads the people again.
            guard card.watched != current.reactions else { return }
            card.watched = current.reactions
            card.asks += 1
            let ask = card.asks
            Task { @MainActor [weak self, weak card] in
                guard let self else { return }
                let found = await self.model.reactors(of: current, in: conversation)
                guard let card, ask == card.asks, card.superview != nil else { return }
                let list = ChatReactors(found, me: me, countdown: countdown)
                if ask == 1 { Signposts.signposter.emitEvent(Signposts.messagesReactionsCard, "\(list.rows.count)") }
                card.update(list)
            }
        }
    }

    /// The user's own reaction taken back from the card: on a countdown that is still running and
    /// not theirs, its answer goes back (as Answers' did); any other, the reaction.
    private func removeReaction(_ emoji: String, from message: ChatMessage) {
        if let c = message.countdown, !c.isMine, c.isRunning(at: Date()), c.myAnswer?.emoji == emoji {
            answerCountdown(nil, on: message)
        } else {
            Signposts.signposter.emitEvent(Signposts.messagesReact, "\(emoji)")
            model.toggleReaction(emoji, on: message.id, in: conversationID)
        }
    }
}
#endif

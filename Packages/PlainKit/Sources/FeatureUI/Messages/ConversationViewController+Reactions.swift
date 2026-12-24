#if os(iOS)
import os
import PerfSignposts
import UIKit

/// Who reacted with what (reaction-who): a tap on a message's reactions opens the reactions' card
/// (`ChatReactionsCard`) out of the pill. The people are read when it opens and again whenever the
/// message's reactions change while it shows; never for the rows, so scrolling costs nothing more.
/// It closes when its message goes, is unsent, hidden or covered, or has no reaction left.
extension ConversationViewController {
    /// Each tap on the reactions and what its read found, so a card that does not open says why.
    nonisolated static let reactionsLog = Logger(subsystem: Signposts.subsystem, category: "reactions")

    /// `pill`: the reactions' pill; `focus`: the message's bubble or photo; both in `view`'s
    /// coordinates. The card shows once its people are read (one indexed read, off the main
    /// thread), so it never opens empty or with a name that is about to change.
    func showReactions(for message: ChatMessage, pill: CGRect, focus: CGRect) {
        reactionsCard?.dismiss(animated: false)
        Self.reactionsLog.debug("reactions tap: \(message.reactions.count, privacy: .public) emoji, \(message.reactions.reduce(0) { $0 + $1.count }, privacy: .public) in all")
        // From the tap to the card's first frame (its people read first): the signpost, and in
        // Debug builds the card's value in ms, which the UI test reports.
        let opening = Signposts.signposter.beginInterval(Signposts.messagesReactionsOpen)
        let tapped = ContinuousClock.now
        let me = model.me
        let countdown = message.countdown != nil
        let card = ChatReactionsCard(ChatReactors(groups: []))
        let id = message.id
        let conversation = conversationID
        card.onRemove = { [weak self] emoji in
            guard let self, let current = self.model.messages(in: conversation).first(where: { $0.id == id }) else { return }
            self.removeReaction(emoji, from: current)
        }
        // Someone else's row: Report… and Block, from whoever shows Messages (App Review 1.2).
        if host?.conversationOffersReactionMenu == true {
            card.menuItems = { [weak self] row in
                guard let self, let current = self.model.messages(in: conversation).first(where: { $0.id == id }) else { return [] }
                return self.host?.conversation(self, menuItemsForReaction: row.emoji, by: row.person, on: current) ?? []
            }
        }
        card.onDismiss = { [weak self, weak card] in
            guard let self, self.reactionsCard === card else { return }
            self.reactionsCard = nil
        }
        reactionsCard = card
        MessagesObservation.track(card) { [weak self, weak card] in
            guard let self, let card, !card.closed else { return }
            guard let current = self.model.messages(in: conversation).first(where: { $0.id == id }),
                  current.kind == .message, !current.isHidden, !current.isCovered,
                  current.reactions.contains(where: { $0.count > 0 })
            else { return card.dismiss(animated: true) }
            // Only a change of the reactions (who and what, `ChatReaction.reactorsKey`) reads the
            // people again.
            guard card.watched != current.reactions else { return }
            card.watched = current.reactions
            card.asks += 1
            let ask = card.asks
            Task { @MainActor [weak self, weak card] in
                guard let self else { return }
                let found = await self.model.reactors(of: current, in: conversation)
                guard let card, ask == card.asks, !card.closed, self.reactionsCard === card else { return }
                var list = ChatReactors(found, me: me, countdown: countdown)
                Self.reactionsLog.debug("reactions read: \(list.groups.count, privacy: .public) emoji, \(list.rows.count, privacy: .public) people")
                if list.isEmpty {
                    // The read named nobody while the message shows reactions: the chips' counts,
                    // never nothing.
                    list = ChatReactors.counts(current.reactions, me: me, countdown: countdown)
                    Self.reactionsLog.notice("reactions read named nobody: counts only (\(list.groups.count, privacy: .public) emoji)")
                }
                if card.superview == nil {
                    guard !list.isEmpty else {
                        Signposts.signposter.endInterval(Signposts.messagesReactionsOpen, opening, "empty")
                        return card.dismiss(animated: false)
                    }
                    Signposts.signposter.emitEvent(Signposts.messagesReactionsCard, "\(list.rows.count)")
                    card.update(list)
                    // The history's visible part: never over the header or the composer.
                    let history = self.collectionView.convert(
                        self.collectionView.bounds.inset(by: self.collectionView.adjustedContentInset), to: self.view
                    )
                    card.show(from: pill, message: focus, in: self.view, own: message.isOwn, area: history)
                    // The next turn of the run loop: the frame with the card is committed.
                    DispatchQueue.main.async {
                        Signposts.signposter.endInterval(Signposts.messagesReactionsOpen, opening)
                        #if DEBUG
                        let ms = (ContinuousClock.now - tapped).components
                        card.accessibilityValue = String(format: "%.1f", Double(ms.seconds) * 1000 + Double(ms.attoseconds) / 1e15)
                        #endif
                    }
                } else {
                    card.update(list)
                }
            }
        }
    }

    /// The user's own reaction taken back from the card: on a countdown that is still running and
    /// not theirs, its answer goes back (as Answers' did); any other, the reaction.
    /// Only while it is still theirs: a row read before a change (the reaction already gone or
    /// replaced) never puts it back.
    private func removeReaction(_ emoji: String, from message: ChatMessage) {
        if let c = message.countdown, !c.isMine, c.isRunning(at: Date()), c.myAnswer?.emoji == emoji {
            answerCountdown(nil, on: message)
        } else if message.reactions.contains(where: { $0.emoji == emoji && $0.isMine }) {
            Signposts.signposter.emitEvent(Signposts.messagesReact, "\(emoji)")
            model.toggleReaction(emoji, on: message.id, in: conversationID)
        }
    }
}
#endif

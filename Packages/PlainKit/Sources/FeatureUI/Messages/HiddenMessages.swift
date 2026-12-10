import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts

/// Hidden messages (docs/state-rules.md, "Messages: hidden messages"; docs/decisions.md, "Hidden
/// messages"): which message is hidden, which is covered now, and what a covered one still says.
/// Pure: the conversation asks it, the tests check it.
nonisolated enum HiddenMessages {
    /// Carries a photo, a video, a file or a link card: what Hide Media hides.
    static func carriesMedia(_ message: ChatMessage) -> Bool {
        !message.media.isEmpty || message.file != nil || message.card != nil
    }

    /// A message the user can hide: a message, not a notice, a key change or one still waiting
    /// to be opened.
    static func canHide(_ message: ChatMessage) -> Bool {
        message.kind == .message
    }

    /// Hidden: marked, or carrying media in a chat that hides media.
    static func isHidden(_ message: ChatMessage, hidesMedia: Bool) -> Bool {
        canHide(message) && (message.isHidden || (hidesMedia && carriesMedia(message)))
    }

    /// Hidden by its chat's Hide Media alone: Unhide has nothing to take away.
    static func isHiddenByChat(_ message: ChatMessage, hidesMedia: Bool) -> Bool {
        hidesMedia && canHide(message) && carriesMedia(message)
    }

    /// The copy of `message` the conversation shows while it is covered: who sent it, when, and
    /// where its send stands; nothing of what it holds. Every view reads this copy, so a menu,
    /// VoiceOver, Copy or the viewer cannot show what is not there.
    static func covered(_ message: ChatMessage) -> ChatMessage {
        var cover = ChatMessage(
            id: message.id, kind: message.kind, sender: message.sender, isOwn: message.isOwn, text: "", date: message.date,
            delivery: message.delivery, canEdit: false, canUnsend: message.canUnsend
        )
        cover.notDeliveredTo = message.notDeliveredTo
        cover.isHidden = message.isHidden
        // Who has read it says nothing about what it holds: the faces stay (group-seen).
        cover.seenBy = message.seenBy
        cover.isCovered = true
        return cover
    }

    /// A quote whose message is hidden and not shown says only that.
    static func coveredQuote(_ quote: ChatQuote) -> ChatQuote {
        ChatQuote(messageID: quote.messageID, author: quote.author, text: MessagesWording.hiddenMessage, isHidden: true)
    }

    /// The quote says only "Hidden message" already. `isHidden` alone is not that: the store
    /// sends a hidden message's quote with its words, for when the visit shows its target.
    static func isCoveredQuote(_ quote: ChatQuote) -> Bool {
        quote.isHidden && quote.text == MessagesWording.hiddenMessage
    }
}

/// One visit to one chat screen (docs/decisions.md, "Hidden messages"): what the user showed, and
/// whether the device's owner was confirmed. It ends, and everything covers again, when the
/// screen leaves, its window goes to the background, or at Hide Again.
nonisolated struct HiddenVisit: Equatable {
    /// The owner was confirmed in this visit, or the device has no passcode and something was
    /// shown: a tap shows without asking.
    private(set) var mayShow = false
    /// Hidden messages shown in this visit (a tap, Show All, the user's own sends here).
    private(set) var shown: Set<UUID> = []
    /// Hide or Unhide done here, before the model says so: the conversation answers at once.
    private(set) var marks: [UUID: Bool] = [:]
    /// Bumped whenever the visit ends: an ask that started before is answered into nothing.
    private(set) var generation = 0
    /// How each shown message was hidden when last looked at, by its own mark and by the chat's
    /// Hide Media apart: one that gains either while shown (another device's Hide after an
    /// Unhide, a Hide of an own send) covers again.
    private var shownWasHidden: [UUID: Seen] = [:]
    private struct Seen: Equatable {
        var marked: Bool
        var byChat: Bool
    }

    /// Whether `message` (as the model has it) is hidden, with this visit's own Hide and Unhide on top.
    func isHidden(_ message: ChatMessage, hidesMedia: Bool) -> Bool {
        var marked = message
        if let mark = marks[message.id] { marked.isHidden = mark }
        return HiddenMessages.isHidden(marked, hidesMedia: hidesMedia)
    }

    func isCovered(_ message: ChatMessage, hidesMedia: Bool) -> Bool {
        isHidden(message, hidesMedia: hidesMedia) && !shown.contains(message.id)
    }

    /// The history as the conversation shows it: covered messages as their covers, quotes of
    /// covered messages as "Hidden message".
    func apply(_ messages: [ChatMessage], hidesMedia: Bool) -> [ChatMessage] {
        // A chat with nothing hidden (most of them) is shown as it is, with no copy.
        guard touches(messages, hidesMedia: hidesMedia) else { return messages }
        // A quote's target that is here is judged as it is now, whatever the quote was told when
        // it was made (a reply sent before its target was hidden, Hide Media turned on since).
        let covered = Set(messages.lazy.filter { self.isCovered($0, hidesMedia: hidesMedia) }.map(\.id))
        return messages.map { message in
            if covered.contains(message.id) { return HiddenMessages.covered(message) }
            var message = message
            if let mark = marks[message.id] { message.isHidden = mark }
            if let quote = message.quote, !shown.contains(quote.messageID),
               quote.isHidden || marks[quote.messageID] == true || covered.contains(quote.messageID) {
                message.quote = HiddenMessages.coveredQuote(quote)
            }
            return message
        }
    }

    /// Whether anything of hiding applies to `messages` at all: one pass, no copy. False for
    /// most chats, which then skip every other step.
    func touches(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        hidesMedia || !marks.isEmpty || messages.contains { $0.isHidden || $0.quote?.isHidden == true }
    }

    /// Something hidden is on show now.
    var showsAny: Bool { !shown.isEmpty }

    /// The owner was confirmed (or there is nothing to ask with): later shows need no ask.
    mutating func confirm() { mayShow = true }

    /// - Parameter messages: the history as it is at the show: how each was hidden then is what
    ///   a later Hide is judged against (`coverRehidden`).
    mutating func show(_ ids: some Sequence<UUID>, in messages: [ChatMessage] = [], hidesMedia: Bool = false) {
        let ids = Set(ids)
        shown.formUnion(ids)
        for id in ids { shownWasHidden[id] = nil }
        for message in messages where ids.contains(message.id) {
            shownWasHidden[message.id] = Seen(
                marked: marks[message.id] ?? message.isHidden, byChat: HiddenMessages.isHiddenByChat(message, hidesMedia: hidesMedia)
            )
        }
    }

    /// The user's own messages sent in this visit stay shown here: they just chose them.
    mutating func sent(_ ids: some Sequence<UUID>) {
        shown.formUnion(ids)
    }

    /// Hide: covered at once, whatever was shown.
    mutating func hide(_ id: UUID) {
        marks[id] = true
        shown.remove(id)
        shownWasHidden[id] = nil
    }

    mutating func unhide(_ id: UUID) {
        marks[id] = false
    }

    /// The model caught up with a Hide or Unhide made here.
    mutating func settle(_ messages: [ChatMessage]) {
        guard !marks.isEmpty else { return }
        for message in messages where marks[message.id] == message.isHidden { marks[message.id] = nil }
    }

    /// Hide Again, or the visit ending: everything covers and the next show asks.
    mutating func end() {
        shown = []
        shownWasHidden = [:]
        mayShow = false
        generation += 1
    }

    /// The model moved: a shown message that became hidden since it was last looked at covers
    /// again (what was shown was the message before; this Hide is new). Returns those.
    @discardableResult
    mutating func coverRehidden(_ messages: [ChatMessage], hidesMedia: Bool) -> Set<UUID> {
        guard !shown.isEmpty else { return [] }
        var again = Set<UUID>()
        for message in messages where shown.contains(message.id) {
            let marked = marks[message.id] ?? message.isHidden
            let byChat = HiddenMessages.isHiddenByChat(message, hidesMedia: hidesMedia)
            if let was = shownWasHidden[message.id], (marked && !was.marked) || (byChat && !was.byChat) {
                again.insert(message.id)
            }
            shownWasHidden[message.id] = Seen(marked: marked, byChat: byChat)
        }
        shown.subtract(again)
        for id in again { shownWasHidden[id] = nil }
        return again
    }

    /// The chat holds no hidden message any more: nothing is left that a show could be for.
    mutating func endIfNothingHidden(_ messages: [ChatMessage], hidesMedia: Bool) {
        guard mayShow || !shown.isEmpty else { return }
        if !messages.contains(where: { isHidden($0, hidesMedia: hidesMedia) }) { end() }
    }

    /// A hidden message shows now (not covered): the chat is open.
    func showsHidden(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        !shown.isEmpty && messages.contains { shown.contains($0.id) && isHidden($0, hidesMedia: hidesMedia) }
    }

    /// Nothing hidden shows any more (the last shown one was hidden again, unsent or deleted): the
    /// next show asks, as at the start of the visit. An ask already under way keeps its answer.
    mutating func closeIfNothingShows(_ messages: [ChatMessage], hidesMedia: Bool) {
        if mayShow, !showsHidden(messages, hidesMedia: hidesMedia) { mayShow = false }
    }

    /// The header's one word for hidden messages (docs/research/hidden-rework.md): the way out of
    /// the state the chat is in.
    enum HeaderAction: Equatable {
        /// Nothing hidden here: no word.
        case none
        /// Something is covered and nothing hidden shows.
        case showAll
        /// Something hidden shows.
        case hideAgain
    }

    func headerAction(_ messages: [ChatMessage], hidesMedia: Bool) -> HeaderAction {
        guard messages.contains(where: { isHidden($0, hidesMedia: hidesMedia) }) else { return .none }
        return showsHidden(messages, hidesMedia: hidesMedia) ? .hideAgain : .showAll
    }
}

#if canImport(UIKit)
extension HiddenMessages {
    /// Asks for the device's owner with hidden messages' line; true once confirmed, or at once on
    /// a device with no passcode (nothing to ask with: the cover is only a cover there). A failure
    /// buzzes; Cancel says nothing.
    @MainActor static func confirmOwner() async -> Bool {
        let owner = DeviceOwner.shared
        // No passcode: nothing to ask with. Any other unavailability asks anyway (fail closed).
        if !owner.availability().canAsk, owner.lacksPasscode() { return true }
        let interval = Signposts.signposter.beginInterval(Signposts.messagesHiddenAsk)
        let outcome = await owner.ask(reason: MessagesWording.showReason)
        Signposts.signposter.endInterval(Signposts.messagesHiddenAsk, interval, "\(String(describing: outcome))")
        if outcome == .failed { Haptic.failed.play() }
        return outcome == .confirmed
    }
}
#endif

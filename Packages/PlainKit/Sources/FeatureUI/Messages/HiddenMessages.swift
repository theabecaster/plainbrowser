import BrowserCore
import DesignSystem
import Foundation
import Observation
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
        cover.storeOrder = message.storeOrder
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
    /// Show All's reach: every message that was in this phone's store at the tap
    /// (`ChatMessage.storeOrder` up to the newest loaded then) and hidden then (marked, by the
    /// store's whole set of the chat's marks, or carrying media while the chat hid media), read
    /// later wherever it is (an older page of the history, the chat's gallery). What comes in
    /// after the tap (a new message, an older one the new phone's history brings in) has a later
    /// row and stays covered; so does one hidden only after the tap, and one that lost its mark
    /// or its chat's Hide Media since (`noteHiding`: a Hide afterwards is new). Taken at the tap,
    /// before any ask. Nil before Show All and once the visit ends or closes.
    struct Reach: Equatable {
        /// The newest store row loaded at the tap: rows up to it were here then.
        var upTo: Int64
        /// Marked at the tap, and marked ever since.
        var marked: Set<UUID>
        /// The chat hid media at the tap, and ever since.
        var media: Bool

        func contains(_ id: UUID, storeOrder: Int64, carriesMedia: Bool) -> Bool {
            storeOrder > 0 && storeOrder <= upTo && (marked.contains(id) || (media && carriesMedia))
        }

        func contains(_ message: ChatMessage) -> Bool {
            contains(message.id, storeOrder: message.storeOrder, carriesMedia: HiddenMessages.carriesMedia(message))
        }

        /// It may hold messages not among `messages` (an older page, the gallery's): marked ones it
        /// knows by id, or media while the chat hides media. `except`: covered again since.
        func beyond(_ messages: [ChatMessage], hidesMedia: Bool, except: Set<UUID> = []) -> Bool {
            if media, hidesMedia { return true }
            return !marked.subtracting(except).subtracting(messages.lazy.map(\.id)).isEmpty
        }
    }
    private(set) var reach: Reach?
    /// Within Show All's reach but covered again since (a Hide here or from another device).
    private(set) var outOfReach: Set<UUID> = []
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
        isHidden(message, hidesMedia: hidesMedia) && !isShown(message)
    }

    func isShown(_ message: ChatMessage) -> Bool {
        isShown(message.id, storeOrder: message.storeOrder, carriesMedia: HiddenMessages.carriesMedia(message))
    }

    /// The visit shows the message `id` (at `storeOrder`, carrying media or not) if it is hidden:
    /// shown by a tap, Show All or a send here, or within Show All's reach and not covered again
    /// since.
    func isShown(_ id: UUID, storeOrder: Int64, carriesMedia: Bool) -> Bool {
        if shown.contains(id) { return true }
        guard let reach, !outOfReach.contains(id) else { return false }
        return reach.contains(id, storeOrder: storeOrder, carriesMedia: carriesMedia)
    }

    /// The history as the conversation shows it: covered messages as their covers, quotes of
    /// covered messages as "Hidden message".
    func apply(_ messages: [ChatMessage], hidesMedia: Bool) -> [ChatMessage] {
        // A chat with nothing hidden (most of them) is shown as it is, with no copy.
        guard touches(messages, hidesMedia: hidesMedia) else { return messages }
        // A quote's target that is here is judged as it is now, whatever the quote was told when
        // it was made (a reply sent before its target was hidden, Hide Media turned on since).
        let covered = Set(messages.lazy.filter { self.isCovered($0, hidesMedia: hidesMedia) }.map(\.id))
        // Quoted messages that show: shown by id, or here and within Show All's reach. A quote of
        // one that is not loaded and was not shown by id stays "Hidden message".
        let showing = reach == nil ? shown : shown.union(messages.lazy.filter { self.isShown($0) }.map(\.id))
        return messages.map { message in
            if covered.contains(message.id) { return HiddenMessages.covered(message) }
            var message = message
            if let mark = marks[message.id] { message.isHidden = mark }
            if let quote = message.quote, !showing.contains(quote.messageID),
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

    /// Something hidden is on show now, or may show where it is read (Show All's reach).
    var showsAny: Bool { !shown.isEmpty || reach != nil }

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

    /// Show All's reach as it stands at the tap, before any ask: `messages` the history loaded
    /// then, `stored` the chat's marks then (the store's whole set, loaded or not), this visit's
    /// own Hide and Unhide on top. Nil when nothing loaded has a store row.
    func reachAtTap(_ messages: [ChatMessage], marks stored: Set<UUID>, hidesMedia: Bool) -> Reach? {
        guard let upTo = messages.lazy.map(\.storeOrder).max(), upTo > 0 else { return nil }
        var marked = stored.union(messages.lazy.filter(\.isHidden).map(\.id))
        for (id, mark) in marks { if mark { marked.insert(id) } else { marked.remove(id) } }
        return Reach(upTo: upTo, marked: marked, media: hidesMedia)
    }

    /// Show All: `ids` (the hidden messages loaded now and within `reach`) show now, and what
    /// `reach` (taken at the tap, followed since) holds shows when it is read later. Everything
    /// covered again since an earlier Show All is hidden at this tap too, so it shows again.
    mutating func showAll(_ ids: some Sequence<UUID>, in messages: [ChatMessage], hidesMedia: Bool, reach: Reach) {
        show(ids, in: messages, hidesMedia: hidesMedia)
        outOfReach = []
        if let old = self.reach {
            self.reach = Reach(upTo: max(old.upTo, reach.upTo), marked: old.marked.union(reach.marked), media: old.media || reach.media)
        } else {
            self.reach = reach
        }
    }

    /// The chat's marks now (`stored`: the store's whole set, the chat summary's) and its Hide
    /// Media. A message whose hiding ended since it was shown (its mark gone, or its chat's Hide
    /// Media off) is shown no more by this visit, loaded or not, so a Hide of it afterwards (here
    /// or on another device, read here or in the gallery) is new and covers (Codex rounds 32 to
    /// 35). The loaded history's own marks are not asked: they can lag the store's. This visit's
    /// own Hide and Unhide count before the store has them.
    mutating func noteHiding(marks stored: Set<UUID>, in messages: [ChatMessage], hidesMedia: Bool) {
        let marked = marking(stored)
        if let reach {
            let noted = noting(reach, marks: stored, hidesMedia: hidesMedia)
            if noted != reach { self.reach = noted }
        }
        let ended = messages.lazy.filter { self.shown.contains($0.id) && !marked.contains($0.id) && !HiddenMessages.isHiddenByChat($0, hidesMedia: hidesMedia) }
            .map(\.id)
        if !ended.isEmpty {
            shown.subtract(ended)
            for id in ended { shownWasHidden[id] = nil }
        }
    }

    /// `reach` (one taken at a tap whose ask is still open, or the visit's own) after the chat's
    /// marks and Hide Media now (`noteHiding`).
    func noting(_ reach: Reach, marks stored: Set<UUID>, hidesMedia: Bool) -> Reach {
        var reach = reach
        reach.marked.formIntersection(marking(stored))
        if !hidesMedia { reach.media = false }
        return reach
    }

    /// The store's marks with this visit's own Hide and Unhide on top.
    private func marking(_ stored: Set<UUID>) -> Set<UUID> {
        var marked = stored
        for (id, mark) in marks { if mark { marked.insert(id) } else { marked.remove(id) } }
        return marked
    }

    /// The user's own messages sent in this visit stay shown here: they just chose them.
    mutating func sent(_ ids: some Sequence<UUID>) {
        shown.formUnion(ids)
    }

    /// Hide: covered at once, whatever was shown.
    mutating func hide(_ id: UUID) {
        marks[id] = true
        shown.remove(id)
        outOfReach.insert(id)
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
        reach = nil
        outOfReach = []
        shownWasHidden = [:]
        mayShow = false
        generation += 1
    }

    /// The model moved: a shown message that became hidden since it was last looked at covers
    /// again (what was shown was the message before; this Hide is new). Returns those.
    @discardableResult
    mutating func coverRehidden(_ messages: [ChatMessage], hidesMedia: Bool) -> Set<UUID> {
        guard showsAny else { return [] }
        var again = Set<UUID>()
        for message in messages where isShown(message) {
            let marked = marks[message.id] ?? message.isHidden
            let byChat = HiddenMessages.isHiddenByChat(message, hidesMedia: hidesMedia)
            if let was = shownWasHidden[message.id], (marked && !was.marked) || (byChat && !was.byChat) {
                again.insert(message.id)
            }
            shownWasHidden[message.id] = Seen(marked: marked, byChat: byChat)
        }
        shown.subtract(again)
        outOfReach.formUnion(again)
        for id in again { shownWasHidden[id] = nil }
        return again
    }

    /// The chat holds no hidden message any more, loaded or within Show All's reach: nothing is
    /// left that a show could be for.
    mutating func endIfNothingHidden(_ messages: [ChatMessage], hidesMedia: Bool) {
        guard mayShow || showsAny else { return }
        if !messages.contains(where: { isHidden($0, hidesMedia: hidesMedia) }), !reachesBeyond(messages, hidesMedia: hidesMedia) { end() }
    }

    /// A hidden message shows now (not covered): the chat is open.
    func showsHidden(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        showsAny && messages.contains { isShown($0) && isHidden($0, hidesMedia: hidesMedia) }
    }

    /// Nothing hidden shows any more (the last shown one was hidden again, unsent or deleted): the
    /// next show asks, as at the start of the visit. An ask already under way keeps its answer.
    /// - Parameter reachKeepsOpen: Show All's reach beyond what is loaded keeps the chat open (a
    ///   change that came in: its gallery may show them). False for the user's own Hide of the
    ///   last shown message, which ends the unlock whatever else the reach holds (owner,
    ///   2026-12-10).
    mutating func closeIfNothingShows(_ messages: [ChatMessage], hidesMedia: Bool, reachKeepsOpen: Bool = true) {
        guard mayShow || reach != nil, !showsHidden(messages, hidesMedia: hidesMedia),
              !(reachKeepsOpen && reachesBeyond(messages, hidesMedia: hidesMedia)) else { return }
        // Closed, Show All's reach goes too: an older page read later asks again.
        mayShow = false
        reach = nil
        outOfReach = []
    }

    /// Show All's reach may hold messages not loaded here (an older page, the gallery's): marked
    /// ones it knows by id, or media while the chat hides media.
    func reachesBeyond(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        reach?.beyond(messages, hidesMedia: hidesMedia, except: outOfReach) ?? false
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

/// A conversation's visit as the rest of the app reads it: the chat's gallery in its Info, which
/// sits over the conversation and so is part of the same visit (docs/state-rules.md, "Messages:
/// hidden messages", "Who else reads the visit"). The conversation owns the visit
/// (`ConversationViewController.hiddenVisit`) and mirrors every change here; nothing else
/// changes it. Observe `revision` (`MessagesObservation.track`): it bumps on every change, and
/// `lastChange` says what it was.
@MainActor @Observable
final class HiddenVisitState {
    /// How the visit ended: everything covers and the next show asks.
    enum End: Equatable, Sendable {
        /// Hide Again.
        case hideAgain
        /// The window went to the background (or the phone locked).
        case background
        /// The conversation left the screen (Back, another chat, a page over Messages).
        case left
    }

    enum Change: Equatable, Sendable {
        case none
        /// More shows: a tap, Show All, Unhide, Hide Media turned off.
        case shown
        /// Something that showed covers again (a Hide, Hide Media turned on, a Hide from another
        /// device), and something else still shows.
        case coveredAgain
        /// The last shown message covered again (hidden here or elsewhere, unsent, deleted):
        /// nothing hidden shows, and the next show asks.
        case closed
        case ended(End)
    }

    private(set) var visit = HiddenVisit()
    private(set) var hidesMedia = false
    /// Bumps on every change of the visit or of the chat's Hide Media.
    private(set) var revision = 0
    private(set) var lastChange = Change.none

    /// The hidden messages shown by id (a tap, Show All, a send here).
    var shownIDs: Set<UUID> { visit.shown }
    /// Show All's reach is open: what was hidden in the chat at its tap shows wherever it is read
    /// (`isCovered(id:storeOrder:isHidden:carriesMedia:)` applies it).
    var showsAllReach: Bool { visit.reach != nil }
    /// A show needs no ask now.
    var mayShow: Bool { visit.mayShow }

    /// `message` (as the model has it) shows as its cover in this visit.
    func isCovered(_ message: ChatMessage) -> Bool {
        visit.isCovered(message, hidesMedia: hidesMedia)
    }

    /// For what is read without its whole message (a gallery item): the message `id`, its row
    /// in this phone's store (`storeOrder`: `message.id`), marked hidden or not (`isHidden`, as
    /// the store has it), carrying a photo, video, file or card (`carriesMedia`), shows as a cover
    /// in this visit. A Hide or Unhide made here before the store has it counts.
    func isCovered(id: UUID, storeOrder: Int64, isHidden: Bool, carriesMedia: Bool) -> Bool {
        let marked = visit.marks[id] ?? isHidden
        guard marked || (hidesMedia && carriesMedia) else { return false }
        return !visit.isShown(id, storeOrder: storeOrder, carriesMedia: carriesMedia)
    }

    /// The conversation's visit after a change (`end`: why it ended, when it did).
    func record(_ new: HiddenVisit, hidesMedia newHidesMedia: Bool, end: End? = nil) {
        guard new != visit || newHidesMedia != hidesMedia else { return }
        let old = visit, oldHidesMedia = hidesMedia
        visit = new
        hidesMedia = newHidesMedia
        revision += 1
        if new.generation != old.generation {
            lastChange = .ended(end ?? .left)
        } else if old.mayShow, !new.mayShow {
            lastChange = .closed
        } else if !old.shown.isSubset(of: new.shown) || (old.reach != nil && new.reach == nil)
                    || !(old.reach?.marked ?? []).isSubset(of: new.reach?.marked ?? []) || (old.reach?.media == true && new.reach?.media != true)
                    || !new.outOfReach.isSubset(of: old.outOfReach)
                    || (newHidesMedia && !oldHidesMedia) || new.marks.contains(where: { $0.value && old.marks[$0.key] != true }) {
            lastChange = .coveredAgain
        } else {
            lastChange = .shown
        }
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

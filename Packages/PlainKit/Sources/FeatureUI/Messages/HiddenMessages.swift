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

/// The one rule for whether a message shows as its cover in a visit, for the chat and for its
/// gallery alike (lead: two copies would drift and leak): hidden (its mark, with this visit's own
/// Hide or Unhide on top, or the chat's Hide Media for what carries media) and not shown in this
/// visit. A value, so the gallery can work its list out off the main thread.
nonisolated struct HiddenCoverRule: Equatable, Sendable {
    /// Hide or Unhide done in this visit, before the model says so.
    var marks: [UUID: Bool] = [:]
    /// Hidden messages shown in this visit.
    var shown: Set<UUID> = []
    /// Messages sent in this visit: visible under Hide Media without counting as shown hidden.
    var sentHere: Set<UUID> = []
    var hidesMedia: Bool

    /// The message `id`, marked hidden or not as the model has it (`isHidden`), carrying a photo,
    /// video, file or card (`carriesMedia`). Only a message the user can hide is asked.
    func isCovered(id: UUID, isHidden: Bool, carriesMedia: Bool) -> Bool {
        let marked = marks[id] ?? isHidden
        guard marked || (hidesMedia && carriesMedia) else { return false }
        return !shown.contains(id) && !sentHere.contains(id)
    }
}

/// How one message shows otherwise than the model has it in a visit (`HiddenVisit.patch`): as its
/// cover, with this visit's own Hide or Unhide, or with its quote reading "Hidden message". A
/// small value, so a history's patches cost little to keep and hand on: the conversation applies
/// them where its rows are made (`ConversationViewController.measure`), off the main thread for a
/// long history.
nonisolated struct HiddenPatch: Equatable, Sendable {
    var covered = false
    /// This visit's own Hide (true) or Unhide (false), before the model says so.
    var mark: Bool?
    var coversQuote = false

    func apply(to message: ChatMessage) -> ChatMessage {
        if covered { return HiddenMessages.covered(message) }
        var message = message
        if let mark { message.isHidden = mark }
        if coversQuote, let quote = message.quote { message.quote = HiddenMessages.coveredQuote(quote) }
        return message
    }

    /// `messages` as they show with `patches` (by message).
    static func apply(_ patches: [UUID: HiddenPatch], to messages: some Collection<ChatMessage>) -> [ChatMessage] {
        patches.isEmpty ? Array(messages) : messages.map { patches[$0.id]?.apply(to: $0) ?? $0 }
    }
}

/// One visit to one chat screen (docs/decisions.md, "Hidden messages"): what the user showed, and
/// whether the device's owner was confirmed. It ends, and everything covers again, when the
/// screen leaves, its window goes to the background, or at Hide Again.
nonisolated struct HiddenVisit: Equatable {
    /// The owner was confirmed in this visit, or the device has no passcode and something was
    /// shown: a tap shows without asking.
    private(set) var mayShow = false
    /// Hidden messages shown in this visit (a tap, Show All).
    private(set) var shown: Set<UUID> = []
    /// Messages the user sent in this visit: kept apart from `shown` so an own send stays visible
    /// under Hide Media without counting as a shown hidden message, keeping the visit open, or
    /// showing Hide Again.
    private(set) var sentHere: Set<UUID> = []
    /// Of `shown`, those Show All found loaded outside this history (the chat's gallery), hidden
    /// or not since: they go when the gallery no longer has them (`noteElsewhere`).
    private(set) var grantedElsewhere: Set<UUID> = []
    /// Of those, the ones still hidden as last told: they keep the chat open like a shown
    /// message here.
    private(set) var shownElsewhere: Set<UUID> = []
    /// Every item the gallery told is marked, or carries media under Hide Media, shown or not,
    /// until it tells otherwise (not when it closes, nor when the visit ends): a quote of one not
    /// loaded here reads "Hidden message" unless this visit shows it, whatever the history's copy
    /// of the quote says yet (Codex rounds 48-53). The media ones count only while the chat hides
    /// media.
    private(set) var markedElsewhere: Set<UUID> = []
    private(set) var mediaElsewhere: Set<UUID> = []
    var hiddenElsewhere: Set<UUID> { markedElsewhere.union(mediaElsewhere) }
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
        HiddenMessages.canHide(message) && coverRule(hidesMedia: hidesMedia).isCovered(
            id: message.id, isHidden: message.isHidden, carriesMedia: HiddenMessages.carriesMedia(message)
        )
    }

    /// The visit's cover rule for a chat that hides its media or not.
    func coverRule(hidesMedia: Bool) -> HiddenCoverRule {
        HiddenCoverRule(marks: marks, shown: shown, sentHere: sentHere, hidesMedia: hidesMedia)
    }

    /// The history as the conversation shows it: covered messages as their covers, quotes of
    /// covered messages as "Hidden message".
    func apply(_ messages: [ChatMessage], hidesMedia: Bool) -> [ChatMessage] {
        // A chat with nothing hidden (most of them) is shown as it is, with no copy.
        guard touches(messages, hidesMedia: hidesMedia) else { return messages }
        // A quote's target that is here is judged as it is now, whatever the quote was told when
        // it was made (a reply sent before its target was hidden, Hide Media turned on since).
        let covered = Set(messages.lazy.filter { self.isCovered($0, hidesMedia: hidesMedia) }.map(\.id))
        // A target loaded here is judged as it is here; the gallery's word counts only for one
        // that is not (Codex round 51).
        let here: Set<UUID> = markedElsewhere.isEmpty && mediaElsewhere.isEmpty ? [] : Set(messages.lazy.map(\.id))
        return messages.map { message in
            shows(message, hidesMedia: hidesMedia, covered: covered.contains(message.id)) { covered.contains($0) } loaded: { here.contains($0) }
        }
    }

    /// One message of `apply`'s history. `covered`: whether it is covered (`isCovered`);
    /// `coveredHere`: a message loaded here that is covered; `loaded`: a message loaded here.
    /// `HiddenIndex` asks `patch` for the rows a change touched, `apply` this for every row.
    func shows(_ message: ChatMessage, hidesMedia: Bool, covered: Bool, coveredHere: (UUID) -> Bool, loaded: (UUID) -> Bool) -> ChatMessage {
        patch(message, hidesMedia: hidesMedia, covered: covered, coveredHere: coveredHere, loaded: loaded)?.apply(to: message) ?? message
    }

    /// How `message` shows otherwise than the model has it (`shows`), or nil when it shows as it is.
    func patch(_ message: ChatMessage, hidesMedia: Bool, covered: Bool, coveredHere: (UUID) -> Bool, loaded: (UUID) -> Bool) -> HiddenPatch? {
        if covered { return HiddenPatch(covered: true) }
        let mark = marks[message.id]
        var coversQuote = false
        if let quote = message.quote, !shown.contains(quote.messageID), !sentHere.contains(quote.messageID),
           quote.isHidden || marks[quote.messageID] == true || coveredHere(quote.messageID)
            || (marks[quote.messageID] != false
                && (markedElsewhere.contains(quote.messageID) || (hidesMedia && mediaElsewhere.contains(quote.messageID)))
                && !loaded(quote.messageID)) {
            coversQuote = true
        }
        return mark == nil && !coversQuote ? nil : HiddenPatch(mark: mark, coversQuote: coversQuote)
    }

    /// Whether anything of hiding applies to `messages` at all: one pass, no copy. False for
    /// most chats, which then skip every other step.
    func touches(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        hidesMedia || !marks.isEmpty || !markedElsewhere.isEmpty || messages.contains { $0.isHidden || $0.quote?.isHidden == true }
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

    /// The messages elsewhere this visit knows of (its own marks, grants, and those last told
    /// hidden): with the ones hidden now, all `noteElsewhere` needs told; any other item told
    /// would change nothing (the gallery leaves them out, so the main thread is not spent on them).
    var knownElsewhere: Set<UUID> {
        Set(marks.keys).union(grantedElsewhere).union(markedElsewhere).union(mediaElsewhere)
    }

    /// Show All found these hidden messages loaded outside this history (the chat's gallery),
    /// hidden as the gallery last told (`marked`, `byChat`): they show, and that is what a later
    /// report is judged against (`noteElsewhere`; Codex rounds 45 and 46).
    mutating func showElsewhere(_ items: [UUID: (marked: Bool, byChat: Bool)]) {
        for (id, hiding) in items {
            shown.insert(id)
            grantedElsewhere.insert(id)
            shownElsewhere.insert(id)
            shownWasHidden[id] = Seen(marked: marks[id] ?? hiding.marked, byChat: hiding.byChat)
        }
    }

    /// What reads messages outside this history (the gallery) tells how every item it has
    /// loaded and that is not loaded here is hidden now (`marked`: its mark as the store has it;
    /// `byChat`: carrying media under Hide Media); the whole set each time. A shown one hidden
    /// since it was first told (a Hide on another device after an Unhide, Hide Media turned on)
    /// covers again, as `coverRehidden` does here; one no longer hidden stops keeping the chat
    /// open; one shown from there and no longer among them (unsent, deleted, the gallery closed)
    /// is shown no more. Returns those whose quotes here must cover now: no longer shown, or newly
    /// known hidden (Codex rounds 39, 41, 42, 49, 50).
    @discardableResult
    mutating func noteElsewhere(_ items: [(id: UUID, marked: Bool, byChat: Bool)], loadedHere: Set<UUID> = []) -> Set<UUID> {
        let told = Set(items.map(\.id))
        let ownMarks = marks
        let markedNow = Set(items.filter { ownMarks[$0.id] ?? $0.marked }.map(\.id))
        let mediaNow = Set(items.filter(\.byChat).map(\.id))
        // Newly hidden by either cause: a mark now on one known only as media (Hide Media may be
        // off since) covers it anew (Codex round 58).
        let newlyHidden = markedNow.subtracting(markedElsewhere).union(mediaNow.subtracting(mediaElsewhere))
        markedElsewhere = markedElsewhere.subtracting(told).union(markedNow)
        mediaElsewhere = mediaElsewhere.subtracting(told).union(mediaNow)
        // Every grant from there no longer among them goes, hidden or not as last told (Codex
        // rounds 43 and 44): a Hide of it while it is nowhere to be judged must not find it shown.
        var again = grantedElsewhere.subtracting(told).subtracting(loadedHere)
        for item in items where grantedElsewhere.contains(item.id) {
            let marked = marks[item.id] ?? item.marked
            if let was = shownWasHidden[item.id], (marked && !was.marked) || (item.byChat && !was.byChat) {
                again.insert(item.id)
                continue
            }
            shownWasHidden[item.id] = Seen(marked: marked, byChat: item.byChat)
            if marked || item.byChat { shownElsewhere.insert(item.id) } else { shownElsewhere.remove(item.id) }
        }
        shown.subtract(again)
        grantedElsewhere.subtract(again)
        shownElsewhere.subtract(again)
        // Paged into the history since: the history judges them from now on.
        grantedElsewhere.subtract(loadedHere)
        shownElsewhere.subtract(loadedHere)
        for id in again { shownWasHidden[id] = nil }
        return again.union(newlyHidden.subtracting(shown).subtracting(sentHere))
    }

    /// Incremental form of `noteElsewhere`: `changed` are items added or whose `(marked, byChat)`
    /// state changed since the last note; `removed` are message ids no longer held by the gallery.
    /// Leaves the visit in the same state and returns the same covering set as `noteElsewhere`
    /// given the full set, while judging `loadedHere` per changed/removed id via a lookup instead
    /// of scanning every loaded message.
    @discardableResult
    mutating func noteElsewhereChanges(
        changed: [(id: UUID, marked: Bool, byChat: Bool)],
        removed: Set<UUID> = [],
        isLoadedHere: (UUID) -> Bool = { _ in false }
    ) -> Set<UUID> {
        var newlyHidden = Set<UUID>()
        var again = Set<UUID>()
        for item in changed {
            if isLoadedHere(item.id) {
                grantedElsewhere.remove(item.id)
                shownElsewhere.remove(item.id)
                continue
            }
            let marked = marks[item.id] ?? item.marked
            let byChat = item.byChat
            if marked {
                if markedElsewhere.insert(item.id).inserted { newlyHidden.insert(item.id) }
            } else {
                markedElsewhere.remove(item.id)
            }
            if byChat {
                if mediaElsewhere.insert(item.id).inserted { newlyHidden.insert(item.id) }
            } else {
                mediaElsewhere.remove(item.id)
            }
            if grantedElsewhere.contains(item.id) {
                if let was = shownWasHidden[item.id], (marked && !was.marked) || (byChat && !was.byChat) {
                    again.insert(item.id)
                    continue
                }
                shownWasHidden[item.id] = Seen(marked: marked, byChat: byChat)
                if marked || byChat { shownElsewhere.insert(item.id) } else { shownElsewhere.remove(item.id) }
            }
        }
        for id in removed {
            if isLoadedHere(id) {
                grantedElsewhere.remove(id)
                shownElsewhere.remove(id)
            } else if grantedElsewhere.contains(id) {
                again.insert(id)
            }
        }
        if !again.isEmpty {
            shown.subtract(again)
            grantedElsewhere.subtract(again)
            shownElsewhere.subtract(again)
            for id in again { shownWasHidden[id] = nil }
        }
        return again.union(newlyHidden.subtracting(shown).subtracting(sentHere))
    }

    /// The user's own messages sent in this visit stay shown here: they just chose them.
    mutating func sent(_ ids: some Sequence<UUID>) {
        sentHere.formUnion(ids)
    }

    /// Hide: covered at once, whatever was shown.
    mutating func hide(_ id: UUID) {
        marks[id] = true
        shown.remove(id)
        sentHere.remove(id)
        grantedElsewhere.remove(id)
        shownElsewhere.remove(id)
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
        sentHere = []
        grantedElsewhere = []
        shownElsewhere = []
        shownWasHidden = [:]
        mayShow = false
        generation += 1
    }

    /// The model moved: a shown message that became hidden since it was last looked at covers
    /// again (what was shown was the message before; this Hide is new). Returns those.
    @discardableResult
    mutating func coverRehidden(_ messages: [ChatMessage], hidesMedia: Bool) -> Set<UUID> {
        guard !shown.isEmpty || !sentHere.isEmpty else { return [] }
        var again = Set<UUID>()
        for message in messages where shown.contains(message.id) || sentHere.contains(message.id) {
            let marked = marks[message.id] ?? message.isHidden
            let byChat = HiddenMessages.isHiddenByChat(message, hidesMedia: hidesMedia)
            if let was = shownWasHidden[message.id], (marked && !was.marked) || (byChat && !was.byChat) {
                again.insert(message.id)
            }
            shownWasHidden[message.id] = Seen(marked: marked, byChat: byChat)
        }
        shown.subtract(again)
        sentHere.subtract(again)
        for id in again { shownWasHidden[id] = nil }
        return again
    }

    /// The chat holds no hidden message any more: nothing is left that a show could be for.
    /// - Parameter hiddenElsewhere: the chat holds hidden messages not loaded here (the store's
    ///   marks, or Hide Media): the gallery may be showing them.
    mutating func endIfNothingHidden(_ messages: [ChatMessage], hidesMedia: Bool, hiddenElsewhere: Bool = false) {
        guard mayShow || !shown.isEmpty, !hiddenElsewhere else { return }
        if !messages.contains(where: { isHidden($0, hidesMedia: hidesMedia) }) { end() }
    }

    /// The same, from what `HiddenIndex` keeps: `anyHidden`, a hidden message is loaded here.
    mutating func endIfNothingHidden(anyHidden: Bool, hiddenElsewhere: Bool) {
        guard mayShow || !shown.isEmpty, !hiddenElsewhere else { return }
        if !anyHidden { end() }
    }

    /// A hidden message shows now (not covered): the chat is open.
    func showsHidden(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        guard !shown.isEmpty else { return false }
        if messages.contains(where: { shown.contains($0.id) && isHidden($0, hidesMedia: hidesMedia) }) { return true }
        guard !shownElsewhere.isEmpty else { return false }
        if shownElsewhere.count > messages.count { return true }
        let loaded = Set(messages.lazy.map(\.id))
        return shownElsewhere.contains { !loaded.contains($0) }
    }

    /// The same, from what `HiddenIndex` keeps: `showsHiddenHere`, a shown hidden message is
    /// loaded here; `loaded`, a message is loaded here.
    func showsHidden(showsHiddenHere: Bool, loaded: (UUID) -> Bool) -> Bool {
        guard !shown.isEmpty else { return false }
        return showsHiddenHere || shownElsewhere.contains { !loaded($0) }
    }

    /// Nothing hidden shows any more (the last shown one was hidden again, unsent or deleted): the
    /// next show asks, as at the start of the visit. An ask already under way keeps its answer.
    mutating func closeIfNothingShows(_ messages: [ChatMessage], hidesMedia: Bool) {
        if mayShow, !showsHidden(messages, hidesMedia: hidesMedia) { mayShow = false }
    }

    mutating func closeIfNothingShows(showsHiddenHere: Bool, loaded: (UUID) -> Bool) {
        if mayShow, !showsHidden(showsHiddenHere: showsHiddenHere, loaded: loaded) { mayShow = false }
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
        // Something hidden shows, here or in the chat's gallery: Hide Again (Codex round 41).
        if showsHidden(messages, hidesMedia: hidesMedia) { return .hideAgain }
        return messages.contains(where: { isHidden($0, hidesMedia: hidesMedia) }) ? .showAll : .none
    }

    func headerAction(anyHidden: Bool, showsHiddenHere: Bool, loaded: (UUID) -> Bool) -> HeaderAction {
        if showsHidden(showsHiddenHere: showsHiddenHere, loaded: loaded) { return .hideAgain }
        return anyHidden ? .showAll : .none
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

    /// The hidden messages shown by id (a tap, Show All).
    var shownIDs: Set<UUID> { visit.shown }
    /// A show needs no ask now.
    var mayShow: Bool { visit.mayShow }

    /// `message` (as the model has it) shows as its cover in this visit.
    func isCovered(_ message: ChatMessage) -> Bool {
        visit.isCovered(message, hidesMedia: hidesMedia)
    }

    /// For what is read without its whole message (a gallery item): the message `id`, marked
    /// hidden or not (`isHidden`, as the store has it), carrying a photo, video, file or card
    /// (`carriesMedia`), shows as a cover in this visit: hidden, and not shown by a tap or a Show
    /// All of this visit. A Hide or Unhide made here before the store has it counts.
    func isCovered(id: UUID, isHidden: Bool, carriesMedia: Bool) -> Bool {
        coverRule.isCovered(id: id, isHidden: isHidden, carriesMedia: carriesMedia)
    }

    /// The visit's rule as a value: what the gallery asks, off the main thread too.
    var coverRule: HiddenCoverRule { visit.coverRule(hidesMedia: hidesMedia) }

    /// The conversation's visit after a change (`end`: why it ended, when it did).
    func record(_ new: HiddenVisit, hidesMedia newHidesMedia: Bool, end: End? = nil) {
        let coverChanged = new.generation != visit.generation || new.mayShow != visit.mayShow
            || new.shown != visit.shown || new.sentHere != visit.sentHere || new.marks != visit.marks
            || newHidesMedia != hidesMedia
        guard coverChanged else { return }
        let old = visit, oldHidesMedia = hidesMedia
        visit = new
        hidesMedia = newHidesMedia
        revision += 1
        if new.generation != old.generation {
            // Ended with no reason given: the chat itself closed it (nothing hidden is left in
            // it), not the user leaving (Codex round 48).
            lastChange = end.map(Change.ended) ?? .closed
        } else if old.mayShow, !new.mayShow {
            lastChange = .closed
        } else if (old.shown != new.shown && !old.shown.isSubset(of: new.shown))
                    || (old.sentHere != new.sentHere && !old.sentHere.isSubset(of: new.sentHere))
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

import BrowserCore
import DesignSystem
import Foundation
import Observation
import PerfSignposts

/// Which message is hidden, which is covered now, and what a covered one still says
/// (docs/state-rules.md, "Messages: hidden messages"). Pure.
nonisolated enum HiddenMessages {
    /// What Hide Media hides.
    static func carriesMedia(_ message: ChatMessage) -> Bool {
        !message.media.isEmpty || message.file != nil || message.card != nil
    }

    /// Not a notice, a key change or a message still waiting to be opened.
    static func canHide(_ message: ChatMessage) -> Bool {
        message.kind == .message
    }

    static func isHidden(_ message: ChatMessage, hidesMedia: Bool) -> Bool {
        canHide(message) && (message.isHidden || (hidesMedia && carriesMedia(message)))
    }

    /// By Hide Media alone: Unhide has nothing to take away.
    static func isHiddenByChat(_ message: ChatMessage, hidesMedia: Bool) -> Bool {
        hidesMedia && canHide(message) && carriesMedia(message)
    }

    /// The copy shown while covered: who sent it, when, and where its send stands; nothing of what it
    /// holds. Every view reads this copy, so a menu, VoiceOver, Copy or the viewer cannot show what is
    /// not there.
    static func covered(_ message: ChatMessage) -> ChatMessage {
        var cover = ChatMessage(
            id: message.id, kind: message.kind, sender: message.sender, isOwn: message.isOwn, text: "", date: message.date,
            delivery: message.delivery, canEdit: false, canUnsend: message.canUnsend
        )
        cover.notDeliveredTo = message.notDeliveredTo
        cover.isHidden = message.isHidden
        cover.seenBy = message.seenBy
        cover.isCovered = true
        return cover
    }

    static func coveredQuote(_ quote: ChatQuote) -> ChatQuote {
        ChatQuote(messageID: quote.messageID, author: quote.author, text: MessagesWording.hiddenMessage, isHidden: true)
    }

    /// `isHidden` alone does not say it: the store sends a hidden message's quote with its words, for
    /// when the visit shows its target.
    static func isCoveredQuote(_ quote: ChatQuote) -> Bool {
        quote.isHidden && quote.text == MessagesWording.hiddenMessage
    }
}

/// The one rule for whether a message shows as its cover, for the chat and its gallery alike (two
/// copies would drift and leak): hidden and not shown in this visit. A value, so the gallery can
/// work its list out off the main thread.
nonisolated struct HiddenCoverRule: Equatable, Sendable {
    /// Hide or Unhide done in this visit, before the model says so.
    var marks: [UUID: Bool] = [:]
    /// Hidden messages shown in this visit.
    var shown: Set<UUID> = []
    var sentHere: Set<UUID> = []
    var hidesMedia: Bool

    /// `isHidden`: as the model has it. Only for a message the user can hide.
    func isCovered(id: UUID, isHidden: Bool, carriesMedia: Bool) -> Bool {
        let marked = marks[id] ?? isHidden
        guard marked || (hidesMedia && carriesMedia) else { return false }
        return !shown.contains(id) && !sentHere.contains(id)
    }
}

/// How one message shows otherwise than the model has it in a visit. A small value, applied where
/// the rows are made (`ConversationViewController.measure`), off the main thread for a long
/// history.
nonisolated struct HiddenPatch: Equatable, Sendable {
    var covered = false
    /// This visit's own Hide (true) or Unhide (false), before the model says so.
    var mark: Bool?
    var coversQuote = false
    /// The user's own tap, before the history holds it (`MessagesUIModel.reactionsAhead`).
    var reactions: [ChatReaction]?

    func apply(to message: ChatMessage) -> ChatMessage {
        if covered { return HiddenMessages.covered(message) }
        var message = message
        if let mark { message.isHidden = mark }
        if let reactions { message.reactions = reactions }
        if coversQuote, let quote = message.quote { message.quote = HiddenMessages.coveredQuote(quote) }
        return message
    }

    /// `patches` with `ahead` as the reactions that show before the history holds them, and no others.
    static func setting(_ ahead: [UUID: [ChatReaction]], in patches: [UUID: HiddenPatch]) -> [UUID: HiddenPatch] {
        var out = patches
        for (id, patch) in patches where patch.reactions != nil && ahead[id] == nil {
            out[id]?.reactions = nil
            if out[id] == HiddenPatch() { out[id] = nil }
        }
        for (id, reactions) in ahead { out[id, default: HiddenPatch()].reactions = reactions }
        return out
    }

    /// `messages` as they show with `patches` (by message).
    static func apply(_ patches: [UUID: HiddenPatch], to messages: some Collection<ChatMessage>) -> [ChatMessage] {
        patches.isEmpty ? Array(messages) : messages.map { patches[$0.id]?.apply(to: $0) ?? $0 }
    }
}

/// One visit to one chat screen: what the user showed, and whether the device's owner was
/// confirmed. It ends when the screen leaves, its window goes to the background, or at Hide Again.
nonisolated struct HiddenVisit: Equatable {
    /// The owner was confirmed, or the device has no passcode and something was shown.
    private(set) var mayShow = false
    /// By a tap or Show All.
    private(set) var shown: Set<UUID> = []
    /// Sent in this visit: visible under Hide Media, without counting as a shown hidden message (which
    /// keeps the visit open).
    private(set) var sentHere: Set<UUID> = []
    /// Of `shown`, those Show All found in the chat's gallery, hidden or not since: they go when the
    /// gallery no longer has them.
    private(set) var grantedElsewhere: Set<UUID> = []
    /// Of those, the ones still hidden as last told: they keep the chat open.
    private(set) var shownElsewhere: Set<UUID> = []
    /// Every item the gallery told is marked, or carries media under Hide Media, until it tells
    /// otherwise (not when it closes, nor when the visit ends): a quote of one not loaded here reads
    /// "Hidden message" unless this visit shows it. The media ones count only while the chat hides
    /// media.
    private(set) var markedElsewhere: Set<UUID> = []
    private(set) var mediaElsewhere: Set<UUID> = []
    var hiddenElsewhere: Set<UUID> { markedElsewhere.union(mediaElsewhere) }
    private(set) var marks: [UUID: Bool] = [:]
    /// Bumped whenever the visit ends: an ask that started before is dropped.
    private(set) var generation = 0
    /// How each shown message was hidden when last looked at, its own mark and Hide Media apart: one
    /// that gains either while shown covers again.
    private var shownWasHidden: [UUID: Seen] = [:]
    private struct Seen: Equatable {
        var marked: Bool
        var byChat: Bool
    }

    /// With this visit's own Hide and Unhide on top.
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

    func coverRule(hidesMedia: Bool) -> HiddenCoverRule {
        HiddenCoverRule(marks: marks, shown: shown, sentHere: sentHere, hidesMedia: hidesMedia)
    }

    /// Covered messages as their covers, quotes of them as "Hidden message".
    func apply(_ messages: [ChatMessage], hidesMedia: Bool) -> [ChatMessage] {
        // A chat with nothing hidden (most of them) is shown as it is, with no copy.
        guard touches(messages, hidesMedia: hidesMedia) else { return messages }
        // A quote's target that is here is judged as it is now, whatever the quote was told.
        let covered = Set(messages.lazy.filter { self.isCovered($0, hidesMedia: hidesMedia) }.map(\.id))
        // The gallery's word counts only for a target that is not loaded here.
        let here: Set<UUID> = markedElsewhere.isEmpty && mediaElsewhere.isEmpty ? [] : Set(messages.lazy.map(\.id))
        return messages.map { message in
            shows(message, hidesMedia: hidesMedia, covered: covered.contains(message.id)) { covered.contains($0) } loaded: { here.contains($0) }
        }
    }

    /// `coveredHere`: a message loaded here that is covered; `loaded`: a message loaded here.
    func shows(_ message: ChatMessage, hidesMedia: Bool, covered: Bool, coveredHere: (UUID) -> Bool, loaded: (UUID) -> Bool) -> ChatMessage {
        patch(message, hidesMedia: hidesMedia, covered: covered, coveredHere: coveredHere, loaded: loaded)?.apply(to: message) ?? message
    }

    /// Nil when it shows as the model has it.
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

    /// One pass, no copy. False for most chats, which then skip every other step.
    func touches(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        hidesMedia || !marks.isEmpty || !markedElsewhere.isEmpty || messages.contains { $0.isHidden || $0.quote?.isHidden == true }
    }

    var showsAny: Bool { !shown.isEmpty }

    /// Also when there is nothing to ask with.
    mutating func confirm() { mayShow = true }

    /// - Parameter messages: the history at the show: a later Hide is judged against how each was
    ///   hidden then (`coverRehidden`).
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

    /// With the ones hidden now, all that `noteElsewhere` needs told.
    var knownElsewhere: Set<UUID> {
        Set(marks.keys).union(grantedElsewhere).union(markedElsewhere).union(mediaElsewhere)
    }

    /// Hidden messages Show All found in the chat's gallery, as it last told (`marked`, `byChat`).
    mutating func showElsewhere(_ items: [UUID: (marked: Bool, byChat: Bool)]) {
        for (id, hiding) in items {
            shown.insert(id)
            grantedElsewhere.insert(id)
            shownElsewhere.insert(id)
            shownWasHidden[id] = Seen(marked: marks[id] ?? hiding.marked, byChat: hiding.byChat)
        }
    }

    /// How every item the gallery has loaded and that is not loaded here is hidden now (`marked`: as
    /// the store has it; `byChat`: media under Hide Media); the whole set each time. A shown one hidden
    /// since covers again; one no longer hidden stops keeping the chat open; one gone is shown no more.
    /// Returns those whose quotes here must cover now.
    @discardableResult
    mutating func noteElsewhere(_ items: [(id: UUID, marked: Bool, byChat: Bool)], loadedHere: Set<UUID> = []) -> Set<UUID> {
        let told = Set(items.map(\.id))
        let ownMarks = marks
        let markedNow = Set(items.filter { ownMarks[$0.id] ?? $0.marked }.map(\.id))
        let mediaNow = Set(items.filter(\.byChat).map(\.id))
        // A mark now on one known only as media covers it anew, as Hide Media may be off since.
        let newlyHidden = markedNow.subtracting(markedElsewhere).union(mediaNow.subtracting(mediaElsewhere))
        markedElsewhere = markedElsewhere.subtracting(told).union(markedNow)
        mediaElsewhere = mediaElsewhere.subtracting(told).union(mediaNow)
        // Hidden or not as last told: a Hide while it is nowhere to be judged must not find it shown.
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
        // Paged into the history since, which judges them from now on.
        grantedElsewhere.subtract(loadedHere)
        shownElsewhere.subtract(loadedHere)
        for id in again { shownWasHidden[id] = nil }
        return again.union(newlyHidden.subtracting(shown).subtracting(sentHere))
    }

    /// `noteElsewhere` with only what changed since the last note: the same state and answer as with
    /// the full set. `loadedHere` is looked up per id, never scanned.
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

    /// They stay shown: the user just chose them.
    mutating func sent(_ ids: some Sequence<UUID>) {
        sentHere.formUnion(ids)
    }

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

    mutating func settle(_ messages: [ChatMessage]) {
        guard !marks.isEmpty else { return }
        for message in messages where marks[message.id] == message.isHidden { marks[message.id] = nil }
    }

    /// The next show asks.
    mutating func end() {
        shown = []
        sentHere = []
        grantedElsewhere = []
        shownElsewhere = []
        shownWasHidden = [:]
        mayShow = false
        generation += 1
    }

    /// A shown message hidden since it was last looked at covers again. Returns those.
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

    /// - Parameter hiddenElsewhere: the chat holds hidden messages not loaded here: the gallery may be
    ///   showing them.
    mutating func endIfNothingHidden(_ messages: [ChatMessage], hidesMedia: Bool, hiddenElsewhere: Bool = false) {
        guard mayShow || !shown.isEmpty, !hiddenElsewhere else { return }
        if !messages.contains(where: { isHidden($0, hidesMedia: hidesMedia) }) { end() }
    }

    /// From what `HiddenIndex` keeps.
    mutating func endIfNothingHidden(anyHidden: Bool, hiddenElsewhere: Bool) {
        guard mayShow || !shown.isEmpty, !hiddenElsewhere else { return }
        if !anyHidden { end() }
    }

    func showsHidden(_ messages: [ChatMessage], hidesMedia: Bool) -> Bool {
        guard !shown.isEmpty else { return false }
        if messages.contains(where: { shown.contains($0.id) && isHidden($0, hidesMedia: hidesMedia) }) { return true }
        guard !shownElsewhere.isEmpty else { return false }
        if shownElsewhere.count > messages.count { return true }
        let loaded = Set(messages.lazy.map(\.id))
        return shownElsewhere.contains { !loaded.contains($0) }
    }

    /// From what `HiddenIndex` keeps.
    func showsHidden(showsHiddenHere: Bool, loaded: (UUID) -> Bool) -> Bool {
        guard !shown.isEmpty else { return false }
        return showsHiddenHere || shownElsewhere.contains { !loaded($0) }
    }

    /// The last shown one was hidden again, unsent or deleted: the next show asks. An ask under way
    /// keeps its answer.
    mutating func closeIfNothingShows(_ messages: [ChatMessage], hidesMedia: Bool) {
        if mayShow, !showsHidden(messages, hidesMedia: hidesMedia) { mayShow = false }
    }

    mutating func closeIfNothingShows(showsHiddenHere: Bool, loaded: (UUID) -> Bool) {
        if mayShow, !showsHidden(showsHiddenHere: showsHiddenHere, loaded: loaded) { mayShow = false }
    }

    /// The way out of the state the chat is in.
    enum HeaderAction: Equatable {
        case none
        case showAll
        case hideAgain
    }

    func headerAction(_ messages: [ChatMessage], hidesMedia: Bool) -> HeaderAction {
        if showsHidden(messages, hidesMedia: hidesMedia) { return .hideAgain }
        return messages.contains(where: { isHidden($0, hidesMedia: hidesMedia) }) ? .showAll : .none
    }

    func headerAction(anyHidden: Bool, showsHiddenHere: Bool, loaded: (UUID) -> Bool) -> HeaderAction {
        if showsHidden(showsHiddenHere: showsHiddenHere, loaded: loaded) { return .hideAgain }
        return anyHidden ? .showAll : .none
    }
}

/// A conversation's visit as the rest of the app reads it (docs/state-rules.md, "Who else reads the
/// visit"). The conversation owns the visit and mirrors every change here; nothing else changes it.
/// Observe `revision`; `lastChange` says what a bump was.
@MainActor @Observable
final class HiddenVisitState {
    enum End: Equatable, Sendable {
        case hideAgain
        /// Or the phone locked.
        case background
        /// Back, another chat, a page over Messages.
        case left
    }

    enum Change: Equatable, Sendable {
        case none
        case shown
        /// Something that showed covers again, and something else still shows.
        case coveredAgain
        /// Nothing hidden shows any more: the next show asks.
        case closed
        case ended(End)
    }

    private(set) var visit = HiddenVisit()
    private(set) var hidesMedia = false
    /// Bumps on every change of the visit or of the chat's Hide Media.
    private(set) var revision = 0
    private(set) var lastChange = Change.none

    var shownIDs: Set<UUID> { visit.shown }
    var mayShow: Bool { visit.mayShow }

    /// `message`: as the model has it.
    func isCovered(_ message: ChatMessage) -> Bool {
        visit.isCovered(message, hidesMedia: hidesMedia)
    }

    /// For what is read without its whole message (a gallery item). `isHidden`: as the store has it; a
    /// Hide or Unhide made here before that counts.
    func isCovered(id: UUID, isHidden: Bool, carriesMedia: Bool) -> Bool {
        coverRule.isCovered(id: id, isHidden: isHidden, carriesMedia: carriesMedia)
    }

    /// A value, for use off the main thread.
    var coverRule: HiddenCoverRule { visit.coverRule(hidesMedia: hidesMedia) }

    /// `end`: why the visit ended, when it did.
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
            // No reason given: nothing hidden is left in the chat, not the user leaving.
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
    /// True at once on a device with no passcode. A failure buzzes; Cancel says nothing.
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

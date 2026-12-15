import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// Show All and the visit as others read it (docs/state-rules.md, "Messages: hidden messages",
/// "Who else reads the visit"): Show All shows what is loaded at the tap; what pages in later
/// comes covered, with its own Show All; `HiddenVisitState` mirrors each change with one signal.
@MainActor
@Suite struct HiddenVisitStateTests {
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    static func text(_ words: String, hidden: Bool = true) -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: words, date: Date())
        m.isHidden = hidden
        return m
    }

    /// An older page that comes in after Show All comes covered: covers, never a silent mix, and
    /// a second Show All shows it (lead, 2026-12-10).
    @Test func anOlderPageAfterShowAllComesCovered() {
        let loaded = [Self.text("b"), Self.text("c")]
        let older = Self.text("a")
        var visit = HiddenVisit()
        visit.confirm()
        visit.show(loaded.map(\.id), in: loaded)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, false, false])
        // Something hidden shows: the header's word is Hide Again; the new cover's menu has Show All.
        #expect(visit.headerAction([older] + loaded, hidesMedia: false) == .hideAgain)
        visit.show([older.id], in: [older] + loaded)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false, false])
    }

    /// The chat holds hidden messages not loaded here (its gallery may show them): no change of
    /// the loaded history ends the visit for want of hidden messages.
    @Test func hiddenMessagesElsewhereKeepTheVisit() {
        let plain = [Self.text("x", hidden: false)]
        var visit = HiddenVisit()
        visit.confirm()
        let galleryItem = UUID()
        visit.show([galleryItem])
        visit.endIfNothingHidden(plain, hidesMedia: false, hiddenElsewhere: true)
        #expect(visit.shown == [galleryItem])
        visit.endIfNothingHidden(plain, hidesMedia: false)
        #expect(visit.shown.isEmpty && !visit.mayShow)
    }

    /// A gallery item Show All showed keeps the chat open while it is hidden, and covers again
    /// when it is hidden anew after an Unhide (Codex round 39).
    @Test func aGalleryItemShownByShowAllFollowsItsHiding() {
        let state = HiddenVisitState()
        var visit = HiddenVisit()
        visit.confirm()
        let item = UUID()
        visit.showElsewhere([item: (true, false)])
        state.record(visit, hidesMedia: false)
        #expect(!state.isCovered(id: item, isHidden: true, carriesMedia: false))
        // Nothing hidden loaded here shows, but the gallery's item does: the chat stays open.
        visit.closeIfNothingShows([], hidesMedia: false)
        #expect(visit.mayShow)
        // Unhidden on another phone, then hidden again: a new Hide, so it covers.
        visit.noteElsewhere([(item, false, false)])
        #expect(visit.noteElsewhere([(item, true, false)]) == [item])
        state.record(visit, hidesMedia: false)
        #expect(state.isCovered(id: item, isHidden: true, carriesMedia: false))
        visit.closeIfNothingShows([], hidesMedia: false)
        #expect(!visit.mayShow, "nothing hidden shows any more")
    }

    /// A gallery item shown by Show All that is gone (unsent, deleted, the gallery closed) is
    /// shown no more and keeps nothing open; the header says Hide Again while a gallery item
    /// shows, even with nothing hidden loaded here (Codex rounds 41 and 42).
    @Test func aGoneGalleryItemEndsItsGrantAndTheHeaderFollowsTheGallery() {
        var visit = HiddenVisit()
        visit.confirm()
        let item = UUID(), other = UUID()
        visit.showElsewhere([item: (false, true)])
        visit.noteElsewhere([(item, false, true), (other, false, false)])
        #expect(visit.headerAction([Self.text("plain", hidden: false)], hidesMedia: true) == .hideAgain)
        #expect(visit.noteElsewhere([(other, false, false)]) == [item])
        #expect(!visit.shown.contains(item))
        visit.closeIfNothingShows([], hidesMedia: true)
        #expect(!visit.mayShow, "nothing hidden shows: the next show asks")
        #expect(visit.headerAction([Self.text("plain", hidden: false)], hidesMedia: true) == .none)
    }

    /// A gallery grant that went unhidden and then left the gallery (it closed) goes too, so a
    /// later Hide elsewhere never finds it shown (Codex rounds 43 and 44).
    @Test func anUnhiddenGalleryGrantGoesWhenTheGalleryCloses() {
        var visit = HiddenVisit()
        visit.confirm()
        let item = UUID()
        visit.showElsewhere([item: (true, false)])
        visit.noteElsewhere([(item, false, false)])
        #expect(visit.shown.contains(item) && !visit.shownElsewhere.contains(item))
        #expect(visit.noteElsewhere([]) == [item])
        #expect(!visit.shown.contains(item) && visit.grantedElsewhere.isEmpty)
    }

    /// The grant starts from how the gallery last told the item was hidden: a change before the
    /// next report (Hide Media turned on) is a new hiding and covers it (Codex rounds 45 and 46).
    @Test func aGalleryGrantStartsFromTheReportItCameFrom() {
        var visit = HiddenVisit()
        visit.confirm()
        let photo = UUID()
        visit.showElsewhere([photo: (true, false)])
        #expect(visit.noteElsewhere([(photo, true, true)]) == [photo])
        #expect(!visit.shown.contains(photo))
    }

    /// A quote here of a message the gallery says is hidden reads "Hidden message" while this
    /// visit does not show it, whatever the history's copy of the quote says yet (Codex round 48).
    @Test func aQuoteOfAMessageTheGallerySaysIsHiddenIsCovered() {
        let target = UUID()
        var reply = Self.text("re", hidden: false)
        reply.quote = ChatQuote(messageID: target, author: "Ana", text: "the words", isHidden: false)
        var visit = HiddenVisit()
        visit.noteElsewhere([(target, true, false)])
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == true)
        visit.confirm()
        visit.showElsewhere([target: (true, false)])
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == false)
    }

    /// What the gallery once told is hidden stays known when the visit ends or the gallery
    /// closes, so a quote of it here stays covered (Codex rounds 49 and 50); a newly hidden item is
    /// returned so its quotes cover at once.
    @Test func theGallerysHidingOutlivesTheVisitAndItsReport() {
        let target = UUID()
        var reply = Self.text("re", hidden: false)
        reply.quote = ChatQuote(messageID: target, author: "Ana", text: "the words", isHidden: false)
        var visit = HiddenVisit()
        #expect(visit.noteElsewhere([(target, true, false)]) == [target])
        visit.confirm()
        visit.showElsewhere([target: (true, false)])
        visit.end()
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == true)
        visit.noteElsewhere([])
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == true)
        // Paged into the history and not hidden there: the history's word wins (Codex round 51).
        var loaded = Self.text("the target", hidden: false)
        loaded.id = target
        #expect(visit.apply([loaded, reply], hidesMedia: false).last?.quote.map(HiddenMessages.isCoveredQuote) == false)
        // Told unhidden: the quote reads again.
        visit.noteElsewhere([(target, false, false)])
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == false)
    }

    /// A photo the gallery told is hidden by Hide Media only: its quotes here read again once Hide
    /// Media is off, though the gallery has closed (Codex round 53).
    @Test func theGallerysMediaHidingFollowsHideMedia() {
        let photo = UUID()
        var reply = Self.text("re", hidden: false)
        reply.quote = ChatQuote(messageID: photo, author: "Ana", text: "Photo", isHidden: false)
        var visit = HiddenVisit()
        visit.noteElsewhere([(photo, false, true)])
        visit.noteElsewhere([])
        #expect(visit.apply([reply], hidesMedia: true).first?.quote.map(HiddenMessages.isCoveredQuote) == true)
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == false)
        // Then marked: newly hidden by its mark, so its quotes cover at once (Codex round 58).
        #expect(visit.noteElsewhere([(photo, true, false)]) == [photo])
    }

    /// The chat closing the visit itself (nothing hidden left in it) says `.closed`, not that the
    /// user left (Codex round 48).
    @Test func theChatEndingItsOwnVisitSaysClosed() {
        let state = HiddenVisitState()
        var visit = HiddenVisit()
        visit.confirm()
        let gone = Self.text("gone")
        visit.show([gone.id], in: [gone])
        state.record(visit, hidesMedia: false)
        visit.endIfNothingHidden([Self.text("plain", hidden: false)], hidesMedia: false)
        state.record(visit, hidesMedia: false)
        #expect(state.lastChange == .closed)
    }

    @Test func eachChangeIsSignalledOnceWithWhatItWas() {
        let loaded = [Self.text("b"), Self.text("c")]
        let state = HiddenVisitState()
        var visit = HiddenVisit()
        var revisions = [state.revision]
        func record(_ end: HiddenVisitState.End? = nil) {
            state.record(visit, hidesMedia: false, end: end)
            revisions.append(state.revision)
        }
        visit.confirm()
        visit.show([loaded[0].id], in: loaded)
        record()
        #expect(state.lastChange == .shown)
        #expect(state.shownIDs == [loaded[0].id])
        // Nothing changed: no signal.
        record()
        #expect(revisions.suffix(2).allSatisfy { $0 == revisions.last })
        visit.show([loaded[1].id], in: loaded)
        record()
        #expect(state.lastChange == .shown)
        visit.hide(loaded[0].id)
        record()
        #expect(state.lastChange == .coveredAgain)
        visit.hide(loaded[1].id)
        record()
        visit.closeIfNothingShows(loaded, hidesMedia: false)
        record()
        #expect(state.lastChange == .closed, "hiding the last shown message")
        visit.confirm()
        visit.show([loaded[0].id], in: loaded)
        record()
        visit.end()
        record(.hideAgain)
        #expect(state.lastChange == .ended(.hideAgain))
        #expect(!state.mayShow && state.shownIDs.isEmpty)
        #expect(Set(revisions).count == revisions.count - 1, "one bump per change, none for no change")
    }

    /// A gallery item, judged without its whole message: hidden by its mark or by the chat's Hide
    /// Media, covered until this visit shows it (a tap, or a Show All that found it loaded).
    @Test func aGalleryItemIsJudgedByItsMarkTheChatAndTheVisit() {
        let state = HiddenVisitState()
        var visit = HiddenVisit()
        state.record(visit, hidesMedia: true)
        let photo = UUID(), text = UUID()
        #expect(state.isCovered(id: photo, isHidden: false, carriesMedia: true))
        #expect(!state.isCovered(id: text, isHidden: false, carriesMedia: false))
        #expect(state.isCovered(id: text, isHidden: true, carriesMedia: false))
        visit.confirm()
        visit.show([photo])
        state.record(visit, hidesMedia: true)
        #expect(!state.isCovered(id: photo, isHidden: false, carriesMedia: true))
        // A Hide made here before the store has it counts.
        visit.hide(photo)
        state.record(visit, hidesMedia: true)
        #expect(state.isCovered(id: photo, isHidden: false, carriesMedia: false))
    }
}

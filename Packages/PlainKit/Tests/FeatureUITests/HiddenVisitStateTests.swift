import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// docs/state-rules.md, "Messages: hidden messages", "Who else reads the visit".
@MainActor
@Suite struct HiddenVisitStateTests {
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    static func text(_ words: String, hidden: Bool = true) -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: words, date: Date())
        m.isHidden = hidden
        return m
    }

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

    /// Its gallery may show them.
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

    /// And covers again when it is hidden anew after an Unhide.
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

    /// Unsent, deleted, or the gallery closed. The header says Hide Again while a gallery item
    /// shows, even with nothing hidden loaded here.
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

    /// So a later Hide elsewhere never finds it shown.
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

    /// A change before the next report (Hide Media turned on) is a new hiding and covers it.
    @Test func aGalleryGrantStartsFromTheReportItCameFrom() {
        var visit = HiddenVisit()
        visit.confirm()
        let photo = UUID()
        visit.showElsewhere([photo: (true, false)])
        #expect(visit.noteElsewhere([(photo, true, true)]) == [photo])
        #expect(!visit.shown.contains(photo))
    }

    /// Whatever the history's copy of the quote says yet.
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

    /// A newly hidden item is returned so its quotes cover at once.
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
        // Paged into the history and not hidden there: the history's word wins.
        var loaded = Self.text("the target", hidden: false)
        loaded.id = target
        #expect(visit.apply([loaded, reply], hidesMedia: false).last?.quote.map(HiddenMessages.isCoveredQuote) == false)
        // Told unhidden: the quote reads again.
        visit.noteElsewhere([(target, false, false)])
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == false)
    }

    /// Its quotes here read again once Hide Media is off, though the gallery has closed.
    @Test func theGallerysMediaHidingFollowsHideMedia() {
        let photo = UUID()
        var reply = Self.text("re", hidden: false)
        reply.quote = ChatQuote(messageID: photo, author: "Ana", text: "Photo", isHidden: false)
        var visit = HiddenVisit()
        visit.noteElsewhere([(photo, false, true)])
        visit.noteElsewhere([])
        #expect(visit.apply([reply], hidesMedia: true).first?.quote.map(HiddenMessages.isCoveredQuote) == true)
        #expect(visit.apply([reply], hidesMedia: false).first?.quote.map(HiddenMessages.isCoveredQuote) == false)
        // Then marked: newly hidden by its mark, so its quotes cover at once.
        #expect(visit.noteElsewhere([(photo, true, false)]) == [photo])
    }

    /// Not that the user left.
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

    /// Hidden by its mark or by the chat's Hide Media, covered until this visit shows it (a tap, or
    /// a Show All that found it loaded).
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

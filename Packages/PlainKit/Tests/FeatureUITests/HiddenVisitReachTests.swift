import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// Show All's reach and the visit as others read it (docs/state-rules.md, "Messages: hidden
/// messages"): every hidden message of the chat at the tap, loaded or not, by id, shows wherever
/// it is read later (an older page, the chat's gallery); one that arrives after the tap, or is
/// hidden only after it, stays covered; the reach goes with the visit. `HiddenVisitState` mirrors
/// each change with one signal.
@Suite struct HiddenVisitReachTests {
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    static func text(_ words: String, hidden: Bool = true) -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: words, date: Date())
        m.isHidden = hidden
        return m
    }

    static func photo() -> ChatMessage {
        var m = text("", hidden: false)
        m.media = [ChatMedia(id: "p/\(m.id)", index: 0, kind: .photo, aspect: 1, thumb: Data([1]), state: .ready)]
        return m
    }

    /// Show All as the conversation does it: the reach taken at the tap from the store's set
    /// (`marked`, `media`) and what is loaded, then the show of what is loaded and within it.
    static func showAll(
        _ visit: inout HiddenVisit, _ loaded: [ChatMessage], marked: Set<UUID> = [], media: Set<UUID> = [], hidesMedia: Bool = false
    ) {
        let reach = visit.reachAtTap(found: (marked, media), loaded: loaded, hidesMedia: hidesMedia)
        let ids = loaded.filter { HiddenMessages.isHidden($0, hidesMedia: hidesMedia) && reach.contains($0.id) }.map(\.id)
        visit.confirm()
        visit.showAll(ids, in: loaded, hidesMedia: hidesMedia, reach: reach)
    }

    /// The history loaded at the tap, an older page read later, and a later arrival.
    @Test func showAllReachesWhatExistedAtTheTapAndNothingAfter() {
        let loaded = [Self.text("b"), Self.text("c")]
        let older = Self.text("a")
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        // The older page comes in after Show All: it shows, no ask.
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false, false])
        // A new hidden message after the tap, and one the new phone's history brings in later
        // (older in the chat's order, but not in the store at the tap): covered (Codex round 34).
        let later = Self.text("d"), imported = Self.text("z")
        #expect(visit.apply([imported, older] + loaded + [later], hidesMedia: false).map(\.isCovered) == [true, false, false, false, true])
    }

    @Test func aTapReachesOnlyItsOwnMessage() {
        let loaded = [Self.text("b"), Self.text("c")]
        let older = Self.text("a")
        var visit = HiddenVisit()
        visit.confirm()
        visit.show([loaded[1].id], in: loaded)
        #expect(visit.reach == nil)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true, false])
    }

    /// Only what was hidden at the tap: an older message hidden only after it, or a photo after
    /// Hide Media went on, stays covered (Codex rounds 30 and 31).
    @Test func whatWasHiddenOnlyAfterTheTapStaysCovered() {
        let loaded = [Self.text("b")]
        let markedThen = Self.text("a"), markedSince = Self.text("z"), photoThen = Self.photo()
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [markedThen.id])
        let history = [photoThen, markedSince, markedThen] + loaded
        #expect(visit.apply(history, hidesMedia: true).map(\.isCovered) == [true, true, false, false])

        // With Hide Media on at the tap, an older photo the store held is within the reach.
        var media = HiddenVisit()
        Self.showAll(&media, loaded, media: [photoThen.id], hidesMedia: true)
        #expect(media.apply([photoThen] + loaded, hidesMedia: true).map(\.isCovered) == [false, false])
    }

    /// Unhidden after the tap (the store's marks lose it; the loaded copy may still say hidden)
    /// and hidden again: the Hide is new, so it covers where it is read; the same for Hide Media
    /// turned off and on (Codex rounds 32 and 33).
    @Test func aMarkLostSinceTheTapLeavesTheReach() {
        let loaded = [Self.text("b")]
        let older = Self.text("a"), photo = Self.photo()
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id], media: [photo.id], hidesMedia: true)
        #expect(visit.apply([photo, older] + loaded, hidesMedia: true).map(\.isCovered) == [false, false, false])
        visit.noteHiding(marks: [loaded[0].id], hidesMedia: false)
        visit.noteHiding(marks: [loaded[0].id, older.id], hidesMedia: true)
        #expect(visit.apply([photo, older] + loaded, hidesMedia: true).map(\.isCovered) == [true, true, false])
    }

    /// A Show All whose ask is still open: its reach, taken at the tap, follows the marks until
    /// the answer, and what left it is not shown even if it was loaded (Codex rounds 33 and 34).
    @Test func aReachWaitingForItsAskFollowsTheMarks() {
        let loaded = [Self.text("b"), Self.text("c")]
        var visit = HiddenVisit()
        var asking = visit.reachAtTap(found: (Set(loaded.map(\.id)), []), loaded: loaded, hidesMedia: false)
        // `c` is Unhidden and hidden again elsewhere during the ask.
        asking = visit.noting(asking, marks: [loaded[0].id], hidesMedia: false)
        asking = visit.noting(asking, marks: Set(loaded.map(\.id)), hidesMedia: false)
        visit.confirm()
        let ids = loaded.filter { asking.contains($0.id) }.map(\.id)
        visit.showAll(ids, in: loaded, hidesMedia: false, reach: asking)
        #expect(visit.apply(loaded, hidesMedia: false).map(\.isCovered) == [false, true])
    }

    /// Hiding the last shown message closes the chat when nothing else is within the reach, and
    /// the reach goes with it; Hide Again ends it whatever it holds.
    @Test func theReachEndsWhenNothingShowsAndWithTheVisit() {
        let loaded = [Self.text("b")]
        let older = Self.text("a")
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded)
        visit.hide(loaded[0].id)
        visit.closeIfNothingShows(loaded, hidesMedia: false)
        #expect(!visit.mayShow && visit.reach == nil)

        // An older hidden message not loaded here keeps the chat open (it may show elsewhere).
        var open = HiddenVisit()
        Self.showAll(&open, loaded, marked: [older.id])
        open.hide(loaded[0].id)
        open.closeIfNothingShows(loaded, hidesMedia: false)
        #expect(open.mayShow && open.reach != nil)
        open.end()
        #expect(open.reach == nil && !open.showsAny)
        #expect(open.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true])
    }

    /// Within the reach, a Hide here covers that message; a second Show All shows it again.
    @Test func aHideWithinTheReachAndASecondShowAll() {
        let loaded = [Self.text("b")]
        let older = Self.text("a")
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        visit.hide(older.id)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, false])
        Self.showAll(&visit, loaded, marked: [older.id])
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false])
    }

    /// A quote of an older message within the reach reads it once that message is here.
    @Test func aQuoteOfAMessageWithinTheReachShowsIt() {
        let loaded = [Self.text("b")]
        let older = Self.text("a")
        var reply = Self.text("re", hidden: false)
        reply.quote = ChatQuote(messageID: older.id, author: "Ana", text: "a", isHidden: true)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded + [reply], marked: [older.id])
        let shown = visit.apply([older] + loaded + [reply], hidesMedia: false)
        #expect(shown.last?.quote.map(HiddenMessages.isCoveredQuote) == false)
    }
}

/// The visit as the gallery reads it: one signal per change, and items judged without their
/// whole message.
@MainActor
@Suite struct HiddenVisitStateTests {
    @Test func eachChangeIsSignalledOnceWithWhatItWas() {
        let loaded = [HiddenVisitReachTests.text("b"), HiddenVisitReachTests.text("c")]
        let older = HiddenVisitReachTests.text("a")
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
        HiddenVisitReachTests.showAll(&visit, loaded, marked: [older.id])
        record()
        #expect(state.lastChange == .shown && state.showAllReach.contains(older.id))
        // The store's marks lose the older message: its reach shrinks (Codex round 34).
        visit.noteHiding(marks: Set(loaded.map(\.id)), hidesMedia: false)
        record()
        #expect(state.lastChange == .coveredAgain)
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
        #expect(!state.mayShow && state.shownIDs.isEmpty && state.showAllReach.isEmpty)
        #expect(Set(revisions).count == revisions.count - 1, "one bump per change, none for no change")
    }

    @Test func aGalleryItemIsJudgedByItsMarkTheChatAndTheReach() {
        let loaded = [HiddenVisitReachTests.text("b")]
        let state = HiddenVisitState()
        var visit = HiddenVisit()
        state.record(visit, hidesMedia: true)
        let older = UUID(), newer = UUID()
        // Hide Media: a photo is covered, a plain unmarked text is not.
        #expect(state.isCovered(id: older, isHidden: false, carriesMedia: true))
        #expect(!state.isCovered(id: older, isHidden: false, carriesMedia: false))
        HiddenVisitReachTests.showAll(&visit, loaded, media: [older], hidesMedia: true)
        state.record(visit, hidesMedia: true)
        // In the store at the tap: shows. Not there then: covered.
        #expect(!state.isCovered(id: older, isHidden: false, carriesMedia: true))
        #expect(state.isCovered(id: newer, isHidden: false, carriesMedia: true))
        #expect(state.isCovered(id: UUID(), isHidden: true, carriesMedia: false))
        // A Hide made here before the store has it counts.
        visit.hide(older)
        state.record(visit, hidesMedia: true)
        #expect(state.isCovered(id: older, isHidden: false, carriesMedia: false))
    }
}

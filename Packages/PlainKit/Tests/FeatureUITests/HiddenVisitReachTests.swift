import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// Show All's reach and the visit as others read it (docs/state-rules.md, "Messages: hidden
/// messages"): every message in this phone's store at the tap (`storeOrder` up to the newest
/// loaded) and hidden then shows wherever it is read later (an older page, the chat's gallery);
/// one that comes in after the tap, or is hidden only after it, stays covered; the reach goes with
/// the visit. `HiddenVisitState` mirrors each change with one signal.
@Suite struct HiddenVisitReachTests {
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    /// A message at store row `row` (the order it came into this phone).
    static func text(_ words: String, row: Int64, hidden: Bool = true) -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: words, date: Date())
        m.isHidden = hidden
        m.storeOrder = row
        return m
    }

    static func photo(row: Int64) -> ChatMessage {
        var m = text("", row: row, hidden: false)
        m.media = [ChatMedia(id: "p/\(row)", index: 0, kind: .photo, aspect: 1, thumb: Data([1]), state: .ready)]
        return m
    }

    /// Show All as the conversation does it: the reach taken at the tap (`marked`: the store's
    /// marks then), then the show of what is loaded and within it.
    static func showAll(_ visit: inout HiddenVisit, _ loaded: [ChatMessage], marked: Set<UUID> = [], hidesMedia: Bool = false) {
        guard let reach = visit.reachAtTap(loaded, marks: marked, hidesMedia: hidesMedia) else { return }
        visit.confirm()
        visit.showAll(loaded.filter { reach.contains($0) }.map(\.id), in: loaded, hidesMedia: hidesMedia, reach: reach)
    }

    /// The history loaded at the tap, an older page read later, and what comes in after.
    @Test func showAllReachesWhatWasHereAtTheTapAndNothingAfter() {
        let loaded = [Self.text("b", row: 100), Self.text("c", row: 200)]
        let older = Self.text("a", row: 50)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        #expect(visit.reach?.upTo == 200)
        // The older page comes in after Show All: it shows, no ask.
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false, false])
        // A new message after the tap, and an older one the new phone's history brings in later
        // (its mark may have come first): their rows are later, so they stay covered (Codex
        // rounds 30, 34, 35).
        let later = Self.text("d", row: 201), imported = Self.text("z", row: 202)
        visit.noteHiding(marks: Set(loaded.map(\.id) + [older.id, imported.id]), in: loaded, hidesMedia: false)
        #expect(visit.apply([imported, older] + loaded + [later], hidesMedia: false).map(\.isCovered) == [true, false, false, false, true])
    }

    @Test func aTapReachesOnlyItsOwnMessage() {
        let loaded = [Self.text("b", row: 100), Self.text("c", row: 200)]
        let older = Self.text("a", row: 50)
        var visit = HiddenVisit()
        visit.confirm()
        visit.show([loaded[1].id], in: loaded)
        #expect(visit.reach == nil)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true, false])
    }

    /// Only what was hidden at the tap: an older message marked only after it, or a photo after
    /// Hide Media went on, stays covered (Codex rounds 30 and 31).
    @Test func whatWasHiddenOnlyAfterTheTapStaysCovered() {
        let loaded = [Self.text("b", row: 100)]
        let markedThen = Self.text("a", row: 50), markedSince = Self.text("z", row: 40), photo = Self.photo(row: 30)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [markedThen.id])
        let history = [photo, markedSince, markedThen] + loaded
        #expect(visit.apply(history, hidesMedia: true).map(\.isCovered) == [true, true, false, false])

        // With Hide Media on at the tap, an older photo is within the reach.
        var media = HiddenVisit()
        Self.showAll(&media, loaded, hidesMedia: true)
        #expect(media.apply([photo] + loaded, hidesMedia: true).map(\.isCovered) == [false, false])
    }

    /// A message of the reach whose hiding ended since the tap (the store's marks lost it; Hide
    /// Media off), then hidden again: the Hide is new, so it covers where it is read (Codex rounds
    /// 32, 33, 35). Loaded ones shown at the tap keep their own grant.
    @Test func aHidingThatEndedLeavesTheVisit() {
        let loaded = [Self.text("b", row: 100), Self.text("c", row: 150)]
        let older = Self.text("a", row: 50), photo = Self.photo(row: 40)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id], hidesMedia: true)
        #expect(visit.apply([photo, older] + loaded, hidesMedia: true).map(\.isCovered) == [false, false, false, false])
        // The store's marks lose `older` and `c` (c's loaded copy still says hidden), Hide Media
        // goes off; then all come back.
        visit.noteHiding(marks: [loaded[0].id], in: loaded, hidesMedia: false)
        visit.noteHiding(marks: [loaded[0].id, loaded[1].id, older.id], in: loaded, hidesMedia: true)
        #expect(visit.apply([photo, older] + loaded, hidesMedia: true).map(\.isCovered) == [true, true, false, false])
    }

    /// A Show All whose ask is still open: its reach, taken at the tap, follows the marks until
    /// the answer, and what left it is not shown even if it was loaded (Codex rounds 33 and 34).
    @Test func aReachWaitingForItsAskFollowsTheMarks() throws {
        let loaded = [Self.text("b", row: 100), Self.text("c", row: 200)]
        var visit = HiddenVisit()
        var asking = try #require(visit.reachAtTap(loaded, marks: [], hidesMedia: false))
        // `c` is Unhidden and hidden again elsewhere during the ask.
        asking = visit.noting(asking, marks: [loaded[0].id], hidesMedia: false)
        asking = visit.noting(asking, marks: Set(loaded.map(\.id)), hidesMedia: false)
        visit.confirm()
        visit.showAll(loaded.filter { asking.contains($0) }.map(\.id), in: loaded, hidesMedia: false, reach: asking)
        #expect(visit.apply(loaded, hidesMedia: false).map(\.isCovered) == [false, true])
    }

    /// The user's Hide of the last shown message ends the unlock and the reach, whatever else
    /// the reach holds (owner, 2026-12-10; Codex round 35). A change that comes in keeps the chat
    /// open while the reach holds something not loaded; Hide Again ends it whatever it holds.
    @Test func hidingTheLastShownMessageEndsTheUnlock() {
        let loaded = [Self.text("b", row: 100)]
        let older = Self.text("a", row: 50)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        visit.hide(loaded[0].id)
        visit.closeIfNothingShows(loaded, hidesMedia: false, reachKeepsOpen: false)
        #expect(!visit.mayShow && visit.reach == nil)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true])

        var open = HiddenVisit()
        Self.showAll(&open, loaded, marked: [older.id])
        // A change that came in with nothing loaded showing: the older one may still show in
        // the gallery.
        open.closeIfNothingShows([], hidesMedia: false)
        #expect(open.mayShow && open.reach != nil)
        // Nothing hidden loaded is no reason to end while the reach holds more (Codex round 35).
        open.endIfNothingHidden([], hidesMedia: false)
        #expect(open.reach != nil)
        open.end()
        #expect(open.reach == nil && !open.showsAny)
    }

    /// Within the reach, a Hide here covers that message; a second Show All shows it again.
    @Test func aHideWithinTheReachAndASecondShowAll() {
        let loaded = [Self.text("b", row: 100)]
        let older = Self.text("a", row: 50)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        visit.hide(older.id)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, false])
        Self.showAll(&visit, loaded, marked: [older.id])
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false])
    }

    /// A quote of an older message within the reach reads it once that message is here.
    @Test func aQuoteOfAMessageWithinTheReachShowsIt() {
        let loaded = [Self.text("b", row: 100)]
        let older = Self.text("a", row: 50)
        var reply = Self.text("re", row: 120, hidden: false)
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
        let loaded = [HiddenVisitReachTests.text("b", row: 100), HiddenVisitReachTests.text("c", row: 200)]
        let older = HiddenVisitReachTests.text("a", row: 50)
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
        #expect(state.lastChange == .shown && state.showsAllReach)
        // The store's marks lose the older message: the reach shrinks (Codex round 34).
        visit.noteHiding(marks: Set(loaded.map(\.id)), in: loaded, hidesMedia: false)
        record()
        #expect(state.lastChange == .coveredAgain)
        visit.hide(loaded[0].id)
        record()
        #expect(state.lastChange == .coveredAgain)
        visit.hide(loaded[1].id)
        record()
        visit.closeIfNothingShows(loaded, hidesMedia: false, reachKeepsOpen: false)
        record()
        #expect(state.lastChange == .closed, "hiding the last shown message")
        visit.confirm()
        visit.show([loaded[0].id], in: loaded)
        record()
        visit.end()
        record(.hideAgain)
        #expect(state.lastChange == .ended(.hideAgain))
        #expect(!state.mayShow && state.shownIDs.isEmpty && !state.showsAllReach)
        #expect(Set(revisions).count == revisions.count - 1, "one bump per change, none for no change")
    }

    @Test func aGalleryItemIsJudgedByItsMarkTheChatAndTheReach() {
        let loaded = [HiddenVisitReachTests.text("b", row: 100)]
        let state = HiddenVisitState()
        var visit = HiddenVisit()
        state.record(visit, hidesMedia: true)
        let older = UUID(), newer = UUID()
        // Hide Media: a photo is covered, a plain unmarked text is not.
        #expect(state.isCovered(id: older, storeOrder: 50, isHidden: false, carriesMedia: true))
        #expect(!state.isCovered(id: older, storeOrder: 50, isHidden: false, carriesMedia: false))
        HiddenVisitReachTests.showAll(&visit, loaded, hidesMedia: true)
        state.record(visit, hidesMedia: true)
        // Here at the tap: shows. Came in after it: covered.
        #expect(!state.isCovered(id: older, storeOrder: 50, isHidden: false, carriesMedia: true))
        #expect(state.isCovered(id: newer, storeOrder: 300, isHidden: false, carriesMedia: true))
        // Marked after the tap (not among the marks then): covered.
        #expect(state.isCovered(id: UUID(), storeOrder: 40, isHidden: true, carriesMedia: false))
        // A Hide made here before the store has it counts.
        visit.hide(older)
        state.record(visit, hidesMedia: true)
        #expect(state.isCovered(id: older, storeOrder: 50, isHidden: false, carriesMedia: false))
    }
}

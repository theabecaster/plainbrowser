import BrowserCore
import Foundation
import Testing
@testable import FeatureUI

/// Show All's reach and the visit as others read it (docs/state-rules.md, "Messages: hidden
/// messages"): every hidden message of the chat that exists at the tap shows, wherever it is read
/// later (an older page, the chat's gallery); one that arrives after stays covered; the reach goes
/// with the visit. `HiddenVisitState` mirrors each change with one signal.
@Suite struct HiddenVisitReachTests {
    static let ana = ChatPerson(id: UUID(), name: "Ana", handle: "ana")

    /// A message at `key` in the store's order, dated `seconds` (its sender's clock: by default
    /// in step with the order).
    static func text(_ words: String, at key: Int64, dated seconds: TimeInterval? = nil, hidden: Bool = true) -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: words, date: Date(timeIntervalSince1970: seconds ?? Double(key)))
        m.isHidden = hidden
        m.sortKey = key
        return m
    }

    static func photo(at key: Int64) -> ChatMessage {
        var m = text("", at: key, hidden: false)
        m.media = [ChatMedia(id: "p/\(key)", index: 0, kind: .photo, aspect: 1, thumb: Data([1]), state: .ready)]
        return m
    }

    /// Show All as the conversation does it: the reach taken at the tap, then the show.
    static func showAll(_ visit: inout HiddenVisit, _ loaded: [ChatMessage], marked: Set<UUID> = [], hidesMedia: Bool = false) {
        let reach = visit.reachAtTap(loaded, marked: marked, hidesMedia: hidesMedia)
        let hidden = loaded.filter { HiddenMessages.isHidden($0, hidesMedia: hidesMedia) }.map(\.id)
        visit.confirm()
        visit.showAll(hidden, in: loaded, hidesMedia: hidesMedia, reach: reach)
    }

    /// The history loaded at the tap (oldest first), an older page read later, and later arrivals.
    @Test func showAllReachesOlderPagesButNotLaterArrivals() {
        let loaded = [Self.text("b", at: 100), Self.text("c", at: 200)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        #expect(visit.showAllBefore == 100)
        // The older page comes in after Show All: it shows, no ask.
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false, false])
        // A new hidden message after the tap: covered, also one its sender dated before
        // everything loaded (a late delivery: the store puts it last).
        let later = Self.text("d", at: 300), late = Self.text("e", at: 301, dated: 10)
        #expect(visit.apply([older] + loaded + [later, late], hidesMedia: false).map(\.isCovered) == [false, false, false, true, true])
    }

    @Test func aTapReachesOnlyItsOwnMessage() {
        let loaded = [Self.text("b", at: 100), Self.text("c", at: 200)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        visit.confirm()
        visit.show([loaded[1].id], in: loaded)
        #expect(visit.showAllBefore == nil)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true, false])
    }

    /// The reach is what was hidden at the tap: an older message hidden only after it (on
    /// another device, before it was ever loaded here) or a photo after Hide Media went on stays
    /// covered (Codex rounds 30 and 31).
    @Test func whatWasHiddenOnlyAfterTheTapStaysCovered() {
        let loaded = [Self.text("b", at: 100)]
        let markedThen = Self.text("a", at: 50), markedSince = Self.text("z", at: 40)
        let photoThen = Self.photo(at: 30)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [markedThen.id])
        // Hide Media is turned on after the tap, while b keeps the chat open.
        let history = [photoThen, markedSince, markedThen] + loaded
        #expect(visit.apply(history, hidesMedia: true).map(\.isCovered) == [true, true, false, false])

        // With Hide Media on at the tap, an older photo is within the reach.
        var media = HiddenVisit()
        Self.showAll(&media, loaded, hidesMedia: true)
        #expect(media.apply([photoThen] + loaded, hidesMedia: true).map(\.isCovered) == [false, false])
    }

    /// The reach is taken at the tap: an older page that comes in during the ask, before the
    /// show, is within it (Codex round 30).
    @Test func theReachIsTakenAtTheTap() {
        let loaded = [Self.text("b", at: 100), Self.text("c", at: 200)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        let reach = visit.reachAtTap(loaded, marked: [older.id], hidesMedia: false)
        visit.confirm()
        // The ask ends after the older page came in.
        visit.showAll(loaded.map(\.id), in: [older] + loaded, hidesMedia: false, reach: reach)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false, false])
    }

    /// Hiding the last shown message closes the chat, and the reach goes with it: an older page
    /// read later covers, and the next show asks.
    @Test func theReachEndsWhenNothingShowsAndWithTheVisit() {
        let loaded = [Self.text("b", at: 100)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        visit.hide(loaded[0].id)
        visit.closeIfNothingShows(loaded, hidesMedia: false)
        #expect(!visit.mayShow)
        #expect(visit.showAllBefore == nil)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true])

        var again = HiddenVisit()
        Self.showAll(&again, loaded, marked: [older.id])
        again.end()
        #expect(again.showAllBefore == nil && !again.showsAny)
        #expect(again.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true])
    }

    /// Within the reach, a Hide here covers that message; so does one from another device of a
    /// message seen here unhidden first.
    @Test func aHideWithinTheReachCoversThatMessage() {
        let loaded = [Self.text("b", at: 100), Self.text("c", at: 200)]
        let oldest = Self.text("z", at: 10)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [oldest.id])
        #expect(visit.coverRehidden([oldest] + loaded, hidesMedia: false).isEmpty)
        visit.hide(oldest.id)
        #expect(visit.apply([oldest] + loaded, hidesMedia: false).map(\.isCovered) == [true, false, false])
    }

    /// A message the server has not confirmed (the engine's key from `1 << 62`) is never the
    /// boundary: with only such messages loaded there is no reach, and none is ever within one
    /// (Codex round 32).
    @Test func pendingMessagesAreNeitherTheBoundaryNorWithinIt() {
        let pending = Self.text("sending", at: HiddenVisit.pendingKeys + 7)
        var visit = HiddenVisit()
        #expect(visit.reachAtTap([pending], marked: [], hidesMedia: true) == nil)
        let loaded = [Self.text("b", at: 100), pending]
        Self.showAll(&visit, loaded, hidesMedia: true)
        #expect(visit.showAllBefore == 100)
        let arriving = Self.photo(at: 150)
        #expect(visit.apply(loaded + [arriving], hidesMedia: true).map(\.isCovered) == [false, false, true])
    }

    /// Unhidden after the tap and hidden again (on another device, never loaded here): the Hide
    /// is new, so it covers where it is read; the same for Hide Media turned off and on (Codex
    /// round 32).
    @Test func aMarkLostSinceTheTapLeavesTheReach() {
        let loaded = [Self.text("b", at: 100)]
        let older = Self.text("a", at: 50), photo = Self.photo(at: 40)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id], hidesMedia: true)
        #expect(visit.apply([photo, older] + loaded, hidesMedia: true).map(\.isCovered) == [false, false, false])
        // The store's marks lose `older` (the loaded copy may still say hidden), Hide Media goes
        // off; then both come back.
        visit.noteHiding(marks: [loaded[0].id], hidesMedia: false)
        visit.noteHiding(marks: [loaded[0].id, older.id], hidesMedia: true)
        #expect(visit.apply([photo, older] + loaded, hidesMedia: true).map(\.isCovered) == [true, true, false])
    }

    /// A Show All whose ask is still open: its reach, taken at the tap, follows the marks until
    /// the answer (Codex round 33).
    @Test func aReachWaitingForItsAskFollowsTheMarks() {
        let loaded = [Self.text("b", at: 100)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        var asking = visit.reachAtTap(loaded, marked: [older.id], hidesMedia: false)
        // Unhidden and hidden again elsewhere during the ask.
        asking = asking.map { visit.noting($0, marks: [loaded[0].id], hidesMedia: false) }
        asking = asking.map { visit.noting($0, marks: [loaded[0].id, older.id], hidesMedia: false) }
        visit.confirm()
        visit.showAll([loaded[0].id], in: loaded, hidesMedia: false, reach: asking)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, false])
    }

    /// A second Show All shows again what an earlier cover took out of the first one's reach.
    @Test func aSecondShowAllRenewsWhatItFindsHidden() {
        let loaded = [Self.text("b", at: 100), Self.text("c", at: 200)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        Self.showAll(&visit, loaded, marked: [older.id])
        visit.hide(older.id)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, false, false])
        Self.showAll(&visit, loaded, marked: [older.id])
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false, false])
    }

    /// A quote of an older message within the reach reads it once that message is here.
    @Test func aQuoteOfAMessageWithinTheReachShowsIt() {
        let loaded = [Self.text("b", at: 100)]
        let older = Self.text("a", at: 50)
        var reply = Self.text("re", at: 120, hidden: false)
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
        let loaded = [HiddenVisitReachTests.text("b", at: 100), HiddenVisitReachTests.text("c", at: 200)]
        let older = HiddenVisitReachTests.text("a", at: 50)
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
        #expect(state.lastChange == .shown && state.showAllBefore == 100)
        // An older message within the reach hidden again from another device, seen shown first.
        var seen = older
        seen.isHidden = false
        _ = visit.coverRehidden([seen] + loaded, hidesMedia: false)
        record()
        _ = visit.coverRehidden([older] + loaded, hidesMedia: false)
        record()
        #expect(state.lastChange == .coveredAgain, "a reach message covered again (Codex round 30)")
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
        #expect(!state.mayShow && state.shownIDs.isEmpty && state.showAllBefore == nil)
        #expect(Set(revisions).count == revisions.count - 1, "one bump per change, none for no change")
    }

    @Test func aGalleryItemIsJudgedByItsMarkTheChatAndTheReach() {
        let loaded = [HiddenVisitReachTests.text("b", at: 100)]
        let state = HiddenVisitState()
        var visit = HiddenVisit()
        state.record(visit, hidesMedia: true)
        let older = UUID(), newer = UUID()
        // Hide Media: a photo is covered, a plain unmarked text is not.
        #expect(state.isCovered(id: older, sortKey: 50, isHidden: false, carriesMedia: true))
        #expect(!state.isCovered(id: older, sortKey: 50, isHidden: false, carriesMedia: false))
        HiddenVisitReachTests.showAll(&visit, loaded, hidesMedia: true)
        state.record(visit, hidesMedia: true)
        // An older photo, hidden by the chat at the tap: shows. Arrived after the tap: covered.
        #expect(!state.isCovered(id: older, sortKey: 50, isHidden: false, carriesMedia: true))
        #expect(state.isCovered(id: newer, sortKey: 300, isHidden: false, carriesMedia: true))
        // Marked after the tap (not among the marks then): covered.
        #expect(state.isCovered(id: UUID(), sortKey: 40, isHidden: true, carriesMedia: false))
        // A Hide made here before the store has it counts.
        visit.hide(older)
        state.record(visit, hidesMedia: true)
        #expect(state.isCovered(id: older, sortKey: 50, isHidden: false, carriesMedia: false))
    }
}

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

    static func text(_ words: String, at seconds: TimeInterval, hidden: Bool = true) -> ChatMessage {
        var m = ChatMessage(id: UUID(), sender: ana, isOwn: false, text: words, date: Date(timeIntervalSince1970: seconds))
        m.isHidden = hidden
        return m
    }

    /// The history loaded at the tap (oldest first), an older page read later, and later arrivals.
    @Test func showAllReachesOlderPagesButNotLaterArrivals() {
        let loaded = [Self.text("b", at: 100), Self.text("c", at: 200)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        visit.confirm()
        visit.showAll(loaded.map(\.id), in: loaded, hidesMedia: false)
        #expect(visit.showAllBefore == Date(timeIntervalSince1970: 100))
        // The older page comes in after Show All: it shows, no ask.
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [false, false, false])
        // A new hidden message after the tap, and a late delivery dated among the loaded: covered.
        let later = Self.text("d", at: 300), late = Self.text("e", at: 150)
        let history = [older, loaded[0], late, loaded[1], later]
        #expect(visit.apply(history, hidesMedia: false).map(\.isCovered) == [false, false, true, false, true])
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

    /// Hiding the last shown message closes the chat, and the reach goes with it: an older page
    /// read later covers, and the next show asks.
    @Test func theReachEndsWhenNothingShowsAndWithTheVisit() {
        let loaded = [Self.text("b", at: 100)]
        let older = Self.text("a", at: 50)
        var visit = HiddenVisit()
        visit.confirm()
        visit.showAll(loaded.map(\.id), in: loaded, hidesMedia: false)
        visit.hide(loaded[0].id)
        visit.closeIfNothingShows(loaded, hidesMedia: false)
        #expect(!visit.mayShow)
        #expect(visit.showAllBefore == nil)
        #expect(visit.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true])

        var again = HiddenVisit()
        again.confirm()
        again.showAll(loaded.map(\.id), in: loaded, hidesMedia: false)
        again.end()
        #expect(again.showAllBefore == nil && !again.showsAny)
        #expect(again.apply([older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true])
    }

    /// Within the reach, a Hide here, or one from another device after the message was seen,
    /// covers it again.
    @Test func aHideWithinTheReachCoversThatMessage() {
        let loaded = [Self.text("b", at: 100), Self.text("c", at: 200)]
        var older = Self.text("a", at: 50, hidden: false)
        let oldest = Self.text("z", at: 10)
        var visit = HiddenVisit()
        visit.confirm()
        visit.showAll(loaded.map(\.id), in: loaded, hidesMedia: false)
        // Seen once as it was (not hidden), then hidden from another device: covered.
        #expect(visit.coverRehidden([oldest, older] + loaded, hidesMedia: false).isEmpty)
        older.isHidden = true
        #expect(visit.coverRehidden([oldest, older] + loaded, hidesMedia: false) == [older.id])
        visit.hide(oldest.id)
        #expect(visit.apply([oldest, older] + loaded, hidesMedia: false).map(\.isCovered) == [true, true, false, false])
    }

    /// A quote of an older message within the reach reads it once that message is here.
    @Test func aQuoteOfAMessageWithinTheReachShowsIt() {
        let loaded = [Self.text("b", at: 100)]
        let older = Self.text("a", at: 50)
        var reply = Self.text("re", at: 120, hidden: false)
        reply.quote = ChatQuote(messageID: older.id, author: "Ana", text: "a", isHidden: true)
        var visit = HiddenVisit()
        visit.confirm()
        visit.showAll(loaded.map(\.id), in: loaded, hidesMedia: false)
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
        visit.showAll(loaded.map(\.id), in: loaded, hidesMedia: false)
        record()
        #expect(state.lastChange == .shown && state.showAllBefore == Date(timeIntervalSince1970: 100))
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
        #expect(state.isCovered(id: older, date: Date(timeIntervalSince1970: 50), isHidden: false, carriesMedia: true))
        #expect(!state.isCovered(id: older, date: Date(timeIntervalSince1970: 50), isHidden: false, carriesMedia: false))
        visit.confirm()
        visit.showAll(loaded.map(\.id), in: loaded, hidesMedia: true)
        state.record(visit, hidesMedia: true)
        // Older than the reach: shows. Arrived after the tap: covered.
        #expect(!state.isCovered(id: older, date: Date(timeIntervalSince1970: 50), isHidden: true, carriesMedia: true))
        #expect(state.isCovered(id: newer, date: Date(timeIntervalSince1970: 300), isHidden: false, carriesMedia: true))
        // A Hide made here before the store has it counts.
        visit.hide(older)
        state.record(visit, hidesMedia: true)
        #expect(state.isCovered(id: older, date: Date(timeIntervalSince1970: 50), isHidden: false, carriesMedia: false))
    }
}

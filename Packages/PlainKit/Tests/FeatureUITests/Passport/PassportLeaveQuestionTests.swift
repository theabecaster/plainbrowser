import Testing
@testable import FeatureUI

/// Sign Out's and Delete Account's questions (`PassportLeaveQuestion`): one up at a time; one
/// whose control the list took off the screen blocks nothing; nothing here takes a question down.
@MainActor
struct PassportLeaveQuestionTests {
    /// One question at a time, while its control shows.
    @Test func aQuestionUpBlocksTheOther() {
        var q = PassportLeaveQuestion()
        q.shown(.signOut)
        q.shown(.delete)
        let asked1 = q.ask(.signOut)
        #expect(asked1)
        #expect(q.up == .signOut)
        let asked2 = q.ask(.delete)
        #expect(!asked2)
        #expect(q.asked == .signOut)
        q.answered(.signOut)
        #expect(q.up == nil)
        let asked3 = q.ask(.delete)
        #expect(asked3)
        #expect(q.asked == .delete)
    }

    /// Its control taken off the screen with the question up (the list re-laid, scrolled, the
    /// window resized): the question is no longer up, so the other one can be asked, and Start
    /// Fresh asks past it. Before 2026-12-16 it stayed up for good and blocked them all.
    @Test func aQuestionWhoseControlLeftBlocksNothing() {
        var q = PassportLeaveQuestion()
        q.shown(.signOut)
        q.shown(.delete)
        let asked4 = q.ask(.signOut)
        #expect(asked4)
        q.left(.signOut)
        #expect(q.up == nil)
        let asked5 = q.ask(.delete)
        #expect(asked5)
        #expect(q.asked == .delete)
        #expect(q.up == .delete)
        // The first one's control comes back: its old question does not come with it.
        q.shown(.signOut)
        #expect(q.asked == .delete)
    }

    /// Nothing but an answer takes a question down: its control leaving and coming back (as a
    /// sheet over the list may make it) leaves it asked, and up again once it shows.
    @Test func aControlLeavingNeverTakesItsQuestionDown() {
        var q = PassportLeaveQuestion()
        q.shown(.delete)
        let asked6 = q.ask(.delete)
        #expect(asked6)
        q.left(.delete)
        #expect(q.asked == .delete)
        q.shown(.delete)
        #expect(q.up == .delete)
        // Asked again from the control while it is up: refused, nothing changes.
        let asked7 = q.ask(.delete)
        #expect(!asked7)
        #expect(q.asked == .delete)
    }

    /// An answer for the question not asked changes nothing.
    @Test func anAnswerForAnotherQuestionChangesNothing() {
        var q = PassportLeaveQuestion()
        let asked8 = q.ask(.signOut)
        #expect(asked8)
        q.answered(.delete)
        #expect(q.asked == .signOut)
    }

    /// Start Fresh's question (or the code alert) comes up past a question whose control left:
    /// that one is let go, so its row coming back never brings it up beside Start Fresh's. A live
    /// one is never let go.
    @Test func anotherQuestionLetsAStaleOneGo() {
        var q = PassportLeaveQuestion()
        let asked = q.ask(.signOut)
        #expect(asked)
        let live = q.dropStale()
        #expect(live == nil)
        #expect(q.asked == .signOut)
        q.left(.signOut)
        let stale = q.dropStale()
        #expect(stale == .signOut)
        #expect(q.asked == nil)
        q.shown(.signOut)
        #expect(q.up == nil)
    }
}

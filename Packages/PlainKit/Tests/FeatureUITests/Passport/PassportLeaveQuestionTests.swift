import Testing
@testable import FeatureUI

/// Sign Out's and Delete Account's questions (`PassportLeaveQuestion`): one up at a time; one
/// whose control the list took off the screen blocks nothing; nothing here takes a question down.
struct PassportLeaveQuestionTests {
    /// One question at a time, while its control shows.
    @Test func aQuestionUpBlocksTheOther() {
        var q = PassportLeaveQuestion()
        q.shown(.signOut)
        q.shown(.delete)
        #expect(q.ask(.signOut))
        #expect(q.up == .signOut)
        #expect(!q.ask(.delete))
        #expect(q.asked == .signOut)
        q.answered(.signOut)
        #expect(q.up == nil)
        #expect(q.ask(.delete))
        #expect(q.asked == .delete)
    }

    /// Its control taken off the screen with the question up (the list re-laid, scrolled, the
    /// window resized): the question is no longer up, so the other one can be asked, and Start
    /// Fresh asks past it. Before 2026-12-16 it stayed up for good and blocked them all.
    @Test func aQuestionWhoseControlLeftBlocksNothing() {
        var q = PassportLeaveQuestion()
        q.shown(.signOut)
        q.shown(.delete)
        #expect(q.ask(.signOut))
        q.left(.signOut)
        #expect(q.up == nil)
        #expect(q.ask(.delete))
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
        #expect(q.ask(.delete))
        q.left(.delete)
        #expect(q.asked == .delete)
        q.shown(.delete)
        #expect(q.up == .delete)
        // Asked again from the control while it is up: refused, nothing changes.
        #expect(!q.ask(.delete))
        #expect(q.asked == .delete)
    }

    /// An answer for the question not asked changes nothing.
    @Test func anAnswerForAnotherQuestionChangesNothing() {
        var q = PassportLeaveQuestion()
        #expect(q.ask(.signOut))
        q.answered(.delete)
        #expect(q.asked == .signOut)
    }
}

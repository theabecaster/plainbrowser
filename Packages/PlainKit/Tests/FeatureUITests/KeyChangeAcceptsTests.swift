import Testing
@testable import FeatureUI

/// Accept's haptic waits for the engine (docs/ui-motion.md §6.5): it plays once the accepted row
/// shows settled, never on the tap, and never for a row another device settled.
@MainActor
@Suite struct KeyChangeAcceptsTests {
    @Test func theTapAloneSaysNothing() {
        var accepts = KeyChangeAccepts<Int>()
        accepts.accept(1)
        let early = accepts.confirm([(1, true)])
        #expect(!early, "the row still waits: the engine has not answered")
        #expect(accepts.waiting == [1])
    }

    @Test func theSettledRowSaysItOnce() {
        var accepts = KeyChangeAccepts<Int>()
        accepts.accept(1)
        accepts.accept(2)
        let first = accepts.confirm([(1, false), (2, false)])
        let again = accepts.confirm([(1, false), (2, false)])
        #expect(first, "one success for both rows")
        #expect(!again, "and never again")
        #expect(accepts.waiting.isEmpty)
    }

    @Test func aRowSettledElsewhereSaysNothing() {
        var accepts = KeyChangeAccepts<Int>()
        let unasked = accepts.confirm([(3, false)])
        accepts.accept(1)
        let elsewhere = accepts.confirm([(3, false)])
        let mine = accepts.confirm([(1, false)])
        #expect(!unasked)
        #expect(!elsewhere, "row 3 was not accepted here; row 1 is not on screen yet")
        #expect(mine)
    }
}

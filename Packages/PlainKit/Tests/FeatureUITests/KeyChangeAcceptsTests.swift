import Testing
@testable import FeatureUI

/// Accept's haptic waits for the engine (docs/ui-motion.md §6.5): it plays once the accepted row
/// shows settled, never on the tap, and never for a row another device settled.
@Suite struct KeyChangeAcceptsTests {
    @Test func theTapAloneSaysNothing() {
        var accepts = KeyChangeAccepts<Int>()
        accepts.accept(1)
        #expect(!accepts.confirm([(1, true)]), "the row still waits: the engine has not answered")
        #expect(accepts.waiting == [1])
    }

    @Test func theSettledRowSaysItOnce() {
        var accepts = KeyChangeAccepts<Int>()
        accepts.accept(1)
        accepts.accept(2)
        #expect(accepts.confirm([(1, false), (2, false)]), "one success for both rows")
        #expect(!accepts.confirm([(1, false), (2, false)]), "and never again")
        #expect(accepts.waiting.isEmpty)
    }

    @Test func aRowSettledElsewhereSaysNothing() {
        var accepts = KeyChangeAccepts<Int>()
        #expect(!accepts.confirm([(3, false)]))
        accepts.accept(1)
        #expect(!accepts.confirm([(3, false)]), "row 3 was not accepted here; row 1 is not on screen yet")
        #expect(accepts.confirm([(1, false)]))
    }
}

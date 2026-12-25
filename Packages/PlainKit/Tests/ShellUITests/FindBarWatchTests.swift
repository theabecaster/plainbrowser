import Testing
@testable import ShellUI

/// When Plain asks for a find bar UIKit lost again, and when it lets Find go.
@MainActor struct FindBarWatchTests {
    private var watch = FindBarWatch(patience: 4)

    private mutating func look(samePage: Bool = true, shows: Bool, isBack: Bool = true, covered: Bool = false) -> FindBarWatch.Step {
        watch.check(isSamePage: samePage, shows: shows, isBack: isBack, isCovered: covered)
    }

    @Test mutating func aLostBarIsAskedForOnceItIsBackInItsWindow() {
        #expect(look(shows: true) == .wait)
        watch.barTakenOut()
        #expect(look(shows: false, isBack: false) == .wait)
        #expect(watch.isLost)
        #expect(look(shows: false) == .askAgain)
        #expect(look(shows: true) == .wait)
        #expect(!watch.isLost)
    }

    @Test mutating func aRecoveryThatFailsOnceGivesUp() {
        #expect(look(shows: true) == .wait)
        watch.barTakenOut()
        #expect(look(shows: false) == .askAgain)
        var steps: [FindBarWatch.Step] = []
        while steps.last != .end, steps.count < 10 { steps.append(look(shows: false)) }
        #expect(steps == [.wait, .wait, .end])
    }

    @Test mutating func aSecondLossIsLetGoUnlessAKeyboardConnected() {
        for connects in [true, false] {
            watch = FindBarWatch(patience: 4)
            _ = look(shows: true)
            watch.barTakenOut()
            #expect(look(shows: false) == .askAgain)
            #expect(look(shows: true) == .wait)
            if connects { watch.keyboardConnected() }
            watch.barTakenOut()
            #expect(look(shows: false) == (connects ? .askAgain : .end))
        }
    }

    /// The field can still be in its window at that look, and a keyboard may have just connected.
    @Test mutating func aCloseByThePersonIsFinal() {
        #expect(look(shows: true) == .wait)
        watch.keyboardConnected()
        #expect(look(shows: false, isBack: true) == .end)
    }

    @Test mutating func anotherTabNeverGetsTheBar() {
        #expect(look(shows: true) == .wait)
        watch.barTakenOut()
        #expect(look(samePage: false, shows: false) == .end)
    }

    @Test mutating func aLostBarUnderTheAddressFieldIsLetGo() {
        #expect(look(shows: true) == .wait)
        watch.barTakenOut()
        #expect(look(shows: false, covered: true) == .end)
    }
}

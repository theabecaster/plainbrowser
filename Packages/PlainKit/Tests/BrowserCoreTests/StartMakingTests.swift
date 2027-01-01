import BrowserCore
import Foundation
import Testing

@Suite struct StartMakingTests {
    private func decide(
        _ door: StartMaking.Door, canPlay: Bool = true, searchCoversIt: Bool = false, pours: Bool = false, sinceLast: TimeInterval? = nil
    ) -> StartMaking {
        .decide(door, canPlay: canPlay, searchCoversIt: searchCoversIt, pours: pours, sinceLast: sinceLast)
    }

    @Test func aNewTabIsMadeAndThenSearchComes() {
        #expect(decide(.newTab) == .madeThenSearch)
        #expect(decide(.lastTabClosed) == .made)
    }

    @Test(arguments: [StartMaking.Door.swipe, .takesFallback, .other])
    func whatIsAlreadyThereOrCameByItselfIsPlain(_ door: StartMaking.Door) {
        #expect(decide(door) == .plain)
    }

    @Test(arguments: StartMaking.Door.allCases)
    func whereItCannotPlayNothingWaits(_ door: StartMaking.Door) {
        #expect(decide(door, canPlay: false) == .plain)
    }

    @Test func underACardThatCoversItSearchComesAtOnce() {
        #expect(decide(.newTab, searchCoversIt: true) == .plain)
        #expect(decide(.lastTabClosed, searchCoversIt: true) == .made)
    }

    @Test(arguments: StartMaking.Door.allCases) func theOtherModesInkPlaysAlone(_ door: StartMaking.Door) {
        #expect(decide(door, pours: true) == .plain)
    }

    @Test func tabsMadeInARowOpenStraightToSearch() {
        let rest = FixedChoices.startMakingRest
        for door in [StartMaking.Door.newTab, .lastTabClosed] {
            #expect(decide(door, sinceLast: rest - 0.1) == .plain)
            #expect(decide(door, sinceLast: rest) != .plain)
        }
    }
}

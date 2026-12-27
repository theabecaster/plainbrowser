import BrowserCore
import Foundation
import Testing

/// Which start screens are made in front of the person.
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

    /// Reduce Motion, Low Power Mode, VoiceOver, pictures not ready: today's order, no delay.
    @Test(arguments: StartMaking.Door.allCases)
    func whereItCannotPlayNothingWaits(_ door: StartMaking.Door) {
        #expect(decide(door, canPlay: false) == .plain)
    }

    /// Nothing waits for a making nobody sees; with no field it is in full view there too.
    @Test func underACardThatCoversItSearchComesAtOnce() {
        #expect(decide(.newTab, searchCoversIt: true) == .plain)
        #expect(decide(.lastTabClosed, searchCoversIt: true) == .made)
    }

    /// A tab of the other mode: the ink plays alone, and the sheet waits for nothing under it.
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

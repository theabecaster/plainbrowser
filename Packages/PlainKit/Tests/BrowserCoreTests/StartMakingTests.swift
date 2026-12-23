import BrowserCore
import Foundation
import Testing

/// Which start screens are made in front of the person.
@Suite struct StartMakingTests {
    private func decide(
        _ door: StartMaking.Door, canPlay: Bool = true, searchCoversIt: Bool = false, folds: Bool = false, sinceLast: TimeInterval? = nil
    ) -> StartMaking {
        .decide(door, canPlay: canPlay, searchCoversIt: searchCoversIt, folds: folds, sinceLast: sinceLast)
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

    /// A new tab of the other mode: the fold plays alone over a start screen at rest, and the sheet
    /// waits as for a made one, in a row too.
    @Test func theOtherModesFoldPlaysAlone() {
        #expect(decide(.newTab, folds: true) == .restsThenSearch)
        #expect(decide(.newTab, folds: true, sinceLast: 1) == .restsThenSearch)
        #expect(decide(.newTab, canPlay: false, folds: true) == .plain)
        #expect(decide(.newTab, searchCoversIt: true, folds: true) == .plain)
        #expect(decide(.lastTabClosed, folds: true) == .plain)
        #expect(decide(.swipe, folds: true) == .plain)
    }

    @Test func tabsMadeInARowOpenStraightToSearch() {
        let rest = FixedChoices.startMakingRest
        for door in [StartMaking.Door.newTab, .lastTabClosed] {
            #expect(decide(door, sinceLast: rest - 0.1) == .plain)
            #expect(decide(door, sinceLast: rest) != .plain)
        }
    }
}

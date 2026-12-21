import BrowserCore
import Testing

/// A picture is taken only of a page that has painted (fix-relaunch-white): rounds that left
/// during a slow load saved a white picture over the good one.
@Suite struct LaunchSaveRulesTests {
    typealias R = LaunchSaveRules

    @Test func aPaintedPageIsPictured() {
        #expect(R.choose(shows: true, painted: true, holdUp: false, sameAsRemembered: true) == .snapshot)
        #expect(R.choose(shows: true, painted: true, holdUp: false, sameAsRemembered: false) == .snapshot)
    }

    @Test func whileThePictureHoldsItStays() {
        // Eased or not, the hold is up: the remembered picture, never the pale one or a snapshot.
        #expect(R.choose(shows: true, painted: false, holdUp: true, sameAsRemembered: true) == .keep)
        #expect(R.choose(shows: true, painted: true, holdUp: true, sameAsRemembered: true) == .keep)
    }

    @Test func unpaintedWithNoHoldKeepsTheLastGoodPicture() {
        // b93 round 2: left after the picture went but before the page painted.
        #expect(R.choose(shows: true, painted: false, holdUp: false, sameAsRemembered: true) == .keep)
    }

    @Test func anotherAddressUnpaintedRemembersNoPicture() {
        #expect(R.choose(shows: true, painted: false, holdUp: false, sameAsRemembered: false) == .hintOnly)
        #expect(R.choose(shows: true, painted: false, holdUp: true, sameAsRemembered: false) == .hintOnly)
    }

    @Test func privateSplitOrNoPageRemembersNothing() {
        #expect(R.choose(shows: false, painted: true, holdUp: false, sameAsRemembered: true) == .clear)
        #expect(R.choose(shows: false, painted: false, holdUp: true, sameAsRemembered: false) == .clear)
    }
}

import BrowserCore
import Testing

/// A page left during a slow load would save a white picture over the good one.
@Suite struct LaunchSaveRulesTests {
    typealias R = LaunchSaveRules

    @Test func aPaintedPageIsPictured() {
        #expect(R.choose(shows: true, painted: true, holdUp: false, sameAsRemembered: true) == .snapshot)
        #expect(R.choose(shows: true, painted: true, holdUp: false, sameAsRemembered: false) == .snapshot)
    }

    @Test func whileThePictureHoldsItStays() {
        // The hold is up, eased or not.
        #expect(R.choose(shows: true, painted: false, holdUp: true, sameAsRemembered: true) == .keep)
        #expect(R.choose(shows: true, painted: true, holdUp: true, sameAsRemembered: true) == .keep)
    }

    @Test func unpaintedWithNoHoldKeepsTheLastGoodPicture() {
        // Left after the picture went but before the page painted.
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

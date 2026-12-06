import BrowserCore
import Testing

/// New Tab always adds a tab and the tab stays (docs/state-rules.md, principle 7); only the
/// window's untouched fallback on screen is taken instead (principle 1).
@Suite struct NewTabRuleTests {
    @Test(arguments: [false, true])
    func newTabAddsATabOverAnyTabButTheFallback(isPrivate: Bool) {
        // A page, an empty tab the user made, or nothing on screen: nil.
        #expect(NewTabRule.newTab(isPrivate: isPrivate, fallbackOnScreenIsPrivate: nil) == .addTab(dropsFallback: false))
    }

    @Test(arguments: [false, true])
    func newTabOverItsModesFallbackTakesItInsteadOfAddingAnother(isPrivate: Bool) {
        #expect(NewTabRule.newTab(isPrivate: isPrivate, fallbackOnScreenIsPrivate: isPrivate) == .takeFallback)
    }

    @Test(arguments: [false, true])
    func newTabOverTheOtherModesFallbackAddsItsTabAndLetsTheFallbackGo(isPrivate: Bool) {
        #expect(NewTabRule.newTab(isPrivate: isPrivate, fallbackOnScreenIsPrivate: !isPrivate) == .addTab(dropsFallback: true))
    }
}

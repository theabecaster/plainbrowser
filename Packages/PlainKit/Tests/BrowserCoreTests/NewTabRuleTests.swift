import BrowserCore
import Testing

/// docs/state-rules.md, principles 1 and 7.
@Suite struct NewTabRuleTests {
    @Test(arguments: [false, true])
    func newTabAddsATabOverAnyTabButTheFallback(isPrivate: Bool) {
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

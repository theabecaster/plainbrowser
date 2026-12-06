/// What New Tab and New Private Tab do (docs/state-rules.md, principle 7: "New Tab always adds a
/// tab, from an empty tab too"; owner, 2026-11-29). The one exception is the window's fallback on
/// screen (principle 1 of the tab model): the empty tab Plain made where a list's last tab closed
/// stands for "nothing open", so a New Tab of its mode takes it as the user's, and one of the other
/// mode adds its tab and lets the fallback go with no trace. Neither leaves an empty tab beside it.
/// What the new tab's field does next never removes it ("It stays", owner, 2026-11-30).
public enum NewTabRule: Equatable, Sendable {
    /// The fallback on screen becomes the user's empty tab; no tab is added.
    case takeFallback
    /// A new empty tab; `dropsFallback`: the other mode's fallback that was on screen goes.
    case addTab(dropsFallback: Bool)

    /// - Parameters:
    ///   - isPrivate: New Private Tab rather than New Tab.
    ///   - fallbackOnScreenIsPrivate: when the tab on screen is its list's untouched fallback,
    ///     whether that fallback is private; nil for any other tab (a page, or an empty tab the
    ///     user made) or none.
    public static func newTab(isPrivate: Bool, fallbackOnScreenIsPrivate: Bool?) -> NewTabRule {
        guard let fallback = fallbackOnScreenIsPrivate else { return .addTab(dropsFallback: false) }
        return fallback == isPrivate ? .takeFallback : .addTab(dropsFallback: true)
    }
}

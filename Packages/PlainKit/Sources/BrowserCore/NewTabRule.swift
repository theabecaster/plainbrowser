/// What New Tab and New Private Tab do: always add a tab, from an empty tab too
/// (docs/state-rules.md, principle 7). The one exception is the window's fallback on screen, the
/// empty tab Plain made where a list's last tab closed: a New Tab of its mode takes it as the
/// user's, and one of the other mode lets it go. Neither leaves an empty tab beside it.
public enum NewTabRule: Equatable, Sendable {
    /// The fallback on screen becomes the user's empty tab; no tab is added.
    case takeFallback
    /// A new empty tab; `dropsFallback`: the other mode's fallback that was on screen goes.
    case addTab(dropsFallback: Bool)

    /// - Parameter fallbackOnScreenIsPrivate: when the tab on screen is its list's untouched
    /// fallback, whether that fallback is private; nil for any other tab or none.
    public static func newTab(isPrivate: Bool, fallbackOnScreenIsPrivate: Bool?) -> NewTabRule {
        guard let fallback = fallbackOnScreenIsPrivate else { return .addTab(dropsFallback: false) }
        return fallback == isPrivate ? .takeFallback : .addTab(dropsFallback: true)
    }
}

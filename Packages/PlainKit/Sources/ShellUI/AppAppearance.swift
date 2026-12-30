#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Foundation
import PerfSignposts
import UIKit

/// Settings > Appearance on screen: every window of every scene gets the choice as its
/// `overrideUserInterfaceStyle` (System is `.unspecified`). Web views follow their window
/// (`WebViewPool.interfaceStyle` covers pages off screen).
///
/// The database is the one store of the setting, but it opens after the first frame. A copy of the last
/// applied choice is kept in user defaults and read as a scene connects, so the first frame already has the
/// user's colors.
public enum AppAppearance {
    /// The user-defaults key of the launch copy, in `TestIsolation.defaults`, so tests never change the user's.
    static let launchKey = "PlainAppearance"
    /// The choice to show before the database is read: the last one applied.
    public static func launchAppearance(defaults: UserDefaults = TestIsolation.defaults) -> Appearance {
        defaults.string(forKey: launchKey).flatMap(Appearance.init(rawValue:)) ?? FixedChoices.defaultAppearance
    }

    public static func style(for appearance: Appearance) -> UIUserInterfaceStyle {
        switch appearance {
        case .system: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }

    /// Gives a new window the launch choice before it shows.
    public static func prepare(_ window: UIWindow) {
        window.overrideUserInterfaceStyle = current ?? style(for: launchAppearance())
    }

    /// The style last applied in this process, so windows made later match the ones on screen.
    private static var current: UIUserInterfaceStyle?

    /// Applies `appearance` to every window of every connected scene and keeps the launch copy.
    /// A window whose colors change crossfades; one already showing them is left alone.
    static func apply(_ appearance: Appearance, defaults: UserDefaults = TestIsolation.defaults) {
        let style = style(for: appearance)
        current = style
        if defaults.string(forKey: launchKey) != appearance.rawValue {
            defaults.set(appearance.rawValue, forKey: launchKey)
        }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        for window in windows where window.overrideUserInterfaceStyle != style {
            let before = window.traitCollection.userInterfaceStyle
            let resolved = style == .unspecified ? window.windowScene?.traitCollection.userInterfaceStyle : style
            guard window.isHidden == false, resolved != before else {
                // Nothing visible changes: no crossfade.
                window.overrideUserInterfaceStyle = style
                continue
            }
            Signposts.signposter.emitEvent(Signposts.appearanceChange)
            UIView.transition(
                with: window, duration: Motion.appearanceCrossfadeDuration,
                options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]
            ) {
                window.overrideUserInterfaceStyle = style
            }
        }
    }
}
#endif

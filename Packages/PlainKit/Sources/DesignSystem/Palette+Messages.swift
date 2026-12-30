#if canImport(UIKit)
import UIKit

/// Messages' colors, on paper.
extension Palette {
    /// The user's own bubble; `messageOwnText` on it is 15.9:1 in both modes.
    public static let messageOwnBubble = ink
    public static let messageOwnText = UIColor(light: UIColor(rgb: 0xFFF6E6), dark: UIColor(rgb: 0x0A2133))
    /// Supporting text inside the user's bubble (a quote): 7:1 and above on the bubble.
    public static let messageOwnTextSecondary = UIColor(
        light: UIColor(rgb: 0xFFF6E6, alpha: 0.74), dark: UIColor(rgb: 0x0A2133, alpha: 0.72)
    )
    /// Something that did not go and can be tried again: Coral, deepened by day to keep 4.5:1 on
    /// paper.
    public static let messageFailed = UIColor(light: UIColor(rgb: 0xC2362C), dark: UIColor(rgb: 0xFF8A7C))
    /// Washes for avatars with no picture: the ink initial reads 7:1 or more on each.
    public static let avatarWashes: [UIColor] = [
        UIColor(light: UIColor(rgb: 0xCFE0FF), dark: UIColor(rgb: 0x254A85)),
        UIColor(light: UIColor(rgb: 0xC5F2EA), dark: UIColor(rgb: 0x1C5A5A)),
        UIColor(light: UIColor(rgb: 0xFFD9D2), dark: UIColor(rgb: 0x6E3A3C)),
        UIColor(light: UIColor(rgb: 0xFFE3C7), dark: UIColor(rgb: 0x6A4A32)),
        UIColor(light: UIColor(rgb: 0xE2DBFF), dark: UIColor(rgb: 0x443C86)),
    ]
    /// The list's swipe actions: Pin (Horizon, deepened for white glyphs) and Mute (slate).
    public static let swipePin = UIColor(rgb: 0xC9722A)
    public static let swipeMute = UIColor(rgb: 0x5B6B7A)
}
#endif

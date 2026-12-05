#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The Messages interface's sizes, colors and fonts. Values Plain decides are in
/// `FixedChoices+MessagesUI.swift`; this maps them to points and UIKit types.
nonisolated enum MessagesDesign {
    // MARK: Bubbles

    static let bubbleRadius = CGFloat(FixedChoices.messagesBubbleRadius)
    /// Text inside a bubble: 12 pt at the sides, 8 pt above and below.
    static let bubbleInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    /// The conversation's side margin.
    static let margin: CGFloat = Spacing.l
    /// Between two bubbles of one run, and between two runs.
    static let runSpacing: CGFloat = 2
    static let turnSpacing: CGFloat = 10
    /// A group's small avatar beside the last bubble of someone's run.
    static let smallAvatar: CGFloat = 28
    static let avatarGap: CGFloat = 6
    static let listAvatar: CGFloat = 48
    static let pinnedAvatar: CGFloat = 64

    // MARK: Colors

    static let ownBubble = Palette.messageOwnBubble
    static let ownText = Palette.messageOwnText
    static let ownTextSecondary = Palette.messageOwnTextSecondary
    /// Someone else's bubble: a paper card, a hair lifted from the ground.
    static let theirBubble = Palette.paperCard
    static let theirText = Palette.ink
    static let failed = Palette.messageFailed
    /// An unread conversation's dot.
    static let unreadDot = Palette.accentOnPaper
    static let avatarTints = Palette.avatarWashes

    static func avatarTint(for id: UUID) -> UIColor {
        avatarTints[Int(id.uuid.15 &+ id.uuid.14 &+ id.uuid.7) % avatarTints.count]
    }

    // MARK: Fonts (every one follows Dynamic Type)

    static func bodyFont(_ traits: UITraitCollection? = nil) -> UIFont {
        .preferredFont(forTextStyle: .body, compatibleWith: traits)
    }

    static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular, traits: UITraitCollection? = nil) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        guard weight != .regular else { return base }
        return UIFontMetrics(forTextStyle: style).scaledFont(
            for: .systemFont(ofSize: UIFontDescriptor.preferredFontDescriptor(withTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize, weight: weight),
            compatibleWith: traits
        )
    }

    /// One, two or three emoji and nothing else show large, with no bubble.
    static func isEmojiOnly(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 3 else { return false }
        return text.allSatisfy { character in
            character.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x238C) }
        }
    }
}
#endif

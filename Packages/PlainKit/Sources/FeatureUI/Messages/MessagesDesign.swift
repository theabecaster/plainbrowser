#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The conversation's measures, as plain numbers: the measurer reads them off the main thread.
/// (`DesignSystem`'s `Spacing` and `Palette` belong to the main actor.) Values Plain decides
/// are in `FixedChoices+MessagesUI.swift`.
nonisolated enum ChatMetrics {
    static let bubbleRadius = CGFloat(FixedChoices.messagesBubbleRadius)
    /// Text inside a bubble: 12 pt at the sides, 8 pt above and below.
    static let bubbleInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    /// The conversation's side margin (`Spacing.l`).
    static let margin: CGFloat = 16
    /// Between two bubbles of one run, and between two runs.
    static let runSpacing: CGFloat = 2
    static let turnSpacing: CGFloat = 10
    /// A group's small avatar beside the last bubble of someone's run.
    static let smallAvatar: CGFloat = 28
    static let avatarGap: CGFloat = 6
    /// `Spacing`'s steps.
    static let xs: CGFloat = 4
    static let s: CGFloat = 8
    static let m: CGFloat = 12
    static let l: CGFloat = 16

    static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular, traits: UITraitCollection? = nil) -> UIFont {
        let base = UIFont.preferredFont(forTextStyle: style, compatibleWith: traits)
        guard weight != .regular else { return base }
        let size = UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)
        ).pointSize
        return UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight), compatibleWith: traits)
    }

    /// One, two or three emoji and nothing else show large, with no bubble.
    static func isEmojiOnly(_ text: String) -> Bool {
        guard !text.isEmpty, text.count <= 3 else { return false }
        return text.allSatisfy { character in
            character.unicodeScalars.contains { $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x238C) }
        }
    }
}

/// The Messages interface's colors and sizes on the main actor.
enum MessagesDesign {
    static let bubbleRadius = ChatMetrics.bubbleRadius
    static let listAvatar: CGFloat = 48
    static let pinnedAvatar: CGFloat = 64

    static let ownBubble = Palette.messageOwnBubble
    static let ownText = Palette.messageOwnText
    static let ownTextSecondary = Palette.messageOwnTextSecondary
    /// Someone else's bubble: a paper card, a hair lifted from the ground.
    static let theirBubble = Palette.paperCard
    static let theirText = Palette.ink
    static let failed = Palette.messageFailed
    /// An unread conversation's dot.
    static let unreadDot = Palette.accentOnPaper

    static func avatarTint(for id: UUID) -> UIColor {
        let washes = Palette.avatarWashes
        return washes[(Int(id.uuid.15) &+ Int(id.uuid.14) &+ Int(id.uuid.7)) % washes.count]
    }

    static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular) -> UIFont {
        ChatMetrics.font(style, weight: weight)
    }
}
#endif

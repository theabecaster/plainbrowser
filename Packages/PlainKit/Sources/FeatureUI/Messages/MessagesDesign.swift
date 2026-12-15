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
        guard let first = text.utf8.first else { return false }
        // Fast reject for ASCII text: the only emoji starting with an ASCII byte are keycap
        // sequences (`#`, `*`, `0`...`9` followed by combining scalars), always > 1 UTF-8 byte.
        if first < 0x80 {
            let isKeycapBase = (first >= 0x30 && first <= 0x39) || first == 0x23 || first == 0x2A
            if !isKeycapBase || text.utf8.count == 1 { return false }
        }
        var count = 0
        for character in text {
            count += 1
            if count > 3 { return false }
            let isEmoji = character.unicodeScalars.contains {
                $0.properties.isEmojiPresentation || ($0.properties.isEmoji && $0.value > 0x238C)
            }
            if !isEmoji { return false }
        }
        return count > 0
    }
}

/// The Messages interface's colors and sizes on the main actor.
enum MessagesDesign {
    static let bubbleRadius = ChatMetrics.bubbleRadius
    static let listAvatar: CGFloat = 48
    static let pinnedAvatar: CGFloat = 64
    /// The user's own picture in the list's header (the Passport): a symbol's size, inside a 44-point target.
    static let headerAvatar: CGFloat = 30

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

    /// A person's wash from their account id (the Passport's `Friend.id`); nil when it is not a
    /// UUID, and the avatar keeps the neutral letter fill.
    static func avatarTint(forAccount id: String?) -> UIColor? {
        id.flatMap(UUID.init(uuidString:)).map(avatarTint(for:))
    }

    /// An avatar's initial: New York semibold, Plain's monogram (a site with no icon shows its
    /// letter the same way), the same in Messages and the Passport.
    static func avatarInitialFont(side: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: side * avatarInitialScale, weight: .semibold)
        return base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: 0) } ?? base
    }

    /// The initial's size against the avatar's side.
    static let avatarInitialScale: CGFloat = 0.46

    /// A screen's title in its pinned header: New York at the headline size, as every sheet's
    /// (`sheetTitle`). The list's "Messages" and a conversation's name wear the same.
    static func titleFont() -> UIFont {
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .headline)
        return UIFont(descriptor: descriptor.withDesign(.serif) ?? descriptor, size: 0)
    }

    static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular) -> UIFont {
        ChatMetrics.font(style, weight: weight)
    }
}
#endif

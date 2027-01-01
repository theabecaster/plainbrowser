#if os(iOS)
import BrowserCore
import DesignSystem
import UIKit

/// The conversation's measures, as plain numbers: the measurer reads them off the main thread, and
/// `Spacing` and `Palette` belong to the main actor.
nonisolated enum ChatMetrics {
    static let bubbleRadius = CGFloat(FixedChoices.messagesBubbleRadius)
    static let bubbleInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    /// The conversation's side margin (`Spacing.l`).
    static let margin: CGFloat = 16
    /// Between two bubbles of one run, and between two runs.
    static let runSpacing: CGFloat = 2
    static let turnSpacing: CGFloat = 10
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
        guard !text.isEmpty else { return false }
        // Fast reject: no ASCII scalar has `isEmojiPresentation` or `value > 0x238C`, so most messages
        // skip grapheme segmentation.
        var allASCII = true
        for byte in text.utf8 where byte >= 0x80 {
            allASCII = false
            break
        }
        if allASCII { return false }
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

enum MessagesDesign {
    static let bubbleRadius = ChatMetrics.bubbleRadius
    static let listAvatar: CGFloat = 48
    static let pinnedAvatar: CGFloat = 64
    /// A symbol's size, inside a 44-point target.
    static let headerAvatar: CGFloat = 30

    static let ownBubble = Palette.messageOwnBubble
    static let ownText = Palette.messageOwnText
    static let ownTextSecondary = Palette.messageOwnTextSecondary
    static let theirBubble = Palette.paperCard
    static let theirText = Palette.ink
    static let failed = Palette.messageFailed
    static let unreadDot = Palette.accentOnPaper

    static func avatarTint(for id: UUID) -> UIColor {
        let washes = Palette.avatarWashes
        return washes[(Int(id.uuid.15) &+ Int(id.uuid.14) &+ Int(id.uuid.7)) % washes.count]
    }

    /// Nil when the account id is not a UUID: the avatar keeps the neutral fill.
    static func avatarTint(forAccount id: String?) -> UIColor? {
        id.flatMap(UUID.init(uuidString:)).map(avatarTint(for:))
    }

    static func avatarInitialFont(side: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: side * avatarInitialScale, weight: .semibold)
        return base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: 0) } ?? base
    }

    static let avatarInitialScale: CGFloat = 0.46

    /// New York at the headline size, as every sheet's title (`sheetTitle`).
    static func titleFont() -> UIFont {
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .headline)
        return UIFont(descriptor: descriptor.withDesign(.serif) ?? descriptor, size: 0)
    }

    static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular) -> UIFont {
        ChatMetrics.font(style, weight: weight)
    }
}
#endif

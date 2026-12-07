#if canImport(UIKit)
import UIKit

/// The people grid of Send in Plain and of the Share extension ("Plain" in another app's share
/// sheet): a round picture with the name under it, a few to a row (owner, 2026-12-07: "more
/// like instagram a bubble and the name under in a grid style"). Both pickers read their sizes
/// here, so the two look the same; the extension has no `FixedChoices` (docs/decisions.md,
/// "Send in Plain: a grid of people").
public enum ShareGrid {
    /// A picture's side: a face is known at a glance, and three fit an SE's row with room for
    /// the names between them.
    public static let avatarSide: CGFloat = 64

    /// The narrowest a column gets: the picture plus about twelve letters of a name at the
    /// default text size. Every phone (343 to 408 pt inside the margins) gets three; the Duo's
    /// inner screen and an iPad get more, up to `maxColumns`.
    public static let minColumnWidth: CGFloat = 104

    /// At the accessibility text sizes a name takes two lines and twice the width: two columns
    /// on a phone, so a name is more than its first letters.
    public static let minColumnWidthAccessible: CGFloat = 150

    /// Past six a row reads as a wall of faces; the sheet's width goes to the gaps instead.
    public static let maxColumns = 6

    /// The gap between two rows: room for the picked ring and the name above it.
    public static let rowSpacing: CGFloat = 20

    /// How many columns a grid of this width gets: three on a phone, two at the accessibility
    /// text sizes, more on a wide sheet. From the grid's own width, never the device.
    public static func columns(width: CGFloat, accessible: Bool) -> Int {
        let narrowest = accessible ? minColumnWidthAccessible : minColumnWidth
        let fit = width.isFinite && width > 0 ? Int(width / narrowest) : 0
        return min(maxColumns, max(accessible ? 2 : 3, fit))
    }

    /// The lines a name may take: one, cut with "…", as a home screen label is; two at the
    /// accessibility sizes, where one line held a few letters.
    public static func nameLines(accessible: Bool) -> Int { accessible ? 2 : 1 }

    /// The picked ring: the accent, this wide, this far outside the picture.
    public static let ringWidth: CGFloat = 2.5
    public static let ringGap: CGFloat = 3

    /// A group with no picture of its own: two of its people, each this share of the side,
    /// overlapping corner to corner, the front one cut out of the back one by a paper ring. At
    /// 0.7 the front face covered the back one's initial; at this share both letters show whole.
    public static let groupFaceScale: CGFloat = 0.62
    public static let groupFaceRing: CGFloat = 2.5

    /// A pick's ring and check spring in over this long, with this much bounce: quick enough to
    /// follow taps in a row, with a small settle that reads as "taken". The same in Send in Plain
    /// (SwiftUI's spring) and the extension (UIKit's), so both feel alike; to move to the motion
    /// tokens (docs/ui-motion.md) when they land.
    public static let pickDuration: TimeInterval = 0.3
    public static let pickBounce: CGFloat = 0.25
    /// The note and Send rising from the bottom, and going: a firmer spring, no bounce.
    public static let composerDuration: TimeInterval = 0.3

    /// The picked check's side, on the picture's bottom trailing edge.
    public static let checkSide: CGFloat = 22

    /// A person's wash behind their initial, from their account id: the same wash Messages
    /// gives them (`MessagesDesign.avatarTint`), so a friend looks the same in the share sheet.
    public static func wash(for id: UUID) -> UIColor {
        let washes = Palette.avatarWashes
        return washes[(Int(id.uuid.15) &+ Int(id.uuid.14) &+ Int(id.uuid.7)) % washes.count]
    }

    /// An initial's font for a picture of this side: New York semibold, Messages' monogram.
    public static func initialFont(side: CGFloat) -> UIFont {
        let base = UIFont.systemFont(ofSize: side * 0.46, weight: .semibold)
        return base.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: 0) } ?? base
    }
}
#endif

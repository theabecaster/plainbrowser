#if canImport(UIKit)
import UIKit

/// The people grid of Send in Plain and of the Share extension (docs/decisions.md, "Send in Plain:
/// a grid of people"). Both read their sizes here; the extension has no `FixedChoices`.
public enum ShareGrid {
    /// A picture's side: three fit an SE's row with room for the names.
    public static let avatarSide: CGFloat = 64

    /// The narrowest a column gets: about twelve letters of a name. Every phone gets three columns,
    /// a wide sheet up to `maxColumns`.
    public static let minColumnWidth: CGFloat = 104

    /// At the accessibility text sizes: two columns on a phone.
    public static let minColumnWidthAccessible: CGFloat = 150

    /// Past six a row reads as a wall of faces.
    public static let maxColumns = 6

    /// The gap between two rows: room for the picked ring and the name above it.
    public static let rowSpacing: CGFloat = 20

    /// How many columns a grid of this width gets: from its own width, never the device.
    /// `narrowest`: a column's least width at the default sizes.
    public static func columns(width: CGFloat, accessible: Bool, narrowest: CGFloat = minColumnWidth) -> Int {
        let narrowest = accessible ? minColumnWidthAccessible : narrowest
        let fit = width.isFinite && width > 0 ? Int(width / narrowest) : 0
        return min(maxColumns, max(accessible ? 2 : 3, fit))
    }

    /// The Share extension's grid, denser than Send in Plain's: it sits in a card inside someone
    /// else's app (docs/decisions.md, "Share sheet: a card sized to its content").
    public enum Card {
        /// 56 leaves the picked ring's 5.5 pt inside a four-to-a-row column on an SE.
        public static let avatarSide: CGFloat = 56
        /// The narrowest a column gets: four to a row on every phone; less gives the Pro Max five
        /// and squeezes the names.
        public static let minColumnWidth: CGFloat = 85
        public static let rowSpacing: CGFloat = 14
        /// Two lines, so a first name and a surname each get one.
        public static let nameLines = 2
        public static let checkSide: CGFloat = 20
    }

    /// Two at the accessibility sizes, where one line holds a few letters.
    public static func nameLines(accessible: Bool) -> Int { accessible ? 2 : 1 }

    /// The picked ring: the accent, this wide, this far outside the picture.
    public static let ringWidth: CGFloat = 2.5
    public static let ringGap: CGFloat = 3

    /// A group with no picture of its own: two of its people, each this share of the side,
    /// overlapping.
    /// Larger, the front face covers the back one's initial.
    public static let groupFaceScale: CGFloat = 0.62
    public static let groupFaceRing: CGFloat = 2.5

    /// The picked check's side, on the picture's bottom trailing edge.
    public static let checkSide: CGFloat = 22

    /// The wash behind an initial, the same one Messages gives that account
    /// (`MessagesDesign.avatarTint`).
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

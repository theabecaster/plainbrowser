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
    /// `narrowest`: a column's least width at the default sizes (the Share extension's denser
    /// grid passes `Card.minColumnWidth`).
    public static func columns(width: CGFloat, accessible: Bool, narrowest: CGFloat = minColumnWidth) -> Int {
        let narrowest = accessible ? minColumnWidthAccessible : narrowest
        let fit = width.isFinite && width > 0 ? Int(width / narrowest) : 0
        return min(maxColumns, max(accessible ? 2 : 3, fit))
    }

    /// The Share extension's grid ("Plain" in another app's share sheet), a step denser than Send
    /// in Plain's (owner, 2026-12-09: "the buttons are huge ... less bulky"): it sits in a card
    /// sized to its content inside someone else's app, where the system's own share sheet shows
    /// its people at about 60 pt, four or five to a row, with the name under each on up to two
    /// lines. Send in Plain keeps the larger grid above (docs/decisions.md, "Share sheet: a card
    /// sized to its content").
    public enum Card {
        /// A picture's side: the system share sheet's people row is about 60 pt; 56 leaves the
        /// picked ring's 5.5 pt inside a four-to-a-row column on an SE.
        public static let avatarSide: CGFloat = 56
        /// The narrowest a column gets: four to a row on every phone (343 to 408 pt inside the
        /// margins; at 80 the Pro Max took five and squeezed the names: design review), five on
        /// the Duo's outer screen (434).
        public static let minColumnWidth: CGFloat = 85
        /// The gap between two rows: the names take two lines, so less air than the larger grid.
        public static let rowSpacing: CGFloat = 14
        /// A name takes up to two lines, as the system's people row does: a first name and a
        /// surname each get a line ("Lucía / Fernández") instead of one cut line.
        public static let nameLines = 2
        /// The picked check's side, in step with the smaller picture.
        public static let checkSide: CGFloat = 20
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

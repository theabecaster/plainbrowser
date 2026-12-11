import Foundation

/// What Send in Plain's people grid decides (owner feedback 2026-12-07). The grid's sizes are
/// `ShareGrid` (DesignSystem), shared with the Share extension, which has no `FixedChoices`.
extension FixedChoices {
    /// Send in Plain opens at this share of the screen's height, then grows to full on a drag.
    /// Half (the system's medium) held one row of three faces on an SE under the card and the
    /// search field; this holds two and a half there and three or more on every other phone,
    /// with the page still showing above, so it reads as a sheet over the page.
    public static let sendInPlainSheetShare = 0.72
}

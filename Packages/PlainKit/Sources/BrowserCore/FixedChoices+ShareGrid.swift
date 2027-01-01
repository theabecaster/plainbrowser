import Foundation

/// What Send in Plain's people grid decides. The grid's sizes are `ShareGrid` (DesignSystem),
/// shared with the Share extension, which has no `FixedChoices`.
extension FixedChoices {
    /// Send in Plain opens at this share of the screen's height, then grows to full on a drag: two
    /// and a half rows of faces on an SE under the card and the search field, with the page still
    /// showing above.
    public static let sendInPlainSheetShare = 0.72
}

import Foundation

/// The side pane's section picker (owner, 2026-12-07: "the tab switcher titles looks squished";
/// docs/decisions.md, "The side pane's picker"). Points.
extension FixedChoices {
    /// The track's inset around the segments: the selection's pill sits this far inside it, as
    /// the system's segmented control draws its thumb.
    public static let sidePanePickerInset = 3.0
    /// Each side of a glyph's segment: a 24 pt glyph gets the 44 pt target.
    public static let sidePanePickerGlyphPadding = 10.0
    /// The selected segment's ends around its glyph and word: the pill wraps both evenly.
    public static let sidePanePickerLabelPadding = 12.0
    /// Between the selected segment's glyph and its word.
    public static let sidePanePickerLabelGap = 5.0
    /// A segment's width where the room allows (docs/ui-reference.md: 44 pt targets).
    public static let sidePanePickerTarget = 44.0
    /// The least room each side of a glyph when the pane is at its narrowest (250 pt beside
    /// Expand and Close leaves 157 pt for four): the glyphs share the room equally (about 37 pt
    /// each, targets as tall as the header's 44 pt), and even at the largest text size (a 30 pt
    /// glyph) four still fit.
    public static let sidePanePickerGlyphClearance = 1.0
}

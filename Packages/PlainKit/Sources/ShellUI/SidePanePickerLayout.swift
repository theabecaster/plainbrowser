import BrowserCore
import CoreGraphics
import Foundation

// The side pane's section picker as plain values, free of UIKit so `swift test` checks every
// width on macOS (owner, 2026-12-07: "the tab switcher titles looks squished in portrait"). The
// picker measures its glyphs and its words, asks for a layout at the room it has, and only applies
// the frames it gets back: nothing is ever drawn narrower than its own size.

/// Where each segment sits in the picker's track for one selection and one width: the selected
/// segment carries its word beside its glyph where the room allows, the others keep the glyph
/// alone, and the word is left out (never squeezed) when the room is short.
struct SidePanePickerLayout: Equatable {
    /// One segment's span along the track, from the track's leading edge.
    struct Span: Equatable {
        var x: CGFloat
        var width: CGFloat
        var maxX: CGFloat { x + width }
    }

    /// The segments, in order.
    var spans: [Span]
    /// The selected segment shows its word.
    var showsLabel: Bool
    /// The track's width: the segments and its inset at both ends.
    var trackWidth: CGFloat

    /// The space between the track's edge and the segments (and the selection's pill).
    static let inset = CGFloat(FixedChoices.sidePanePickerInset)
    /// A glyph's segment: the glyph with this much on each side, never under the tap target.
    static let glyphPadding = CGFloat(FixedChoices.sidePanePickerGlyphPadding)
    /// The selected segment's ends, and the gap between its glyph and its word.
    static let labelPadding = CGFloat(FixedChoices.sidePanePickerLabelPadding)
    static let labelGap = CGFloat(FixedChoices.sidePanePickerLabelGap)
    static let target = CGFloat(FixedChoices.sidePanePickerTarget)
    static let glyphClearance = CGFloat(FixedChoices.sidePanePickerGlyphClearance)

    /// The layout for `selected` among segments whose glyphs are `glyph` wide (the widest of
    /// them, so every glyph's slot is the same) with words `labels` wide, in `available` points.
    init(available: CGFloat, glyph: CGFloat, labels: [CGFloat], selected: Int) {
        let count = labels.count
        let room = max(0, available - 2 * Self.inset)
        let slot = max(Self.target, ceil(glyph + 2 * Self.glyphPadding))
        let chosen = labels.indices.contains(selected) ? selected : 0
        let labelled = count > 0
            ? max(slot, ceil(Self.labelPadding * 2 + glyph + Self.labelGap + labels[chosen]))
            : 0
        var widths: [CGFloat]
        if count > 0, CGFloat(count - 1) * slot + labelled <= room {
            widths = Array(repeating: slot, count: count)
            widths[chosen] = labelled
            showsLabel = true
        } else if CGFloat(count) * slot <= room {
            widths = Array(repeating: slot, count: count)
            showsLabel = false
        } else {
            // The pane at its narrowest beside Expand and Close: the glyphs share the room equally
            // (about 37 pt each at 250 pt; the system's segmented control packs the same way),
            // never narrower than the glyph with `glyphClearance` on each side.
            let floor = ceil(glyph + 2 * Self.glyphClearance)
            let share = count > 0 ? (room / CGFloat(count)).rounded(.down) : 0
            widths = Array(repeating: max(floor, share), count: count)
            showsLabel = false
        }
        var x = Self.inset
        spans = widths.map { width in
            defer { x += width }
            return Span(x: x, width: width)
        }
        trackWidth = x + Self.inset
    }

    /// The narrowest track that gives `count` glyphs their full slot (no word, nothing shared):
    /// what the side pane's header needs beside the status items to stay on their row.
    static func glyphsWidth(count: Int, glyph: CGFloat) -> CGFloat {
        let slot = max(target, ceil(glyph + 2 * glyphPadding))
        return CGFloat(max(count, 0)) * slot + 2 * inset
    }

    /// Each segment's touch area along the track: its span, with the track's end insets given to
    /// the first and the last, so the areas tile the whole track edge to edge with no dead gap.
    /// The picker gives each the header's full height (44 pt), for touch, the pointer and
    /// VoiceOver alike: at the narrowest pane a segment is about 37 pt wide, under the 44 pt
    /// target, so it keeps the full height and its neighbours' edges (design review, 2026-12-07).
    var touchSpans: [Span] {
        spans.enumerated().map { index, span in
            let start = index == 0 ? 0 : span.x
            let end = index == spans.count - 1 ? trackWidth : span.maxX
            return Span(x: start, width: end - start)
        }
    }
}

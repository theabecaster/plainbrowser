import BrowserCore
import CoreGraphics
import Foundation

// Plain values free of UIKit, so `swift test` checks every width on macOS.

/// The selected segment carries its word beside its glyph where the room allows, the others keep the glyph alone. The word is left out,
/// never squeezed, when the room is short.
struct SidePanePickerLayout: Equatable {
    struct Span: Equatable {
        var x: CGFloat
        var width: CGFloat
        var maxX: CGFloat { x + width }
    }

    var spans: [Span]
    var showsLabel: Bool
    var trackWidth: CGFloat

    static let inset = CGFloat(FixedChoices.sidePanePickerInset)
    /// On each side of the glyph, never under the tap target.
    static let glyphPadding = CGFloat(FixedChoices.sidePanePickerGlyphPadding)
    /// The selected segment's ends, and between its glyph and its word.
    static let labelPadding = CGFloat(FixedChoices.sidePanePickerLabelPadding)
    static let labelGap = CGFloat(FixedChoices.sidePanePickerLabelGap)
    static let target = CGFloat(FixedChoices.sidePanePickerTarget)
    static let glyphClearance = CGFloat(FixedChoices.sidePanePickerGlyphClearance)

    /// `glyph`: the widest one, so every slot is the same.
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
            // The pane at its narrowest: the glyphs share the room equally, each with at least `glyphClearance` on each side.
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

    /// The narrowest track that gives `count` glyphs their full slot, with no word.
    static func glyphsWidth(count: Int, glyph: CGFloat) -> CGFloat {
        let slot = max(target, ceil(glyph + 2 * glyphPadding))
        return CGFloat(max(count, 0)) * slot + 2 * inset
    }

    /// Each segment's touch area: its span, with the track's end insets given to the first and the last. At the narrowest pane a segment is
    /// under the 44 pt target, so the picker gives each the header's full height.
    var touchSpans: [Span] {
        spans.enumerated().map { index, span in
            let start = index == 0 ? 0 : span.x
            let end = index == spans.count - 1 ? trackWidth : span.maxX
            return Span(x: start, width: end - start)
        }
    }
}

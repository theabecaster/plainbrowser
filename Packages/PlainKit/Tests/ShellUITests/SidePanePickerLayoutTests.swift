import CoreGraphics
@testable import ShellUI
import Testing

/// The side pane's picker on the model (owner, 2026-12-07: "the tab switcher titles looks
/// squished"): the selected segment holds its glyph and word at their own sizes, or drops the
/// word, and nothing is ever laid out narrower than what it holds.
@MainActor
struct SidePanePickerLayoutTests {
    /// The four glyphs (about 24 pt) and words at the default text size: Reader, Find, History,
    /// Messages.
    static let glyph: CGFloat = 24
    static let labels: [CGFloat] = [46, 28, 47, 63]

    @Test func theSelectedSegmentWrapsItsGlyphAndWordEvenly() {
        let layout = SidePanePickerLayout(available: 400, glyph: Self.glyph, labels: Self.labels, selected: 3)
        #expect(layout.showsLabel)
        let padding = SidePanePickerLayout.labelPadding
        let gap = SidePanePickerLayout.labelGap
        #expect(layout.spans[3].width == (padding * 2 + Self.glyph + gap + Self.labels[3]).rounded(.up))
        for i in 0..<3 { #expect(layout.spans[i].width == 44, "the others keep the glyph's 44 pt target") }
    }

    /// The touch areas tile the whole track with no dead gap, at every width and selection: the
    /// 37 pt segments of the narrowest pane meet their neighbours, and the first and last take
    /// the track's end insets (design review, 2026-12-07). The picker gives them the header's full
    /// 44 pt height.
    @Test func touchAreasTileTheTrackEdgeToEdge() {
        for selected in 0..<4 {
            for available in stride(from: CGFloat(150), through: 600, by: 7) {
                let layout = SidePanePickerLayout(available: available, glyph: Self.glyph, labels: Self.labels, selected: selected)
                let touch = layout.touchSpans
                #expect(touch.count == layout.spans.count)
                #expect(touch.first?.x == 0)
                #expect(touch.last?.maxX == layout.trackWidth)
                for i in 1..<touch.count { #expect(touch[i].x == touch[i - 1].maxX, "no gap at \(available)") }
                for (area, span) in zip(touch, layout.spans) {
                    #expect(area.x <= span.x && area.maxX >= span.maxX, "each covers its own segment")
                }
            }
        }
    }

    @Test func segmentsSitEdgeToEdgeInsideTheTrack() {
        let layout = SidePanePickerLayout(available: 400, glyph: Self.glyph, labels: Self.labels, selected: 1)
        let inset = SidePanePickerLayout.inset
        #expect(layout.spans.first?.x == inset)
        for i in 1..<layout.spans.count { #expect(layout.spans[i].x == layout.spans[i - 1].maxX) }
        #expect(layout.trackWidth == (layout.spans.last?.maxX ?? 0) + inset)
    }

    /// Every section selected, at every width from the pane's narrowest to the widest: the track
    /// never passes the room it has once the glyphs fit, and the word shows only when whole.
    @Test func theWordIsDroppedNeverSqueezed() {
        for selected in 0..<4 {
            for available in stride(from: CGFloat(150), through: 600, by: 1) {
                let layout = SidePanePickerLayout(available: available, glyph: Self.glyph, labels: Self.labels, selected: selected)
                let need = SidePanePickerLayout.labelPadding * 2 + Self.glyph + SidePanePickerLayout.labelGap + Self.labels[selected]
                if layout.showsLabel {
                    #expect(layout.spans[selected].width >= need, "the word fits whole at \(available)")
                }
                if available >= 4 * 44 + 2 * SidePanePickerLayout.inset {
                    #expect(layout.trackWidth <= available, "inside the room at \(available)")
                }
                for span in layout.spans {
                    #expect(span.width >= Self.glyph + 2 * SidePanePickerLayout.glyphClearance, "a glyph is never cut")
                }
            }
        }
    }

    /// The pane at its narrowest (250 pt) leaves 157 pt beside Expand and Close: four glyphs share
    /// it, no word.
    @Test func theNarrowestPaneSharesTheRoomBetweenTheGlyphs() {
        let layout = SidePanePickerLayout(available: 157, glyph: Self.glyph, labels: Self.labels, selected: 2)
        #expect(!layout.showsLabel)
        #expect(Set(layout.spans.map(\.width)).count == 1, "equal glyph segments")
        #expect(layout.trackWidth <= 157)
    }

    /// Room for Find's word but not for Messages': the word depends on the section, the glyphs
    /// stay put.
    @Test func aShortWordShowsWhereALongOneWouldNot() {
        let available: CGFloat = 3 * 44 + 2 * SidePanePickerLayout.inset + 90
        let find = SidePanePickerLayout(available: available, glyph: Self.glyph, labels: Self.labels, selected: 1)
        let messages = SidePanePickerLayout(available: available, glyph: Self.glyph, labels: Self.labels, selected: 3)
        #expect(find.showsLabel)
        #expect(!messages.showsLabel)
    }

    /// The narrowest pane at the largest text size the picker takes (a 30 pt glyph): four glyphs
    /// still fit beside Expand and Close.
    @Test func theNarrowestPaneHoldsTheLargestGlyphs() {
        let layout = SidePanePickerLayout(available: 157, glyph: 30, labels: Self.labels.map { $0 * 1.5 }, selected: 3)
        #expect(!layout.showsLabel)
        #expect(layout.trackWidth <= 157)
        for span in layout.spans { #expect(span.width >= 32) }
    }

    @Test func theLargestTextSizesKeepTheirTargets() {
        // At AX sizes the glyph is about 30 pt and the words about half again as wide.
        let layout = SidePanePickerLayout(available: 300, glyph: 30, labels: Self.labels.map { $0 * 1.5 }, selected: 0)
        for (i, span) in layout.spans.enumerated() where i != 0 {
            #expect(span.width == max(44, 30 + 2 * SidePanePickerLayout.glyphPadding))
        }
    }
}

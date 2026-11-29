import CoreGraphics
import Testing
@testable import DesignSystem

/// The mark's shared box: the icon's ring (radius 300) and its stem's drop (20), as
/// Brand/tools/gen_icon.py has them. Both drawings of the mark fit this box into their view.
struct MarkGeometryTests {
    @Test func theBoxIsTheIconsRingAndStemDrop() {
        #expect(MarkGeometry.box == CGSize(width: 600, height: 620))
        #expect(abs(MarkGeometry.aspect - 600.0 / 620.0) < 1e-12)
    }
}

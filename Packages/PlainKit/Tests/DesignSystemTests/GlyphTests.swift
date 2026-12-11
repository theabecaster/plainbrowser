@testable import DesignSystem
import XCTest
#if canImport(UIKit)
import UIKit
#endif

/// Plain's glyph set (docs/ui-motion.md, "Glyphs"): one symbol per meaning, every name a real
/// SF Symbol, private browsing's hand never reused, and sizes that follow the text they sit in.
final class GlyphTests: XCTestCase {
    /// Swift already refuses two cases with one raw value; this keeps the promise visible if the
    /// enum ever stops being `String`-backed.
    func testEachSymbolHasOneMeaning() {
        let names = Glyph.allCases.map(\.rawValue)
        XCTAssertEqual(Set(names).count, names.count)
    }

    /// Private browsing owns the hand: Block and the content blocker never borrow it.
    func testThePrivateHandMeansOnlyPrivate() {
        let hands = Glyph.allCases.filter { $0.rawValue.hasPrefix("hand.raised") }
        XCTAssertEqual(Set(hands), [.privateBrowsing, .privateMark, .leavePrivate])
        XCTAssertEqual(Glyph.block.rawValue, "nosign")
    }

    /// A state shown on content is filled, its action is outline.
    func testStatesAreFilledAndTheirActionsOutline() {
        for (action, state) in [(Glyph.mute, Glyph.muted), (.pin, .pinned), (.privateBrowsing, .privateMark)] {
            XCTAssertFalse(action.rawValue.hasSuffix(".fill"), "\(action)")
            XCTAssertTrue(state.rawValue.hasSuffix(".fill"), "\(state)")
        }
        for state in [Glyph.notSent, .keyChanged, .verified, .checked] {
            XCTAssertTrue(state.rawValue.hasSuffix(".fill"), "\(state)")
        }
    }

    /// Directional symbols mirror in right-to-left languages: `forward`/`backward`, never
    /// `right`/`left` arrows or chevrons.
    func testDirectionalSymbolsMirror() {
        for glyph in Glyph.allCases {
            let name = glyph.rawValue
            XCTAssertFalse(name.hasPrefix("chevron.right") || name.hasPrefix("chevron.left"), name)
            XCTAssertFalse(name.hasPrefix("arrow.right") || name.hasPrefix("arrow.left"), name)
        }
    }

    #if canImport(UIKit)
    /// Every name is a symbol this system draws (a typo would be a blank space on screen).
    @MainActor
    func testEveryGlyphResolves() {
        for glyph in Glyph.allCases {
            XCTAssertNotNil(UIImage(glyph: glyph), glyph.rawValue)
            XCTAssertNotNil(UIImage(glyph: glyph, size: .status), glyph.rawValue)
        }
    }

    /// Glyphs beside text grow with it; only plates take a fixed size, 45% of the plate.
    @MainActor
    func testSizesFollowTextExceptPlates() {
        let small = UITraitCollection(preferredContentSizeCategory: .small)
        let huge = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        func height(_ size: GlyphSize, _ traits: UITraitCollection) -> CGFloat {
            UIImage(systemName: Glyph.reply.rawValue, withConfiguration: size.configuration.withTraitCollection(traits))?.size.height ?? 0
        }
        for size in [GlyphSize.header, .row, .status, .inline(.footnote), .disclosure, .empty] {
            XCTAssertLessThan(height(size, small), height(size, huge), "\(size)")
        }
        let plate = GlyphSize.plate(diameter: 36)
        XCTAssertEqual(height(plate, small), height(plate, huge), accuracy: 0.5)
        XCTAssertTrue((36 * 0.3 ... 36 * 0.6).contains(height(plate, small)), "a plate's glyph sits well inside it")
    }
    #endif
}

@testable import DesignSystem
import XCTest
#if canImport(UIKit)
import UIKit
#endif

/// Plain's glyph set (docs/ui-motion.md, "Glyphs"): one symbol per meaning, every name a real
/// symbol, private browsing's own mark never reused, and sizes that follow the text they sit in.
final class GlyphTests: XCTestCase {
    /// Swift already refuses two cases with one raw value; this keeps the promise visible if the
    /// enum ever stops being `String`-backed.
    func testEachSymbolHasOneMeaning() {
        let names = Glyph.allCases.map(\.rawValue)
        XCTAssertEqual(Set(names).count, names.count)
    }

    /// Plain's own symbols mean private and nothing else, and the hand they replaced is gone.
    func testPlainsOwnMarkMeansOnlyPrivate() {
        let own = Glyph.allCases.filter { $0.rawValue.hasPrefix(Glyph.ownPrefix) }
        XCTAssertEqual(Set(own), [.privateBrowsing, .privateMark, .leavePrivate])
        XCTAssertFalse(Glyph.allCases.contains { $0.rawValue.hasPrefix("hand.raised") })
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

    /// Plain's own symbols behave as the system's: symbol images that take a size, a weight and a
    /// scale, and sit beside text at about the height of the hand they replaced.
    @MainActor
    func testPlainsOwnSymbolsScaleAsTheSystems() throws {
        for glyph in [Glyph.privateBrowsing, .privateMark, .leavePrivate] {
            for scale in [UIImage.SymbolScale.small, .medium, .large] {
                for points: CGFloat in [11, 17, 28] {
                    let configuration = UIImage.SymbolConfiguration(pointSize: points, weight: .regular, scale: scale)
                    let own = try XCTUnwrap(UIImage(symbol: glyph.rawValue, withConfiguration: configuration))
                    let system = try XCTUnwrap(UIImage(systemName: "hand.raised", withConfiguration: configuration))
                    XCTAssertTrue(own.isSymbolImage)
                    // Within an eighth of the system's; at the small scale (beside the address) the
                    // approved drawing is 12 to 16% taller (a pixel is 3% at 11 pt), and the lashes need it.
                    let room = scale == .small ? 0.17 : 0.12
                    XCTAssertEqual(own.size.height, system.size.height, accuracy: system.size.height * room, "\(glyph) \(points) \(scale.rawValue)")
                    XCTAssertNotNil(own.baselineOffsetFromBottom)
                }
            }
            let light = UIImage(symbol: glyph.rawValue, withConfiguration: UIImage.SymbolConfiguration(pointSize: 40, weight: .light))
            let heavy = UIImage(symbol: glyph.rawValue, withConfiguration: UIImage.SymbolConfiguration(pointSize: 40, weight: .heavy))
            XCTAssertNotEqual(light?.pngData(), heavy?.pngData(), "\(glyph): each weight is drawn")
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

#if canImport(UIKit)
import BrowserCore
import Foundation
import Testing
@testable import TabGalleryUI

/// What a title row shows for a title that may not fit (`ShortTitleBinding.text`). Widths here
/// are characters: `measure` counts them.
struct ShortTitleFitTests {
    let full = "Amazon.com: Apple AirPods Pro (2nd Generation) Wireless Ear Buds"
    let short = ShortTitle(core: "AirPods Pro", site: "Amazon", source: .model)

    func fit(_ width: CGFloat, short: ShortTitle?) -> (shown: String, cut: Bool) {
        ShortTitleBinding.text(full: full, short: short, width: width) { CGFloat($0.count) }
    }

    @Test func fullTitleWhenItFits() {
        #expect(fit(200, short: short) == (full, false))
        // Not laid out yet: the full title, never a guess.
        #expect(fit(0, short: short) == (full, false))
    }

    @Test func longestShortFormThatFits() {
        #expect(fit(30, short: short) == ("AirPods Pro – Amazon", false))
        #expect(fit(15, short: short) == ("AirPods Pro", false))
    }

    @Test func shortestFormCutWhenNothingFits() {
        #expect(fit(6, short: short) == ("AirPods Pro", true))
    }

    @Test func noShortFormYet() {
        #expect(fit(20, short: nil) == (full, true))
    }
}
#endif

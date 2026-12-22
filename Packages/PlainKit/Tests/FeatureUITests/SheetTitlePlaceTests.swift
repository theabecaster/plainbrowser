#if os(iOS)
@testable import FeatureUI
import Foundation
import Testing

/// A sheet's title: centered, then off center, then shrunk (`SheetHeaderLayout`); and a value's
/// long word broken at a syllable (`Hyphenation`).
@MainActor @Suite struct SheetTitlePlaceTests {
    private func place(_ ideal: CGFloat, leading: CGFloat = 0, trailing: CGFloat = 0) -> (center: CGFloat, room: CGFloat) {
        SheetHeaderLayout.titlePlace(ideal: ideal, in: 340, leading: leading, trailing: trailing, gap: 12)
    }

    @Test func aTitleThatFitsIsCentered() {
        #expect(place(100, leading: 44, trailing: 70).center == 170)
        #expect(place(176, trailing: 70).center == 170, "to the last point that keeps the gap")
    }

    @Test func aWiderTitleTakesTheFreeRoom() {
        // Cancel alone: the title slides right, 12 pt from it.
        let besideCancel = place(200, leading: 107)
        #expect(besideCancel.center == 107 + 12 + 100)
        #expect(besideCancel.room == 340 - 119)
        // Done alone: left, its end 12 pt from Done.
        #expect(place(240, trailing: 70).center == 340 - 82 - 120)
    }

    @Test func oneWiderThanTheRoomGetsAllOfIt() {
        let title = place(400, leading: 44, trailing: 70)
        #expect(title.room == 340 - 56 - 82)
        #expect(title.center == 56 + title.room / 2)
        #expect(place(100, leading: 200, trailing: 200).room == 0, "never negative")
    }

    @Test func aLongWordMayBreakAtItsSyllables() {
        let spanish = Locale(identifier: "es")
        let value = Hyphenation.softened("12 rastreadores", locale: spanish)
        #expect(value.contains("\u{00AD}"))
        #expect(value.replacingOccurrences(of: "\u{00AD}", with: "") == "12 rastreadores")
        #expect(value.hasPrefix("12 "))
        for whole in ["Sistema", "nytimes.example", "@someone_long", "1.0.1", ""] {
            #expect(Hyphenation.softened(whole, locale: spanish) == whole)
        }
    }
}
#endif

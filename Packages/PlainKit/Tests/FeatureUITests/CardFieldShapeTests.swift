#if os(iOS)
import Testing
@testable import FeatureUI

/// The card editor's expiry and number, shaped from the field's text alone. The field can hold
/// text the editor has not drawn yet: a key that lands before the last shaping is on screen ("3"
/// typed, "03" not drawn, "2" typed: the field says "32") must still go where it was typed, and a
/// key after Delete must land where it would after a redraw.
@MainActor
struct CardFieldShapeTests {
    private func expiry(_ text: String) -> String { AutoFillCardEditor.shapedExpiry(text) }

    @Test func theExpiryGainsItsSlashWithTheYear() {
        #expect(expiry("0") == "0")
        #expect(expiry("03") == "03")
        #expect(expiry("032") == "03/2")
        #expect(expiry("03/2") == "03/2")
        #expect(expiry("03/29") == "03/29")
        #expect(expiry("12") == "12")
    }

    @Test func aFirstDigitOverOneIsAOneDigitMonth() {
        #expect(expiry("3") == "03")
        #expect(expiry("032") == "03/2")
        #expect(expiry(" 3") == "03")
    }

    @Test func deleteTakesOneKeyAtATime() {
        // Delete after "03/2" leaves "03/": the slash goes with the year's first digit.
        #expect(expiry("03/") == "03")
        #expect(expiry("0") == "0")
        #expect(expiry("") == "")
    }

    @Test func aFifthDigitIsNotKept() {
        #expect(expiry("03/295") == "03/29")
        #expect(expiry("03/2956") == "03/29")
    }

    /// Keys that land before the field shows the last shaping end where they would after it.
    @Test func aKeyTypedBeforeTheShapingIsDrawnLandsWhereItWasTyped() {
        // "3" became "03" (not drawn), then "2": the field says "32".
        #expect(expiry("32") == expiry("032"))
        #expect(expiry("32") == "03/2")
        // "3" and "2" became "03/2" (not drawn), then "9": the field says "329".
        #expect(expiry("329") == "03/29")
        // "03/2" lost its "2" to Delete and became "03" (not drawn), then "4": the field says "03/4".
        #expect(expiry("03/4") == expiry("034"))
        // "03" lost its "3" to Delete (field "0"), then "4" before a redraw: "04".
        #expect(expiry("04") == "04")
        // Four keys, then a fifth, before any redraw: the same as with a redraw after each.
        #expect(expiry("3295") == "03/29")
        #expect(expiry("03295") == "03/29")
    }

    /// Text with its own separators (pasted, or an edit over a selection) keeps its digits in order:
    /// never read as a one-digit month that turns an invalid date into another valid one.
    @Test func textWithItsOwnSeparatorsKeepsItsDigitsInOrder() {
        #expect(expiry(" 03/29") == "03/29")
        #expect(expiry("0329 ") == "03/29")
        #expect(expiry("23/29") == "23/29")
        // Digits alone read as typed key by key: "2", "3", "2", "9" typed is "02/32".
        #expect(expiry("2329") == "02/32")
        #expect(expiry("229") == "02/29")
        #expect(expiry("3/29") == "32/9")
        #expect(expiry("/29") == "29")
    }

    @Test func theNumberGroupsAndKeepsAtMost19Digits() {
        #expect(AutoFillCardEditor.shapedNumber("4242424242424242") == "4242 4242 4242 4242")
        // Keys typed before the grouping is drawn: the field says "42424".
        #expect(AutoFillCardEditor.shapedNumber("42424") == "4242 4")
        #expect(AutoFillCardEditor.shapedNumber("4242 4242 4242 42424") == "4242 4242 4242 4242 4")
        let twenty = String(repeating: "4", count: 20)
        #expect(AutoFillCardEditor.shapedNumber(twenty).filter(\.isNumber).count == 19)
    }
}
#endif

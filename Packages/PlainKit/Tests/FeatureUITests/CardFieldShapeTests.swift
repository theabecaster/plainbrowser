#if os(iOS)
import Testing
@testable import FeatureUI

/// The card editor's expiry and number, shaped from the field's text alone. The field can hold
/// text the editor has not drawn yet: a key that lands before the last shaping is on screen ("3"
/// typed, "03" not drawn, "2" typed: the field says "32") must still go where it was typed.
@MainActor
struct CardFieldShapeTests {
    private func expiry(_ text: String) -> String { AutoFillCardEditor.shapedExpiry(text) }

    @Test func theExpiryGainsItsSlashWithTheYear() {
        #expect(expiry("0") == "0")
        #expect(expiry("03") == "03")
        #expect(expiry("032") == "03/2")
        #expect(expiry("03/29") == "03/29")
        #expect(expiry("12") == "12")
    }

    @Test func aFirstDigitOverOneIsAOneDigitMonth() {
        #expect(expiry("3") == "03")
        #expect(expiry("032") == "03/2")
        #expect(expiry("329") == "03/29")
    }

    @Test func deletingWalksBackOneKeyAtATime() {
        #expect(expiry("03/2") == "03/2")
        // Delete after "03/2" leaves "03/": the slash goes with the year's last digit.
        #expect(expiry("03/") == "03")
        #expect(expiry("0") == "0")
        // The month deleted from "03/29" keeps the year where it was.
        #expect(expiry("/29") == "/29")
        #expect(expiry("0/29") == "0/29")
        #expect(expiry("04/29") == "04/29")
    }

    @Test func digitsAfterAFullDateAreNotKept() {
        #expect(expiry("03/295") == "03/29")
        #expect(expiry("03/2956") == "03/29")
        #expect(expiry("03295") == "03/29")
    }

    /// A pasted date keeps its month and year, never a year cut to its first two digits.
    @Test func aPastedDateKeepsItsParts() {
        #expect(expiry("3/2029") == "03/29")
        #expect(expiry("03/2029") == "03/29")
        #expect(expiry("12/29") == "12/29")
        #expect(expiry("2029-03") == "03/29")
        #expect(expiry("0329") == "03/29")
    }

    /// Keys that land before the field shows the last shaping keep their place.
    @Test func aKeyTypedBeforeTheShapingIsDrawnLandsWhereItWasTyped() {
        // "3" became "03" (not drawn), then "2": the field says "32".
        #expect(expiry("32") == "03/2")
        // "3" and "2" became "03/2" (not drawn), then "9": the field says "329".
        #expect(expiry("329") == "03/29")
        // "03" typed, then "2" and "9" before anything was drawn.
        #expect(expiry("0329") == "03/29")
    }

    @Test func theNumberGroupsAndKeepsAtMost19Digits() {
        #expect(AutoFillCardEditor.shapedNumber("4242424242424242") == "4242 4242 4242 4242")
        #expect(AutoFillCardEditor.shapedNumber("4242 4242 4242 42424") == "4242 4242 4242 4242 4")
        // Keys typed before the grouping is drawn: the field says "42424".
        #expect(AutoFillCardEditor.shapedNumber("42424") == "4242 4")
        let twenty = String(repeating: "4", count: 20)
        #expect(AutoFillCardEditor.shapedNumber(twenty).filter(\.isNumber).count == 19)
    }
}
#endif

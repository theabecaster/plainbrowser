#if os(iOS)
import Testing
@testable import FeatureUI

/// The card editor's expiry and number, shaped from what the field holds. The field can hold text
/// the editor has not drawn yet: a key that lands before the last shaping is on screen ("3" typed,
/// "03/" not drawn, "2" typed: the field says "32") must still go where it was typed.
@MainActor
struct CardFieldShapeTests {
    private func expiry(_ typed: String, was old: String) -> String {
        AutoFillCardEditor.shapedExpiry(typed, was: old)
    }

    @Test func theExpiryGainsItsSlashAsItIsTyped() {
        #expect(expiry("0", was: "") == "0")
        #expect(expiry("03", was: "0") == "03/")
        #expect(expiry("03/2", was: "03/") == "03/2")
        #expect(expiry("03/29", was: "03/2") == "03/29")
        #expect(expiry("12", was: "1") == "12/")
    }

    @Test func aFirstDigitOverOneIsAOneDigitMonth() {
        #expect(expiry("3", was: "") == "03/")
        #expect(expiry("03/2", was: "03/") == "03/2")
        #expect(expiry("329", was: "") == "03/29")
    }

    @Test func deletingTheSlashTakesTheMonthsLastDigit() {
        #expect(expiry("03", was: "03/") == "0")
        #expect(expiry("12", was: "12/") == "1")
        #expect(expiry("03/", was: "03/2") == "03/")
    }

    @Test func aFifthDigitIsNotKept() {
        #expect(expiry("03/295", was: "03/29") == "03/29")
        // More digits after a full date never replace its year, pasted or typed before a redraw.
        #expect(expiry("03/2956", was: "03/29") == "03/29")
        #expect(expiry("03/2029", was: "03/20") == "03/20")
    }

    /// A pasted date keeps its month and year, never a year cut to its first two digits.
    @Test func aPastedDateKeepsItsParts() {
        #expect(expiry("3/2029", was: "") == "03/29")
        #expect(expiry("03/2029", was: "") == "03/29")
        #expect(expiry("12/29", was: "") == "12/29")
        #expect(expiry("2029-03", was: "") == "03/29")
        #expect(expiry("0329", was: "") == "03/29")
    }

    /// Keys that land before the field shows the last shaping keep their place.
    @Test func aKeyTypedBeforeTheShapingIsDrawnLandsWhereItWasTyped() {
        // "3" became "03/" (not drawn), then "2": the field says "32".
        #expect(expiry("32", was: "03/") == "03/2")
        // "03" became "03/" (not drawn), then "2" and "9": the field says "0329".
        #expect(expiry("032", was: "03/") == "03/2")
        #expect(expiry("0329", was: "03/2") == "03/29")
        // "03" became "03/" (not drawn), then Delete: the field says "0", and "0" it stays.
        #expect(expiry("0", was: "03/") == "0")
    }

    @Test func theNumberGroupsAndKeepsAtMost19Digits() {
        #expect(AutoFillCardEditor.shapedNumber("4242424242424242", was: "") == "4242 4242 4242 4242")
        #expect(AutoFillCardEditor.shapedNumber("4242 4242 4242 42424", was: "4242 4242 4242 4242") == "4242 4242 4242 4242 4")
        let twenty = String(repeating: "4", count: 20)
        #expect(AutoFillCardEditor.shapedNumber(twenty, was: "").filter(\.isNumber).count == 19)
    }
}
#endif

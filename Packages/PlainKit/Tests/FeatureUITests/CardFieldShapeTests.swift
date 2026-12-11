#if os(iOS)
import Testing
@testable import FeatureUI

/// The card editor's expiry and number, shaped as they are set. The field can hold text the editor
/// has not drawn yet: a key that lands before the last shaping is on screen ("3" typed, "03/" not
/// drawn, "2" typed: the field says "32" while the editor holds "03/") must still go where it was
/// typed.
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
    }

    @Test func deletingTheSlashTakesTheMonthsLastDigit() {
        #expect(expiry("03", was: "03/") == "0")
        #expect(expiry("12", was: "12/") == "1")
        #expect(expiry("03/", was: "03/2") == "03/")
    }

    @Test func aFifthDigitIsNotKept() {
        #expect(expiry("03/295", was: "03/29") == "03/29")
        #expect(expiry("03/2956", was: "03/29") == "03/29")
    }

    /// Keys that land before the field shows the last shaping end where they were typed.
    @Test func aKeyTypedBeforeTheShapingIsDrawnLandsWhereItWasTyped() {
        // "3" became "03/" (not drawn), then "2": the field says "32".
        #expect(expiry("32", was: "03/") == "03/2")
        // "3" and "2" became "03/2" (not drawn), then "9": the field says "329".
        #expect(expiry("329", was: "03/2") == "03/29")
        // "03" became "03/" (not drawn), then "2": the field says "032".
        #expect(expiry("032", was: "03/") == "03/2")
        // "03" became "03/" (not drawn), then Delete: the field says "0", and "0" it stays.
        #expect(expiry("0", was: "03/") == "0")
        // "3" became "03/" (not drawn), then Delete: the field is empty.
        #expect(expiry("", was: "03/") == "")
    }

    /// Text that was not typed key by key (pasted, or an edit over a selection) is never read as a
    /// one-digit month: the digits stay in the order they came.
    @Test func textWithItsOwnSeparatorsKeepsItsDigitsInOrder() {
        #expect(expiry(" 03/29", was: "") == "03/29")
        #expect(expiry("0329 ", was: "") == "03/29")
        #expect(expiry("3/29", was: "") == "32/9")
        #expect(expiry("/29", was: "03/29") == "29/")
        // A lone digit is a month however it came.
        #expect(expiry(" 3", was: "") == "03/")
    }

    @Test func theNumberGroupsAndKeepsAtMost19Digits() {
        #expect(AutoFillCardEditor.shapedNumber("4242424242424242", was: "") == "4242 4242 4242 4242")
        // Keys typed before the grouping is drawn: the field says "42424".
        #expect(AutoFillCardEditor.shapedNumber("42424", was: "4242") == "4242 4")
        #expect(AutoFillCardEditor.shapedNumber("4242 4242 4242 42424", was: "4242 4242 4242 4242") == "4242 4242 4242 4242 4")
        let twenty = String(repeating: "4", count: 20)
        #expect(AutoFillCardEditor.shapedNumber(twenty, was: "").filter(\.isNumber).count == 19)
    }
}
#endif

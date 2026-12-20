#if os(iOS)
import Foundation
import Testing
@testable import FeatureUI

/// The card number and expiry as UIKit edits them: the shaped text, the range an edit replaces and
/// what it puts there give the new shaped text and the caret.
@MainActor
struct CardFieldShaperTests {
    private typealias Edit = CardFieldShaper.Edit

    private func edit(_ text: String, _ location: Int, _ length: Int, _ replacement: String,
                      _ kind: CardFieldShaper.Kind, selection: NSRange? = nil) -> Edit? {
        CardFieldShaper.edit(text, replacing: NSRange(location: location, length: length), with: replacement, as: kind,
                             selection: selection)
    }

    /// Keys typed one after another at the caret, as the keyboard sends them.
    private func type(_ keys: String, into kind: CardFieldShaper.Kind, from start: Edit = Edit(text: "", caret: 0)) -> Edit {
        keys.reduce(start) { now, key in
            edit(now.text, now.caret, 0, String(key), kind) ?? now
        }
    }

    // MARK: The expiry

    @Test func theExpiryIsShapedAsItIsTyped() {
        #expect(edit("", 0, 0, "0", .expiry) == Edit(text: "0", caret: 1))
        #expect(edit("0", 1, 0, "3", .expiry) == Edit(text: "03/", caret: 3))
        #expect(edit("03/", 3, 0, "2", .expiry) == Edit(text: "03/2", caret: 4))
        #expect(edit("03/2", 4, 0, "9", .expiry) == Edit(text: "03/29", caret: 5))
        #expect(type("0329", into: .expiry) == Edit(text: "03/29", caret: 5))
    }

    @Test func aFirstDigitOverOneIsAOneDigitMonth() {
        #expect(edit("", 0, 0, "3", .expiry) == Edit(text: "03/", caret: 3))
        #expect(type("329", into: .expiry) == Edit(text: "03/29", caret: 5))
    }

    @Test func aFifthDigitChangesNothing() {
        #expect(edit("03/29", 5, 0, "5", .expiry) == nil)
    }

    @Test func aDigitTypedIntoAFullExpiryMovesTheCaretOn() {
        // "12/|22", then "2" and "9": the year becomes 29, the last digit falls off.
        let two = edit("12/22", 3, 0, "2", .expiry)
        #expect(two == Edit(text: "12/22", caret: 4))
        #expect(edit("12/22", 4, 0, "9", .expiry) == Edit(text: "12/29", caret: 5))
    }

    @Test func deleteAtTheEndTakesOneDigitAndTheSlashGoesWithTheMonth() {
        #expect(edit("03/29", 4, 1, "", .expiry) == Edit(text: "03/2", caret: 4))
        #expect(edit("03/2", 3, 1, "", .expiry) == Edit(text: "03/", caret: 3))
        // Delete just after the slash takes the month's last digit.
        #expect(edit("03/", 2, 1, "", .expiry) == Edit(text: "0", caret: 1))
    }

    @Test func deleteInTheMiddleKeepsTheCaretThere() {
        // "03/2|9": Delete takes the 2; the caret stays after the month.
        #expect(edit("03/29", 3, 1, "", .expiry) == Edit(text: "03/9", caret: 2))
        // "0|3/29": Delete takes the 0.
        #expect(edit("03/29", 0, 1, "", .expiry) == Edit(text: "32/9", caret: 0))
    }

    @Test func aDateReplacingEverythingKeepsItsMonthAndYear() {
        // Select All, then paste.
        #expect(edit("03/20", 0, 5, "3/2029", .expiry) == Edit(text: "03/29", caret: 5))
        #expect(edit("", 0, 0, "2029-03", .expiry) == Edit(text: "03/29", caret: 5))
        #expect(edit("", 0, 0, " 03/29 ", .expiry) == Edit(text: "03/29", caret: 5))
        #expect(edit("", 0, 0, "0329", .expiry) == Edit(text: "03/29", caret: 5))
        // Bug audit W11: six digits are MMYYYY, not 03/20.
        #expect(edit("", 0, 0, "032029", .expiry) == Edit(text: "03/29", caret: 5))
        #expect(edit("03/20", 0, 5, "122031", .expiry) == Edit(text: "12/31", caret: 5))
    }

    @Test func anEditOverASelectionReplacesOnlyIt() {
        // The month "03" selected, "12" typed or pasted over it.
        #expect(edit("03/29", 0, 2, "12", .expiry) == Edit(text: "12/29", caret: 2))
        // "3/2" selected and deleted.
        #expect(edit("03/29", 1, 3, "", .expiry) == Edit(text: "09/", caret: 1))
        // The month's "1" selected and "3" typed over it: the 3 stays, the month reads wrong.
        #expect(edit("12/30", 0, 1, "3", .expiry) == Edit(text: "32/30", caret: 1))
    }

    @Test func lettersChangeNothing() {
        #expect(edit("03/", 3, 0, "a", .expiry) == nil)
        #expect(edit("4242", 4, 0, "-", .number) == nil)
    }

    // MARK: The number

    @Test func theNumberGroupsAsItIsTyped() {
        #expect(type("4242424242424242", into: .number) == Edit(text: "4242 4242 4242 4242", caret: 19))
        #expect(edit("4242", 4, 0, "4", .number) == Edit(text: "4242 4", caret: 6))
    }

    @Test func theCaretStaysWhereTheKeyWasTypedWhenTheGroupsMove() {
        // "424|2 4242": "1" typed after the third digit.
        #expect(edit("4242 4242", 3, 0, "1", .number) == Edit(text: "4241 2424 2", caret: 4))
        // "4242 |4242": "1" typed after the space, so after the fourth digit.
        #expect(edit("4242 4242", 5, 0, "1", .number) == Edit(text: "4242 1424 2", caret: 6))
    }

    @Test func deleteOverASpaceTakesTheDigitBeforeIt() {
        #expect(edit("4242 4242", 4, 1, "", .number, selection: NSRange(location: 5, length: 0)) == Edit(text: "4244 242", caret: 3))
    }

    @Test func forwardDeleteOverASpaceTakesTheDigitAfterIt() {
        // "4242| 4242", forward delete.
        #expect(edit("4242 4242", 4, 1, "", .number, selection: NSRange(location: 4, length: 0)) == Edit(text: "4242 242", caret: 4))
    }

    @Test func aSelectedSpaceDeletedLeavesTheDigits() {
        #expect(edit("4242 4242", 4, 1, "", .number, selection: NSRange(location: 4, length: 1)) == Edit(text: "4242 4242", caret: 4))
        #expect(edit("03/", 2, 1, "", .expiry, selection: NSRange(location: 2, length: 1)) == Edit(text: "03/", caret: 2))
    }

    @Test func aPastedNumberKeepsItsDigitsWhateverSeparatesThem() {
        #expect(edit("", 0, 0, "4242-4242 4242 4242", .number) == Edit(text: "4242 4242 4242 4242", caret: 19))
        // Select All, then paste.
        #expect(edit("4000 0000", 0, 9, "4242 4242 4242 4242", .number) == Edit(text: "4242 4242 4242 4242", caret: 19))
    }

    @Test func theNumberKeepsAsManyDigitsAsItsBrandHas() {
        let nineteen = String(repeating: "4", count: 19)
        let full = CardFieldShaper.shaped(nineteen, as: .number)
        #expect(edit(full, (full as NSString).length, 0, "4", .number) == nil)
        // American Express: 15.
        let amex = CardFieldShaper.shaped("378282246310005", as: .number)
        #expect(amex == "3782 822463 10005")
        #expect(edit(amex, (amex as NSString).length, 0, "1", .number) == nil)
        // A paste that makes it an American Express number keeps the paste; the end falls off.
        #expect(edit("4242 4242 4242 4242 424", 0, 2, "37", .number) == Edit(text: "3742 424242 42424", caret: 2))
        // A key typed into a full number goes in; the last digit falls off.
        #expect(edit(full, 0, 0, "1", .number) == Edit(text: "1444 4444 4444 4444 444", caret: 1))
        // The same digit as the one that falls off: the text reads the same, the caret moves on.
        #expect(edit(full, 0, 0, "4", .number) == Edit(text: full, caret: 1))
        // A paste keeps what fits.
        let sixteen = "4242 4242 4242 4242"
        #expect(edit(sixteen, 19, 0, "42424", .number) == Edit(text: "4242 4242 4242 4242 424", caret: 23))
    }

    @Test func textSetFromOutsideIsShapedWhole() {
        #expect(CardFieldShaper.shaped(text: "4242424242424242", as: .number) == "4242 4242 4242 4242")
        #expect(CardFieldShaper.shaped(text: "3 / 2029", as: .expiry) == "03/29")
        #expect(CardFieldShaper.shaped(text: "0329", as: .expiry) == "03/29")
        #expect(CardFieldShaper.shaped(text: "032029", as: .expiry) == "03/29")
    }
}
#endif

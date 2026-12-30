#if os(iOS)
import BrowserCore
import Foundation

/// Shapes one edit of the card number and expiry fields (the range it replaces and what it puts
/// there) into the new text and caret. The fields call it in UIKit's `shouldChangeCharactersIn` and
/// set both in that same call, so no key lands on text that is not on screen yet. SwiftUI can't do
/// this: shaped in `onChange`, the next key can come first and be written over ("03/9" for
/// "03/29"); shaped in a binding's setter, the shaped text is never drawn.
enum CardFieldShaper {
    enum Kind { case number, expiry }

    struct Edit: Equatable {
        /// The shaped text.
        var text: String
        /// The caret, in UTF-16 units from the start.
        var caret: Int
    }

    /// The text for `digits`: the number in its brand's groups, the expiry as MM/YY. The slash comes
    /// with the month's second digit.
    static func shaped(_ digits: String, as kind: Kind) -> String {
        switch kind {
        case .number:
            return CardNumber.grouped(digits)
        case .expiry:
            if digits.count < 2 { return digits }
            return String(digits.prefix(2)) + "/" + String(digits.dropFirst(2))
        }
    }

    /// The most digits a field keeps: an American Express number has 15, any other number 19, an
    /// expiry 4.
    static func maxDigits(_ digits: String, as kind: Kind) -> Int {
        switch kind {
        case .number: CardBrand(number: digits).grouping.reduce(0, +)
        case .expiry: 4
        }
    }

    /// Any text shaped whole, for a value that skips the delegate (the scanner, a saved card,
    /// AutoFill).
    static func shaped(text: String, as kind: Kind) -> String {
        var digits = text.filter(\.isNumber)
        if kind == .expiry, isWholeDate(text, digits: digits), let date = CardNumber.expiry(from: text) {
            digits = String(format: "%02d%02d", date.month, date.year % 100)
        }
        return shaped(String(digits.prefix(maxDigits(digits, as: kind))), as: kind)
    }

    /// `text` after `replacement` takes `range` (UTF-16, as UIKit gives it), or nil when the edit
    /// changes nothing. `selection` is the field's selection before the edit: when only a space or the
    /// slash is deleted, it tells Delete (the digit before goes) from forward delete (the digit after
    /// goes) and from a selected separator (nothing goes).
    static func edit(_ text: String, replacing range: NSRange, with replacement: String, as kind: Kind,
                     selection: NSRange? = nil) -> Edit? {
        let whole = text as NSString
        let start = min(max(range.location, 0), whole.length)
        let end = min(max(range.location + range.length, start), whole.length)
        var before = whole.substring(to: start).filter(\.isNumber)
        let removed = whole.substring(with: NSRange(location: start, length: end - start)).filter(\.isNumber)
        var after = whole.substring(from: end).filter(\.isNumber)

        var inserted = replacement.filter(\.isNumber)
        if replacement.isEmpty, removed.isEmpty, end > start {
            // Only a space or the slash deleted: see `selection` above.
            if let selection, selection.length == 0, selection.location == start {
                guard !after.isEmpty else { return nil }
                after.removeFirst()
            } else if let selection, selection.length > 0 {
                return Edit(text: text, caret: start)
            } else {
                guard !before.isEmpty else { return nil }
                before.removeLast()
            }
        } else if !replacement.isEmpty, inserted.isEmpty {
            // Only letters and punctuation.
            return nil
        }
        if kind == .expiry {
            // A whole date pasted or filled in ("3/2029", "2029-03", "032029").
            if before.isEmpty, after.isEmpty, isWholeDate(replacement, digits: inserted),
               let date = CardNumber.expiry(from: replacement) {
                inserted = String(format: "%02d%02d", date.month, date.year % 100)
            } else if before.isEmpty, after.isEmpty, inserted.count == 1, let first = inserted.first, first > "1" {
                // A first digit over 1, typed into an empty field, can only be a one-digit month.
                inserted = "0" + inserted
            }
        }
        // Digits past the most the brand keeps fall off the end.
        let all = before + inserted + after
        let digits = String(all.prefix(maxDigits(all, as: kind)))
        let shaped = shaped(digits, as: kind)
        // The key went in past the end of a full field.
        if removed.isEmpty, !inserted.isEmpty, before.count >= digits.count { return nil }
        return Edit(text: shaped, caret: caret(in: shaped, after: min(before.count + inserted.count, digits.count)))
    }

    /// `text` is a whole date, not digits typed one by one: it has a separator, or six digits (MMYYYY),
    /// which cut to the field's four would read as a year of 20.
    private static func isWholeDate(_ text: String, digits: String) -> Bool {
        text.contains(where: { !$0.isNumber && !$0.isWhitespace }) || digits.count == 6
    }

    /// The caret just after the `count`th digit of `shaped`; after all of them, the end (past a slash
    /// that follows the month).
    static func caret(in shaped: String, after count: Int) -> Int {
        let digitCount = shaped.reduce(0) { $0 + ($1.isNumber ? 1 : 0) }
        if count >= digitCount { return (shaped as NSString).length }
        var seen = 0
        var offset = 0
        for character in shaped {
            if seen == count { break }
            if character.isNumber { seen += 1 }
            offset += character.utf16.count
        }
        return offset
    }
}
#endif

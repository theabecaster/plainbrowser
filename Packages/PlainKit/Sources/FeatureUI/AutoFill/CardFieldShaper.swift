#if os(iOS)
import BrowserCore
import Foundation

/// The card number and expiry fields as they are edited: one edit (the range it replaces and what
/// it puts there) applied to the shaped text, giving the new shaped text and where the caret goes.
/// The editor's fields shape every key in UIKit's `shouldChangeCharactersIn` and set the text and
/// caret in that same call, so no key can land on text that is not on screen yet. Shaped in
/// SwiftUI's `onChange`, a view update after the key, the next key could come first and be
/// written over ("03/9" for "03/29", AutoFillTests on a loaded test Mac, 2026-12-10); shaped in a
/// binding's setter, SwiftUI never drew the shaped text at all (the number stayed ungrouped,
/// 2026-12-11).
enum CardFieldShaper {
    enum Kind { case number, expiry }

    struct Edit: Equatable {
        /// The shaped text.
        var text: String
        /// The caret, in UTF-16 units from the start.
        var caret: Int
    }

    /// The text for `digits`: the number in its brand's groups, the expiry as MM/YY. The slash comes
    /// with the month's second digit, so the year is typed after it.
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

    /// Any text shaped whole (a value set from outside: the scanner, a saved card, AutoFill that
    /// skips the delegate).
    static func shaped(text: String, as kind: Kind) -> String {
        var digits = text.filter(\.isNumber)
        if kind == .expiry, text.contains(where: { !$0.isNumber && !$0.isWhitespace }),
           let date = CardNumber.expiry(from: text) {
            digits = String(format: "%02d%02d", date.month, date.year % 100)
        }
        return shaped(String(digits.prefix(maxDigits(digits, as: kind))), as: kind)
    }

    /// `text` after `replacement` takes `range` (UTF-16, as UIKit gives it), or nil when the edit
    /// changes nothing (a letter, a digit past the most the field keeps).
    static func edit(_ text: String, replacing range: NSRange, with replacement: String, as kind: Kind) -> Edit? {
        let whole = text as NSString
        let start = min(max(range.location, 0), whole.length)
        let end = min(max(range.location + range.length, start), whole.length)
        var before = whole.substring(to: start).filter(\.isNumber)
        let removed = whole.substring(with: NSRange(location: start, length: end - start)).filter(\.isNumber)
        let after = whole.substring(from: end).filter(\.isNumber)

        var inserted = replacement.filter(\.isNumber)
        if replacement.isEmpty, removed.isEmpty, end > start {
            // Delete over a space or the slash alone takes the digit before it.
            guard !before.isEmpty else { return nil }
            before.removeLast()
        } else if !replacement.isEmpty, inserted.isEmpty {
            // Letters and punctuation alone: nothing a card field keeps.
            return nil
        }
        if kind == .expiry {
            // A whole date pasted or filled in ("3/2029", "2029-03") keeps its month and year.
            if before.isEmpty, after.isEmpty, replacement.contains(where: { !$0.isNumber && !$0.isWhitespace }),
               let date = CardNumber.expiry(from: replacement) {
                inserted = String(format: "%02d%02d", date.month, date.year % 100)
            } else if before.isEmpty, inserted.count == 1, let first = inserted.first, first > "1" {
                // A first digit over 1 can only be a one-digit month.
                inserted = "0" + inserted
            }
        }
        let limit = maxDigits(before + inserted + after, as: kind)
        let room = max(limit - before.count - after.count, 0)
        if inserted.count > room {
            // What fits of a paste; a key past the end changes nothing.
            if room == 0, removed.isEmpty, !inserted.isEmpty { return nil }
            inserted = String(inserted.prefix(room))
        }
        let digits = String((before + inserted + after).prefix(limit))
        let shaped = shaped(digits, as: kind)
        return Edit(text: shaped, caret: caret(in: shaped, after: min(before.count + inserted.count, digits.count)))
    }

    /// The caret just after the `count`th digit of `shaped`; after all of them, the end (past a
    /// slash that follows the month).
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

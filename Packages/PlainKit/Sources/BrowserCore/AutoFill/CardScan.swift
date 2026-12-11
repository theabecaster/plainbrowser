import Foundation

/// Reads a payment card from the text a camera recognized on it (docs/research/autofill.md,
/// "Card scan"). iOS has no public card scanner, so Plain reads the card's printed text with
/// VisionKit and finds the number and the expiry here. Pure: the camera view feeds it lines.
public enum CardScan {
    public struct Reading: Equatable, Sendable {
        /// Digits only, valid for its brand (length and check digit).
        public var number: String
        public var expiryMonth: Int?
        public var expiryYear: Int?
    }

    /// Letters a camera reads where a card prints a digit.
    private static let lookalikes: [Character: Character] = [
        "O": "0", "o": "0", "D": "0", "Q": "0", "I": "1", "l": "1", "|": "1", "i": "1", "Z": "2", "S": "5",
        "s": "5", "B": "8", "G": "6", "b": "6",
    ]

    /// The card in `lines` (one recognized text each), nil until a whole valid number is there.
    /// - Parameter now: expiries in the past are other dates on the card ("member since").
    public static func read(_ lines: [String], now: Date = Date(), calendar: Calendar = Calendar(identifier: .gregorian)) -> Reading? {
        guard let number = number(in: lines) else { return nil }
        let expiry = expiry(in: lines, now: now, calendar: calendar)
        return Reading(number: number, expiryMonth: expiry?.month, expiryYear: expiry?.year)
    }

    static func number(in lines: [String]) -> String? {
        // The number on one line ("4242 4242 4242 4242"), then stacked in groups over several
        // lines (some cards print four rows of four).
        let candidates = lines + [lines.joined(separator: " ")]
        for line in candidates {
            for run in digitRuns(in: line) where CardNumber.isValid(run) { return run }
        }
        return nil
    }

    /// Runs of digits in `line`, spaces and dashes inside a run ignored, lookalike letters read
    /// as their digits only inside a run that is mostly digits already.
    private static func digitRuns(in line: String) -> [String] {
        var runs: [String] = []
        var current = "", letters = 0
        func close() {
            // A run that is mostly letters is a word ("SOLIDOS"), not a misread number.
            if (12...19).contains(current.count), letters * 4 <= current.count { runs.append(current) }
            current = ""
            letters = 0
        }
        for character in line {
            if character.isNumber, character.isASCII {
                current.append(character)
            } else if character == " " || character == "-" {
                continue
            } else if let digit = lookalikes[character], !current.isEmpty {
                current.append(digit)
                letters += 1
            } else {
                close()
            }
        }
        close()
        // A longer run can hold the number with something after it ("4242 4242 4242 4242 03").
        var out = runs
        for run in runs where run.count > 15 {
            out.append(String(run.prefix(CardBrand(number: run) == .amex ? 15 : 16)))
        }
        return out
    }

    static func expiry(in lines: [String], now: Date, calendar: Calendar) -> (month: Int, year: Int)? {
        let parts = calendar.dateComponents([.year, .month], from: now)
        guard let thisYear = parts.year, let thisMonth = parts.month else { return nil }
        var best: (month: Int, year: Int)?
        for line in lines {
            let characters = Array(line)
            for (place, character) in characters.enumerated() where character == "/" {
                // Two digits, the slash, two or four digits, with spaces allowed around the slash.
                let before = String(characters[..<place]).trimmingCharacters(in: .whitespaces).suffix(2)
                let after = String(characters[(place + 1)...]).trimmingCharacters(in: .whitespaces)
                let yearText = String(after.prefix { $0.isNumber && $0.isASCII })
                guard before.count == 2, let month = Int(before), (1...12).contains(month),
                      yearText.count == 2 || yearText.count == 4, var year = Int(yearText) else { continue }
                if year < 100 { year += 2000 }
                // Not in the past, and not further out than any card is issued for.
                guard (year, month) >= (thisYear, thisMonth), year <= thisYear + 20 else { continue }
                if best == nil || (year, month) > (best!.year, best!.month) { best = (month, year) }
            }
        }
        return best
    }
}

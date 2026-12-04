// Copied from GRDB.swift 7.12 (`GRDB/Core/Support/Foundation/Date.swift`, `SQLiteDateParser.swift`
// and `DatabaseDateComponents.swift`), so dates round-trip bit for bit as they do today
// (design section 6, "Dates"; `localWins` in Storage's Sync.swift relies on it). Used under the
// MIT license:
//
// Copyright (C) 2015-2025 Gwendal Roué
//
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software and
// associated documentation files (the "Software"), to deal in the Software without restriction,
// including without limitation the rights to use, copy, modify, merge, publish, distribute,
// sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all copies or
// substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT
// NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
// NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
// DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import Foundation

/// How dates are written and read: the writer is a `DateFormatter`, the reader the parser below
/// plus a UTC Gregorian `Calendar`. Both halves are GRDB's, not reimplemented.
package enum DateCoding {
    /// `DateFormatter` is thread-safe for `string(from:)`; it is never mutated after this.
    private static let storageDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// The calendar for stored dates.
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// `yyyy-MM-dd HH:mm:ss.SSS`, UTC: the text a `Date` binds as.
    package static func storageString(from date: Date) -> String {
        storageDateFormatter.string(from: date)
    }

    /// Parses date text (`YYYY-MM-DD`, optionally followed by ` ` or `T` and a time). Time-only
    /// text gives nil.
    package static func date(fromStorageText text: String) -> Date? {
        guard let components = SQLiteDateParser().components(from: text) else { return nil }
        return date(from: components)
    }

    /// GRDB's `Date(databaseDateComponents:)`.
    static func date(from components: SQLiteDateParser.Components) -> Date? {
        // Refuse to turn hours without any date information into Date.
        guard components.format.hasYMDComponents else { return nil }
        guard let date = utcCalendar.date(from: components.dateComponents) else { return nil }
        return Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate)
    }
}

// inspired by: http://jordansmith.io/performant-date-parsing/
struct SQLiteDateParser {
    /// GRDB's `DatabaseDateComponents`, reduced to what the parser returns.
    struct Components {
        enum Format {
            case YMD, YMD_HM, YMD_HMS, YMD_HMSS, HM, HMS, HMSS

            var hasYMDComponents: Bool {
                switch self {
                case .YMD, .YMD_HM, .YMD_HMS, .YMD_HMSS: true
                case .HM, .HMS, .HMSS: false
                }
            }
        }

        let dateComponents: DateComponents
        let format: Format
    }

    /// Parses all of the string's UTF-8 bytes. GRDB uses `withCString` and `strlen` here, which
    /// stops at a NUL, so `"2024-01-02\0junk"` would parse as a date on its strict path; the full
    /// byte count makes text with a NUL fail on every path (design, Deviations C1).
    func components(from dateString: String) -> Components? {
        var dateString = dateString
        return dateString.withUTF8 { bytes in
            bytes.withMemoryRebound(to: CChar.self) { chars in
                guard let base = chars.baseAddress else { return nil }
                return components(cString: base, length: chars.count)
            }
        }
    }

    /// Reads exactly `length` bytes; a NUL inside them fails to parse. GRDB asserts
    /// `strlen(cString) == length`, which traps in debug on TEXT with a NUL; that assert is dropped.
    func components(cString: UnsafePointer<CChar>, length: Int) -> Components? {
        // "HH:MM" is the shortest valid string
        guard length >= 5 else { return nil }

        // "YYYY-..." -> datetime
        if cString[4] == UInt8(ascii: "-") {
            var components = DateComponents()
            var parser = Parser(cString: cString, length: length)
            guard let format = parseDatetimeFormat(parser: &parser, into: &components),
                  parser.length == 0
            else {
                return nil
            }
            return Components(dateComponents: components, format: format)
        }

        // "HH-:..." -> time
        if cString[2] == UInt8(ascii: ":") {
            var components = DateComponents()
            var parser = Parser(cString: cString, length: length)
            guard let format = parseTimeFormat(parser: &parser, into: &components),
                  parser.length == 0
            else {
                return nil
            }
            return Components(dateComponents: components, format: format)
        }

        // Invalid
        return nil
    }

    // - YYYY-MM-DD
    // - YYYY-MM-DD HH:MM
    // - YYYY-MM-DD HH:MM:SS
    // - YYYY-MM-DD HH:MM:SS.SSS
    // - YYYY-MM-DDTHH:MM
    // - YYYY-MM-DDTHH:MM:SS
    // - YYYY-MM-DDTHH:MM:SS.SSS
    private func parseDatetimeFormat(
        parser: inout Parser,
        into components: inout DateComponents
    ) -> Components.Format? {
        guard let year = parser.parseNNNN(),
              parser.parse("-"),
              let month = parser.parseNN(),
              parser.parse("-"),
              let day = parser.parseNN()
        else { return nil }

        components.year = year
        components.month = month
        components.day = day
        if parser.length == 0 { return .YMD }

        guard parser.parse(" ") || parser.parse("T")
        else {
            return nil
        }

        switch parseTimeFormat(parser: &parser, into: &components) {
        case .HM: return .YMD_HM
        case .HMS: return .YMD_HMS
        case .HMSS: return .YMD_HMSS
        default: return nil
        }
    }

    // - HH:MM
    // - HH:MM:SS
    // - HH:MM:SS.SSS
    private func parseTimeFormat(
        parser: inout Parser,
        into components: inout DateComponents
    ) -> Components.Format? {
        guard let hour = parser.parseNN(),
              parser.parse(":"),
              let minute = parser.parseNN()
        else { return nil }

        components.hour = hour
        components.minute = minute
        if parser.length == 0 || parseTimeZone(parser: &parser, into: &components) { return .HM }

        guard parser.parse(":"),
              let second = parser.parseNN()
        else { return nil }

        components.second = second
        if parser.length == 0 || parseTimeZone(parser: &parser, into: &components) { return .HMS }

        guard parser.parse(".") else { return nil }

        // Parse one to three digits
        // Rationale: https://github.com/groue/GRDB.swift/pull/362
        var nanosecond = 0
        guard parser.parseDigit(into: &nanosecond) else { return nil }
        if parser.length == 0 || parseTimeZone(parser: &parser, into: &components) {
            components.nanosecond = nanosecond * 100_000_000
            return .HMSS
        }
        guard parser.parseDigit(into: &nanosecond) else { return nil }
        if parser.length == 0 || parseTimeZone(parser: &parser, into: &components) {
            components.nanosecond = nanosecond * 10_000_000
            return .HMSS
        }
        guard parser.parseDigit(into: &nanosecond) else { return nil }
        components.nanosecond = nanosecond * 1_000_000
        while parser.parseDigit() != nil { }
        _ = parseTimeZone(parser: &parser, into: &components)
        return .HMSS
    }

    private func parseTimeZone(
        parser: inout Parser,
        into components: inout DateComponents
    ) -> Bool {
        if parser.parse("Z") {
            components.timeZone = TimeZone(secondsFromGMT: 0)
            return true
        }

        if parser.parse("+"),
           let hour = parser.parseNN(),
           parser.parse(":"),
           let minute = parser.parseNN()
        {
            components.timeZone = TimeZone(secondsFromGMT: hour * 3600 + minute * 60)
            return true
        }

        if parser.parse("-"),
           let hour = parser.parseNN(),
           parser.parse(":"),
           let minute = parser.parseNN()
        {
            components.timeZone = TimeZone(secondsFromGMT: -(hour * 3600 + minute * 60))
            return true
        }

        return false
    }

    private struct Parser {
        var cString: UnsafePointer<CChar>
        var length: Int

        private mutating func shift() {
            cString += 1
            length -= 1
        }

        mutating func parse(_ scalar: Unicode.Scalar) -> Bool {
            guard length > 0, cString[0] == UInt8(ascii: scalar) else {
                return false
            }
            shift()
            return true
        }

        mutating func parseDigit() -> Int? {
            guard length > 0 else {
                return nil
            }
            let char = cString[0]
            let digit = char - CChar(bitPattern: UInt8(ascii: "0"))
            guard digit >= 0 && digit <= 9 else {
                return nil
            }
            shift()
            return Int(digit)
        }

        mutating func parseDigit(into number: inout Int) -> Bool {
            guard let digit = parseDigit() else {
                return false
            }
            number = number * 10 + digit
            return true
        }

        mutating func parseNNNN() -> Int? {
            var number = 0
            guard parseDigit(into: &number)
                    && parseDigit(into: &number)
                    && parseDigit(into: &number)
                    && parseDigit(into: &number)
            else {
                // Don't restore self to initial state because we don't need it
                return nil
            }
            return number
        }

        mutating func parseNN() -> Int? {
            var number = 0
            guard parseDigit(into: &number)
                    && parseDigit(into: &number)
            else {
                // Don't restore self to initial state because we don't need it
                return nil
            }
            return number
        }
    }
}

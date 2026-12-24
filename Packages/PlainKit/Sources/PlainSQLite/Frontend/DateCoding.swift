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

/// How dates are written and read: valid proleptic Gregorian dates (years 1583...9999) use pure
/// integer civil-calendar arithmetic (Howard Hinnant's `days_from_civil` / `civil_from_days`),
/// falling back to GRDB's `DateFormatter` and UTC Gregorian `Calendar` for pre-1583 (Julian
/// cutover), out-of-range components, or half-millisecond rounding boundaries so every date
/// round-trips bit for bit as GRDB 7.12 did.
package enum DateCoding {
    /// `1583-01-01 00:00:00.000` UTC in milliseconds since 1970 (first full Gregorian year).
    private static let minGregorianMillis: Int64 = -12_212_553_600_000
    /// `9999-12-31 23:59:59.999` UTC in milliseconds since 1970 (last 4-digit year).
    private static let maxGregorianMillis: Int64 = 253_402_300_799_999
    /// Days between 1970-01-01 and Foundation's reference date 2001-01-01.
    private static let daysFrom1970To2001: Int64 = 11_323

    /// `DateFormatter` is thread-safe for `string(from:)`; it is never mutated after this.
    private static let storageDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    /// The calendar for stored dates (fallback for pre-1583 and out-of-range components).
    private static let utcCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    /// `yyyy-MM-dd HH:mm:ss.SSS`, UTC: the text a `Date` binds as.
    package static func storageString(from date: Date) -> String {
        let msFloat = date.timeIntervalSince1970 * 1000.0
        guard msFloat.isFinite,
              msFloat >= Double(minGregorianMillis) - 0.5,
              msFloat <= Double(maxGregorianMillis) + 0.5
        else {
            return storageDateFormatter.string(from: date)
        }
        let floored = msFloat.rounded(.down)
        let fraction = msFloat - floored
        // Converting `timeIntervalSinceReferenceDate` to milliseconds via `timeIntervalSince1970 * 1000`
        // can differ from ICU's `DateFormatter` (`UDate`) by up to a couple ULPs of `msFloat`, and
        // ICU applies its own half-millisecond tie-breaking. Falling back whenever `fraction` is
        // within `max(1e-4, 4 * ulp)` of 0.5 guarantees exact parity across 1583...9999 (including
        // adjacent IEEE-754 doubles around half-millisecond boundaries) while keeping stored dates
        // (exact integer milliseconds, `fraction` near 0) on the fast path 100% of the time.
        let tieBand = max(1e-4, 4.0 * msFloat.ulp)
        guard abs(fraction - 0.5) >= tieBand else {
            return storageDateFormatter.string(from: date)
        }
        let roundedMillis = Int64(floored) + (fraction >= 0.5 ? 1 : 0)
        guard roundedMillis >= minGregorianMillis, roundedMillis <= maxGregorianMillis else {
            return storageDateFormatter.string(from: date)
        }
        var wholeSeconds = roundedMillis / 1000
        var millis = roundedMillis % 1000
        if millis < 0 {
            millis += 1000
            wholeSeconds -= 1
        }
        var days = wholeSeconds / 86_400
        var secondOfDay = wholeSeconds % 86_400
        if secondOfDay < 0 {
            secondOfDay += 86_400
            days -= 1
        }
        let (year, month, day) = civilFromDays(days)
        let hour = Int(secondOfDay / 3600)
        let minute = Int((secondOfDay % 3600) / 60)
        let second = Int(secondOfDay % 60)
        let ms = Int(millis)
        return String(unsafeUninitializedCapacity: 23) { buf in
            let zero = UInt8(ascii: "0")
            buf[0] = zero + UInt8(year / 1000)
            buf[1] = zero + UInt8((year / 100) % 10)
            buf[2] = zero + UInt8((year / 10) % 10)
            buf[3] = zero + UInt8(year % 10)
            buf[4] = UInt8(ascii: "-")
            buf[5] = zero + UInt8(month / 10)
            buf[6] = zero + UInt8(month % 10)
            buf[7] = UInt8(ascii: "-")
            buf[8] = zero + UInt8(day / 10)
            buf[9] = zero + UInt8(day % 10)
            buf[10] = UInt8(ascii: " ")
            buf[11] = zero + UInt8(hour / 10)
            buf[12] = zero + UInt8(hour % 10)
            buf[13] = UInt8(ascii: ":")
            buf[14] = zero + UInt8(minute / 10)
            buf[15] = zero + UInt8(minute % 10)
            buf[16] = UInt8(ascii: ":")
            buf[17] = zero + UInt8(second / 10)
            buf[18] = zero + UInt8(second % 10)
            buf[19] = UInt8(ascii: ".")
            buf[20] = zero + UInt8(ms / 100)
            buf[21] = zero + UInt8((ms / 10) % 10)
            buf[22] = zero + UInt8(ms % 10)
            return 23
        }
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
        let year = components.year
        let month = components.month
        let day = components.day
        let hour = components.hour
        let minute = components.minute
        let second = components.second
        let nanosecond = components.nanosecond
        let tzOffset = components.timeZoneOffsetSeconds ?? 0
        if year >= 1583, year <= 9999,
           month >= 1, month <= 12,
           day >= 1, day <= daysInMonth(year: year, month: month),
           hour >= 0, hour <= 23,
           minute >= 0, minute <= 59,
           second >= 0, second <= 59,
           nanosecond >= 0, nanosecond <= 999_000_000,
           abs(tzOffset) <= 14 * 3600
        {
            let daysSinceRef = daysFromCivil(year: Int64(year), month: Int64(month), day: Int64(day)) - daysFrom1970To2001
            // Match Foundation's UTC Gregorian `Calendar.date(from:)` operation order so the
            // resulting `timeIntervalSinceReferenceDate` agrees bit for bit, including dates right
            // before 2001-01-01 (where `daysSinceRef * 86_400 + secondOfDay` cancels near zero)
            // and inputs carrying a timezone offset.
            let secondOfDay = Double(hour * 3600 + minute * 60 + second) + Double(nanosecond) / 1_000_000_000.0
            let interval = (Double(daysSinceRef * 86_400) + secondOfDay) - Double(tzOffset)
            return Date(timeIntervalSinceReferenceDate: interval)
        }
        guard let date = utcCalendar.date(from: components.dateComponents) else { return nil }
        return Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate)
    }

    /// Howard Hinnant's `civil_from_days` (days since 1970-01-01 -> proleptic Gregorian Y-M-D).
    private static func civilFromDays(_ days: Int64) -> (year: Int, month: Int, day: Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        var year = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        if month <= 2 { year += 1 }
        return (Int(year), Int(month), Int(day))
    }

    /// Howard Hinnant's `days_from_civil` (proleptic Gregorian Y-M-D -> days since 1970-01-01).
    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        default: 0
        }
    }
}

// inspired by: http://jordansmith.io/performant-date-parsing/
struct SQLiteDateParser {
    /// Parsed date fields as plain integers (zero heap allocations on the fast path).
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

        var year: Int = 0
        var month: Int = 0
        var day: Int = 0
        var hour: Int = 0
        var minute: Int = 0
        var second: Int = 0
        var nanosecond: Int = 0
        var timeZoneOffsetSeconds: Int?
        var format: Format = .YMD

        /// Constructs Foundation `DateComponents` only on the rare fallback path.
        var dateComponents: DateComponents {
            var components = DateComponents()
            if format.hasYMDComponents {
                components.year = year
                components.month = month
                components.day = day
            }
            switch format {
            case .YMD:
                break
            case .YMD_HM, .HM:
                components.hour = hour
                components.minute = minute
            case .YMD_HMS, .HMS:
                components.hour = hour
                components.minute = minute
                components.second = second
            case .YMD_HMSS, .HMSS:
                components.hour = hour
                components.minute = minute
                components.second = second
                components.nanosecond = nanosecond
            }
            if let offset = timeZoneOffsetSeconds {
                components.timeZone = TimeZone(secondsFromGMT: offset)
            }
            return components
        }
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
            var components = Components()
            var parser = Parser(cString: cString, length: length)
            guard let format = parseDatetimeFormat(parser: &parser, into: &components),
                  parser.length == 0
            else {
                return nil
            }
            components.format = format
            return components
        }

        // "HH-:..." -> time
        if cString[2] == UInt8(ascii: ":") {
            var components = Components()
            var parser = Parser(cString: cString, length: length)
            guard let format = parseTimeFormat(parser: &parser, into: &components),
                  parser.length == 0
            else {
                return nil
            }
            components.format = format
            return components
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
        into components: inout Components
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
        into components: inout Components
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
        into components: inout Components
    ) -> Bool {
        if parser.parse("Z") {
            components.timeZoneOffsetSeconds = 0
            return true
        }

        if parser.parse("+"),
           let hour = parser.parseNN(),
           parser.parse(":"),
           let minute = parser.parseNN()
        {
            components.timeZoneOffsetSeconds = hour * 3600 + minute * 60
            return true
        }

        if parser.parse("-"),
           let hour = parser.parseNN(),
           parser.parse(":"),
           let minute = parser.parseNN()
        {
            components.timeZoneOffsetSeconds = -(hour * 3600 + minute * 60)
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

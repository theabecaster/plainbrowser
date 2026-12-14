import Foundation
import PlainSQLite
import Testing

/// The copied GRDB date writer and parser (design section 6, "Dates" and "Parser").
@Suite struct DateCodingTests {
    func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0, ms: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second, nanosecond: ms * 1_000_000)
        return calendar.date(from: components)!
    }

    func parse(_ text: String) -> Date? { Date.fromDatabaseValue(.text(text)) }

    @Test func writesUTCMillisecondsRoundedByDateFormatter() {
        #expect(Date(timeIntervalSince1970: 1.0015).databaseValue == .text("1970-01-01 00:00:01.002"))
        #expect(Date(timeIntervalSince1970: 1.9996).databaseValue == .text("1970-01-01 00:00:02.000"))
        #expect(utc(2024, 3, 9, 13, 5, 7, ms: 42).databaseValue == .text("2024-03-09 13:05:07.042"))
    }

    @Test func readsBackTheCalendarResultNotTheNearestDouble() {
        let date = parse("1970-01-01 00:00:01.002")!
        #expect(date.timeIntervalSince1970 == 1.0019999742507935)
        // A date read, written and read again is the same Date (Sync's localWins relies on it).
        #expect(Date.fromDatabaseValue(date.databaseValue) == date)
    }

    @Test func acceptedFormats() {
        #expect(parse("2024-01-02") == utc(2024, 1, 2))
        #expect(parse("2024-01-02 03:04") == utc(2024, 1, 2, 3, 4))
        #expect(parse("2024-01-02T03:04:05") == utc(2024, 1, 2, 3, 4, 5))
        #expect(parse("2024-01-02 03:04:05.1") == utc(2024, 1, 2, 3, 4, 5, ms: 100))
        #expect(parse("2024-01-02 03:04:05.12") == utc(2024, 1, 2, 3, 4, 5, ms: 120))
        #expect(parse("2024-01-02 03:04:05.123") == utc(2024, 1, 2, 3, 4, 5, ms: 123))
    }

    @Test func fractionDigitsAfterTheThirdAreTruncated() {
        #expect(parse("2024-01-02 03:04:05.123999") == utc(2024, 1, 2, 3, 4, 5, ms: 123))
    }

    @Test func zonesOnlyAfterATime() {
        #expect(parse("2024-01-02 03:04Z") == utc(2024, 1, 2, 3, 4))
        #expect(parse("2024-01-02 03:04:05+01:00") == utc(2024, 1, 2, 2, 4, 5))
        #expect(parse("2024-01-02 03:04:05.5-02:30") == utc(2024, 1, 2, 5, 34, 5, ms: 500))
        #expect(parse("2024-01-02Z") == nil)
        // GRDB 7.12 accepts only ±HH:MM (SQLiteDateParser.swift, parseTimeZone).
        #expect(parse("2024-01-02 03:04:05+0100") == nil)
    }

    @Test func rejectsTimeOnlyAndGarbage() {
        #expect(parse("12:00") == nil)
        #expect(parse("12:00:01.5") == nil)
        #expect(parse("2024-1-02") == nil)
        #expect(parse("tomorrow") == nil)
        #expect(parse("") == nil)
    }

    @Test func numbersAreSecondsSince1970() {
        #expect(Date.fromDatabaseValue(.integer(86400)) == Date(timeIntervalSince1970: 86400))
        #expect(Date.fromDatabaseValue(.real(1.5)) == Date(timeIntervalSince1970: 1.5))
        // The strict path reads date text from a BLOB too (via String.fromDatabaseValue).
        #expect(Date.fromDatabaseValue(.blob(Data("2024-01-02".utf8))) == utc(2024, 1, 2))
    }

    @Test func fastPathMatchesStrictPath() async throws {
        let database = try TestDatabase(.memory)
        let samples = ["2024-01-02", "2024-01-02 03:04:05.678", "1999-12-31T23:59:59.999", "2024-01-02 03:04:05+01:00"]
        for text in samples {
            let (fast, strict) = try await database.writer.read { db in
                (try Date.fetchOne(db, sql: "SELECT ?", arguments: [text]),
                 try Row.fetchOne(db, sql: "SELECT ?", arguments: [text])![0] as Date)
            }
            #expect(fast == strict, "\(text)")
            #expect(fast == parse(text))
        }
        // Fast path: BLOB gives nil, so the fetch throws; numbers are seconds.
        await #expect(throws: DatabaseError.self) {
            try await database.writer.read { db in try Date.fetchOne(db, sql: "SELECT CAST('2024-01-02' AS BLOB)") }
        }
        #expect(try await database.writer.read { db in try Date.fetchOne(db, sql: "SELECT 60") } == Date(timeIntervalSince1970: 60))
    }

    @Test func sampledMillisecondsRoundTripBitForBit() {
        // Every written date reads back to one Date, and that Date writes the same text.
        var seconds = 0.0
        while seconds < 4_102_444_800 { // 1970 to 2100
            let text = Date(timeIntervalSince1970: seconds + 0.123).databaseValue
            let back = Date.fromDatabaseValue(text)!
            #expect(back.databaseValue == text)
            #expect(Date.fromDatabaseValue(back.databaseValue)!.timeIntervalSinceReferenceDate.bitPattern
                == back.timeIntervalSinceReferenceDate.bitPattern)
            seconds += 7_919_993.7
        }
    }

    /// A valid date followed by a NUL is not a date, on every path and storage class (C1).
    @Test func aValidDatePrefixFollowedByNULIsNotADate() async throws {
        #expect(parse("2024-01-02\u{0}junk") == nil)
        #expect(parse("2024-01-02 03:04:05\u{0}") == nil)
        #expect(Date.fromDatabaseValue(.blob(Data("2024-01-02\u{0}junk".utf8))) == nil)

        struct Stamp: StoredRecord {
            static var table: RecordTable { RecordTable(name: "p", columns: ["v"], primaryKey: ["v"], updateColumns: []) }
            var v: Date
            init(row: Row) throws { v = try row.decode(Date.self, at: 0) }
            func encode(into values: inout ContiguousArray<DatabaseValue>) { values.append(v.databaseValue) }
        }
        let database = try TestDatabase(.memory)
        try database.writer.bootstrapWrite { db in try db.execute(sql: "CREATE TABLE p (v)") }
        for literal in ["'2024-01-02' || char(0) || 'junk'", "CAST('2024-01-02' || char(0) || 'junk' AS BLOB)",
                        "'2024-01-02 03:04:05' || char(0)"] {
            let outcomes = try await database.writer.write { db in
                try db.execute(sql: "DELETE FROM p")
                try db.execute(sql: "INSERT INTO p (rowid, v) VALUES (1, \(literal))")
                let sql = "SELECT v FROM p"
                func fails(_ body: () throws -> Date?) -> Bool { (try? body()) == nil }
                return [
                    fails { try Date.fetchOne(db, sql: sql) },
                    fails { try Date.fetchAll(db, sql: sql).first },
                    fails { try Row.fetchOne(db, sql: sql)!.decodeIfPresent(Date.self, at: 0) },
                    fails {
                        let cursor = try Row.fetchCursor(db, sql: sql)
                        return try cursor.next()!.decodeIfPresent(Date.self, at: 0)
                    },
                    fails { try Stamp.fetchOne(db, sql: sql)?.v },
                ]
            }
            #expect(outcomes == [true, true, true, true, true], "\(literal)")
        }
    }

    @Test func fastPathMatchesDateFormatterAndCalendarAcrossBoundaries() {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        let samples: [Date] = [
            // Pre-1583 Julian cutover fallback
            Date(timeIntervalSince1970: -62_135_596_800 + 86_400),
            Date(timeIntervalSince1970: -12_219_292_800), // 1582-10-15
            // First and last fast-path years, leap days, pre-1970 negative timestamps, rollover
            utc(1583, 1, 1, 0, 0, 0, ms: 0),
            utc(1900, 2, 28, 23, 59, 59, ms: 999),
            utc(1969, 12, 31, 23, 59, 59, ms: 999),
            Date(timeIntervalSince1970: -0.0001),
            Date(timeIntervalSince1970: -0.0009),
            Date(timeIntervalSince1970: -1.0005),
            Date(timeIntervalSince1970: 1.9999),
            utc(2000, 2, 29, 12, 34, 56, ms: 789),
            utc(2001, 1, 1, 0, 0, 0, ms: 0),
            utc(2024, 2, 29, 23, 59, 59, ms: 999),
            utc(2100, 3, 1, 0, 0, 0, ms: 1),
            utc(9999, 12, 31, 23, 59, 59, ms: 999),
            Date(timeIntervalSince1970: 253_402_300_799.9996), // rolls into year 10000
        ]
        for date in samples {
            let expected = formatter.string(from: date)
            #expect(date.databaseValue == .text(expected), "\(expected)")
            if expected.count == 23 {
                let reparsed = parse(expected)
                #expect(reparsed != nil, "\(expected)")
                #expect(reparsed?.databaseValue == .text(expected), "\(expected)")
            }
        }
        // Out-of-range components and pre-1583 text still fall back to Calendar identically.
        for text in ["0001-01-01 00:00:00.000", "1582-10-04 12:00:00.000", "2024-02-30", "2024-13-01", "2024-01-02 25:00"] {
            #expect(parse(text) != nil, "\(text)")
        }
    }

    @Test func fastPathMatchesCalendarBitForBitAndFormatterAcrossAdjacentHalfMilliseconds() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        // Direct bit-for-bit comparison of `timeIntervalSinceReferenceDate.bitPattern` against
        // UTC Gregorian Calendar across boundary years, negative timestamps, dates right around
        // 2001-01-01 (reference date zero), leap days, and timezone offsets.
        let componentCases: [(text: String, components: DateComponents)] = [
            ("1583-01-01 00:00:00.000", DateComponents(year: 1583, month: 1, day: 1, hour: 0, minute: 0, second: 0, nanosecond: 0)),
            ("1583-01-01 00:00:00.123", DateComponents(year: 1583, month: 1, day: 1, hour: 0, minute: 0, second: 0, nanosecond: 123_000_000)),
            ("1900-02-28 23:59:59.500", DateComponents(year: 1900, month: 2, day: 28, hour: 23, minute: 59, second: 59, nanosecond: 500_000_000)),
            ("1969-12-31 23:59:59.999", DateComponents(year: 1969, month: 12, day: 31, hour: 23, minute: 59, second: 59, nanosecond: 999_000_000)),
            ("1970-01-01 00:00:00.000", DateComponents(year: 1970, month: 1, day: 1, hour: 0, minute: 0, second: 0, nanosecond: 0)),
            ("1970-01-01 00:00:01.002", DateComponents(year: 1970, month: 1, day: 1, hour: 0, minute: 0, second: 1, nanosecond: 2_000_000)),
            ("2000-12-31 00:00:00.001", DateComponents(year: 2000, month: 12, day: 31, hour: 0, minute: 0, second: 0, nanosecond: 1_000_000)),
            ("2000-12-31 23:59:59.500", DateComponents(year: 2000, month: 12, day: 31, hour: 23, minute: 59, second: 59, nanosecond: 500_000_000)),
            ("2000-12-31 23:59:59.999", DateComponents(year: 2000, month: 12, day: 31, hour: 23, minute: 59, second: 59, nanosecond: 999_000_000)),
            ("2001-01-01 00:00:00.000", DateComponents(year: 2001, month: 1, day: 1, hour: 0, minute: 0, second: 0, nanosecond: 0)),
            ("2001-01-01 00:00:00.001", DateComponents(year: 2001, month: 1, day: 1, hour: 0, minute: 0, second: 0, nanosecond: 1_000_000)),
            ("2001-01-01 23:59:59.999", DateComponents(year: 2001, month: 1, day: 1, hour: 23, minute: 59, second: 59, nanosecond: 999_000_000)),
            ("2001-01-01 01:00:00.001+01:00", DateComponents(timeZone: TimeZone(secondsFromGMT: 3600), year: 2001, month: 1, day: 1, hour: 1, minute: 0, second: 0, nanosecond: 1_000_000)),
            ("2000-12-31 23:00:00.001-01:00", DateComponents(timeZone: TimeZone(secondsFromGMT: -3600), year: 2000, month: 12, day: 31, hour: 23, minute: 0, second: 0, nanosecond: 1_000_000)),
            ("2024-02-29 23:59:59.999", DateComponents(year: 2024, month: 2, day: 29, hour: 23, minute: 59, second: 59, nanosecond: 999_000_000)),
            ("2026-12-14 18:00:36.777+05:30", DateComponents(timeZone: TimeZone(secondsFromGMT: 19_800), year: 2026, month: 12, day: 14, hour: 18, minute: 0, second: 36, nanosecond: 777_000_000)),
            ("9999-12-31 23:59:59.999", DateComponents(year: 9999, month: 12, day: 31, hour: 23, minute: 59, second: 59, nanosecond: 999_000_000)),
        ]
        for (text, components) in componentCases {
            let expected = calendar.date(from: components)!
            let actual = parse(text)!
            #expect(
                actual.timeIntervalSinceReferenceDate.bitPattern == expected.timeIntervalSinceReferenceDate.bitPattern,
                "\(text): actual \(actual.timeIntervalSinceReferenceDate) != expected \(expected.timeIntervalSinceReferenceDate)"
            )
        }

        // Adjacent IEEE-754 doubles around half-millisecond boundaries across negative, near-1970,
        // near-2001, current, and distant-future dates must match DateFormatter exactly. Step
        // through `timeIntervalSinceReferenceDate` directly so dates around 1970 stay distinct.
        let halfMillisBases: [Date] = [
            Date(timeIntervalSince1970: -12_212_553_599.9995), // 1583
            Date(timeIntervalSince1970: -1.0005),
            Date(timeIntervalSince1970: -0.0005),
            Date(timeIntervalSince1970: 0.0005),
            Date(timeIntervalSince1970: 1.0015), // around 1970
            Date(timeIntervalSinceReferenceDate: -0.0005),
            Date(timeIntervalSinceReferenceDate: 0.0005), // around 2001
            Date(timeIntervalSince1970: 1_767_225_600.0005),
            Date(timeIntervalSince1970: 1_797_271_236.5005), // 2026
            Date(timeIntervalSince1970: 253_402_300_799.9985), // 9999
        ]
        for base in halfMillisBases {
            var ref = base.timeIntervalSinceReferenceDate
            for _ in 0..<8 { ref = ref.nextDown }
            var previousBits: UInt64?
            for _ in 0...16 {
                let date = Date(timeIntervalSinceReferenceDate: ref)
                #expect(date.timeIntervalSinceReferenceDate.bitPattern != previousBits)
                previousBits = date.timeIntervalSinceReferenceDate.bitPattern
                #expect(date.databaseValue == .text(formatter.string(from: date)), "\(ref)")
                ref = ref.nextUp
            }
        }
    }
}

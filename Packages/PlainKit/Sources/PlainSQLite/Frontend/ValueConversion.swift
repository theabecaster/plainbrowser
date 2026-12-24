// The conversions follow GRDB.swift 7.12 (`GRDB/Core/Support/StandardLibrary/StandardLibrary.swift`,
// `GRDB/Core/Support/Foundation/{Data,Date,UUID,URL}.swift`) rule for rule. Portions are adapted
// from it under the MIT license; the full notice is in StatementArguments.swift.

import Foundation
import SQLite3

/// A Swift value stored in one SQLite value.
///
/// `fromDatabaseValue` is the **strict path**: it reads an owned value (a copied `Row`, a function
/// argument) and converts only between storage classes GRDB converts (section 6 of the design).
package protocol DatabaseValueConvertible: Sendable {
    var databaseValue: DatabaseValue { get }
    static func fromDatabaseValue(_ value: DatabaseValue) -> Self?
}

/// The **fast path**: decodes straight from a statement positioned on a row, through
/// `sqlite3_column_*`, so SQLite's own conversions apply (an INTEGER read as `String` gives its
/// text). Callers check for NULL first; nil means the non-NULL value does not convert.
package protocol StatementColumnDecodable {
    init?(sqliteStatement: OpaquePointer, index: Int32)
}

// MARK: - DatabaseValue

extension DatabaseValue: DatabaseValueConvertible {
    package var databaseValue: DatabaseValue { self }
    package static func fromDatabaseValue(_ value: DatabaseValue) -> DatabaseValue? { value }
}

// MARK: - Integers

extension Int64: DatabaseValueConvertible, StatementColumnDecodable {
    package var databaseValue: DatabaseValue { .integer(self) }

    /// INTEGER; REAL in range, rounded toward zero (GRDB: `StandardLibrary.swift:293-305`).
    package static func fromDatabaseValue(_ value: DatabaseValue) -> Int64? {
        switch value {
        case .integer(let int64):
            return int64
        case .real(let double):
            guard double >= Double(Int64.min), double < Double(Int64.max) else { return nil }
            return Int64(double)
        default:
            return nil
        }
    }

    @inline(__always)
    package init(sqliteStatement: OpaquePointer, index: Int32) {
        self = sqlite3_column_int64(sqliteStatement, index)
    }
}

extension Int: DatabaseValueConvertible, StatementColumnDecodable {
    package var databaseValue: DatabaseValue { .integer(Int64(self)) }

    package static func fromDatabaseValue(_ value: DatabaseValue) -> Int? {
        Int64.fromDatabaseValue(value).flatMap { Int(exactly: $0) }
    }

    @inline(__always)
    package init?(sqliteStatement: OpaquePointer, index: Int32) {
        guard let value = Int(exactly: sqlite3_column_int64(sqliteStatement, index)) else { return nil }
        self = value
    }
}

// MARK: - Double, Bool

extension Double: DatabaseValueConvertible, StatementColumnDecodable {
    /// NaN binds as NULL: SQLite stores a bound NaN as NULL.
    package var databaseValue: DatabaseValue { .real(self) }

    package static func fromDatabaseValue(_ value: DatabaseValue) -> Double? {
        switch value {
        case .integer(let int64): Double(int64)
        case .real(let double): double
        default: nil
        }
    }

    @inline(__always)
    package init(sqliteStatement: OpaquePointer, index: Int32) {
        self = sqlite3_column_double(sqliteStatement, index)
    }
}

extension Bool: DatabaseValueConvertible, StatementColumnDecodable {
    package var databaseValue: DatabaseValue { .integer(self ? 1 : 0) }

    /// INTEGER or REAL only (`!= 0`); TEXT and BLOB give nil (GRDB: `StandardLibrary.swift:97-103`).
    package static func fromDatabaseValue(_ value: DatabaseValue) -> Bool? {
        switch value {
        case .integer(let int64): int64 != 0
        case .real(let double): double != 0
        default: nil
        }
    }

    /// SQLite's integer conversion: text `'1'` is true, `'abc'` and real `0.5` are false.
    @inline(__always)
    package init(sqliteStatement: OpaquePointer, index: Int32) {
        self = sqlite3_column_int64(sqliteStatement, index) != 0
    }
}

// MARK: - String, Data

extension String: DatabaseValueConvertible, StatementColumnDecodable {
    package var databaseValue: DatabaseValue { .text(self) }

    /// TEXT; BLOB as UTF-8 (nil when invalid); INTEGER and REAL give nil.
    package static func fromDatabaseValue(_ value: DatabaseValue) -> String? {
        switch value {
        case .text(let string): string
        case .blob(let data): String(data: data, encoding: .utf8)
        default: nil
        }
    }

    /// `sqlite3_column_text` by `sqlite3_column_bytes`, so embedded NULs survive. SQLite converts
    /// any storage class to text.
    @inline(__always)
    package init(sqliteStatement: OpaquePointer, index: Int32) {
        let text = sqlite3_column_text(sqliteStatement, index)
        let count = Int(sqlite3_column_bytes(sqliteStatement, index))
        self = String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)
    }
}

extension Data: DatabaseValueConvertible, StatementColumnDecodable {
    /// Empty `Data` binds a zero-length BLOB (`typeof` = `blob`), never NULL.
    package var databaseValue: DatabaseValue { .blob(self) }

    /// BLOB; TEXT as its UTF-8 bytes.
    package static func fromDatabaseValue(_ value: DatabaseValue) -> Data? {
        switch value {
        case .blob(let data): data
        case .text(let string): Data(string.utf8)
        default: nil
        }
    }

    @inline(__always)
    package init(sqliteStatement: OpaquePointer, index: Int32) {
        if let bytes = sqlite3_column_blob(sqliteStatement, index) {
            self.init(bytes: bytes, count: Int(sqlite3_column_bytes(sqliteStatement, index)))
        } else {
            self.init()
        }
    }
}

// MARK: - Date

extension Date: DatabaseValueConvertible, StatementColumnDecodable {
    /// TEXT `yyyy-MM-dd HH:mm:ss.SSS` in UTC, rounded to the millisecond by `DateFormatter`.
    package var databaseValue: DatabaseValue { .text(DateCoding.storageString(from: self)) }

    /// Date text first (TEXT, or a BLOB holding UTF-8 text), then INTEGER or REAL as seconds since
    /// 1970 (GRDB: `Date.swift`, `fromDatabaseValue`).
    package static func fromDatabaseValue(_ value: DatabaseValue) -> Date? {
        if let string = String.fromDatabaseValue(value), let date = DateCoding.date(fromStorageText: string) {
            return date
        }
        if let seconds = Double.fromDatabaseValue(value) {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    /// INTEGER or REAL: seconds since 1970; TEXT: the date parser; BLOB: nil.
    @inline(__always)
    package init?(sqliteStatement: OpaquePointer, index: Int32) {
        switch sqlite3_column_type(sqliteStatement, index) {
        case SQLITE_INTEGER, SQLITE_FLOAT:
            self.init(timeIntervalSince1970: sqlite3_column_double(sqliteStatement, index))
        case SQLITE_TEXT:
            guard let text = sqlite3_column_text(sqliteStatement, index) else { return nil }
            let length = Int(sqlite3_column_bytes(sqliteStatement, index))
            let parsed = text.withMemoryRebound(to: CChar.self, capacity: length + 1) {
                SQLiteDateParser().components(cString: $0, length: length)
            }
            guard let parsed, let date = DateCoding.date(from: parsed) else { return nil }
            self = date
        default:
            return nil
        }
    }
}

// MARK: - UUID, URL

extension UUID: DatabaseValueConvertible, StatementColumnDecodable {
    /// A 16-byte BLOB, as GRDB 7.12 binds a raw `UUID` (S0's `values.json`). Plain's tables store
    /// UUIDs as uppercase text: records and call sites bind `uuidString` explicitly.
    package var databaseValue: DatabaseValue {
        .blob(withUnsafeBytes(of: uuid) { Data($0) })
    }

    /// TEXT in any case, or a 16-byte BLOB.
    package static func fromDatabaseValue(_ value: DatabaseValue) -> UUID? {
        switch value {
        case .text(let string):
            return UUID(uuidString: string)
        case .blob(let data) where data.count == 16:
            return data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        default:
            return nil
        }
    }

    @inline(__always)
    package init?(sqliteStatement: OpaquePointer, index: Int32) {
        switch sqlite3_column_type(sqliteStatement, index) {
        case SQLITE_TEXT:
            guard let uuid = UUID(uuidString: String(sqliteStatement: sqliteStatement, index: index)) else { return nil }
            self = uuid
        case SQLITE_BLOB:
            guard sqlite3_column_bytes(sqliteStatement, index) == 16,
                  let blob = sqlite3_column_blob(sqliteStatement, index)
            else { return nil }
            self.init(uuid: blob.loadUnaligned(as: uuid_t.self))
        default:
            return nil
        }
    }
}

/// `URL` has no fast path, as in GRDB: it always decodes through `String.fromDatabaseValue`, so an
/// INTEGER column never reads as a URL.
extension URL: DatabaseValueConvertible {
    package var databaseValue: DatabaseValue { .text(absoluteString) }

    package static func fromDatabaseValue(_ value: DatabaseValue) -> URL? {
        String.fromDatabaseValue(value).flatMap { URL(string: $0) }
    }
}

// MARK: - Optional, RawRepresentable

/// `nil` is NULL. Optional is never `StatementColumnDecodable`: the optional `Row` subscripts and
/// `decodeIfPresent` handle NULL before decoding.
extension Optional: DatabaseValueConvertible where Wrapped: DatabaseValueConvertible {
    package var databaseValue: DatabaseValue { self?.databaseValue ?? .null }

    package static func fromDatabaseValue(_ value: DatabaseValue) -> Wrapped?? {
        if value.isNull { return .some(nil) }
        return Wrapped.fromDatabaseValue(value).map { .some($0) }
    }
}

extension DatabaseValueConvertible where Self: RawRepresentable, RawValue: DatabaseValueConvertible {
    package var databaseValue: DatabaseValue { rawValue.databaseValue }

    package static func fromDatabaseValue(_ value: DatabaseValue) -> Self? {
        RawValue.fromDatabaseValue(value).flatMap { Self(rawValue: $0) }
    }
}

extension StatementColumnDecodable where Self: RawRepresentable, RawValue: StatementColumnDecodable {
    @inline(__always)
    package init?(sqliteStatement: OpaquePointer, index: Int32) {
        guard let raw = RawValue(sqliteStatement: sqliteStatement, index: index) else { return nil }
        self.init(rawValue: raw)
    }
}

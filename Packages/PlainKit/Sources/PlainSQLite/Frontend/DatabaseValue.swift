import Foundation
import SQLite3

/// One SQLite value, in one of SQLite's five storage classes.
///
/// TEXT keeps every byte, NULs included, and REAL keeps every bit: this is the value Plain binds
/// and the value the binding tap records (`BindingTap`).
package enum DatabaseValue: Hashable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    package var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

extension DatabaseValue {
    /// Reads column `index` of a statement positioned on a row, with no conversion: the storage
    /// class SQLite reports decides the case. TEXT is read by byte count, so NULs survive; an empty
    /// BLOB (SQLite returns a NULL pointer) reads as empty `Data`.
    package init(sqliteStatement: OpaquePointer, index: Int32) {
        switch sqlite3_column_type(sqliteStatement, index) {
        case SQLITE_INTEGER:
            self = .integer(sqlite3_column_int64(sqliteStatement, index))
        case SQLITE_FLOAT:
            self = .real(sqlite3_column_double(sqliteStatement, index))
        case SQLITE_TEXT:
            self = .text(String(sqliteStatement: sqliteStatement, index: index))
        case SQLITE_BLOB:
            self = .blob(Data(sqliteStatement: sqliteStatement, index: index))
        default:
            self = .null
        }
    }
}

extension DatabaseValue: CustomStringConvertible {
    package var description: String {
        switch self {
        case .null: "NULL"
        case .integer(let value): String(value)
        case .real(let value): String(value)
        case .text(let value): String(reflecting: value)
        case .blob(let data): "Data(\(data.count) bytes)"
        }
    }
}

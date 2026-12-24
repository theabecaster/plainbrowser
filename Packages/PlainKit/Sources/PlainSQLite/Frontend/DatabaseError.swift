import Foundation
import SQLite3

/// An SQLite error, or a PlainSQLite misuse reported with an SQLite result code.
///
/// The description has GRDB 7.12's shape (`SQLite error <code>: <message> - while executing
/// `<sql>``), so logs and test messages read the same after the port.
package struct DatabaseError: Error, CustomStringConvertible, Sendable {
    /// The primary result code (`extendedResultCode & 0xFF`).
    package var resultCode: Int32
    package var extendedResultCode: Int32
    package var message: String?
    package var sql: String?

    /// `SQLITE_ERROR` with a message: what a test's failing `DatabaseFunction` throws.
    package init(message: String) {
        self.init(resultCode: SQLITE_ERROR, message: message)
    }

    /// `resultCode` may be an extended code; the primary code is derived from it, as GRDB does.
    package init(resultCode: Int32, message: String? = nil, sql: String? = nil) {
        extendedResultCode = resultCode
        self.resultCode = resultCode & 0xFF
        self.message = message ?? String(cString: sqlite3_errstr(resultCode))
        self.sql = sql
    }

    package var description: String {
        var description = "SQLite error \(resultCode)"
        if let message { description += ": \(message)" }
        if let sql { description += " - while executing `\(sql.trimmingCharacters(in: .whitespacesAndNewlines))`" }
        return description
    }

    /// A non-NULL value that does not convert, or NULL where a value is required.
    static func decoding(_ type: Any.Type, from value: DatabaseValue, column: Int, sql: String?) -> DatabaseError {
        DatabaseError(
            resultCode: SQLITE_MISMATCH,
            message: "could not decode \(type) from database value \(value) at column \(column)",
            sql: sql
        )
    }
}

/// Bridged to `NSError` as the "SQLite" domain with the extended result code, so diagnostics can
/// report what failed (`WriteFailures`) without the message or the statement's text.
extension DatabaseError: CustomNSError {
    package static var errorDomain: String { "SQLite" }
    package var errorCode: Int { Int(extendedResultCode) }
    package var errorUserInfo: [String: Any] { [:] }
}

/// `update` changed no row: the record's primary key is not in its table.
package struct RecordNotFound: Error, CustomStringConvertible, Sendable {
    package var table: String
    package var key: [DatabaseValue]

    package init(table: String, key: [DatabaseValue]) {
        self.table = table
        self.key = key
    }

    package var description: String { "Record not found in table \(table), key \(key)" }
}

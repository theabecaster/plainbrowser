import Foundation
import PlainSQLite
import SQLite3
@testable import Storage
import Synchronization

struct RawStatement: Sendable {
    var sql: String
    var expanded: String
    var parameterNames: [String?]
    var readonly: Bool
    /// SQLite traced a statement inside another one (a trigger program's `-- TRIGGER name` and its
    /// statements, or a virtual table's own SQL), as `-- <text>` that is not the statement's own
    /// SQL. A top-level statement whose SQL starts with a comment is not nested.
    var nested = false
    /// The exact bindings `PlainSQLite`'s tap recorded; nil when it did not see the execution
    /// (trigger programs, the engine's own statements).
    var typed: [TypedValue]? = nil
}

/// Read with the C API: type, and exact bytes or bits.
enum RawCell: Sendable, Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text([UInt8])
    case blob([UInt8])
}

enum HarnessBackend {
    final class TraceBox: Sendable {
        let handler: @Sendable (RawStatement) -> Void
        init(_ handler: @escaping @Sendable (RawStatement) -> Void) { self.handler = handler }
    }

    /// A raw `sqlite3_trace_v2` (`SQLITE_TRACE_STMT`). Returns a token to pass to `detachTrace`.
    static func attachTrace(
        to writer: any DatabaseWriter, _ handler: @escaping @Sendable (RawStatement) -> Void
    ) throws -> Unmanaged<TraceBox> {
        try writer.bootstrapWrite { db in attachTrace(connection: db.sqliteConnection, handler) }
    }

    static func detachTrace(from writer: any DatabaseWriter, _ token: Unmanaged<TraceBox>) throws {
        try writer.bootstrapWrite { db in detachTrace(connection: db.sqliteConnection) }
        token.release()
    }

    /// Run it where nothing else uses the connection.
    static func attachTrace(
        connection: OpaquePointer, _ handler: @escaping @Sendable (RawStatement) -> Void
    ) -> Unmanaged<TraceBox> {
        let box = Unmanaged.passRetained(TraceBox(handler))
        TypedTap.register(connection: connection)
        _ = sqlite3_trace_v2(connection, UInt32(SQLITE_TRACE_STMT), { _, context, p, x in
            guard let context, let p else { return 0 }
            let box = Unmanaged<TraceBox>.fromOpaque(context).takeUnretainedValue()
            let statement = OpaquePointer(p)
            let marker = x.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
            let sql = sqlite3_sql(statement).map { String(cString: $0) } ?? ""
            if marker.hasPrefix("--"), marker != sql {
                box.handler(RawStatement(sql: marker, expanded: "", parameterNames: [], readonly: false, nested: true))
                return 0
            }
            var expanded = ""
            if let text = sqlite3_expanded_sql(statement) {
                expanded = String(decoding: UnsafeBufferPointer(start: UnsafeRawPointer(text).assumingMemoryBound(to: UInt8.self), count: strlen(text)), as: UTF8.self)
                sqlite3_free(text)
            }
            let count = sqlite3_bind_parameter_count(statement)
            let names: [String?] = count == 0 ? [] : (1 ... count).map { index in
                sqlite3_bind_parameter_name(statement, index).map { String(cString: $0) }
            }
            box.handler(RawStatement(
                sql: sql, expanded: expanded, parameterNames: names, readonly: sqlite3_stmt_readonly(statement) != 0,
                typed: TypedTap.take(statement: statement, sql: sql)))
            return 0
        }, box.toOpaque())
        return box
    }

    /// The caller releases the token.
    static func detachTrace(connection: OpaquePointer) {
        _ = sqlite3_trace_v2(connection, 0, nil, nil)
        TypedTap.unregister(connection: connection)
    }

    /// Every cell's storage class and exact value (`sqlite3_column_bytes`, so NULs survive). Column
    /// names come first.
    static func rawRows(_ db: Database, sql: String) throws -> (columns: [String], rows: [[RawCell]]) {
        try rawRows(connection: db.sqliteConnection, sql: sql)
    }

    static func rawRows(connection: OpaquePointer, sql: String) throws -> (columns: [String], rows: [[RawCell]]) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw SQLLexerError(description: "prepare failed: \(sql)")
        }
        defer { sqlite3_finalize(statement) }
        let count = sqlite3_column_count(statement)
        let columns = (0 ..< count).map { String(cString: sqlite3_column_name(statement, $0)) }
        var rows: [[RawCell]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw SQLLexerError(description: "step failed \(code): \(sql)") }
            rows.append((0 ..< count).map { index in
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, index))
                case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, index))
                case SQLITE_TEXT:
                    let bytes = Int(sqlite3_column_bytes(statement, index))
                    guard let pointer = sqlite3_column_text(statement, index) else { return .text([]) }
                    return .text(Array(UnsafeBufferPointer(start: pointer, count: bytes)))
                case SQLITE_BLOB:
                    let pointer = sqlite3_column_blob(statement, index)
                    let bytes = Int(sqlite3_column_bytes(statement, index))
                    guard let pointer, bytes > 0 else { return .blob([]) }
                    return .blob(Array(UnsafeRawBufferPointer(start: pointer, count: bytes)))
                default: return .null
                }
            })
        }
        return (columns, rows)
    }
}

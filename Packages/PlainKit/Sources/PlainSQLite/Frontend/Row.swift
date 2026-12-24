import Foundation
import SQLite3

/// Column names shared by every owned row of one fetch. Lookup by name is case-insensitive and the
/// first match wins, as in GRDB.
final class RowLayout {
    let names: [String]
    private let index: [String: Int]

    init(names: [String]) {
        self.names = names
        var index: [String: Int] = [:]
        index.reserveCapacity(names.count)
        for (position, name) in names.enumerated() where index[name.lowercased()] == nil {
            index[name.lowercased()] = position
        }
        self.index = index
    }

    convenience init(statement: Statement) {
        self.init(names: (0..<statement.columnCount).map { statement.columnName($0) })
    }

    func index(of name: String) -> Int? { index[name.lowercased()] }
}

/// One result row.
///
/// - A **borrowed** row reads the statement it came from, through the fast path. It is valid only
///   until its cursor steps again or ends; debug builds trap on a later use (`rowGeneration`).
/// - An **owned** row holds its values and reads them through the strict path, as GRDB's copied
///   rows do. `Row.fetchOne`, `Row.fetchAll` and `copy()` return owned rows.
///
/// Subscripts trap where GRDB's do: on a value that does not convert, on NULL through a
/// non-optional subscript, and on a missing column through a non-optional name subscript. `decode`
/// and `decodeIfPresent` throw instead; records decode with them.
package struct Row {
    /// Trivial on purpose: matching `.borrowed` on every decode then costs no retain (a retain per
    /// value showed in a 10k-row decode). `Row.owner` keeps the statement alive.
    struct Borrowed {
        /// Unmanaged and the raw handle: loading an `unowned` reference retains it, once per
        /// decoded value.
        let unmanagedStatement: Unmanaged<Statement>
        let handle: OpaquePointer
        /// Read once per row, not once per decoded value (the bounds check).
        let columnCount: Int32
        let generation: UInt32

        var statement: Statement { unmanagedStatement.takeUnretainedValue() }

        @inline(__always)
        var sqliteStatement: OpaquePointer {
            #if DEBUG
            unmanagedStatement._withUnsafeGuaranteedRef { statement in
                assert(statement.rowGeneration == generation, "Row used after its cursor moved on (\(statement.sql))")
            }
            #endif
            return handle
        }
    }

    enum Storage {
        case borrowed(Borrowed)
        case owned(RowLayout, ContiguousArray<DatabaseValue>)
    }

    let storage: Storage
    /// A borrowed row keeps its cursor alive (or its statement, when it has no cursor), so the
    /// optimizer releasing a cursor after its last use cannot reset or free the statement under
    /// the row. Staleness is still caught by the generation check. Nil for owned rows. Every
    /// borrowed access runs inside `withExtendedLifetime(owner)`: the unmanaged statement and raw
    /// handle alone do not keep it alive.
    let owner: AnyObject?

    init(borrowing statement: Statement, cursor: RowCursor? = nil, columnCount: Int32? = nil) {
        storage = .borrowed(Borrowed(
            unmanagedStatement: .passUnretained(statement), handle: statement.sqliteStatement,
            columnCount: columnCount ?? statement.columnCount, generation: statement.rowGeneration
        ))
        owner = cursor ?? statement
    }

    /// Copies the current row of `statement` with a layout shared across the fetch.
    init(copying statement: Statement, layout: RowLayout) {
        let sqliteStatement = statement.sqliteStatement
        var values = ContiguousArray<DatabaseValue>()
        values.reserveCapacity(layout.names.count)
        for index in 0..<Int32(layout.names.count) {
            values.append(DatabaseValue(sqliteStatement: sqliteStatement, index: index))
        }
        storage = .owned(layout, values)
        owner = nil
    }

    /// An owned row from names and values, for tests and callers that build rows by hand.
    package init(columns: [(String, DatabaseValue)]) {
        storage = .owned(RowLayout(names: columns.map(\.0)), ContiguousArray(columns.map(\.1)))
        owner = nil
    }

    package var count: Int {
        switch storage {
        case .borrowed(let borrowed): Int(borrowed.columnCount)
        case .owned(let layout, _): layout.names.count
        }
    }

    package var columnNames: [String] {
        switch storage {
        case .borrowed(let borrowed):
            withExtendedLifetime(owner) {
                (0..<borrowed.statement.columnCount).map { borrowed.statement.columnName($0) }
            }
        case .owned(let layout, _): layout.names
        }
    }

    /// An owned copy, valid after the cursor moves on.
    package func copy() -> Row {
        switch storage {
        case .borrowed(let borrowed):
            return withExtendedLifetime(owner) {
                _ = borrowed.sqliteStatement // generation check
                return Row(copying: borrowed.statement, layout: RowLayout(statement: borrowed.statement))
            }
        case .owned:
            return self
        }
    }

    /// The raw value at `index`, with no conversion.
    package func databaseValue(at index: Int) -> DatabaseValue {
        precondition(index >= 0 && index < count, "row index out of range: \(index)")
        switch storage {
        case .borrowed(let borrowed):
            return withExtendedLifetime(owner) {
                DatabaseValue(sqliteStatement: borrowed.sqliteStatement, index: Int32(index))
            }
        case .owned(_, let values):
            return values[index]
        }
    }

    /// The index of the first column named `name`, case-insensitively.
    package func index(forColumn name: String) -> Int? {
        switch storage {
        case .borrowed(let borrowed):
            return withExtendedLifetime(owner) {
                let statement = borrowed.statement
                let lowercased = name.lowercased()
                for index in 0..<statement.columnCount where statement.columnName(index).lowercased() == lowercased {
                    return Int(index)
                }
                return nil
            }
        case .owned(let layout, _):
            return layout.index(of: name)
        }
    }

    private var sql: String? {
        if case .borrowed(let borrowed) = storage { return withExtendedLifetime(owner) { borrowed.statement.sql } }
        return nil
    }
}

@available(*, unavailable)
extension Row: Sendable {}

// MARK: - Decoding cores

extension Row {
    enum Decoded<T> {
        case value(T)
        case null
        case mismatch(DatabaseValue)
    }

    /// The strict path (GRDB's `fromDatabaseValue`), for owned rows and for types with no fast path.
    @inline(__always)
    func strict<T: DatabaseValueConvertible>(_: T.Type, at index: Int) -> Decoded<T> {
        let value = databaseValue(at: index)
        if let decoded = T.fromDatabaseValue(value) { return .value(decoded) }
        return value.isNull ? .null : .mismatch(value)
    }

    /// The fast path for borrowed rows; owned rows take the strict path.
    @inline(__always)
    func fast<T: DatabaseValueConvertible & StatementColumnDecodable>(_: T.Type, at index: Int) -> Decoded<T> {
        switch storage {
        case .borrowed(let borrowed):
            precondition(index >= 0 && index < count, "row index out of range: \(index)")
            // The fence: `owner` (the cursor or statement) lives until the value is read, even
            // when the caller's last use of the cursor was before this call.
            return withExtendedLifetime(owner) {
                let statement = borrowed.sqliteStatement
                let column = Int32(index)
                if sqlite3_column_type(statement, column) == SQLITE_NULL { return .null }
                if let decoded = T(sqliteStatement: statement, index: column) { return .value(decoded) }
                return .mismatch(DatabaseValue(sqliteStatement: statement, index: column))
            }
        case .owned:
            return strict(T.self, at: index)
        }
    }

    @inline(__always)
    func require<T>(_ decoded: Decoded<T>, at index: Int) throws -> T {
        switch decoded {
        case .value(let value): return value
        case .null: throw DatabaseError.decoding(T.self, from: .null, column: index, sql: sql)
        case .mismatch(let value): throw DatabaseError.decoding(T.self, from: value, column: index, sql: sql)
        }
    }

    @inline(__always)
    func optional<T>(_ decoded: Decoded<T>, at index: Int) throws -> T? {
        switch decoded {
        case .value(let value): return value
        case .null: return nil
        case .mismatch(let value): throw DatabaseError.decoding(T.self, from: value, column: index, sql: sql)
        }
    }

    func columnIndexOrTrap(_ name: String) -> Int {
        guard let index = index(forColumn: name) else { fatalError("no such column: \(name)") }
        return index
    }
}

// MARK: - Throwing decode (records)

extension Row {
    /// Throws on NULL and on a value that does not convert.
    package func decode<T: DatabaseValueConvertible>(_: T.Type, at index: Int) throws -> T {
        try require(strict(T.self, at: index), at: index)
    }

    package func decode<T: DatabaseValueConvertible & StatementColumnDecodable>(_: T.Type, at index: Int) throws -> T {
        try require(fast(T.self, at: index), at: index)
    }

    /// Nil on NULL; throws on a value that does not convert.
    package func decodeIfPresent<T: DatabaseValueConvertible>(_: T.Type, at index: Int) throws -> T? {
        if databaseValue(at: index).isNull { return nil }
        return try optional(strict(T.self, at: index), at: index)
    }

    package func decodeIfPresent<T: DatabaseValueConvertible & StatementColumnDecodable>(
        _: T.Type, at index: Int
    ) throws -> T? {
        try optional(fast(T.self, at: index), at: index)
    }
}

// MARK: - Subscripts (trap like GRDB's)

extension Row {
    package subscript<T: DatabaseValueConvertible>(_ index: Int) -> T {
        do { return try decode(T.self, at: index) } catch { fatalError("\(error)") }
    }

    package subscript<T: DatabaseValueConvertible>(_ index: Int) -> T? {
        do { return try decodeIfPresent(T.self, at: index) } catch { fatalError("\(error)") }
    }

    package subscript<T: DatabaseValueConvertible & StatementColumnDecodable>(_ index: Int) -> T {
        do { return try decode(T.self, at: index) } catch { fatalError("\(error)") }
    }

    package subscript<T: DatabaseValueConvertible & StatementColumnDecodable>(_ index: Int) -> T? {
        do { return try decodeIfPresent(T.self, at: index) } catch { fatalError("\(error)") }
    }

    /// Traps on a missing column.
    package subscript<T: DatabaseValueConvertible>(_ name: String) -> T {
        let index = columnIndexOrTrap(name)
        do { return try decode(T.self, at: index) } catch { fatalError("\(error)") }
    }

    /// Nil on a missing column or NULL.
    package subscript<T: DatabaseValueConvertible>(_ name: String) -> T? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(T.self, at: index) } catch { fatalError("\(error)") }
    }

    package subscript<T: DatabaseValueConvertible & StatementColumnDecodable>(_ name: String) -> T {
        let index = columnIndexOrTrap(name)
        do { return try decode(T.self, at: index) } catch { fatalError("\(error)") }
    }

    package subscript<T: DatabaseValueConvertible & StatementColumnDecodable>(_ name: String) -> T? {
        guard let index = index(forColumn: name) else { return nil }
        do { return try decodeIfPresent(T.self, at: index) } catch { fatalError("\(error)") }
    }
}

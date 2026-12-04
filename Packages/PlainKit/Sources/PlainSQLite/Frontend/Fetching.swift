import SQLite3

// The fetch spellings Storage uses (design section 9 inventory), over the stepping contract.
//
// - `sql:` variants prepare with `makeStatement`, as GRDB's do; use `cachedStatement` and the
//   `Statement` variants for cached SQL.
// - Every fetch resets its statement when it returns or throws.
// - Typed fetches and borrowed rows use the fast path; owned rows the strict path (section 6).
// - Scalar `fetchOne` returns nil both for no row and for a NULL value. `fetchAll` and `fetchSet`
//   throw on NULL. Every fetch throws on a non-NULL value that does not convert.

extension DatabaseValueConvertible where Self: StatementColumnDecodable {
    package static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Self? {
        try fetchOne(db.makeStatement(sql: sql), arguments: arguments)
    }

    package static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Self] {
        try fetchAll(db.makeStatement(sql: sql), arguments: arguments)
    }

    package static func fetchOne(_ statement: Statement, arguments: StatementArguments = []) throws -> Self? {
        try statement.start(arguments: arguments)
        defer { statement.reset() }
        guard try statement.step() else { return nil }
        let row = Row(borrowing: statement)
        return try row.optional(row.fast(Self.self, at: 0), at: 0)
    }

    package static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Self] {
        var values: [Self] = []
        try forEachValue(statement, arguments: arguments) { values.append($0) }
        return values
    }

    /// Steps every row and decodes column 0 through the fast path; NULL throws.
    static func forEachValue(
        _ statement: Statement, arguments: StatementArguments, _ body: (Self) throws -> Void
    ) throws {
        try statement.start(arguments: arguments)
        defer { statement.reset() }
        while try statement.step() {
            let sqliteStatement = statement.sqliteStatement
            if sqlite3_column_type(sqliteStatement, 0) != SQLITE_NULL,
               let value = Self(sqliteStatement: sqliteStatement, index: 0)
            {
                try body(value)
            } else {
                throw DatabaseError.decoding(
                    Self.self, from: DatabaseValue(sqliteStatement: sqliteStatement, index: 0), column: 0, sql: statement.sql
                )
            }
        }
    }
}

extension DatabaseValueConvertible where Self: StatementColumnDecodable & Hashable {
    package static func fetchSet(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Set<Self> {
        var values = Set<Self>()
        try forEachValue(db.makeStatement(sql: sql), arguments: arguments) { values.insert($0) }
        return values
    }
}

extension Row {
    /// An owned row, or nil when there is none.
    package static func fetchOne(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> Row? {
        let statement = try db.makeStatement(sql: sql)
        try statement.start(arguments: arguments)
        defer { statement.reset() }
        guard try statement.step() else { return nil }
        return Row(copying: statement, layout: RowLayout(statement: statement))
    }

    /// Owned rows sharing one layout.
    package static func fetchAll(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> [Row] {
        try fetchAll(db.makeStatement(sql: sql), arguments: arguments)
    }

    package static func fetchAll(_ statement: Statement, arguments: StatementArguments = []) throws -> [Row] {
        try statement.start(arguments: arguments)
        defer { statement.reset() }
        // The layout is read after the first step: SQLite prepares a statement again at that
        // step when the schema changed, and a cached `SELECT *` then has new columns.
        guard try statement.step() else { return [] }
        let layout = RowLayout(statement: statement)
        var rows = [Row(copying: statement, layout: layout)]
        while try statement.step() {
            rows.append(Row(copying: statement, layout: layout))
        }
        return rows
    }

    /// Borrowed rows; see `RowCursor`.
    package static func fetchCursor(_ db: Database, sql: String, arguments: StatementArguments = []) throws -> RowCursor {
        try RowCursor(statement: db.makeStatement(sql: sql), arguments: arguments)
    }

    package static func fetchCursor(_ statement: Statement, arguments: StatementArguments = []) throws -> RowCursor {
        try RowCursor(statement: statement, arguments: arguments)
    }
}

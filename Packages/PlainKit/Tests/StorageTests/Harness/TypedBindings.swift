import Foundation
import PlainSQLite
import SQLite3
import Synchronization
import Testing

/// Joins `PlainSQLite`'s binding tap to the statement trace, by execution: the traced connection,
/// the `sqlite3_stmt` pointer both see, and the statement's `SQLITE_STMTSTATUS_VM_STEP`. That count
/// grows only when a `sqlite3_step` call returns, so it is the same at the tap and at every trace
/// inside the first step, and larger at the next execution: one the tap never saw finds no
/// bindings.
///
/// **Nothing may reset the VM_STEP counter.** `sqlite3_reset` keeps it; `sqlite3_stmt_status` with
/// a nonzero reset flag clears it, and a later execution would then take stale bindings.
/// `StatementCounterGateTests.noCodeResetsAStatementCounter` fails on such a call.
///
/// Its `BindingTap` listener stays for the whole process and reads each record's `sqlite3_stmt`, so
/// every record in the process must name a live statement, test records included.
enum TypedTap {
    private struct Entry {
        var connection: UInt
        var steps: Int32
        var sql: String
        var values: [TypedValue]
    }

    private struct State {
        var connections: [UInt: Int] = [:]
        var entries: [UInt: Entry] = [:]
    }

    private static let state = Mutex(State())

    private static let installed: Void = {
        _ = BindingTap.addListener { record in
            guard let statement = OpaquePointer(bitPattern: record.statementID),
                  let handle = sqlite3_db_handle(statement) else { return }
            let connection = UInt(bitPattern: handle)
            guard state.withLock({ $0.connections[connection] != nil }) else { return }
            let entry = Entry(
                connection: connection, steps: sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0),
                sql: record.sql, values: record.values.map(typed))
            state.withLock { $0.entries[record.statementID] = entry }
        }
    }()

    static func register(connection: OpaquePointer) {
        _ = installed
        state.withLock { $0.connections[UInt(bitPattern: connection), default: 0] += 1 }
    }

    static func unregister(connection: OpaquePointer) {
        let key = UInt(bitPattern: connection)
        state.withLock { state in
            let count = (state.connections[key] ?? 1) - 1
            state.connections[key] = count > 0 ? count : nil
            if count <= 0 { state.entries = state.entries.filter { $0.value.connection != key } }
        }
    }

    /// Nil when the tap did not see that execution. Called from the trace callback.
    static func take(statement: OpaquePointer, sql: String) -> [TypedValue]? {
        let steps = sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0)
        let key = trimmed(sql)
        return state.withLock { state in
            guard let entry = state.entries[UInt(bitPattern: statement)], entry.steps == steps,
                  trimmed(entry.sql) == key else { return nil }
            return entry.values
        }
    }

    /// `Statement.sql` is trimmed; `sqlite3_sql` may not be.
    private static func trimmed(_ sql: String) -> Substring {
        let set = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";"))
        var text = Substring(sql)
        while let first = text.unicodeScalars.first, set.contains(first) { text = text.dropFirst() }
        while let last = text.unicodeScalars.last, set.contains(last) { text = text.dropLast() }
        return text
    }

    /// Every `IN (?, ?, …)` list's values sorted, as `SQLGate.sortingINLists` sorts the expanded
    /// text: their order comes from Dictionary or Set iteration.
    static func sortingINLists(_ values: [TypedValue], sql: String) -> [TypedValue] {
        let tokens = SQLLexer.tokens(sql).filter { $0.kind != .space && $0.kind != .comment }
        var values = values
        var parameter = 0
        var i = 0
        while i < tokens.count {
            if tokens[i].kind == .parameter { parameter += 1; i += 1; continue }
            guard tokens[i].kind == .identifier, tokens[i].text.uppercased() == "IN",
                  i + 1 < tokens.count, tokens[i + 1].text == "(" else { i += 1; continue }
            var j = i + 2
            var run: [Int] = []
            while j < tokens.count, tokens[j].kind == .parameter, tokens[j].text == "?" {
                run.append(parameter + run.count)
                j += 1
                if j < tokens.count, tokens[j].text == "," { j += 1 } else { break }
            }
            if j < tokens.count, tokens[j].text == ")", run.count > 1, run.last! < values.count {
                let sorted = run.map { values[$0] }.sorted { key($0) < key($1) }
                for (slot, value) in zip(run, sorted) { values[slot] = value }
                parameter += run.count
                i = j + 1
            } else {
                i += 1
            }
        }
        return values
    }

    private static func key(_ value: TypedValue) -> String {
        switch value {
        case .null: "0"
        case .integer(let v): "1\(v)"
        case .realBits(let v): "2\(v)"
        case .text(let hex): "3" + hex
        case .blob(let hex): "4" + hex
        }
    }

    static func typed(_ value: DatabaseValue) -> TypedValue {
        switch value {
        case .null: .null
        case .integer(let v): .integer(v)
        case .real(let v): .realBits(v.bitPattern)
        case .text(let v): .text(hexUTF8: Exact.hex(Array(v.utf8)))
        case .blob(let v): .blob(hex: Exact.hex(Array(v)))
        }
    }
}

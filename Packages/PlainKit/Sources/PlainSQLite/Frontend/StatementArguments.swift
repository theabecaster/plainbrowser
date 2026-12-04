// Portions of this file are adapted from GRDB.swift 7.12 (`GRDB/Core/Statement.swift`,
// `StatementArguments` and its `extractBindings`), under the MIT license:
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
import SQLite3
import Synchronization

/// The values bound to a statement's parameters: positional values, consumed front to back, and
/// named values, keyed without their `:`, `@` or `$` prefix.
///
/// Binding follows GRDB 7.12 exactly (`extractBindings`, design section 5): a named parameter takes
/// its named value first, then the next positional value; `?` takes the next positional value.
package struct StatementArguments: Hashable, Sendable {
    /// Positional values, consumed front to back.
    package var values: [DatabaseValue]
    /// Named values, keys without ":", "@" or "$".
    package var namedValues: [String: DatabaseValue]

    package init() {
        values = []
        namedValues = [:]
    }

    package init(_ values: some Sequence<(any DatabaseValueConvertible)?>) {
        self.values = values.map { $0?.databaseValue ?? .null }
        namedValues = [:]
    }

    package init(_ values: some Sequence<some DatabaseValueConvertible>) {
        self.values = values.map(\.databaseValue)
        namedValues = [:]
    }

    package init(_ dictionary: [String: (any DatabaseValueConvertible)?]) {
        values = []
        namedValues = dictionary.mapValues { $0?.databaseValue ?? .null }
    }

    package init(_ keysAndValues: some Sequence<(String, (any DatabaseValueConvertible)?)>) {
        values = []
        namedValues = [:]
        for (key, value) in keysAndValues {
            namedValues[key] = value?.databaseValue ?? .null
        }
    }

    /// Positional values already converted, with no per-value conversion (records use this).
    package init(databaseValues: [DatabaseValue]) {
        values = databaseValues
        namedValues = [:]
    }

    package var isEmpty: Bool { values.isEmpty && namedValues.isEmpty }

    /// Concatenates positional values and inserts named ones. A name defined on both sides traps,
    /// as GRDB's precondition does.
    package static func += (lhs: inout StatementArguments, rhs: StatementArguments) {
        lhs.values += rhs.values
        for (name, value) in rhs.namedValues {
            precondition(lhs.namedValues[name] == nil, "already defined statement argument: \(name)")
            lhs.namedValues[name] = value
        }
    }

    /// GRDB's binding algorithm, exactly (source: GRDB 7.12 `Core/Statement.swift:1342-1385`).
    ///
    /// - `names[i]` is `sqlite3_bind_parameter_name(i + 1)` without its first character, or nil for
    ///   `?`. A name used twice in the SQL is one parameter index, so it binds once.
    /// - Returns one value per parameter index, and removes from `values` only the positional
    ///   values it used.
    /// - Throws `SQLITE_MISUSE` "missing statement argument: <name>" or "wrong number of statement
    ///   arguments: <count>". With `allowingRemainingValues: false`, positional values left over
    ///   throw too.
    package mutating func extractBindings(
        forParameterNames names: [String?], sql: String, allowingRemainingValues: Bool
    ) throws -> [DatabaseValue] {
        // Fast path, same result as the algorithm below: with no named values, every parameter
        // takes the next positional value, so exactly `names.count` values bind in order.
        if namedValues.isEmpty && values.count == names.count {
            defer { values.removeAll() }
            return values
        }
        var iterator = values.makeIterator()
        var consumed = 0
        let bindings = try names.map { name -> DatabaseValue in
            if let name {
                if let value = namedValues[name] { return value }
                if let value = iterator.next() {
                    consumed += 1
                    return value
                }
                throw DatabaseError(resultCode: SQLITE_MISUSE, message: "missing statement argument: \(name)", sql: sql)
            }
            if let value = iterator.next() {
                consumed += 1
                return value
            }
            throw DatabaseError(
                resultCode: SQLITE_MISUSE, message: "wrong number of statement arguments: \(values.count)", sql: sql
            )
        }
        if !allowingRemainingValues && iterator.next() != nil {
            throw DatabaseError(
                resultCode: SQLITE_MISUSE, message: "wrong number of statement arguments: \(values.count)", sql: sql
            )
        }
        if consumed == values.count {
            values.removeAll()
        } else {
            values.removeFirst(consumed)
        }
        return bindings
    }

    /// The parameter names of a prepared statement in the form `extractBindings` takes: one entry
    /// per parameter index, the name without its first character, nil for `?`. Both backends use it.
    package static func parameterNames(of sqliteStatement: OpaquePointer) -> [String?] {
        let count = sqlite3_bind_parameter_count(sqliteStatement)
        guard count > 0 else { return [] }
        return (1...count).map { index in
            guard let name = sqlite3_bind_parameter_name(sqliteStatement, index) else { return nil }
            return String(cString: name + 1)
        }
    }
}

extension StatementArguments: ExpressibleByArrayLiteral {
    package init(arrayLiteral elements: (any DatabaseValueConvertible)?...) {
        self.init(elements)
    }
}

extension StatementArguments: ExpressibleByDictionaryLiteral {
    package init(dictionaryLiteral elements: (String, (any DatabaseValueConvertible)?)...) {
        self.init(elements)
    }
}

extension StatementArguments: CustomStringConvertible {
    package var description: String {
        let positional = values.map(\.description)
        let named = namedValues.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }
        return "[" + (named + positional).joined(separator: ", ") + "]"
    }
}

// MARK: - Binding tap

/// One statement's resolved bindings, exactly as bound: one value per parameter index, TEXT bytes
/// and REAL bits kept.
package struct BindingRecord: Sendable, Equatable {
    package var sql: String
    package var values: [DatabaseValue]
    /// The `sqlite3_stmt` about to run with these values, as a bit pattern (0 when unknown), so a
    /// harness can join the record to SQLite's trace of the same execution. Identity only: it is
    /// not part of what was bound, so `==` ignores it.
    package var statementID: UInt

    package init(sql: String, values: [DatabaseValue], statementID: UInt = 0) {
        self.sql = sql
        self.values = values
        self.statementID = statementID
    }

    package static func == (lhs: BindingRecord, rhs: BindingRecord) -> Bool {
        lhs.sql == rhs.sql && lhs.values == rhs.values
    }
}

/// The typed binding tap (design section 8): a lossless record of every binding, for the SQL gate.
///
/// **Backend contract:** every backend calls `BindingTap.record(sql:values:statement:)` once per
/// statement execution, with the output of `extractBindings`, before it binds: in
/// `Statement.start`, in `Statement.execute`, and for each statement of a multi-statement
/// `Database.execute`. `sql` is the statement's own SQL text (`Statement.sql`), not the whole
/// multi-statement string; `statement` is the `sqlite3_stmt` that will run.
///
/// Tests listen with `addListener(_:)` and stop with `removeListener(_:)`; nothing replaces or
/// clears another listener. With no listener (production), `record` costs one relaxed atomic
/// load and an early return: no lock, no allocation.
package enum BindingTap {
    /// Names one listener, for `removeListener(_:)`.
    package struct ListenerToken: Hashable, Sendable {
        fileprivate let id: UInt64
    }

    /// The listeners sit in a class, never directly in the `Mutex`: reading a function value
    /// through `withLock`'s `inout` reabstracts it and writes it back, so every read would wrap
    /// it in one more thunk, until a long-lived listener overflows the stack.
    private final class Listeners: Sendable {
        let bodies: [(id: UInt64, body: @Sendable (BindingRecord) -> Void)]
        init(_ bodies: [(id: UInt64, body: @Sendable (BindingRecord) -> Void)]) { self.bodies = bodies }
    }

    private struct State {
        var next: UInt64 = 0
        var listeners = Listeners([])
    }

    private static let isEnabled = Atomic<Bool>(false)
    private static let state = Mutex(State())

    /// Calls `body` with every record until `removeListener(_:)`, on the connection's queue,
    /// inside the operation.
    package static func addListener(_ body: @escaping @Sendable (BindingRecord) -> Void) -> ListenerToken {
        state.withLock { state in
            state.next += 1
            state.listeners = Listeners(state.listeners.bodies + [(state.next, body)])
            isEnabled.store(true, ordering: .releasing)
            return ListenerToken(id: state.next)
        }
    }

    package static func removeListener(_ token: ListenerToken) {
        state.withLock { state in
            state.listeners = Listeners(state.listeners.bodies.filter { $0.id != token.id })
            isEnabled.store(!state.listeners.bodies.isEmpty, ordering: .releasing)
        }
    }

    @inline(__always)
    package static func record(sql: @autoclosure () -> String, values: [DatabaseValue], statement: OpaquePointer) {
        guard isEnabled.load(ordering: .relaxed) else { return }
        let listeners = state.withLock { $0.listeners }
        guard !listeners.bodies.isEmpty else { return }
        let record = BindingRecord(sql: sql(), values: values, statementID: UInt(bitPattern: statement))
        for listener in listeners.bodies { listener.body(record) }
    }
}

/// Iterates a statement's rows as borrowed `Row`s.
///
/// Built on the backend's stepping contract (`Statement.start`, `step`, `reset`). The cursor
/// resets its statement when iteration ends, when a step throws, and on deinit, so a cached
/// statement is never left busy. Each row is valid only until the next call to `next()`; keep one
/// with `copy()`.
package final class RowCursor {
    let statement: Statement
    private var isDone = false

    /// Resets the statement and binds `arguments` (design section 5).
    init(statement: Statement, arguments: StatementArguments) throws {
        self.statement = statement
        try statement.start(arguments: arguments)
    }

    /// The next row, or nil at the end. After the end or an error, always nil.
    package func next() throws -> Row? {
        if isDone { return nil }
        do {
            if try statement.step() { return Row(borrowing: statement, cursor: self) }
            isDone = true
            return nil
        } catch {
            isDone = true
            statement.reset()
            throw error
        }
    }

    deinit {
        if !isDone { statement.reset() }
    }
}

@available(*, unavailable)
extension RowCursor: Sendable {}

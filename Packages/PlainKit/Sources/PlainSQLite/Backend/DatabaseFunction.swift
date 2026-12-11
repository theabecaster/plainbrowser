// BACKEND CONTRACT (design section 1). See Database.swift for the change rule.

import Foundation

/// A scalar SQL function, registered per connection with `Database.add(function:)`.
///
/// `function` receives the arguments as owned values and returns the result; nil is NULL. A thrown
/// `DatabaseError` fails the calling statement with its result code and message; any other error
/// fails it with `SQLITE_ERROR` and the error's description.
///
/// Registered with `sqlite3_create_function_v2`, the function retained by SQLite until the
/// connection closes; errors go to `sqlite3_result_error`.
package final class DatabaseFunction: Sendable {
    package let name: String
    package let argumentCount: Int32
    package let isPure: Bool
    /// Called from the `sqlite3_create_function_v2` callback.
    let function: @Sendable ([DatabaseValue]) throws -> (any DatabaseValueConvertible)?

    package init(
        _ name: String,
        argumentCount: Int32,
        pure: Bool = false,
        function: @escaping @Sendable ([DatabaseValue]) throws -> (any DatabaseValueConvertible)?
    ) {
        self.name = name
        self.argumentCount = argumentCount
        isPure = pure
        self.function = function
    }
}

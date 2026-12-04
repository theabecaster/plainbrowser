// Lane K, internal to PlainSQLite: which implementation of the backend contract a writer uses
// while both live side by side. Deleted with the GRDB backend.

/// The two implementations of the backend contract.
enum BackendKind: String, Sendable, CaseIterable {
    /// Step 1: the contract over GRDB 7.12.
    case grdb
    /// Step 2: the contract over the SQLite C API (lane K).
    case native

    /// What `DatabasePool(path:label:prepare:)` and `InMemoryDatabase(label:prepare:)` build.
    /// Step 2 switches it to Plain's own backend (design section 7, "The swap").
    static let `default`: BackendKind = .native
}

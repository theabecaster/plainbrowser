// Step 1 only: the cross-module doors onto the GRDB-backed backend (design section 7). Only
// `Storage/SQLiteBridge/` and `AppDatabase.swift` may call these. Close-out X deletes this file;
// the internal adapter (GRDBAdapter.swift) stays until lane K replaces the backend.

import GRDB

extension Database {
    /// Wraps a connection GRDB handed to a GRDB closure, for calling ported code from unported code.
    package static func bridging(_ db: GRDB.Database) -> Database {
        Database(grdb: db)
    }

    /// The GRDB connection, for calling unported code from ported code (`// BRIDGE`).
    package var grdb: GRDB.Database { grdbDatabase! }
}

/// A PlainSQLite writer over an existing GRDB pool: both see one connection set.
package func makeWriter(wrapping pool: GRDB.DatabasePool) -> any DatabaseWriter {
    GRDBWriterAdapter(pool: pool)
}

/// A PlainSQLite writer over an existing in-memory GRDB queue: both see one connection.
package func makeWriter(wrapping queue: GRDB.DatabaseQueue) -> any DatabaseWriter {
    GRDBWriterAdapter(queue: queue)
}

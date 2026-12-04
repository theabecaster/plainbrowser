import GRDB
import PlainSQLite
@testable import Storage

// Step 1 only: databases the harness makes on GRDB for the GRDB migrator (`AppDatabase.grdbMigrator`),
// which production runs until lane M lands the PlainSQLite migrator. Lane M replaces this with a
// `prepare` closure for `InMemoryDatabase`/`DatabasePool` and deletes the file.
extension HarnessBackend {
    /// A configuration whose connections answer `plain_sync_tracking()` as `AppDatabase`'s do,
    /// for databases the harness makes without `AppDatabase` (migrations, fixtures).
    static func configuration(tracking: Bool = false) -> GRDB.Configuration {
        let flags = SyncFlags()
        flags.setTracking(tracking)
        var configuration = GRDB.Configuration()
        configuration.prepareDatabase { db in flags.register(in: db) }
        return configuration
    }
}

extension SQLRecorder {
    /// Records a GRDB queue's connection: the GRDB probes (values, arguments, the gate) and the
    /// GRDB migrator's checkpoints. The PlainSQLite writer wraps the same connection.
    convenience init(grdb queue: GRDB.DatabaseQueue) throws {
        try self.init(writer: PlainSQLite.makeWriter(wrapping: queue))
    }
}

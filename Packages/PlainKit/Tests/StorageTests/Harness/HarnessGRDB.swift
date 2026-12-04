import GRDB
import PlainSQLite
@testable import Storage

// Step 1 only: the probes of GRDB itself (`ValueProbeTests`, `ArgumentProbeTests`, `SQLGateTests`)
// record a GRDB queue they made. Close-out X or step 3 removes this with them.
extension SQLRecorder {
    /// Records a GRDB queue's connection. The PlainSQLite writer wraps the same connection.
    convenience init(grdb queue: GRDB.DatabaseQueue) throws {
        try self.init(writer: PlainSQLite.makeWriter(wrapping: queue))
    }
}

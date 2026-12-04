import GRDB
import PlainSQLite

// Step 1 only (docs/research/own-sqlite-design.md, section 9, "Bridge lifecycle"): the door from
// unported code (a GRDB closure) into ported code. The way back is `PlainSQLite.Database.grdb`,
// marked `// BRIDGE` at each use. Frozen: no lane edits this file. Close-out X deletes it.

extension GRDB.Database {
    /// The same connection as PlainSQLite's `Database`, for calling a ported function from code
    /// still on GRDB (the forwarding overloads in `Shims+Lane?.swift`).
    var plain: PlainSQLite.Database { .bridging(self) }
}

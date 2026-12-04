// The one SQLite call Swift cannot make: sqlite3_db_config is variadic, and Swift does not import
// C variadic functions. Lane K's backend calls it through this shim (design section 2, connection
// setup step 3).

#ifndef PLAIN_SQLITE_SHIM_H
#define PLAIN_SQLITE_SHIM_H

#include <sqlite3.h>

/// Turns off double-quoted string literals for DDL and DML, as GRDB does at open.
void plain_sqlite_disable_double_quoted_strings(sqlite3 *db);

#endif

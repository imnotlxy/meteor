//! Opens the writer's and the readers' SQLite connections.

use crate::StoreError;
use rusqlite::{Connection, OpenFlags, functions::FunctionFlags};
use std::path::Path;

const WRITER_STATEMENT_CACHE: usize = 128;
const READER_STATEMENT_CACHE: usize = 32;

/// Starts at `FULL`, so a migration commits durably; the writer picks the
/// level of each transaction from there.
const WRITER_PRAGMAS: &str = "
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = FULL;
    PRAGMA journal_size_limit = 10000000;
";

pub(crate) fn open_writer(path: &Path) -> Result<Connection, StoreError> {
    let connection = Connection::open(path)?;
    connection.set_prepared_statement_cache_capacity(WRITER_STATEMENT_CACHE);
    connection.execute_batch(WRITER_PRAGMAS)?;
    add_functions(&connection)?;
    #[cfg(feature = "query-stats")]
    crate::query_stats::watch(&connection);
    Ok(connection)
}

pub(crate) fn open_reader(path: &Path) -> Result<Connection, StoreError> {
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let connection = Connection::open_with_flags(path, flags)?;
    connection.set_prepared_statement_cache_capacity(READER_STATEMENT_CACHE);
    add_functions(&connection)?;
    #[cfg(feature = "query-stats")]
    crate::query_stats::watch(&connection);
    Ok(connection)
}

/// `unicode_lower(text)`: SQLite's own `lower` only knows ASCII, so names
/// such as `Élodie` would not match what the user types.
fn add_functions(connection: &Connection) -> Result<(), StoreError> {
    connection.create_scalar_function(
        "unicode_lower",
        1,
        FunctionFlags::SQLITE_UTF8
            | FunctionFlags::SQLITE_DETERMINISTIC
            | FunctionFlags::SQLITE_INNOCUOUS,
        |context| {
            Ok(context
                .get::<Option<String>>(0)?
                .map(|text| text.to_lowercase()))
        },
    )?;
    Ok(())
}

pub(crate) fn schema_version(connection: &Connection) -> Result<u32, StoreError> {
    Ok(connection.pragma_query_value(None, "user_version", |row| row.get(0))?)
}

#[cfg(test)]
mod tests {
    use super::{open_reader, open_writer};
    use crate::StoreError;

    #[test]
    fn a_reader_connection_can_not_change_the_database() -> Result<(), StoreError> {
        let directory = tempfile::tempdir()?;
        let path = directory.path().join("meteor.sqlite3");
        let writer = open_writer(&path)?;
        writer.execute_batch("CREATE TABLE notes(body TEXT);")?;

        let refused = open_reader(&path)?.execute_batch("INSERT INTO notes VALUES ('x');");

        assert!(refused.is_err());
        Ok(())
    }
}

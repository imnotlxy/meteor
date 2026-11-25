//! Brings a database up to the schema this build expects.
//!
//! The schema version is SQLite's `user_version`, which lives in the database
//! header and commits with the transaction that changes it, so a crash leaves
//! a database at exactly one version.
//!
//! Append to [`MIGRATIONS`] and never change an entry that has shipped: the
//! first creates the schema at [`FIRST_VERSION`], and each one after it
//! produces the next version.

use crate::{StoreError, connection::schema_version};
use meteor_faults::crash_point;
use rusqlite::{Connection, TransactionBehavior};

pub(crate) type Migration = fn(&Connection) -> Result<(), StoreError>;

/// The builds before the first release numbered their schemas from 1 up to
/// 12, which no build upgrades from: their databases start over, see
/// [`StoreError::PrereleaseSchema`].
const FIRST_VERSION: u32 = 13;

pub(crate) const MIGRATIONS: &[Migration] = &[|connection| {
    connection.execute_batch(include_str!("schema/initial.sql"))?;
    Ok(())
}];

pub(crate) fn current_version() -> u32 {
    version_of(MIGRATIONS)
}

fn version_of(migrations: &[Migration]) -> u32 {
    let count = u32::try_from(migrations.len()).unwrap_or(u32::MAX);
    match count {
        0 => 0,
        count => FIRST_VERSION.saturating_add(count - 1),
    }
}

/// Runs what `connection` hasn't run yet, one transaction per migration, so a
/// crash resumes at the first one that didn't commit.
pub(crate) fn migrate(
    connection: &mut Connection,
    migrations: &[Migration],
) -> Result<(), StoreError> {
    let found = schema_version(connection)?;
    let supported = version_of(migrations);
    if found > supported {
        return Err(StoreError::NewerSchema { found, supported });
    }
    if found != 0 && found < FIRST_VERSION {
        return Err(StoreError::PrereleaseSchema { found });
    }
    let done = match found {
        0 => 0,
        found => (found - FIRST_VERSION + 1) as usize,
    };
    for (migration, version) in migrations.iter().zip(FIRST_VERSION..).skip(done) {
        let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        migration(&tx)?;
        tx.pragma_update(None, "user_version", version)?;
        crash_point!("store.migrate.commit.before");
        tx.commit()?;
        crash_point!("store.migrate.commit.after");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{FIRST_VERSION, MIGRATIONS, Migration, current_version, migrate};
    use crate::{StoreError, connection::schema_version};
    use rusqlite::Connection;

    type TestResult = Result<(), StoreError>;

    const CREATE_NOTES: Migration = |connection| {
        connection.execute_batch(
            "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT NOT NULL);
             INSERT INTO notes(body) VALUES ('first');",
        )?;
        Ok(())
    };
    const ADD_NOTE_AUTHOR: Migration = |connection| {
        connection
            .execute_batch("ALTER TABLE notes ADD COLUMN author TEXT NOT NULL DEFAULT 'nobody';")?;
        Ok(())
    };
    const FAIL_HALFWAY: Migration = |connection| {
        connection.execute_batch("UPDATE notes SET body = 'half done';")?;
        connection.execute_batch("INSERT INTO no_such_table VALUES (1);")?;
        Ok(())
    };

    fn note(connection: &Connection) -> Result<String, StoreError> {
        Ok(connection.query_row("SELECT body FROM notes", [], |row| row.get(0))?)
    }

    #[test]
    fn a_new_database_ends_at_the_current_version() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, MIGRATIONS)?;
        assert_eq!(schema_version(&connection)?, current_version());
        Ok(())
    }

    /// The first schema is the one the builds before the first release
    /// ended up with through all their migrations, but for the table only
    /// their import of the data the SDK-based builds left used.
    #[test]
    fn the_first_schema_is_the_one_the_prerelease_migrations_built() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &MIGRATIONS[..1])?;
        assert_eq!(
            crate::schema_shape::shape(&connection)?,
            include_str!("schema/initial_shape.txt")
        );
        Ok(())
    }

    #[test]
    fn a_database_of_a_prerelease_schema_is_refused_untouched() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        connection.execute_batch("CREATE TABLE notes(body TEXT); PRAGMA user_version = 12;")?;

        let refused = migrate(&mut connection, MIGRATIONS);

        assert!(
            matches!(refused, Err(StoreError::PrereleaseSchema { found: 12 })),
            "{refused:?}"
        );
        assert_eq!(schema_version(&connection)?, 12);
        Ok(())
    }

    #[test]
    fn an_upgrade_runs_only_what_is_new_and_keeps_the_data() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &[CREATE_NOTES])?;
        connection.execute("UPDATE notes SET body = 'edited'", [])?;

        migrate(&mut connection, &[CREATE_NOTES, ADD_NOTE_AUTHOR])?;

        assert_eq!(schema_version(&connection)?, FIRST_VERSION + 1);
        assert_eq!(note(&connection)?, "edited");
        let author: String =
            connection.query_row("SELECT author FROM notes", [], |row| row.get(0))?;
        assert_eq!(author, "nobody");
        Ok(())
    }

    #[test]
    fn migrating_twice_changes_nothing() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &[CREATE_NOTES])?;
        migrate(&mut connection, &[CREATE_NOTES])?;
        assert_eq!(note(&connection)?, "first");
        Ok(())
    }

    #[test]
    fn a_failed_migration_leaves_the_previous_version_whole() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        let failed = migrate(&mut connection, &[CREATE_NOTES, FAIL_HALFWAY]);

        assert!(matches!(failed, Err(StoreError::Sqlite(_))), "{failed:?}");
        assert_eq!(schema_version(&connection)?, FIRST_VERSION);
        assert_eq!(note(&connection)?, "first");

        migrate(&mut connection, &[CREATE_NOTES, ADD_NOTE_AUTHOR])?;
        assert_eq!(schema_version(&connection)?, FIRST_VERSION + 1);
        Ok(())
    }

    #[test]
    fn a_database_from_a_newer_build_is_refused_untouched() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &[CREATE_NOTES, ADD_NOTE_AUTHOR])?;

        let refused = migrate(&mut connection, &[CREATE_NOTES]);

        assert!(
            matches!(
                refused,
                Err(StoreError::NewerSchema { found, supported })
                    if found == FIRST_VERSION + 1 && supported == FIRST_VERSION
            ),
            "{refused:?}"
        );
        assert_eq!(schema_version(&connection)?, FIRST_VERSION + 1);
        Ok(())
    }
}

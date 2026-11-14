//! Brings a database up to the schema this build expects.
//!
//! The schema version is SQLite's `user_version`, which lives in the database
//! header and commits with the transaction that changes it, so a crash leaves
//! a database at exactly one version.
//!
//! Append to [`MIGRATIONS`] and never change an entry that has shipped: a
//! migration's position in the list is the version it produces.

use crate::{StoreError, connection::schema_version};
use meteor_faults::crash_point;
use rusqlite::{Connection, TransactionBehavior};

pub(crate) type Migration = fn(&Connection) -> Result<(), StoreError>;

pub(crate) const MIGRATIONS: &[Migration] = &[
    |connection| {
        connection.execute_batch(include_str!("schema/v1.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v2.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v3.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v4.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v5.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v6.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v7.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v8.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v9.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v10.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v11.sql"))?;
        Ok(())
    },
    |connection| {
        connection.execute_batch(include_str!("schema/v12.sql"))?;
        Ok(())
    },
];

pub(crate) fn current_version() -> u32 {
    version_of(MIGRATIONS)
}

fn version_of(migrations: &[Migration]) -> u32 {
    u32::try_from(migrations.len()).unwrap_or(u32::MAX)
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
    for (migration, version) in migrations.iter().zip(1..).skip(found as usize) {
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
    use super::{MIGRATIONS, Migration, current_version, migrate};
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

    #[test]
    fn an_upgrade_runs_only_what_is_new_and_keeps_the_data() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &[CREATE_NOTES])?;
        connection.execute("UPDATE notes SET body = 'edited'", [])?;

        migrate(&mut connection, &[CREATE_NOTES, ADD_NOTE_AUTHOR])?;

        assert_eq!(schema_version(&connection)?, 2);
        assert_eq!(note(&connection)?, "edited");
        let author: String =
            connection.query_row("SELECT author FROM notes", [], |row| row.get(0))?;
        assert_eq!(author, "nobody");
        Ok(())
    }

    #[test]
    fn a_stored_room_goes_on_counting_after_v5() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &MIGRATIONS[..4])?;
        connection.execute(
            "INSERT INTO rooms(room_id, membership, encryption, is_direct, is_space,
                members_complete, joined_count, invited_count, notification_count,
                highlight_count, unread_messages, marked_unread, sync_generation, preview_status)
             VALUES ('!room:localhost', 'join', 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)",
            (),
        )?;

        migrate(&mut connection, MIGRATIONS)?;

        let select = "SELECT own_member_known, notifies_after FROM rooms";
        let (known, silent): (bool, Option<String>) =
            connection.query_row(select, (), |row| Ok((row.get(0)?, row.get(1)?)))?;
        assert!(known);
        assert_eq!(silent, None);
        Ok(())
    }

    #[test]
    fn a_thread_count_keeps_its_count_and_is_bounded_anew_after_v8() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &MIGRATIONS[..6])?;
        connection.execute(
            "INSERT INTO thread_counts(room_id, thread_root, replies, until, redacted)
             VALUES ('!room:localhost', '$root', 5, 7, 1)",
            (),
        )?;

        let select = "SELECT replies, until, redacted FROM thread_counts";
        let read = |connection: &Connection| -> rusqlite::Result<(i64, Option<i64>, Option<i64>)> {
            connection.query_row(select, (), |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
        };

        migrate(&mut connection, &MIGRATIONS[..7])?;
        assert_eq!(read(&connection)?, (5, Some(7), Some(1)));
        migrate(&mut connection, MIGRATIONS)?;

        assert_eq!(read(&connection)?, (5, None, None));
        let listed = "SELECT COUNT(*) FROM thread_count_replies";
        assert_eq!(
            connection.query_row(listed, (), |row| row.get::<_, i64>(0))?,
            0
        );
        Ok(())
    }

    #[test]
    fn a_room_that_only_read_as_unencrypted_is_not_known_after_v2() -> TestResult {
        let mut connection = Connection::open_in_memory()?;
        migrate(&mut connection, &MIGRATIONS[..1])?;
        let insert = "INSERT INTO rooms(room_id, membership, encrypted, is_direct, is_space,
                members_complete, joined_count, invited_count, notification_count,
                highlight_count, unread_messages, marked_unread, sync_generation, preview_status)
             VALUES (?1, 'join', ?2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)";
        connection.execute(insert, ("!plain:localhost", 0))?;
        connection.execute(insert, ("!secret:localhost", 1))?;

        migrate(&mut connection, MIGRATIONS)?;

        let encryption = |room: &str| -> Result<i64, StoreError> {
            let select = "SELECT encryption FROM rooms WHERE room_id = ?1";
            Ok(connection.query_row(select, [room], |row| row.get(0))?)
        };
        assert_eq!(encryption("!plain:localhost")?, 2);
        assert_eq!(encryption("!secret:localhost")?, 1);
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
        assert_eq!(schema_version(&connection)?, 1);
        assert_eq!(note(&connection)?, "first");

        migrate(&mut connection, &[CREATE_NOTES, ADD_NOTE_AUTHOR])?;
        assert_eq!(schema_version(&connection)?, 2);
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
                Err(StoreError::NewerSchema {
                    found: 2,
                    supported: 1
                })
            ),
            "{refused:?}"
        );
        assert_eq!(schema_version(&connection)?, 2);
        Ok(())
    }
}

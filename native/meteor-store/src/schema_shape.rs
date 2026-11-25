//! What a database's schema is, written out so that two schemas compare equal
//! exactly when they are the same, however each came to be: `ALTER TABLE`
//! leaves another text than a `CREATE TABLE` of the same table.

use rusqlite::{Connection, types::ValueRef};
use std::fmt::Write;

pub(crate) fn shape(connection: &Connection) -> rusqlite::Result<String> {
    let mut shape = String::new();
    let mut objects = connection.prepare(
        "SELECT type, name, tbl_name, sql FROM sqlite_master
         WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
    )?;
    let objects = objects
        .query_map([], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, Option<String>>(3)?,
            ))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    for (kind, name, table, sql) in objects {
        let sql = sql.as_deref().map(normalized).unwrap_or_default();
        let sql = match kind.as_str() {
            "table" => with_definitions_sorted(&sql),
            _ => sql,
        };
        let _ = writeln!(shape, "{kind} {name} on {table}: {sql}");
        if kind == "table" {
            table_details(connection, &name, &mut shape)?;
        }
        if kind == "index" {
            rows(
                connection,
                &format!("PRAGMA index_xinfo('{name}')"),
                &mut shape,
            )?;
        }
    }
    Ok(shape)
}

fn table_details(connection: &Connection, table: &str, shape: &mut String) -> rusqlite::Result<()> {
    rows(connection, &format!("PRAGMA table_list('{table}')"), shape)?;
    rows(connection, &format!("PRAGMA table_xinfo('{table}')"), shape)?;
    rows(
        connection,
        &format!("PRAGMA foreign_key_list('{table}')"),
        shape,
    )?;
    let mut indexes = connection.prepare(&format!("PRAGMA index_list('{table}')"))?;
    let automatic = indexes
        .query_map([], |row| {
            Ok((row.get::<_, String>(1)?, row.get::<_, String>(3)?))
        })?
        .collect::<Result<Vec<_>, _>>()?;
    for (index, origin) in automatic {
        if index.starts_with("sqlite_autoindex_") {
            let _ = writeln!(shape, "  automatic index from {origin}:");
            rows(connection, &format!("PRAGMA index_xinfo('{index}')"), shape)?;
        }
    }
    Ok(())
}

fn rows(connection: &Connection, query: &str, shape: &mut String) -> rusqlite::Result<()> {
    let mut statement = connection.prepare(query)?;
    let columns = statement.column_count();
    let mut rows = statement.query([])?;
    while let Some(row) = rows.next()? {
        let values: Vec<String> = (0..columns)
            .map(|column| match row.get_ref(column) {
                Ok(ValueRef::Text(text)) => String::from_utf8_lossy(text).into_owned(),
                Ok(ValueRef::Null) => "NULL".to_owned(),
                Ok(ValueRef::Integer(number)) => number.to_string(),
                Ok(value) => format!("{value:?}"),
                Err(error) => format!("<{error}>"),
            })
            .collect();
        let _ = writeln!(shape, "  {}", values.join(" | "));
    }
    Ok(())
}

/// Without comments, quotes around names and differences in white space.
fn normalized(sql: &str) -> String {
    let mut text = String::new();
    let mut rest = sql;
    while !rest.is_empty() {
        if let Some(after) = rest.strip_prefix("--") {
            rest = after.find('\n').map_or("", |end| &after[end..]);
        } else if let Some(after) = rest.strip_prefix("/*") {
            rest = after.find("*/").map_or("", |end| &after[end + 2..]);
        } else if let Some(after) = rest.strip_prefix('\'') {
            let end = after.find('\'').map_or(after.len(), |end| end + 1);
            text.push('\'');
            text.push_str(&after[..end]);
            rest = &after[end..];
        } else {
            let mut chars = rest.chars();
            if let Some(next) = chars.next() {
                match next {
                    '"' | '`' => {}
                    next if next.is_whitespace() => text.push(' '),
                    next => text.push(next),
                }
            }
            rest = chars.as_str();
        }
    }
    let mut squeezed = String::new();
    for word in text.split_whitespace() {
        let joins = squeezed.ends_with(['(', ',']) || word.starts_with([')', ',']);
        if !squeezed.is_empty() && !joins {
            squeezed.push(' ');
        }
        squeezed.push_str(word);
    }
    squeezed
}

/// `ALTER TABLE ADD COLUMN` puts the column after the table's constraints, so
/// only which definitions there are counts here, and their order is that of
/// `PRAGMA table_xinfo`.
fn with_definitions_sorted(sql: &str) -> String {
    let (Some(open), Some(close)) = (sql.find('('), sql.rfind(')')) else {
        return sql.to_owned();
    };
    let mut definitions = Vec::new();
    let (mut depth, mut start) = (0, open + 1);
    for (at, char) in sql[open + 1..close].char_indices() {
        let at = at + open + 1;
        match char {
            '(' => depth += 1,
            ')' => depth -= 1,
            ',' if depth == 0 => {
                definitions.push(sql[start..at].trim());
                start = at + 1;
            }
            _ => {}
        }
    }
    definitions.push(sql[start..close].trim());
    definitions.sort_unstable();
    format!(
        "{}({}){}",
        &sql[..open],
        definitions.join(","),
        &sql[close + 1..]
    )
}

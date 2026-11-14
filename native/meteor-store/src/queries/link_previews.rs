//! What the homeserver said about the web pages messages link to, kept so
//! that a page is not asked about again each time a message shows it. Like
//! the rest of a cache, every row can be asked for again, so writes are
//! replayable.

use crate::{
    ReadTx, ReplayableTx, StoreError,
    sql::{Timestamp, stored_timestamp},
};
use ruma::MilliSecondsSinceUnixEpoch;
use rusqlite::{OptionalExtension, params};

/// The answer about one URL.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinkPreviewRow {
    pub url: String,
    pub fetched_at: MilliSecondsSinceUnixEpoch,
    /// The OpenGraph JSON the server answered with, or `None` where it could
    /// not preview the page.
    pub open_graph: Option<String>,
}

impl ReadTx<'_> {
    pub fn link_preview(&self, url: &str) -> Result<Option<LinkPreviewRow>, StoreError> {
        let mut statement = self.connection.prepare_cached(
            "SELECT url, fetched_at, open_graph FROM link_previews WHERE url = ?1",
        )?;
        Ok(statement
            .query_row([url], |row| {
                Ok(LinkPreviewRow {
                    url: row.get(0)?,
                    fetched_at: row.get::<_, Timestamp>(1)?.0,
                    open_graph: row.get(2)?,
                })
            })
            .optional()?)
    }
}

impl ReplayableTx<'_> {
    pub fn put_link_preview(&mut self, row: &LinkPreviewRow) -> Result<(), StoreError> {
        self.connection
            .prepare_cached(
                "INSERT OR REPLACE INTO link_previews(url, fetched_at, open_graph)
                 VALUES (?1, ?2, ?3)",
            )?
            .execute(params![
                row.url,
                stored_timestamp(row.fetched_at),
                row.open_graph,
            ])?;
        Ok(())
    }

    /// Forgets the answers from before `before`, and says how many.
    pub fn remove_link_previews_before(
        &mut self,
        before: MilliSecondsSinceUnixEpoch,
    ) -> Result<usize, StoreError> {
        Ok(self
            .connection
            .prepare_cached("DELETE FROM link_previews WHERE fetched_at < ?1")?
            .execute([stored_timestamp(before)])?)
    }
}
